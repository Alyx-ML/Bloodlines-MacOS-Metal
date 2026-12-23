// opt plugin (recompile_module.sh): tells LLVM that the translated code's guest memory
// and its CPU state never overlap, so opt can keep registers (esp, the x87 stack, ...) in
// host registers across stores to guest memory instead of reloading them after each.
//
// Each load and store in the module gets scoped alias metadata:
//   - through the CPU state: an address based on a function's `cpu` argument (the
//     translated procs, and SR's x87 helpers linked into each module);
//   - guest memory: an inttoptr of an address computed from registers (guest pointer plus
//     the pointer offset), or a guest data segment global.
// Addresses computed from a call's result stay untagged (may alias anything): SR's
// x87_fst_double and friends return a guest pointer into the CPU state itself.
//   opt -load-pass-plugin=sr_alias.dylib -passes='bl-guest-alias,default<O2>' ...
#include "llvm/Analysis/ValueTracking.h"
#include "llvm/ADT/DenseMap.h"
#include "llvm/IR/Constants.h"
#include "llvm/IR/Operator.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/MDBuilder.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/PassManager.h"
#include "llvm/Passes/PassBuilder.h"
#include "llvm/Plugins/PassPlugin.h"
#include "llvm/Support/raw_ostream.h"

#include <cstdlib>

using namespace llvm;

