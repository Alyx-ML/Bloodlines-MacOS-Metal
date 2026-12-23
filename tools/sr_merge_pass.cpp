// opt plugin (recompile_module.sh): joins the translated code's procs back into whole
// routines, so opt can keep the guest's registers in host registers across a routine's
// branches and loops.
//
// SRW and llasm translate each run of guest code between branch targets as its own proc,
// `void(cpu*)`, and every guest jump, branch, call and return as a tail call from one proc
// to the next; the registers live in the CPU state, so each proc loads what it reads and
// stores what it writes. Here a proc that is only ever reached by guest jumps (no guest
// call, no address taken, never exported) is copied into each proc that jumps to it, and
// the jump becomes a branch. A proc the game can enter any other way (a routine's start,
// a return address, a pointer in a table) stays as it is, and so does every tail call to
// one: what can enter the code, and where, is unchanged.
//
// A guest call is a tail call whose block also stores a proc's address (the return
// address it pushes): its callee is a routine's start and is left alone. A copy that would
// grow its proc past MERGE_BUDGET instructions is not made; the proc it would have copied
// gets its own copies instead.
//   opt -load-pass-plugin=sr_merge.dylib -passes='bl-merge-procs,globaldce' ...
#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/SmallVector.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Plugins/PassPlugin.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include "llvm/Transforms/Utils/ValueMapper.h"

#include <cstdlib>
#include <deque>

using namespace llvm;

namespace {

enum { MERGE_BUDGET = 6000 };

bool is_proc(const Function &f)
{
    return !f.isDeclaration() && f.arg_size() == 1 && f.getArg(0)->getType()->isPointerTy() &&
           f.getReturnType()->isVoidTy() && f.getCallingConv() == CallingConv::Fast;
}

bool proc_address(const Value *v)
{
    if (const auto *ce = dyn_cast<ConstantExpr>(v))
        if (ce->getOpcode() == Instruction::PtrToInt) return isa<Function>(ce->getOperand(0)->stripPointerCasts());
    return false;
}

// Whether a block stores a return address: a proc's address turned into a guest value.
bool pushes_address(const BasicBlock &b)
{
    for (const Instruction &i : b) {
        if (const auto *p = dyn_cast<PtrToIntInst>(&i))
            if (isa<Function>(p->getOperand(0)->stripPointerCasts())) return true;
        for (const Value *op : i.operands())
            if (proc_address(op)) return true;
    }
    return false;
}

// A guest jump: `musttail call @proc(cpu); ret void`, passing the caller's own CPU state,
// in a block that pushes no return address.
Function *jump_target(Instruction &i)
{
    auto *ci = dyn_cast<CallInst>(&i);
    if (!ci || !ci->isMustTailCall()) return nullptr;
    auto *g = dyn_cast<Function>(ci->getCalledOperand()->stripPointerCasts());
    if (!g || !is_proc(*g) || ci->arg_size() != 1 || ci->getArgOperand(0) != ci->getFunction()->getArg(0))
        return nullptr;
    auto *r = dyn_cast_or_null<ReturnInst>(ci->getNextNode());
    if (!r || r->getReturnValue() || pushes_address(*ci->getParent())) return nullptr;
    return g;
}

size_t size_of(const Function &f)
{
    size_t n = 0;
    for (const BasicBlock &b : f) n += b.size();
    return n;
}

struct MergeProcs : PassInfoMixin<MergeProcs> {
    PreservedAnalyses run(Module &m, ModuleAnalysisManager &)
    {
        // A proc can be copied when it is local and its only uses are guest jumps to it.
        DenseSet<Function *> copyable;
        for (Function &g : m) {
            if (!is_proc(g) || !g.hasLocalLinkage() || g.use_empty()) continue;
            bool ok = true;
            for (Use &u : g.uses()) {
                auto *ci = dyn_cast<CallInst>(u.getUser());
                if (!ci || &u != &ci->getCalledOperandUse() || jump_target(*ci) != &g) { ok = false; break; }
            }
            if (ok) copyable.insert(&g);
        }
        std::deque<Function *> roots;
        DenseSet<Function *> is_root;
        for (Function &f : m)
            if (is_proc(f) && !copyable.count(&f)) roots.push_back(&f), is_root.insert(&f);
        unsigned long joined = 0, copied = 0, split = 0;
        while (!roots.empty()) {
            Function *e = roots.front();
            roots.pop_front();
            size_t budget = size_of(*e);
            DenseMap<Function *, BasicBlock *> copy_of;  // a copied proc's entry block in e
            SmallVector<BasicBlock *, 64> scan;
            for (BasicBlock &b : *e) scan.push_back(&b);
            BasicBlock &entry = e->getEntryBlock();
            while (!scan.empty()) {
                BasicBlock *b = scan.pop_back_val();
                Instruction *t = b->getTerminator();
                auto *ci = t ? dyn_cast_or_null<CallInst>(t->getPrevNode()) : nullptr;
                Function *g = ci ? jump_target(*ci) : nullptr;
                if (!g || !copyable.count(g) || is_root.count(g)) continue;
                BasicBlock *to = copy_of.lookup(g);
                if (!to) {
                    size_t n = size_of(*g);
                    if (budget + n > MERGE_BUDGET) {  // too big here: g gets copies of its own
                        if (!is_root.count(g)) roots.push_back(g), is_root.insert(g), split++;
                        continue;
                    }
                    budget += n;
                    ValueToValueMapTy vmap;
                    vmap[g->getArg(0)] = e->getArg(0);
                    SmallVector<BasicBlock *, 16> made;
                    for (BasicBlock &gb : *g) {
                        BasicBlock *nb = CloneBasicBlock(&gb, vmap, "", e);
                        vmap[&gb] = nb;
                        made.push_back(nb);
                    }
                    for (BasicBlock *nb : made)
                        for (Instruction &i : *nb)
                            RemapInstruction(&i, vmap, RF_NoModuleLevelChanges | RF_IgnoreMissingLocals);
                    to = made[0];
                    // The copy's stack slots go to the proc's entry, so a loop does not grow the stack.
                    for (auto it = to->begin(); it != to->end();) {
                        Instruction &i = *it++;
                        if (auto *a = dyn_cast<AllocaInst>(&i))
                            if (isa<ConstantInt>(a->getArraySize())) a->moveBefore(entry.getFirstInsertionPt());
                    }
                    copy_of[g] = to;
                    copied++;
                    for (BasicBlock *nb : made) scan.push_back(nb);
                }
                t->eraseFromParent();
                ci->eraseFromParent();
                UncondBrInst::Create(to, b);
                joined++;
            }
        }
        if (getenv("BL_MERGE_STATS"))
            errs() << "[merge] " << m.getName() << ": " << copyable.size() << " procs copyable, " << joined
                   << " jumps made branches, " << copied << " copies, " << split << " procs over budget\n";
        return PreservedAnalyses::none();
    }
};

}  // namespace

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo()
{
    return {LLVM_PLUGIN_API_VERSION, "bl-merge-procs", "1", [](PassBuilder &pb) {
                pb.registerPipelineParsingCallback(
                    [](StringRef name, ModulePassManager &mpm, ArrayRef<PassBuilder::PipelineElement>) {
                        if (name != "bl-merge-procs") return false;
                        mpm.addPass(MergeProcs());
                        return true;
                    });
            }};
}