namespace {

enum Kind { Unknown, Cpu, Guest };

// Whether an integer address was computed (through arithmetic) from a call's result.
// memo: per function, values already seen (a value in progress counts as not: a cycle
// through PHIs brings in nothing its other operands do not).
bool from_call(const Value *v, int depth, DenseMap<const Value *, bool> &memo)
{
    if (isa<CallBase>(v)) return true;
    const auto *i = dyn_cast<Instruction>(v);
    if (!i) return false;  // arguments, constants
    auto it = memo.find(v);
    if (it != memo.end()) return it->second;
    if (depth > 256) return true;  // too deep to tell: be safe
    memo[v] = false;
    bool r;
    switch (i->getOpcode()) {
    case Instruction::Add: case Instruction::Sub: case Instruction::Or: case Instruction::And:
    case Instruction::Xor: case Instruction::Shl: case Instruction::LShr: case Instruction::AShr:
    case Instruction::Mul: case Instruction::ZExt: case Instruction::SExt: case Instruction::Trunc:
    case Instruction::PHI: case Instruction::Select:
        r = false;
        for (const Value *op : i->operands())
            if (from_call(op, depth + 1, memo)) { r = true; break; }
        break;
    case Instruction::Load:
        // A register or the pointer offset from the CPU state, or a value from guest
        // memory: the x87 helpers' pointers are used straight from the call, never
        // stored first (the translator keeps them in its temporaries).
        r = false;
        break;
    case Instruction::PtrToInt:  // a guest data segment's address (tables)
        r = !isa<GlobalValue>(i->getOperand(0)->stripPointerCasts());
        break;
    default:
        r = true;
    }
    return memo[v] = r;
}

Kind classify(Value *ptr, const Argument *cpu, DenseMap<const Value *, bool> &memo)
{
    Value *base = ptr->stripPointerCasts();
    // Through GEPs to the base.
    for (int i = 0; i < 16; i++) {
        if (auto *g = dyn_cast<GEPOperator>(base)) base = g->getPointerOperand()->stripPointerCasts();
        else break;
    }
    if (cpu && base == cpu) return Cpu;
    if (auto *c = dyn_cast<IntToPtrInst>(base)) return from_call(c->getOperand(0), 0, memo) ? Unknown : Guest;
    if (auto *ce = dyn_cast<ConstantExpr>(base))
        if (ce->getOpcode() == Instruction::IntToPtr) return Guest;
    if (auto *gv = dyn_cast<GlobalVariable>(base))
        if (gv->getName().starts_with("loc_")) return Guest;
    return Unknown;
}

struct GuestAlias : PassInfoMixin<GuestAlias> {
    PreservedAnalyses run(Module &m, ModuleAnalysisManager &)
    {
        MDBuilder mb(m.getContext());
        MDNode *domain = mb.createAnonymousAliasScopeDomain("bl");
        MDNode *cpu_scope = mb.createAnonymousAliasScope(domain, "cpu");
        MDNode *guest_scope = mb.createAnonymousAliasScope(domain, "guest");
        MDNode *cpu_list = MDNode::get(m.getContext(), {cpu_scope});
        MDNode *guest_list = MDNode::get(m.getContext(), {guest_scope});
        // SR's x87 helpers (linked into each module) are compiled for the M1 baseline; the translated
        // procs carry no target, and LLVM will not inline across the difference. Give the
        // procs the helpers' target, and drop the helpers' stack protector, which inlining
        // would spread to every proc.
        Attribute cpu_attr, features;
        for (Function &f : m)
            if (!f.isDeclaration() && f.getName().starts_with("x87_") && f.hasFnAttribute("target-cpu")) {
                cpu_attr = f.getFnAttribute("target-cpu"), features = f.getFnAttribute("target-features");
                break;
            }
        for (Function &f : m) {
            if (f.isDeclaration()) continue;
            if (f.getName().starts_with("x87_")) {
                f.removeFnAttr(Attribute::StackProtect);
                f.removeFnAttr(Attribute::StackProtectStrong);
                f.removeFnAttr(Attribute::StackProtectReq);
                f.removeFnAttr("tune-cpu");
            } else if (cpu_attr.isValid() && !f.hasFnAttribute("target-cpu")) {
                f.addFnAttr(cpu_attr);
                if (features.isValid()) f.addFnAttr(features);
            }
        }
        unsigned long counts[3] = {0, 0, 0};
        for (Function &f : m) {
            if (f.isDeclaration()) continue;
            const Argument *cpu = nullptr;
            if (f.arg_size() > 0 && f.getArg(0)->getType()->isPointerTy() &&
                (f.getArg(0)->getName() == "cpu" || f.getName().starts_with("x87_")))
                cpu = f.getArg(0);
            DenseMap<const Value *, bool> memo;
            for (BasicBlock &b : f)
                for (Instruction &i : b) {
                    Value *ptr = nullptr;
                    if (auto *l = dyn_cast<LoadInst>(&i)) ptr = l->getPointerOperand();
                    else if (auto *s = dyn_cast<StoreInst>(&i)) ptr = s->getPointerOperand();
                    else continue;
                    Kind k = classify(ptr, cpu, memo);
                    counts[k]++;
                    static int shown;
                    if (k == Unknown && getenv("BL_ALIAS_STATS") && *getenv("BL_ALIAS_STATS") == '2' && shown++ < 12)
                        errs() << "[guest-alias] untagged in " << f.getName() << ":" << i << "  base"
                               << *getUnderlyingObject(ptr) << "\n";
                    if (k == Cpu) {
                        i.setMetadata(LLVMContext::MD_alias_scope, cpu_list);
                        i.setMetadata(LLVMContext::MD_noalias, guest_list);
                    } else if (k == Guest) {
                        i.setMetadata(LLVMContext::MD_alias_scope, guest_list);
                        i.setMetadata(LLVMContext::MD_noalias, cpu_list);
                    }
                }
        }
        if (getenv("BL_ALIAS_STATS"))
            errs() << "[guest-alias] " << m.getName() << ": " << counts[Cpu] << " cpu, " << counts[Guest]
                   << " guest, " << counts[Unknown] << " untagged\n";
        return PreservedAnalyses::none();
    }
};

}  // namespace

extern "C" LLVM_ATTRIBUTE_WEAK PassPluginLibraryInfo llvmGetPassPluginInfo()
{
    return {LLVM_PLUGIN_API_VERSION, "bl-guest-alias", "1", [](PassBuilder &pb) {
                pb.registerPipelineParsingCallback(
                    [](StringRef name, ModulePassManager &mpm, ArrayRef<PassBuilder::PipelineElement>) {
                        if (name != "bl-guest-alias") return false;
                        mpm.addPass(GuestAlias());
                        return true;
                    });
            }};
}
