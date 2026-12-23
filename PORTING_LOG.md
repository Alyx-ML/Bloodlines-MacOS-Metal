# Bloodlines → Apple silicon (static recompilation) — porting log

## 2026-10-22 — Milestone 1: Identify (survey only)

Install: GOG 1.2 with Unofficial Patch (Werner Spahl). macOS 27.2, arm64, Xcode beta.

### Verified
- 27 PE32 (i386, MSVC) modules, ~11.7 MB of x86 code in total. Largest:
  `Vampire/dlls/vampire.dll` 4.3 MB, `cl_dlls/client.dll` 1.9 MB, `engine.dll` 1.5 MB,
  `vphysics.dll` 0.8 MB, `vampire_python21.dll` 0.45 MB, `StudioRender.dll` 0.4 MB.
- Every module checked has a `.reloc` section and no TLS directory. Many share image
  base 0x10000000, so each module needs its own fixed base inside the 32-bit guest window.
- `vampire.exe.12` has `stxt774`/`stxt371` sections (SecuROM remnant, no relocs): exclude.
  The GOG `Vampire.exe` (73 KB, sha256 prefix 15aff1c342de1df5) is clean.
- Modules are loaded at run time by name (`LoadLibrary` + `CreateInterface`):
  engine loads `cl_dlls\client.dll`, `cl_dlls\GameUI.dll`, `VPHYSICS.DLL`,
  `StudioRender.dll`, `materialsystem.dll`, `vaudio_miles.dll`, `dsound.dll`, game dll.
  The runtime needs a multi-module loader mapping these names to recompiled images.
- Graphics: only `d3d9.dll!Direct3DCreate9` is imported; everything else goes through
  COM vtables in `shaderapidx9.dll`. Shader paths: `stdshader_dx6/dx7` (fixed function)
  and `stdshader_dx8/dx9` (D3D9 shader bytecode, SM1.x–2.0). Metal shader converter
  takes DXIL only, so SM1–2 bytecode needs its own MSL translator.
- Other APIs: dinput8, winmm, wsock32/ws2_32, Miles (`Mss32.dll`, recompilable),
  Bink 1 (`binkw32.dll`), embedded Python 2.1 (`vampire_python21.dll`, imports 151 msvcrt fns).
- About 600 distinct Win32/CRT imports across all modules (kernel32 185, msvcrt 152,
  user32 98, winmm 45, gdi32 35, ...).
- Toolchain present: clang, cmake, ninja, python3. Missing: SR/SRW/llasm, LDC, Homebrew llvm + lld.

### Not verified
- Function/jump-table/vtable recovery coverage (no recompiler built yet).
- SSE/MMX/3DNow! usage per module (string hits only, e.g. vampire.dll mentions MMX/SSE).

### Proposed milestone order
0. Toolchain: build SR/SRW + llasm (LDC), Homebrew llvm + lld.
1. Pilot: recompile `zlib1.dll`, call its exports natively, compare output with system zlib.
2. Core modules (tier0, vstdlib, FileSystem_Stdio, launcher/loader) + multi-module loader;
   run to engine init headless.
3. All modules translated; imports implemented until the main menu loop runs on a null renderer.
4. D3D9 → Metal: dxlevel 70 fixed-function uber shader first, then SM1–2 bytecode → MSL.
5. Input (AppKit/GameController), audio (Miles over Core Audio), Bink video.
6. Package: runtime + converter only; player's own files converted on first launch.

## 2026-10-22 — Milestone 0: toolchain

### Verified
- Homebrew llvm 23.1.2, lld 23.1.2, ldc 1.43.0 were already installed.
- M-HT/SR at commit `ac690ddf3010bc3d2c875cb1b5e8da4f53a8d5b3` copied (without `.git`; the
  sandbox blocks writing `.git` inside the project) to `native/third_party/SR`, unmodified.
- `native/tools/build_tools.sh` builds `SRW` (llasm output mode, switched in a copy of
  `SR_defs.h`) and `llasm` into `native/build/tools/`. macOS needed a `<malloc.h>` shim
  (`native/tools/compat/`).

## 2026-10-22 — Milestone 1 pilot: zlib1.dll

Pipeline (`native/tools/recompile_module.sh <dll> <name>`, about 2 s for zlib1):
1. `fix_region_flags.py` runs SRW repeatedly. When SRW stops on flags that are live across
   a region start (MSVC reuses flags after a jump), it adds an `instruction_flags.sci`
   pair. When the producer `cmp` is fused with its own jcc, it replaces the region-start
   jcc with an llasm re-compare and seeds the jump target through `global_aliases.sci`.
2. `seed_code_pointers.py` finds code that SRW emitted as data (function pointers stored
   by immediate, e.g. zlib's `zcalloc`/`zcfree`) and adds it to
   `fixup_interpret_as_code.sci`. Steps 1–2 repeat until no new seeds appear (2 passes).
3. `gen_extern.py` renames imports to `imp_<name>` (avoids clashing with libc) and declares
   imports referenced only by address.
4. llasm `-m64 -ptrofs` → `opt -O2` / `llc -O2` for arm64-apple-macos14 → `build/zlib1/zlib1.o`.

Runtime (`native/runtime`, built by `native/tools/build_runtime.sh`): 4 GiB guest window
around the executable, guest heap (power-of-two free lists), guest CPU/stack, cdecl call
helper, fault reporter, SR's x86 helper C files, import thunks generated from
`runtime/imports.def` (malloc, free, _errno implemented; 15 others trap with their name).

### Verified
- `native/build/tests/zlib_pilot` (source `native/tests/zlib_pilot.c`), run headless:
  **81/81 checks passed** against macOS zlib 1.2.12 loaded with dlopen:
  zlibVersion = "1.2.1"; adler32 and crc32 on 7 buffer sizes; compress2 at levels 0–9 on
  text and random data, decompressed by macOS; macOS-compressed data decompressed by the
  guest; streaming inflate in 1000-byte input / 777-byte output slices, split mid-stream
  with inflateCopy, both streams finished and compared. Guest compressed bytes matched
  macOS zlib output in 18 of 20 cases (version differences are expected).
- Fixes needed for zlib1: 2 flag pairs (0x1000496a, 0x1000635e), 2 re-compares
  (0x10007408, 0x100076e4), 3 code seeds (0x10006d20, 0x10009140, 0x10009160).

### Not verified
- inflateBack (contains the 0x1000496a fix) and the gz* file functions were not called;
  their file imports trap. Whether the test hit the two re-compare branches was not traced.
- DllMain was not run (`_initterm`, `DisableThreadLibraryCalls` trap). There is no
  native→guest callback mechanism (`guest_invoke`) yet.
- Guest heap and CPU state are single-threaded.

### Known issues before multi-module work
- Translated procedures and exports are global symbols (`_adler32`, `_c_adler32`). Every
  Source DLL exports `CreateInterface`, so modules need per-module symbol prefixes.
- Imports are keyed by name only; per-DLL prefixes are needed once two DLLs export the
  same name.
- The heap gap after the executable is limited by the dyld shared cache at 0x180000000;
  the 1 GiB request currently fits, but the full game will need a planned layout.

## 2026-10-22 — Milestone 2: tier0, vstdlib, FileSystem_Stdio and a multi-module loader

Supported files are now pinned: `native/modules/hashes.txt` holds the SHA-256 of
zlib1, tier0, vstdlib and FileSystem_Stdio (GOG release; the copies in `Bin/` are
identical), and `recompile_module.sh` refuses anything else.

### What changed
- **Symbol names** (`tools/gen_extern.py`): every export becomes `<module>_<enc(name)>`
  (C entry `c_<module>_...`), where `enc` is injective and maps MSVC C++ names to
  identifiers (`_`→`__`, `?`→`_q`, `@`→`_a`, `$`→`_d`, others `_xHH`). Imports from a
  recompiled module (listed in `modules/modules.txt`) resolve at link time to the
  exporter's symbol; imports from system DLLs become `imp_<enc(name)>`. Each module also
  gets a generated `<module>_exports.c` that registers its export table and DllMain with
  the runtime loader. Generated files stay in `native/build/`.
- **Native → guest calls**: `bl_call_guest(cpu, guest_addr, cdecl|stdcall|thiscall, ...)`
  through a one-line llasm thunk (`runtime/llasm/invoke.llasm`). Each module's entry point
  is aliased as `<module>_DllEntry`.
- **SRW gaps handled by `tools/fix_region_flags.py`**, each replaced with llasm or a call
  into `runtime/bl_special.c`:
  - 80-bit `fld/fstp tbyte` (x87 stack holds doubles; values are rounded on load);
  - x87 instructions SRW lacks: fldl2e, fldl2t, fldpi, f2xm1, fscale, frndint, fxtract,
    fprem, fprem1, fpatan, fxam, ftst, fincstp, fdecstp;
  - `cpuid` (reports a Pentium 4 with FPU/TSC/CX8/CMOV and no MMX/SSE, so the game keeps
    to x87 paths) and `rdtsc` (1 GHz counter);
  - `jecxz`/`loop` and `bt/bts/btr/btc` on memory (a following CF jcc is folded in);
  - replaced instructions that fall through into a new region now close their procedure,
    and `daddr` of an exported proc uses its alias name.
- **Win32 layer** (`runtime/bl_kernel32.c`, `bl_thread.c`, `bl_loader.c`, `bl_format.c`,
  `bl_user32.c`): all 133 imports of the three DLLs. Files map `C:\VTMB\...` to the game
  directory; heap, VirtualAlloc, TLS, time, code pages (1252 as Latin-1), environment,
  module loader (LoadLibrary/GetProcAddress/GetModuleHandle over the registry), FS
  segment → per-thread TIB, real guest threads (own CPU, stack and TIB) with
  pthread-backed critical sections, events and atomic Interlocked calls. The guest heap
  and handle table are now locked. user32, advapi32 and ws2_32 are headless stubs:
  no windows, empty registry, socket send/recv trap.
- MSVC printf with guest varargs (`bl_format`) for `_vsnprintf`, `sprintf`, `wvsprintfA`.

Per-module fixes (from `build/<module>/srw-fix.log`):

| module | flag pairs | re-compares | instruction replacements | code seeds | CRT signatures |
|---|---|---|---|---|---|
| tier0 | 22 | 15 | 12 rdtsc, cpuid, fclex, jecxz | 24 | memcpy ×2 |
| vstdlib | 14 | 146 | 35 fld tbyte, 102 fstp tbyte, 3 ftst, f2xm1, fldl2e, frndint, fscale, fclex, jecxz | 8 | sqrt, log, memcpy ×2 |
| FileSystem_Stdio | 24 | 4 | bt, bts, fclex, jecxz | 23 | memcpy ×2 |

### Verified
- All three modules plus the runtime link into one arm64 executable with no
  unresolved symbols; cross-module imports (vstdlib→tier0, FileSystem_Stdio→tier0 and
  vstdlib) resolve to the translated exports.
- `native/build/tests/fs_smoke <game dir>` (source `native/tests/fs_smoke.c`), headless:
  tier0, vstdlib and FileSystem_Stdio DllMains succeed (static CRT start-up, `_initterm`
  constructors, FileSystem_Stdio's worker thread created suspended and resumed);
  `CreateInterface("VFileSystem005")` returns the filesystem; `AddSearchPath("C:\VTMB\Vampire",
  "GAME")`, then `Open`/`Size`/`Read`/`Close` return files byte-identical to the native read:
  `resource/trackerscheme.res` (58,639 bytes), `python/vamputil.py` (26,295),
  `resource/gameui_english.txt` (18,238). 7/7 checks each; 5 repeated runs passed.
- zlib pilot still passes under the new naming, now also running zlib1's DllMain:
  **82/82**.
- Unsupported files are refused (tested with vgui2.dll passed as tier0).

### Not verified
- Reading from `.vpk` packs: only loose files were read. The vtable slots used by the test
  (0 Open, 1 Close, 2 Read, 6 Size, 11 AddSearchPath) were identified from the module's
  own error strings and argument counts, not from headers; other slots are unnamed.
- 80-bit x87 precision is reduced to double in the vstdlib CRT's float formatting; printf
  output of floats was not compared with Windows.
- Thread safety is exercised by only one extra thread (FileSystem_Stdio's worker, which
  idles). `WaitForMultipleObjects`, thread exit codes and thread-handle reuse are untested.
- SEH: the TIB chain head is maintained, but `RaiseException`/`RtlUnwind` trap, so any
  guest exception stops the process.
- user32/advapi32 are stubs: tier0's assert dialog cannot show, registry reads find nothing.
- ws2_32 recv/recvfrom/send trap (used only by tier0's remote tooling).

### Next
Milestone 3: the remaining engine DLLs (engine, launcher, vgui2, MaterialSystem,
StudioRender, vphysics, client/server game DLLs, vampire_python21) through the same
pipeline, growing the Win32 layer from their traps, before the D3D9 → Metal work.

## 2026-10-22 — Milestone 3: remaining engine DLLs (in progress)

All 23 modules in `native/modules/modules.txt` are pinned by SHA-256 and go through the
same pipeline. 19 of them compile to arm64 objects: zlib1, tier0, vstdlib,
FileSystem_Stdio, launcher, MaterialSystem, StudioRender, stdshader_dx9, stdshader_dbg,
vgui2, vguimatsurface, vphysics, vaudio_miles, voice_miles, vampire_python21, Mss32,
binkw32, GameUI and msvcrt. msvcrt is the game's own copy, so the other modules use its
recompiled CRT. Still compiling at the time of writing: engine, client, vampire and
shaderapidx9. These four are large and have to be built one at a time to stay within memory.

### What changed
- **SRW patches** (`tools/srw-macos.patch`):
  - `rep cmpsd` calls runtime helpers.
  - `cmovcc r32, r/m32` is translated.
  - `cmp r32, [import]` is accepted (engine compares against PyInt_Type and similar).
  - Disassembly stops at the end of a section.
  - A code section extends past VirtualSize into its raw data, trimmed to the last
    non-zero byte. The Unofficial Patch's GameUI keeps code there.
- **Fixer** (`tools/fix_region_flags.py`):
  - Fused compares on 8- and 16-bit and high-byte operands.
  - 8-bit ALU, shift, rotate, `not`, `xchg` and one-operand `mul`/`imul`, when the flags
    are dead.
  - CRT helpers that return a result in ZF.
  - x87 register arithmetic (D8/DC/DE forms) and fnstenv/fldenv/fnsave/frstor.
  - SIMD: cpuid reports no MMX/SSE, so every SIMD instruction in a function becomes a
    `bl_simd_trap` call. Traps are placed only on instructions SRW is known to reach. A
    replacement on unreachable code made SRW emit it outside any proc (Mss32).
- **CRT signature scan** (`tools/crt_sigs.py`): relocations are looked up by bisection.
  The old linear scan took more than 30 minutes on client.dll. Hits on vgui2 and engine
  are unchanged.
- **Symbol names** (`tools/gen_extern.py`):
  - Exports that share an address (`define` aliases) resolve to the real symbol.
    Other modules importing them link through ld64 `-alias_list` files.
  - Stdcall-decorated exports (`_Foo@4`, which is all of Mss32 and binkw32) are also
    renamed under the undecorated name that SRW emits.
  - wsock32 ordinals use SRW's names.
- **Loader**: each module loads its recompiled imports, and runs their DllMains, before
  running its own DllMain.
- **Win32 layer**: 446 imports, 356 implemented, 90 still trap.
  - Headless user32 window manager (`runtime/bl_window.c`): classes, windows and their
    messages, a message queue, focus, cursor and painting stubs. The screen is 1024×768.
  - Wide-character kernel32 calls (`runtime/bl_kernel32w.c`).
  - winmm with no devices, dbghelp, ole32 init, and registry reads that find nothing.
  - gdi32 font handles that draw nothing.
  - Console, file mapping and TerminateThread fail cleanly.
  - Sockets fail after WSAStartup reports no network. DirectInput8Create returns E_FAIL.
- **SEH** (`runtime/bl_seh.c`):
  - RaiseException walks the fs:[0] handler chain.
  - RtlUnwind unwinds and unlinks handlers up to a target frame.
  - Translated code only uses tail calls. When a catch or __except block continues past a
    nested host → guest call, `bl_call_guest` therefore hands control back to the
    invocation whose guest esp matches, using setjmp/longjmp.

### Verified
- zlib pilot 82/82 and fs_smoke 7/7, with zlib1 now linked against the recompiled msvcrt.
- The 19 built modules and the runtime link into `native/build/tests/boot` with no
  unresolved symbols. That includes Mss32 and binkw32.
- The boot test runs headless (`tests/boot.c`: launcher's `LauncherMain` with
  `-window -dev`). The launcher, tier0, vstdlib, FileSystem_Stdio and MaterialSystem
  DllMains and start-up succeed. It stops at the launcher's own "Unable to load
  engine.dll" message box, because engine.dll is not built yet.

### Not verified
- SEH and C++ exceptions: the code builds but no guest exception has gone through it yet.
  A loop that throws continuously would leak a few host stack frames per throw until
  the outer call returns.
- Any code in the 19 modules beyond the start-up paths above.
- SIMD paths are trapped, not translated. They are only taken if cpuid reports SSE.
- No window, rendering, audio, input or networking. Those are stubs until the Metal and
  device milestones.

## 2026-10-23 — Milestone 3: all modules compile; build time cut

### What changed
- **SRW keeps going after a region error** (`tools/srw-macos.patch`, `SR_full.c`). It now
  reports every untranslatable instruction or flag problem in one run (exit codes
  5–7), instead of stopping at the first.
- **The fixer applies one fix per reported error, every run.** Errors at addresses an
  earlier fix in the same run already covers are skipped.
  - SIMD traps also cover the straight-line code before the error. That code is known to
    be decoded too: nothing jumps into it, and it is not an export or seeded code pointer.
  - After a clean SRW run, any trap emitted outside a procedure (on code SRW never
    reached) is dropped and SRW runs again.
- **Code generation runs in parallel.** `llvm-split` cuts the IR into one part per core,
  `opt` and `llc` run on all parts at once, and `ld -r` joins the results.
- **`tools/table_init_pointers.py`** rewrites llasm's `initialize_pointers` as two
  constant tables and a loop. The original was one basic block with up to 236,660
  stores, which made llc run for tens of minutes.

### Build times (whole module, this machine)
| module | before | now |
|---|---|---|
| tier0 | 38 SRW runs | 2 SRW runs, 13 s |
| MaterialSystem | ~480 SRW runs | 4 runs, 18 s |
| engine | not finished | 2 min 40 s |
| shaderapidx9 | hit the 5,000-iteration limit | 14 s |
| client | more than 20 min, unfinished | 87 s |
| vampire | not finished | 7 min |

Outputs are unchanged where they can be compared: tier0 still has 22 flag pairs and 15
re-compares, and MaterialSystem still has 14 flag pairs and 466 re-compares.

### Verified
- All 23 modules plus the runtime link into `build/tests/boot` with no unresolved symbols.
- The boot test, headless, gets through the launcher and engine.dll load and
  initialisation to shader-system start-up. It stops in shaderapidx9 at the first
  Direct3D call, `d3d9!Direct3DCreate9`, about 1 s after start.

### Not verified
- zlib 82/82 and fs_smoke were not rerun after the codegen split.
- Nothing has rendered yet. The next milestone is D3D9 on Metal.

## 2026-10-23 — Milestones 5–6: frame loop reached; D3D9 on Metal draws the main menu

### Runtime imports added to reach the frame loop
- **DirectInput 8** (`runtime/d3d9/dinput8.c`, COM interfaces in `com.def`): system
  keyboard and mouse with immediate and buffered data. The old stub returned E_FAIL,
  which made `CreateGameWindow` fail and the engine quit silently after the splash.
- **Anonymous pipes** (`CreatePipe`, `PeekNamedPipe`, `DuplicateHandle`): Troika's Python
  sends its stdout through one.
- **`GetProfileStringA`** returns the caller's default.

### Renderer
- `runtime/d3d9/d3d9_shader.c` translates D3D9 shader bytecode (vs_1_1 to vs_2_x,
  ps_1_1 to ps_2_x) to MSL. All 898 shaders the game creates up to the menu translate
  and compile (`tests/shader_test.m` on the dumped set).
- `runtime/d3d9/metal_render.m` replaces the null renderer. It covers textures
  (including DXT), vertex declarations and FVF, pipeline, depth and sampler state
  caches, clears, draws, StretchRect and frame dumps to PNG (`BL_DUMP_FRAME`).
- `runtime/bl_cocoa.m` provides an NSWindow with a CAMetalLayer and the event pump.
  It is used only with `BL_WINDOW=1`.

### Bugs fixed
- **The CPU state was outside the guest window.** SR's `x87_fstp_double` returns `&ST0`
  as a 32-bit guest pointer. The `_cpu` struct came from `calloc`, so when ASLR put it
  above the window the pointer was truncated. That caused random faults, for example
  in tier0's CRT FDIV check. `bl_cpu_new` now allocates it from the guest heap.
- **Guest stacks now have a guard.** The main thread's stack is the first heap block,
  directly above the executable's `__DATA`. An overflow wrote into translated data for
  64 MB before it faulted. Each stack now has a 64 KiB PROT_NONE guard, and the crash
  report says "guest stack overflow".
- **Data past the import directory, and section slack.** The Unofficial Patch keeps
  engine.dll's resolution whitelist at 0x20195dd0, which is past `.rdata`'s VirtualSize
  and after the import directory. SRW stops a section's data at the import directory
  and mistranslated the reference as `loc_20001000`. The engine therefore rejected
  every display mode, set its screen size to garbage (2x177), and the menu's particle
  view got a 3x177 viewport. Two new pipeline steps fix this:
  - `tools/widen_sections.py` widens VirtualSize to SizeOfRawData in the analysis copy,
    as the Windows loader maps it.
  - `tools/append_section_tail.py` appends the missing bytes, with labels and
    relocated pointers.
  The engine now picks 800x600 and the menu renders.

### Tooling
- `CODEGEN_ONLY=1 recompile_module.sh` redoes only opt and llc, in about 10 s for
  engine. A full engine run, including SRW, takes about 2 min.
- Translated procs are `internal` rather than `private`, so `loc_<VA>` symbols survive
  for traces.
- The crash report adds the offset from the load address, the guest heap range, the
  thread's stack and esp, and host and guest backtraces.
- `BL_IMPORT_TRACE`, `BL_BACKTRACE_AT=dll!name`, `BL_COM_BT=Iface::Method`,
  `BL_VIEWPORT_WATCH`, `BL_D3D_TRACE`, `BL_DRAW_STATS` and `BL_DRAW_DUMP` are
  available for debugging.
- `recompile_module.sh` now makes the DLL path absolute. A relative path used to delete
  the module's outputs and then fail at the copy.

### Verified
- Headless: the main menu (logo, background and the New Game, Load Game, Options and
  Quit buttons) renders at 800x600 in the frame-300 PNG dump.
- 6 of 6 runs of 600 frames and 10 of 10 runs of 300 frames exit cleanly. Before the
  fixes, about 1 run in 3 crashed.

### Not verified
- Only engine.dll was re-translated with the new section steps. Other Unofficial
  Patch modules may reference slack data too; they need a full re-run.
- Fixed-function draws are skipped (one draw on the menu).
- The window path (`BL_WINDOW=1`), input, audio, video and in-game rendering have not
  been run.
- SEH, zlib and fs_smoke have not been rerun since these changes.

## 2026-10-23 — Window run; New Game reaches character creation

### Verified
- `BL_WINDOW=1` opens a Cocoa window. The menu is clickable and New Game loads
  `sp_genesisdevice_1`.
- Headless, `+map sp_genesisdevice_1` runs 1500 frames without a crash. The frame-1400
  dump shows the character-creation screen, with text drawn by the new GDI code.

### Fixed
- **Guest heap.** It now takes every free range of 64 MiB or more in the 4 GiB window
  (1.6 GB in 4 to 7 ranges; it was a single 512 MiB to 1 GiB block). Size classes step
  in quarters between powers of two, so at most 25% is wasted; before, sizes doubled.
  Map load uses about 700 to 850 MiB.
- **SRW code-section data layout** (`tools/srw-layout.patch`). SRW left instruction
  bytes out of a code section's data, so jump tables were packed together and SRW's
  `dalign` moved unaligned ones. Tables indexed relative to a label then read the
  wrong bytes; msvcrt's memmove uses negative indices. Gaps are now filled with the
  original bytes and no `dalign` is emitted in code sections, so every label keeps
  its section offset. Only msvcrt has been re-translated with this so far.
- **msvcrt memcpy and memmove** (`modules/msvcrt/instruction_replacements.manual.sci`).
  Four jump tables whose base address SRW decoded as code are replaced. Two now index
  from the neighbouring labelled table; the other two branch on the index directly.
  This fixed the crash when Python writes to its stdout pipe.
- **CRT ZF auto-fix** (`fix_region_flags.py`). When the caller set edx with
  `lea edx, [esp+N]`, the operand is now read through esp. `_CIacos` enters the same
  tail directly, with edx unset, which crashed StudioRender at map load. Only
  StudioRender has been re-translated; 14 other modules have the old form.
- **gdi32 text** (`runtime/bl_gdi.c`, on Core Text). Adds memory DCs, CreateFontA,
  DIB sections, text metrics, ABC widths, `GetGlyphOutlineA` (GGO_GRAY8_BITMAP) and
  `ExtTextOutA`/`ExtTextOutW`, which is what vguimatsurface's Win32Font uses.

### Not verified
- The other modules have not been re-translated with the layout patch or the ZF fix.
- The game's own fonts (for example "Dominican") are not registered, so they fail
  and the game falls back to others.
- Python reports "SystemError: error return without exception set" once at map load.
- Audio (`dsound.dll`, Miles `.asi`), video and fixed-function draws are missing.

## 2026-10-23 — Every module re-translated with the new pipeline

- New script `tools/rebuild_all.sh <game dir> [module ...]` runs the full pipeline
  (SRW included) per module. It takes each DLL from the file under the game directory
  that matches the pinned SHA-256, and writes logs to `build/logs/<module>.log`.
- `append_section_tail.py` now drops the label SRW puts at the end of a widened
  section when the next segment, code or data, starts with the same label. That
  collision broke tier0 and binkw32.
- All 26 modules were rebuilt with the layout patch, section widening, the tail data
  step and the CRT ZF fix, in about 17 minutes. The longest were vampire at 524 s,
  engine at 182 s and client at 103 s; most others took under 30 s.

### Verified
- After relinking, the menu passes 3 of 3 runs of 600 frames, and
  `+map sp_genesisdevice_1` passes 1500 frames. Character creation renders as before.
- The previous windowed session ran about 9,200 frames and exited without a crash.

### Not verified
- `zlib_pilot` and `fs_smoke` were not relinked or rerun.
- The Python "SystemError: error return without exception set" at map load is still
  there.


## 2026-10-23 — Input fixes and trace

User reported controls not working properly. Changes:
- The cursor is now kept in screen coordinates. The game centres it at 512,384 on the 1024x768 virtual screen, so its window is offset; before, GetCursorPos returned client coordinates and menu clicks landed off by the window offset.
- Mouse capture: when the game hides the cursor (SetCursor(NULL) or a negative ShowCursor count) or holds the DirectInput mouse exclusively, the window hides the pointer, freezes it, and moves the virtual cursor by relative motion only. The game's SetCursorPos recentring then yields real deltas. Before, nothing ever captured the mouse and absolute positions broke mouse look.
- WM_MOUSEMOVE is coalesced and the message queue is 1024 entries, so fast mouse motion no longer drops key messages.
- GetKeyState returns real key state (it always returned 0); vgui2 and tier0 use it.
- Sub-pixel mouse deltas are accumulated instead of truncated.
- `BL_INPUT_TRACE=1` logs DirectInput setup and acquisition, cursor calls, key events and dropped events.

Verified: the build is clean, the game boots to the menu with the Metal HUD, and key and mouse events reach the trace. The menu does not create DirectInput devices; it uses window messages. Not verified: in-game mouse look and movement, and whether menu clicks now line up.

## 2026-10-23 — Map-load messages, scaled StretchRect

- The Python `SystemError: error return without exception set` at map load is the original game's behaviour, not a translation fault. The game evaluates `__main__.ccmd.createplayer` (traced with lldb breakpoints on `PyRun_String`). The engine's `ccmd` type has its getattr at 0x200da640, which queues the console command and returns NULL without setting an exception, so Python 2.1 raises SystemError after the command has been queued. The `NameError: sp_genesisdevice_1_patch` comes from the Unofficial Patch calling a per-map hook that this map does not define.
- The "Couldn't create bitmap font" warnings are for faces with no prebuilt `materials/fonts/*.fnt` in the VPKs. vguimatsurface falls back to GDI fonts, which the Core Text path renders. This matches Windows behaviour.
- StretchRect with differing source and destination sizes now draws the source rectangle into the destination viewport with a sampling pass: linear filtering unless D3DTEXF_POINT, and a temporary copy when the source and destination are the same texture. It used to copy only the overlap.
- Fixed-function draws: one draw with no shaders and FVF 0 in a 1500-frame map run, so none worth implementing yet. The log now counts them.

Verified: headless `+map sp_genesisdevice_1` for 1500 frames, exit 0, no scaled-StretchRect warning; frame 1400 shows the character-creation screen rendered correctly. Not verified: in-world scenes that use the scaled copy (bloom, refraction).

## 2026-10-23 — Audio: DirectSound on Core Audio, MMX emulation, Miles MP3 provider

- `runtime/d3d9/dsound.c`: DirectSound as a module registered under the name `dsound.dll`, so the engine's and Miles' `LoadLibrary("dsound.dll")` calls find it. Its exports are import thunks (`DirectSoundCreate`, `DirectSoundEnumerateA`, and `DirectSoundCaptureCreate`, which fails because there is no voice chat). All buffers are software; one mixer resamples every playing buffer (linear interpolation, DirectSound volume and pan) to 44.1 kHz float stereo. With `BL_WINDOW` or `BL_AUDIO=1` the mix goes to the default output through an AudioUnit; otherwise a thread mixes into nothing at the same rate, so play cursors still advance in headless runs. `BL_AUDIO_TRACE=1` logs buffer setup and the peak level of each second.
- The engine (CAudioDirectSound) uses one primary buffer (set to 44.1 kHz 16-bit stereo) and one 64 KB secondary buffer it streams into.
- Once sound initialised, vaudio_miles crashed calling an MP3 decoder function through a garbage pointer: Miles gets the decoder from the `mssmp3.asi` provider, which was not translated. `mssmp3` is now a recompiled module (hash pinned; `rebuild_all.sh` also finds `.asi` files; the loader treats `name.asi` like `name.dll`). `mssvoice.asi` (voice-chat codec) fails in SRW ("output not found") and is left out.
- The engine's sound mixer (Mix16Mono variants at 0x201369f0 to 0x20136e97) uses MMX without checking cpuid. `fix_region_flags.py` now emits each MMX instruction of such functions as a call to `bl_mmx` (`runtime/bl_special.c`), an interpreter for the integer MMX set with per-thread registers, instead of `bl_simd_trap`. 68 instructions in the engine. cpuid-gated SSE/3DNow code still traps.

Verified: headless menu and `+map` runs exit 0; at the menu the mixer outputs a non-silent signal (peak about 0.06 to 0.09) from the engine's secondary buffer; the window run opens the AudioUnit. Not verified: whether it sounds right (a listening test), Miles-played streams (dialogue, music through vaudio_miles), and Bink video audio.

Also seen: the previous windowed session aborted on a Metal pixel-shader compile failure. The terminal showed the generated MSL but the log was overwritten by the next run, so the failing shader is not known yet.

## 2026-10-23 — Shader compile crash

- Cause: the ps_1_x co-issue temporaries were numbered per co-issued pair (`_co0`, `_co1`), so a shader with two co-issued pairs declared `_co0` twice and Metal rejected it ("redefinition of '_co0'"). Both windowed crashes were this; the second window log confirms it. Temporaries are now numbered across the whole shader.
- Test coverage: `vpk_shaders.py` and `vcs_split.py` (session scratch, not in the repo because they write game data) extracted every combo from the game's `shaders/*.vcs` in the VPKs: 4520 distinct shaders. `tests/shader_test.m` now compiles each one in five variants (default, cube/uint, volume/sint, projected 3 and 4) with the renderer's compile options. Before the fix 30 of 22600 failed, all with this error; after the fix 0 fail.
- A shader that fails to translate or compile no longer ends the game: it is logged once with its MSL, and its draws are skipped. The same applies to pipeline creation.
- Window runs now log to `build/analysis/window-<time>.log`, so a crash log survives the next launch.

Verified: shader_test 22600 compiled, 0 failed; headless `+map` for 1500 frames, exit 0. Not verified: the scene that triggered it, in the window.

## 2026-10-23 — Fixed-function stages

- Draws without a pixel shader now get one generated from the texture stage states (`d3d_ff_ps_msl`): the COLOROP/ALPHAOP cascade with its arguments (diffuse, current, texture, TFACTOR, specular, temp; complement and alpha-replicate), RESULTARG, TEXCOORDINDEX, projected coordinates, SPECULARENABLE, then the same alpha test and fog as translated shaders. Ops 2–16, 18–21 and 24–26 are supported; others are logged and the draw skipped. Shaders are cached per stage-state key. `BL_FF_TRACE=1` prints each new key.
- Draws without a vertex shader get one from the declaration (`d3d_ff_vs_msl`): untransformed positions use WORLD·VIEW·PROJECTION, POSITIONT uses the viewport and RHW; diffuse and specular pass through (white and black when absent). There is no fixed-function lighting, fog or texture transform yet.
- Vertex shaders that never write oD0 now output white diffuse instead of black, which is what wined3d does for vs_1/vs_2.
- `BL_FF_HIGHLIGHT=1` paints fixed-function pixel output magenta (alpha kept) to find these draws.

What the draws are in `sp_theatre`: two world-space draws without shaders per frame (an 8-triangle sky/cloud quad with a 256x256 texture, and a 4-triangle DXT5 sprite), both alpha-blended and faint. Then about 22 per frame with a vertex shader and no pixel shader, which render character silhouettes into 256x256 tiles of a 1024x1024 shadow texture.

The shadow texture stays black, so no character shadows show. The shadow vertex shader computes its colour as `dot(c42.xyz, worldpos) * c43 + c44`. The game sets c43 = -0.0083 and c44 = -17.6, so the result saturates to 0. Painting the shadow pass magenta makes green shadows appear under the NPC, which shows the receiving side works. Whether those constants are wrong because of a translation fault in the engine's math is not known; it may share a cause with the NPC rendering black.

Verified: headless `+map sp_theatre` for 1200 frames, exit 0, no skipped draws; frame 1150 dumped with and without highlight. Not verified: lit fixed-function geometry (none seen), menus or other maps in the window.

## 2026-10-23 — x87 store translation bug (black models)

**Cause.** NPCs rendered almost black because the model ambient cube (vertex constants c21–c26) held denormals such as 1.08e-42. Those values looked like integers (772, 726, 463) but were tiny floats. The chain behind it:
- StudioRender passes the engine's six colours through unchanged.
- The engine computes them in `0x200AB5B0` by tracing 162 rays and sampling the lightmap at each hit (`0x20077C70`).
- Each sample is `byte * power2_n[exponent] * lightstyle`.
- The `power2_n` table (0x20FFA480, 256 floats, meant to be 2^(i-128)/255) held 4, 8, … 1024 as raw integers.

**Translator bug.** SRW translated `fstp dword [esi*4+table]` as `FSTP_FLOAT` (value in tmp0), then computed the scaled index with `shl tmp0, esi, 2`, then stored tmp0. So every x87 store to a `[base + index*scale]` address wrote index*scale instead of the value. The 64-bit variants already copied tmp0 to tmp1/tmp2 first.

**Fix.** `tools/srw-x87-store.patch` (applied by `build_tools.sh`) makes FST/FSTP m32, FIST/FISTP m32/m16 and FNSTSW/FNSTCW m16 move the value to tmp1 before the address calculation. A scan of the old llasm found 95 affected stores, all `fst`/`fstp` with a scaled index:

| Module | Affected stores |
|---|---|
| client | 13 |
| vampire | 13 |
| mssmp3 | 11 |
| MaterialSystem | 9 |
| engine | 6 |
| StudioRender | 6 |
| shaderapidx9 | 6 |
| vphysics | 6 |
| stdshader_* | 5 each |

In the engine they are the mathlib tables: `power2_n`, the gamma and linear-to-texture tables at 0x20FF9760–0x20FFA890, and one at 0x20D5E47C.

**Rebuilt:** engine, StudioRender, MaterialSystem, shaderapidx9, stdshader_dbg/dx6/dx7/dx8/dx9 (about 4 min in total). **Not rebuilt yet:** client, vampire, vphysics and mssmp3, which still carry the bug.

**Result** at frame 1150 of `sp_theatre`:
- The table now reads 2^(i-128)/255.
- The ambient cube on the NPC's draw is about 0.01–0.02 linear, and the NPC shows shading instead of a black silhouette (head about 15/255 instead of 8).
- The sky glow appears.
- That brightness matches a hand calculation from the shader and its constants (two point lights with 1/d² falloff plus the ambient, gamma 1/2.2, overbright x2). The map's lighting lump really is dark (median luxel about 0.009 linear).
- The game's gamma ramp is identity, so not applying it at present changes nothing.
- The shadow-pass colour constants changed too (c43/c44 now about -0.002/-4.6). Shadows are still faint or invisible.

Verified: headless `+map sp_theatre` for 1151 frames, exit 0; frame dump compared before and after. Not verified: whether NPC brightness now matches the original game (no reference capture), shadows, and the modules not yet rebuilt.

Follow-up, same day: rebuilt the last four modules with the patched SRW:

| Module | Rebuild time |
|---|---|
| mssmp3 | 4 s |
| vphysics | 36 s |
| client | 108 s |
| vampire | 537 s |
| Total | 11.5 min |

The scan now finds no x87 store with a scaled index writing tmp0 in any module. Headless `+map sp_theatre` for 1500 frames exits 0 with no traps or Metal errors. Frame 1150 looks the same as after the first rebuild: NPC head about 15/255. Frame 1500 now has 98 draws where it had 45. The game DLL's table fixes probably changed what happens later in the scene; this is not yet checked.

## 2026-10-23 — x87 condition codes cleared by fst (white lightmaps, faint shadows)

**Symptom.** Character shadows were missing and NPCs looked much darker than the street around them.

**What the shadow path showed.**
- The shadow atlas (1024x1024 render target) holds correct caster silhouettes with the bottom/top gradient.
- The receiver decals land in the right place and sample that atlas, which `BL_SHADOW_SHOW=1` confirmed.
- The darkening was only 1–2/255, because the shadow colours come from the same per-light intensities as model lighting. Those intensities were low, so the shadows were too.

**Real cause.** Every lightmap page was solid 255 (`BL_TEX_STATS`; `BL_LOCK_TRAP` showed every lightmap update writing 255). So the world was effectively fullbright, while models and shadows got the real, dim light.

MaterialSystem builds its linear-to-lightmap table (0x10050D68) like this:

```
fcom  dword [1.0]
fst   dword [esi*4+table]
fnstsw ax
test  ah, 0x41
jnz   keep
mov   dword [esi*4+table], 1.0     ; clamp
```

SR's `x87_fst_float` (and fst_double, fst_st, fxch, fchs, fabs, the arithmetic helpers and fldcw) ran `CLEAR_X87_FLAGS`, which zeroed C0–C3. The `fnstsw` then read "greater" for every entry, so the whole table clamped to 1.0. Real x87 hardware leaves the condition codes alone across these instructions, and MSVC relies on that.

**Fix.** `tools/sr-x87-flags.patch` makes `CLEAR_X87_FLAGS` a no-op. `tools/build_runtime.sh` now copies SR's helper sources to `build/runtime/sr-src` and patches them before compiling. The helpers live in the runtime, so no game module needed recompiling (runtime and link: under a minute).

**Result** (headless `+map sp_theatre`):
- Lightmaps now vary. The scene has the proper night look: lit windows, street lamps, dark sky.
- The player now starts facing another way, and the draw count at frame 1100 is 126. The fixed comparisons change game logic too, since this pattern is everywhere MSVC compares floats.
- No NPC is in view from the new start position, so the shadow and NPC lighting were **not** re-checked on screen after this fix. They need a look in the window.
- 1800 frames, exit 0, no traps.

New debug switches in `metal_render.m`:
- `frame_<n>_rt.png`: a dump of the last offscreen target.
- `BL_TEX_STATS`: per-texture brightness.
- `BL_SHADOW_SHOW`: draws receivers opaque.

`BL_LOCK_TRAP=<w>x<h>[:fmt]` in `d3d9_resources.c` logs the mean of each locked rect on unlock and calls `bl_debug_lock` for a debugger.

## 2026-10-23 — "Not Responding" and CPU use with a window

**Not Responding.** AppKit events were drained only in `PeekMessage`, `GetMessage` and `MsgWaitForMultipleObjects`. During long stretches without those calls (map loads in particular), macOS marked the window "Not Responding". `bl_cocoa_pump_if_idle()` now also drains events from `QueryPerformanceCounter`, `GetTickCount` and `timeGetTime`. It runs on the main thread only, at most every 100 ms. Events are still only queued as window messages, and the game reads them as before. Not verified: watching a full map load in the window without the macOS flag appearing.

**CPU.** The game's main loop never sleeps. A 5 s `sample` of headless `sp_theatre` showed the main thread busy 100% of the time, with x87 helper calls making up about 18% of its samples. With a window, Present followed the display (120 Hz here).

Changes:
- `BL_FPS_MAX` (default 60, 0 = no cap) now caps Present when there is a window.
- The per-draw `getenv` debug checks are now read once. They were about 2.5% of samples.

Measured with a window on `sp_theatre`, 5 s after frame 700:

| Cap | Frame rate | CPU |
|---|---|---|
| None | 120 fps | ~61% of a core |
| 60 fps | 60 fps | ~43% of a core |

Busy gameplay, where scene and AI logic take 16–50 ms a frame, stays CPU-bound at 100% of one core. There the cap does nothing. The remaining cost is translated code speed, mainly every x87 instruction being an out-of-line helper call. Inlining those helpers would need every module rebuilt.

## 2026-10-23 — Inlining the x87 helpers (tried, slower, kept off)

**Build.**
- `build_runtime.sh` now also compiles SR's patched `llasm_float.c` to bitcode (`build/runtime/sr_inline.bc`).
- That copy goes through `tools/sr_inline_prep.py` first. It changes the `float_int` union parameters to `uint32_t`: clang passes a 4-byte union as i64, and LLVM will not inline a call whose type differs from the callee's.
- With `SR_INLINE=1`, `recompile_module.sh` runs `llvm-link --only-needed --internalize` on each split part with that bitcode before opt, so the helpers become internal and inlinable.
- Signatures checked against all 89 helpers the modules declare. Only `x87_fistp_int16`, which is defined elsewhere, stays a call.

**Rebuild cost.** `CODEGEN_ONLY=1 sh tools/rebuild_all.sh .. <modules>` redoes only llvm-link/opt/llc from the existing `.ll` files. All 27 modules take 70 s, against about 15 min with SRW.

**Measured** on headless `sp_theatre`, frames 500–1500, uncapped. Both builds use the same runtime and are run alternately, twice each:

| Build | Frames 500–1500 |
|---|---|
| Helpers as calls | 230–232 fps |
| Helpers inlined | 217–218 fps |

Inlined is about 6% slower. With inlining, no module references `_x87_*` any more, so inlining worked. Calls are cheap on arm64; the cost is in the helper bodies. The x87 stack is kept in the `_cpu` struct, and opt cannot hold it in registers across stores to guest memory. The inlined code is just larger. Inlining stays off by default, and the current build uses calls.

Making floating point faster would need a different translation: keeping the x87 stack in registers within a proc, or alias information that separates `_cpu` from guest memory. Not attempted.

## 2026-10-23 — Launching with -game Unofficial_Patch

GOG's shortcut starts the game with `-game Unofficial_Patch` (no `-dev`). With our
default `-window -dev` and the patch active, loading appeared to hang.

- **Cause.** `-dev` sends every developer message to GameUI's console. The patch
  precaches the player models for every clan, which prints thousands of "chained
  model ... has a bone ... isn't in chaining model" warnings. GameUI's statically
  linked vgui RichText appends text one character at a time (InsertString at
  0x10029D10 calls InsertChar through vtable +0x1E0), and each character re-runs a
  line-break search over all lines (0x10029250). The console is therefore O(n²) in
  its text. The original game behaves the same way under `-dev`; our slower code
  makes it look like a hang. Not changed in the game code.
- **Without -dev** the load gets past that point and stops at
  `gdi32!SetStretchBltMode`. binkw32 draws the intro movies with GDI when it has no
  DirectDraw surface (`-dev` skips the intros, so this was never reached before).
- **Fix.** `SetStretchBltMode` stores the mode in the DC. `StretchBlt` and `BitBlt`
  from a memory DC holding a 32-bit DIB section to a window DC now go through
  `d3d_render_present_pixels` (metal_render.m). It scales the frame into a persistent
  black window-sized image and presents it. Other DC pairs are not drawn, and are
  logged once. The first version was a stub, and the window stayed blank for the
  length of the intro movies.
- **Default command line.** `tests/boot.c` now defaults to `-window`, adding
  `-game Unofficial_Patch` when that folder exists.

Verified headless:
- `-game Unofficial_Patch -window +map sp_theatre` runs 1500 frames with no traps;
  frame 1500 shows the street outside the theatre with the patch's HUD.
- The default command line reaches the main menu by frame 800.

Not verified:
- (Since verified by the author in the window: the intro movies show, and the game
  runs well and stays stable.)
- Play beyond the first map.
- `-dev` with the patch is still slow.

The "_stat on file ...\sound\ which appeared to exist failed" and "Unable to remove
...\SAVE\*.HL1" debug lines are probably benign. MSVC's `_stat` also rejects a
directory path with a trailing backslash, and the save files do not exist yet. Not
checked against Windows.

## 2026-10-23 — Modernising: filtering, input, full screen, save location

- **Anisotropic filtering.** Filtered, mipmapped samplers now get 16x anisotropy
  (`BL_ANISO`, 1 turns it off). The game itself asks for trilinear at most.
  Verified: headless frame 1500 of sp_theatre shows the road and pavement textures
  noticeably sharper at a distance than the earlier dump.
- **Raw mouse** (`bl_gamecontroller.m`). While the mouse is captured, GCMouse deltas
  (unaccelerated) drive DirectInput and the game's cursor instead of AppKit's
  accelerated deltas. `BL_RAW_MOUSE=0` turns this off. Not verified yet.
  GameController's y axis is assumed to point up; if look is inverted, that sign is
  the cause.
- **Gamepads** (`bl_gamecontroller.m`). Any extended gamepad is mapped onto the
  default bindings from `Vampire/cfg/config.cfg`; the table is at the top of the
  file. In menus and dialogue, the sticks move the real pointer and A clicks.
  `BL_PAD_LOOK` sets the look speed. Not verified with a controller yet.
- **Full screen.** The window can be resized and goes full screen (green button,
  Cmd+Ctrl+F or Cmd+Return). The game image keeps its aspect ratio with black bars
  (`contentsGravity` resize-aspect), and mouse coordinates are mapped through the
  same rectangle. A game started without `-window` goes full screen when it creates
  its device; `BL_FULLSCREEN=0|1` overrides that. Not verified yet.
- **Saves and settings.** `<mod>\save\...` and `<mod>\cfg\config.cfg` now map to
  `~/Library/Application Support/Vampire The Masquerade - Bloodlines/<mod>/`
  (`BL_DATA_DIR`, `off` keeps them in the game folder). Existing saves and
  config.cfg are copied there on the first start. `nul` paths now open `/dev/null`
  instead of creating a file called `nul`. Verified headless with a temporary
  `BL_DATA_DIR`: both mods' saves and Vampire's config.cfg were copied, the run
  wrote only there, and the game folder's save files were unchanged. A first
  version copied `save` into `save/save`; copyfile copies into an existing folder,
  so the empty target is now removed first.
- Verified by the author in the window afterwards: the controller, raw mouse look
  and full screen all work.
- **Motion vectors.** The game produces none. Camera motion could be rebuilt from
  depth and the view-projection matrices in the vertex shader constants; moving
  characters would need per-draw previous-frame transforms. MetalFX temporal
  upscaling and frame interpolation both need these vectors, so neither is a quick
  add.

## 2026-10-23 — Motion vectors for temporal upscaling (investigation)

The game has no motion vectors, but it gives us enough to compute exact ones.
Measured headless with `BL_DRAW_STATS`/`BL_DRAW_DUMP` in sp_theatre (street, 124
draws a frame) and sm_hub_1 (the dialogue with the homeless man, 77 draws).

- **Nearly every 3D draw uses a vertex shader** with Source's constant layout:
  c4–c7 model-view-projection, c8–c11 view-projection, c2 eye position,
  c16 fog, c21–c26 ambient cube, c48 onward the model matrix or the bone matrices
  (indexed through a0 in skinned shaders). The shaders compute
  `world = v0 · c48..` (or bones) and `clip = world · c8..c11`, or use
  `clip = v0 · c4..c7` directly for brushes and static props.
- **Draws can be matched between frames.** In both scenes, every draw's source
  (vertex buffer, index buffer, start index, base vertex, vertex range, vertex
  shader) was identical between consecutive frames. A few keys repeat within a
  frame (multi-pass), so the match also needs the occurrence number.
- **Character animation shows in the constants.** For a skinned draw 20 frames apart,
  c46–c47 and c51–c95 (bones) changed while the camera stayed still. Between two
  consecutive headless frames nothing changed, which suggests animation does not
  update on every rendered frame.
- **Frame layout:**
  1. the 3D skybox (its own view-projection),
  2. sometimes a few orthographic draws with depth off,
  3. the main 3D pass,
  4. the HUD and dialogue as orthographic draws (c8–c11 last row 0 0 0 1),
     depth off and blended, at the end.

Plan this supports:
- Keep each draw's constants for one frame, keyed as above.
- Translate each vertex shader so its body also runs with last frame's
  constants for the same draw, giving the previous clip position per vertex.
- A draw with no match (first frame on screen) falls back to the current
  constants with last frame's c8–c11.
- Pixel shaders write `(prev - cur)` in pixels to a second render target. Blended
  draws don't write it.
- Jitter is added to the current position only.
- The back buffer becomes a lower-resolution scene target.
- Draws after the previous frame's last perspective draw go to a full-resolution
  HUD layer, composited over the MetalFX output.
- A camera cut (a large jump in c8–c11) resets the history.

**TODO (later): temporal upscaling.** Nothing above is implemented yet. Order of work:
1. Per-draw constant snapshots and draw matching.
2. Previous-position vertex shader pass and a motion-vector target, checked with a
   debug view before anything else.
3. Jitter, a lower-resolution scene target and a full-resolution HUD layer.
4. MetalFX temporal scaler at present, and a history reset on camera cuts.

## 2026-10-23 — 2x MSAA

- **What.** The back buffer and the automatic depth buffer get 2x multisampled copies
  (`BL_MSAA`, default 2, 1 turns it off). Passes on them draw into the copies and
  resolve into the surfaces' own textures at the end of each pass
  (StoreAndMultisampleResolve), so present, StretchRect sources, GetRenderTargetData
  and frame dumps all read the resolved image. The game's other render targets
  (shadows, reflections) stay single-sampled; a pass on one of them with the
  automatic depth buffer uses the single-sampled depth texture.
- **Alpha-to-coverage.** Alpha-tested draws without blending (fences, foliage,
  hair) get alpha-to-coverage when multisampled.
- **Writes that bypass the copy.** A StretchRect into the back buffer, or a pass
  that cannot be multisampled, marks the copy stale. The next multisampled pass
  first redraws the copy from the surface (`restore_ms`). A back buffer paired with
  a depth surface of the game's own is drawn single-sampled, and logged once.
  Neither case was seen in the test scenes.

Verified headless:
- sp_theatre frame 1500 with `BL_MSAA=1` and `2`, zoomed on the power pole: with
  2x the wires are continuous instead of broken into steps, and the pole and
  crossarm edges are smoother.
- sm_hub_1 dialogue frame 1450 renders correctly with 2x (character, dialogue box,
  text).

Not verified: the cost in the window, and the alpha-to-coverage edges up close.

## 2026-10-23 — Mac resolutions, a persistent registry, widescreen correction

- **Registry** (`runtime/bl_registry.c`). Reads used to find nothing and writes were
  dropped, so a resolution picked in Options was lost on restart. Keys and values now
  live in memory and are saved to `<data dir>/registry.txt` after every change.
  `BL_REG_TRACE=1` logs each call. The game keeps its video mode in
  `HKCU\Software\Troika\Vampire\ResPatch` (ScreenWidth, ScreenHeight, ScreenBPP,
  ScreenWindowed: the Unofficial Patch's resolution patch), plus Python's
  `...\Vampire\Settings\User Token n`.
- **Display modes** (`runtime/bl_display.c`). Direct3D's mode list, the desktop
  size (`GetAdapterDisplayMode`, `GetSystemMetrics`, `GetDeviceCaps`) and the
  virtual screen now come from the main display.
  - The list holds every pixel size and "looks like" size the display offers, plus
    the common 4:3, 16:10 and 16:9 sizes that fit, from 640x480 up.
  - On this Mac: desktop 3600x2250, 38 modes, logged at start-up as `[display]`.
  - Windows for modes bigger than the screen are shrunk to fit; the drawable keeps
    the game's resolution.
- **Widescreen.** At 1680x1050 the 3D view came out stretched sideways: a window arch
  was 1.18x wider relative to its height than at 800x600, which is 16:10 over 4:3.
  The game's view-projection always has a y/x scale ratio of 4:3. The Unofficial
  Patch adds the resolutions but not this correction.
  - The vertex output's y is now scaled by viewport aspect over projection aspect.
    The projection aspect is measured from the c8/c9 row lengths, or PROJECTION
    _22/_11 for fixed-function draws, so a correct projection is left alone.
  - Only perspective draws on a viewport wider than their projection are scaled; 2D
    draws are left alone. This crops the top and bottom (vert-) rather than widening
    the view, so the game's culling still matches what is drawn.
  - `BL_WIDESCREEN=stretch` turns it off.

Verified headless at 1680x1050 (seeded through registry.txt):
- sp_theatre: the arch proportions match the 4:3 frame, and the HUD gauges sit at the
  screen edges unstretched.
- sm_hub_1 dialogue: the face has natural proportions and the dialogue box is right.
- The main menu draws. Its 2D art is the game's own 4:3 layout spread across the
  width, which this does not change.

Not verified:
- Picking a mode in Options in the window, and the mode surviving a restart.
- Native Retina sizes such as 3024x1964.
- Screen-space effects (water refraction, discipline overlays) at 16:10.

## 2026-10-23 — Frame pacing on ProMotion, and a fast -dev console

### Frame pacing
The game is capped at 60 fps (`BL_FPS_MAX`), since its physics and scripts expect it.
A plain `presentDrawable` shows each frame at the first refresh after the GPU
finishes. On a 120 Hz ProMotion screen the small jitter of the cap's sleep made some
frames last one refresh and others three.

- When the screen's `maximumFramesPerSecond` is a whole multiple of the cap, the
  present is now `presentDrawable:afterMinimumDuration:1/cap`. Each frame is held
  for exactly two refreshes at 120 Hz. The game tick is unchanged: the cap's sleep
  still sets the loop rate.
- Other rates (144 Hz, say) keep the plain present. Holding whole refreshes there
  would slow the game to 48 fps.
- The screen is re-checked every 120 frames, in case the window moves to another
  display. `BL_PACING=0` turns this off.
- `BL_PACING_STATS=1` logs, every 600 frames, how many refreshes apart frames
  reached the screen (from the drawables' `presentedTime`).

Measured in the window on this Mac's built-in 120 Hz screen, at the main menu:

| | 1 refresh | 2 refreshes | 3 refreshes |
|---|---|---|---|
| before (`BL_PACING=0`) | 24 to 28 | 544 to 552 | 24 to 28 |
| after | 0 | 600 | 0 |

That is out of each 600 frames, over 3 windows of 600.

Not verified:
- In-game scenes, where a slow frame can still take three refreshes.
- 60 Hz and 144 Hz external screens.
- Added input latency. The minimum duration can hold a finished frame back by up to
  one refresh.

### -dev console
The slow path noted earlier (see "Launching with -game Unofficial_Patch") was profiled
with `sample` during a `-dev +map sp_theatre` load. About 99% of the main thread's
time was in GameUI 0x10029250, vgui `RichText::GetCursorLine`.
- That routine scans the line-break table from the start for the first break after
  the cursor.
- InsertChar calls it per character. The scroll-to-end code (0x100284CF onward)
  calls it again in a loop, once per line it scrolls.
- The table is in ascending text order, so a binary search gives the same index.

Fix:
- `runtime/bl_vgui.c` replaces the routine through
  `modules/GameUI/external_procedures.sci` and `ignored_areas.sci` (63 bytes).
- GameUI needs a re-translation for this, which takes 13 s.
- `BL_VGUI_CHECK=1` also runs the original linear scan and logs any difference.

Verified headless:
- `-game Unofficial_Patch -window -dev +map sp_theatre` reaches frame 300 in the map
  in 54 s, with 56,000 console lines. Before the fix the same run was still on frame
  1 after 150 s, when it was stopped.
- With `BL_VGUI_CHECK=1`, about 13,700 console lines gave no difference between the
  two searches. That run was stopped early, since it runs at the old speed.

Not verified:
- Opening the console in the window and scrolling it.

## 2026-10-23 — sRGB colour and deep colour

The game has no HDR rendering: the 2003 Source branch draws 8-bit standard-range
colour (HDR came with Source 2005). Two smaller display fixes instead:

- **sRGB tag.** The CAMetalLayer had no colour space. The compositor then shows the
  values unconverted, so the game's sRGB colours looked too saturated on a P3 screen
  such as the MacBook Pro's XDR display. The layer is now tagged sRGB and macOS
  colour-matches it.
- **Deep colour** (`BL_DEEP_COLOR`, default on). The back buffer is `RGBA16Unorm`
  instead of `BGRA8Unorm`, and the window's drawable is `BGR10A2Unorm`. The game's
  blended passes (lightmaps, fog, decals) now keep 16 bits between passes, which
  reduces banding in dark gradients. A unorm format still clamps to 0..1 like the
  8-bit format, so blending results do not change otherwise. A float format would not
  clamp.
  - Places that assumed 8 bits now convert with a draw instead of a blit: the present,
    StretchRect from the back buffer to an 8-bit surface, GetRenderTargetData, and
    the frame dumps (`as_bgra8`, `copy_to_drawable`).
  - Only the device's own colour surface changes. The game's render-target textures
    stay 8-bit.

Verified:
- Headless `-dev +map sp_theatre` at 1920x1080: frame 1150 matches the 8-bit run
  within 6/255 per channel, which is rounding. No StretchRect warnings.
- In the window: the intro movies (GDI path) and 900 frames of the main menu present
  through the 10-bit drawable, with no Metal errors.

Not verified:
- That the colours look right on screen: this needs the author's eye.
- Whether banding is visibly less in-game.
- The cost at high resolutions: the back buffer is twice the size, and twice again
  with 2x MSAA.

## 2026-10-23 — Black surround for centred intro movies

The author saw white around some intro movies. `BL_GDI_TRACE=1` (new) logs each change of
Bink's GDI blit geometry. At 1920x1080 the four intro movies are:

| DIB | source | destination |
|---|---|---|
| 640x480 | whole | 0,0 1920x1080 (stretched) |
| 720x480 | whole | 0,0 1920x1080 (stretched); white background |
| 1920x1080 | 640,300 640x480 | 640,300 640x480 (centred) |
| 1920x1080 | 560,340 800x400 | 560,340 800x400 (centred) |

The centred movies blit only their own rectangle. The persistent window image still held
the last frame of the white-background movie around them. Windows repaints the window
black in between, but our FillRect and WM_ERASEBKGND do nothing.

Fix: `d3d_render_present_pixels` clears the window image to black whenever the frame
size or destination rectangle changes.

Verified: in the window, all four movies play with no errors, and the trace shows the
geometry above. Not verified by me on screen: that the surround is now black (the
author's check).

Not changed here: the first two movies are 4:3 and 3:2 but are stretched to fill a
16:9 window. The game asks for that stretch; Windows would do the same. (Since
changed; see the next section.)

## 2026-10-23 — Intro movies at 4:3

A movie the game stretches over the whole window, on a window wider than 4:3, is now
drawn as a centred 4:3 picture with black bars. That is how it looked on the 4:3
screens of the time. The 720x480 White Wolf movie is included: DV-sized frames are
4:3 pictures with narrow pixels. Centred movies drawn at their own size (nVidia,
Troika) are left alone. `BL_WIDESCREEN=stretch` restores the stretch, as it does for
the 3D projection.

`BL_MOVIE_DUMP=1` with `BL_DUMP_DIR` writes frame 60 of each GDI-drawn movie, taken
from the window image.

Verified in the window at 1920x1080, from those dumps:
- Activision and White Wolf fill a 1440x1080 area with black bars on both sides.
- nVidia and Troika sit centred on black, with no white left from the movie before.

Not verified: other window sizes, and movies played later in the game, if any use
this path.

## 2026-10-24 — Shader compile hitches

**Measurement.** `BL_SHADER_STATS=1` (new) logs every frame that waits more than 2 ms
for shader or pipeline builds, and totals every 100 frames. `BL_SHADER_SALT=x` (new)
changes every generated MSL source, so macOS's own shader cache misses. That stands
in for a first launch, or the first launch after a macOS update.

Headless, `-game Unofficial_Patch -window`, 1500 frames:

| map | cache | shaders at draws | worst frames |
|---|---|---|---|
| sp_theatre | cold | 24, 755 ms | 584 ms (first map frame), 174 ms |
| sp_theatre | warm | 24, 2 ms | none over 2 ms |
| sm_hub_1 | cold | 33, 789 ms | 657, 130 (in the world), 128 ms |
| sm_hub_1 | warm | 33, 1 ms | none |

Pipelines cost only 3 ms warm; 158 ms cold on sm_hub_1. So the hitch happens only the
first time each shader is ever compiled. Once macOS has cached it, building it again is
almost free, and a cache of our own would add nothing.

**Change: early compiles** (`BL_SHADER_EARLY`, default on).
- When the game creates a vertex or pixel shader (`d3d_render_shader_created`), its
  likely variant starts compiling on GCD's concurrent queue: float vertex inputs, 2D
  textures (or the declared sampler types), no projection.
- The game creates its whole shader set while loading, 1431 shaders, so all cores
  work on them during the load.
- A draw that needs a shader still waiting in the queue claims it and compiles it
  itself, instead of waiting behind the rest. A shader already compiling is waited
  for.
- A draw that needs another variant compiles it as before.
- The compile works from a copy of the bytecode, in case the game releases the
  shader first.

Result on sm_hub_1, 1500 frames:

| cache | early | waiting in draws | worst frames | max RSS |
|---|---|---|---|---|
| cold | off | 786 ms | 572, 126, 75 (in the world) ms | — |
| cold | on | 315 ms | 266 (first map frame), 47, 5 ms | 761 MB |
| warm | off | 3 ms | 2 ms | 714 MB |
| warm | on | 0 ms | 5 ms | 748 MB |

- On a cold cache the in-world hitch is gone. The first map frame still waits for the
  7 shaders whose variant was guessed wrong; that frame falls in the load transition.
- The cost is about 34 MB more memory for the compiled functions. Run time is
  unchanged.
- Frame 1400 of sm_hub_1 (dialogue) looks the same with early compiles on and off.
  Pixel differences between runs match those between two runs with it off
  (animation timing).

Not verified:
- In the window.
- Other maps, and discipline or combat effects first seen mid-game.
- The machine cost of 1431 cold compiles at startup on a Mac with fewer cores.

## 2026-10-24 — Room reverb checked; menus at 4:3

### Reverb
- Nothing to add. The engine has no EAX code. Its room echo is Source's own software
  DSP (`dsp_presets.txt`, the automatic `adsp_*` room detection), mixed into the
  DirectSound buffer before it reaches our mixer, so it is already in the output.
- No game module imports Miles' reverb or room calls (`AIL_set_3D_room_type` and so
  on).
- `BL_QI_TRACE=1` (new) logs every refused QueryInterface. A `+map sm_hub_1` run
  refuses none, so nothing asks for IKsPropertySet (EAX).
- Not verified by ear: that the DSP is audible in the window (`dsp_off 1` in the
  console should remove it).
- One headless `-window +map sm_hub_1` run with `BL_QI_TRACE` hung before its first
  frames: all threads were waiting, at 0.8% CPU. Two reruns of the same command
  finished normally. Not investigated further.

### Menus at 4:3
The main menu and loading screens are 4:3 layouts that the game stretches across a
wider mode.
- A frame counts as "no world view" when none of its perspective draws to the back
  buffer has a camera away from the origin (a w-row translation of 0). The main menu's
  smoke is drawn with a camera at the origin, as sky boxes are, while every in-game
  frame has world draws with a translation.
- Counts of draws with a camera away from the origin, per frame:

  | screen | count |
  |---|---|
  | main menu | 0 |
  | loading screens | 0 |
  | character creation (`sp_genesisdevice_1`) | 11 |
  | sm_hub_1 dialogue | 60 |
  | sp_theatre | 109 |

- When the previous frame had no world view, every draw to the back buffer is
  narrowed to a centred 4:3 area through the Metal viewport and scissor
  (`set_viewport` with a squeeze). The projection then gets no widescreen
  correction. Black bars are drawn at present (`menu_bars`).
- `bl_cocoa_set_squeeze` maps mouse positions back (and the controller's pointer
  warp forward), so clicks land on what is drawn.
- The first frame after the menu or a load still draws at 4:3, since the decision
  comes from the frame before. `BL_WIDESCREEN=stretch` keeps the stretch.
- Character creation keeps the full width.

Verified headless at 1920x1080:
- The main menu is 1440x1080 with bars, and its logo and item images in proportion.
- The sm_hub_1 loading screen is pillarboxed.
- In the map, frames are full width (the log says "full width" from the first world
  frame).

Not verified:
- Clicking menu items in the window (the mouse mapping).
- The in-game Esc menu, and other 2D-only screens.

### Text size
Not changed. GameUI and the HUD draw text with bitmap fonts, not GDI: the game creates
one GDI font (Arial, -15) at both 1024x768 and 1920x1200. Larger dialogue text would
need a change to how the game's 2D code draws those fonts. `BL_FONT_TRACE=1` (new)
logs GDI font requests.

## 2026-10-24 — Unofficial Patch 12.0

The player's copy had Unofficial Patch 11.1. The 12.0 installer
(`VTMBup120.6.exe`, SHA-256 `e3bf44aa…f734`) is an Inno Setup 5.6 package, so it was
unpacked with `innoextract` into a temporary folder instead of being run. Nothing from it
was executed.

Installed into the game folder:
- `Unofficial_Patch/` replaced as a whole (the readme says to remove the old folder).
- `Bin/`: engine, launcher, shaderapidx9, vampire_python21 (changed), vguimatsurface and
  binkw32 (same as before).
- `Vampire/`: cl_dlls/client.dll, cl_dlls/GameUI.dll, dlls/vampire.dll, pack102/103.vpk,
  and 103 files under maps/ and python/.
- `Loader.exe`, `Bin/loader/`, `Version.inf`, `VTMBup-readme.txt`.
- Not installed: `Patch_Extras/` (dgVoodoo, ENB, ReShade, tools) and the `.12` files,
  which are the stock 1.2 files from 2004 that the installer keeps for older retail copies.

The 11.1 files that were replaced are in `UP11.1_backup/` beside the game.

What changed in the code: every changed DLL keeps its size, so these are byte patches
and no addresses move.

| Module | Bytes patched in .text | Other |
| --- | --- | --- |
| engine | 106 in 22 places | .rdata, .data |
| GameUI | 290 in 5 places | .rdata, most of .reloc |
| shaderapidx9 | 43 | .data |
| client | 28 | .data |
| vampire | 1 | .data |
| launcher | none | 11 bytes of .rdata |
| vampire_python21 | none | .rdata, .data |

None of the patches touch the one hand-replaced routine (GameUI `loc_10029250`,
`bl_vgui_GetCursorLine`), and the runtime has no hard-coded addresses in these modules.
Data sections are built into the translated objects, so all seven modules need a full
re-translation, not just a relink.

`modules/hashes.txt` now pins the 12.0 hashes as well as the old ones, and
`rebuild_all.sh` takes the first version listed that it finds (12.0 first). A dry run
picked the 12.0 file for each of the seven modules.

Not covered: the 12.0 Game Mod Loader. `Bin/loader/*.vtm` are Windows DLLs that
`Loader.exe` injects into the game, each with its own fixes (Griffith frenzy werewolf,
history stat reset, subtitle and console pause, Protean, and the vtmb-tweaks options
such as corpses not despawning). The port starts the game without the loader, so those
fixes are missing until the .vtm modules are translated and loaded.

Also noted: the old `Unofficial_Patch/` held a 299 KB file named `nul` written on
2026-10-23, so a guest write to the Windows `NUL` device created a real file.

### 12.0 rebuild (2026-10-24)
All seven modules re-translated with no SRW errors: launcher 2 s, vampire_python21 36 s,
shaderapidx9 16 s, GameUI 12 s, client 100 s, engine 147 s, vampire 525 s.

The first boot stopped before the menu with "out of guest memory for a 256x256x1 image".
The cause is the texture memory estimate in shaderapidx9 (0x2A026250):
- 11.1 had patched it to return 0x7F000000 straight away.
- 12.0 undoes that. With no `Bin/vidcfg.bin` cache, it creates 256x256 R5G6B5 textures
  until CreateTexture fails, then frees them and caches the count.
- Our CreateTexture does not fail, so about 10,000 textures used up the 1.6 GB guest
  heap. Making it fail would not be enough, because freed guest blocks stay in their size
  class, so the measurement would still leave the heap unusable for anything else.

The routine is now replaced by `bl_shaderapi_TextureMemory`. It returns 0x7F000000 as
11.1 did, or 64 MiB when the second argument is 2 as 12.0 does, and it does not write
`vidcfg.bin`.

`BL_HEAP_TRACE=1` now also logs:
- a count every 1000 blocks of a size class of 4 KiB or more, and every 20000 below that;
- requests of 64 MiB or more;
- the arena state when the heap is full.

Verified: headless `-game Unofficial_Patch -window +map sm_hub_1`, 1500 frames, exit 0,
no traps. Frame 1400 shows the hub with the HUD.

Not verified:
- Play in the window, and whether old 11.1 saves load.
- Any of the 12.0 fixes themselves in play.
- The menu and character creation under 12.0.

### 12.0 content on 11.1 code (2026-10-24)
In the window under the 12.0 DLLs, two things were wrong:
- The resolution list had only the stock 4:3 modes.
- The main menu flickered.

Comparing the 12.0 DLLs with 11.1 shows that 12.0 took most of its code fixes out of
them, and the 12.0 loader applies them in memory instead (`Bin/loader/loader.ini`,
"Internal Hooks"). For example:
- **engine:** the allowed-mode table at 0x200fc8b0 points at the stock five 4:3 entries
  (0x201ad44c, count 5); 11.1 had a 34-entry table at 0x20195dd0. The 11.1 code cave at
  0x20172fb0 (66 bytes) is gone, and several byte fixes are back to stock.
- **GameUI:** the 11.1 code caves at 0x1004e640 (Cyrillic text conversion) are gone.
- **shaderapidx9:** the texture memory measurement is back (see above).

The loader also does widescreen aspect, FOV and HUD correction, and fixes coronas, lights
through walls, model LODs, claw stats and refresh rate. The port does not run
`Loader.exe`, so on the 12.0 DLLs those fixes are missing.

Decision (the author's choice): use the 12.0 content (`Unofficial_Patch/`, `Vampire/maps`,
`Vampire/python`, pack files) with the 11.1 DLLs.
- The 11.1 DLLs are back in `Bin/` and `Vampire/`. The 12.0 DLLs are kept in
  `UP12.0_dlls/`.
- `modules/hashes.txt` lists 11.1 first, so `rebuild_all.sh` prefers it, and still
  accepts 12.0.
- `bl_shaderapi_TextureMemory` now always returns 0x7F000000, as 11.1 does.

Between 11.1 and 12.0, vampire.dll differs by 1 byte of code and client.dll by 28, so
the 12.0 scripts should match the 11.1 game DLL. This is not tested in play.

Rebuilt from the 11.1 DLLs (the same seven modules, 14 minutes; the translated engine
uses the 34-entry mode table at 0x20195dd0 again).

Verified:
- Two headless `+map sm_hub_1` runs of 600 frames exit 0 with no traps.

Not verified:
- The resolution list and the menu flicker in the window (needs the author).

Also seen: one more headless run hung before its first frame. Every thread was waiting,
and the main thread was in a WaitForSingleObject called from guest code. The same run
passed twice afterwards. This looks like the intermittent hang noted earlier, so it is
not new with 12.0, and it is still not understood.

In the author's window run on the 12.0 DLLs (before this rebuild), the game printed
"Not a RIFF File" after `_stat` of `unofficial_patch\sound\` for many sounds once a map
was loaded. All 1962 .wav files in the 12.0 `sound/` folder start with RIFF, so it looks
like a request for an empty sound name. It did not appear in the two headless runs on
the 11.1 DLLs. It still needs checking in the window.

### Node graphs, Marlett check boxes, wait trace (2026-10-24)
**Node graph out of date.** Every map rebuilt its AI node graph on load, which made
loading long. The cause: I copied the 12.0 files with `cp -R`, which drops modification
times, so each `.bsp` looked newer than its `maps/graphs/*.ain`. The times are now restored
from the unpacked installer with `rsync -a` (this also put back the shipped `.ain` files the
game had rewritten). Only `sp_genesisdevice_1`, which has no NPCs, ships with its map newer
than its graph.
- Verified: 8 headless loads of `sp_tutorial_1` print no "Node Graph out of Date".

**Missing check boxes in Options.** vgui draws check boxes, radio buttons, scroll arrows,
the combo box arrow and frame buttons with characters of the Windows Marlett symbol font.
macOS has no Marlett, and `bl_gdi.c` substituted Arial, so check boxes showed the letters
g/e/f/b and combo boxes a "u". This predates 12.0. Marlett fonts are now flagged at
CreateFont: square cells, and the glyphs that vgui uses are drawn as shapes in a 13-unit
em (`marlett_render`). Other characters are blank.
- Verified: it builds, and the game creates Marlett at heights 12, 13 and 16.
- Not verified: how the drawn glyphs look (Options cannot be opened headless).

**Startup hang.** It happened again twice, at the same point: after `config.cfg` is read
and before DirectSound starts. Both times the author's game was running at the same time.
Eight more headless runs on an otherwise idle machine did not hang. `BL_WAIT_TRACE=1`
(new) logs any infinite WaitForSingleObject still blocked after 5 s, with the handle and
the guest backtrace, so the next hang shows what the main thread is waiting for.

**Menu flicker.** Not reproduced headless. Consecutive menu frames differ only where
the particles move. It needs a description from the author.

### Main menu particle flicker (2026-10-24)
**Cause.** The menu's smoke and fire are five fixed-function particle draws per frame,
blended ONE / INVSRCALPHA. The game shares a few 256x256 textures between those particle
systems and rewrites them with LockRect between draws, within a frame: one texture object
was drawn twice in frame 320 with different contents. `texture_of` uploaded into the same
MTLTexture in place, so every draw in the command buffer saw the last image written, and
which system got the wrong image changed from frame to frame. That gave the sharp-edged
shards and the frame-to-frame flashing. The vertex data was correct (I dumped it over four
frames: square quads, smooth motion, valid index ranges, nothing behind the near plane).
The earlier "not reproduced headless" was wrong: headless flickers too. My first metric
compared runs that caught different phases of the menu animation.

**Fix.** A texture rewritten after a draw has bound it gets a new MTLTexture with all
levels uploaded. Command buffers retain the old one, so draws already encoded keep their
image. Static vertex buffers rewritten after use get the same treatment (a new MTLBuffer;
after 8 rewrites they are copied per draw like dynamic ones). That case is the same bug
class, but it is not what caused this flicker.

**Muting test runs.** A window used to turn audio on regardless of `BL_AUDIO`. Now an
explicit `BL_AUDIO=0` mutes a window run and `BL_AUDIO=1` enables headless audio. All my
test runs pass `BL_AUDIO=0`.

- Verified: brightness of the lower menu band, frames 300-339. Before the fix, most runs
  had a mean frame-to-frame jitter of 5-23, with alternating values (113, 77, 108, 74).
  After it, three headless and two window runs gave 0.1 each. The frames show soft smoke
  and fire with no shards. A 900-frame run into `sm_hub_1` renders normally.
- Not verified: the author's own view of the menu in the window, and whether the extra
  texture allocations cost frame time in busy scenes.

### Ambient occlusion, with a check box in the Visual options (2026-10-24)
**Effect.** Screen-space ambient occlusion (GTAO) on the world view, in
`metal_render.m` (`ao_run`). The renderer notes the world's projection from the first
full-screen perspective draw to the back buffer. When the world is done (the view model's
short depth range, a non-perspective draw such as the HUD, or Present), it ends the pass
and runs three half-resolution passes: linear depth from the multisampled depth buffer,
GTAO with 2 slices of 4 steps and normals from neighbouring depths, and a 4x4
depth-aware blur. The next pass on the back buffer starts by multiplying the result into
the colour. Sky (depth 1) is left alone. `BL_AO=0|1|show` overrides the setting;
`BL_AO_RADIUS` (32 world units) and `BL_AO_STRENGTH` (0.6) tune it. `BL_GPU_STATS=1`
prints the mean GPU time per frame.

**Check box.** GameUI's Visual tab gets "Ambient Occlusion" under "Combat effects", the
same size and font. GameUI is rebuilt with the page's OnResetData and destructor replaced
(`modules/README.md`); the new reset creates a vgui CheckButton on the page. Like the
tab's other settings (its note says they apply at once), a click takes effect
immediately: once a frame the renderer reads the box, and a change is saved as
`HKCU\Software\Troika\Vampire\Native\AmbientOcclusion` in the runtime's registry file.
The default is off.

**Test input.** `BL_CLICKS="frame:x,y ..."` clicks at game pixels on given frames, so
menus can be driven without a window.

- Verified (M4 Pro, 1920x1080, MSAA 2x): the haven, an Elysium corridor, an outdoor
  street and a dialogue close-up look right, with corners, furniture and window recesses
  shaded and the sky untouched. GPU time in `sm_pawnshop_1` went from 1.75 ms to 2.79 ms
  a frame (an earlier full-resolution version cost 3.7 ms more); `la_hub_1` from 3.44 ms
  to 4.53 ms. With scripted clicks, headless: the box appears in the right place and font,
  a click ticks it, the setting saves as 1 and then 0, a restart shows it ticked, and a
  level started with the setting on runs AO while one with it off does not.
- Not verified: the view model (no weapon was drawn in the test scenes), cost at Retina
  resolution, toggling from the in-game pause menu, and the author's own look in the
  window. Some streaking shows on nearby floors at grazing angles.

**Toned down (2026-10-24).** In the window the author's on/off screenshots of the haven
kitchen showed the first settings (radius 48, strength 1) darkening whole surfaces: the
upper cabinets, ceiling and walls, not only corners. Measured on `sm_pawnshop_1` frame
650, they made the picture 18% darker overall, and a quarter of it more than 31% darker.
The defaults are now radius 32 and strength 0.6: 7% darker overall, half the pixels
changed by under 3%, and contact shadows under furniture and in corners kept. Tried
too: 24 / 0.7 (much the same) and 48 / 0.5 (9% darker, broader). Not verified: the
author's view of the new defaults.

### Screen-space reflections and sharpening, with check boxes (2026-10-24)
**Where reflections go.** The game marks its shiny surfaces itself: their pixel shaders
add a reflection cubemap (a fixed picture of the room) on top of the lit colour. A
diagnostic run over five levels found these are a handful of ps_1_1 shaders, all of the
form `base * lightmap * 2 + cubemap * mask * tint`: floors and walls in the Ventrue
Tower lobby, the Asylum's tiles, windows in the Downtown hub. One ps_1_4 shader also
reads a normalisation cubemap, used as a vector (`_bx2`); `d3d_shader_env_maps` skips
cube samplers read that way.

**Reflection info.** With reflections on, each shader drawn in the world view's passes on
the back buffer gets a second colour output (`d3d_shader_variant.reflection_info`). For a
shader with reflection cubemaps the translator runs its body twice more with them read as
black and as white, so the output holds exactly what the cubemaps added (rgb) and how
much a white cubemap would add (alpha), after fog. Other opaque draws write zero, so a
character standing on a shiny floor clears it; blended draws leave it. The attachment is
RGBA16Float, multisampled with the back buffer and resolved like it.

**Trace and apply.** At the world view's end (`post_run`, which now also runs the ambient
occlusion: `ao_run`, `ao_state` and `ao_before_draw` became `post_run`, `view_state` and
`post_before_draw`), from the occlusion's half-resolution view depth: a normal from
neighbouring depths, the reflected ray marched in screen space (24 steps, denser near the
start, offset in a 4x4 pattern, then 5 halvings), the colour where it meets the picture
weighted by a confidence that fades at the screen's edges, at the ray's end and for rays
coming back at the camera; then a depth-aware 5x5 filter. The next pass on the back buffer
starts with `post_apply`: a copy of the world view plus, on reflective pixels,
`strength * (weight * reflection - confidence * cubemap share)`, so where a ray finds
something it takes the cubemap's place and elsewhere the cubemap stays. `BL_SSR=0|1|show|hits`
overrides the setting; `BL_SSR_STRENGTH` (default 1) scales it.

**Sharpening.** `post_apply` also sharpens the world view before the view model and HUD
are drawn (so text and the HUD are left alone): a 5-tap contrast-adaptive filter like
AMD's CAS. `BL_SHARPEN=0|1` overrides the setting, `BL_SHARPEN_STRENGTH` (0..1, default
0.5) tunes it.

**Check boxes.** The Visual tab's three boxes are saved as `AmbientOcclusion`,
`Reflections` and `Sharpening` under `HKCU\Software\Troika\Vampire\Native` (default off).
Stacking them under "Combat effects" covered the "Particles" slider, so "Reflections" and
"Sharpening" sit beside that slider, placed in `optionssubvisual.res` units scaled from
"Combat effects".

- Verified (M4 Pro, 1920x1080, MSAA 2x, headless, no audio): in `sm_asylum_1` the bar's
  tiled floor shows the bar, stools and green lights reflected; in `la_ventruetower_1` the
  lobby floor reflects the desk, faintly, because the room is dark and its cubemap was
  brighter than the room; in `la_hub_1` only windows change. Sharpening visibly crisps
  the Asylum's frieze and bottles. All three effects together and the no-MSAA path run
  with Metal API validation clean. GPU time in `sm_asylum_1`: 1.79 ms a frame without,
  2.57 ms with reflections, sharpening about free. With scripted clicks the boxes appear
  beside the slider without covering it, ticking them saves 1, and a level started with
  the saved settings runs them.
- Not verified: the look in a window and in motion (the half-resolution trace may shimmer
  at edges), Retina resolution, reflections of the view model (drawn after the trace, so
  never reflected), and shaders on other levels that might write a second colour output
  themselves (they are left without reflections).

### Reflection tune-ups (2026-10-24)
Six small changes to the screen-space reflections, all in `metal_render.m`:

- **Fresnel.** The game's cubemaps are as strong head-on as at a grazing angle. The trace
  now also writes Schlick's term, `1 + fresnel * (1 - cos)^5`, to a second half-resolution
  target (RG16Float, with how far the ray went), and `post_apply` scales the whole
  reflection (screen-space part and the cubemap that stays) by it:
  `col += strength * (F * (weight * reflection + (1 - confidence) * cubemap) - cubemap)`,
  the old formula when F is 1. `BL_SSR_FRESNEL` (default 3).
- **Blur by ray length.** The filter's width follows how far the ray went (sigma 0.4 to 2
  half-resolution pixels, `BL_SSR_BLUR` per pixel of ray, default 0.02): sharp where
  things touch the surface, softer further off. A fixed 5x5 grid of taps, spaced 2 apart
  for the wider blurs, still weighted by depth.
- **Contact.** The ray starts half a pixel out instead of 1.5, with a small depth bias
  (0.2%) so the surface does not meet itself. The dark band under the Asylum's bar turned
  out to be mostly the bar's dark base reflected, which is right; it is now sharper.
- **Upsample.** `post_apply` blends the four half-resolution pixels around by hand and
  leaves out those that are not reflective (an object in front), instead of a plain
  bilinear sample that bled their zero into the reflection's edge. The trace marks them
  with confidence -1, which the filter skips too.
- **Back faces.** After the halvings the hit point's own normal comes from its depth
  neighbours; a ray going the way that surface faces came from behind it and is dropped.
- **Noise.** Interleaved gradient noise in place of the 4x4 Bayer offset, so the step
  pattern no longer repeats every 4 pixels.

- Verified (M4 Pro, 1920x1080, MSAA 2x, headless, no audio), against the previous commit:
  in `sm_asylum_1` the bar top now shows the bottles reflected and the floor's
  reflections are stronger towards the back, where the view is more grazing; in
  `la_ventruetower_1` the desk top reflects the guard and the sign. Metal API validation
  is clean with all three effects on. GPU time: `sm_asylum_1` 2.70 ms a frame (2.71
  before), `la_ventruetower_1` about 5.0 ms (4.5 before; the wider blur over its large
  reflective floor).
- Not verified: the look in motion and in a window.

## 2026-10-25 — Tone mapping tests, HDR, volumetric light, skin scattering

All in `runtime/d3d9/metal_render.m` unless named; each effect has an environment
variable (documented at the top of that file) and, apart from the tone maps, a check box in
the Visual options (`bl_vgui.c`: "HDR", "Volumetric Light", "Skin Scattering").

- **Tone map tests.** `BL_TONEMAP=filmic|filmicx|pbr|pbrx` tries a published filmic curve and
  Khronos PBR Neutral on the world view in `post_apply`, with `BL_TONEMAP_EXPAND`. Off by
  default and not in the options: kept for comparison only.
- **HDR.** On a screen with extended dynamic range, `hdr_present` lifts bright parts above
  normal white by luminance: above a knee (`BL_HDR_KNEE` (removed later), default 0.05) the colour is
  scaled up towards `BL_HDR_PEAK` (default 4) times white, with a soft shoulder, capped by
  the screen's headroom at the time (`bl_cocoa_edr_headroom`). Checked with a
  ScreenCaptureKit HDR capture of a window run: pixels above white reach the screen
  (headroom 2.67 on the M4 Pro's screen at that brightness).
- **Volumetric light.** `runtime/bl_bsp.c` reads the map's `.bsp` when the game opens it
  (`bl_k32_CreateFileA_c`): its world lights (point and spot, with falloff and cones),
  BSP tree and visibility. Each frame the camera's leaf picks the lights it can see
  (within 3000 units, brightest 24, a line test against solid space fading those behind
  walls to 0.3). `fog_scatter` marches 16 jittered steps per half-resolution pixel through
  a thin haze (Henyey-Greenstein, g 0.35), a depth-aware blur follows, and `post_apply`
  adds it before the tone map. No shadows inside the haze. About 4 ms of GPU a frame.
- **Skin scattering.** Skinned draws (vertex shaders with blend weights or indices) get
  a shader variant (`d3d9_shader.c`) that runs the pixel shader a second time with its
  colour texture white and writes that light alone to the second colour target, marked
  -1. `skin_blur` blurs only that light (two passes, 13 taps, about 0.8 world units,
  red reaching further), then multiplies by the pixel's own colour (the picture divided
  by its light), so texture detail stays sharp. Only skin colours count (YCbCr test;
  blonde and red hair left out). On top: a two-lobe skin sheen lit by the map's lights
  and scaled to the game's own light there, Schlick Fresnel, wetter lips, the texture's
  fine detail as pores, creases (from depth) dimmed, and a faint rim at grazing angles.
  `BL_SSS=show` paints the characters' pixels red.
- **Fix found on the way:** with skin scattering on, characters' pixels skipped the
  sharpening filter and looked soft next to the sharpened world; they are now sharpened
  from the scattered picture like everything else.
- **Test input:** `BL_KEYS` (`bl_cocoa.m`) scripts keys, mouse turns and typed text by
  frame, for walking to characters in headless runs.

- Verified (M4 Pro, 1920x1080, headless, no audio): `sm_asylum_1`, Jeanette's dialog
  close-up and Cal at the bar, effects off and on; the lamp cones in the haze line up
  with the lamps downtown.
- Not verified: other levels' characters, the look in motion, GPU time of skin
  scattering on its own, Metal API validation with the new passes.

## 2026-10-25 — 4x MSAA, sharp cut-out edges, options layout, character detail and lighting

- **4x MSAA** by default (`BL_MSAA`, was 2).
- **Cut-out edges.** Alpha-tested draws (hair, fences, foliage) with alpha to coverage
  place the edge from how fast alpha changes across the pixel (`ps_alpha_and_fog`, the
  `edge` parameter), so the samples give a smooth, sharp edge instead of a dithered
  one. `BL_EDGES=0` off.
- **Options page.** The Visual check boxes sit in a column beside Shadow Count so none
  is cut off (`bl_vgui.c`).
- **Character textures from the player's own game.** `tools/tex_extract.py` reads the
  character textures out of the VPKs (Unofficial Patch's loose files first) into
  `build/textures/characters` (git-ignored: the game's art), with an 8x8 colour
  signature each. `tools/tex_normals.py`, run with chaiNNer's Python, makes a normal map
  and a roughness map for each NPC and player texture (1005, hair, eyes, teeth, lenses
  and gore left out) with PBRify_Remix's models, which the player downloads. At draw
  time `tex_detail.m` recognises the game's texture by size and signature (mean
  difference under 0.01) and binds the maps.
- **Smooth normals.** Normal mapping without stored tangents took the surface from the
  triangle and showed every facet of the low-poly faces. Detail draws now run the vertex
  shader twice, the second time on the position nudged along the model's normal through
  the same bones, and the step between the two is the smooth normal. The maps keep only
  their middle detail: the broad slopes the model guessed from the painted shading
  fought the mesh, and the finest grain looked like concrete.
- **Shine.** GGX specular with the roughness map (skin's 2.8% head on, Schlick Fresnel)
  and a soft "Charlie" sheen on rough cloth, from the map's lights, scaled to the game's
  own light there. Characters shone this way are marked -1.25 so the skin pass adds no
  second shine. `BL_SHINE` (default 4, 0 off).
- **Light with a direction.** The game lights characters per vertex, mostly from an even
  ambient, so faces looked flat. The light is shared out again per pixel: a third even,
  the rest by how the surface faces each nearby light, with a little wrap for skin; the
  same on average. `BL_CHARLIGHT` (0 to 1, default 1).
- **Upscaled faces, tried and stopped.** `tools/tex_upscale.py` (PBRify's 4x DAT
  upscaler) and the swap in `tex_detail.m` (`BL_UPSCALE=0` off) work, but at talking
  distance the sharper texture is hardly visible; only 7 were made.

- Verified (M4 Pro, 1920x1080, headless, no audio): `sm_asylum_1`, Jeanette's dialog
  close-up with each effect off and on; no triangle facets at 4x bump strength; the
  maps load for the Asylum's characters and the player's.
- Not verified: other levels, the look in motion, lights behind walls (not tested for
  occlusion yet, so a light in the next room can light a character), hair (still the
  game's flat light), GPU cost of the doubled vertex shader.

## 2026-10-25 — Better character shadows

A new "Shadows" check box in the Visual options (`BL_SHADOWS`, off by default) turns on
three changes to the shadows that characters and moving props cast. All the code is in
the shadows section and the contact shadows section of `metal_render.m`.

- **Sharper shadow atlas.** The game draws every caster into one 1024x1024 render
  target. With shadows on, its Metal texture is `BL_SHADOW_RES` times the size
  (default 4, so 4096x4096). Viewports, scissors, clears and stretch copies into it are
  scaled to match (`struct obj` field `gpu_scale`), and its paired depth surface is
  resized to the same scale (`shadow_match_depth`). Receivers read it with normalized
  coordinates, so they need no change. Flipping the setting mid-game redraws the old
  contents into the new texture.
- **Soft shadows (PCSS).** Default on, `BL_PCSS=0` turns them off. The shadows are
  crisp where they meet the caster and softer further away.
  - Casters write their light-space depth into the atlas's alpha, which is 16 bits a
    channel with shadows on (variant `shadow_caster`).
  - Receivers' atlas reads become one lookup (variant `shadow_receiver`,
    `bl_shadow_soft` in `d3d9_shader.c`): a 24-tap blocker search, then 24 filtered
    taps over a penumbra sized by the distance to the blocker.
  - Tuning: `BL_PCSS_SOFT`, `BL_PCSS_MAX`, `BL_PCSS_SEARCH`; `BL_PCSS=show` shows the
    lookup's inputs.
- **Contact shadows.** Default on, `BL_CONTACT=0` turns them off. This is a half
  resolution pass after the ambient occlusion's depth.
  - Each pixel marches 16 steps towards the light that gives it the most, up to
    `BL_CONTACT_LENGTH` world units (default 12).
  - Only characters cast or receive them, so baked lightmap shadows are never darkened
    twice. Characters are marked in the reflection info: variant `skin` 2 marks them
    without the skin pass.
  - The result is filtered with the AO filter and multiplied in. `BL_CONTACT_STRENGTH`
    (default 0.5) sets how much it darkens; `BL_CONTACT=show` shows the result alone.
- `BL_SHADOWS_AB=n` flips the setting every n frames, for comparing pictures and timings
  within one run. `BL_GPU_STATS` lines now say which frame they end at.
- Fixed while testing: the atlas's depth surface could keep the old size for its first
  pass. Metal validation caught this as a scissor larger than the pass.

GPU time (`BL_GPU_STATS`, sm_asylum_1, Jeanette's dialog close-up, 1920x1080, M4 Pro,
mean of 100-frame windows, shadows switched every 200 frames in the same run):

| setting | ms a frame |
|---|---|
| shadows off | about 2.9–3.5 |
| atlas only (`BL_SHADOW_RES=1`, `BL_PCSS=0`, `BL_CONTACT=0`) | about 2.8–3.1 (no change) |
| 4x atlas plus PCSS, no contact | about 4.0–4.6 |
| everything on | about 5.0–6.0 |

The windows vary by up to 1 ms from run to run.

- Verified: Metal API validation is clean with shadows on from the start, and with the
  setting flipped off, on and off again. Headless captures of `sm_asylum_1` show the
  shadows working. Contact shadows are subtle: under the feet and where the arms meet
  the body.
- Not verified:
  - The options page with the 7th box. Its place, (224, 196) from "Combat effects", was
    not seen on screen.
  - Other levels and the look in motion.
  - With `BL_SSR` on and `BL_SSS` off, contact shadows mark characters in the
    reflection info, which keeps the cubemap on characters instead of screen-space
    reflections.
  - The cost of contact shadows in the close-up, about 1–1.5 ms, has not been
    optimized.

## 2026-10-25 — Rounder characters (GPU smoothing)

Character draws that get the detail maps (skin, clothes, hair) are now drawn as
tessellated patches. Each triangle is split 3 times per edge (`BL_TESS`, 0 off, at most
16), and the new points are pushed out onto the curve the corners' normals describe
(Phong tessellation, three quarters of the way). That rounds off the faceted chins,
cheeks and pigtails.

- The game's vertex shader is generated as a function (`bl_vs`) run on the three corners
  of each patch, then a `[[patch(triangle, 3)]]` main function works in view space with
  the projection the renderer already reads from the world view (`view_proj`, buffer 22).
  The normal is the same clip-space step the detail maps use.
- Only indexed triangle lists of up to 65536 triangles in the world view. The indices are
  copied as 32-bit with the base vertex added, since patch draws have none. The patch
  winding had to be counter-clockwise to keep the game's culling.
- Verified: headless `sm_asylum_1` close-up of Jeanette with Metal API validation, no
  errors and no cracks; the jaw, chin and pigtails are smoother.
- Not verified: the frame cost, other levels, crowds of characters, and whether the
  shadow casters (drawn untessellated) leave visible gaps in self-shadowing.

## 2026-10-25 — Hair: soft edges, strands, roots, back light

Shader-only work on characters' hair (alpha-tested, skinned, with no normal map of its
own), tried on Jeanette:

- Two passes (`BL_HAIR_SOFT`, default 0.75, 0 off): first solid where the texture's alpha
  is above 0.75, writing depth, then again blended where it is below, without writing
  depth. Thin strands and tips now fade out instead of being cut off. Indexed draws only.
- Strands (`BL_HAIR_STRANDS`, default 1): about 420 strands across the texture, each with
  its own brightness and a slightly turned normal. The shine breaks up into strands, and
  the pattern fades out where strands get smaller than a pixel.
- Roots (`BL_HAIR_ROOT`, default 1): up to 45% darker where hair lies within 3 units of
  the head or body, from the depth copy the soft blend already uses.
- Back light (`BL_HAIR_GLOW`, default 1): light from behind the hair shows through it in
  the hair's colour.
- Verified: headless `sm_asylum_1` close-up with Metal API validation, no errors. The
  pigtail tips are soft and the strand pattern shows.
- Not verified: the look in motion, other characters' hair, and whether the unsorted
  blended pass shows hair-behind-hair in the wrong order anywhere.

## 2026-10-25 — Hair redrawn as strips (Jeanette)

A character's hair can be replaced in the renderer by new hair strips made on the
player's machine from their own game files (`BL_HAIR_MESH`, default on; 0 off).

- **Files:** beside a hair texture's normal map path, `<name>_hair.bin` (strips:
  positions, normals, texture coordinates, indices, plus the game's hair vertices they
  were made from, as anchors) and `<name>_hair.png` (the strips' strand texture). A file
  with no strips instead lists the part of the game's texture to keep drawing (the red
  hair ties). `tex_detail.m` now remembers which listed texture each game texture
  matched, and loads these files (`bl_detail_hair`).
- **Drawing (`metal_render.m` `hair_swap_for`):** for an indexed triangle draw of a
  skinned texture with strips, each strip vertex becomes a copy of the game's nearest
  vertex in that draw (so it keeps the same bone indices and weights and follows the
  head), with the strip's position, normal and texture coordinates. The strips are placed
  by fitting the anchors onto the draw's vertices: one of the 48 axis turns and flips,
  then scale and offset refined against nearest vertices. On Jeanette the fit is exact
  (scale 52.49 from the tools' metres to model units). The game's hair is drawn first as
  a base, then the strips alpha-tested and blended as hair, on both sides, untessellated.
- **Removed:** the strands grown on hair at draw time (`BL_STRANDS`, the quad-patch
  `strand_main`); they drew nothing useful.
- **Made by:** scratch Blender/Python scripts so far (SourceIO import, strands traced and
  combed over her hair surfaces, round pigtail bunches, strips from guide strands). Not
  yet a tool in `tools/`.
- Verified: headless `sm_asylum_1` close-up: 70100 strip vertices placed with a 0.0%
  fit error; the pigtails draw as round bunches in the right place; of the eight pigtail
  draws only the hair ties' 56 triangles remain.
- Not verified: the top of her head (out of the close-up's frame), the look in motion,
  frame cost, Metal API validation, other characters. The right pigtail is too bright.
- Later the same day: the first strips (one thin strip per traced strand, about 8,700)
  looked noisy and broken in game, so they were replaced. The new ones come from Daniel
  Bystedt's free Blender Geometry Nodes setup "hair cards from curves" (the player's own
  download; it works in Blender 5.3, its inputs set through
  `modifier.properties.inputs.<id>.value`). Her traced strands are clumped by k-means
  into 390 guide curves (top 170, fringe 50, pigtails 170), each becoming one card about
  2.4 cm wide. The cards lie on the top shell or on a round tube per pigtail, and carry a
  new 2048x2048 clump texture: four variants; the top's fade in and out softly so the
  overlapping rows show no edges, and the pigtails' start solid at the tie. 9,360
  vertices, 8,580 triangles. The renderer no longer adds the hair shader's strand pattern
  on such strips, since the texture has its own strands.
- Verified (new cards): headless `sm_asylum_1` close-up, placed with a 0.0% fit error,
  smooth round pigtails, no noise in the still frame.
- Not verified (new cards): in motion, other angles in game, frame cost, other characters.
- The fringe too (same day): the game's own fringe locks were still drawn under the cards
  as part of the base, and hung in front of the new ones. The strip file may now end with
  a list of the game's triangles to keep under the strips (their centres in the anchors'
  space, placed by the same fit); for Jeanette, the 196 triangles of her scalp, so her
  locks are no longer drawn. The new fringe cards run straight down those locks (lines
  of equal u in their texture on the big front piece; along their own long axis on the
  two small centre locks). The strips' soft edge near the skin is now 0.15 of the game
  hair's (`BL_HAIR_FADE`), since the fringe lies close to the forehead and faded away.
- Verified (fringe): headless close-up, 196 of 390 hair_1 triangles kept, the fringe drawn
  as new locks in the same style as the rest.
- After a window check (fringe stuck out like a visor; black dots and lines in the hair):
  the clump texture's colour had been left multiplied by its cover, so every hair had a
  dark edge where see-through (now divided out); the fringe guides' upper halves are
  brought down onto the scalp, since the game's lock piece curls forward at the
  hairline; and hair's smooth normal now faces the camera like its triangle normal
  (`d3d9_shader.c`), so the back of a two-sided card is not lit as facing away.
- Verified: Blender render (no visor, no dark edges); headless close-up, pigtails clean.
  Not verified: the fringe in game (out of the close-up's frame this run).
- The author's window check still showed black dots and lines: the dark room showing
  through gaps between the pigtail cards. Each pigtail now has a solid core under its
  cards (a smooth tube, 0.8 of the bunch's radius and three quarters of its length,
  textured with the dense roots of the pigtail texture), as the scalp is under the top,
  and the pigtail texture variants have about twice the hairs. 10,290 vertices.
- Verified: headless, frames 1300 and 1500 (the latter frames her whole head): solid
  pigtails with nothing showing through, the fringe falling from the scalp.
- The author's next window check: black specks still in the hair, the fringe looking
  pasted on with the outline of her head showing, and "not how it is in game". My
  headless runs had been forcing effects on and off (`BL_AO=0 BL_SSR=0 BL_SHARPEN=1 ...`)
  and a scratch data directory; the player's runs take the options from their own
  registry (all effects on except HDR). Captured again with nothing forced.
- Black specks: switching one effect off at a time and counting hair pixels much darker
  than their neighbourhood (frame 1500, per 1000 hair pixels): 3.5 with everything on,
  1.0 with only sharpening off, 4.7 to 6.6 with each other effect off alone (their
  poses differ, so those vary). The sharpening (contrast adaptive) darkens the gaps
  beside each fine bright strand. Hair (pixels shaded by ps_detail with `hair`) now
  marks its reflection info -1.4 instead of -1.25, still inside the skin range for skin
  scattering and contact shadows and below the sheen's -1.1; post_apply skips
  sharpening on such pixels and their four neighbours (`metal_render.m`). 1.6 after,
  with sharpening on; the game's own hair was 2.9.
- Fringe: drawn over the game's own fringe locks again, with the scalp (all 390 hair_1
  triangles kept under the strips), so nothing see-through and no edge of the scalp
  shows between the new locks. The base is drawn with a depth bias (64 units, slope 2)
  so the strips lying on it win.
- Verified: headless with the player's settings, frame 1500: fringe solid and joined to
  the top, no head outline, specks 1.5 per 1000. Not verified: a window run by the author.
- The author's next window check: with skin scattering off the new hair was a black blocky
  mess, and with it on the black dots and lines were still in the pigtails.
  - Skin scattering off: the strips only got their own texture and hair shading on the
    character path (variant skin 1), which only skin scattering turned on, so they were
    drawn with the game's hair texture. Strip draws now take that path whenever the
    reflection info is drawn, and always bind their own texture (`metal_render.m`).
  - The dots: the pigtail cores were textured from the pigtail slot's roots, 30 to 65%
    see-through, so the room showed through them. They now use an opaque strip of hair
    between slots 2 and 3 of the texture (pixels 1524-1547, which no card reaches; made
    by the scratch tool core_strip.py). What was left was the hair's blended second pass:
    with thousands of layered cards drawn in no order, it shows the dark behind as
    specks (gone with `BL_HAIR_SOFT=0`, unchanged with MSAA or the edge smoothing off).
    Strips now draw in one alpha-tested pass with alpha to coverage (`hair_soft_on`);
    the game's own hair keeps both passes.
  - The export script now keeps all 390 hair_1 triangles under the cards (as installed).
- Verified: headless with the player's settings, skin scattering on and off, frame 1500:
  pigtails solid without specks. With skin scattering off the fringe's edges are harder
  (the game's locks underneath are drawn plain then, as before this work).
- Seen by the author, not looked at yet: with skin scattering on, the barman goes dark
  when the camera moves, and back to normal from the side.
- The author saw patches of a different colour round Jeanette's neck as she moved: the
  contact shadows (`BL_CONTACT=show`). Two causes, both fixed in `contact_main`:
  the light each pixel steps toward was weighted by how the surface faces it, with a
  normal taken from the depth, so on the low-poly collar each flat face picked its own
  light; and the first steps hit the next face of the same fold. The light is now chosen
  by brightness alone, and hits within `1 + 0.004 * w` units of the start are skipped.
  Hair (info -1.4) still casts contact shadows but no longer takes them.
- Verified: headless, `BL_CONTACT=show`: the neck and collar shade smoothly, no facets.

## 2026-10-25: hair, collar and contact shadows with MetalFX TAA

- TAA is still opt-in in this tree (`BL_TAA=1`); earlier checks were all MSAA.
- Under TAA the contact shadows' step offset now changes each frame (the params' `pad`
  carries `frames % 16`), so the scaler averages their grain out instead of keeping it.
- Verified: headless with the player's settings plus `BL_TAA=1`, frame 1500, 100 of 100
  frames through the scaler, 390 hair triangles kept: hair specks 0.58 per 1000 (1.31
  with MSAA); hair tips and pigtail edges finer, collar smooth, contact shadows smooth.
- Not verified: moving shots. Skinned characters get no motion vectors, so the scaler
  may smear moving hair; a window run by the author is the check.

## 2026-10-25: characters going dark up close with skin scattering

- The author: walking up to a character (the barman in the asylum) darkens them; stepping
  to the side brings them back. Headless walk-up captures (frame 850, `BL_TAA=1`, one
  effect off at a time): only `BL_SSS=0` brings him back; shadows, contact shadows and
  ambient occlusion off do not.
- First fix tried: the characters' light (ps_detail, the skin's shine, contact shadows)
  now takes the lights as bright as they are in that part of the map (`bl_light.seen`,
  `char_lights`), not dimmed to 0.3 where a fitting hides them from the camera, and all
  24 of the frame's lights instead of the first 8 (`detail_bind`; its settings moved to
  bl_dl[2] and [3]).
- Verified: built, and one headless run: the barman is still dark at frame 850. So that
  was not the cause, or not all of it. Next suspect: the 24 lights are still the
  brightest at the camera (the map has 72), so walking up changes which ones light him;
  `BL_CHARLIGHT=0` would show whether the light with a direction is what darkens him.
- Verified (one headless run, frame 850, `BL_CHARLIGHT=0`): with the light with a
  direction off, the barman looks as he does with skin scattering off. That part of
  ps_detail is what darkens him: lit by lights behind him, his front is turned to 0.35
  to 0.5 of the game's light.
- Fix: the light with a direction now takes every light the frame has for this part of
  the map (up to 64, `CHAR_LIGHTS`, uploaded per draw because that is over
  setFragmentBytes' 4 KB), so each pixel uses what reaches it, wherever the camera is;
  the haze, the skin's shine and contact shadows keep the first 24. And the side away
  from the lights is darkened to no less than `BL_CHARLIGHT_MIN` of the game's light
  (default 0.8, was 0.35), passed in bl_dl[3].y.
- Verified: one headless run, frame 850 (`BL_TAA=1`, the player's settings): the barman
  lit as with skin scattering off, with a little more shape; frame 820, further away,
  unchanged. Not verified: other characters and maps, a window run by the author, and the
  cost of up to 64 lights per character pixel (not measured).

## 2026-10-25: props smoothed (BL_PROP_TESS)

- Props had faceted round shapes (the asylum's bar tables, 12-sided). The characters'
  GPU smoothing (Phong tessellation) can't simply be turned on for them: their round
  shapes end in sharp rims, where corners share a position but not a normal, and plain
  Phong opens gaps there or, turned off at those corners, leaves the rim faceted.
- New `prop_smooth.c`: once per mesh on the CPU, each triangle split into BL_TESS^2 and
  its points moved three quarters of the way onto Phong's curve, with each corner's
  point projected onto every surface meeting there (an orthonormal basis of the
  normals at that position, clustered within about 25 degrees). It is the same from
  either side of an edge, so there are no gaps, a rim curves along its length and stays
  sharp, and a box stays a box. All vertex elements are interpolated (blend indices
  and packed normals taken from the nearest corner), and the game's shaders draw the
  result. `metal_render.m` `prop_swap_for`: world-view draws to the back buffer whose
  vertex shader reads no bone weights, with no lightmap coordinates (the map itself),
  static vertex buffers, 8 to 20,000 triangles; skipped where nothing moves more than a
  thousandth of a triangle; at most 768 MB in all.
- Verified: one headless run, sm_asylum_1 frame 780 (`BL_TAA=1`): 16 props smoothed
  (7 MB), the bar stools' seats and bases rounder, with no gaps or other faults seen.
  Then the author's own window run: the round bar tables up close, smooth with no gaps.
  Not verified: other maps, the time it adds at map load, and frame rate.

## 2026-10-26: ambient occlusion with XeGTAO's depth copies and visibility bitmasks

- The AO was plain GTAO (2 slices of 4 steps a side, one horizon each way), which left
  grainy dark fuzz around thin parts (Jeanette's collar and neck) and dark halos behind
  them. Two changes in `metal_render.m`, both from published methods:
  1. XeGTAO's depth pyramid: 4 smaller copies of the half-resolution view depth
     (`ao_mip`, `ao_occlusion`), each pixel a weighted average of 4 that leans to the
     farthest. Steps longer than 2^3.3 pixels read the smaller copies, so they land on
     steady values. Now 3 slices of 6 steps a side.
  2. Visibility bitmasks (Therrien, Levesque and Gilet 2023) in place of the two
     horizons: each slice's half circle is 32 sectors, cosine weighted, and each sample
     is taken to be `BL_AO_THICKNESS` world units deep (default 16), so light gets in
     behind thin things.
- Fixed on the way: the result is divided by the slices' total weight, so surfaces
  facing away from the camera come out fully unshaded (before, low-poly faces showed).
- Verified: headless runs of the Jeanette dialogue (sm_asylum_1, frame 1500), AO alone
  and in game, against the old AO: no grain at the collar, no halos, no facets. Then the
  author's own window run: approved. Not verified: other maps, and the cost (timing runs
  were shared with other GPU work).

## 2026-10-26: bloom and eye adaptation (BL_BLOOM, BL_EXPOSURE); sharpening removed

- Bloom without HDR (the HDR path is broken for now): after the post effects, a bright
  pass on the SDR colour (threshold 0.6, soft knee, weighted by 1/(1 + brightness) so
  single bright pixels don't flicker), six levels of downsampling and a tent upsample
  back to half size, added to the picture at strength 0.35. `BL_BLOOM=0|1|show`,
  `BL_BLOOM_STRENGTH`, `BL_BLOOM_THRESHOLD`.
- Eye adaptation: a compute pass takes the geometric mean brightness of 64x36 points of
  the picture, weighted towards the centre, and aims the exposure at
  (0.095 / mean)^0.4, held between 0.8 and 1.3, easing there over about half a second
  (and jumping straight there after a pause, such as a load). The value stays on the GPU.
  Without tone mapping a soft shoulder keeps the brightened picture from clipping.
  `BL_EXPOSURE=0|1|show`, `BL_EXPOSURE_RANGE`. `BL_BLOOM_AT=n` (debugging) turns both on
  from frame n.
- A first test run hung at start-up: the exposure log in `d3d_render_present` asked for
  its buffer before the Metal device existed. It now waits for the device.
- Verified: headless sm_asylum_1 bar entrance, frames 780 (off) and 900 (on) of one run:
  exposure 1.14 (picture brightness 0.068), the green neon under the counter glows softly
  onto the panel and stool tops, mean picture level 21.8 to 24.5 of 255. Then the author's
  own window run: the exposure went from 0.80 to 1.18 between lit areas, the bar and the
  streets, as meant. Not verified: frame rate.
- Bloom and eye adaptation are now check boxes on the Visual options tab ("Bloom" and
  "Eye Adaptation", below "Shadows" in the right-hand column, `bl_vgui.c`), saved in the
  registry like the other effects (values `Bloom`, `EyeAdaptation`). Unlike the others
  they are on until unticked. `BL_BLOOM` and `BL_EXPOSURE`, when set, still win over the
  boxes. Built; not yet seen in a window.
- Sharpening (`BL_SHARPEN`, its check box and the pass in post_apply) is removed. That
  was another session's change; it goes in with these because the effect list, the
  check boxes and post_apply are built on it.

## 2026-10-26: baked light read smoothly (BL_LIGHTMAP_SMOOTH); prop smoothing off

- Prop smoothing (`BL_PROP_TESS`) is now off by default: in the author's own play it spoiled
  the textures of many props. A per-model approach made offline (Blender) and checked by
  eye is the proposed replacement; nothing of it is built yet.
- The map's lightmaps sit in shared pages, each surface's rectangle packed edge to edge
  (sm_asylum_1: one 512x256 page). Bilinear filtering shows their low resolution as
  blocks and steps. `metal_render.m` `lightmap_for` finds the draws that read a page (a
  one-level 32-bit texture sampled with TEXCOORD1 as it is, which
  `d3d_shader_sample_coord` and `d3d_shader_lightmap_coord` check in the shaders' bytecode),
  joins the triangles that share lightmap coordinates into surfaces, and notes each
  surface's rectangle on every texel of it in an RGBA16Uint texture the page's size (once
  per vertex and index range). The shaders' reads of the page become `bl_lightmap`
  (d3d9_shader.c): Catmull-Rom over 4x4 texels, clamped to the four nearest so it does not
  ring, every read kept inside the surface's rectangle. A first try with a cubic B-spline
  blurred away small shadows (the bar stools' on the counter front) and was replaced.
- `BL_LIGHTMAP_SMOOTH_AT=n` (debugging) turns it on from frame n, for a before and after
  in one run.
- Verified: headless sm_asylum_1, frames 780 (off) and 840 (on) of one run: 3,333
  surfaces on the page, 97 texels claimed by two (read bilinear); the counter front's
  shadows keep their depth with smoother edges; the floor barely changes (its glow is
  mostly reflection).
- Bump-mapped surfaces read three copies of their lightmap, one per bump direction, side
  by side on the page after the flat one: their vertex shaders add TEXCOORD2, the step to
  the next copy, scaled by a constant, to TEXCOORD1 (`d3d_shader_lightmap_coord` checks
  this pattern). Their rectangles are noted for all four copies, and every sampler of the
  draw that reads the page is smoothed. `BL_DRAW_DUMP=lightmap` dumps, and the log names
  once per pair of shaders, any draw still reading a known page plain.
- Verified: headless sm_asylum_1, frames 780 (off) and 840 (on) of one run: no draw read
  the page plain after the switch; the bump-mapped frieze above the bar is smoother with
  no seams or wrong colours. Not verified: other maps, a window run, frame rate.
- The smoother lightmaps kept reading surfaces again: in a long window run the surface
  count climbed from about 9,000 to 382,000, more than the page has texels. Two causes in
  `lightmap_for`. Some world geometry is drawn from dynamic buffers that are filled
  somewhere new each frame, so a key made of the buffer, the range and a sample of its
  indices was new every time. And the key's padding was never cleared, so equal keys
  could still compare unequal. Ranges of static buffers keep the old key, now with its
  padding cleared. Ranges of dynamic buffers are keyed by a hash of the lightmap
  coordinates read from them. A page's set of known draws is emptied if it ever reaches
  65,536; reading a draw again does no harm. A surface now counts only when it notes a
  texel nothing noted before, and the log adds how many draws were read.
- Built; not run. A window run's log should show the surfaces and draws-read counts
  levelling off once the map has been looked around.

## 2026-10-26: hair under-layer lifted

- Jeanette's hair cards sit over the game's own hair triangles, whose texture
  (`jeanette_hair_1`) is much darker than the cards (mean colour about 67,52,36 against
  180,143,105). Where the cards thin out, that dark core showed through as black streaks.
  `tex_detail.m` `hair_base_color` now makes a copy of the base texture in which texels
  darker than 0.8 of the cards' mean colour are lifted up to it (keeping a little of
  their own variation); lighter texels, such as the fringe locks, are left as they are.
  The renderer draws the base triangles with that copy. A first try that scaled the whole
  texture turned the fringe almost white and was replaced.
- Verified: headless sm_asylum_1, Jeanette close up: 80% of the base texture's texels
  lifted; fewer black streaks at the pigtail ends, fringe unchanged. The dark-speck count
  is not a reliable measure here (her pose differs between runs). Not verified: a window
  run.

## 2026-10-26: bounced light (BL_SSIL), ported from Godot's SSIL

- Light bounced off what is on screen onto what is near it, for colour the lightmaps
  cannot carry: the bar's green neon on the floor and stools, club lights on walls and
  people. A port of Godot 4.4's screen-space indirect lighting (Intel's ASSAO turned into
  indirect light) with kubaofc123's changes (github.com/kubaofc123/
  godot-feature-updated_screen_space_shaders: twice the taps, interleaved gradient noise,
  a smaller sampling disk). MIT; the notices are in `metal_render.m`'s bounced light
  section.
- Godot's high preset: 12 taps of two samples, the longer ones reading the AO's smaller
  depth copies (now made once a frame for both, `ao_depth_copies`), depth edges, haloing
  reduction, and two edge-aware blur passes after.
- Differences from Godot: half resolution on the AO's view depth instead of four
  deinterleaved layers (each pixel takes its layer's sample pattern); normals rebuilt from
  that depth; this frame's world view as the colour (a half-resolution copy, mipmapped,
  read at Godot's 1/32 level) rather than last frame's reprojected; no adaptive pass.
  Godot multiplies the result by each surface's albedo, which the game's shaders do not
  give, so `post_apply` uses the pixel's own hue at half brightness in its place.
- "Bounced Light" check box on the Visual tab, under "Eye Adaptation", on until unticked
  (registry value `BouncedLight`). `BL_SSIL=0|1|show` wins over it; `BL_SSIL_RADIUS`
  (128 world units), `BL_SSIL_STRENGTH`, `BL_SSIL_BLUR` (2).
- Verified: it builds, and the shaders compile offline with `xcrun metal`. Not verified:
  how it looks, its strength, its cost, the check box's place on the page.
- The author's window run, on and off in the bar: the change was hard to see (a little
  warmth on the red walls and floor). The strength is now 1 (was 0.5), and under TAA the
  noise pattern turns each frame (interleaved gradient noise offset by the frame, as in
  Jimenez 2014) and the result is blended with last frame's along the camera's motion
  vectors, kept within its 3x3 neighbourhood's range (`ssil_history`), so it is steadier.
  Built and the shaders compile; not yet seen.
- The author's next window run (the alcove by the bar, on and off): the bounce showed, but
  as an even lift of the whole alcove (red walls lighting each other, green from the
  floor), with little spill from the neon. Two changes: each sample reads the colour copy
  at a level that grows with its distance, as the depth does (level 1 for the nearest, up
  to Godot's 1/32 of the screen for the farthest), so thin neon strips are not averaged
  away; and only light brighter than what the receiving pixel already has bounces
  (per channel, against the colour copy at the pixel), because the lightmaps already hold
  the bounce between the map's surfaces. Built and the shaders compile; not yet seen.
- Two more, at the author's request. Cleaner edges: the half-resolution result is brought to
  full resolution in its own pass (`ssil_upscale`), each of the four half-resolution
  pixels around weighted by how close its view depth is to the full-resolution pixel's
  (from the depth buffer), or the closest one where none is close, so a wall's bounce no
  longer leaks onto the outline of a character in front. More than one bounce: last
  frame's half-resolution result is added into the colour copy at half strength, tinted
  as post_apply tints it and moved along the TAA motion vectors when TAA is on, so light
  bounces on from what it lit and reaches round corners; each further bounce is halved
  again, so it cannot build up. Skipped on a camera cut. Built and the shaders compile;
  not yet seen.
- The real surface colour, at the author's request, in place of the hue guessed from the
  lit colour. With bounced light on, the world view's passes on the back buffer get a
  third colour attachment (`albedo_texture`, RGBA8, cleared to 0 with the frame), and
  every draw there that replaces the colour writes its surface's colour into it
  (`d3d_shader_variant albedo`): for game shaders, the first plain 2D texture the shader
  reads (lightmaps, shadow-atlas reads and cubemaps left out), sampled again at the same
  coordinate after the body; for the fixed-function stages, stage 0's 2D texture; mid
  grey for shaders that read none. Draws that blend keep what is there, like the
  reflection info. post_apply multiplies the bounced light by it, and the second bounce
  is tinted by it too. `BL_SSIL=albedo` shows it. `tests/shader_test` gained an
  info/albedo variant: 5388 compiled, 0 failed over the dumped shaders. Runtime built;
  not yet seen in the game.

## 2026-10-26: lighting rebake, step 1: reading the maps' surfaces

The plan: bake each map's lightmaps again on the GPU when it loads (sharper shadows, more
luxels, several bounces, cached to disk), in place of the 2004 ones. Step 1 only reads
what that needs; nothing is baked or drawn differently yet.

- `bl_bsp.c` gains `bl_bsp_world_load`: from the map's .bsp (the player's own file, read
  when the game opens it, as the volumetric light's lights already were) the vertices,
  each face's corners (surfedges and edges), plane, texinfo (texture and lightmap axes,
  flags), owning model, light styles, lightmap corner and size and its offset in the
  lighting lump; the texture names and reflectivity (the mean colours the map compiler
  bounced light with); every world light (point, spot, glowing surfaces, sun, sky); and
  the lighting lump itself.
- Bloodlines' VBSP 17 faces are 104 bytes: later Source versions' fields plus eight light styles
  and eight day and eight night bytes, and a mean colour per style. Found by the face
  lump's size (3193 x 104 in sm_asylum_1) and confirmed by the lightmaps: every lit
  face's samples, (w + 1) x (h + 1) x styles, x 4 for bump-mapped faces, tile the
  lighting lump exactly.
- Two layouts: the maps the Unofficial Patch compiled again (27 of 209) hold each face's
  mean colour per style just before its samples, as later Source versions' do; the original maps
  do not. The reader tells them apart by which one fills the lump exactly
  (`world->means`).
- `bl_bsp_world_check`, also run at each map's load ("[bsp] ..." in the log), and
  `tests/bsp_check`: each face's samples inside the lump, none overlapping, and every
  corner's lightmap coordinate inside its lightmap. All 209 maps (101 original, 108 from
  the Unofficial Patch) as expected; sm_asylum_1 has 3193 faces, 2991 lit and all
  bump-mapped, and 448 lights (25 point, 47 spot, 376 glowing surfaces). No corner
  falls outside its lightmap on any map.
- Not read yet: displacements (8848 faces over all maps, the outdoor terrain), whose
  lightmaps follow their grid; their lumps come with the bake. Not run in the game yet:
  the runtime builds with the load-time check in it.

## 2026-10-26: lighting rebake, step 2: the asylum baked on the GPU

The first bake, outside the game: `runtime/d3d9/lm_bake.m` bakes a map's lightmaps again
from its own lights and surfaces, and `tests/bake_view` compares them with the 2004 ones.
Nothing in the game uses it yet (step 3).

- Four times the luxels along each side (16 times as many), each placed on its face and
  pulled inside the face's outline where the lightmap's grid runs past its edge.
- Direct light as vrad works it out (point, spot and glowing-surface falloff, sun and sky
  only where a ray reaches a sky face), for the flat light and the three bump directions.
  Shadows are ray-traced with Metal's ray tracing (M1 runs it without hardware for it):
  16 rays per light to points over a ball 6 units across, so shadow edges fade over a
  few luxels instead of stepping.
- Three bounces: 512 cosine-weighted rays per luxel read the light where they land from
  the pass before, times that texture's reflectivity; each bounce is blurred within its
  face over about one of the map's own luxels, which takes away the rays' speckle.
- The occluders are the world's faces (not see-through ones or brush entities, as vrad
  leaves them out). Brush entities' faces (doors, drapery, grates) are in their model's
  own space: they are now placed at their entity's origin from the entity lump; before
  that a quarter of the faces came out black.
- A face's normal is its plane's as stored; the side byte belongs to the BSP node, and
  flipping by it had turned ceilings to face up.
- sm_asylum_1: 697,727 luxels, 5,677 occluding triangles, 440 lights, 3 bounces in
  1.1 s on the M4 Pro. Against the 2004 lightmaps: 1.33 times as bright over the map by
  area; per face a median of 1.12, quartiles 0.94 to 1.50.
- `bake_view` draws six views with the texture's mean colour times the light (no
  textures, normal maps or models), the old and new with the same exposure, into
  `build/bake/`. The new: sharp spotlight pools on the bar top and floor, the light
  fittings' pools on the walls, and shadows where the old had a smooth wash.
- Not done: shadows from props (their models are in the game's archives), displacements,
  and lights with a style (switching or flickering ones; style 0 only). Not run in the game.
- Why the new bake is brighter (measured, not fixed): next to the lights the direct light
  matches the old to within 0.8 to 1.2 times, so the falloff is right. The extra light is
  where the 2004 bake had props in the way: static props cast shadows in it (their
  collision models, .phy; flag 0x10 turns it off). In Jeanette's room a painting on the
  wall leaves a sharp-edged dark patch where the art light behind the stage_light model
  aims; the new bake lights the whole wall. 84 of the map's 440 lights sit within 32
  units of a prop; faces those lights mostly light come out 1.42 times as bright, the
  rest 1.19 (furniture also blocks bounced light). 33 of the map's 45 prop models cast
  shadows, 26 of them with a .phy in the game's archives (the old IVP format, no "VPHY"
  header). A flat scale-down would darken the places that already match.

## 2026-10-26: lighting rebake: prop shadows

- `runtime/bl_props.c`: the map's static props (game lump "sprp", version 4, 56 bytes a
  prop), each one that casts shadows (flag 0x10 clear) placed with its collision model.
  The .phy comes from the player's files: the mod's folder, then Vampire's, loose files
  before pack*.vpk (Bloodlines' archives: the directory at the end, its count and offset
  in the last 9 bytes). The .phy is the old IVP format: a 16-byte header, then per solid
  its size and a compact surface ("IVPS" at 44, the ledge tree's offset at 32); the tree's
  leaves are convex ledges, triangles over 16-byte points in metres with Havok's Y and Z
  swapped and Y negated. Placed with the Source engine's AngleMatrix.
- Checked against the old bake: the painting in Jeanette's room comes out 192 tall and 140
  wide, 2.4 units off the wall, and its edges land within two units of the sharp dark
  patch the 2004 lightmap has there.
- The bake adds them to the ray tracing as one more unlit face: they block direct and
  bounced light and give none back. sm_asylum_1: 103 props, 80 casting shadows, 36 of
  those with a collision model, 996 triangles; the bake takes 1.0 s.
- Brightness against the 2004 lightmaps: 1.15 over the map by area (was 1.33), direct
  light alone 1.00; per face a median of 1.10, quartiles 0.94 to 1.47.
- What is left, measured per light on luxels one light mostly lights: point lights come
  out at 0.86 to 1.17 of the formula in the old bake; spot lights inside light fittings
  that have no collision model are dimmer there (the bar's ceiling lights about 0.55, the
  stage light in Jeanette's room close to 0). So vrad shaded those lights with the
  fittings' visible meshes; the new bake lets them through. Their models are Bloodlines'
  own .mdl version (2531, vertices in the .mdl, strips in the .dx80.vtx), not read yet.

## 2026-10-26: lighting rebake: props without a collision model

- `bl_props.c` now also reads Bloodlines' own models: .mdl version 2531 (names 128 bytes,
  the vertices inside the .mdl in one of three formats: 44 bytes with float positions,
  or 12 or 8 bytes with positions as 16-bit steps from the model's minimum) and
  .dx80.vtx version 107 (later Source versions' layout but for 20-byte strip groups: a table of
  16-bit vertex numbers and triangle lists). Checked: the painting's mesh has the same
  bounds as its .phy and its .mdl hull; the stage light's mesh is 37 x 28 x 36 units
  round its spot light.
- The meshes alone did not match the 2004 bake: the stage light is open at its lens, so
  its spot still lit the wall at three times the old brightness. Five rules were baked and
  compared with the old lightmaps; the one that matches: box props (solid type 3) cast
  their model's box (the hull at 0xb4 and 0xc0 in the .mdl), which closes the stage light
  round its spot; others cast their .phy, and props with no .phy their visible mesh (the
  bar tables, which bring the floor round them closer to the old). sm_asylum_1: 80 props
  casting shadows, 34 as boxes, 35 by collision model, 11 by mesh; 3422 triangles.
- The soft shadows' sample points round each light are now the same for every luxel (seeded
  by the light), where they were drawn per luxel: lights at the edge of a prop's box had
  left the walls speckled.
- Brightness against the 2004 lightmaps: 1.07 over the map by area (1.15 with collision
  models only, 1.33 with no props); direct light alone 0.93; per face a median of 1.07,
  quartiles 0.92 to 1.44. The walls round the painting: 0.044 and 0.060 against the old
  0.030 and 0.037 (were 0.094 and 0.119). The bake takes 1.0 s.
- Still brighter than the old, not explained: the bar's ceiling lights' spots (about half
  as bright in the old). Their fittings are thin discs above the lights, so neither box
  nor mesh shades them.

## 2026-10-26: lighting rebake, step 3: the rebake in the game ("Rebaked Lighting")

- New Visual option "Rebaked Lighting" (BL_REBAKE, registry RebakedLighting, off by
  default), the tenth box, under "Bounced Light".
- The bake's grid now lines up with the game's lightmaps: (size + 1) x 4 luxels a side,
  luxel x at lightmap s = mins + (x + 0.5) / 4 - 0.5, so each of the game's texels holds 4 x 4
  of the bake's exactly (before: size x 4 + 1, corner to corner). sm_asylum_1: 982,640
  luxels, 1.4 s; 1.05 times as bright as the 2004 lightmaps by area (was 1.07).
- `bl_bsp` hands each map it reads over to the rebake (`bl_rebake_note_map`) instead of
  freeing it; the renderer's first lightmapped draw with the option on starts the bake on
  a thread of its own (`bl_rebake_get`), and a bake for a map no longer open is dropped.
- The renderer (metal_render.m, "the lighting rebake in the game"): each surface it finds
  on a lightmap page is noted with three corners (position and lightmap coordinates) and
  matched to the map face with those corners whose lightmap, placed where the coordinates
  say, starts on a whole texel. The face's bake goes into a page 4 times the size
  (RGBA16Float), its rectangle is marked in a copy of the rectangles texture (x0 + 0x8000),
  and the shader reads the big page there with the same cubic (`bl_lightmap_rebaked`).
- The game's pages hold the light encoded (gamma, overbright). The encoding is learnt
  from the pages: the map's own samples against the bytes the game wrote for them, the
  mean linear light per byte and channel, from the first 4000 samples matched; the bake is
  encoded back through it, between bytes where it falls between.
- Left as the game has them: faces with a light style (switching and flickering lights),
  displacements, and what dynamic lights add to the page. Needs the smooth lightmaps
  (BL_LIGHTMAP_SMOOTH, on by default).
- Verified: the runtime builds and links; `shader_test` compiles all 898 dumped shaders in
  the lightmap and the rebake variants (7184 compiles, none failed). Not verified yet: the
  matching, the encoding and the look in the game (the author's test). The log says
  "[metal] rebake: the lightmaps' encoding learnt ..." and, every 300 frames, faces filled
  and surfaces matched to none.
- Fixes after the first test in the game (the author saw no change):
  - The option box sat below the page's bottom edge; the right-hand column now starts one
    row higher.
  - No surface matched: every asylum face has the bump directions' samples, but the page
    holds their copies only for bump-mapped materials, and the match asked for them.
    Now 547 faces match in the first view, 7 surfaces match none (their corners are on no
    face).
  - The asylum came out magenta where it is green: the game adds dynamic light (the green
    neon) to its page as it runs, which the map's samples do not hold (mean bytes red,
    green, blue 20.5 21.3 10.5 on the page against 14.2 10.2 7.8 from the samples). The
    rebake now goes in as a change: the page as the game has it, plus the bake encoded,
    less the old samples encoded (a second texture at [[texture(17)]], the page's size), so
    the dynamic light stays and the encoding's errors cancel. Each byte's light is now the
    upper quarter of what is seen with it (dynamic light makes some texels brighter than
    their samples), learnt only from texels the game did not scale down.
- Verified: headless sm_asylum_1, frame 950 of one run each with BL_REBAKE=0 and 1
  (build/bake/game/off_950.png, on5_950.png): the green neon stays, the counter front
  shows the rebake's pools of light between the stools. But the author found it looks
  awful: the floor and the counter front are blotched orange, green and purple where the
  old light is an even green.
- Why, measured against the 2004 lightmaps on the asylum's bump-mapped faces (56,868
  luxels, the bake taken down to the game's size): each of the four sets is closest to
  its own (so the bump directions are right), but they differ by 0.057 a luxel on a mean
  of 0.124 (about half). More bounce rays (4096) or a wider blur change nothing, and the
  direct light alone differs as much: the difference is in the direct light's shadows,
  not noise. So the bake is not yet close enough to the old one, luxel by luxel, to swap
  in; area-wide brightness (1.05) hid it. Debugging: BL_BAKE_RAYS, BL_BAKE_BLUR.
- Shelved (the author's call): the "Rebaked Lighting" box is gone from the Visual tab and
  the registry value is no longer read; the rebake runs only with BL_REBAKE=1, for working
  on it. Off, nothing of it runs in the game: no bake starts and the lightmaps are read
  as before. What it would need: the bake's direct light matched to vrad's light by light
  and luxel by luxel (shadows above all), before it goes into the game again.

## 2026-10-26: global illumination from light probes ("Global Illumination")

- Rendered, not ray traced (M1 is the baseline): runtime/d3d9/gi_probes.m. When the game
  opens a map, bl_bsp hands its surfaces over (bl_map_note, which also tells the shelved
  rebake the path); on the first frame after, a thread captures probes: a grid 64 units
  apart, a probe wherever the map is open (BSP leaf not solid, in a cluster) with a floor
  within 160 units below, so only where models go. Each probe is six 16 x 16 views of the
  map (its lightmaps on each texture's mean colour, glowing surfaces at their surface
  lights' radiance, the sky at its ambient light's), drawn 341 probes per instanced draw
  into the layers of one texture; a compute pass sums each probe's views per axis
  direction into an ambient cube (and, kept for later, the map's point and spot lights
  it can see). Probes that see much back face (inside a wall) are dropped.
- Timing (tests/gi_view.m, M4 Pro): asylum 311 probes 0.07 s; Chinatown hub 9,477 1.0 s;
  Hollywood hub 20,414 2.0 s; Santa Monica hub 23,207 2.7 s; downtown hub 16,293 3.4 s.
  No cache needed; until a map's probes are ready its models keep the game's light.
- Use (metal_render.m gi_light): the game lights models from the ambient cube in c21..c26
  (640 of the 860 vertex shaders seen read it; the shader parser now records the constants
  each shader reads). Its same-from-every-side part (the per-channel minimum over the six
  sides: the lightmap under the model) is swapped for the probes' light at the model's
  place (c48..c50 w: the model's or its first bone's), at the same mean brightness, so
  each side takes the colour and share of the light from that way; the lights the game
  folded into the cube stay. BL_GI, BL_GI_MIX, BL_GI_LOG; a tenth box on the Visual tab
  (the column moved up a row). Not yet: static props and displacements in the captures.
- Verified: builds; captures on five maps as above. Not yet seen in the game.
- Stronger (the author's ask: the first version did not show): the whole cube now comes from
  the probes, their surfaces' and lights' light together, each side at its share of the
  probes' mean times the game's mean brightness (capped at four times it), mixed in by
  BL_GI_MIX. Before and after pictures in build/gi/.

## 2026-10-26: load times, hitches and GPU time

Measured on the asylum (sm_asylum_1, M4 Pro, 1080p, headless runs one at a time).
- Start-up and map load: FileSystem_Stdio's wildcard search matcher walked its file
  tree with string work per entry; replaced by a native one (modules/README.md) along with
  native strnicmp/stricmp signatures (crt/signatures.txt). Start-up before the movies
  10.4 s to 1.0 s; the slowest frame while the map loads 6.3 s to 1.0 s; loading screen
  to playing about 12 s to about 6 s.
- Textures loaded ahead: when the game fills a texture's top level (d3d_image_changed,
  first fill only), its upscale (tex_hires.m), PBR maps and character normal map
  (tex_detail.m) start loading on other threads; the draws take them when ready, waiting
  if one is still loading. The level's first frame spent 1.1 s on these, now about 40 ms.
  BL_PREFETCH=0 turns it off. Same pictures with it on (checked at frame 950).
- GPU: BL_GPU_STATS=2 times each pass (Metal counter samples at pass boundaries, each
  pass charged from the end of the one before), named per shader for the haze, skin and
  bounced light. 15.1 ms a frame to 11.4 ms:
  - the haze (fog_scatter) takes each light only over the steps of the view ray it can
    reach: inside its range, and where it could still add a 4096th of the haze. 3.0 to
    1.3 ms; the picture is the same (only the bartender's animation and the HUD differ).
  - the bounced light's trace reads its normals as RGBA8Snorm and its colour copy as
    RG11B10Float instead of RGBA16Float (it reads them 24 times a pixel). 3.2 to 1.8 ms;
    the picture differs by at most 1 level outside moving things.
  What is left: the game's own passes 4.1 ms, the occlusion 0.8, TAA 0.6, the rest small.
- CPU: getenv("BL_COM_BT") ran on every COM call when unset (bl_com_trace_c); the
  character normal map lookup made a key string per draw (now a small table in front of
  the cache).
- Hitches: BL_HITCH=ms logs slow frames with the time in shaders, textures, PBR maps,
  normal maps, waiting for the GPU and presenting; BL_HITCH_STACKS=ms (runtime/bl_hitch.c)
  samples the game thread's stack every 2 ms through a slow frame. The few 30 to 90 ms
  frames in the first seconds of the level are none of those: they are the game's own
  code (engine, vampire.dll, StudioRender), about 40% of the samples in the x87 helpers.
  Making those faster is its own piece of work (SR_INLINE=1 inlining was slower before).
- Not yet checked on an M1, nor with a window (the author's test).

## 2026-10-26: x87 speed-up looked into (no change kept)

Measured on the Santa Monica hub (sm_hub_1, M4 Pro), headless, one run at a time.
- The game caps itself at about 63 frames a second by spinning (fps_max): uncapped
  (`+fps_max 1000`) and with the screen effects off, the game thread needs about 5.5 ms a
  frame. BL_HITCH now also prints, every 100 frames, the mean frame time and the part not
  spent waiting for the GPU.
- Where that goes (5 s `sample` of steady play, the game thread's own time): translated
  game code 68%, the x87 helpers 15%, the renderer about 8%, the rest system code. The
  helpers' share was higher (about 40%) only in the busy first seconds of a level.
- SR_INLINE=1 never inlined the helpers: they are compiled for apple-m1 and the translated
  procs carry no target, so opt refuses ("conflicting target features"); the 2026-10-23
  "6% slower" was the same calls to internal copies. An opt plugin that gave the procs the
  helpers' target and told opt that guest memory and the CPU state never overlap (scoped
  alias metadata; addresses made from a helper's returned pointer left alone) did inline
  them all.
- Result, uncapped hub with effects off: original 5.4 to 6.1 ms a frame; alias metadata
  alone no change; inlined about the same in steady play and a few percent better in the
  first seconds, within run-to-run noise. Kept the original build: no gain worth the risk
  of a wrong alias assumption. The plugin's source is in build/analysis/guest_alias_pass.cpp.
- What would help: the translated code's own speed (68%), not the x87 helpers. Even all
  of the helpers' time is under 1 ms a frame here.

## 2026-10-26: Metal 4, stage 1 (the renderer's frame); macOS 26 required

The renderer (runtime/d3d9/metal_render.m) now draws every frame through Metal 4, and the
runtime, boot and modules are built for macOS 26 (`-mmacosx-version-min=26.0`; module
objects built for 14 still link). The game stops with a message on a GPU without Metal 4.

- runtime/d3d9/mtl4.{h,m}: render and compute encoders that take the Metal 3 calls the
  renderer was written with, so most call sites only changed type. Bindings go into three
  argument tables (vertex, fragment, compute) that are reused, since Metal takes a copy at
  each draw; `set*Bytes` copies into the frame's upload space; blits are compute-encoder
  copies, each waiting for the command before it.
- Residency and lifetime: everything bound (and render targets, MetalFX's textures) is
  added to one residency set on first use and held until unused for 300 frames; texture
  views keep their parent with them. The drawable's texture is left to the layer's own set.
- Order: every pass waits on one fence and updates it at its end, as Metal 3's tracking
  ordered them; MetalFX (now MTL4FXTemporalScaler, built with an MTL4Compiler) takes the
  same fence.
- Frames: one MTL4CommandBuffer, an allocator per frame in flight (reset once the GPU is
  done with that frame), commit feedback for the frame semaphore, GPU time and errors;
  the drawable is waited for, signalled and presented on the queue. Reading a target back
  waits on a shared event. BL_GPU_STATS=2 uses an MTL4CounterHeap.
- Character tessellation (2026-10-25): Metal 4 has no tessellator. The shader now runs once
  per vertex into a buffer (a draw with rasterization off), then each triangle is drawn as
  an instance of an n x n grid that weights its corners (d3d9_shader.c, draw_patches).
  Found while checking it: the Metal 3 version never split anything. Its factors were
  stored as the integer 3 in half-float fields (a tiny number, so factor 1), and its
  pictures matched the untessellated ones. Really split, Phong at 0.75 puffs faces up
  enough to cover the eyes, so the strength is now BL_TESS_ROUND (0 to 1, default 0: not
  split, as the game looked). BL_TESS still sets the props' split.
- Verified, headless sm_hub_1 (M4 Pro): with Metal API validation, no errors (only the
  "redundant call" hints Metal 3 also had). Frame 850 matches the Metal 3 build's (mean
  difference 1.1 of 255 with the same path). GPU time 11.8 ms a frame, Metal 3 12.5.
  Split with no rounding (a temporary switch), characters looked as unsplit (by eye; the
  animation moment differed).
- Not verified: anything in a window (presenting, pacing, HDR and deep-colour output to
  the drawable never run headless), other levels, an M1.
- Still Metal 3: the background queues of the lighting rebake (lm_bake.m) and the light
  probes (gi_probes.m). Next stage.

## 2026-10-26: Shadow Count looked into (no change made)

Static reading of client.dll and GameUI.dll only; nothing run.

- The Options > Visual "Shadow Count" slider (GameUI) runs from 1 to 2 and sets
  cl_v_shadow_count (default.cfg: 2).
- The character shadow setup in client.dll (the function at 0x1009e2d0, run per character
  and again for all characters when shadow settings change) asks the engine for at most 8
  lights near the character, sorts them by strength and keeps at most 7. Lights with zero
  strength are dropped (the cutoff is 0.0).
- cl_v_shadow_count is only tested as "more than 1": at 1 the lights are blended into one
  shadow; at 2 (or anything higher) each kept light casts its own shadow. So values above 2
  change nothing; the real limit is the 8 asked for and the 7 kept.
- Going from 7 to 8 is one constant. More than 8 needs a larger light list than the
  function's fixed 8-entry stack array, so the function would have to be replaced in the
  runtime.
- The shadow texture is 1024x1024 with each shadow in a 256x256 or 128x128 square, so it
  holds 16 large or 64 small shadows.
- Measured once, headless, sm_hub_1 frame 850 (the opening dialogue in the alley), with
  cl_v_shadows 3 and cl_v_shadow_count 2: one character cast 2 shadows (the same body, hat
  and attachment meshes drawn into two 256x256 squares); 4 of the 16 large squares were in
  use. Nothing near the 7-light cap. One scene only: busier, brighter streets not measured.
- BL_DRAW_STATS' [drawsrc] lines now also print "at": the model's place, or its first
  bone's (c48..c50's w), which tells apart the characters drawn into the shadow texture.

## 2026-10-26: "Smooth Characters" and "Sharpening" boxes

- Smooth Characters (BL_ROUND, registry value SmoothCharacters, on until unticked):
  characters' split triangles move BL_TESS_ROUND (now default 0.25, was 0 and off) of the
  way onto Phong's curve, so chins and cheeks soften without the puffing seen at 0.75.
  Unticked, characters are drawn as the game made them.
- Sharpening (BL_SHARPEN, registry value SharpenAfterAA, on until unticked): the copy of
  the TAA's picture back into the back buffer (taa_copy in taa_resolve) sharpens it,
  contrast adaptive like AMD's CAS, BL_SHARPEN_STRENGTH (default 0.3). It runs after the
  anti-aliasing and before the HUD; the old sharpening (removed 2026-10-26) ran before the
  anti-aliasing. It has no hair exception like the old one had; to check: dark specks
  beside bright hair strands.
- Boxes: "Smooth Characters" above the Shadow Count slider, "Sharpening" a row above the
  right-hand column (bl_vgui.c).
- Verified: builds; the TAA shader compiles offline. Not verified: anything on screen (the
  boxes' places, the look), left for the author's window run.

## 2026-10-26: "Enhanced" options tab

- The author asked to tidy the Visual tab: twelve check boxes had filled every gap between
  its own controls. The options dialog now has an "Enhanced" tab after "Visual", and all
  twelve boxes moved there, in two columns of six (lighting: Ambient Occlusion,
  Reflections, Volumetric Light, Shadows, Bounced Light, Global Illumination; picture
  and characters: HDR, Bloom, Eye Adaptation, Sharpening, Skin Scattering, Smooth
  Characters). The Visual tab is the game's own again.
- How: GameUI's `PropertyDialog::AddPage` (0x10024eb0) is replaced by
  `bl_vgui_AddPage` (runtime/bl_vgui.c), which adds a plain `PropertyPage` after the
  Visual tab; the Visual tab's OnResetData still makes the boxes (now on the new page),
  with the font and scale of its "Combat effects" box. GameUI re-translated (17 s).
- Settings are unchanged (the same registry values).
- First window run: no tab. The Visual tab was matched by the address of its title, but
  GameUI is not loaded at its own base; it is now matched by the title's text.
- Second window run (the author's screenshot): the tab and both columns showed, working.
- Tidied at the author's ask: three columns around the page's middle, each under a heading
  (vgui::Label, 0x10023730, aliased GameUI_Label_ctor): "Lighting" (Global Illumination,
  Bounced Light, Ambient Occlusion, Volumetric Light), "Camera" (HDR, Bloom, Eye
  Adaptation, Sharpening), "Surfaces & Characters" (Shadows, Reflections, Skin Scattering,
  Smooth Characters). Built; not yet seen.

## 2026-10-26: Rebuilt head test (Jeanette, still renders only, nothing in the game)

Tried rebuilding one character's head on MakeHuman's CC0 base head (`tools/heads/`):
`export_head.py` takes the mesh and flex keys out of the Blender import,
`fit_head.py` fits the base head to the game's face and binds every new vertex to a face
triangle (barycentric place plus an offset in the triangle's own axes), and
`render_head.py` renders old against new. The binding is exact at rest (error 0). It
follows the face through bones and flexes in the same way the hair strips do.

Fixes made along the way:
- The mouth cut is now a flood fill from inside the mouth that stops at forward-facing
  faces. The opening's edge lands where the lips meet: 52 vertices, where the old box cut
  gave 156 and tore the area round the mouth.
- The lips are mapped upper to upper and lower to lower, corner to corner. This removed
  a notch under the nose.
- Where the base head folds over the game's coarse face (the ears, the lid corners), it
  keeps its own shape. The ears are now real ears.
- UVs are worked out per corner, on one texture piece per triangle. This removed a
  smeared band at the collar.

Result: 2979 vertices and 5670 triangles, against the game face's 2136 triangles. Seen in
renders (`build/heads/jeanette_tex.png`): from the front the new head looks almost the
same as the old one, but its ears and side profile are better. Her ear texture looks
smeared, because it was painted for the game's flat ear. There are faint facets on the
cheek.

Not verified: expressions in the game. In Blender, the flex keys imported from the SMD
break the game's own teeth and lids at full weight, on the old head as much as the new
one, so the Blender test can only show that the new head copies the old face's movement.
It cannot show what the game's expressions really look like.

## 2026-10-26: "Skin Detail" box (pores and uneven shine on faces)

A new layer is drawn over the faces' original textures, which are left unchanged
(`ps_skin_detail` in d3d9_shader.c, called from ps_detail for skin that is not hair).
- It lays a grid on the face texture, with one cell every BL_SKIN_DETAIL_SIZE texels
  (default 3). Each cell gets either no pore or a small pit at a random place, size and
  depth, chosen by an integer hash.
- The pits tilt the skin's normal, so the game's lights pick them out, and they make the
  shine rougher where they are. The shine also varies in patches about fourteen pores
  wide.
- The layer fades out once a cell gets smaller than about a pixel, so it doesn't shimmer
  at a distance. No texture files are involved.

It applies only to textures whose file name has "face" or "head" in it and not "hair":
252 of the 1219 character textures (tex_detail.m, `bl_detail_is_face`). Body textures
mix skin and clothes, so they get none for now.

The constants gained a fifth header row (strength and pores across and down the
texture), so the lights start at bl_dl[5]. The setting is `SkinDetail` in the Native key,
on by default, with a "Skin Detail" box under "Surfaces & Characters" on the Enhanced tab.
BL_SKIN_DETAIL_STRENGTH (0 to 2, default 1) can be used for tuning.

Verified: the runtime builds, and the new shader code compiles on its own with Metal.
Not verified: how it looks in the game. That needs a window test, which the author will do.

## 2026-10-26: Skin detail on bodies' skin too

Skin Detail now covers body textures as well, limited to their skin by a mask made from
each texture's colours when its map loads (tex_detail.m `make_skin_mask`, an R8 texture
up to 512 across, bound at texture 18; bl_dl[4].w says a mask is in use).
- Skin is found by colour: warm (red over green over blue, with green a fair way above
  blue), slightly saturated, and not too dark.
- White and grey cloth, jeans, black leather and strong reds are left out.
- The mask is box-blurred and thresholded again so stray specks drop out.
- Faces keep no mask (all skin).

Checked on stills of five body textures. Jeanette's chest, arms and hands come out
clean and her shirt is left out. The damsel's bare midriff is found. Pale streaks on a
bum's brown jacket and bits of dark leather also pass, so they get faint pores.

A stricter test that tried to leave out olive tones was dropped, because it broke up
Jeanette's real skin.

Verified: the runtime builds, and the shader piece compiles on its own. Not verified: the
look in the game. The log prints "[detail] skin mask" with each body's skin share.

Fix: the author's first test run printed no mask lines, and a standalone test of the mask
code found 0% skin on Jeanette. Drawing her texture through Core Graphics had multiplied
its colour by the alpha channel, which on bodies is often a shine mask set to 0 over skin.
The raw bytes are now read (load_pixels), and the image is only drawn when its layout
needs it. Standalone results on bodies: Jeanette 31% skin (matching the still), bum 6%,
damsel 11%, the Brujah player body 10%. Goth girl 67%, mostly the skin-coloured padding
between texture pieces, which never shows on the model, but also parts of her cream corset.

## 2026-10-26: Gentler pores on bodies

The author said the body pores looked a bit much. Bodies' skin detail now runs at 0.7 of
the faces' strength (BL_SKIN_DETAIL_BODY, default 0.7). Faces are unchanged. Built; the
author is checking the look.

## 2026-10-26: "Cloth Detail" box (a fine weave on clothes)

Body textures now get a plain weave wherever their skin mask says the surface isn't skin
(`ps_skin_detail` in d3d9_shader.c, after the pores).
- Threads go one over and one under, with a thread every BL_CLOTH_DETAIL_SIZE texels
  (default 2).
- Each thread has its own thickness, chosen by a hash.
- The weave tilts the normal (0.05 at strength 1, BL_CLOTH_DETAIL_STRENGTH) and fades out
  where a thread gets smaller than about a pixel.
- It's generated in the shader, with no textures. Faces get none (no mask). Tongues,
  teeth and eyes get no mask now, so they get neither pores nor weave.

The constants gained a sixth header row (cloth strength and threads across and down the
texture), so the lights start at bl_dl[6]. bl_dl[4].w (is there a mask) is now set
whether or not Skin Detail is on.

The setting is `ClothDetail`, on by default, with a "Cloth Detail" box under "Surfaces &
Characters". The Enhanced tab's boxes are now 36 apart (they were 40) to fit a sixth row.

Step 1 is one general weave. Leather, buckles and other non-fabric parts get it too,
because colour can't tell fabrics apart.

Verified: the runtime builds, and the shader piece compiles on its own. Not verified: the
look in the game.

## 2026-10-26: Pores and weave sized in the world; the weave always on

In the author's screenshot, Danielle (a 256x256 head texture) had pores as big as scales,
because pore size was set in texels and her texture is low resolution. Pores and threads
are now set in world units instead.
- Sizes are BL_SKIN_DETAIL_SIZE (default 0.06) and BL_CLOTH_DETAIL_SIZE (default 0.08).
  Both were measured on Jeanette, whose look the author approved: 3 texels of her face
  texture and 2 of her body texture. The measurement used the Blender import's triangle
  areas against their UV areas, times the 52.49 that the hair tools found between the
  import and the game.
- The shader works out the world size of a texel from how position and texture
  coordinates change across the pixel (constant over a triangle).
- It takes the grids in steps of two either side of the wanted size and mixes the two by
  how close each is, so the size changes smoothly between triangles. Each step fades out
  on its own once its cells get smaller than a pixel.
- Bodies keep 0.7 of the faces' pore strength.

The author wanted Cloth Detail always on rather than as an option, so its box is gone and
the Enhanced tab is back to 40-apart boxes. BL_CLOTH_DETAIL=0 turns the weave off for
comparisons. The Skin Detail box stays.

Verified: the runtime builds, and the shader piece compiles on its own. Not verified: the
look in the game.

## 2026-10-26: Texel sizing back, with a limit only for coarse textures

The world sizing above weakened Jeanette's pores. Her wanted size fell between two grid
steps, so she got a mix of two half-strength patterns. The author had only asked for care
with some characters, so the change was too broad.

Sizes are back to texels (3 per pore, 2 per thread), so Jeanette and characters with
similar textures look exactly as before. The same hashes are used and one grid is drawn.
A limit only applies where a pore or thread would come out bigger in the world than:
- 0.10 world units on faces (BL_SKIN_DETAIL_MAX);
- 0.20 on bodies (_MAX_BODY);
- 0.13 for threads (BL_CLOTH_DETAIL_MAX).

These sit just above what 98% of Jeanette's face, body and shirt have, measured per
triangle from her model. There, and only there, the grid gets finer in steps of two,
mixed between steps. The constants gained a seventh row (texels per pore and per thread),
so the lights start at bl_dl[7].

Verified: the runtime builds, and the shader piece compiles on its own. Not verified: the
look in the game (Jeanette should be unchanged from the version the author approved, and
Danielle should have finer pores).

## 2026-10-26: Jeanette's body from a new picture

The author supplied a 2048x2048 picture of Jeanette's body texture in the original layout
(build/textures/characters/.../jeanette/jeanette_body_opaque2.png; the layout matches the
original, correlation 0.97). It replaces the upscaled copy the renderer draws:
- jeanette_body_u.png is the picture at 4096, keeping the old alpha (the original's shine mask);
- jeanette_body_n.png is remade from it with PBRify's normal model, at 1024 as before,
  because the pore and thread sizes count in that map's texels;
- jeanette_body_r.png is remade with PBRify's roughness model, at 2048.
The skin mask still comes from the game's own texture. The old three files are kept in
build/textures/characters_backup/jeanette_body_before_opaque2/.

Not verified: the look in the game.

## 2026-10-26: Jeanette's face and skirt from new pictures

The author supplied new pictures of Jeanette's face (2912x1440) and skirt (2048x2048), in
.../jeanette/Newtex/. The face matches the original's layout when stretched to 2:1
(correlation 0.99). The skirt covers all but 0.1% of the original's opaque part. Made as
for the body:
- jeanette_face_u.png at 4096x2048 and a new jeanette_skirt_u.png at 2048 (the skirt had
  no upscaled copy, so the renderer drew the game's own), each keeping the game texture's
  alpha (the skirt's alpha is its UV wireframe, as the game ships it);
- _n remade at the old sizes, 1024x512 and 1024, so pore and thread sizes stay;
- _r remade at the pictures' size.
The old files are in build/textures/characters_backup/jeanette_face_skirt_before_newtex/
(the skirt had no _u, so deleting jeanette_skirt_u.png goes back to the game's skirt).

Not verified: the look in the game.

## 2026-10-26: no Gigapixel upscales

The author wants no Gigapixel upscales in use. Comparing each file the renderer reads
(_u, _n, _r, _hair under build/textures/characters) with every Gigapixel picture
(the same size and the same pixels, mean difference 0.00) found 61 made from one:
- all 56 eye textures (_u);
- Jeanette's two hair textures (jeanette_hair_1_u, _2_u);
- the other Jeanette model's jeanettebody_u and jeanettebody_n;
- the tongue (_u).

These 61 and the 254 Gigapixel pictures themselves (in characters/, export/ and
unused/) were moved to build/textures/removed_gigapixel/, keeping their paths. The eyes,
the tongue and Jeanette's hair now draw the game's own textures (the eye highlights are
shader work and stay).

The hair under Jeanette's strips was lifted from the hair's upscaled copy (_u). It is now
lifted from the game's texture as exported (<name>.png beside the map), in
tex_detail.m's bl_detail_hair. The map textures (build/hires) come from PBRify and
-replace pictures, none from Gigapixel.

Verified: the runtime builds. Not verified: the look in the game.

## 2026-10-26: Danielle from new pictures

The author supplied new pictures of Danielle's body (2912x1440), head (1029x1028) and hair
(2912x1440), in .../danielle/NewTex/. Each matches the game texture's layout (correlation
0.98). Made as for Jeanette:
- danielle_body_u.png at 4096x2048 and danielle_head_u.png at 1024, keeping the game
  textures' alpha;
- their _n remade at the old sizes (1024x512, 256), so pore and thread sizes stay;
- their _r remade at the pictures' size.

Danielle's hair texture has exactly the same pixels as Angela's (angelahair). The game's
texture matches Angela's line in normals.txt first, so the new hair went in as
downtown/angela/angelahair_u.png (4096x2048, no maps, as hair has none) and shows on
both. The old Danielle files are in
build/textures/characters_backup/danielle_before_newtex/ (angelahair had no _u).

Not verified: the look in the game.

## 2026-10-26: the masked male dancer from a new picture

The author supplied a 2048x2048 picture for the asylum bar's shirtless masked dancer
(dancer/male_2/male2targa, in .../male_2/NewTx/; the layout matches, correlation 0.985).
male2targa_u.png is the picture at 2048 with the game texture's alpha. _n is remade at
512, so pore and thread sizes stay. _r is remade at 2048. The old files are in
build/textures/characters_backup/male_dancer_2_before_newtx/.

Not verified: the look in the game.

## 2026-10-26: parallax occlusion on floors and walls

Surfaces with a height map now get parallax occlusion: bricks, tiles, planks and
carvings look set into the surface, not painted on.
- New `tools/tex_height.py` makes `<name>_h.png` (white high) beside a map texture's
  export with PBRify's height model, from the picture the renderer draws (-replace, else
  -pbrify, else the export), read as a tile so it repeats without a seam. It ran on 19
  asylum materials with real relief: brick/doora, concrete/wllb, ground/sidewalka,
  plaster/asceilinga, aswllc, pillara, wlla, wllb, stone/asfloora, bar, doorb, rocka,
  wlla, tile/tilea, wood/ceilingb, floora, floorb, woodbeamsa, woodpanela (and the same
  names in the other exported maps). The flat painted walls, smooth concrete and metal
  were left out.
- metal_render.m loads the height maps with the PBRify maps (same tables, key "<name>#h",
  loaded ahead the same way). tex_detail.m's `bl_load_height_map` makes them R8,
  stretched 1st to 99th percentile to 0..1, with mipmaps. `struct obj` gained `pom`.
- d3d9_shader.c: in the surface variant, a dry pass of the body finds the coordinates
  plain 2D textures are read with. `ps_pom`, at the top of the shader, steps the view ray
  through the height map (8 steps head on to 24 edge on, refined between the last two)
  along the albedo coordinate. It moves that input register, and the other plain 2D
  registers by as much on the screen, before any pass reads them. The lightmap's
  coordinates stay. The depth is `BL_POM_DEPTH` (default 0.015 of the texture's shorter
  side, 0 off); it fades out towards `BL_POM_DIST` (1500) and edge on. The height map is
  at [[texture(19)]]; d3d_ps_params gained pom and pom_dist (pad2 gone).
- Like the PBRify bumps, it is part of the surface variant, so it needs Reflections on.

Verified: the runtime builds, and shader_test compiles all 7184 variants (0 failed).
Not verified: the look in the game.

## 2026-10-26: new pictures for the asylum's ram frieze and stone door

The author supplied 2048×2048 pictures for `materials/stone/bar` (the ram-head frieze above the bar; the file was named `bar_h.png` but is a colour picture) and `materials/stone/doorb` (the stone doorway with wooden doors). Their layouts match the originals (luminance correlation 0.96 and 0.999). They went in as `<name>-replace.png`, replacing the PBRify upscales (removed, since tex_pack refuses two upscales of one texture). The bump and roughness maps were remade from each picture at the game texture's size (128 and 512, read as a tile), and the height maps from the pictures with tools/tex_height.py (27 s). tex_pack wrote both at 2048×2048 BC7. Not yet checked in the game.

## 2026-10-26: larger interface fonts at high resolutions

Almost all of the game's text is drawn from prebuilt bitmap fonts (`materials/fonts/*.fnt`, one per face, size and weight). Sizes without one fall back to GDI, which here is Core Text with a stand-in face. The client turns a scheme font name such as `Dlg_Base` into `Dlg_Base_<size>` at 0x1018C870 (81 callers, all passing the result to the scheme's GetFont). It uses a table of 640, 800, 1024, 1280 and 1600, and takes the largest size `s` with `s <= width` and `s*3/4 <= height`.

Unofficial Patch's `trackerscheme.res` also has 1920, 2400 and 2880 sets, and the patch ships bitmap fonts for them in `Unofficial_Patch/materials/fonts` (checked: every font in the 1920 set has one, except Marlett 16, which the port draws as shapes, and the 100-pixel Times New Roman headline). Its loader adds those sizes to the table. The port doesn't run the loader, so the game stopped at 1600.

- `bl_client_FontName` (`runtime/bl_client.c`) replaces the routine, with the same rule and the three larger sizes. The client was re-translated (1 min 47 s).
- Which set is used: 1920x1080 still gets 1280 (the 1920 set needs 1440 rows); 2560x1440 gets 1920; 2880x1800 gets 2400; 3600x2250 gets 2880.
- At 1920x1080 on a Retina screen, the whole 1080-row image is magnified by the window, which softens text. Choosing a resolution near the screen's own pixel size gives sharp text in the right size.

Not verified: any run since the change. The author checks it in the window.

## 2026-10-26: Hor+ field of view on wide screens

Until now a wide screen showed the 4:3 picture with its top and bottom cut off (metal_render.m scales the projection's y by viewport aspect over 4:3, see "widescreen correction"). Unofficial Patch's widescreen plugin (`Bin/loader/widescreen_fix.vtm`, read with llvm-objdump, never run) instead patches the engine's projection aspect (the 4:3 constant at engine 0x2007A440, in the routine that calls the material system's PerspectiveX), turns off a client multiply, and raises `default_fov` and `viewmodel_fov`.

What the code does:
- The engine's projection aspect is fixed at 4/3, or 16/9 when Troika's hidden `r_anamorphic` is on.
- With `r_anamorphic` on, `CViewRender::Render` (client 0x10191FD7) also multiplies the view's field of view (view setup +0x38) by 4/3. It then takes tan(fov/2) of it and of the hands' field of view (+0x3c) for the rest of the frame. Every camera passes through here: the player's, dialogue and cutscene cameras, and zooms.

Change: the `je` at 0x10191FD5 that skips that multiply is replaced (`modules/client/instruction_replacements.manual.sci`) by a call to `bl_client_HorPlus` (`runtime/bl_client.c`). On screens wider than 4:3 it sets each field of view to `2·atan(tan(fov/2)·(aspect/(4/3)))`, so 90 becomes 106.3 at 16:9 and 100.4 at 16:10. The projection stays 4:3 and the renderer still crops it to the screen's shape, so the visible height is the 4:3 view's and the sides gain. The game builds its culling frustum from the widened field of view, so nothing at the edges is culled away. `r_anamorphic` itself is no longer used.

- `BL_FOV=<degrees>` sets the player's usual 4:3 field of view (50 to 130). Only a view at exactly the game's 90 changes, so zooms and dialogue cameras keep theirs.
- `BL_WIDESCREEN=stretch` turns this off, along with the projection correction.

Client re-translated. Not verified in the game: the author checks it in the window. Things to look at: the edges of the screen for missing objects, the first-person hands and weapons, dialogue framing, sniper zoom, and the 3D sky.

## 2026-10-26: Unofficial Patch loader plugins, audit

The port runs none of `Bin/loader/*.vtm` (Windows DLLs that `Loader.exe` injects). Read from their own notes and settings, without running them. Most say they need Unofficial Patch 11.5 or later game modules, and they find their hook sites by address or byte pattern. The port runs the 11.1 modules (see "Unofficial Patch 12.0"), so none of them would apply as they are. Each fix has to be redone against the 11.1 code.

Gameplay fixes, in a suggested order:
1. `vtmb-tweaks` (c6, open source: github.com/c6-dev/vtmb-tweaks): corpses stay until the level changes, NPCs drop every weapon they used, non-solid `c_ragdoll_prop` ragdolls (cutscene bugs), stackable weapons, no bullet tracers. Not needed here: doors at high frame rates (the port caps at 60) and Alt+F4.
2. `griffith-frenzy-werewolf-fix`: the werewolf's movement during Frenzy on sp_observatory_2. Its map files are part of the 12.0 content the port uses; the code part is missing.
3. `history-stat-reset-fix`: character creation stats reset when changing gender or History.
4. `protean-improved`: Warform Frenzy with Protean 5 without duplicate controllers or bonuses, and the Protean filter's brightness after loading.
5. `subtitle-pause-fix` (radio captions and streams), `console-pause-fix`, `cutscene-subtitle-background-fix`.
6. `model-loader-fix` (JillCrungus, open source): a model loading memory leak.
7. `bugs_fix` and the 12.0 loader's "Internal Hooks": coronas, lights through walls, claw stats, paths, the too-many-histories crash, forced shadow rebuilds. Whether the 11.1 modules already contain any of these is not checked yet.

Interface: `uhd-list-fix` / `UHDDropdownListFontFix` set drop-down row heights for the 1920 to 2880 font sets. These are now in use at high resolutions (see "larger interface fonts"), so drop-down lists there may cut letters off until this is done.

## 2026-10-26: vtmb-tweaks ported

The plugin's source (github.com/c6-dev/vtmb-tweaks, GPL-2.0) patches vampire.dll and client.dll at fixed offsets from their base. Each site was checked in our 11.1 modules with llvm-objdump, and every one holds the instruction the plugin expects (for example the `jne` at vampire 0x1032C402, the `shr ecx,2; and ecx,1` at 0x10154E90, the 6-byte `je` at client 0x1004099A, replaced together with its `test` at 0x10040998 because the pipeline fuses the pair). They are redone as instruction replacements (`modules/vampire`, `modules/client`), with native helpers in `runtime/bl_vampire.c`. The settings are the patch's own `vtmb-tweaks.ini`, fixed on:
- corpses stay until the level changes (rats still fade);
- NPCs drop every weapon they held;
- `c_ragdoll_prop` ragdolls are non-solid (cutscene bugs);
- no bullet tracers;
- stackable weapons: the patch's items mark knives, katanas, the fire axe, drugs and others `is_stackable`;
- zooming out restores the field of view the fov command set.

Not ported: the high frame rate door fix (the port runs at 60), doors staying open (off in the patch), Alt+F4.

Two pipeline notes. A replaced `call` loses its return label, because SRW no longer sees the call, so the corpse replacement continues at `<site>_after`. A jump target reached only from a replaced jump would be dropped, so the tracer target is named in `global_aliases.manual.sci`.

Not verified in the game: the author checks it in the window.

## 2026-10-26: Griffith Park werewolf frenzy fix ported

`Bin/loader/griffith-frenzy-werewolf-fix.vtm` (1.2.1) is closed source, so it was read from its disassembly and never run. Its notes: frenzy is possible in the library and Griffith Park through its two maps, which are already part of the 12.0 content the port loads. During frenzy the player's body stays put and a player-owned FrenzyShadow moves instead, and the werewolf on sp_observatory_2 stood on and collided with the body.

The plugin checks the vampire.dll and engine.dll time stamps and sizes and four byte patterns; all match our 11.1 modules. It then:
- hooks `mov eax,[ebx+0x6F0]` at vampire 0x1016C5BE (the player's think, ebp the player) to track the player (frenzying when +0x146C > 0), the shadow (handle at +0x1DB0, vtable 0x104B2184) and the entity named `werewolf` (vtable 0x104CF4D4), only on sp_observatory_2;
- replaces the engine trace's `TraceRay` in its vtable: for traces from eight vampire call sites whose filter passes the werewolf, with a solid mask (0x200400B, with or without 0x20000), while the shadow is within 160 units (2D), it wraps the filter so the player's body is skipped and the shadow is hit;
- replaces the werewolf's `SetGroundEntity` (vtable +0x340, `CBaseEntity::SetGroundEntity` by its profiler name) so the body is never its ground when called from 0x1026E843.

Redone in `runtime/bl_vampire.c` with instruction replacements at the same places, hooking the call sites instead of the vtables. The map name comes from vampire's own gpGlobals->mapname (gpGlobals at 0x1070B228, +0x24, as the node graph loader reads it) instead of the engine routine at engine+0x1B800, so the engine is not rebuilt. The wrapping filter's ShouldHitEntity is a hand-written llasm entry, `runtime/llasm/vampire.llasm`, given to the engine as a guest function pointer.

Not verified in the game: the author checks it in the window (frenzy near the werewolf in Griffith Park).

## 2026-10-26: History stat reset fix ported

`Bin/loader/history-stat-reset-fix.vtm` (1.5.2, closed source) was read from its disassembly. It finds its sites by byte pattern at fixed offsets; all five patterns match our vampire.dll and both of its client.dll patterns match too. It writes small stubs at run time, so their bytes were decoded from the code that writes them:
- after character creation's `SetVHistory(history)` (vampire 0x100D6DD3, a console command the creation screen runs) and `SetVHistory(-1)` (0x100D6DE6), it calls a hook and then sets the History again;
- the hook saves stat 0x22 of the character's base stat list (the first list of type 0x23), runs the History change routine (0x10206AA0, which takes the old History's stat changes away and applies the new one) for the character's current History, puts stat 0x22 back and refreshes the client's character sheet (client 0x1017D930 on the panel at global 0x105FB14C, +0xEDC, when +0x274 is set);
- the change routine normally does nothing when the History is unchanged (`cmp ebx, ebp; je` at 0x10206AD1); for the character being reset it goes ahead once.

Redone with instruction replacements and `runtime/bl_vampire.c`. The client part needs the address of a client global from vampire's native code, so a small `client_HistoryUI` proc returning it is added inside the client replacement at 0x101713E0.

Not verified in the game: on the character creation screen, change gender or History (also after Auto-Spend Points) and the stats and points left should reset each time.

## 2026-10-26: Protean Improved ported

`Bin/loader/protean-improved.vtm` (1.2.2 Core, closed source) has two parts, both on by default (its ini is not shipped). It checks seven byte patterns in vampire.dll and one in client.dll, plus an address operand in each; all match our 11.1 modules. It copies a 0x800-byte code block with a fix-up table into memory and jumps there from six places; the block was relocated and disassembled to read it.

Warform Frenzy (vampire.dll): Protean 5 (Warform, flag +0x1EDC) and a frenzy (+0x146C > 0) together.
- 0x1016C558, the player's think: the Warform flag reads as 0 during a frenzy.
- 0x1033E9BE: the Protean command does not end a frenzy.
- 0x101F9177, a case of the discipline switch that starts the Warform: during a frenzy the FrenzyShadow is used instead of a new controller. The flag is cleared, the stat block +0x23D4 is applied to the player and the shadow (vtable +0x1A4), +0x1C68 is set to the current time, and the player is added to the warform list (0x10227A30 on 0x10750CB4).
- 0x103510D7: a frenzy counts as the Warform state the code compares against.
- The starts of 0x101E56E0 and 0x101E5B30: an argument that is the FrenzyShadow's owner (+0x9C) during a Warform frenzy becomes the local player (0x101193B0).
- 0x1033ED75: a `je` becomes a `jmp`.

Filter Load Fix (client.dll): at 0x1019DA7D the Protean filter was not set again when its level was unchanged, so after loading a save it kept the wrong brightness. Now it is skipped only when the filter's material is already in that state.

Redone as instruction replacements with natives in `runtime/bl_vampire.c` and `runtime/bl_client.c`. Natives that choose a branch push their answer on the guest stack and the replacement pops it, so registers stay as the plugin's pushad/popad left them.

Not verified in the game.


## 2026-10-26: Console Pause Fix ported

`Bin/loader/console-pause-fix.vtm` (1.1.0) hooks two engine routines and two GameUI routines, after checking eight byte patterns; all match our modules. Opening the console sends "setpause"; closing it with X or ~ only hid the dialog, so the game stayed paused with no input.

- engine 0x2010DC10 `Con_ShowConsole`: remembers whether the console was already open, whether the game menu was open, the level name and the engine time, then calls the original. Afterwards it hides the console's Minimize button and the Minimize entry of its title menu.
- engine 0x2001A570 `IVEngineClient::ClientCmd`: while the console opens, a "setpause" is dropped when the console was already open or the game was already paused by something else (that pause stays its owner's), and otherwise marks the pause as the console's. Going back to the menu does not pause again. Inside the game menu's hide, "unpause" is dropped when the console is open over an older pause.
- GameUI 0x10022070 vgui `Frame::SetVisible`: when the console hides on the same level with no load in between, the console's own pause is undone (a pause count at 0x20B4378C goes down by one, or "unpause"), and the game goes back to the menu it came from (`IGameUI::ActivateGameUI`) or to the game (0x2010D650).
- GameUI 0x100059D0, the game menu's hide: records the state that rule needs.

Redone as instruction replacements whose natives are in `runtime/bl_console.c`. Each replaces the first instruction of its routine and opens the rest as a global proc, which the native calls as the original. Rebuilt engine and GameUI.

Not verified in the game.


## 2026-10-26: Subtitle Pause Fix ported

`Bin/loader/subtitle-pause-fix.vtm` (1.3.0) checks nine byte patterns in engine.dll, vampire.dll and mssmp3.asi (all match our modules), copies a small code block into memory and hooks four calls.

Engine:
- 0x201188B0: the caption timing read the sound device's time. It now reads the sentence channel's start time plus the samples it has played (wrapped around the loop for a radio station), or, with no usable channel, a clock that is Plat_FloatTime less the time spent paused.
- 0x2002D130: reading the pause state also moves that clock.

Radio (vampire):
- 0x1022C50F, `CPropRadio::Activate` (also when a saved location loads): the station's record starts again at the current time.
- 0x1022C807, the radio's `SetFakeSilence`: going silent remembers the stream's position. Coming back decodes the MP3 stream forward (the mixer's GetOutputData, 4096 samples at a time) to where the broadcast would be now. When that cannot be worked out, the radio stays silent, as in the plugin.
- A station's loop length comes from its file: the plugin reads the MP3 through the engine's file system and counts its MPEG-1 Layer III frames.

Redone in `runtime/bl_subtitle.c` from the plugin's code and the copied block. The plugin compares vtables and function pointers with module offsets; here those are the labels and aliases of the same objects. Its byte pattern checks are not repeated, because the port only runs the pinned modules. Rebuilt engine, vampire, mssmp3 and vaudio_miles.

Not verified in the game. Most of it only matters with sound on.


## 2026-10-26: Audit fixes (cache keys and the medium findings)

From the runtime audit of this date.
- Texture and buffer caches (`tex_detail.m` and the hair, smoothed-prop, remodel and lightmap-range caches in `metal_render.m`) are keyed by a serial number each `struct obj` gets in `obj_new`, which is never reused. Before, they were keyed by the object's address, which the next object can reuse. `obj_free` calls `d3d_render_forget`: a texture's detail entry goes at once, and the hair and prop copies of freed buffers go at the next present.
- Focus loss (`bl_cocoa.m`): every key and mouse button the game saw go down, and the pad's (`bl_gc_release`), is released. Caps Lock is left as it is.
- Mouse motion and wheel (`dinput8.c`) add up only while the mouse is acquired, and are cleared on Acquire and Unacquire.
- Mouse presses reach the game only inside the content view (not the title bar), and not the click that brings the window to the front. A release reaches the game only for a press it saw. y is clamped like x.
- The Enhanced tab's boxes (`bl_vgui.c`) save when the box changes, not while it differs from a forced effect, which used to save every frame.
- Shader `rep` reads its count from p[0] and `loop` its integer register from p[1]. Both used to read after a destination they don't have.
- Mixed static and copied vertex streams: only streams bound in place are shifted by `first`. A buffer rewritten 8 or more times was shifted twice.
- GetRenderTargetData reads 32-bit targets whatever the GPU copy's format, so it works with the deep-colour back buffer. It skips only the shadow atlas, scaled targets and targets whose size differs.
- Code page 1252 (`bl_codepage.c`): bytes 0x80-0x9F convert to the right characters (quotes, dashes, ellipsis, euro), both ways.
- Mutexes have an owner and a count, so the owner can take one again. ReleaseMutex by a non-owner fails. Named events, mutexes and semaphores open the existing object with ERROR_ALREADY_EXISTS, and creates set the last error.
- `tests/runtime_unit.c` (`tools/runtime_unit.sh`) checks the text conversion, mutexes, named objects, mouse motion and shader loops without game files. 24 of 24 checks pass.

Not verified in the game. The runtime builds and `boot` links.

## 2026-10-26: Gothic pause menu

- New `runtime/bl_menu.c` restyles the in-game Esc menu to the approved mockup:
  - the game's logo, smaller and at the top left;
  - a thin gold divider with a diamond and a red dot;
  - the items in spaced Cinzel capitals;
  - on the hovered item, a blood drop, a red glow and an underline.
- Behind it is the game itself, not the menu's red smoke. The renderer keeps the last world
  view (before the gun and HUD) and draws it behind each pause menu frame. It is softened
  and darkened with the mockup's layers: a dark gradient from the left, a faint red glow, a
  vignette and the hovered item's glow (`pause_backdrop` in `metal_render.m`). Pause menu
  frames stay full width, without the 4:3 bars.
- The world copy used to be made only with HDR on. It is now made every frame: one
  full-screen copy on the GPU.
- The game's buttons still handle the mouse, sounds and actions. The start-up menu is
  unchanged.
- The first build drew the old menu's red smoke over the divider and kept the 4:3 layout
  and big logo. The author rejected it: "nothing like what you gave me".
- The second build showed the game behind the menu, but drew it at the start of the frame:
  the HUD and crosshair came out on top, undarkened, and the tint was too light. The
  backdrop is now drawn when the menu paints, over everything before it, and the tint is
  darker and redder.

### Not verified
- Not seen in game yet.
- Whether Options, Load and Save, opened from the pause menu, still look right with the
  full-width frame.

## 2026-10-27: Gothic options screen, stage 1

- The options dialog (Esc, then Options) now matches the pause menu's style and the
  approved options mockup: full screen over the darkened game (or over the start-up menu,
  darkened, when no level is loaded), the title "OPTIONS" with the gold divider, the tabs in
  a row in Cinzel capitals, and Cancel and OK at the bottom right. The chosen tab and the
  button under the mouse are brighter, underlined and have a red glow behind them.
- New `runtime/bl_options.c`, with five GameUI hooks (see `modules/README.md`). The drawing
  shared with the pause menu moved to `runtime/bl_gothic.c`. The renderer's
  `bl_metal_pause_menu` became `bl_metal_backdrop`: two tint styles, up to four glows, and
  the world view optional.
- The dialog still does all the work. Its parts are placed again on every paint, because
  vgui only lays out when a size changes.
- The page controls (tick boxes, sliders, pickers, the key list) keep the game's look:
  those are stages 2 and 3.
- The first build changed nothing: the author still saw the old dialog. The natives compared
  each panel's vtable with the DLL's address (0x10054694), but a recompiled module's data
  is placed by the linker, not at the DLL's addresses. The GameUI replacement now also
  holds `GameUI_OptionsVtable` and `GameUI_PageTabVtable`, which return the module's own
  vtable addresses. Any check against a DLL data address needs the same.

### Not verified
- Not seen in game yet.

## 2026-10-27: Gothic options screen, every control

- The author rejected stage 1: only the frame, tabs and OK/Cancel had changed, the tabs and
  buttons sat where the game's layout put them, and every page still had the old brown
  controls. The whole dialog was meant to change in one go; no more partial stages.
- Layout moved out of paint time. The game's PerformLayout ran after the paint-time bounds
  and put things back. Now the ends of `COptionsDialog::PerformLayout` and
  `PropertySheet::PerformLayout` place the dialog (full screen), Cancel and OK (bottom
  right), the tabs (a row under the title) and the page. Page controls are still placed at
  paint time, since nothing else moves them: one to three columns from the .res x
  positions, each setting with its label above, notes across the top; on the Controls tab
  the key list fills the page with its buttons in a row under it.
- Every control is redrawn: tick boxes (diamond, filled red when ticked, On/Off), sliders
  (caption and percent, red-to-gold track, diamond knob, ticks), drop-down boxes as
  "< value >" with the arrows stepping through the choices, drop-down lists, the key list
  (cells, headers, section headings, selected row, the "press a key" box), scroll bars,
  labels and notes, the page buttons, and the confirmation and message boxes (dark panel,
  gold frame, title and divider). Backgrounds and borders are left out.
- Body text uses Cormorant Garamond Medium (`assets/fonts/Cormorant.ttf`, OFL, cut from
  the variable font at weight 500) next to Cinzel for capitals.
- Twelve more GameUI hooks and the `GameUI_IPanel` alias (see `modules/README.md`);
  `GameUI_PageTabVtable` is gone (the tab class is checked by offset from
  `GameUI_OptionsVtable`).

### Not verified
- Not seen in game yet: every tab, the drop-down arrows, the key list's "press a key" box,
  the Use Defaults confirmation.
- First run crashed (bus error) when the Controls tab's scroll bar painted: four natives
  read `ecx` again after calling into the game, which changes it, so they painted some
  other object. Each native now reads the registers first.
- The author asked to remove the yellow divider lines: the hairlines under the tabs, above
  Cancel and OK, under the key list's column headers and under the Enhanced tab's
  headings are gone. The title's divider with the diamond stays.

## 2026-10-27: Gothic dialogue screen

- The dialogue screen matches the approved minimal mockup: over a dark fade at the bottom,
  the character's line in Cormorant Garamond and under it the answers, numbered in small
  gold Cinzel figures. Social skill and discipline answers (Persuasion, Intimidation,
  Seduction, Dominate, Dementation, from the answer's flags) carry their name in spaced
  gold capitals. The game's frame, box and coloured fonts are gone.
- One answer is always bright, with the blood drop and the red-to-gold underline: the
  first of each new set, the one the mouse moves onto, or the one the up and down arrows
  step to. A click on it, Enter or its number key picks it. The game had no mouse picking;
  its left click showed or hid the line, and now does nothing. After a pick, the chosen
  answer stays shown while the character replies.
- Gamepad: while answers are up, the d-pad or left stick steps through them, A picks,
  Menu is Escape, and the other buttons do nothing (they used to send play keys, as the
  mouse stays captured in dialogue).
- The character's line always shows. The game hides it at the start of each conversation
  (its "show history" flag, cleared on reset and set by a server message), which is why
  the first build showed only the answers.
- Fix: the body font asked Core Text for "CormorantGaramond-Medium", a PostScript name;
  the game's font maker (`bl_gdi.c`) compares family names and fell back to Arial. It
  now asks for the family, "Cormorant Garamond". This also fixes the options screen's
  body text, which was Arial too.
- Scrolling back through the history shows older lines, the player's in muted gold.
- No speaker name: the game doesn't know it on screen. The author chose to leave it out
  rather than add a dialogue-file lookup and a name table for about 300 dialogue files.
- New `runtime/bl_dialog.c` and four client hooks (see `modules/README.md`). The client
  module takes about 110 s to rebuild.

### Not verified
- Not seen in game yet: the fixed font, the line, long lines, the history scroll, the
  click, the arrows and Enter, and the gamepad.

## 2026-10-27: Metal 4, stage 2 (the rebake and the light probes); overlapping passes tried

The lighting rebake (lm_bake.m) and the light probes (gi_probes.m), the last Metal 3 code,
now run on Metal 4. Each works through a `BLJob` (runtime/d3d9/mtl4.{h,m}): its own
MTL4CommandQueue, allocator and command buffer, one residency set holding everything the
job uses, and one argument table for every stage; each command buffer is committed and
waited for (commit feedback, which also gives the GPU's error).
- Rebake: the occluders' acceleration structure is built from MTL4 descriptors (buffer
  ranges) on a compute encoder and bound with `setResource:atBufferIndex:`; each piece's
  parameters go in a small buffer (no `setBytes` in Metal 4), free again once the piece
  before has been waited for.
- Probes: the capture draws into an MTL4RenderPassDescriptor, and the reduce waits for it
  with a barrier (fragment to dispatch) in the same command buffer.
- Verified with tests/bake_view and tests/gi_view (old code against new, same map files,
  M4 Pro): sm_asylum_1's rebake pictures identical byte for byte and its probes' numbers
  identical; sm_hub_1's probes identical over 69 batches, its rebake identical but for 5
  pixels of one picture, 1 level of 255 apart. Times about the same (asylum probes 0.17 s
  to 0.05 s). The game's headless asylum run captured the probes on Metal 4 (0.06 s) with
  no GPU errors. The in-game rebake was not run ("Rebaked Lighting" is off in the
  settings used).

Tried and taken out: the effects after the world view (occlusion, contact shadows,
reflections, haze, skin, bounced light, bloom, eye adaptation) as passes running side by
side, each with its own fence, joined before the pass that applies them. Two headless
asylum runs, 1500 frames, BL_GPU_STATS=1: 13.3 to 13.5 ms a frame side by side, 13.2 to
14.3 ms in order, no difference beyond the runs' own spread. Nearly all of these effects
are full-screen render passes, whose pixel work the GPU takes one pass after another
however they are fenced; a saving would need them as compute passes.

Not verified: a window run, an M1.

## 2026-10-27: Light probes: no light through walls, static props in the capture

Two changes to the light probes (runtime/d3d9/gi_probes.{h,m}), which light characters and
props from the light around them.

Light through walls. Each probe now keeps how far it sees: for each of its six views, a
4 x 4 grid of cells (GI_VIS), each with the mean and mean square of the distance to what
it saw there, capped at twice the probe spacing and stored in probe steps as half floats
(in world units the square overflowed them on the hub). A model blending its cell's eight
probes now weights each one by `bl_gi_seen`: 1 when the probe saw at least as far as the
model in that direction (with GI_VIS_BIAS = 8 units of slack), else Chebyshev's bound on
its distances there, cubed, as DDGI does. A probe behind a wall from the model counts for
next to nothing.

Static props in the capture. The props' collision triangles (bl_props) are now drawn into
the probes' views, so they block light and give back the light that reaches them.
- That light comes from a first, coarser capture of the map alone (every other probe,
  twice the spacing, views 8 texels across): at each prop corner, its probes' light (or,
  past the grid's valid probes, its nearest valid probes within 4 x 4 x 4, by how well they
  see it over distance squared), on the surface as the game lights models, times the map's
  mean colour by area. Both sides are lit; a probe sees the side it is in front of.
- Corners are shared and normals summed by area, so the light is smooth across a prop.
- Triangles with a corner no probe reaches are left out (props high on buildings, out of
  the probes' reach).
- Each batch of probes draws only the props within 1024 units of it.

Verified with tests/gi_view, which now also checks points in open space at a quarter and
three quarters of each probe cell against their cell's probes, by a line test through the
map's solid space (props aside). M4 Pro:
- sm_asylum_1: 945 point and probe pairs with a wall between, 6 still lit (0.6%), mean
  weight small; of the pairs with no wall between, 4.4% unlit (a prop between, or a wrong
  call). 3,422 prop triangles, 392 left out. Capture 0.09 s (was 0.06 s).
- sm_hub_1: 3,345 pairs with a wall between, 13.2% still lit, mean weight 0.139; 3.1% of
  clear pairs unlit. 72,209 prop triangles, 45,810 left out. Capture 3.85 s (was 2.7 s).
- Brightness across the probes is close to before on both maps, with no NaN.

The game's runtime builds and `boot` links (after a rebuild of the client module for the
HUD work's new name, `client_PlayerKindred`).

### Not done
- Props are lit on the map's mean colour, not their own textures.
- Displacements are still not in the capture.
- 13% of the hub's pairs with a wall between still get some light (thin walls, and the
  coarse 4 x 4 cells).

### Not verified
- Not seen in game. Not run on an M1.

## 2026-10-27: Gothic HUD

- Health and blood are two plain glass vials low on the screen's edges (pale blue left,
  blood red right), each liquid shaded as a cylinder with a soft glow, a highlight down
  the glass and a bright surface line. No frames, caps, rings or labels. The game's
  values and fades drive them: health from `CHealthAnkh` (0 to 100), blood from `CBloodBar`
  (full at 15 points, eased a tenth of a point a frame as before).
- The selected discipline shows as the game's own symbol for it (the HUD script's
  `discipline_unsel_<n>` sprite) with its baked-in name cut off, beside the blood vial.
- The held weapon's ammo shows beside the health vial in Cormorant figures, the clip large
  and the reserve small; melee weapons and items show nothing. The game's weapon icon and
  its two rings at the bottom corners are gone. The crosshair is unchanged.
- An earlier finding was wrong: `CAmmoCounter` draws the discipline icon and name, and
  `CTargeted` draws the weapon icon, the ammo and the crosshair.
- New `runtime/bl_hud.c` and five client hooks (see `modules/README.md`).
- The first build crashed on level load: `bl_hud_Blood` eased the shown blood itself and
  called the player's `0x1008EB70` from the native to pick the pool. Now the game's own
  paint eases it (its frame skipped) and the vial is drawn after, from `+0x1d8`.
- The first vials, drawn through vgui as one-pixel columns of flat colour, came out as
  flat bars with no glow or glass. They are now images drawn in software as the mockup's
  were (the same shading, an analytic blur for the glow and drop shadow), redrawn only when
  the fill or fade changes, and put on the back buffer by the renderer
  (`bl_metal_hud_image` in `d3d9/metal_render.m`).
- A run crashed in `bl_hud_Discipline` on entering `sm_asylum_1`: the player global
  (`0x104a0d50`) held a garbage, unaligned value outside the guest heap. The HUD now reads
  the player and the held weapon only when they are aligned and inside the part of the
  guest heap handed out so far (`bl_guest_heap_has`, new in `bl_vm.c`).
- The health vial was pale silver and neither vial said what it was. Health is now a cold
  blue, as in the reference, and each vial has a small symbol over it in its own colour, an
  ankh for health and a drop for blood. No words.
- Left as they were: the area icon (top left), the use and talk icons, the info bar and
  other notices, the compass.

### Not verified
- Not seen in game yet: the vials' look and fill, the discipline symbol's crop (44 of its
  64 texel rows), the ammo numbers and their position, unusable powers (the game tinted
  them; the symbol isn't dimmed yet).


## 2026-10-27: Occlusion, skin, pores, prop contact shadows, characters' bounced light

Eight changes to the effects (runtime/d3d9/metal_render.m unless named).

Ambient occlusion:
- To full resolution by depth (ao_up, as the bounced light's ssil_upscale): each of the
  four half-resolution pixels around weighted by how close its depth is to the pixel's.
  It was a plain bilinear stretch, which left dark fringes along characters' outlines.
  The contact shadows go through the same step.
- Under TAA the sample pattern turns each frame and the filtered result is blended with
  last frame's (ao_history: followed back along the camera's motion vectors, kept within
  the 3x3 neighbourhood's range, dropped where the depth there changed). Still 3 slices of
  6 steps; fewer steps not tried.
- Bright pixels are not darkened (ao_apply now reads the image back, framebuffer fetch):
  from the brightest channel at 0.7 to 1 the occlusion fades out (lamps, neon, lit signs).
  The contact shadows keep darkening there.

Skin:
- The blur is skin's measured profile (d'Eon and Luebke 2007, six Gaussians) in place of
  one bell curve per channel, scaled so red reaches as far as before (one width is red's
  spread, 1.18 mm); green and blue now stay nearly sharp, and red's long tail reaches three
  widths. The weights per half width are worked out with erf (in the comment).
- Light through thin parts (skin_through, BL_SSS_THROUGH, default 1): with the shadows
  section's atlas, the skin pass finds each skin pixel in its character's caster (the
  caster's orthographic rows, now kept per cell by shadow_draw), and how far it lies behind
  the nearest caster there is the thickness towards that light. The map's lights that
  shine the way the shadow falls, on the side facing away from them, come through as
  exp(-thickness / (0.9, 0.3, 0.18) world units) on the skin's own colour (from the
  surfaces' colour, which is now drawn whenever this is on).

Skin detail (tex_detail.m, d3d9_shader.c): faces get a mask from their texture's colours
(face_mask, RG8): no pores on the lips (red, by Cr), on what is much darker than the face's
mean skin (eyebrows, lashes, the lids' lines and make-up, nostrils) or on hair; pores up to
1.4 times as big where the skin is redder than its mean (cheeks, nose) and down to 0.7
where it is paler (forehead) or a little darker (round the eyes), smoothed over a twentieth
of the texture. The size moves the pore grid's level, never coarser than the largest size
allowed in the world. Tried first in Python on Jeanette's and Bishop Vick's faces (pictures
in native/build/face_mask_*.png): pores on 69% and 31% of their textures.

Contact shadows: props cast them too (bottles on a bar, chairs on a floor), onto anything.
Props are marked in the surfaces' colour's alpha (0.5; d3d_shader_variant albedo 2): draws
with a vertex shader, not skinned, without a second set of texture coordinates (the map's
brushes read their lightmaps with one). The surfaces' colour is now drawn whenever the
contact shadows are on.

Bounced light: characters take none of the screen-space bounced light when the light
probes light them (their ambient cube is the light from all round already); the screen's
leaves out what is behind the camera, so it changed as the camera turned.

The shaders compile (offline, xcrun metal, but for the pore shader, which the translator
makes at run time); the runtime builds and `boot` links.

### Not done
- Occlusion and bounced light in one pass (the visibility bitmasks for both). Waiting
  until these are seen in game, since it changes how the bounced light looks.

### Not verified
- Not run at all: not seen in game, no timings, no M1.

## 2026-10-27: Probes with props' colours and displacements; occlusion and bounced light in one pass; the effects' traces as compute

Light probes (gi_probes.m, bl_props.c, bl_bsp.c):
- Static props give back light in their own colour, not the map's mean: each model's
  first skin's textures (the .mdl's texture table at 0x124, material folders at 0x12c,
  skins at 0x134), each one's .vmt, its $basetexture's .tth, whose VTF header holds the
  texture's mean colour at 0x20. Read for 73 of the asylum's 80 shadow-casting props, 615
  of the hub's 714, 130 of the pier's 147 (the rest keep the map's mean). Corners of props
  of different colours are kept apart.
- Displacements (terrain) are in the capture now; they were holes before. Read as later Source
  versions' (176-byte records, 20-byte points); rows of 2^power + 1 points from the face's corner
  at the start position. Their lightmap is laid over the grid with s from corner 0 to 3 and
  t from 0 to 1: worked out from three faces whose lightmap sizes do not match the
  texinfo's projection the other way round (sm_pier_1 4695 and 4705, sm_hub_1 11898). 9 in
  the hub, 15 on the pier, none in the asylum.
- gi_vis: asylum unchanged (0.2% of points behind a wall still lit); pier 2.2%.

Contact shadows: from the two lights that give a pixel the most (16 steps towards the first,
8 towards the second when it gives a sixth or more), each by its share.

Skin, light through thin parts: every light behind the surface comes through, those along
the shadow's direction in full and the others at half (the atlas measures thickness only
that way).

Ambient occlusion: 2 slices instead of 3 under TAA (its history makes up the rest).

Occlusion and bounced light in one pass (ao_main_il): the bounced light is gathered along
the occlusion's own steps, plus 3 a side out to BL_SSIL_RADIUS, each step's colour counting
for the sectors it is the first to cover (Therrien et al. 2023's indirect light from the
visibility bitmasks). This replaces the Godot/ASSAO trace and its normals pass; Godot's depth
edges, smart blur, history and upscale stay. Asylum, BL_GPU_STATS=2: the occlusion and the
old trace with its normals took about 2.6 ms; now 0.92 ms together.

The traces as compute (post_traces): the occlusion, the contact shadows and the haze are
kernels in one compute encoder, with no barrier between them (BLCompute dispatchAlongside),
since none reads another's result; their filters follow as before. Only their five output
textures are writable (writable textures may not be kept compressed; with all of the
effects' textures writable it was slower). Asylum, 1500 frames: the effects' GPU time 4.35
to 4.01 ms a frame, the whole frame unchanged (11.7 ms, BL_GPU_STATS=1, both).

The shaders compile offline (xcrun metal); the runtime builds, `boot` links, and four
headless asylum runs went 1500 frames without errors.

### Not done
- Reflections fitted to the room (cubemaps corrected by the probes' distances): the game's
  shaders sample the cubemaps, so it needs the shader translator to rewrite those lookups,
  the cubemaps' places (lump 42) and the probes' distances on the GPU. Left for its own step.

### Not verified
- Not seen in a window: the new bounced light (its look will differ from the Godot trace's),
  the contact shadows, the skin. No M1.

## 2026-10-27: Ray-traced lighting: Wicked Engine's RT tried and removed

Wicked Engine's ray-traced shadows, DDGI bounced light and ray-traced reflections were
put over the game's picture (BL_RT, a box on the Enhanced tab on M3 and newer): its
scene built from the map, props and materials at map load, the game's draws writing
their colour, facing and see-through layers for it, and its lighting composed back over
the world's surfaces. After four rounds of window tests it still flickered in motion,
broke the characters' look, lost the characters' shadows, gave no visible reflections
and its bounced light looked bad, so the author had it removed entirely. Gone with it:
rt_wicked.mm/.h and its HLSL, rt_scene.m/.h (the scene, which RayTracedGL1 had left
behind), tools/build_wicked.sh with its patch and source list, the Wicked link and
compile steps, the BL_RT box and effect, the see-through draws' layers (variant `over`,
over_texture), bl_materials and the props-as-drawn meshes (bl_props.c), bl_hires_named
and BLCompute's acceleration-structure builds. Kept: the map's pakfile in the props'
search (pak_open), the light probes' disk cache (gi_probes.m).

## 2026-10-27: Ray-traced lighting: RayTracedGL1 tried and removed

A port of RayTracedGL1 (its shaders converted to MSL, a Metal 4 host of its passes, MetalFX
denoising, characters as its dynamic geometry) put a half-size traced picture in place of
the game's. It looked no better than the baked lightmaps (the same lights, and its
brightness was matched to them) and worse on characters (their normal maps, detail and skin
shading lost, edges stepped), so it is gone: third_party/RTGL1, rt_path, rtgl_msl.py and the
mix. (What it left for a successor went with Wicked Engine's RT, above.)

## 2026-10-27: Props' contact shadows no longer fall on themselves

Reported: bloom seemed gone and the look less moody after 2ed0c27. Compared frame 1400
of sm_asylum_1 from f18f9bd and 2ed0c27, same data folders and every effect forced the
same way by the environment (the registry had changed mid-test: Reflections, BouncedLight,
EyeAdaptation, SkinScattering and GlobalIllumination off, RayTracedGI on). The frames
match (mean brightness 0.112 vs 0.111) except the carved green panel above the bar,
15% darker: props now cast contact shadows (albedo 2), and the panel, part of the bar's
model, shaded itself all over (contact shadows off, the occlusion matches the old build,
0.951 vs 0.949). It is the brightest thing in the room, so the bloom from it dropped too
(the frame's top 1% from 0.592 to 0.568).

A first fix (props take none from props) also took away the bottles' shadows on the
shelves and things' on tables, which the author noticed. Now each prop draw is tagged:

- d3d_ps_params.tag (BLPSParams `tag`, in place of a pad): for albedo 2, 66 to 185 over 255
  from a hash of the draw's vertex buffer serial and stream offset (setup_draw); the
  shader writes it as the surfaces' colour's alpha in place of 0.5.
- contact_source: a prop's pixel takes contact shadows from characters and from props
  with another tag (other_prop), not from its own.
- Tried and dropped: letting a prop shade itself from its parts farther than 4 or 10
  units; the panel's shading and the stools' own come from the same distances.

### Verified
- Same frame, same settings: the panel 0.359 (old 0.356, before the fix 0.303), the top 1%
  0.597 (old 0.592); the rest within 1-5% of the old build. Contact shadows alone: the
  bottles still shade the shelves; the stools no longer shade their own legs and seats
  all over (3.6% of the view shaded before, 1.6% now).

### Not verified
- The stools and other props look lighter than in 2ed0c27: not yet looked at in the window.
- Two meshes of one model (a stool's seat and leg) have different tags and still shade
  each other; tag clashes (1 in 120) leave a pair of props unshaded by each other.
- Earlier A/B mistakes, for the record: a copy of the old build without build/textures,
  hires, hair and the other data folders, and runs after the registry changed, both gave
  false differences (the floor's reflections).

## 2026-10-27: Real HDR: light past white kept, one tone map

The HDR option (2026-10-25) was not HDR: the back buffer (RGBA16Unorm with deep colour)
clipped everything at white, and `hdr_present` then guessed, brightening whatever was
above a luminance knee towards `BL_HDR_PEAK`. The bloom only saw light clipped to white.
All in `runtime/d3d9/metal_render.m` unless named.

- **Back buffer in floats.** The device's own colour surfaces are RGBA16Float with deep
  colour, so the world view keeps the light past white the game's shaders give (its
  overbright lightmaps, glows added on glows). Each pixel shader's colour output is
  clamped as an 8-bit target would (0 to 1, alpha always), except up to
  `d3d_ps_params.out_max` (64) for the world view's draws on the back buffer whose
  blending does not weigh by colour (SRCCOLOR, INVSRCCOLOR, DESTCOLOR, INVDESTCOLOR):
  `setup_draw`, `d3d9_shader.c`. The view model and HUD, drawn after the effects, stay
  within white. Fixed-function draws already saturate each stage.
- **One tone map, at the end of `post_apply`** (before the view model and HUD), by the
  brightest channel so hues stay. On a normal screen it is the same shoulder as before
  (from 0.75 to white, with the eye adaptation or bloom on; a clip at white otherwise),
  now fed the real values, so the brightest highlights roll off instead of clipping.
  With HDR it leaves everything up to white as the game drew it and rolls the rest off
  towards the peak: the screen's headroom or `BL_HDR_PEAK` (default 4, times white),
  whichever is less, in the game's colours (sRGB carried on past 1; `hdr_peak`).
- **`hdr_present` only decodes** (sRGB past 1 to linear, capped at the headroom). The
  knee, the luminance guess and the HUD-pixel test against the world copy are gone, with
  `BL_HDR_KNEE`. `hdr_world` stays for the pause menu's background.
- **Kept within white on purpose:** the eye adaptation's metering (`bloom_lum`) and the
  bounced light's colour (`ssil_color`), both tuned on the clipped colours, so the
  exposure and the darks and mid-tones stay as approved. The bloom and the reflections
  see the real values.

Verified: the runtime builds and links (private copy of 2ed0c27 with the contact-shadow
fix); the post, bloom and bounced-light shader sources compile with `xcrun metal`, from
both that copy and the main tree. A window run on the M4 Pro (frames 300, 400 and 500
dumped with `BL_HDR_HEADROOM=4`; the screen's own headroom was 2.67) ran cleanly, but
HDR looked no different on or off: only 0.11% of the asylum club's picture is past
1.02x white (0.02% past 1.3x, at most 2.5x), bits of the green neon strips. The game
draws almost nothing above white.

- **the filmic tone map for HDR** (`filmic_hdr`, in place of the shoulder above). A first try,
  the glows (additive draws) multiplied by the peak, raised the part past white only
  from 0.054% to 0.11% and was taken out (`out_gain` gone). Now the game's picture is
  taken as the filmic map's normal-screen output (peak 2.5) and inverted back to the light it would
  have been, then put through the same curve at the screen's peak (2.5 times the
  headroom), as HDR mods do for old games (RenoDX). Below where the curve bends (0.444 of
  white, linear) nothing changes, so the darks and mid-tones stay as approved; above it
  highlights spread out past white: 0.6 goes to 0.62, 0.8 to 0.93, white to 1.45, 1.5 to
  1.98 (headroom 2.67). By the brightest channel. The normal-screen path is unchanged.
- **Then the whole filmic tone map** (`filmic_full`, replacing that highlights-only `filmic_hdr`):
  in the club almost nothing is above the bend, so the author saw no change. Now, after
  the same highlight inversion, the full filmic map runs at the screen's peak: the toe on
  the darks, the curve on each channel, the chroma kept in ICtCp (`filmic_curve` takes the
  peak). With HDR only, by the author's choice; the normal screen is unchanged.

Not verified: filmic HDR in game (builds, links and the post shader compiles only), how
much brighter the bloom is now, and draws that use DESTCOLOR factors on light past white
(they now see it). The baked lightmaps still stop at the game's 2x overbright.

## 2026-10-27: More colour in HDR highlights; HDR sliders tried and removed

- **No toe on HDR:** testers preferred HDR off for its detail; the filmic toe darkened the
  shadows, most of this game's picture. `filmic_full` is now straight below the shoulder, so
  the darks and mid-tones match HDR off and only the highlights go further.
- **HDR highlights keep more colour:** `filmic_full` weighs the ICtCp result 0.8 against the
  per-channel curve (the filmic own 0.6), so neon and lamps fade less towards white.
- **Two HDR sliders on the Enhanced tab tried and removed.** "Peak brightness" (how much
  of the screen's headroom the tone map uses) and "game brightness" (the light scaled
  before the curve) were plain vgui::Sliders made from GameUI's own (constructor
  `0x10035C30`, SetValue `0x10035D20`, SetRange `0x10036620`, caption `0x100363E0`; the
  knob is placed from the value by vtable +0x1d8, which Panel::SetSize skips). In game they
  seemed to do nothing and went back when the options opened again; the author then decided
  two sliders only confuse players. Gone with their aliases; HDR uses the screen's whole
  headroom, the picture's brightness as drawn.
- **Not done:** the eye adaptation seeing light past white. The highlights past white come
  from the tone map, after the metering, so it would change nothing; the bloom already
  sees the real values. Lightmaps past the game's 2x overbright are a separate, bigger job.

Verified: GameUI rebuilt without the aliases, the runtime builds and links, the post
shader compiles. Not verified in game: the highlight colour change.

## 2026-10-27: Bounced light, ReShade-RTGI style

The screen-space bounced light (BL_SSIL) reworked towards ReShade's RTGI, which cannot
be used itself (ReShade does not run on Metal; RTGI is closed source):
- Added up over frames (ssil_history): each half-resolution pixel keeps how many frames
  it holds (alpha, up to 32) and takes the new frame as 1/that, so a still view settles
  on the mean of the turning pattern's directions. Last frame's is followed along the
  camera's motion vectors and dropped where its view depth there (a copy kept each frame,
  ssil_texture 8) differs by more than 15% (or 8 units): something moved in or out. Kept
  within the 3x3 range as before; where that cuts it back much it restarts from 4 frames.
  The history now comes before the edge-aware blur (the sums are kept unblurred).
- Longer reach: BL_SSIL_RADIUS 128 to 384 units (about 10 m), at most 0.6 of the screen
  height instead of 0.3, 6 steps a side past the occlusion's radius instead of 3.
- More bounces: last frame's bounced light goes back into the picture it gathers from at
  full strength (was half), on the map's surfaces too, each bounce keeping at most 80%
  (the surfaces' colour capped at 0.8), so it stays bounded.
- Everything on screen gives back light. Before, the map's own surfaces gave back only
  the light they give off (neon) and a pixel took only light brighter than its own, since
  the lightmaps hold the map's bounced light; on the asylum that left the final picture
  within half a level of 255 of it being off. Now the lightmaps' bounce is counted again,
  as RTGI does, at BL_SSIL_STRENGTH 3 (was 1). The inverse of the gather's soft shoulder
  is capped at 5x: without it, with full feedback, the light ran away to infinity and the
  picture went black.

Checked headless on sm_asylum_1 (camera still, turning for 20 frames, still again):
- With it on against off, the picture changes by a mean of 4 to 5 levels: the red walls
  warmer, the floor by the bar's doorway green from the neon. Characters are unchanged
  (the light probes light them, not this).
- Still frames after the turn: consecutive frames differ by a mean of 0.17 to 0.20
  (0.16 to 0.18 with it off). The bounced light alone, while turning, stays smooth from
  frame to frame.
- GPU, BL_GPU_STATS: about 12.1 ms a frame (11.7 before); post_traces 2.5 to 2.8 ms.

### Not verified
- Not seen in a window; other maps not checked; no M1.

Options boxes: a box the player clicks now always takes effect. Before, an effect set
in the environment (BL_SSIL=1 and the like) kept it on whatever the box said: the click
was saved but the effect stayed, and the box came back ticked. The environment still
sets an effect at start.

## 2026-10-28: stronger ambient occlusion; object shadows, step 1

### Ambient occlusion
The occlusion is now raised to a power before it is applied, as XeGTAO does
(`BL_AO_POWER`, default 2.2), and applied at full strength (`BL_AO_STRENGTH` default 1,
was 0.6). Before, a floor-to-wall corner came out about 10% darker; now corners,
skirting, stool bases and the bar's edge read clearly. Checked headless on sm_asylum_1,
still and turning: no streaks or halos at the doorway. The contact shadows share the
apply pass and keep a power of 1.

### Object shadows (step 1)
The 2004 lightmaps hold the static props' shadows only blurred and faint. New, under the
Enhanced shadows setting (`BL_PROP_SHADOWS`, default on; the "object shadows" section of
metal_render.m):
- Casters: the map's own faces and its static props by their visible meshes
  (`bl_props_load_visible`, new in bl_props.c, with each triangle's prop), read when the
  map opens (`bl_shadow_note_map`, called from bl_bsp.c). sm_asylum_1: 5,558 map
  triangles, 38,956 from 80 props.
- For the 4 brightest lights the camera can see, six views round each light (512 texels
  across, `BL_PROP_SHADOWS_RES`) hold the distance to the map's faces and to the faces
  and props. They are drawn once per light and kept, at most one light a frame. A pixel
  is in an object's shadow where the light gets past the map but not past the props, so
  the map's own (baked) shadows are not darkened twice. Props whose bounds hold the light
  (its fitting) are left out.
- Each such light's share of all the lights on the pixel is taken off (at most
  `BL_PROP_SHADOWS_STRENGTH`, 0.7), filtered like the occlusion. Bright pixels are left
  alone.
- Debugging: `BL_PROP_SHADOWS=show`, `BL_PROP_SHADOWS_DEBUG` (10 x light + 1, 2 or 3),
  `BL_PROP_SHADOWS_LOG`.

Checked headless on sm_asylum_1 from the start: a light's views show the stools'
shadows on the floor where they should be, and turning shows no artifacts. Fixed on the
way: the parameters' view-to-world rows were 8 bytes off the shader's layout.

Not yet: moving props, characters casting from the map's lights, flickering lights,
neon (glowing surfaces are not in the light list, so a prop lit mostly by neon is
darkened too much). Not seen in a window; the upstairs table room was not reached
headless (the console's setpos does not work in this build).

## 2026-10-28: Upscaling with MetalFX, step 1 (BL_UPSCALER_QUALITY)

The world view can now be drawn at a lower resolution and brought up to the window's by
MetalFX's temporal scaler, the one that already did the anti-aliasing. The view model, HUD
and menus stay at the window's size.

- `BL_UPSCALER_QUALITY=native|quality|balanced|performance|ultra`: 100% (the default, as
  before), 67%, 59%, 50%, 33% of the window's width and height. Anything else stops with
  a message.
- How (metal_render.m, `world_res`): for a frame after one with a world view, the back
  buffer and its depth buffer stand for smaller textures of their own (`world_texture`,
  returned by `target_texture`). Everything that draws to them takes the game's pixels to
  the texture's from the texture's size against the surface's: viewport and scissor
  (`set_viewport`, which also covers the shadow atlas's larger scale it handled before),
  partial clears, D3D9's half pixel and the TAA offset, and StretchRect's rectangles. The
  world view's effects (occlusion, reflections, bounced light, shadows, haze, bloom, eye)
  size themselves from the target, so they run at the lower resolution too.
- The pass that ends the world view (`world_up`, from `pass`) runs the scaler from the
  smaller picture into the back buffer's window-sized texture (`taa_resolve` now takes
  both; `taa_setup` makes input and output sizes apart), copies the depth up (nearest,
  `taa_depth_up`) for the view model, and reopens the pass on the full-size targets. A
  frame with no camera to go by stretches the picture up instead, and one whose world
  view no pass brought up (`world_finish`, from present) likewise. The pause backdrop and
  the HUD's images bring it up first (`world_end_now`).
- With upscaling the TAA offset spans the whole pixel and the pattern has 8 / scale²
  steps (32 at 50%), as MetalFX asks for. `BL_TAA_JITTER` still overrides the span.
- Another target drawn with the depth buffer while the world view is smaller gets the
  window-sized depth; the world view drawn with any other depth buffer stops with a
  message (not seen; Bloodlines draws it with the device's own).

Verified: the runtime compiles and the game links; the TAA shaders (with the new depth
pass) compile on the GPU. Not verified: anything on screen. Not done yet: the options'
dropdowns (step 2) and FSR 4 (step 3).

### Steps 2 and 3: the options' drop-downs and AMD FSR 4
- The Visual tab has two new drop-downs under Shadows (`runtime/bl_vgui.c`,
  `make_upscale_combos`): "Upscaler" (MetalFX, FSR 4) and "Upscaling Quality" (Native,
  Quality 67%, Balanced 59%, Performance 50%, Ultra Performance 33%). They are GameUI's own
  CLabeledCommandComboBox (constructor 0x1000fe40, newly aliased `GameUI_LabeledCombo_ctor`
  in `modules/GameUI/global_aliases.manual.sci`, so GameUI was re-translated), with empty
  commands; `bl_vgui_poll` reads the chosen text each frame and calls `bl_upscaler_set`.
  The choice is saved in the registry next to the effects ("Upscaler", "UpscalerQuality")
  and takes effect at the next frame (`d3d_render_present`), never in the middle of one.
- `BL_UPSCALER=metalfx|fsr4` and `BL_UPSCALER_QUALITY` still override the menu.
- FSR 4 (`fsr4_load`, `fsr4_setup`, `taa_resolve`): `libFSR4Metal.dylib` and its model
  (`fsr4_assets`) are loaded with dlopen from the FSR4Metal folder next to the game's
  folder, or `BL_FSR4_DIR`. Nothing of it is in this repository (GPL code, and a model
  under AMD's licence). It stands in for MetalFX's temporal scaler with the same inputs:
  colour, depth, motion and the jitter; at Native it is anti-aliasing only. A missing
  library or model, or a window over 3840x2160 (FSR4Metal's limit), stops with a message.

- Drop-downs no longer open their list (it was hard to read): a click on either half of
  the box steps back or forward (`bl_options_ComboPressed`), and the box's own list button
  under the ">" is shrunk to nothing (`layout_combo_set`), since a click on ">" opened the
  list through it.

Verified: GameUI re-translates (13 s), the runtime builds with no warnings and the game
links; the author saw both boxes on the Visual tab. Not verified: the arrows-only change, either scaler in a level, FSR 4 at all in
the game.

### Options: "Enhanced" shadows choice; no loose tooltip text
- The renderer's shadows are now "Enhanced", a fifth choice after "Soft" in the Visual
  tab's Shadows drop-down (it runs `cl_v_shadows 3`, like Soft), in place of the Shadows
  box on the Enhanced tab (`runtime/bl_vgui.c`). With any other choice they are off.
- GameUI's `Tooltip::ShowTooltip` (0x10038160) now shows nothing (`bl_vgui_ShowTooltip`):
  the options pages' hints, such as "Shadow Type", appeared as loose text in the gothic
  options screen.
- Verified headlessly: the Visual tab shows "Enhanced" and the Enhanced tab no longer has
  a Shadows box. Not verified: stepping through the choices with the arrows in a window.
- Softer object shadows: strength 0.5 (was 0.7), and soft edges as a light 6 units in
  radius casts them, wider the further the shadow falls from its prop
  (`BL_PROP_SHADOWS_SOFT`). Not yet compared side by side in a window.
- The options screen's choice settings no longer open a list: a click on the left half
  steps to the previous choice, on the right half to the next (`bl_options.c`).
  Verified headlessly: Soft, then Enhanced.

## 2026-10-28: Resolution applied without starting the game again

The Video tab's resolution used to need the game started again ("Changes to video settings
will take effect after relaunching the game"): the engine's `_setvideomode`
(0x20090990, setter 0x200fd210) only writes ScreenWidth, ScreenHeight and ScreenBPP to the
registry, and the menus, HUD and fonts are laid out at start-up for that size.

- A new resolution of the same shape as the game's (within 1%, such as 1920x1080 to
  2560x1440) is now drawn live from the next frame (`bl_render_live_mode`,
  `out_apply` in metal_render.m). The game keeps its own start-up size, which its menus
  and HUD are laid out for; the back buffer and its depth buffer get textures of the new
  size (`target_full`, `out_w`/`out_h`), and every draw reaches them through the
  texture-over-surface scaling the upscaling work made generic. The drawable and the
  window follow (`bl_cocoa_set_window_size`; the mouse still goes by the game's size).
  Movies are scaled to it, and reads of the back buffer (GetRenderTargetData) are shrunk
  to the game's size first.
- GameUI (re-translated): the Video tab's ApplyChanges (0x1001b7c0) compares the chosen
  mode with the size the screen is drawn at now (`bl_vgui_VideoApply`), and the restart
  note (0x1001b8a5) is left out when the change is live (`bl_vgui_VideoNote`). Another
  shape (4:3 to 16:9) still saves the size and shows the note.
- The engine still saves the size, so the next start is at it natively. Until then, text
  and HUD images drawn at the old size are scaled.

Verified: GameUI re-translates, the runtime builds, the game links. Not verified: any of
it on screen. Known: the Video tab shows the start-up resolution again when reopened
(it reads the engine's mode).

### Display Mode, wide resolutions only, window size, quality order
- Video tab: a "Display Mode" drop-down under Resolution (Windowed, Borderless,
  Fullscreen), made in `bl_vgui_AddPage_c` for "#GameUI_Video" with the same
  CLabeledCommandComboBox as the upscaling ones (`make_combo`). Saved in the registry
  (Native\DisplayMode) and applied at once (`bl_display_mode_set`,
  `bl_cocoa_set_display_mode`): Borderless is a window without a frame over the whole
  screen on the desktop's Space with the menu bar and Dock hidden; Fullscreen is macOS's
  own full screen. Leaving full screen waits for its animation (windowDidExitFullScreen).
  Until one is picked, the game's own setting and BL_FULLSCREEN decide as before. The
  window is a BLWindow, which can be key without a frame.
- The resolution list has only shapes 3:2 and wider (`bl_display.c`): no 4:3 or 5:4.
- A window's size no longer follows the resolution (`fit_size`): it is as big as the
  screen allows at the game's shape, so a lower resolution is not a smaller window with
  smaller menus.
- Upscaling Quality runs low to high like the game's other settings (Ultra Performance
  first, Native last; `combo_get`/`combo_set` map to the renderer's order).

Verified: the runtime builds, the game links. Not verified: any of it on screen.

### Contact shadows: Bend Studio's screen-space shadows

The contact shadows (`metal_render.m`, contact shadows section) are now Bend Studio's
screen-space shadows (`bend_sss_gpu.h`/`bend_sss_cpu.h`, Apache 2.0, Sony
Interactive Entertainment 2023) in place of our own 16-step march; the old trace is gone.

- Up to 4 lights a frame (the brightest at the camera among the haze's lights), each
  traced at half resolution into its own slice of an R8 array: wavefronts of 64 pixels run
  towards the light's point on the screen, sharing depths in threadgroup memory, 60
  samples each (4 hard, 8 fading), Bend's defaults (thickness 0.005, edge threshold 0.02,
  contrast 4). `contact_bend_list` is Bend's BuildDispatchList in C.
- Depth for it is reversed, `(1 - alpha) - beta / w`, so it stays precise far away.
- The old caster rules stay: characters cast on and take from everything, props cast on
  all but themselves, the map not on itself (its lightmaps have those), hair takes none.
- A small kernel (`contact_main`, its own encoder) weighs each light's shadow by its share
  of all the lights on the pixel, then the occlusion's filter, upsample and multiply as
  before. `BL_CONTACT_LENGTH` is gone; `BL_CONTACT_STRENGTH` (0.5) and `BL_CONTACT=show`
  remain.

Verified: the shader compiles with `xcrun metal`, the runtime builds, the game links. Not
verified: any of it on screen.

## 2026-10-28: Full screen no longer stretches the picture

The author saw the picture squashed in full screen at resolutions below 1920x1080 (the game at
1280x720, 16:9, on a 16:10 screen). The Metal layer asked for `kCAGravityResizeAspect`, but
it is the view's backing layer, and AppKit sets a backing layer's `contentsGravity` from the
view's `layerContentsPlacement`, whose default stretches. A small Cocoa test showed the
gravity already back to `resize` right after `wantsLayer`. `bl_cocoa.m` now sets
`layerContentsPlacement = NSViewLayerContentsPlacementScaleProportionallyToFit`, which the
same test showed gives `resizeAspect`. The picture now keeps its shape with black bars, which
is also what the mouse mapping (`image_rect`) already assumed. Built; not yet checked on
screen by the author.

## 2026-10-28: Menus and HUD at the screen's own detail

At low resolutions the menus, HUD and text looked blurry and blocky, because the whole frame was
drawn at the game's resolution and then scaled up to the screen. Now the back buffer always
matches the window's own pixels (the picture's part of it, at the game's shape, capped at
3840x2160 so FSR 4 can still make it). `out_follow_window` checks this every frame in present, so
resizing the window and switching Display Mode follow it. Only the world view is drawn at the
resolution (`world_size`: the resolution times the Upscaling Quality share) and brought up by the
upscaler. Everything the game draws after that (view model, HUD, menus, text) is rasterised at
the screen's size through the texture-over-surface scaling. Post effects still run at the world
view's size, before the upscale.

What this changes:
- Resolution now sets the 3D detail and the UI layout. The UI is always sharp.
- "Native" quality means the world view is drawn at the resolution itself and upscaled from
  there to the screen.
- A live resolution change from the Video tab now changes the world view's size (`view_w`),
  not the window. `bl_cocoa_set_window_size` is gone, and the window keeps the game's shape.
- The jitter pattern in `taa_frame_end` goes by the world view's real share of the back buffer
  instead of the quality preset.

Built; not yet checked on screen by the author. To watch: GPU cost of the full-size back buffer
(the view model, HUD and the final copies are now at up to 3840x2160).

### Rain effects and lens glare

Two new effects, each a box on the Enhanced tab, on by default (`bl_vgui.c`, hints in
`bl_options.c`):

- **Rain Effects** (`BL_WET`, `metal_render.m`, rain effects section; first called Wet Streets). A map rains when
  its entities hold one of the game's rain emitters (`wet_note_map`, read from the map's
  entities lump as it opens). Only the Santa Monica maps have them: the hub, the pier, the
  beach house and the ocean house. On those maps, ground the sky reaches is darker and
  glossy, and it reflects through the screen-space reflections. Flat ground gets puddles,
  placed by a world-space noise. While rain is falling, rings spread on the puddles. Rain
  counts as falling while its drop or splash sprites are drawn: `particles/dropletfast.tga`
  and `fortituderings.tga`, recognised by their pixels' fingerprints (`wet_rain_texture`,
  `bl_tex_key` in `tex_hires.m`, `struct obj` `rain`).
  - Covered ground stays dry. A 2048² height map, 4096 units across round the camera and
    seen from above (`wet_height`), is drawn from the object shadows' casters. It is
    redrawn when the camera nears its edge.
  - `wet_run` writes half-resolution normals, roughness, wetness and puddle values.
    `ssr_trace` traces those pixels even with Reflections off. `post_apply` darkens them
    and adds what they reflect, using Schlick's Fresnel term. Characters stay dry.
  - Only hard materials take the rain (`material_wet`, by texture name, `struct obj`
    `wet`). The first version wet everything the sky reached, grass included, which the
    author rejected. Streets, pavements, curbs, asphalt, concrete, tile, brick floors and
    the parking-lot paint are class 2: shine plus puddles. These are the ground the
    game's own Santa Monica materials wet with the `GlobalWetness` proxy. Wood, brick,
    stone, metal and building surfaces are class 1: shine only. A draw with any soft
    texture (grass, dirt, mud, sand, gravel, plants, cloth and so on) stays dry. The
    class goes to the shader as `d3d_ps_params` `wet` and rides on the surface-facing
    texture's roughness, 3 apart (`surf_class`). So it needs the PBR surface pass
    (`BL_PBR`, on by default).
  - The Enhanced tab had 14 boxes, so the last row fell off the bottom of the page.
    `layout_rows` now shares the room left by the headings among the rows, down to 30
    pixels each (`ROW_TIGHT`).
- **Lens Glare** (`BL_GLARE`, bloom section, `glare_run`). What is past white (luminance 1,
  `BL_GLARE_THRESHOLD`) is taken at quarter size and streaked: three Kawase steps sideways
  (fading over about 30 pixels) and two up and down (about 8). `post_apply` adds 0.8 of
  it after the bloom (`BL_GLARE_STRENGTH`).

Verified: the shaders compile with `xcrun metal`, the runtime builds, the game links.

Not verified:
- either effect on screen;
- whether the raindrop fingerprints match. If they don't match, the streets are still wet
  but no rings appear.

## 2026-10-28: FSR 4's own sharpening on; MetalFX against FSR 4

The author asked why FSR 4 looked softer than MetalFX. Headless captures on sm_asylum_1, both at
Performance (640x360 up to 1280x720), compared on the same frames:
- Flipping the jitter (`BL_TAA_JITTER=-1`) made FSR 4 far worse (doubled bottles, ghosted
  bartender), so the jitter we pass was already right.
- We called FSR4Metal with `sharpen` off. AMD's driver always runs RCAS after the model, so our
  picture was FSR 4 without its last pass. It now runs at sharpness 0.8 (`fsr4_sharpness`;
  `BL_FSR4_SHARPNESS` 0..1 overrides it).
- With RCAS on, FSR 4 is sharper than MetalFX on Jeanette's close-up: eyes, lashes, the choker's
  emblem and the strands of her hair. MetalFX is smoother but blurs her face.
- FSR 4 shows stair-stepped edges on her hair and along her jaw, and MetalFX doesn't. Our motion
  vectors come from the camera only (`taa_motion`), so a moving, animated character has the
  wrong motion. MetalFX then throws its history away and blurs; FSR 4 falls back to the
  640x360 pixels, which shows as steps. Motion vectors for characters (their bones' previous
  pose) would fix both. Not done.

The pictures are in `build/compare/` (ignored by git).

## 2026-10-28: Characters' own motion for the upscalers

The motion vectors were the camera's only (`taa_motion`'s full-screen pass), so an animated
character's pixels pointed to the wrong place in the last frame. MetalFX then dropped its history
there and blurred the character; FSR 4 showed its 640x360 pixels as steps.

How it works now:
- `setup_draw` notes each skinned draw of the world view (a vertex shader reading blend
  weights or indices, full viewport, perspective) with its constants (`BLMotionDraw`).
- `render_draw` adds its vertex and index bindings, and `motion_keep` keeps its constants by
  draw: the shader, the vertex and index buffers, the start, the count and the nth such draw
  this frame. With last frame's constants for the same draw, the draw goes on a list. A first
  bone that moved more than 64 units since last frame is taken for another copy of the same
  model, and the draw is skipped.
- `motion_run`, in `taa_motion`'s pass after the camera's motion, draws the listed ones again
  with a motion variant of their vertex shader (`d3d_shader_variant.motion`, d3d9_shader.c).
  The variant runs the shader's body a second time on last frame's constants at
  `[[buffer(26)]]`, which hold last frame's bones and camera, and outputs both clip
  positions.
- The fragment writes the motion where its view depth is within 2 units and 2% of what the
  frame drew. The redraw is flat while the frame's characters are tessellated, and it has no
  alpha test. Elsewhere it discards, which keeps the camera's motion.
- Skipped on a camera cut. `motion_frame_end` makes this frame's constants last frame's.

Checked headless on sm_asylum_1, Jeanette's close-up, Performance (640x360 to 1280x720),
both upscalers, before and after (`build/compare/jeanette_motion_*.png`). 64 character
draws took their own motion and nothing failed to compile.
- MetalFX: her face is sharp where it was smeared (eyes, lashes, lips).
- FSR 4: the steps along her jaw, neck and collar are gone. The ends of her hair stay
  slightly stepped (alpha-tested strands).

Not checked: in a window, other characters and maps, timing.

## 2026-10-28: The upscalers' largest step

Picking Upscaling Quality "Quality" in a 3600x2025 full-screen window aborted with
"TAA: MetalFX made no temporal scaler for 853x480". Since the menus-and-HUD change the
back buffer follows the screen's pixels, so the world view (Resolution x the quality
share) can be far smaller than the window: 853x480 to 3600x2025 is 4.2 times, more than
MetalFX's temporal scaler takes.

`world_size` now keeps the world view no smaller than the back buffer divided by the
scaler's largest step: `supportedInputContentMaxScaleForDevice:` for MetalFX, 3 times for
FSR 4 (its Ultra Performance step). The jitter phases use the same size, so they stay
matched. In that window, Quality now draws the world at 1200x675 instead of 853x480.

Verified: the runtime and boot build. Not verified: the window run itself (handed to the
author), and FSR 4 above 3 times was not tried, so 3 is the documented step, not a tested one.

### Beach house ground: surface maps and supplied pictures

The beach house had no surface maps. `tools/tex_extract.py --map sm_beachhouse_1` exported
its 344 textures. The gravel by the house is `ground/piersandb` and the beach sand is
`ground/piersand`.
- The author supplied 2048×2048 pictures of both, in the originals' layout (luminance
  correlation 0.85 and 0.88, the same mean colour). They went in as `-replace.png`, and
  `tools/tex_pack.py` packed them at 2048×2048 BC7.
- The bump and roughness maps were made from each picture at the game texture's size
  (512), read as a tile. `tools/tex_height.py` made the height maps from the pictures at
  full size.

Checked in the game by the author: the gravel's maps from the original texture. Not yet
checked: the supplied pictures.

## 2026-10-28: The menus' red glow back behind the hovered item

Since the menus went to the window's own detail, the red glow behind the hovered menu item
showed up in the wrong place (beside the logo when Load Game was hovered). The menus give
the glow's box in the game's screen pixels (1280x720, say), and the renderer drew it in
the back buffer's pixels, which now follow the window (3600x2025, say).

`bl_metal_backdrop` now also takes the game's screen size (the pause menu and the options
dialog pass it), and the overlay scales each glow's box to the back buffer. The overlay is
redrawn when that size changes.

Verified: the runtime and boot build. Not verified: in a window (handed to the author).

The pier's textures were exported too (`--map sm_pier_1`, plus `models/scenery/misc/rocks/rocka`
through `--list`). The author supplied pictures for six pier model textures in
`sm_pier_1/models/scenery/structural/pier/NewTex/`: arcadefront, arch, cliffa, supports,
walkway and walkwaystairs. Each layout matches its original (blurred correlation on the
opaque pixels 0.81 to 1.00; arcadefront 0.55, its lattice holes aside, and matches by eye).
- They went in as `-replace.png`, at the original's size times the largest power of two
  the picture holds: walkwaystairs 2048 (from 256), the rest 2048 on the long side.
- The pictures have no alpha, so the game's own alpha, upscaled, was put on each. This
  keeps the arcade front's lattice and the walkway's grate see-through.
- Bump and roughness maps were made for all six. Height maps were made for arch, cliffa,
  supports and walkwaystairs, but not for the two see-through ones. All six were packed
  as BC7.
- Two more were supplied: `plaster/giocryptwllb`, the stained wall around the pier tunnel
  arch, and `stone/twrtrima`, the carved ledge along its top. Their blurred correlation
  is 0.998 and 0.999. Both are 2048×2048 replacements, with bump, roughness and height
  maps, packed as BC7.
- The cliff rocks (`models/scenery/misc/rocks/rocka`, 1024×1024) got bump, roughness and
  height maps from the game's own texture, because the author said they looked flat.
- The rocks showed no change in the dark. The bumps (`ps_surface`) only shade relative to
  the frame's lights (`frame_lights`, the volumetric light's list), and those don't reach
  the rocks there. Rock and cliff textures (`material_rock`: "rock", "cliff" or "bluff"
  in the name, `struct obj` `rock`) now get two things. Crevice shading from the height
  map works in any light (`d3d_ps_params` `cavity`: down to 0.35 in the lowest parts).
  Their parallax is 2.5 times deeper (`BL_POM_ROCK`). Other surfaces are unchanged.
  Verified: the runtime builds and links, and shader_test compiles all 5388 variants
  (0 failed). Not verified: the look in the game.
- The author supplied a 2048×2048 picture for `rocka` (blurred correlation 0.994). It went in
  as a replacement, and its bump, roughness and height maps were remade from it.
- The beach tunnel got user-supplied 2048×2048 pictures for `stone/tnnlflra` (the cobbled
  floor) and `stone/tnnlwlla` (the rubble walls and plastered ceiling). Both went in as
  replacements, and their bump, roughness and height maps were made from them.
- The pier cliff `models/scenery/structural/pier/cliffa` (446 triangles) was remodelled
  with real relief by `tools/blender/rock_relief.py` (recipe `tools/props/cliffa.json`).
  The script subdivides it four times, rounds the inside (Catmull-Clark) and keeps the
  open edges flat. It then pushes the surface in and out by the mid frequencies of
  `cliffa_h`, up to 12 units either side, and fades the relief to nothing at the open edges.
  Last, it decimates the mesh to 20,000 triangles and 10,050 vertices; UVs are the
  original's.
  The rounding moved the surface 1.0 units on average and 10.4 at most. Blender works on
  it flipped to face outward, and the output keeps the game's clockwise winding with
  outward normals, as the other remodels do. Packed by `tools/prop_pack.py`.
  Collision is still the original shape. Not verified: the look in the game.
  On the author's first look the parallax on top of the new shape was far too deep. Rock
  drawn as a remodel now gets no parallax (and so no cavity shading), because its relief is
  in the geometry. Unremodelled rock keeps both.
  The author found 20,000 triangles far too heavy. The cliff was remade at 3,998 triangles
  and 2,039 vertices, with the relief taken from coarser features (blur 6 instead of 2
  pixels) to suit the lighter mesh.

## 2026-10-28: The rain drawn after the upscaler

The rain's drops and splashes (the textures `wet_rain_texture` recognises) are thin, fast
and see-through, and write no depth or motion of their own. MetalFX and FSR 4 blend each
pixel with earlier frames, so they smear such sprites or let them fade. MetalFX has a
reactive mask for this case; FSR 4 (FSR4Metal) takes none. So one fix for both:
- `rain_hold` (from `d3d_render_draw`): while the world view is being drawn
  (`view_state` 1, on the back buffer), a draw that samples a rain texture is held back.
  It keeps a copy of the device's state, of the vertices it reads (copied for this frame,
  as for dynamic buffers) and of its indices.
- `rain_draw_held` (from the end of `pass`, once `view_state` is 2): the held draws are
  drawn by `render_draw`, using those copies (`rain_now`). That happens after the world
  view has gone through the scaler and been brought up to the window's size, with the
  view model: at the window's pixels, depth-tested against the depth brought up with the
  picture.
- They are drawn after the world's post effects, so the occlusion and bloom no longer
  touch them.
- A frame whose world view has no pass after it drops its held draws, logged once.
- Rain drawn through `d3d_render_draw_up` is not held.

Verified: the runtime and boot build. Not verified: on screen (handed to the author). That
includes whether the drop textures are recognised at all; the log line
"[metal] rain: N draws after the upscaler" shows they are.
  Seen in the game, the cliffs still smeared with parallax. Their texture stretches over
  the whole cliff (one UV unit is about 346 game units), so even the normal depth is large
  there. Textures named cliff or bluff now get no parallax and no cavity shading; their
  bump and roughness maps stay. Rock textures (`rocka`) are unchanged.
- The beach house's cliffs are about a dozen copies of the four pier cliff models. `cliffb`,
  `cliffc` and `cliffd` were remodelled like `cliffa` (recipes in `tools/props/`):
  392, 396 and 365 triangles became 4,000, 3,999 and 3,999, with about 2,050 vertices each.
  The rounding moved them 0.8 to 1.0 units on average and 8.7 at most. Not verified: the
  look in the game.
- In the game all four cliff remodels were drawn (`[remodel] … cliffa/0.msh: 446 triangles
  drawn as 3998`, and the same for b, c and d), yet the cliffs still showed flat-edged
  patches. The object shadows (`bl_props_load_visible`) still read each prop's original
  `.mdl`, so the old low-poly cliffs shadowed the new surfaces wherever those dipped below
  them. A remodelled prop now casts its remodel's shape (every mesh from
  `build/remodels/<model>/<k>.msh`, `remodel_tris` in `bl_props.c`). This holds for every
  remodelled prop, which matches what is drawn. The lighting rebake's casters (`bl_props_load`)
  are unchanged. Not verified: the look in the game.

## 2026-10-28: Finer, lit rain

The rain on the Santa Monica maps is the Unofficial Patch's `raindrops2` particle: 1000
drops a second from `rain_follow_emitter`, each a 3x10-unit sprite of
`particles/dropletfast.tga`, a 5x25 picture, grey and unlit. Two changes to how the
renderer draws it, using the held rain draws (previous section):
- **A finer drop.** In place of the 5x25 picture, `rain_drop_texture` draws the same shape
  at 32x160 with its own mipmaps: a thin streak, faint at its tail (the top) and fullest
  towards its head, with a glint at the head. Grey with straight alpha, as the game's. It
  goes in `texture_of` as the texture's `hires`.
- **Lit by the light around it.** The shader variant `rain` (`d3d9_shader.h`;
  `ps_rain_light` in `d3d9_shader.c`, for shader and fixed-function draws alike) reads the
  finished world view (`hdr_world`, copied this frame) at the pixel and at 8 points round
  it, 4% of the screen's height away. The drop's colour is scaled by
  0.2 + 3 x that light, before the fog. Drops in front of lamps and neon take their colour
  and shine; in the dark they all but go.
- Only held draws are lit (`rain_now`). The splash rings keep their own picture.

Verified: the runtime and boot build. The fixed-function shader with the variant was
generated and compiled with Metal's runtime compiler. Not verified: on screen (handed to the author).
- The author still saw big triangles on the cliffs, and the wall lamps standing off them.
  - The triangles: the game lights a static prop at its own corners, and the remodel took
    those colours blended across each original triangle. So a lamp's light still came out
    triangular. `prop_remodel.c` now smooths a relief remodel's byte colours (usage COLOR)
    across the new mesh, a Gaussian mean within 48 units, when its folder holds a `smooth`
    file. `tools/prop_pack.py` writes that file for recipes with `"method": "relief"`. It
    logs `[remodel] <file>: N colour elements smoothed`. N is 0 if the draw has no colour
    stream, in which case the triangles come from elsewhere.
  - The lamps: `tools/prop_pins.py` finds every prop (static, or an entity with a model)
    whose origin lies within 24 units of a placed cliff's surface, on every map that places
    it. It writes them in the cliff's own space to `<name>_pins.json`.
  - `rock_relief.py` keeps the original surface within 40 units of each pin, fading to the
    full rounding and relief by 96. `cliffa` has 24 pins (the cage lamps and the walkway
    steps on the beach house and pier maps), `cliffb` 1, `cliffc` and `cliffd` none. The
    pins' distance to the surface changed by 1.8 units at most.
  - Remade at 3,999, 4,000, 3,999 and 3,999 triangles. Not verified: the look in the game.
- The author still found the cliffs a mess, for two reasons.
  - The wide pins (40 and 96 units) left the original's big flat triangles around the steps.
    The pins now keep the surface within 12 units and fade out by 40.
  - The relief folded when thinned. Adjacent triangles met at a median of 25 degrees,
    against 4.4 in the 171,264-triangle mesh before thinning. The relief now takes only the
    height map's broad forms (blur 40 minus blur 240 pixels, depth 32), which 4,000
    triangles can carry: median fold 7 to 8 degrees, 0.6% of edges above 45. The bump map
    keeps the fine detail.
  - The lamps' distance to the surface changes by 3 units at most.
  - The game logs `1 colour element smoothed` for all four cliffs, so the lighting
    smoothing works. Not verified: the look in the game.

## 2026-10-28: The rain found on the particle sheet

The author's window run on sm_beachhouse_1 printed no "[metal] rain:" line, so none of the
rain work above was running. That includes the puddle rings and the held, finer, lit drops.
The fingerprints in `wet_rain_texture` match the game's files, so the game had to be
changing the pictures as it loaded them. Two headless runs (the author's go-ahead for each,
`BL_RAIN_TEXTURES`, debugging since removed) showed how:
- No texture is ever 5x25 or a lone 64x64 ring.
- The game packs the sprites its particle systems use into shared 256x256 A8R8G8B8
  sheets. On sm_beachhouse_1, a sheet written in frame 215 holds the drop at 0,0 (as
  stored, not upside down), the mist's furball at 16,0, the splash ring at 56,0 and other
  sprites below.

So, replacing the whole-texture fingerprints:
- `wet_rain_sheet` (texture upload) marks a 256x256 A8R8G8B8 texture as the rain's
  when it holds the drop at a step of 8 texels, either way up (a one-texel alpha check,
  then the 5x25 fingerprint, `bl_tex_key` with the sheet's pitch). It then looks for the
  ring's 64x64 fingerprint the same way, records both places (`struct obj` `rain_drop`,
  `rain_ring`, `rain_flip`) and logs "[metal] rain: the particle sheet with its drop
  at ...".
- `rain_kind` (from `rain_hold`) reads where a draw's first vertex reads the sheet
  (texture coordinate 0, FLOAT2): in the drop's place 1, in the ring's 2, elsewhere 0.
  The sheet's other sprites (the mist, sparks) are left as they were.
- Held drops have their coordinates moved from the drop's place on the sheet to the whole
  of `rain_drop_texture`. `setup_draw` binds that texture in the sheet's place for them
  (`rain_now_drop`). The texture swap through `hires` is gone.
- A draw of the sheet through DrawPrimitiveUP is logged once and not held.
- The puddle rings' "rain is falling" now means the rain sheet is drawn from.

Verified: the runtime and boot build, and the sheet layout above, from the dumped sheet.
Not verified: a run with the new recognition (handed to the author). The log lines to look
for are "[metal] rain: the particle sheet with its drop at 0,0, splash ring at 56,0" and
"[metal] rain: N draws after the upscaler".

- Supplied pictures keep their own size. `tools/tex_pack.py` used to force every hires texture to the original's size times a power of two, so the author's 1440x2880 cliff picture went in at 1024x2048. A `-replace` picture now packs at its own size (rounded down to whole BC7 blocks, shape within 2% of the original's); upscales keep the power-of-two rule. The pier's cliffa (1440x2880), supports (1440x2912) and arcadefront (2912x1440) were reinstalled from the author's pictures at full size. The runtime loader already handled any size.

- Cliff remodels no longer come through the stairs. `tools/prop_pins.py` pinned each mounted prop at its origin only, so a long stairway or walkway was held at one point and the new relief pushed through the rest of it. It now samples every mounted prop's whole surface every 8 units (read with `mdl_extract.parse`) and keeps every sample within 24 units of the cliff, one per 8-unit cube; the other remodelled cliffs are left out so their joins still take the new shape. `rock_relief.py` finds the nearest pin with a KD-tree. Pins: cliffa 3526, cliffb 31, cliffc 170, cliffd 98. Under the pins the surface moves 0.1-0.6 units on average (at most 6, from thinning).

## 2026-10-28: The rain's flicker

With the rain recognised, the author saw the whole picture flicker in a window (Quality
upscaling, 3600x2025). A headless run on sm_beachhouse_1 (native size, the author's
go-ahead) added a count every 100 frames. The rain was held in only 8, 6 and 45 of each 100
frames, and never dropped. The game draws a frame's particles from one sheet together:
drops, splashes and the mist's puffs in one draw, in depth order. `rain_kind` judged a
draw by its first vertex, so the rain switched frame by frame between the held, lit,
full-size drawing and the game's own drawing through the scaler.
- `rain_kind` now holds a draw when any of its vertices reads the drop or the splash
  ring. The mist's puffs in the same draw go with it, lit the same way.
- Moving the coordinates onto a separate drop texture can't work for mixed draws, so it
  is gone. The finer drop is now part of a copy of the sheet 4 times the size
  (`rain_sheet_hires`, made once when the game writes the sheet, with its own mipmaps): the
  sheet brought up smoothly, with the finer drop drawn in the drop's place. It is the
  sheet's `hires`, so every draw from the sheet uses it.
- The count stays in the log: "[metal] rain: of the last 100 frames, N drawn after the
  upscaler (L lit), D dropped".

The six frames saved headless (600-605, native size) showed no flash, so the flicker
needs the upscaled size to show. Verified: the build. Not verified: the window run (handed
to the author), where the count should read close to 100 drawn.

- Fine grain on cliffs. The cliff texture (now the author's 1440x2880 picture) is stretched over a whole cliff about 560 units tall, about 4 texels per unit, so close up each texel covers several pixels and the detail blurs. The surface variant (`ps_surface`) now reads the colour texture's own brightness 4 times smaller, over its local mean (the same read 4 mipmaps blurrier), and multiplies it in where the texture is magnified past a pixel (faded in from 0.7 to 2.5 pixels per texel). Brightness only, so the picture's colours and layout (the grass band) stay as they are. `d3d_ps_params.grain` (was padding): 0.8 for cliffs (`material_rock` 2), 0 for everything else.

- Van (vw_bus) rebuilt and retextured. The smooth remodel (`prop_soft.py`) cannot round it: the van is flat panels whose normals average across corners, so curving puffs the roof up, and held back it changes nothing. New `tools/blender/prop_rebuild.py` (recipe `tools/props/vw_bus.json`, method "rebuild"):
  - each face is turned to match its own normals, then the imported normals are cleared;
  - the body's corners (its largest piece, edges of the VW_Bus material at least 15 units long meeting at over 35 degrees) are rounded 2.5 units in 2 steps, UVs interpolated;
  - the wheels (separate pieces within 16 units of the axle centres) get the circumferential edges on their outer half split to 24 sides along the true arc;
  - shading is smooth, with edges sharper than 40 degrees left hard.
  
  Result: 6,238 triangles against the original's 5,217; the winding matches the game's on every face.
  
  Rejected: 48-sided wheels and 3-step rounding (10,679 triangles); collapse thinning of the whole van (dragged the texture across the window frames); collapse thinning of the interior alone (pushed the lining through the body).
  
  The author's 2048x2048 `NewTex/vw_bus.png` is installed as `vw_bus-replace.png` and packed at 2048 BC7.

### The Video tab's resolution kept after Apply

Options is made again each time it opens, and the Video tab's constructor reads the current
mode from the engine (0x1001b750), which keeps the start-up size until the game starts again.
So after a live change the drop-down went back to the old resolution ("it snaps back").
GameUI (re-translated): at 0x1001b78a, before that mode is copied to the selected one
(+0x10c), `bl_vgui_VideoCurrent` puts the size the world view is drawn at in its place, as
`bl_vgui_VideoApply` already does on Apply.

Verified: GameUI re-translates, the runtime builds, the game links. Not verified on screen.

## 2026-10-28: Bounced light: variance-guided filter; upscaled intro movies

### Bounced light's noise filter
Godot's 4-neighbour smart blur (2 passes) is replaced by a variance-guided a-trous filter
(`ssil_filter`, after Schied et al. 2017's SVGF, written here; nothing taken from LSGI, whose
licence needs the author's permission): 4 passes of 5x5 taps 1, 2, 4 and 8 half-resolution
pixels apart, each weighted by its view depth against this pixel's plane and by its
brightness against this pixel's, in 4 of the noise's standard deviations. The history
(`ssil_history`) now also keeps the mean of the brightness and of its square (a second
target), from which the filter's first pass takes the noise left in the mean; a pixel with
fewer than 4 frames uses at least its 3x3 spread, so freshly uncovered areas are spread wide
and settled ones keep their detail. The history is clipped to 2 standard deviations of the
3x3 mean instead of the min/max range (a range of one frame's noise pulled it about), and
restarts only on a large cut. `BL_SSIL_BLUR` is now the filter's passes (default 4).
The author's first window run showed black squares at the picture's corners: the gather leaves
a few pixels there not finite, which the old 2-pixel blur kept small and the new filter's
30-pixel reach spread. The history and the filter now take such pixels as no light. The
author's next run: the squares are gone.

### Upscaled intro movies
`tools/movie_upscale.sh` decodes each Bink movie with ffmpeg, upscales its frames with
Real-ESRGAN (realesrgan-x4plus, then down to 2x) and writes `build/hires/movies/<movie>.mov`
(HEVC, no sound); `<movie>.sig` holds each original frame shrunk to 8x8 RGB. Bink still
plays the movie, its sound and timing; `d3d9/movie_hires.m` finds the frame Bink draws among
the originals by that 8x8 picture and draws the same frame of the .mov in its place (the
movie identified only when one matches clearly better than the rest). Only troika.mov is
made: 4x Real-ESRGAN runs about 3 s a frame on an M4 Pro, too slow for all four. Not seen in a
window.

### Effects switched without the game stopping

Switching an effect on the Enhanced tab (reflections, bounced light, skin scattering, rain
effects, contact shadows) gives the world's draws other shader variants and pipelines, all
needed on the next frame. They were built there one after another, and with macOS's shader
cache empty (every shader's source changes when the shared parameters do) that frame took
about half a minute.

- `bl_effect_set` now starts background builds: until a frame of the world view is drawn with
  nothing missing, a missing variant (`shader_function`) or pipeline (`pipeline`, now
  `pipeline_build`) is compiled on a global queue, on all cores, and the draws that need it
  are left out until it is ready. `builds_finish` puts the finished ones in the caches
  between frames and logs `[metal] effects: N shaders and M pipelines built in the
  background` at the end. A frame whose world draws all waited still counts as a world view
  (no switch to the menu layout), and the characters' motion pipelines wait instead of
  marking the shader as failed.
- Start-up and map loads are unchanged (the early compile and the draws' own builds).

Verified: the runtime builds without warnings and the game links. Not verified in the
game: how long the builds take, and whether objects are missing for a moment after the
options close.

### No upscaler
The Visual tab's Upscaler drop-down is now None, MetalFX, FSR 4. None (`BL_UPSCALER=none`,
registry value 2) draws the world view at the window's own size through MetalFX's temporal
scaler, for its anti-aliasing alone; the saved quality is kept for when an upscaler is chosen
again. With None the Upscaling Quality drop-down is greyed and does not change (bl_vgui_poll
clears its enabled flag, which the options' painting and click handling read). Built; not
seen in a window.

### Load Game and Save Game at the screen's scale

The Load Game and Save Game dialogs kept the game's own layout, made for its smaller fonts:
list rows 20 pixels tall at 1080, so the saves were tiny text on a big screen. They are now
laid out each frame like the options (`layout_games` in bl_options.c, from
bl_options_FrameBackground): a panel 1500 by 860 (in 1080 units) in the middle, the notes
under the title stacked (they overlapped before), the save's name field (Save Game), the
list with 40-pixel rows and header, and the buttons in a row at the bottom.

Verified: the runtime builds and the game links. Not verified on screen, including the
Save Game dialog's name field and the list's column widths in the wider panel.

### No stall after a menu closes

After the options closed, the first frame with the world view took 3.8 seconds, all of it
waiting for the GPU (`[hitch] frame 1239: 3847.7 ms ... waiting for the GPU 3785.1`; the author
saw up to half a minute). The frame before it had no world view, so that frame was drawn at
full size (`world_low` is set from the frame before) and the temporal scaler was made again
for it ("MetalFX temporal scaler, 3600x2025 to 3600x2025"), then once more for the next
frame's smaller size. A new MetalFX scaler, or FSR 4 context, is that slow to start.

- The first world view after a menu (`world_after_menu`, set in present) now leaves the scaler
  out: drawn at full size it needs none, and its history starts again on the next frame. The
  scaler made for the upscaled size is kept.
- Slow frames are now logged without BL_HITCH: one over a second, and a run of slow frames
  of 2 seconds or more. The Direct3D device's Reset is logged.
- Effect changes build their shaders in the background (the section above) as well; that
  turned out to be 2 shaders and 23 pipelines here.

Verified: the runtime builds and the game links. Not verified in the game.

## 2026-10-28: The pier's smooth sand matches the supplied beach sand

On the pier the beach sand (`ground/piersand`, the author's 2048×2048 picture with surface
maps) met the smooth packed sand (`ground/piersandc`) and its wet edge
(`ground/piersandcwet`), which had neither, so the seam showed. Both now have a 2048×2048
`-replace.png` made from the author's piersand picture. Its fine detail (the picture less a
48-pixel wrapping blur) is laid over each original's own broad colour, so the lighter dry
and darker wet tones stay. They also have the piersand bump and height maps. The wet one's
roughness is 0.6 times as rough, and it keeps its own alpha for the blend. tex_pack packed
both as BC7.

Not verified: in the game (handed to the author).

The smooth grey strip along the shore was a third texture, `blends/blend_pierc` (512×2048:
piersandc four times down, correlation 0.96 per block, with an alpha mask). It now has a
2048×8192 `-replace.png`: piersandc's new detail four times down, laid over the strip's own
broad colour, with its alpha upscaled. Colour and alpha were resized apart, because
resizing them together premultiplied the clear parts dark. The bump, roughness and height
maps are piersandc's, four times down. It is packed as BC7. Not verified in the game.

The line was still there once the textures matched, now as light: warmer on the beach
side, running straight from the fire pit along where the surfaces meet. `blend_pierc` and
`piersandcwet` are `$translucent` (their .vmt files), and alpha-blended draws were never
given the surface variant. So they had no bumps and no added light from the frame's lights
(the fire among them), while the opaque `piersand` beside them had both. Now a
see-through lightmapped draw (`metal_render.m`, `k->psv.surface`) gets the variant for its
lighting too. Its facing attachment stays unwritten (`k->surface` 1), so the reflections
read what is under it as before. Verified: the runtime builds and boot links. Not verified:
in the game (handed to the author).

The author found the line went away only with Ambient Occlusion off. The occlusion reads the
depth buffer, and the see-through surfaces write none (`$translucent`). So it shaded the
shore as whatever lay under it, and that step showed as a line along the edge of the
opaque beach. In the world view, a see-through lightmapped draw with ordinary alpha
blending, the depth test on and depth writes off is now drawn a second time for its depth
alone (`overlay_depth`: no colour or blending, alpha test at half). The occlusion, haze and
reflections then see the surface that shows. Not verified: in the game.

## 2026-10-28: Audit fixes (renderer, options, Windows layer, tools)

Fixes for the whole-repo audit's findings, risks and loose ends.

Renderer (`metal_render.m`, `d3d9_adapter.c`, `d3d9_resources.c`, `lm_bake.m`):
- **Sharpening box and FSR 4:** with the box off, FSR 4's own sharpening is off too.
  With it on, both sharpen as before (the look that was approved).
- **Clears:** a stencil-only Clear no longer clears depth (depth and stencil are tracked
  apart). A clear still waiting on one target now runs before a clear of another
  replaces it, and before the target is sampled, copied (StretchRect) or read back
  (GetRenderTargetData). Before, it could be lost or land on top of the copy.
- **Rewritten textures:** a texture the game rewrites after drawing with it now reuses
  a spare one the GPU has finished with (more than 3 frames old, up to 64 kept), not a
  new one every time.
- **Formats:** G16R16, R16F and G16R16F are made as real two- and one-channel formats
  (the missing channels read as 1, as in D3D9). Depth formats are no longer offered as
  textures, which the renderer cannot sample; a log line says if the game asks.
- **Rain held for after the upscaler** keeps a reference to every object its draw
  uses, so a release by the game in between cannot free them.
- **Zero-size textures** are refused (D3DERR_INVALIDCALL). **Shader length** is found
  by walking the instructions (comments and constants skipped), not by searching for
  the end token. Checked against all 898 dumped game shaders: every length matches.
- A leak in the lighting rebake's error path.

Options (`bl_options.c`, `bl_vgui.c`, `bl_cocoa.m`):
- The row-order cache is forgotten when a dialog is opened again or another one is laid
  out, so a new control at an old address cannot take an old place.
- Opening Options no longer turns Enhanced shadows off by itself; only the player's pick
  changes it.
- Display Mode follows Cmd+Return, Cmd+Ctrl+F and the green button: entering full screen
  that way saves Fullscreen, leaving it saves Windowed.
- Image Quality's description says what it does here. Descriptions for controls that do
  not exist (Widescreen, Brightness, Music, Sound Quality) are gone.
- Wrapped description text is cached; it was measured again every frame, one call into
  the game per character.

Windows layer: negative Get/SetWindowLong indices, 64-bit DIB size math, registry lines
of any length, RegQueryValueA with a zero-size buffer, RegCloseKey on bad handles,
DuplicateHandle of GetCurrentThread()/GetCurrentProcess() and of thread and event
handles, error codes for a full disk, a non-empty folder, another volume and a long
name, last-error set on bad paths, and a lock on the environment table.

Tools and repo:
- `tools/colab_import.py` refuses zip entries that would write outside build/textures.
- `tools/build_lock.sh` takes over a dead build's lock by renaming it first, so of two
  builds only one takes it; a lock with no process number is taken after 30 seconds.
- `tools/movie_upscale.sh` writes the .sig with the .mov, upscales each different frame
  once, writes under a temporary name until each step is whole (a stopped run goes on
  where it was), checks the frame counts match, and takes `--game <dir>`. The stopped
  nvidiabloodlogo run's 369 upscaled frames were checked whole and are reused.
- `tools/build_tests.sh` builds shader_test, bsp_check, bake_view, gi_view, zlib_pilot
  and fs_smoke. `bl_gi_gen` (no callers) removed.
- `.gitignore` covers movies, signatures, frames, meshes and packs.
- Other games' names removed from comments and docs; the test tone map is now
  `BL_TONEMAP=filmic` / `filmicx`.
- The 14 switches with no menu control (`BL_PCSS`, `BL_TESS` and the rest) are developer
  tuning, listed with the others in the README.

Verified: the runtime builds, boot links, `runtime_unit` passes 85 of 85, and all six
tests build. Not verified in game: everything above. The options
(shadows, display mode, descriptions) and the movies need a look in a window.

That fixed the line at the beach's edge. But the alpha test at half drew a new hard line
where the wet sand (`piersandcwet`, its alpha a 15-second sine) washes in. The depth pass
now keeps a pixel where its alpha beats a 4x4 ordered dither (`d3d_shader_variant`
`dither`, alpha test off). The occlusion, which works at half resolution and filters 4x4,
then sees the surface in proportion to how much of it shows. Verified: the runtime builds
and boot links. Not verified: in the game.

## 2026-10-28: Skip intro movies (Gameplay tab)

A new box on the Gameplay tab, under Quest compass: **Skip intro movies** (off by
default, saved as `SkipIntroMovies` beside the renderer's settings). The engine plays the
four movies one after another from one function (engine.dll 0x200fb52c-0x200fb553), and
each play ends at once when BinkOpen returns nothing (0x200fbd8a). With the box ticked,
CreateFileA refuses `.bik` files in the game's `media` folder (the four intro movies are
the only movies there), so Bink cannot open them and the game goes straight to the menu.
The change applies at the next start.

Verified: builds, links, `runtime_unit` 85 of 85. Not verified in game: the box, and a
start with it ticked.

## 2026-10-28: No 4:3 menus

The author wants no 4:3 anywhere. The main menu and loading screens are no longer narrowed
to a centred 4:3 area with black bars: they fill the window's width, as the pause menu
already did. Removed: the squeeze in `set_viewport` and `hair_capture`, `frame_squeeze`,
`menu_bars`, the pause-frame flag that only served it, and the mouse mapping for it
(`bl_cocoa_set_squeeze`). The world view's widescreen correction is unchanged. The intro
movies keep their own shape (centred, with bars) so the logos are not stretched.

Verified: builds, links, `runtime_unit` 85 of 85. Not verified in game.

## 2026-10-28: Traffic light rounded

`models/scenery/street/streetlight/streetlight.mdl` (the traffic light with its street
lamp, in 15 maps) is remodelled by the new `tools/blender/prop_round.py` (recipe
`tools/props/streetlight.json`, method "round"). The game's split triangles are joined back
into quads. Edges meeting at under 70 degrees (a tube's facets) are smoothed. Sharper ones
(box corners) keep a 0.8 crease, so they are only slightly rounded. One Catmull-Clark
level follows, then flat faces are merged again.

The pole and its fluted base are left as they were (`"keep": ["pole_green_base"]`): with
two levels they melted into a smooth taper.

Result: the arms curve instead of kinking, the lenses and hoods are near-round instead of
octagonal, and the housings' corners are softened. 1011 triangles become 3186, all wound
the game's way. The red, yellow and green lens meshes share one key and are told apart by
their positions. Not verified in game.

## 2026-10-28: Road going black, steadier ambient occlusion

**Black road.** On a downtown street the road went pure black when the camera looked
along it, and came back when it looked down. The cause was the screen-space reflections
in `post_apply`. They take out the game's cubemap share of each pixel (the info target's
rgb) and put the traced reflection in its place. Where the game later drew over the road
without writing the info target (a decal), that share could be more than the pixel still
held. The pixel then went below zero and was clamped to black. Looking down, the trace
finds nothing, so nothing was taken out and the road looked normal. The share taken out
is now capped at what the pixel holds. Nothing changes where it was already within that.

**Ambient occlusion flicker.** Under TAA the occlusion's pattern turns each frame, and
`ao_history` blends the result with last frame's. Last frame's value was clamped to the
range of the filtered result's 3x3 neighbours. The filtered result changes from frame to
frame by more than neighbours differ from each other, so last frame's value was mostly
thrown away and the occlusion flickered. The allowed range now also covers this frame's
own noise: the spread of the unfiltered occlusion over the filter's 4x4 tile. The new
frame's weight goes from 0.15 to 0.1. Pixels whose depth changed still drop last frame's
value.

Verified: builds and links, `runtime_unit` 85 of 85, and both shader sources compile
offline with `metal`. Not verified in game.

## 2026-10-28: Lens glare without ghost copies

In the rain on `sm_hub_1`, the rounded traffic light's wet arm is lit past white by the
street lamp above it. The Lens Glare (`glare_run`) then drew faint copies of the arm above
and below it. The sideways streak's reads were 16 quarter-size pixels apart, wider than the
streak before them, so a long bright thing came out as copies a step apart. The steps are
now 1, 3, 9 and 27 sideways, and 1 and 3 up and down: each step's reads are no further apart
than the streak before them is wide, so the streak is smooth. One more quarter-size pass.
The threshold, strength and fade are unchanged. Not verified in game.

## 2026-10-28: Road textures exported; the author's pictures for eight of them

All 36 road and street textures (asphalt, streets, kerbs, pavements, crossings, manholes)
are exported to `build/textures/maps/roads` (`tex_extract.py --list ... --out`). The author
supplied pictures in `roads/ground/NewTex`. Eight went in as `<name>-replace.png` at their
own size: ground/streeta, streetb, streetc, streete, ohstreeta (2048x2048), streetd
(3072x1536), sidewalka (1440x2880) and ocemanholea (2048x2048; the file was spelt
`oceamanholea`).
- streetd's picture was 2752x1536, 10% short of the original's 2:1 with the same layout,
  so it was stretched to 3072x1536.
- streetb keeps the game's alpha, resized.
- sidewalka's old PBRify upscale (sm_asylum_1) was removed, since tex_pack refuses two
  upscales of one texture.
- curbbred was left out: its picture is 2752x1536 and shows only part of the 8:1 strip.

The bump, roughness and height maps already made for sidewalka, streetb and streetc are
from the old pictures. The layout is the same, so they still line up. Not verified in game.

## 2026-10-28: The author's pictures for the bus stop bench and sign

The textures of Santa Monica's street props are exported to `build/textures/maps/street_props`:
the bench (`structural/santamonica/sanbench`), the bus stop sign (`sanbusstop`) and the
lamp post beside each bus stop (`street/pierlightb/pierlightbsuper`). An exported
`street/lamppost` turned out to be a different lamp. The author's 2048x2048 pictures for the
bench and sign match the originals' layout and went in as `-replace`, packed at 2048x2048
BC7. The bump and roughness maps from the pawnshop export are from the old pictures, in
the same layout. Not verified in game.

## 2026-10-28: The author's pictures for the outside of the diner

The diner's 16 outside textures are exported to `build/textures/maps/diner`. The author's
pictures for six of them went in as `-replace` at their own size and are packed as BC7:
dinbasea, dintrimb and dinbmpr (4128x1024), dinwlla and the model roof (2048x2048, the
original's alpha kept) and the model pillar (1440x2912). The picture for dintrima
(2752x1536) is not the original's 4:1 strip shape, so it was left out. Not verified in game.
The diner entrance's other textures followed (steps, door plate and handle, ceiling, porch
light). The author's pictures for the steps, cemstepsa and cemstepsbtop (2912x1440, both 2:1
like the originals), went in as `-replace`, packed as BC7. These steps are used on other
maps too, so they change there as well. Not verified in game.

## 2026-10-28: PBRify maps from the author's road and street pictures

Normal (`_n`) and roughness (`_r`) maps were made with PBRify_Remix's models from the
author's `-replace` pictures, scaled to the game texture's size as before:
- roads/ground streeta, streetb, streetc, streetd, streete, ohstreeta, sidewalka and
  ocemanholea, read as a tile so they repeat without a seam (sidewalka's height map too,
  as it had one);
- street_props sanbench and sanbusstop.

The renderer takes the last `<name>_n.png` it finds under build/textures/maps, so the old
maps of these names (made from the old pictures, in sm_asylum_1, sm_pawnshop_1 and
sp_tutorial_1) were removed. Each now has one map, and it is the new one. About 7 s in all
(a scratch script on chaiNNer's Python). Not verified in game.

## 2026-10-28: more of the author's pictures for the diner entrance

The author's pictures went in as `-replace`, packed as BC7:
- `decals/damage/dinbrickb`, 4128x1024, with the original's alpha;
- `metal/blackpaint_clr`, 2048x2048;
- `plaster/ceilinga`, 2048x2048;
- the model `doorknoboffice`, 1440x2912;
- `metal/doorplate`, 516x4128. The picture (1024x4128) has the original's layout
  stretched to twice its width, so it was narrowed back to the original's 1:8.

The old PBRify upscales of doorplate and ceilinga were removed, because tex_pack refuses
two upscales of one texture. dintrima's picture is still not the original's strip shape, so
it was left out. Not verified in game.

PBRify normal and roughness maps were then made from all 13 of the author's diner pictures,
at the game textures' sizes, the same way as for the roads. Brush textures were read as a
tile; models and the decal were not. The 26 old maps of the same names in other map
folders, made from the old pictures, were removed.

## 2026-10-28: Shadowed light shafts and depth of field in conversations

Both are in `runtime/d3d9/metal_render.m`.

- **Shadowed light shafts.** The haze (volumetric light, `fog_at`) is now cut by what
  stands between a lamp and the air. It uses the object shadows' six views round each
  shadow light (`pshadow_views`). These hold the distance from the light to the nearest
  surface, map or prop. Up to four of the haze's lights have views at a time: the
  brightest the camera sees, the same lights the object shadows pick.
  - Each of those lights gets 24 steps of its own over the stretch of the view ray inside
    its reach, instead of the shared 16 over the whole ray. A step is dropped where the
    views see something nearer the light.
  - The other lights keep the old unshadowed haze.
  - `post_run` now prepares the views whenever the haze is on, even with the Enhanced
    shadows off. `pshadow_prepare` hands them to the haze (`fog_views`).
  - With the temporal scaler on, the steps' start moves each frame (`sframe`), so the
    scaler smooths the beams' edges.
  - Not yet: see-through textures (chain-link, glass) block light as solid or not at all,
    depending on how the map marks them.
- **Depth of field in conversations** (`BL_DOF`, the Enhanced tab's "Depth of Field" under
  Camera, default on).
  - While the dialogue screen paints, the background goes soft. `bl_dialog_focus` in
    `bl_dialog.c` reports the dialogue screen, and `dof_step` fades the effect in and out
    over 20 frames.
  - The focus is the nearest depth over the middle of the picture, eased over frames
    (`dof_focus`).
  - Each pixel's blur grows with how far behind the focus it lies, up to 0.9% of the
    picture's height, with a little for what is well in front. 40 taps on a golden-angle
    disc, turned per pixel and frame.
  - A tap counts only where its own blur reaches the pixel, so the sharp face does not
    smear into the background. Bright taps count more, so lamps open into discs.
  - `dof_run` runs from `pass()` on the finished world view, before the scaler, view model
    and HUD.
  - The options box is in `bl_vgui.c` and its hint in `bl_options.c`. The Volumetric Light
    hint now mentions the beams.
- Verified: builds and links. Not yet seen on screen. The author checks it in a window run
  (the pier and Santa Monica's streets for the shafts, any conversation for the depth of
  field).

## 2026-10-28: Field of View slider and idle breathing (Gameplay tab)

**Field of View.** The Gameplay tab has a "Field of View" slider, from 75 to 120 degrees
with a tick every 5. The game's own is 90. It is a plain vgui::Slider (GameUI 0x10035C30;
SetRange 0x10036620, caption 0x100363E0, knob placement 0x10035D90, named in
`modules/GameUI/global_aliases.manual.sci`). The options screen shows its value in
degrees (`bl_vgui_slider_in_units`), not as a share of the range like the game's sliders.
It takes effect as it moves and is saved as `FieldOfView` under the native settings key.
It is applied in `bl_client_HorPlus` to the player's own view, the one the game sets at
exactly 90. Zooms, dialogue cameras and the first-person hands keep theirs, and the Hor+
widening follows as before. This replaces the `BL_FOV` environment variable.

**Idle breathing.** An "Idle breathing" box sits under "Skip intro movies", on by
default (`IdleBreathing`). While the player stands still (under 4 units a second), the
player's view rises and falls with a slow breath every 4.2 seconds, in a little quicker
than out. It also drifts very slightly from side to side. The most it ever moves is
about 0.15 degrees, plus 0.3 units up and down. It fades in over about a second of
standing and out within a fraction of a second of moving. It holds still while a menu is
up (the cursor is shown). Only the renderer's copy of the view setup is moved (angles at
+0x60, origin at +0x48, read just after by AngleVectors), so the aim is unchanged.

Verified: GameUI re-translates (14 s), the runtime builds with no warnings, the game
links, and `runtime_unit` passes 85 of 85. Not verified in game.

## 2026-10-28: dintrima built in code

The author's picture for the diner's trim band `concrete/dintrima` never had the original's 4:1
shape, so the texture is now built in code instead: `tools/tex_dintrima.py` (about 3 s)
works from the original's layout at 8x (4096x1024).
- The mouldings come from the original's median colour per row, sharpened.
- The stains are the original's, blurred and enlarged.
- The carved frieze is the original enlarged, sharpened and lit as relief from its own shading.
- The block joints are drawn as clean cuts.
- Tiling noise adds limestone grain, light mottling and pits.

It tiles left to right. It went in as `-replace`, packed as BC7, with PBRify normal and
roughness maps. The old maps (sm_pawnshop_1, sp_tutorial_1) were removed. An image-model route
(gpt-image-2 through Codex) was tried first and made nothing: the Codex models on the account
do not offer its image tool. Not verified in game.

## 2026-10-28: Depth of field in play

The Depth of Field box (`BL_DOF`, `dof_run` in `metal_render.m`) now works all the time,
not only in conversations.

- **The lens.** In play the blur is that of a thin lens like the eye's at night:
  - The focal length matches the game's vertical field of view on a 24 mm high frame
    (`12 * p11` mm), at f/2 (`DOF_FNUMBER`).
  - The blur is `f² / N * |1 - S/D| / (S - f)`, taking a world unit as an inch.
  - It is capped at 0.6% of the picture's height (`DOF_PLAY_MOST`).
  - With the game's wide view this keeps nearly everything sharp down a street. What lies
    behind something close goes a little soft.
- **The focus in play.** It is the mean, in dioptres, of 5 x 5 depths over the middle of
  the screen, eased each frame as an eye or an autofocus refocuses (`dof_focus`, the
  focus buffer's second float).
- **Conversations are unchanged.** As before, the close-up's focus and blur fade in over
  20 frames, now from the play blur instead of from none.
- **Running cost.** The pass now runs every frame while the box is ticked. Pixels with
  less than half a pixel of blur are passed through untouched.
- The box's hint in `bl_options.c` describes both.
- Verified: the shader compiles offline, and the build links. Not yet seen on screen.
- **Changed after the author's run.** The lens blurred close objects whenever the focus was
  far, and did little in the distance. Play now blurs only what lies behind the focus:
  - Nothing out to twice the focus distance, then more up to ten times as far.
  - The most is 0.4% of the picture's height (`DOF_PLAY_MOST`), doubled while the focus
    is within 100 units.
  - The focus goes no further than 800 units (`DOF_FAR`), so the distance always softens
    a little.
  - Nothing in front of the focus blurs.
  - Conversations are unchanged.

## 2026-10-28: the diner's window walls built in code

`tools/tex_crisp.py` (about 4 s each) enlarges a painted texture 4x in code and keeps its
layout:
- Lanczos, wrapping at the edges.
- Strong sharpening only along the large edges, found on a smoothed copy so the plaster's
  speckle is left alone (a first version, which pulled every pixel to its local max or min,
  turned the plaster into pebbly cells), and light sharpening everywhere else.
- Tiling grain, bumps and pits, less on saturated colours (the curtains).
- Alpha enlarged and kept.

It made `plaster/dinwndwa` (the two windows with teal curtains and the stained ledge below)
and `plaster/dinwndwb` (the arched window) at 2048x2048. Both went in as `-replace`, packed
as BC7, with PBRify normal and roughness maps. Not verified in game.

## 2026-10-28: First-person body (Gameplay tab)

A "First-person body" box sits on the Gameplay tab, on by default (`FirstPersonBody`).
With it on, the player's own model is drawn in first person, so looking down shows the
chest, legs and feet.

- **Drawing it.** `C_BasePlayer::ShouldDraw` (client `0x100A7A50`) draws the local
  player only when `input->CAM_IsThirdPerson()` is true (the melee camera). The test at
  `0x100A7AA0` now asks `bl_client_BodyShown`, which also answers "draw" in first person
  and notes which entity is the player.
- **Keeping the head out of view.** `C_BaseAnimating::GetRenderOrigin` (`0x10094040`)
  starts with `bl_client_BodyOrigin`. For that player in first person, it returns a point
  6 units behind where the player stands, along the way the model faces. The bones are
  built from it (`SetupBones` calls `AngleMatrix(GetRenderAngles(), GetRenderOrigin())`),
  so the camera at the eyes is in front of the face. The held weapon and the shadow
  follow the model.
- **Other cameras.** While the view is not at the player's eyes (a scripted camera,
  judged from the view setup's origin noted in `bl_client_HorPlus`), the model is put
  10000 units below, out of sight, as the game left it undrawn there.
- The `input` pointer (`0x1027BA58`) is pushed by the replacement for the native to read.

Not verified in game. Things to look at: whether the neck or head shows at the bottom
of the view when looking down, the body's arms beside the first-person hands, scripted
scenes and the melee camera.

Verified: client re-translates (107 s), the runtime builds, the game links, and
`runtime_unit` passes 85 of 85.

## 2026-10-28: Field of View fixed; first-person body placed under the camera

**Field of View.** The slider did nothing, and neither did idle breathing: both looked
for the player's view at exactly 90 degrees. This game's own is 75 (`default_fov`'s
default, client `0x102CCDA8`), so the old `BL_FOV` never worked either. The player's view
is now the one at 75. The slider runs from 65 to 110 (default 75), still a tick every
5 degrees.

**First-person body.** In the author's test, the back of the head and a shoulder showed
while moving, and looking down showed through the body. Two changes:
- The model is now placed under the camera, not at the player's interpolated origin,
  which trails the camera by a step while moving. It is set back along the view's yaw,
  not the model's.
- It is set back 10 units looking level, rising to 20 looking straight down. The camera
  then looks at the chest and legs from in front, not from inside the shoulders.
- A scripted camera is now judged within 64 units of the player, not 24, so a running
  player is not mistaken for one.

Verified: the runtime builds, the game links, and `runtime_unit` passes 85 of 85.
Not verified in game.

## 2026-10-28: Body's head hidden in first person; idle breathing always on

**Idle breathing** is no longer a setting: the author did not want a box for it. The
Gameplay tab's "Idle breathing" box and its `IdleBreathing` value are gone. The breathing
always runs on the player's own view. The Field of View slider moves up to where the box
was.

**Head hidden.** Set back 10 units, the body still leaned its head, teeth showing, into
the view when running. In `C_BaseAnimating::SetupBones`, right after
`BuildTransformations` (vtable +0x1ec) has filled the entity's bone-to-world matrices,
`0x10091C64` now calls `bl_client_BodyBones`. Registers there: esi is the entity, ebx its
studio header. The matrices are at entity +0x6e8, 0x30 bytes each.

For the first-person body, it shrinks the head bone, and every bone under it, to the
point where the head meets the neck. That covers the jaw, teeth, eyes and hair. Nothing
of the head is drawn however far an animation leans.

- **Finding the head bone.** It is the first whose name has "head" in it (not a "nub"),
  found once per model and logged as `[body]`.
- **Studio header layout:** +0xf0 is the bone count, +0xf4 where the bones are. Each bone
  is 0xa0 bytes: +0 its name's offset, +4 its parent.
- **Only when placed under the camera.** It applies only while `bl_client_BodyOrigin`
  last placed the body under the camera, so the melee camera and other views still show
  the whole head.
- **Side effect:** the player's own shadow is headless in first person.

Verified: the client re-translates (109 s), the runtime builds, the game links, and
`runtime_unit` passes 85 of 85. Not verified in game; look for the `[body]` line.

## 2026-10-28: Light through windows, and motion blur

Both are in `runtime/d3d9/metal_render.m`.

**Light through windows.** This is part of Volumetric Light (`fog_windows`,
`windows_note_map`).
- **Which faces count.** When a map opens, its window faces are listed: upright faces whose
  material names a window ("wndw", "window") or glass, at least 8 units across. Each must
  have a ceiling within 400 units over the room it faces, so a street's shop fronts are
  left out.
- **The beams.** Each frame the 8 nearest within 1500 units light the haze in a beam the
  window's shape. Each beam slants into the room and down, and fades over 260 units.
  - Its colour is a cool night light, tinted by the material's mean colour and brighter
    for a brighter material.
  - In the haze shader each step is taken back along the beam to the window's plane. It
    is lit where it lands inside the window, softened over 3 units at the edges.
  - The beams end where the view ray meets a surface, so they stop at floors and walls.
    Things in the room do not shadow them.
- `BL_FOG_WINDOWS` scales them (default 1, 0 none).
- The log line `volumetric light: N windows into rooms in <map>` gives the count at load.

**Motion blur.** `BL_MBLUR`, the Enhanced tab's "Motion Blur" under Camera, default on
(`mblur_run`).
- **What blurs.** It reads the temporal scaler's motion vectors, so it needs MetalFX or
  FSR 4. Each pixel's motion is split into the view's part and its own:
  - The view's part is the depth taken back through the last frame's camera, as
    `taa_motion` does.
  - Its own part is the rest: the characters' drawn motion.
  - A pixel's own motion blurs in full. The view's blurs only once it passes 1.5% of the
    picture's height, fully by 5%, so walking and looking round stay sharp and only quick
    turns blur.
- **The shutter.** Both are scaled to a shutter open 1/120 s at any frame rate, and kept
  under 3% of the height.
- **The filter.** As the published reconstruction filter does it:
  - The blur per pixel, then the largest over 16-pixel tiles and their neighbours, so a
    moving arm smears over the still wall beside it.
  - Then 12 taps along that motion. A tap counts where its own blur reaches the pixel when
    it lies in front, and the pixel's blur when it lies behind.
- It runs after the depth of field, before the scaler, view model and HUD.
- The options box is in `bl_vgui.c`, Camera column, seventh, and its hint in `bl_options.c`.
- Verified: both shaders compile offline, and the build links. Not yet seen on screen.
- **Black flickers with motion blur (user's run).**
  - The likely cause was single pixels that are not a number (from earlier effects).
    Alone they are invisible; the blur's taps smeared them into black streaks.
  - The motion blur and the depth of field now skip any tap whose colour is not finite.
  - A pixel whose motion is not finite gets none.
  - A pixel that is itself broken is left as it is.
- **The hint.** The temporal scaler always runs (MetalFX's temporal scaler at native
  resolution with no upscaler), so the hint no longer says the blur needs an upscaler.
- Verified: shaders compile, build links. The flicker fix is not yet seen on screen.

## 2026-10-28 — Whole-picture black flicker: the haze's settings 8 bytes off

**What it was.** The world view went fully black for one frame at a time while moving
(the HUD stayed), with motion blur off too.
- Found with headless runs in `sm_diner_1`, turning and walking through `BL_KEYS`, and a
  new `BL_DARK_LOG=1`: each frame's picture is shrunk to 64 x 36 and read back, and one
  under a third of the last one's brightness is logged (the first ten written to
  `BL_DUMP_DIR/dark_<n>.png`). About one frame in a hundred went black.
- Every effect off: none. Volumetric Light on alone (window beams off too): still black.
- On the black frames every pixel of the haze was NaN, while every input (lights,
  settings) was a number.
- **The cause.** The haze's settings (`struct fx_params`) had 18 floats (72 bytes) before
  the shadowed beams' `sidx`. The shader's `float4 sidx` starts on 16 bytes (80). So:
  - The shader read the shadowed beams' lights, slices and rotation 8 bytes off.
  - It read the window count from past the end of the data, which held whatever the
    upload space had there. On some frames that was a large number, and the beams' loop
    ran over junk until the haze was NaN everywhere, so `col * f.w + f.rgb` made the world
    black.
- **The fix.** `fx_params` gains `align[2]` (and the shader's `FP` a matching `float2
  align`), and a `_Static_assert` checks `sidx` starts on 16 bytes. The shadowed beams
  now read their real settings for the first time, so they may look different.
- Also new: with `BL_GPU_STATS=2`, a frame over 100 ms on the GPU logs its slowest passes
  at once.
- An earlier black frame in a headless run was the frame dump itself: each saved frame
  made a new 64 MB copy of the shadow atlas, and the GPU ran out of time
  (`MTL4CommandQueueErrorDomain error 1`). Not a game fault.

## 2026-10-28 — A damp sheen on dry streets; wet ground smoother

**Why.** Outside the streets looked flat. On dry ground the reflections had nothing to
show: asphalt, concrete and pavements have no gloss of their own. The rain section's wet
look was there on the maps that rain, but its rough ground blurred the lamps away.
- **Damp on every map.** `wet_on` is now the Rain Effects box alone. On a map that rains
  the hard ground under the open sky is wet as before. Elsewhere it is damp:
  `WET_DAMP` (0.35) of the wet, with no puddles. What the height map finds under a roof
  stays dry, so rooms are unchanged.
- **Smoother.** Wet and damp hard ground reflects at 0.3 of its roughness (0.5 before);
  walls and other wet surfaces keep 0.5. Its reflectance head on rises from 0.03 to 0.05,
  and at a grazing angle from 0.48 to 0.55, so lamps, neon and lit windows streak along
  the street.
- The Rain Effects hint now says the streets keep a faint damp sheen on dry nights.
- Verified: both shaders compile offline, the build links. Not yet seen on screen (the
  author checks it in a window).
- Seen in passing: `+map sm_hub_2` straight from the command line crashed in
  `bl_hud_Ammo` (`gothic_field`), the HUD's ammo field. Not looked into.

## 2026-10-28: Gothic HUD crash on a straight-to-map start

`+map sm_hub_2` from the command line crashed at about frame 230 with a segmentation
fault in `gothic_field`, called from `bl_hud_Ammo`. The fault address was guest
0x103EEF48, the ammo fade's address in the original client DLL.
- **Cause.** `bl_hud.c` read three client globals (the player 0x104A0D50, the HUD's
  sprites 0x104CFE38 and the ammo fade 0x103EEF48) at their original DLL addresses. In
  the port those addresses are not the globals: they fall in the guest heap's window, so
  the reads saw whatever was there, or faulted where nothing was mapped yet. That is also
  why the player pointer "held garbage around level loads".
- **Fix.** `modules/client/instruction_replacements.manual.sci` adds three small procedures
  (`client_HudPlayer`, `client_HudSprites`, `client_HudAmmoFade`) that return the globals'
  real addresses, as `GameUI_OptionsVtable` does for the options screen. `bl_hud.c` asks
  for them once and reads through them. `bl_hud_Ammo` now also keeps eax, ecx and edx
  around its guest calls.
- Rebuilt: client (SRW, 108 s), runtime and boot.
- Verified: one headless run, `BL_AUDIO=0 BL_MAX_FRAMES=382 ./boot "<game dir>" "-game
  Unofficial_Patch -window +map sm_hub_2"`, reaches 382 frames with no crash. The HUD's
  look is not yet checked on screen.

## 2026-10-28: Lamp glints on wet ground; puddles in the road's cracks; two bugs that kept the streets dry

The author saw no change on `sm_hub_1`'s streets after the rain work. A wet-mask debug view
(since removed) found two bugs behind it, both older than today's changes.
- **Streets classed as trees.** `material_wet`'s soft words include "tree", and every
  "street" texture has "tree" in it (`materials/ground/streetb`, `streetc`, `streetdsan`).
  So the roads were soft and stayed dry, along with any draw using them. Only the
  pavements (`concrete/`) got wet. A "tree" right after an "s" no longer counts.
- **The effects' camera was the 3D sky's.** `note_projection` takes the first world-view
  draw after a depth clear. On the hub that is the map's 3D sky (its small copy of the
  city near z 5000), drawn first with its own camera and no clear after it. So
  `view_rows`, and with them the map's lights (`view_lights`), sat round the sky's camera
  at (-1331, 66, 4978) instead of the player's at (-1446, 696, -16). The TAA's camera
  list showed both. Every effect that uses the map's lights or world positions was off
  on such maps: the haze's lights, the characters' lights and shine, the bumps' shine
  and the rain's cover. Now `taa_frame_end` remembers where most of the frame's draws had
  the camera (matrices within 64 units counted together). A draw whose camera is more
  than 512 units from that one no longer sets the projection, which also rules out a
  prop drawn first in its own space. A camera cut loses the effects' camera for one frame.
- **Glints.** `wet_main` now also takes the frame's map lights and adds each lamp's bulb as
  seen in the wet ground: GGX on the wet facing, roughness eased from dry to wet by how wet
  the pixel is (never below 0.1), and water's Fresnel (0.02 head on). A street lamp is a
  spot pointing down, and its light ends under 400 units away, so neither the cone nor
  that radius limits the glint, only the fall-off with distance. That way a lamp up the
  street, or out of the picture, still streaks on the road in front.
  - The map compiler's intensities match the game's light to within a factor of about 2,
    measured on the hub street (the lit colour over the texture's, against the lights'
    sum), so the glint is used at its own strength.
  - It goes in a new half-resolution texture (`wet_glints`). `post_apply` adds whichever
    is brighter, the reflection or the glint, so a lamp in the reflection is not counted
    twice.
- **Puddles in the cracks.** The street textures have normal maps but no height maps.
  Instead, on hard ground, `ps_surface` compares each texel's brightness with the
  texture's local mean (a 16x16 mip level). Texels well darker than it (cracks, seams and
  potholes) give a crack depth from 0 to 1, which rides in the facing's fourth channel:
  roughness in 16 steps, the crack depth in 16 steps below it, the material's rain class
  3 apart as before (`surf_class`, `surf_rough`, `surf_dip`). `wet_main` fills the deeper
  cracks with water on flat open ground where a second noise lets them. These are added
  to the existing large noise puddles. The first version flooded nearly the whole road on
  `sm_hub_2`, so it now needs a texel 30 to 53% darker than its surroundings.
- **Patchy wetness.** The ground's wetness now varies between 0.6 and 1 over a slow noise.
- Verified headless, loading the author's autosave on `sm_hub_1` outside the diner. With the
  camera fixed, the light list is the street lamps (spots of about 1e5 pointing down) and
  not the sky's 16 to 32 unit lights. The road is wet, and frame 600 shows a glossy
  pavement, a lamp's streak at the pole's foot and the road reflecting. `ssr_source` and
  `wet_source` compile offline with no warnings. Not yet seen by the author in a window.

## 2026-10-28: Chord material maps for the Santa Monica streets (sm_hub_1)

Step 1 of the surface overhaul. Two material estimators were tried on the road texture
(`ground/streete`):
- Marigold's appearance model (prs-eth/marigold-iid-appearance-v1-1) read the dark asphalt
  as a white surface in shadow and called it half metal. It was trained on photos of
  rooms, not flat textures, so it was dropped.
- Ubisoft La Forge's Chord kept the texture's colours, gave no metal and found the cracks.
  On brick, painted metal and wood it found mortar, door panels and planks.

**What was made.** sm_hub_1's textures were exported (`tex_extract.py --map sm_hub_1`, 507).
`tools/tex_chord.py` (new) made Chord maps for its wall, floor, ground, wood, metal, tile
and asphalt textures: 259 of them, about 10 s each on the GPU, in batches under 10
minutes. Each texture's `_n.png` and `_r.png` are replaced where the renderer already
found one (so the height maps beside them stay paired), or written beside the author's
`-replace` picture, or in sm_hub_1. Copies of the same name in other map folders are
removed.
- **Pictures read.** The author's `-replace` pictures are read where they exist: the roads,
  pavements and diner.
- **Bumps.** Chord's bumps follow PBRify's convention (green down). They get the depth the
  right way round; PBRify had brick mortar standing out. They are about a third as
  steep, so the tool makes them 2.5 times steeper.
- **Metalness.** Each texture's average metalness goes in
  `build/textures/maps/chord_metal.txt`. `material_metal` (metal_render.m) uses it for the
  metal folder in place of the blanket 0.8. Painted metal now reads as paint: the 28 metal
  textures average 0.03, and the black rails and cast iron are about 0.37. Outside the
  metal folder Chord's metal is ignored, as it finds a little in plaster.
- **Not used:** Chord's base colour (shading taken out). The game's own texture is still
  drawn.

**Setup.** Chord's code and model are the player's own downloads under `build/matai`
(research-only licence; never committed). The code needs "cuda" changed to "mps". The
model is gated on Hugging Face; it was taken from a public copy of the same file
(camenduru/ubisoft-laforge-chord) after the author's account was granted access.
- Verified: the runtime builds, links, and runtime_unit passes 85 of 85.
- Not verified in game. The author checks the Santa Monica streets in a window run.

## 2026-10-28: Streets wet only after rain has fallen

**Why.** The author saw the hub streets shining like glass on a dry night. Two things did it:
the damp sheen on maps without rain, and Santa Monica's hub counting as a rain map
(its entities hold a rain emitter, but rain falls there only part of the time).
- **No damp sheen.** `WET_DAMP` is gone; `wet_on` is the Rain Effects box and a map that
  rains. The options hint no longer mentions a sheen on dry nights.
- **Wet once rain has fallen.** `wet_soak` (0..1) rises with a time constant of 6 s while
  the rain's particle sheet is drawn and falls with one of 120 s after. A map opened
  with rain falling in its first three seconds starts wet. Below 0.01, `wet_run` does
  nothing. Puddles fade in from half soaked to fully soaked (they needed full wet before).
- **Lamp haze on the bulb.** The author saw the haze start beside some lamps' globes. The
  map's lights sit off the bulb: the pier-style lamps' (`pierlightb.mdl`) 10 units out
  along the arm, others' 21. Each bulb has a glow sprite (`env_sprite`, `glowa.vmt`)
  at its centre. `bl_bsp.c` (`snap_to_glows`) now moves a light onto its nearest glow
  sprite when that sprite is within 24 units. That covers 170 of sm_hub_1's 667 lights.
  The baked lightmaps are untouched; the haze, glints and character lights follow.
- Verified headless on the autosave (sm_hub_1, frame 600): the street is dry and matte
  again, as before the wet work. The log reports 170 lights moved. The rain case and the
  haze at a lamp were not checked on screen (the author checks in a window).

**Roads kept rough.** The author does not want smooth roads. Chord had made `ohstreeta`
nearly glassy (roughness 0.10), and others smoother along worn tracks. `tex_chord.py` now
squeezes the ground's roughness into 0.75 to 1 (`--ground-rough`): roads, pavements,
kerbs, the ground and asphalt folders. The worn tracks still show a little, and the rain
effects still wet the ground when it rains. The 18 such sm_hub_1 maps were remade, and
the other 24 textures in `roads` were given Chord maps the same way (283 in all). Not
verified in game.

## 2026-10-28: Depth for the roads (height maps and parallax looking down the street)

The author wants roads with real depth, not a flat surface. The renderer's parallax
(`ps_pom`) already gives surfaces with a height map depth: cracks and potholes sink, and
raised parts hide what is behind them. The roads had no height maps, and the parallax
faded out when the view was below about 14 degrees off the surface. That is how a road
is seen down a street.
- **Height maps.** `tex_chord.py` now makes `<name>_h.png` for the ground (roads,
  pavements, kerbs, the ground and asphalt folders) from its Chord bumps:
  - `height_from_normals` integrates the slopes over the texture as a tile
    (Frankot-Chellappa, FFT).
  - Swells wider than about a sixth of the texture are taken out, so cracks, potholes
    and grit make the relief, not tile-wide hills.
  - The sign was checked on brick: the white mortar comes out low.
  - `--heights` makes them alone, without the model. All 42 ground textures with Chord
    maps have one. sidewalka's older PBRify height map was replaced.
- **Parallax along the ground.**
  - `d3d_ps_params` gains `graze` (with padding to keep the MSL struct's 16-byte size), 1
    for the ground's draws with a height map (`material_wet` 2).
  - In `ps_pom` the ground's parallax fades out only below about 4 degrees, not 14. Its
    offset may run longer before being capped (0.1 of the view's angle, not 0.25), and it
    takes up to 48 steps edge on, not 24.
  - It is 1.5 times deeper than walls' (`BL_POM_GROUND`).
- Verified: runtime builds and links, runtime_unit 85 of 85, and shader_test compiles
  7184 shader variants with none failed (it does not cover the surface variant).
- Not verified in game.

**Road depth fixed after the first look.** The author's screenshot showed the road as
spiky, stretched ridges with stepped layers, several times deeper than a pothole. There
were three causes:
- **Too deep.** Depth was a share of the texture's size, and road textures cover so much
  ground that 1.5 times the walls' share was about knee-deep. The ground's depth is now
  capped in world units (`pom_max`, `BL_POM_GROUND`, default 2 inches). `BL_POM_GROUND`
  is no longer a multiplier.
- **Too far edge on.** Parallax smears at shallow angles. The ground now fades out below
  about 7 degrees (it was 4; walls stay at 14). Its offset is capped at 0.2 of the
  view's angle (walls 0.25), and it takes up to 32 steps.
- **Spiky grit.** The height maps are now blurred by 2 pixels (`height_from_normals`),
  so fine grit no longer stands up in spikes. All 42 were remade.

Builds, links, runtime_unit 85 of 85. Not verified in game.

## 2026-10-28: Posters no longer flicker

The author saw the posters on the Asylum's outside wall flicker in and out. Posters and
other decals are see-through lightmapped draws, so since the shore fix they also got the
second pass that writes their depth (`overlay_depth`, dithered). Where two posters overlap,
the later one's depth test hit the earlier one's depth. Since the dither pattern changes
every frame, it passed on some frames and failed on others. Decals are drawn with a depth
bias (D3DRS_DEPTHBIAS / SLOPESCALEDEPTHBIAS) and the shore's sand is not, so a draw with a
depth bias now skips that pass (`metal_render.m`). The wall under them has written its
depth already. Verified: the runtime builds, boot links, and runtime_unit passes 85/85.
Not verified: in the game (handed to the author).

## 2026-10-28: Night mist outdoors

**Why.** The author asked for a heavier night atmosphere outdoors: fog that hides the
distance and glows round the lamps.
- **Night Mist** is a new box in the Enhanced tab's Lighting column (`BL_MIST`, registry
  `NightMist`, default on), with a hint in the options screen.
- It works inside the haze's trace (`fog_at`), so it runs with or without Volumetric Light.
  At each of the 16 steps, `mist_at` gives the density:
  - It is `BL_MIST_DENSITY` (0.002 a unit) at the ground (the camera's height less 64),
    thinning over `BL_MIST_HEIGHT` (300) units upwards.
  - Two octaves of 3D value noise about 650 units across break it into banks and gaps,
    drifting on a slow wind.
  - It is none under a roof: the rain's height map (`wet_height`) decides. With no height
    map there is no mist, so rooms stay clear.
- The mist hides what lies behind it in a dim amber-grey (0.17, 0.13, 0.085), the
  warm glow of a city's sodium lamps in smog. The first try was a cool blue-grey
  (0.12, 0.13, 0.15); the author found it too cool. The lamps
  and windows light it `MIST_LAMPS` (0.5) times its density over the haze's own, and their
  haze dims with the mist between them and the camera.
- Verified headless on the autosave (sm_hub_1):
  - The far end of the street fades into grey mist.
  - The lamp at the corner throws a clear cone of light.
  - The street near the camera stays clear.
  - The shader compiles offline and the build links.
  - The drift (in motion) and the frame-time cost were not checked. The author checks in a
    window.
- **Toned down after the author's first look.** Near the lamps the mist washed everything
  out to a bright cream, and the people glowed white. Changes:
  - The lamps' extra light in the mist is now capped at four times the haze's own
    density, at `MIST_LAMPS` 0.35 (it was 0.5 with no cap, up to about 9 times).
  - The mist's colour is darker: (0.085, 0.065, 0.045).
  - Its density is now 0.0015 a unit.
  - Checked headless on the autosave: the far street fades to dark amber, the corner
    lamp's cone is soft, and nothing is washed out.
- **The mist no longer touches the lamps.** The author had not asked for the lamps' haze to
  change. The extra lamp light in the mist (`MIST_LAMPS`) and the mist's dimming of the
  haze are both gone. The lamps' and windows' haze is exactly what it was before the
  mist. The mist only covers the view with its own colour (one pass over the 16 steps
  for how much gets through). The shader compiles offline and the build links.
- **Subtler.** The author wants a subtle night fog. Its density is down to 0.0008 a unit,
  so about half the view gets through 1000 units on the ground.
- **Fizzle round the lamps; too faint.** At 0.0008 the author saw nothing, and there was
  speckle round the lamp heads. Cause: the height map holds the lamps' heads and arms, so
  the air just under them counted as under a roof and had no mist. The jittered steps
  then flickered between mist and none.
  - `mist_at` now counts a point as covered only where at least four of five height-map
    reads 24 units apart are above it: roofs and awnings, not a lamp head or a wire.
  - Density is now 0.0012 and the colour a little lighter (0.12, 0.095, 0.065).
  - Checked headless (crop of the corner lamp): the cone is clean and the street behind
    it fades softly.
- Flicker on far lamps' haze: a light without shadow views was lit only on the ray's 16
  steps, about 125 units apart over a long street, so a far lamp's stretch of air was hit
  by one step on some frames and by none on others. Every light now takes steps of its
  own over its stretch: 24 with shadow views, as before, and 12 without.
- The mist still did not show, because its colour was about as bright as the dark
  street behind it. It is now lighter (0.18, 0.145, 0.1) and denser (0.0018 a unit). It
  starts 150 units out, at full strength from 600, so what is near stays clear and the
  distance fades. The options hint no longer says it glows round the lamps.
- Checked headless (frames 600 and 660 on the autosave): the street's far end fades into
  a warm haze, and the near street is clear. The flicker can only be judged in motion and
  was not checked.
- A little flicker remained. Windows' beams were still lit only on the ray's 16 steps,
  so a far window's short beam flickered the same way the lamps had. Each window now
  takes 12 steps over the stretch of the ray in front of it, out to where its beam has
  faded to a fiftieth. Lights without shadow views now take 16 steps instead of 12.
  Checked headless (frame 600): overall brightness is within 1% of the frame before the
  change, and the look is unchanged. Motion was not checked.

## 2026-10-28: Santa Monica streets measured (load, hitches, PBR maps)

Headless runs one at a time (M4 Pro, 1920x1080, `BL_HITCH=34 BL_HITCH_STACKS=60
BL_GPU_STATS=1`), walking with `BL_KEYS` (W held 1700 frames, 400-pixel turns, a 360-degree
spin). `+map sm_hub_1` starts in the scripted alley dialogue, so the walk was measured on
`sm_hub_2` (the same streets).
- **Steady play:** at the game's cap (15.9 ms a frame, about 63 fps) the whole walk. GPU
  7.0 to 9.7 ms a frame. Three slow frames in 1700: 45, 51 and 106 ms, each on the frame
  of a sudden 400-pixel turn (new props and textures seen for the first time).
- **The 106 ms turn** (frame 1301, 304 draws): the game's own code and x87 helpers, prop
  remodels, `bl_hires_texture` hashing the texture again with SHA-1 on the game thread
  (the prefetch already hashed it on another thread) and appending to
  `logs/not_upscaled.txt` (fopen and fclose per texture), the character normal map search,
  a texture upload compressed by the driver, and a residency set commit.
- **PBR maps:** 0.0 to 0.3 ms a frame on the game thread (loaded ahead). They are PNGs
  decoded, high-pass filtered and mipmapped on the CPU at each load, into uncompressed
  RGBA8 (normal and roughness) and R8 (height): 1269 maps, about 1.5 GB of GPU memory if
  all were loaded, about 0.45 GB as BC7/BC4. `build/textures/maps` is 2.3 GB, but the game
  reads only the `_n`, `_r` and `_h` maps (558 MB); the other 1.7 GB is colour sources
  and `-replace.png` pictures for the tools.
- **Load:** program start to the first world frame 7.7 s on sm_hub_2, 11.8 s on sm_hub_1.
  The first world frames waited 4.0 s for shaders on sm_hub_1 (the first run after
  today's renderer changes: macOS's shader cache was cold) and 0.45 s on sm_hub_2 a run
  later. The loading screen's 1.05 s frame is the game's file searches (`bl_fs_FindMatch`).

## 2026-10-28: PBRify maps baked for the GPU; no log file writes in draws

**PBRify maps stored ready for the GPU.** The surfaces' maps were PNGs that each load
decoded, high-pass filtered and mipmapped on the CPU into uncompressed RGBA8 (normal and
roughness) or R8 (height).
- `tools/tex_bake_maps.sh` (builds `tools/tex_bake_maps.m`) writes beside every
  `<name>_n.png` a `<name>_n.tex` (BC7, roughness in alpha) and beside every
  `<name>_h.png` a `<name>_h.tex` (R8), all mipmaps included. File: "BLPM", pixel format
  (98 BC7, 61 R8), width, height, mipmap count, then the mipmaps. Only maps whose PNGs
  are newer than their .tex are baked again (`--force` for all, `--only <png>` for one).
  **Run it after making or changing maps.**
- The work is the renderer's own code, moved out of `tex_detail.m` into
  `runtime/d3d9/map_levels.{h,m}`, which the tool and the game share. The characters'
  normal maps still use it at load. BC7 comes from `tools/bc7_encode.c` (as for the
  upscaled textures).
- The game now loads the PBRify maps only from the .tex files (`bl_load_normal_map`,
  `bl_load_height_map`): a map without one is left out and named once in the log
  (`[pbr] ...: not baked`). The renderer still finds the maps by their PNGs.
- All 1270 maps (1186 normal, 84 height) bake in 13 s: 328 MB of BC7 and 237 MB of R8.
  The normal maps take a quarter of the GPU memory they did. Loading one is a file read.
- Quality, `roads/ground/NewTex/streetb_n` (2048x2048) against the uncompressed map:
  mean difference 0.3 of 255 per channel (99th percentile 2), normals 0.26 degrees off
  on average (99th percentile 1.0). Side by side they look the same.
- Heights stay R8 (the parallax would show block steps); as files they are larger than
  their PNGs (237 against 63 MB).

**Not upscaled list.** `tex_hires.m` wrote `logs/not_upscaled.txt` (fopen, append, fclose)
in the draw that first met each texture without an upscale. That now happens on a queue
of its own.

Measured as before (sm_hub_2, headless, the same walk): no `[pbr]` misses, no crash; GPU
7.36 ms a frame against 7.45 (within run-to-run noise); the turn hitches are about the
same (102 ms against 106 on the big turn). Those are the game's own code: re-hashing the
textures on the game thread (`bl_hires_texture`) would need the renderer to pass on the
prefetch's hash, which is in `metal_render.m`, so it is left. Not yet seen in a window.

## 2026-10-28: First sight of a texture: the prefetch's work reused

When a texture first came into view, the game thread hashed it again for its upscale
(`bl_hires_texture`) and matched it again against the character normal maps
(`bl_detail_normal`), although the prefetch had done both on another thread when the game
filled it.
- Textures count the game's changes to their top level (`fills`, `d3d9_objects.h`, in
  `d3d_image_changed`). The prefetches keep their hash and match by the texture's serial
  and that count (`tex_hires.m`, `tex_detail.m`); the first draw uses them only when the
  count is still the same, so a level the game changed since is worked out again.
- `BL_HITCH` lines now also give the time copying the game's textures to the GPU
  (`uploads`): at most 1.1 ms on the walk's turns, 3.5 ms on the first world frame, so
  they are left as they are.
- Same walk as before (sm_hub_2, headless). Upscale lookups on the turns' frames 2.5 to
  0.7 ms, character maps 3.5 to 0.1 ms (first world frame: 10.5 to 1.6 and 11.7 to 0.1).
  The turns: 48 to 37, 102 to 97, 44 to 36.5 and 48.5 to 39 ms. The same 14 character maps
  found. What is left on those frames is the game's own code.
- Seen in passing: on the spin, frame 1606 spent 23 ms in present. Not looked into.
- Not yet seen in a window.

## 2026-10-28: The spin's 23 ms present is inside MetalFX (left as it is)

Frame 1606 of the sm_hub_2 walk (the first quick turn with characters coming into view)
spends 20 to 25 ms in present, once a session. `BL_HITCH_STACKS` puts it in `commit`:
Metal runs the MetalFX scaler's machine learning work there (`MTL4MachineLearningCommandEncoder`,
MPSGraph), which waits on a Neural Engine request that frame. Tried, each in one headless
run, and all taken out again since none moved it:
- The characters' motion pipelines (`motion_run`) built on another thread: no change.
  With the motion pass switched off altogether the stall is still there, so it is not ours.
- `requiresSynchronousInitialization` on the scaler's descriptor: no change.
- Running the scaler two or three times when it is made, on cleared textures with the
  picture moving (and its depth changing): the stall only moved to the next frame with
  characters (1609).
A walk without the spin has no such frame. FSR 4 (the Upscaler setting) does not go
through MetalFX and would not have it; not measured.

## 2026-10-29: Traced lighting, step 1 (AMD FidelityFX Brixelizer and Brixelizer GI)

A new option, "Traced Lighting" (Enhanced tab, Lighting column, off by default;
`BL_TRACED`), lights the map's lightmapped surfaces again each frame instead of using the
baked lightmaps. AMD's Brixelizer and Brixelizer GI (FidelityFX SDK 1.1.4, MIT, in
`third_party/ffx` with its LICENSE) do the tracing: software ray tracing through a sparse
distance field, no ray-tracing hardware.
- `tools/ffx_shaders.py`: the SDK's 50 GLSL compute passes go to Metal source through
  glslang and spirv-cross, with argument buffers. The renderer's own pass,
  `runtime/d3d9/bx_direct.glsl`, is built the same way so it can use AMD's traversal code.
  The output is `build/runtime/ffx/ffx_shaders_gen.h`, compiled when the game starts.
- `runtime/d3d9/ffx_metal.mm`: a Metal 4 backend for the SDK, which the SDK has none of.
  Its command list is the renderer's compute pass (BLCompute). `ffxm_dispatch` runs own
  passes, with bindings looked up by name.
- `runtime/d3d9/bx_gi.mm`, run from `post_run` (`traced_run`) after the motion vectors:
  - The object shadows' casters (map faces, displacements, props) are cut into 256-unit
    cells. Each cell becomes a static instance in 7 cascades round the camera, from
    8-unit voxels, each cascade twice the last.
  - GI at half size bounces light from last frame's lit picture, plus the sky light
    (light_environment's ambient, the new `bl_bsp_sky`) where rays leave the map.
  - The lamps (`char_lights`, up to 64) are drawn at half size with one shadow ray each
    through the field, towards a random point on a 6-unit ball round the lamp. They fall
    off as `lm_bake.m` computes it.
  - Compose step: on surfaces drawn with albedo alpha 0.8 (lightmapped), the colour is
    albedo × (k × lamps^(1/2.2) + GI). k is set from GPU sums read back three frames
    later, so those surfaces are as bright overall as the game's lightmaps. Characters
    and props keep the game's own light.
- While the option is on, the G-buffer's surface colour and facing are drawn (`albedo`,
  `surface`, with `info`).
- Build: clang++ for the SDK's host code and the .mm files (`build_runtime.sh`), and
  `-lc++` in `link_boot.sh` and `build_tests.sh`.

Verified: every pass and the new kernels compile on the M4 Pro, and the runtime and boot
build and link. The first build lit nothing: it took the depth's alpha for a near limit, but
beta is negative (depth 1.00002 - 8 / w), so every pixel counted as sky. Fixed. The log now
gives counters every 300 frames.

One headless run (sm_hub_1, `BL_TRACED=1`, 1500 frames):
- 518400 half-size pixels, about 97000 lightmapped ones sampled.
- About 461000 lamp shadow rays a frame, 6% of them blocked.
- 17 lamps, most with a 256-unit radius. The brightness match settled at 1.03.
- Brixelizer scratch is 423 MB.
- The dumped frame (1400) is the alley dialogue, so it shows nothing of the street.

Not yet seen in a window, and no timings.
Not in step 1: reflections (the SDK's specular is computed but switched off with roughness
1), the sun, lights with a style, and maps other than sm_hub_1 (it is not limited to that
map, but nothing else was looked at).

## 2026-10-29: Frame generation, and the effects back on maps with a 3D sky

**Frame generation** ("Frame Generation" on the Video tab, on by default; `BL_FRAMEGEN`). The game stays capped at 60 (its doors, physics and scripts expect it);
MetalFX's frame interpolator (`MTL4FXFrameInterpolator`) makes a picture between each two,
so a 120 Hz screen shows 120 a second.
- Inputs: the TAA's render-size depth and motion (`taa_z`, `taa_mv`), and the world view as
  the temporal scaler (or FSR 4) left it, copied in `world_up` before the view model and
  HUD (`fg_note`). The whole frame goes in as the UI texture with the world under it
  (`uiTextureComposited`), so the HUD, compass and crosshair stay put on the in-between
  picture rather than being moved with the world.
- Shown in present: the in-between picture first, then the game's, each held half a frame
  (`present_held`; `next_frame` now presents up to two drawables, each after the one before
  has been up for its hold). It costs half a frame of delay (about 8 ms).
- Only with a world view this frame and the last, no camera cut, and a screen whose
  refresh is a whole multiple of twice the cap (120 or 240 Hz at the 60 cap); otherwise
  the frame is shown alone as before. Headless, with `BL_DUMP_DIR`, it runs too and
  `BL_DUMP_FRAME` also writes `frame_<n>_between.png`.
- Cost on the sm_hub_2 walk (1920x1080, M4 Pro): 2.5 to 3 ms of GPU a frame.

**The effects were off on sm_hub_2.** `taa_frame_end` took the frame's camera as the one
most draws had. On this street the map's 3D sky (its small copy of the city, drawn first,
no depth clear after it) had 44 to 69 draws against the street's 12 to 52, so the sky's
camera won, `note_projection` then turned every world draw away, and `post_run` never
ran: no TAA, ambient occlusion, reflections or any other effect, most of the walk (TAA on
46 of 2700 frames, only while spinning). Now `taa_world_cam` picks, of the cameras with at
least 8 draws or a quarter of them, the one drawn with last (the sky is drawn first);
`taa_motion` uses the same camera for the motion vectors, which also took the sky's.
TAA now runs on every frame of the walk after loading.
- So the earlier Santa Monica measurements (7 to 9.7 ms of GPU a frame) were without the
  effects. With them, the walk takes 16 to 17.5 ms of GPU a frame (19 ms with frame
  generation): at the 60 cap's limit. Traced Lighting (on in this registry) is 6.7 ms of
  it (`traced_run` 3.2 to 3.5, `post_traces` 3.2 to 3.4).
- Not yet seen in a window.

## 2026-10-29: Options menu text a little bigger

At the author's request (it read a little small), `bl_options.c`: setting labels 15 to 17
pixels (in the mockup's units), tabs 19 to 21, Cancel/OK 21 to 23, page buttons 19 to 21,
values 26 to 29 in rows (30 to 33 in columns), the description's title 22 to 24 and its
text 26 to 29, the page notes 24 to 27. The title stays 40. The main and pause menu's
items too (`bl_menu.c`), 30 to 33. Not yet seen in a window.

## 2026-10-29: Traced lighting keeps the game's decals and lit windows

In the author's screenshots of the Asylum's street, Traced Lighting lost the lit windows'
glow and the posters under the arches, and the facade looked flat: `bx_compose` replaced
the colour with the surfaces' base texture times the traced light, and the base texture
has none of what the game draws over or into the walls.

- New shader variant `lmcap` (`d3d9_shader.h`): every `bl_lightmap` read is also summed
  (`bl_lm_keep`) and the mean written to `[[color(4)]]`, alpha 1 (0 where none is read;
  the fixed-function stages write 0). The renderer (`metal_render.m`) gives the world's
  pass a fifth attachment, `lmcap_texture` (RGBA16F), whenever the surfaces' colour is
  drawn and Traced Lighting is on, written by the draws that write the surfaces' colour.
- `bx_compose` now scales the game's own colour by the traced lamps' light over that
  lightmap light, per channel, at most 6 times (the lightmap taken as at least 1/64), plus
  albedo times the bounce as before. The brightness match is unchanged in form.
- `shader_test` covers the new variant (lightmap with albedo 3 and lmcap). It found the
  generator's coordinate copies (`alb_coord`, `base_coord`, `pom_coords`) cut long bump
  offset coordinates at 96 characters; now 256. 7184 variants compile, none failed.
- Verified: builds and links; shader_test. Not yet seen in a window.

## 2026-10-29: Video tab holds the display settings

At the author's request (Enhanced was getting full), `bl_vgui.c`: the Video tab now has,
under Resolution, Display Mode, Upscaler, Upscaling Quality, then the Frame Generation and
HDR boxes. The upscaling drop-downs left the Visual tab and HDR the Enhanced tab's Camera
column (its other boxes moved up a row). The two boxes are still made with the Enhanced
ones (`make_boxes`, `VIDEO_BOX`), placed in Resolution's column after the drop-downs.
Not yet seen in a window.

## 2026-10-29: Metal HUD toggle

A "Metal HUD" box on the Video tab, under HDR (off by default; `BL_METAL_HUD`): Apple's
performance overlay. First tried live through the layer's `developerHUDProperties`: the box
saved, but nothing showed. A test program showed why: Metal loads `libMTLHud.dylib` only
when `MTL_HUD_ENABLED` is set as the device is made, and the layer's properties alone never
load it (nor does `dlopen` of it). So `ensure_device` now sets `MTL_HUD_ENABLED=1` before
`MTLCreateSystemDefaultDevice` when the box is on, and the box takes effect at the next
start (its description says so). `MTL_HUD_ENABLED=1` at launch still works with the box off.

## 2026-10-29: Traced lighting adds shadows only

The ratio relight above still looked worse than the game in the author's screenshot of the
Asylum: the facade washed flat, and the posters and ground-floor windows under the arcade
lost again. The lightmaps already hold the lamps' shadows and the bounced light, and the
traced lamps are only the 64 near ones, so inside the arcade (lit by lights not traced)
the traced light was near nothing and Brixelizer GI's bounce, the bare wall texture times
the bounce, was all that was left.

- The game now keeps its own light. `bx_direct.glsl` writes how bright the traced lamps'
  light is at each pixel, all of it and the part its shadow ray lets through.
  `bx_compose` darkens a lightmapped pixel (lmcap alpha 1) by the blocked lamps' share of
  the lightmap's light there: share = k x lamps / lightmap (linear, at most 1), picture x
  (1 - share x blocked fraction)^(1/2.2). Where the lamps get through, or where other
  light dominates, it stays exactly as the game drew it.
- k (the lamps' units against the lightmaps') is fitted where the lamps get through,
  weighted to where they are brightest: sum(lightmap x lamps) / sum(lamps^2). The picture
  is left alone until it is measured.
- Brixelizer GI is no longer run (its bounce doubled the lightmaps' own); the backend
  still builds its shaders, for reflections later. The sky light read (`bl_bsp_sky`) it
  needed is gone, and the surfaces' colour and motion no longer go to `bx_gi_run`.
- Verified: builds and links; the compose kernels and the lamps pass compile with Metal.
  Not yet seen in a window.

## 2026-10-29: Upscaler None no longer upscales through MetalFX

The Metal HUD showed 3600x2025 and MetalFX scaling with the game at 1920x1080 and the
Upscaler at None. The world view was drawn at 1920x1080, but MetalFX, there only for its
anti-aliasing, also brought it up to the window's Retina pixels. Tried first: the back buffer
at the screen's points (1800x1012), then at the resolution itself with None. Both made the
menu text pixelated (macOS scaled it up), which is what 2026-10-28's "Menus and HUD at the
screen's own detail" had fixed, so both were undone: the back buffer is the window's pixels again.

Now with None, MetalFX runs at the world view's own size in and out (`taa_motion` from the
TAA section's caller), and `taa_resolve` copies its picture back into the world view's texture
and stretches that to the window (`stretch_draw`, bilinear). MetalFX and FSR 4 upscaling are as
before. The HUD's resolution is the window's (where the menus are drawn); the 3D is drawn at
the resolution. Built; not yet checked on screen.

## 2026-10-29: Traced lighting no longer blows out beside lamps

The first full relight blew out near lamps (white patches on the gas station's sidewalk
and low walls, orange ones on the fence by the fire barrel) and its highlights were too
strong. Changes:

- The glowing surfaces (lights lump type 0) are no longer lights: they are area lights
  in the bake, and as points beside a wall they blew it out.
- Lights are traced from where the map compiler lit the map from, not where they were
  moved onto their lamp's glow sprite for the haze (bl_bsp.c keeps both).
- No light is taken as nearer than 16 units (a luxel).
- Per pixel, the lights' light eases to at most about twice the lightmaps' there
  (linear), and k is fitted only from pixels below that cap.
- The shine is added as linear light (it was gamma-encoded on its own, which made faint
  shine bright), easing to at most 0.6.

Verified: the runtime and boot build; the compose kernel compiles standalone. Not yet
verified: how it looks (the author's test). The hard-edged stripes on the fences are not
yet explained.

## 2026-10-29: Traced lighting is bounced light and traced AO, not a relight

The relight (the map's lamps lit again with shadow rays over the lightmaps) looked like
the old game with blotches, and the part that gives the ray-traced look was effectively
off: Brixelizer GI was fed the gamma picture and divided down, about 0.4% of the light.
Replaced outright:

- Gone: the lights list for it (bl_bsp_lights_all, the baked positions), the shadow-ray
  pass (bx_direct.glsl), and the lightmap capture (variant lmcap: two extra render
  targets on every world draw, the shader body run twice more per lightmapped draw, the
  clear shader's c4/c5).
- Brixelizer GI now gathers from last frame's picture as linear light (its own RGBA16F
  copy), so the fire, the lamps, neon and lit windows light what is round them and dim
  walls barely do. Added as surface colour (linear) × bounce × 1.5.
- New bx_ao.glsl: 4 cosine-weighted rays per half-size pixel through the distance field,
  48 units, nearer hits closing more; faded out where the field's voxels are coarser than
  a third of that. The picture is darkened by it at strength 0.7.
- shader_test runs 8 variants now (the lmcap ones gone): 7184 compiled, 0 failed. The
  compose kernel and ffx_bl_ao compile standalone. Not yet seen on screen.

## 2026-10-29: Traced lighting is now a port of Bevy Solari (Brixelizer removed)

- AMD's Brixelizer GI (third_party/ffx, bx_gi.mm, ffx_metal.mm, tools/ffx_shaders.py) is
  gone, with its build steps.
- runtime/d3d9/rt_solari.metal is a hand port to Metal of Bevy Solari 0.20's real-time
  lighting (MIT/Apache, third_party/bevy_solari): ReSTIR (temporal and spatial reuse) over
  a path from each pixel (light samples, up to three bounces) ended in Solari's
  world-space radiance cache, which updates itself with light samples and bounce rays.
  Solari's defaults, with ReSTIR on; lengths turned from metres to inches.
- The scene (rt_solari.m): one acceleration structure of the object shadows' casters (the
  map's faces and static props) plus the sky's faces; each face with its texture's
  reflectivity. The lights are the map compiler's own (style 0 points, spots, glowing
  surfaces' sample points, the sun; the sky's ambient light for rays that leave the map),
  falling off as the rebake has them. Each frame they are picked from an alias table
  weighted by their light near the camera, without those the map's visibility hides.
- The frame's surfaces are traced at half size along each side, the light filtered over
  frames and by an a-trous blur within the edges, then laid on the frame: each surface's
  colour times the light, plus its shine. The world draws now also write their own colour
  as drawn (d3d_shader_variant base, [[color(4)]]), so decals, glass, smoke and fire drawn
  over a surface are laid on again. Light-giving textures and the sky are left as drawn.
  The light's overall level is matched to the game's own over the frame.
- Verified: the runtime builds and links; shader_test 7184 compiled, 0 failed (two
  variants with the new output); all 14 Solari kernels compile at run time (1.5 s, once).
- Not verified: how it looks, and its frame rate (not run). Not yet: MetalFX's denoising
  scaler (the filter is the port's own), characters in the scene (they are lit but cast
  no traced shadows), alpha-tested cut-outs (fences block light whole), and lights with a
  style (flickering or switched lights are left out).

## 2026-10-29: Traced lighting goes through MetalFX's temporal denoised scaler

With Traced Lighting on, MetalFX's temporal denoised scaler takes the place of the
temporal scaler (and of FSR 4 when that is chosen) in `taa_setup`/`taa_resolve`. It
anti-aliases, upscales and clears the tracing's noise in one step.

- **Guides:** the traced pass's composite (`rt_composite`) now also writes the denoiser's
  guides at the world view's size: diffuse albedo (the surface colour as drawn), specular
  albedo (the split-sum F_AB with F0 0.04), world-space normal and roughness. Pixels that
  were not lit again get the frame's own colour, no shine, and a normal facing the camera.
- **Frames with no traced pass** (no scene yet): `rt_guides` clears the guides so the
  colour passes through as it is.
- **Matrices:** the game's camera is handed over as `worldToViewMatrix` (`view_rows`) and
  `viewToClipMatrix` (p00, p11, alpha, beta).
- **Filtering removed:** the port's own à-trous filter is gone. Its temporal accumulation
  now keeps 8 frames instead of 32, and the denoiser keeps the longer history.

Verified:
- The runtime builds and boot links.
- All the Solari kernels and the five-attachment composite pipeline compile at run time.
- The denoiser is created for 1280x720 to 1920x1080 on this Mac. Its input can be from 1
  to 3 times smaller than its output.

Not verified: the look and the fps in the game.

## 2026-10-29: With traced lighting, the denoiser always upscales

The author tested the denoiser at the window's own size (no upscaling, or Native), and the
whole picture flickered. With MetalFX upscaling it was steady. So while Traced Lighting
is on, the world view is drawn at Quality's size (2/3 of the window on each side) or
smaller, and the denoiser always brings it up. This also applies when the upscaler is
set to None. Verified: builds and links. Not yet verified in the game.

## 2026-10-29: Traced lighting traced for every pixel; the denoiser outputs at the resolution

The first test with the denoiser came out soft and fizzy. It ran at 40 fps with the GPU
taking 22 ms a frame (BL_GPU_STATS=2):

- traced lighting: 3.7 ms
- the game's own drawing: 4 to 8 ms
- post_traces: 2 ms
- MetalFX's denoiser: about 6 ms

The denoiser was bringing 1280x720 up to the whole 3600x2025 window. Its input was
lighting traced at only 640x360 and smoothed over 8 frames, so it had about one traced
pixel for every 32 it made.

Changes:
- The lighting is now traced once for each pixel of the world view. Our own temporal
  accumulation is gone, so raw ReSTIR goes straight to the denoiser, as Solari intends.
- With traced lighting, the denoiser's output is the chosen resolution (for example
  1920x1080), not the window. It is then stretched to the window (`taa_out_size`).
- The traced compute is now timed in two parts ("world cache" and "ReSTIR") to show
  where its time goes.

Verified: builds and links; the kernels compile; the denoiser is created.
Not verified: the look and the fps.

## 2026-10-29: Traced lighting keeps the chosen resolution; frames fail on the GPU

- **Resolution:** forcing Traced Lighting to Quality's size (2/3) is undone. The world view
  is drawn at the resolution the author chose (1920x1080).
- **What the flicker was:** the timing log showed every frame with the denoiser failing
  on the GPU (MTL4CommandQueueErrorDomain error 1, a timeout; MetalFX reports it twice a
  frame). It started as soon as the denoiser was made, even before the traced scene
  existed.
- **Denoiser alone:** in a standalone program, the denoiser ran 60 frames without an
  error. That was with the same formats, fence, residency set, three frames in flight,
  and both one command buffer and three. So the failure comes from something else in the
  game's frame.
- **Logging:** failed frames are now counted every 100 frames, not logged once only.

## 2026-10-29: MetalFX's denoiser removed from traced lighting (too slow for 60 fps)

**What went wrong in the window.** With every pixel traced, a frame took 48 to 55 ms of
GPU time. In a window, 60 to 99 of every 100 frames failed on the GPU (a timeout). The
picture broke up, and the author's Mac froze. Headless runs at the same cost never failed,
so the window adds its own limit.

**What the denoiser costs on its own.** Measured on the M4 Pro in a standalone program,
frames 30 to 60:
- 1920x1080 to 1920x1080: 24.7 ms
- 1280x720 to 1920x1080: 12.1 ms
- 960x540 to 1920x1080: 8.5 ms

On top of the tracing, none of these can fit in 16.7 ms.

**Removed:** the denoised scaler, its guides (`rt_guides`), the extra composite outputs and
`taa_out_size`. With traced lighting on, the temporal scaler and the chosen upscaler are
back as they were.

**Restored:** the port's own filter. The lighting is traced at half the world view's size
along each side, kept over up to 32 frames, then blurred three times within each surface's
edges. The traced compute is still timed in two parts.

**Verified:** one headless run on sm_hub_2 with BL_TRACED=1, the 1280x720 world view
(MetalFX Quality) brought to 1920x1080, and no window:
- no frame failed on the GPU;
- 11.8 ms of GPU a frame: ReSTIR 4.0, the game's drawing 2.6, post_traces 1.4, world
  cache 0.6, composite 0.3;
- frame 850 is clean.

**Not verified:** in a window.

## 2026-10-29: Traced lighting's level held per map (the picture pumped when turning)

- **Cause:** the traced light's overall level is matched to the game's own each frame, from
  sums over the pixels on screen (`rt_calibrate`). It moved 4% a frame towards what the
  current view asked for, so it followed the view. Headless on `sm_hub_2`'s Asylum street
  (teleported with the console's `FindPlayer().SetOrigin(...)`, `-console`), a 360-degree
  turn moved the level from 1.84 to 3.68 and back to 2.0 within a few seconds. The whole
  picture brightened and darkened as lamps came in and out of view.
- **Fix:** the level is the map's. It is the average (in log terms) over every view since
  the map loaded: `scale[1]` counts the views, and a new view weighs 1/count but never less
  than 1/1800 (about half a minute of frames). `RTP.new_scene` (from `scene.fresh`) starts
  it again on a new map. The same turn now moves the level smoothly from 1.0 to 1.43 over
  7 seconds as it settles from the alley's level towards the street's.
- **Ruled out, headless (upscaler none, 1920x1080):**
  - History rejection while turning. A view of the filter's history length showed
    floors, walls and ceilings keep it; only edges and the newly revealed strips lose it.
    Testing history against the faces' own normals (no bumps) changed nothing and was
    taken out again.
  - Temporal noise. Frame-to-frame change after aligning for the turn: 3.6 with traced
    lighting against 3.9 without in the alley, and 5.8 against 7.4 on the Asylum street.
    Standing still on the street: temporal std 0.79 against 0.55.
- **Not verified:** the look in a window (handed to the author). GPU time is unchanged:
  headless 23-24 ms a frame at native 1920x1080, so 60 fps is still not met there.

## 2026-10-29: Traced lighting's GPU time split by stage; the 60 fps budget measured

- `rt_run` now opens one compute encoder per stage, so `BL_GPU_STATS` shows each:
  `traced lighting: surfaces`, `paths` (first paths with last frame's reservoirs),
  `neighbours` (spatial reuse and shading), `filter` (temporal and a-trous), next to the
  `world cache` and `on the frame` (the composite).
- Headless, `sm_hub_2` at the Asylum (teleported there), M4 Pro, 1920x1080, frames 800-1100:
  - Upscaler none (MetalFX at full size), traced off: 15.7 ms a frame.
  - The same with traced on: 25.0 ms. Paths 4.10, filter 1.92, neighbours 1.31, world
    cache 0.95, composite 0.67, surfaces 0.38 (9.3 ms in all). `post_traces` rose from
    2.88 to 3.98.
  - MetalFX Quality (1280x720 to 1920x1080), traced on: 14.4 ms. Paths 1.65, world cache
    0.92, filter 0.83, neighbours 0.59, composite 0.33, surfaces 0.23.
- So at native 1920x1080 the game alone already uses nearly all of a 60 fps frame on this
  street, and traced lighting fits 60 fps only with upscaling. The author's window adds a
  few ms over headless (3600x2025 drawable, composited).
- Light candidates per world cache cell halved (32 to 16): world cache 0.94 to 0.75 ms a
  frame at MetalFX Quality, with stillness unchanged (temporal std 0.59 against 0.63 over
  frames 880-887 at the Asylum). Halving the first hit's candidates (8 to 4) saved nothing
  (paths 1.79 against 1.78 ms: the rays are the cost) and was put back.
- Headless at MetalFX Quality, traced on: 13.5 to 14.0 ms a frame. Not verified: the
  author's window, where MetalFX upscales to the 3600x2025 window rather than 1920x1080.

## 2026-10-29: Traced lighting's fizz while walking, and lit areas going dark

Found by looking at the traced light on its own (a temporary view of it without the
surfaces' colour, and one of each point's history length), on `sm_hub_2`'s Asylum street
while walking forward (W held), headless at upscaler none.
- **Fizz on the road.** Walking forward, the rough, normal-mapped ground lost its history
  at random, pixel by pixel, and its light sparkled. The test for "the same surface as last
  frame" (`pixel_dissimilar`, in ReSTIR's temporal and spatial reuse and in the filter) used
  the bumpy shading normal. A new half-size target, `ggeo` (texture 10, last frame's 11),
  holds the face's own normal from the camera ray's hit (the shading normal where the ray
  meets nothing, as on characters), and the tests use it. The a-trous filter's edges use it
  too, with the bumps only weighing a little (`pow(dot, 4)`). The composite measures each
  traced point's distance from its own face. The road now keeps its history evenly.
  Turning alone had not shown this (the earlier test of 2026-10-29 had only turned).
- **Sparkle where the history is short.** The a-trous filter's brightness weight kept a
  noisy pixel's dark and bright neighbours apart. It now only counts once a point has 4 to
  12 frames of history.
- **Lit areas going dark and lighting up again.** `pick_lights` left out lights the camera's
  part of the map cannot see (beyond 768 units) and lights the camera is over 1024 units
  beyond. Crossing from one part of the map to the next while walking switched them in and
  out of the sampling, and the far wall under a lamp went from lit to dark between frames.
  Those lights are now made 20 times less likely, never left out.
- Tried and taken out: holding each frame's light to 4 times its neighbours' mean. It wiped
  out light found by only a few pixels, and the near road went black for a frame.
- **Not verified:** the look in a window at the author's frame rate. Headless frame captures
  stall the game, so frames captured one after another have the camera jump far between
  them, which is harsher than real play.

## 2026-10-29: Traced lighting removed

The author asked for traced lighting to be removed entirely. In their window it warbled,
fizzed and flickered, the exposure kept shifting, characters showed broken triangles, and
there were no visible reflections or bounced light. Real-time path tracing of this kind
relies on a strong denoiser, and the Mac has none fast enough. MetalFX's denoised scaler
was measured too slow and taken out earlier.

**Removed:**
- `rt_solari.metal`, `rt_solari.m` and `rt_solari.h`, and `third_party/bevy_solari`.
- The option (`TracedLighting`, `BL_TRACED`) and its box on the Enhanced tab.
- `traced_run` and the scene handed to it from `bl_shadow_note_map`: materials, sky faces
  and lights.
- The fifth colour output that draws wrote for it (`d3d_shader_variant.base`,
  `base_texture`).
- `bl_bsp_clusters_seen`.
- The `BLCompute` methods that only it used (acceleration structures, indirect dispatch,
  buffer copies).
- The build step that embedded its shaders, and `-lc++`.

The object shadows, reflections, bounced light, the global illumination probes and the
other effects are as they were before it.

**Verified:** the runtime builds and links with no warnings.

**Not verified:** in a window.

## 2026-10-29: Traced lighting back as a test, denoised by Apple's MPSSVGF

The author asked for a simple tracer run through Apple's MPSSVGF, as a test only. It is the
Enhanced tab's "Traced Lighting (test)" box (`TracedLighting`, `BL_TRACED`), off by default.

- **What it does** (`runtime/d3d9/rt_trace.h`, `.m`, `.metal`): the map's lightmapped
  surfaces only (albedo mark 0.8; characters, props and glowing textures are left as drawn)
  are lit again each frame from the map's own lights as the map compiler left them (style 0):
  two lights a pixel, each picked from 16 drawn from a per-frame alias table, with a soft
  shadow ray; the sun where a ray reaches sky; and one bounce ray that takes the lightmap
  where it lands. The result goes onto the frame as a ratio to the lightmap's own light
  (capped at 4), so the overall level is the game's by construction. Samples above 16
  times the lightmap's light are cut, which removed sparkles under the neon signs without
  darkening (a cap of 4 darkened the street).
- **Scene:** world and brush-entity faces (at their entities' origins), displacements and
  the static props, built into an acceleration structure in the background when a map
  opens. Without brush entities, a pillar let a lamp through as a bright wedge on the
  asylum floor and the bar's neon strips were dimmed.
- **MPSSVGF** takes only Metal 3 command buffers: the frame's Metal 4 work so far is
  committed, the denoiser runs on a Metal 3 queue of its own after an event, and the
  Metal 4 queue waits for it before the composite. One denoiser each for direct and
  indirect light: its two-source call asserted ("Previous texture 2 must not be nil").
  Its outputs are returned to the allocator each frame (keeping them leaked two textures
  a frame).
- **The surfaces' colour as drawn** (`base_texture`, colour attachment 4) is back for it.
- **Verified headless** (upscaler default, one run at a time): `sm_asylum_1` standing,
  walking and turning, and `sm_hub_2`'s street walking and turning. Brightness within a
  few percent of traced off; no fizz, smears or sparkles in the frames checked; frame-to-
  frame change standing still is near zero; the allocator holds 11 textures throughout.
  `BL_GPU_STATS=2` now also logs MPSSVGF's own GPU time.
- **Not verified:** a window, and the box on the Enhanced tab (not clicked headless).

## 2026-10-29: The MPSSVGF traced lighting test removed

In the author's window the test changed almost nothing (their screenshots on and off were
nearly identical). That is what it was built to do: it traced the same lights the map's
lightmaps were baked from, so it reproduced the bake. Removed at the author's request:
`rt_trace.h`/`.m`/`.metal`, the option and its box, the surfaces' colour as drawn
(`base_texture`, colour attachment 4, `d3d_shader_variant base`),
`BLCompute setAccelerationStructure`, the MetalPerformanceShaders link and the embedded
shader header. Built clean; nothing of it is left in the binary.

## 2026-10-29: Chord material maps for the rest of Santa Monica

`tools/tex_chord.py` was run, unchanged, on the other Santa Monica maps, one map per run:
sm_pier_1 (25), sm_asylum_1 (26), sm_beachhouse_1 (27), sm_pawnshop_1 (18) and
sm_apartment_1 (8). That is 104 more textures, about 10 s each, and 387 with Chord maps
in all. It used the same folders and settings as the hub: the bumps, the roughness, the ground's
height maps and roughness kept at 0.75 or more (the pier sand), and metalness in
`chord_metal.txt`. Maps go where the renderer already looked, so some went to
sp_tutorial_1's and sm_pawnshop_1's folders. Textures already done were skipped, so the
diner's and the roads' PBRify maps stay.
- Chord put nearly no metal in the bare metal: brushedcounter, elevdoorsa, galvanizedb,
  piergalv and the chain-link fences are 0 to 0.005. The metal folder's textures take that
  value, so these read as paint. fireescape1ladder_clr is 0.76.
- Not verified in game.
- **Bare steel made metal again** (the author asked): `tex_chord.py` now keeps textures whose
  name has brushed, galv, chainlink or elevdoor at a metalness of 0.8 or more
  (`BARE_METAL`), and `chord_metal.txt` was changed to match. Painted metal is unchanged.

## 2026-10-29: Chord maps for Santa Monica's carpets, curtains and objects

`tex_chord.py --folders carpet drapery objects` was run on all six Santa Monica maps: 38
textures (the rugs and carpets, curtains, blinds and nets, the shop signs, the ovens,
flyers, the oil rig, the garage door and other objects), 425 with Chord maps in all.
Rugs and curtains get their weave and folds, blinds their slats, and the oven its rust and
panel. Flat printed things (flyers, the arcade screen) came out nearly flat, as they should.
Chord's metalness is used only in the metal folder, so these keep none. Not verified in game.

## 2026-10-29: Rebaked Lighting for the whole game

The map's lighting is baked again on the GPU (`lm_bake.m`) and replaces the game's own
steady light surface by surface (`metal_render.m`, "the lighting rebake in the game";
`d3d9_shader.c` `bl_lightmap_rebaked`). It is the "Rebaked Lighting" box on the Enhanced
tab's Lighting column (`RebakedLighting`, on until unticked; `BL_REBAKE` overrides).
- **The bake:** every lit face, brush entities' and displacements' (the outdoor ground)
  included, at 4 luxels per game luxel along each side (2 on the biggest maps, kept under
  8 million luxels), with soft shadows (16 jittered rays per luxel, soft sun, lights given
  a size), sky light and 3 bounces. Shadows come from the world, brush entities,
  displacements and props. Each luxel keeps the flat light and the three bump directions,
  packed as RGB9E5.
- **The cache:** each bake is saved to `~/Library/Caches/Vampire The Masquerade -
  Bloodlines/lightmaps` (LZFSE; 11 MB for the asylum, about 80 MB for a hub), keyed by the
  map's size and date, trimmed oldest first past 3 GB. Later loads read it at once. A map
  not baked yet shows its old lighting until the bake is done, then switches
  (Hollywood: 16.5 s, Santa Monica: 10.7 s, the asylum: 1.7 s).
- **The colour blotches fixed:** the old attempt mixed the bake with the game's page in
  gamma space through a learnt encoding. The game's encoding is now known exactly (per
  channel: 1/1024ths clamped at 4091, gamma 2.2, twice overbright; 96.8% of bytes exact,
  the rest one off), so it all happens in linear light: the bake plus the game's page
  decoded less the map's own steady samples as the game encodes them. What the game adds
  as it runs stays: dynamic lights (the asylum's green neon) and lights that flicker or
  switch (light styles, which the bake leaves out). The learnt encoding is gone.
- **The Chord bumps:** where a surface is rebaked, its bumps are lit by all of the baked
  light (lamps, bounce and sky), from each bump direction's share of it (a texture at half
  the bake's scale), instead of by the nearby live lights only. Their shine is unchanged.
- **HDR alone** uses the same path: the map's own samples unclamped, so highlights go
  past white.
- **Checked headless:** the asylum (625 faces, all matched; neon kept; the bar's frieze and
  front get proper pools of light instead of a flat wash), Santa Monica's hub (213 faces,
  all matched), Hollywood (454 faces, 23 of them displacements, 2 surfaces unmatched), the
  plaguebearer sewer (690 faces, 1 unmatched; sharper shadows). One first-time asylum bake
  had one frame fail on the GPU (a timeout); a second fresh bake and every other run had
  none.
- **Not verified:** a window, clicking the box, a room with flickering lights in view, the
  bump directions' orientation on a close-up wall. The sewer's water draws magenta with the
  option on or off (not from this).

## 2026-10-29: The plaguebearer sewer's water

- **Why it was magenta:** the water's first pass draws the picture under its surface (the
  refraction, a 1024x1024 A8R8G8B8 render target the game draws the view below the water
  into) tinted green. The shadow code took every 1024x1024 A8R8G8B8 render target for the
  character shadow atlas, so the refraction was made at 4 times the size in the atlas's
  format, and the atlas pointer went to whichever such target was made last. What the water
  read was never what the game drew; it came out magenta. With the better shadows off it
  was already right.
- **The fix:** the atlas is the first of those targets the game draws or clears in part (a
  caster's cell at a time, `shadow_spot`); a target drawn whole, like the refraction, stays
  an ordinary one. When the atlas is found after its texture was made, it is remade at the
  shadows' size and format at once (`shadow_atlas_fit`, shared with the setting's change).
- **New render targets start black:** Metal's start with whatever the memory held,
  Direct3D's with zeros. The game never clears the refraction's colour, and above the
  waterline nothing is drawn in it: the water's edges kept a thin magenta line. A target's
  first pass now clears it to 0 (`blank` on the object, `blank_of`), unless a copy wrote it
  first.
- **Checked headless:** the sewer at frame 900 has dark water with the tunnel's
  reflections and no magenta, its edges included; the shadow atlas is still 4096x4096 with
  the casters in it. The asylum looks the same as before (two cached runs within 3,000
  pixels of each other; against the earlier frame a sub-pixel shift of the view, same
  brightness).
- **Not verified:** in a window, other maps with water (the beach house, the warrens).

## 2026-10-29: SeedVR2 for map textures (first sample: the Asylum's red wall)

The author wanted more detail in the pictures themselves, which Chord's maps do not give.
SeedVR2 (ByteDance Seed's restoration model, through numz/ComfyUI-SeedVR2_VideoUpscaler,
Apache 2.0) was tried on 8 textures at 2x:
- Clearly sharper: tile patterns (bradfloora), brick, the scratched paint, the rug.
- Little change: siding and parquet.
- Worse: rock (smoothed). The tiny, blotchy oven (256 px) kept its compression blocks.

`tools/tex_seedvr2.py` (new) enlarges a map's brick, tile, plaster and carpet textures by
default. It skips textures with the author's -replace pictures and textures of 1024 or more.
- Each texture is wrapped around itself by an eighth of its size, enlarged, and trimmed
  back, so it repeats without seams. Without this, the edges jumped about three times
  more than inside the picture.
- Alpha is kept.
- It writes `<name>-seedvr2.png` and removes that name's PBRify upscale, then
  `tex_pack.py` packs it with its colour fix.
- It loads the model once per texture size.
- Setup: `build/seedvr2` (the code, a uv venv and the 3B fp16 model with its VAE,
  7.3 GB; never committed). It must run from the author's own Terminal, because the GPU is not
  reachable from the sandbox.

First sample: `plaster/aswlla` (sm_asylum_1), 512 to 1024, in place of its 2048 PBRify
upscale. Packed. Not yet seen in game.

## 2026-10-29: A map's first rebake no longer stalls play

The slowdown on first stepping out into Santa Monica (`sm_hub_1`) was the Rebaked Lighting
bake: the street had no bake in the cache yet, so it baked on the GPU in the background, in
pieces of 32768 luxels that each held the GPU for about 20 ms. For the 20 s it took, the
game's frames waited behind it (headless, the GPU time per frame went from about 18 ms to
40-90 ms; the author's window showed the same).
- **Paced:** each piece now goes in slices of 4096 luxels, one command buffer each
  (`lm_bake.m`, `BAKE_SLICE`). While the game draws the world, the renderer ticks the bake
  once a frame (`bl_bake_world_frame`, from `lightmap_rebake_begin`) and the bake sends one
  slice a frame (`pace_wait`); with no world frame for a quarter second (loading screen,
  menus) it runs flat out. Slices are about 2 ms on an M4 Pro for direct light, 3.5 ms for a
  bounce. Smaller ones were tried (256 to 2048 luxels, sized by GPU time): each luxel's rays
  take long, so small slices leave most of the GPU idle and the bake crawled (under a fifth
  of direct light in a minute). 16384-luxel slices took about 14 ms a bounce and slowed the
  frames by half.
- **Started at load:** the renderer now asks for the bake every frame (`bl_rebake_get`
  after `gi_frame_start`), so a new map's bake begins while its loading screen is up rather
  than at its first world frame.
- **Checked headless** (`+load autosave` on `sm_hub_1`, `BL_BAKE_CACHE=0`): the bake took
  163 s of play instead of 20 s, the old lighting showing until it switched; the frames'
  GPU time stayed close to the street's own while it ran (direct light: no change; bounces:
  about 3 ms more). The switched picture looked right. Cached maps are unchanged (read at
  once).
- **Not verified:** a window; a map change in the middle of a bake (the old bake runs on,
  paced, and is dropped as before).

## 2026-10-29: SeedVR2 moved to the 7B model in MLX

- The 3B model (PyTorch, `build/seedvr2`) is deleted. `tools/tex_seedvr2.py` now runs
  mlx-gen 0.38.0 (`mlxgen upscale`) with AbstractFramework/seedvr2-7b-8bit, set up in
  `build/mlxgen` (a venv and the 8.7 GB model; not committed). Pillow is pinned to 12.1.1
  there: Pillow 13 needs a newer Python than the venv's 3.12.
- The 7B ran out of GPU memory decoding a whole 1280-pixel picture on a 24 GB Mac; it now
  decodes in tiles (`--vae-tiling`).
- The 7B recolours fine detail (the Asylum wall's beige scratches came out green, a brown
  rug's ground blue), so the tool keeps only its brightness and takes the colour from the
  original, enlarged.
- About 80 s a texture in the Asylum (many get the model's extra four-step pass). Runs do
  6 per model load and stop starting new ones after 4 minutes, so each ends within 10.
- First 6 of the Asylum (two ceilings, the arch, two walls, the door) packed and seen in
  the game by the author: fine. 148 to go.

## 2026-10-29: Full-Size Textures option

**Why.** The port has to run on every Apple silicon Mac, down to an 8 GB M1, and the
upscaled textures had no memory limit (796 MB packed so far, each about 8 times its
original's GPU memory).
- **Full-Size Textures** is a new box in the Enhanced tab's "Surfaces & Characters" column
  (`BL_FULL_TEXTURES`, registry `FullSizeTextures`), with a hint. Its default is on with
  more than 12 GB of memory, off with 8 GB.
- Off, `tex_hires.m` leaves out an upscale's largest mipmap when it loads (never going below
  the original's size): a 2x upscale comes in at the original's size with its cleaner
  picture, a quarter of the memory. It is read as each texture loads, so a change shows from
  the next area.
- Kept as BC7: neural texture compression was looked at and left out (it decodes in the
  shader on every read, which costs most on the M1 it would be for).
- Verified: the runtime builds, boot links, runtime_unit passes 85/85. Not verified: the box
  in the options screen and the smaller textures in the game.

## 2026-10-29: Frame generation shown from its own thread

The author reported that the Metal HUD never showed more than 60 with Frame Generation on.
In the window (sm_hub_2 autosave, 3600x2025 window, every effect on), `BL_PACING_STATS`
counters showed the interpolator made its picture on 599 of 600 frames, but `present`
asked for two drawables a frame on the game's own thread. With the layer's three
drawables, each held for its minimum duration, the thread waited for them about 9 ms a
frame. On top of that, the interpolator's own GPU work at the window's size (about 7 ms)
held the game well below the cap, so the pictures shown stayed near 60.

- New present thread (`shown_thread`, Apple's design for the frame interpolator). `present`
  draws the frame's pictures into one of three slots in the layer's format
  (`shown_start`, `copy_to_shown`; HDR tone mapping as before), and `next_frame` hands the
  slot over after the commit (`shown_hand_over`, with a shared event). The thread waits for
  the GPU, copies each picture into its own drawable on its own Metal 4 queue and shows it:
  the in-between one at once, the game's half the (smoothed) time between the game's frames
  later. Paced presents keep their hold (half the cap's frame with two pictures). Every
  present goes this way (menus and movies too), so the game's thread never waits for a
  drawable; it waits only when all three slots are still queued.
- The old drawable code (`present_held`, `present_drawables`, the drawable waits in
  `next_frame`, `copy_to_drawable`) is gone.
- `BL_PACING_STATS=1` also logs, every 600 frames, how many frames had a picture between
  (and why the others did not), the wait for a slot, and how many pictures were shown.
  The drawables' `presentedTime` now works too (it was 0 for every drawable before, so
  the refresh histogram never printed).
- Window check, same autosave: 600 of 600 frames with a picture between, 1198 pictures
  shown in 16.8 s (the game's 600 frames in the same time), the slot wait 0.1 to 2.9 ms
  per 600 frames. Pictures 1 or 2 refreshes apart at 120 Hz. The game's own rate is still
  limited by the GPU's work in this scene at this window size.
- Not checked: frame generation off, the main menu and movies through the new path (same
  code with one picture), HDR toggled live, window resizing.

## 2026-10-29: The window drawn at the game's resolution

At the author's request ("I've never played a game at retina resolution and never will"),
the back buffer and depth are no longer made at the window's Retina pixels: they are the
game's resolution (1920x1080 here), and macOS scales the window's picture to the screen
with its usual smooth filter, as games under a compatibility layer at 1080p do. Removed:
`out_w`/`out_h`, `out_follow_window` and the back buffer's re-making in `out_apply`
(which now only takes up a live resolution from the Video tab); `d3d_render_resize` sets
the drawable to the game's size. 2026-10-28's "Menus and HUD at the screen's own detail"
is undone by this; its blockiness was at much lower resolutions.

- Window check (same sm_hub_2 autosave): the Metal HUD shows 1920x1080, MetalFX scaling
  1920x1080 to 1920x1080, the frame interpolator 1920x1080 to 1920x1080, every frame with a
  picture between, about 72 pictures a second. The HUD's text, compass and bars in the
  screenshot look clean. The game's own rate is still held by the GPU's effects work in
  this scene.
- Not checked: menus' text up close, other resolutions, full screen.

## 2026-10-30: FSR 4's faster prepass

The FSR4Metal folder next to the game's folder now has the new Lite prepass (from the updated
FSR4Metal project in `FSR4Lite2/FSR4Metal`): only `prepass.json` and `prepass.metallib` in the
four `fsr4_assets` sets changed; the library and every other file are the same. Its project
checked that the picture still matches AMD's exactly. Nothing in this repository changed.
Not yet seen in a window.

Later the same day the FSR4Metal folder was replaced in place with a newer build
(`FSR4Metal-Lite.zip`, unpacked there): it adds a faster postpass (`postpass.json`,
`postpass.metallib` and a new `postpass.native.metallib` in each of the four sets). The folder
matches the zip exactly. The game builds its own copy in (`third_party/fsr4metal`, its model
copied to `build/fsr4_assets` by `tools/link_boot.sh`), so the twelve new postpass files went into
both of those; the source and header are unchanged, so nothing needed relinking.

## 2026-10-30: The asylum's front doors with real panels

The asylum's front doors are brush entities (`func_door_rotating` `*18` and `*19`): flat
boxes with a photo of a panelled door on them, given depth only by parallax. They now get
real panels.

- `tools/brush_panels.py` reads the brush models from the map and cuts each panel the
  texture shows (`tools/props/asylum_door.json`, rectangles in the texture's pixels) into
  the door's faces as a moulded recess with a raised field, 0.8 units deep, lined up with
  the photo, on both sides. Each leaf goes from 4 triangles to 428 (624 vertices).
  The door's edges are not remodelled.
- The game builds a brush model's indices anew every frame, so these remodels are keyed by
  the points the draw uses (`prop_remodel_brush_key`), not by vertex numbers. There is one
  file for the faces drawn together and one for each face alone. They are drawn in the model's
  own space, so the door swings as before. Every other attribute (the lightmap
  coordinates) is interpolated from the flat face as for props. The tangents and binormals
  are turned with the remodel's normals. The door keeps its lightmap pass
  (`lightmap_for`) and gets no parallax (`draw_brush_remodelled`).
- Built; not run. A window run's log should show
  `[remodel] brush/sm_asylum_1/18_all.msh: 4 triangles drawn as 428 (...)`.


Later that day, the door lookup kept a cache entry for every draw of 2 or 4 triangles: most sprites, decals and particles, whose points change all the time. Now a draw's key is checked against the listed doors first (`prop_remodel_brush_known`), and only real door draws are cached.

## 2026-10-30: FSR 4 built into the game

FSR 4 stopped being offered: the FSR4Metal folder next to the game's had been moved away,
and when it came back (unzipped with Keka) macOS refused its library ("library load
disallowed by system policy": the quarantine mark). At the author's request FSR 4 no longer
depends on that folder.

- FSR4Metal's source, header, Apple's `metal_irconverter_runtime` header and its four model
  sets are copied into `third_party/fsr4metal/`, which `.gitignore` keeps out of the
  repository (FSR4Metal's code is GPL, its model AMD's).
- `tools/link_boot.sh` compiles `FSR4Metal.mm` into `build/fsr4/FSR4Metal.o` (again only
  when the source is newer), links it into the game (not into `libbl_runtime.a`), and copies
  the model to `build/fsr4_assets`. Without `third_party/fsr4metal` the game is linked with
  the `fsr4mtl_*` functions null (`-U`, `weak_import` in `metal_render.m`) and FSR 4 says it
  was not built in. `tools/build_tests.sh` passes the same `-U`.
- `fsr4_try` calls `fsr4mtl_create` directly with `build/fsr4_assets` (found from the
  game's own path). The `dlopen`, `BL_FSR4_DIR` and its README row are gone.
- Checked: `nm` shows `fsr4mtl_create` and `fsr4mtl_encode` in the game; a headless run with
  `BL_UPSCALER=fsr4` on the sm_hub_2 autosave loads it ("FSR 4: built in") and upscales
  through it for 400 frames. Not yet seen in a window.
- `tools/build_tests.sh` currently stops at `tests/shader_test.m` (`d3d_shader_variant` has
  no `base`), from shader changes in progress elsewhere, before its pilot links.

## 2026-10-30: Falling rain that looks like water

The falling drops were thin white streaks, all the same. Now each one is drawn as clear water and the scene shows through it. Its pixels read the lit world view behind it (bl_rl), shifted by the slope of the drop's own alpha and slightly downward, so the drop bends the view like a lens. It is a little brighter at its fuller edge. The splash rings keep their old look. To tell the two apart, the 4× sheet's drop texel now has no blue (ps_rain_light).

In rain_hold, rain_vary reads every drop quad in a held rain draw (6 indices, 4 vertices on the drop's place on the sheet). It gives each drop its own length (0.55 to 1.65 times), width (0.5 to 1.2) and strength (0.45 to 1). These values come from a hash of where its head falls, to 8 units, so a drop keeps them as it falls.

Each drop also gets two fainter, thinner copies, placed close by from the same hash, so the rain is denser. The copies are added to the held draw's own vertex and index copies; it skips them if 16-bit indices would run out. Every drop and copy leans with a light, steady wind: it moves 0.07 / 0.03 units across for each unit it is below the camera.

Splashes, puddles and wet streets are unchanged. Lines to look for: `[metal] rain: N drops varied, M copies added`.

Later that day, the drops softened after the first look, which was harsh and jagged.

The cause, found from a saved frame: the game adds the rain's colour to the picture and ignores the texture's alpha. Its drop colours are dim, 1 to 80 of 255, with alpha 0. The finer drop's shape was only in its alpha, so each drop filled its whole quad. The clear-water look then added a copy of the view behind it, which came out as flat bars twice as bright as the background.

- **Shape in colour:** the finer drop's red and green are now its brightness times its shape: a soft bell across (RAIN_SIGMA 0.15 of the quad), fading in from the tail and out at the head. Drop strength scales the vertex colour, not just its alpha.
- **Added light:** in ps_rain_light a drop adds its shape times `14 × view behind (from 3 pixels above) + 12 × light around + 0.6`, eased off as `x / (1 + 3x)` so a drop by a lamp is a soft warm streak, not a hard line.
- **Width:** a drop is never thinner than 2.2 pixels across its middle. Most are 4 to 15 times thinner than that, so each is widened and made fainter by the square root of as much.
- **Copies:** each drop has four copies at half strength, spread 60 units across and 120 up or down. Drops are 0.35 to 0.8 strong.

## 2026-10-30: Where a frame goes on sm_beachhouse_1 (investigation, no change)

This is a 10 s `sample` of the author's own focused window, walking in the rain with frame generation off. The game thread is busy all the time, at about 17 to 37 ms a frame with 250 to 340 draws, and never waits for the GPU. Profiles of windows left in the background are not usable: macOS slows them down, and that makes AppKit's event handling look expensive.

The stacks through translated code are partly cut off, so these shares are approximate:
- **Translated game code:** about half, including the x87 helpers. The helpers alone are about a quarter (x87_fld_float 8%, fstp 4%, fmul 3%, faddp 2%, ...), mostly called from engine, MaterialSystem and StudioRender. See 2026-10-26: inlining them gained nothing, because the x87 stack lives in the `_cpu` struct. Making them faster would need a different translation that keeps the stack in registers.
- **The renderer's draw handling:** about 19% (DrawIndexedPrimitive). That is roughly 16 µs a draw.
  - setup_draw's dictionary lookups (pipelines, shader functions, keyed by NSData).
  - texture_of → bl_hires_texture hashing texture levels (SHA-1).
  - The prop and door remodel keys, and `rain_vary` (1.6%: NSData copies per copied vertex).
- **Present:** about 3%. Event handling: under 1%.

**Later that day: two of these made cheaper.**
- **Textures the game keeps rewriting:** a probe in texture_of found unnamed textures the game rewrites every few frames without D3DUSAGE_DYNAMIC: one 512x256 (about 0.7 uploads a frame, the largest cost), one 512x128 and six 32x32 (two or three a frame each). Each upload hashed the whole top level and looked it up for an upscale, a name, materials and PBR maps. Now a texture whose top level is uploaded again within 8 frames, 3 times, counts as dynamic (`quick`, `top_frame` on struct obj): those lookups stop for it, and anything an earlier fill found is let go.
- **Rain copies:** `rain_vary` grows the vertex and index copies once per draw and writes the copies in place, instead of one NSData copy and append per copied vertex. Same drops and copies as before (122 drops, 488 copies on the first held draw).
- **The author's run after this:** no frame spends time on textures now. Frames are still the game's work and the per-draw handling; one frame in about four is a little longer and also uploads a texture, so it is probably the game redrawing that texture on the CPU.
- **A crash in that run (fixed):** a segfault in `bl_client_BodyBones` at guest 0x6e8, just after a 1-bone model's header was read ("0 of 1 bones hidden as the head"), while a .38 was being loaded. When the player is drawn in third person, `bl_client_BodyShown` cleared `body_entity` but left `body_placed` set. A call with esi 0 then matched the cleared entity and read its bone matrices at 0 + 0x6e8. Clearing the entity now clears `body_placed` too, and the hook needs a body entity. Not reproduced since.
- **A second focused profile** (15 s of the author's walk, 640 to 830 draws): x87 helpers 26% (x87_fld_float alone 8%), other translated game code about 45% (engine about 25%, client about 13%). The renderer's draw handling is 16%: setup_draw 8% (pipeline and shader dictionary lookups 1.4%, shader_function 1%, NSData keys 0.7%, setFragmentBytes, setFragmentTexture and setVertexBytes 1.6%), post_run 1.8%, the Metal draw calls 1%. Present is 3%. The HUD's health and blood vials (`vial` in bl_hud.c) are 1.8%: they are drawn again on the CPU whenever their fill or fade changes, which happens on most frames here. Textures and rain: well under 1% each.
- **Per-draw work made cheaper (from that profile):**
  - `pipeline`: a hash table in front of `pipelines` (`pipe_recent`, 4096 slots, keys hashed and compared in place). A draw no longer makes an NSData key or asks the dictionary; entries are never removed, as from `pipelines`.
  - `shader_function`: each BLShader remembers its last two variants (`recent_v`, `recent_f`), so most draws skip the NSData key and the `variants` look-up.
  - Constants: a draw uploads a shader's float constants only up to the last one it reads (`consts_used`), not all 256 (vertex) or 224 (pixel). The parser now marks shaders that read constants through an address register (`const_relative`); those, and the fixed-function stages, still upload them all.
  - `hdr_headroom` asks the screen once a frame, not once a draw.
- **The vials** (`vial_image` in bl_hud.c): the blurred boxes, the glass's roundness, its highlights and the liquid's wave are now worked out once per column or row, not per pixel, and the meniscus is skipped where it is under 1e-17. Checked against the old function at 1080 and 1440 lines, both vials, 21 fills and 3 fades: every byte the same, in 15% of the time.
- **Checked:** one window run at sm_beachhouse_1. Characters, props, rain, vials and compass draw as before; no pipeline or shader errors.
- **Profiled after** (15 s of the author's walk; 6% of it the game asleep in MsgWaitForMultipleObjects, its wait while the window is in the background, left out of these shares): the renderer's draw handling went from 15.7% to 13.6% of the game thread's work (setup_draw 7.7% to 6.2%, shader_function 1.0% to 0.2%), the vials from 1.8% to 0.1%, present from 3.3% to 2.3%. Still in the draw handling: the depth-state and sampler look-ups by NSData key (about 1.2%), look-ups keyed by NSValue in d3d_render_draw (about 0.8%), and new textures made in `spare_take` (0.5%): six 32x32 textures rewritten two or three times a frame need more spares than SPARE_MAX (64) holds, so the oldest are thrown out and new ones made.
- **Those leftovers, done:**
  - `struct lookaside` (`la_get`, `la_put`, `la_clear`): a direct-mapped table of recent look-ups in front of a dictionary keyed by bytes, so a hit makes no NSData or NSValue and asks no dictionary. In front of `depth_states`, `samplers`, `lightmap_pages` (`lightmap_page_of`, which also remembers textures that are not pages), and the hair, character, prop, remodel and brush swaps. Where a dictionary loses entries (`swaps_forget`, `lightmap_forget`) its table is cleared.
  - Spares: SPARE_MAX 64 to 256, and each spare's kind (size, format, usage, swizzle) is read once when it is given up, so a take compares structs instead of asking every spare's properties.
  - Checked: one window run at sm_beachhouse_1; lightmaps, remodels, characters, rain and the HUD as before.
- **Profile 4** (the author's run) caught the pause and options menus for most of its 15 s, so it
  is no comparison with profile 3. The menus held a steady 60; their backdrop (`bl_metal_backdrop`)
  is CPU work but within the frame.
- **Rain-sheet hitch:** the author's run showed 9 to 21 ms of texture work on each frame that logged
  a new rain sheet. The game repacks its particle sheets as systems come and go, and each new
  version had `rain_sheet_hires` build its 1024x1024 copy and mips on one core (about 14 ms
  measured). Now the rows of each level run across the cores (`dispatch_apply`, the mips into a
  second buffer instead of packed in place), and the last 4 copies are kept by the sheet's
  `bl_tex_key` and drop place, so a sheet repacked to the same pixels costs a hash. Checked in a
  scratch test against the old function on a random sheet: every level byte-identical, about
  3.8 ms instead of 14. Not yet seen in a window run.

## 2026-10-30: Faster loading (file searches indexed, native zlib)

The author reported 15 to 30 seconds per load from the main menu's Load Game. Measured
headless and in a window on an M4 Pro, loading `autosave` (sm_pawnshop_1) from the main
menu through the console: 5.8 s from the command to the first world frame (5.4 s in a
window). The author's own window run showed the same, about 6 s. A 15 to 30 s load was not
reproduced.
- **File searches:** the game's wildcard search (FindFirst/FindNext over its pack files,
  `bl_fs_FindMatch`) walked each pack's whole tree for every call: 86,000 calls and 188
  million steps for a start and one load, one 1.06 s frame in the load. Each tree now gets a
  name-sorted index once, and each pattern its matches once per tree; a call is a binary
  search. The index is made again if the tree's header changes. Checked against the old walk
  on all 86,000 calls of a start and load: no differences. That frame is now 0.36 s.
- **zlib:** MaterialSystem's texture unpacking (`inflate`) and the engine's `compress2` and
  `uncompress` ran as translated x86. The eight exports the game calls now go to macOS's zlib
  (`runtime/bl_zlib.c`, `modules/zlib1`). A guest stream's `state` holds a slot number for
  its native stream; buffers and counters are copied across each call. A frame dumped at
  the same point with the old and new zlib shows the same textures.
- **Result:** the menu load 5.8 s to 4.6 s headless.
- **What's left:** the game's own translated code, spread thin (the loading screen's
  frames are about 19 ms of game work each, about 210 of them for this map). The clock
  (`QueryPerformanceCounter`, called millions of times) is about 6% of it. First visits to a
  map also compile shaders macOS hasn't cached yet (up to about 2.5 s, once).
- **Not verified:** a load in a window after these changes; other maps' loads.

## 2026-10-30: Audit fixes (renderer, Win32, input, tools)

From the whole-repository audit of dce5f09. The lighting bake during play is left to the
session working on it. The present thread's free-slot choice was already fixed in the
working copy by another session (a free slot, not the next one round); what is new there is
below.
- **Present thread:** a 5-second wait that times out, a skipped picture (no drawable, or the
  window's size or format changed) and a copy the GPU reports failed are now logged
  (`metal_render.m`, `shown_thread`; skipped pictures at the 1st, 2nd, 4th, 8th...).
- **MetalFX objects:** the temporal scaler and the frame interpolator being replaced are held
  for FRAMES_IN_FLIGHT + 1 frames before they go (`fx_retire`), as FSR 4 already did: Metal 4
  command buffers keep nothing alive.
- **Live resolution:** a size larger than the game's own is no longer taken live (it changed
  nothing: the world view is never drawn above the back buffer); the Video tab's restart
  note shows instead (`bl_render_live_mode`).
- **FSR 4's struct:** taken from `FSR4Metal.h` when third_party/fsr4metal is there, so the
  two can't drift apart; the copy stays only for a build without it. `link_boot.sh` now
  rebuilds FSR4Metal.o when the header changes too.
- **PBRify maps loaded ahead:** let go after 120 s unused, as the upscaled textures' are.
- **Frame Generation:** with `BL_FPS_MAX=0` it is off, as before; now the log says so once
  and the option's description mentions it.
- **x87 frstor:** it restored every register shifted by the saved TOP (the environment came
  after the values). Now the environment first, then the values, each in its register. The
  MSVC runtimes save the FPU around their math-error handler, so a domain error (acos just
  over 1, log 0) inside a larger expression gave wrong results around it.
- **D3D9 object table:** fixed blocks that never move, made and freed under a lock and read
  without one; freed indices are given out again. Before, `realloc` could move the table
  while a sound thread (Miles, Bink) looked an object up, and indices were never reused.
- **Co-issued shader pairs (ps_1_x):** both halves now write after both read (the first of
  a pair carries no co-issue bit; the translator now looks one instruction ahead). The
  game's two such pairs were not affected.
- **Win32:** `VirtualFree(MEM_DECOMMIT)` empties the pages (committed again they read as 0);
  `FlushFileBuffers` calls fsync; `MoveFileA` across disks copies, as Windows does;
  `FindFirstFile` leaves out `.DS_Store` and the `._` files macOS writes on exFAT;
  `GetFileAttributesA` reports PATH_NOT_FOUND for a missing folder; `CreateThread` with a
  0 reservation gets the 1 MB default stack; `MessageBoxA` answers with the box's default
  button (IDYES for a Yes/No box) instead of IDOK for every kind.
- **Keys:** Caps Lock is a press and a release on each change, with GetKeyState's toggle bit
  from its light (it read as held while on, and the toggle bit was wrong every other time);
  right Shift, Control and Option are the right keys; the ISO keyboards' top-left key
  (UK, European) is the console key; keypad Clear is Num Lock and keypad = is
  DIK_NUMPADEQUALS. When the message queue is full, a key or button going up takes the
  place of the oldest auto-repeat or mouse move, so a release is never lost.
- **Registry:** the save makes the data folder if needed, checks for write errors, fsyncs
  before the rename and logs any failure.
- **Compass:** an error in its Python other than the first NameError is logged once with
  its traceback; the option's description says its quests are Santa Monica's for now.
- **Tools:** `rebuild_all.sh` warns when it picks an Unofficial Patch 12.0 DLL and stops
  when the modules 12.0 replaced come from both versions (`build/<m>/patch_version`);
  `recompile_module.sh` stops on llasm's own failure, and with CODEGEN_ONLY when a hook
  (`modules/<m>/*.sci`) is newer than the translation; `build_tests.sh` removes the old
  pilot binaries before linking; the build lock also takes over a lock whose process
  number now belongs to a process started at another time (when ps answers).
- **Tests:** `tools/runtime_unit.sh` rebuilds the runtime when a source is newer, and runs
  new checks: the x87 save and restore with 0 to 8 values live, a co-issued pair, Caps
  Lock's state, and `tests/objects_unit.c` (the object table grown through several blocks
  by one thread while three look objects up). The x87 and co-issue checks fail on the old
  code. The always-passing stack guard check is gone (the memset is the check). 87 of 87
  and 2 of 2 pass.
- **README:** the effects table lists every option (HDR, Frame Generation and Metal HUD on
  the Video tab), `BL_UPSCALER` lists `none`, the drop-downs are the Video tab's, and
  `BL_FULLSCREEN` says the saved display mode wins once there is one.
- **Left as they were:** SuspendThread (only reached with a Miles preference that is off),
  TerminateThread, module detach at exit, the gamma ramp and user clip planes (each needs a
  run in the game to see whether the game uses it), HeapDestroy (one shared guest heap).
- **Not verified:** a run in the game window.

## 2026-10-30: Compass error report crashed on a map change

The first window run after the audit fixes crashed with a bus error in `bl_compass_draw`
while sm_hub_1 loaded. The quest code had raised an error, and the new error report ran
`import traceback`; the game ships no `traceback.py`, and the import's search inside the
game's Python during the load jumped to a bad address. The report now uses only the
built-in `sys` module: the error's type, value and innermost line number (checked as plain
Python text). Runtime rebuilt and boot relinked; not yet run in the game window.

## 2026-10-30: Translated code about a quarter faster (procs joined, x87 helpers inlined)

The author asked for 60 frames a second without frame generation. Measured headless on the
M4 Pro at sm_beachhouse_1 (about 925 draws, all CPU: the GPU waits on nothing), mean of
frames 1000 to 1400: 28.5 ms a frame before, 21.9 ms after.
- **Where it went** (10 s `sample` of the game thread, split by module with a link map,
  `-Wl,-map,tests/boot.map` now in link_boot.sh): engine 25% plus 11% in x87 helpers it
  calls, client 7%, shaderapidx9 5% (+4%), MaterialSystem, StudioRender, vampire 3 to 4%
  each, the renderer and system code the rest. No hot spot: the top routine is 2%.
- **Why:** SRW and llasm make each run of guest code between branch targets its own proc,
  and every jump a tail call; the registers live in the CPU state, so each proc reloads
  them and stores them back. The 2026-10-26 inlining and alias work gained nothing because
  it worked one small proc at a time.
- **Procs joined** (`tools/sr_merge_pass.cpp`, opt plugin, on the whole module before
  llvm-split): a proc reached only by guest jumps (local, no address taken, no return
  address pushed in the jumping block) is copied into each proc that jumps to it and the
  jump becomes a branch; loops become loops. Entry points (routine starts, return
  addresses, table entries, exports) are unchanged. Copies stop at 6000 instructions per
  proc. Engine: 50,322 procs copyable, 118,686 jumps made branches; the pass takes 2 s.
- **x87 helpers inlined and alias information on** for every module: SR's helpers are
  linked into each part and inlined (formerly SR_INLINE=1, now always), with the alias pass
  from 2026-10-26 (now `tools/sr_alias_pass.cpp`) saying guest memory and the CPU state
  never overlap. Both plugins are built by build_tools.sh. A full CODEGEN_ONLY rebuild of
  all modules takes about 1 min 45 s.
- **Steps measured** (engine only first): joining 28.5 to 27.5; plus alias 26.7; plus
  inlining 24.0; all modules 21.9.
- **Tried and dropped: guest calls as native calls** (call/ret instead of push plus tail
  call, so the host's return prediction would follow guest returns, with a next-proc slot
  for returns that are not to the caller). It ran, but used more cycles (161 G against
  154 G for the same 1400 frames): the M4 already predicts the indirect returns well, and
  the native frames cost more. A first version jumped on at a mismatched return inside
  the caller's frame and ran out of host stack; unwinding to the caller that expects the
  return fixed that, but the cycles decided it.
- **Checked:** sm_beachhouse_1 and sm_asylum_1 (with the bartender and the Elysium
  message) headless, 1400 and 900 frames, exit 0, frames look right. Late runs were timed
  while another session's MLX job held the GPU at 99%, so their times are not comparable.
- **Not verified:** a window run; other maps; a long play session.
- **What's left for 60:** the game's translated code is still about 70% of the frame; the
  renderer's draw handling, Present and the Metal driver about 20%, all on the game thread.

## 2026-10-30: All maps baked ahead of time, denoised

The bakes the game ships with now exist: all 108 of the Unofficial Patch's maps (the copies
the game loads; every one of Vampire/maps is overridden there), baked by tests/bake_maps into
build/lightmaps (3.4 GB, game-derived: never committed). Same rays as before (512 bounce and
128 sky rays a luxel, 16 shadow rays a light, 3 bounces).

- Denoised with Open Image Denoise 2.5.0's lightmap filter (tests/lm_denoise.m), on the GPU.
  Intel's own arm64 macOS build, unpacked into build/oidn and opened with dlopen; Blender's
  copy has no lightmap filter weights ("unsupported combination of input features"). Each of
  the four light sets (flat, three bump directions) is laid out face by face in an atlas
  4096 wide, every face with a 3-luxel border of its own edge, filtered, and put back. The
  per-face box blur the baker had (blur_face, BL_BAKE_BLUR) is gone; the bake tools denoise
  instead, and the game never links the denoiser.
- Slices are sized from the last one's time (about 0.1 s each, starting at 1024 luxels):
  hw_hub_1 ran past the GPU's time limit with fixed 4096-luxel slices
  (MTL4CommandQueueErrorTimeout). Timed slices also baked about three times faster.
- Times on the M4 Pro: sm_asylum_1 16 s (11 s bake, 5 s denoise), the biggest maps (hw_hub_1,
  sp_tutorial_1, near 8 million luxels) about 30 s. Four runs of under 9 minutes, one at a
  time.
- Checked: the Asylum's flat light before and after denoising, as pictures
  (BL_DENOISE_DUMP): the grain gone, shadow edges and lamp glows kept, no light running
  between faces.
- Not checked: the bakes in the game (a window), on any map.
- tools/build_tests.sh stops at shader_test (struct d3d_shader_variant has no `base` any
  more, from other work), so bake_maps and bake_view were built with their own lines.

## 2026-10-30: Renderer hot spots on the game thread

A render thread was measured first and dropped: Metal encoding is about 5% of the frame, and
most of the renderer's time is per-draw logic that reads guest memory, which would have to stay
on the game thread anyway. The measured hot spots were fixed in place instead (sample at
sm_beachhouse_1, 6950 samples on the game thread):

- **Quest compass** (bl_compass.c, about 1.6%): the band and its edges, which do not turn with
  the camera, are drawn once per size and copied in; the three fonts are made once per size;
  and when the heading, the camera's place and the marks are all as last time, nothing is drawn
  and compass_overlay reuses the last texture. Its texture ring now turns per new picture (with
  one more texture than frames in flight), not per frame.
- **Remodel size lists** (prop_remodel.c, about 1%): prop_remodel_listed and
  prop_remodel_brush_listed scanned every listed mesh on every draw; they now binary-search a
  sorted table of triangle counts.
- **Lightmap pages** (metal_render.m): each texture's page is kept on its obj (`lightmap`),
  replacing the NSDictionary and its lookaside, which missed often. d3d_render_free forgets the
  page even for a texture with no GPU copy (before, its entry stayed under the freed address).
  Static draws whose range was already read are found through lightmap_read_la before the
  NSData key and NSSet lookup; it is cleared whenever a page's ranges are emptied or a page goes.
- **Upload space** (upload): the chunk in use is kept in plain variables, so most calls are a
  bounds check and a memcpy, without the NSArray lookups.

Checked headless at sm_beachhouse_1 (1400 frames, exit 0): the frame matches apart from rain and
the night mist. The mist differs because the saved options now have Night Mist off and the mist
code changed in between (another session's work), not because of these changes. The gains are
small, a few percent of the game thread in all; the timings could not be measured cleanly
because another job was using the GPU.

Left as they are: motion_keep's NSData keys and the 4 KB copy of each character draw's constants
(about 0.5%), brush_key's sort and SHA-1 for draws of a listed brush size, and Metal's own commit
in next_frame.

## 2026-10-30: Bake fixes: light points inside things, props' bounce light

Two faults found in the first bakes' Asylum bar (sm_asylum_1):

- Light points sitting inside something (a stool's collision shape cutting into the bar's
  base, panelling and trim brushes standing on walls) had every ray blocked and came out
  black; the denoiser smeared them into ragged blobs. bake_direct now sends 64 rays from
  each luxel and counts the ones that meet the backs of faces; past a quarter, the luxel is
  inside, and takes the light of the nearest luxel on its face that is not (after the
  direct pass and each bounce, so the bounces read clean light, and in the result before
  denoising). Props' triangles now face out of their prop (by the sign of its volume; none
  where the shape is open). In the Asylum about 194,000 of 983,000 luxels are inside,
  nearly all of them behind detail brushes on walls and floors, never seen.
- Props gave no bounce light back. A bounce ray meeting a prop's front now takes the
  prop's colour (its textures' mean, grey 0.25 where not read) times the pass before's
  light at the luxel the ray started from.

Checked: the Asylum rebaked (2.8 s plus 1.5 s denoising); its brightness against 2004 is
1.00 over the map (0.91 before); the stool blobs are gone and the shelf's clumps much
smaller (build/compare_asylum/compare3_view*.png, zoom3_*.png). Then all 108 maps were rebaked
with the fixes (the author asked for it): three runs of at most 8 minutes each (486, 484 and
87 s), none failed, 3.4 GB in build/lightmaps; the first bakes were removed. Over all maps
about 40 of 286 million luxels are inside something. Not checked: the bakes in the game
window, and pictures of any map but the Asylum.

## 2026-10-30: tests/bake_check: every map's shipped bake checked

New tool, tests/bake_check (in tools/build_tests.sh): reads each map's shipped bake without
the game or the GPU and compares it face by face with the map's own steady (style 0)
lightmaps, leaving out faces with no open space in front or no light at all. All 108
Unofficial_Patch maps in 13 s.

Found: every map has a bake that matches it and loads. The median face is 0.6 to 1.6 times
as bright as in 2004 on 99 maps. Out of range: ch_ramen_1 2.42 (also dark smudges round
props), sm_medical_1 1.65, sm_oceanhouse_2 0.59, sm_bailbonds_1 0.31, sp_observatory_2 0.12,
ch_temple_3 0.10, la_ventruetower_2 0.05, sp_endsequences_b 0.02, la_ventruetower_3 0.01.
sp_genesisdevice_1 was black in 2004 (no steady light at all) and is lit, with streaks.
Leads, not checked: ch_temple_3's and sp_endsequences_b's dark faces sit among lights with
flicker or switch styles (1, 6, 32, 33), which the bake leaves out, yet their 2004 steady
light is high; la_ventruetower_3's sit near steady red spots (style 0) that should reach
them. The ~16,000 "black faces" over all maps (lit in 2004, under a twentieth of that now)
are not sorted yet: many are likely covered by detail brushes, which the BSP tree leaves
open. Finding the causes needs test bakes of those maps, not run (the author asks for each).

## 2026-10-30: Causes of the out-of-range maps, found with test bakes

Test bakes of the out-of-range maps (the author asked for them; none was shipped) found five
causes, four in the bake and one in the checker. All are fixed in runtime/d3d9/lm_bake.m
(and the checker's own light reach in tests/bake_check.m):

- Water blocked light. The map compiler lets light through water faces (SURF_WARP, 0x8);
  the bake treated them as solid, so lights under or beside water left rooms dark.
- Brush entities cast shadows. The map compiler casts none from them (doors, func_brush and
  the like); the bake did, which darkened faces behind and under them.
- Spotlight falloff was wrong. The map compiler scales spot light by the cosine to the axis
  (dot2) everywhere inside the outer cone and, between the inner and outer cones, also by
  how far across the ring it is, raised to the light's exponent only when that is neither
  0 nor 1. The bake used the exponent everywhere and left out dot2, which made exponent-0
  spots far too bright (bail bonds) or too dark.
- ch_ramen_1's world lights lump lists every light twice (the second half a copy of the
  first), so it was lit double. Where the two halves match, only the first is used.
- The checker read 2004's pure red samples (e.g. 19.95, 0, 0) as light. The map compiler
  writes them on luxels inside solid; they are markers, not light. They are now left out,
  and with them the "missing light" on the vt3 roof and others.

sp_genesisdevice_1 is not dark in 2004 after all: its "missing" steady light was the red
markers, and with the fixes its bake matches (see below).

Test-bake medians (each face against 2004; 1.0 = as bright): sm_medical_1 1.23, ch_ramen_1
1.07, sm_asylum_1 1.06, hw_warrens_2 1.00, la_ventruetower_2 1.03. The Asylum's look
changes slightly with these fixes. Not checked yet: the remaining "shadowed" black faces
(about 2,100 before the fixes) and the few styled or no-source ones; they need a rebake of
all maps with the fixes and a new bake_check run (not run: the author asks for each bake).

## 2026-10-30: SeedVR2 upscales for the Asylum, diner, roads and hub; PBRify replaced

tools/tex_seedvr2.py (7B, 2x) was run over:
- the Asylum's main room (walls, wood, concrete, curtains, lift, the stone floor and walls,
  which the earlier folder list had missed) and its bar (counter, taps, tables, stools,
  bottles, till): 59;
- the diner, inside (sm_diner_1, newly exported with tools/tex_extract.py --map) and out:
  80, glass and effects left out;
- the roads (26) and street furniture (lamp posts, traffic lights, payphone, mailbox and
  so on, 33);
- sm_hub_1's building textures (building, brick, plaster, stone, concrete, metal, wood,
  tile): 185;
- every other texture that still had a PBRify upscale (Asylum props, sp_tutorial_1,
  sm_hub_1, sm_diner_1): 119. PBRify is kept only for 5 effects/glow sprites and one glass
  texture, which are not surfaces.

512 SeedVR2 upscales in all; build/hires holds 587 textures in 783 MB. tex_seedvr2.py now
also limits each model load to six 512x512 textures' worth of pixels (a 2048-wide texture
goes on its own), so no run goes past 10 minutes.

Not packed: microwaveblink and pedlight_flash (animated, 2 frames) and payphone01 (the
game's file size does not match its header); they keep their originals. The PBRify copies
of tile/tilea and laptop2 were removed: they were blocking the author's own pictures for
those two (tex_pack refuses a name with two upscales).

Seen side by side: smooth surfaces (walls, wood, props) keep their design and sharpen;
gritty ones (asphalt, the speckled street bricks, the herringbone crossing, kerbs) come
out smoother, with some cracks drawn in. Not checked in game.

Then, at the author's request, all 108 maps were rebaked with these fixes (two runs, 490 s and
93 s; the earlier bakes removed) and bake_check run again. Against the first check:
maps whose median face is outside 0.6 to 1.6 times 2004's went from 5 to 1
(sp_observatory_2, now 1.74; ramen, medical, bail bonds, Ventrue tower 2 and the end
sequence are in range, sp_genesisdevice_1 1.00); medians now 0.76 to 1.74. Black faces
2,270 to 780 (shadowed 2,103 to 652, no source 163 to 124, styled 3, skybox 1); hot faces
465 to 476; speckles 1,401 to 1,096; nothing clipped. Not checked: why sp_observatory_2
is now brighter, and the 652 shadowed black faces (looked at in a window by no one yet).

## 2026-10-30: More bake causes: func_brush shadows, see-through materials, nodraw faces

Test bakes (into a separate folder, build/tb, since removed; the shipped bakes untouched)
of sp_observatory_2 and the maps with the most black faces found three more causes, all
fixed in casts() in runtime/d3d9/lm_bake.m:

- func_brush entities do cast shadows in this game's compiler. With no brush entity
  casting, sp_observatory_2 came out 1.74 times as bright as 2004; with every func_brush
  casting it is 0.99 to 1.01 (neither its disableshadows 0 nor 1 ones alone are enough).
  Other brush entities (doors, physics boxes, breakables) still cast none; with all of
  them casting the observatory's median face fell to nothing. Elsewhere this changes
  little (la_ventruetower_3: 1 black face to 5).
- Alpha-tested and translucent materials ($alphatest, $translucent in the .vmt, or in the
  material a map's patch material includes) let light through, though the map's texture
  flags often do not mark them (the warrens' grates, METAL/METALBARSA, METAL/WARR_GRATE,
  and glass). New: bl_materials_see_through (bl_props.c, same file search as the props),
  read into bl_bsp_texdata.see_through when the map is loaded with its props;
  bl_bsp_world.model_class holds each brush model's entity class.
- Nodraw faces (0x80) block nothing: under each sewer grate is the grate brush's nodraw
  underside, which covered whole channels.

Test-bake results, black faces (lit in 2004, under a twentieth of that now) before and
after: hw_warrens_4 140 to 0, hw_warrens_3 118 to 3, hw_warrens_1 115 to 3, hw_ash_sewer_1
35 to 8, ch_zhaos_1 32 to 0, ch_hub_1 19 to 13; sp_observatory_2 brightness 1.74 to 1.08.
sm_asylum_1, la_hub_1 and la_ventruetower_3 are unchanged. The shipped bakes do not have
these fixes yet: that needs a rebake of all maps (not run; the author asks for each).
Then, at the author's request, all 108 were rebaked with them (481 s and 83 s; the earlier
bakes removed) and bake_check run again. Every map's median face is now 0.9 to 1.3 times
2004's (none outside 0.6 to 1.6); black faces 780 to 278 (shadowed 652 to 176, no source
124 to 97, styled 3, skybox 2); hot faces 477; speckles 961; nothing clipped. Most black
faces left: sp_giovanni_2b 24, sp_giovanni_2a 23, sp_giovanni_3 19, then 13 or fewer a map.
Not looked at in a window yet.
bl_bsp.h's structs changed, so the game's runtime needs its normal rebuild before it next
runs with these sources.

## 2026-11-01: The padlock rebuilt as a real one

`models/scenery/misc/padlock1` (12 maps) is a jointed model: three bones (`shank`, `body`,
`coll`) and an `open` sequence that swings the shackle out when the lock is picked. The
remodel tools refused every model with more than one bone.

- `tools/mdl_extract.py --jointed` (and `"jointed": true` in a recipe, read by
  `tools/prop_pack.py`) takes such models in their resting pose. Nothing in the renderer
  changed: `prop_remodel.c` already gives each new vertex the bone indices of the nearest
  point of the original and interpolates the weights.
- New `tools/blender/prop_padlock.py` (recipe `tools/props/padlock1.json`, method "build")
  builds the padlock from scratch: an old lever padlock of two iron plates with rounded
  outer edges around a set-in band, five domed rivets each side, a round keyhole boss with
  the keyhole cut through, and a round steel shackle (12 sides) whose legs stand where the
  original's do (x -2.0 and 2.38). The outline is a smooth curve thinned to 0.03 units (40
  points). 1,910 triangles, 1,033 vertices, against the original's 428 and 394.
- Its texture and envmap mask (`padlock1_spec`) are baked in Cycles from procedural
  materials (dark iron and steel, green patina in patches, rust in hollows and spots, worn
  bright edges) into `build/textures/maps/all/models/scenery/misc/padlock1/*-replace.png`,
  1024x1024, packed as BC7 by `tools/tex_pack.py`. The mask is needed because the material
  has `$envmapmask` laid out for the old UVs.
- Every new vertex was checked against the original by the renderer's rule (nearest point
  of the original's triangles, then that triangle's nearest vertex): all 204 shackle points
  land on the original's shackle and all body points on its body. To get there the shackle
  has no rings between the arch and its ends inside the body, the band reaches into the
  plates, and the plates are 0.17 thick.
- Blender's Workbench draws the game's clockwise winding as back faces, so preview renders
  need a copy wound the other way; the remodel itself keeps the game's winding.

Seen in the game (hw_sinbin_1): the log shows `padlock1/0.msh: 428 triangles drawn as 1910`.
Not yet seen: how the shackle looks when it opens.

## 2026-11-01: The door locks and the yellow dumpster rebuilt

**Door locks.** `models/scenery/misc/lock/lock.mdl` and `lock_left.mdl` (39 maps) are the
card-reader lever locks on doors, jointed like the padlock (one bone, `pCube1`, pivots at
the lever's hub).

- New `tools/blender/prop_doorlock.py` (recipes `tools/props/lock.json`, `lock_left.json`)
  builds a steel plate with bevelled edges, a raised card slot, a dark glass reader panel in
  a bezel, the status LED, a round rose, neck and cap at the hub, a lever with rounded
  edges whose end turns back to the door, and a brass key cylinder with a keyway.
  1,884 triangles and 962 vertices each, against the original's 332.
- The LED keeps the game's `lockred` material, with its UVs inside the part of the texture
  the game's red and green skins use, so the lock still turns green when opened.
- The texture is baked once (`lock-replace.png`, 1024x1024) and both models share one UV
  layout: `lock_left` is the same build with the lever mirrored about the hub after the bake.
- Packed: `lock` mesh 0 304 -> 1768 triangles, mesh 1 (`lockred`) 28 -> 116; the same for
  `lock_left`. Not yet seen in the game.

**Yellow dumpster.** `models/scenery/trash/yellowdumpster/yellowdumpster.mdl` (47 placements in
14 maps) was a 164-triangle box with flat cards for wheels.

- New `tools/blender/prop_dumpster.py` (recipe `tools/props/yellowdumpster.json`) builds it
  in the original's place and size: walls with thickness and rounded corners, cut to the
  sloping top, a rounded rim, hollow fork-pocket sleeves at both ends, two ribs and two skid
  rails, and four swivel casters (plate, fork and a 16-sided wheel).
- It keeps the original's three materials. The rusty inside and underside (`rust1_clr`,
  shared with the street trash cans) and the casters (`dumpsterwheel_clr`, shared with the
  green dumpster) take the nearest UVs of the original's faces of the same material. The
  painted outside gets a layout of its own, and the original's paint photo is baked onto it
  (Cycles, selected to active) as `yellowdumpster_clr-replace.png`, 1024x1024. Copying the
  nearest UVs onto the big painted walls stretched the graffiti across them, since each wall
  spans several of the original's UV islands.
- 892 triangles, 488 vertices (paint 136 -> 304, rust 12 -> 204, casters 16 -> 384).
  Not yet seen in the game; the green dumpster (its own texture) is not done.

## 2026-11-01: No light baking while the game runs; dry ground reflects a little

**No light baking in the game.** The author's rule: no light baking of any kind while the game
runs, and no bake runs at all unless asked for.
- **Lightmap rebake:** `lm_bake.m` no longer calls `bl_bake_map` from the game. `bl_rebake_get`
  only reads a bake made ahead of time (`bl_bake_shipped`, `build/lightmaps`, named by game
  folder and map, checked by the map's size and a hash of its BSP header). A map with none
  keeps its own lighting; with HDR on, its own samples still go in at full range. The
  in-game pacing (`bl_bake_world_frame`) and the old `~/Library/Caches` store are gone.
  `tests/bake_maps` can bake maps on the development side; it is not run (the author stopped
  a run and had its 16 files deleted). No bakes exist, so every map shows its own lighting.
- **GI light probes:** `gi_probes.m` no longer captures probes in the game. It only reads
  `build/gi_cache`; a map with none has no GI.

**Dry ground's reflections.** The author showed an alley with a fire and asked for a slight
reflection on the ground, and on the streets under lamps. Only tile, wood and metal had a
share of the screen-space reflections; streets only shone when wet.
- `material_gloss`: dry hard ground (`material_wet` 2: streets, pavements, asphalt,
  concrete) gets `DRY_GROUND_GLOSS` (0.05), so what is on screen (a fire, a lit window)
  shows in it, blurred by its roughness.
- Lamps out of the picture: with Reflections on, `wet_run` also runs dry, and `wet_main`
  gives dry hard ground the wet ground's lamp glints, broad and faint (its own roughness,
  at least 0.35, a dry surface's Fresnel, times `DRY_SHEEN` 0.35). Nothing is darkened.
  The per-draw material class is now set with Reflections on, not only on rain maps.
- **Checked:** builds; one headless run of sm_hub_1 ran with the changed shaders (the start
  is a dialogue close-up, so the street was not in view). **Not checked:** the look, in a
  window.

## 2026-11-01: The street props rebuilt

Following the yellow dumpster, the other common street props are built anew. New
`tools/blender/prop_kit.py` holds the steps the build scripts share: load the extracted
original split by material, give new parts the original's UVs (nearest, or worked out from
the original's own mapping) or bake the original's picture onto new UVs, revolve a profile
with its UVs, and write the remodel in the game's winding.

- **Green dumpster** (`greendumpster`, 38 placements): the yellow one's model at 0.954 times the
  size, so `prop_dumpster.py` takes `"scale"` and builds it the same way, its own paint baked
  to `greendumpster_clr-replace.png`. 164 -> 892 triangles.
- **Ribbed trash can** (`trashcan1_base`, `tools/blender/prop_trashcan.py`): a round tapered wall
  with its fourteen ribs raised exactly under the painted ones (the wall's UVs worked out from
  the angle and height as the original maps them, the ribs placed from the texture's six bars
  per width), a rolled rim and foot ring, the inside and bottom on the original's mappings.
  No new texture. 144 -> 2,650 triangles.
- **Its lid** (`trashcan1_lid`, `prop_trashlid.py`): a dome in two tiers stepping up where the
  texture paints its rings, a rolled edge, a strap handle with rounded edges. 100 -> 1,068.
- **Brass hotel bin** (`fancy_trashcan`, `prop_fancytrash.py`): round, its four hoops raised where
  the texture paints them, a smooth dome and a rolled lip round the opening; each part keeps
  the v of the nearest point of its original piece (`prop_kit.along`). 394 -> 2,944.
- **Newspaper boxes** (`newspaperall`, `prop_newsboxes.py`): each of the three cabinets rebuilt in
  its own frame with rounded edges, raised doors, the window set in and the advert behind a
  recessed frame where the texture paints them, rounded coin boxes and handles. Baked from
  the earlier 2x upscale (moved to `build/props/.../newspaperall-seedvr2.png`, as two upscales of
  one texture are refused) to `newspaperall-replace.png`. 672 -> 2,368.
- **Hydrant** (`hydranta`, `prop_hydrant.py`): the barrel and its six nozzles and caps made round
  in place: each part's axis found (the nozzles' by searching for the direction its points
  fall into the fewest rings), its triangles joined back into quads, the edges round each
  ring split twice and every point set on its ring's circle. The pentagon nuts and the bolts
  stay. The original's texture and UVs are kept. 1,004 -> 2,188.

The concrete bench and the street mailbox were tried with `prop_rebuild.py` (rounded corners
only); the change barely showed, so they were left out. Nothing here is seen in the game yet.

## 2026-11-01: The cafe chair rebuilt

The cafe chair (`chaircafe`, 57 placements, `tools/blender/prop_cafechair.py`) is built anew. Its
frame was seven five- and six-sided tubes with sharp bends. Each tube's rings are now found by
walking in from one open end, one edge at a time. The ring middles give the tube's centre line
and their spread gives its radius. The new tube follows that line, twelve sides round, its
corners cut twice so the bends run smooth. The frame texture runs along it in u and round it
in v, as before. The seat was a 16-sided disc. It is now a round steel tray with a rolled rim,
the dark step, and a padded cushion with a soft edge and a slight crown. Each piece keeps the
original's mapping, so there is no new texture. `prop_kit.revolve` now tells flat rings apart
by radius when it picks a corner's ring. 544 -> 2,708 triangles. The back park bench (`bencha`)
already has real slats and back bars, so it stays as it is. Not seen in the game yet.

## 2026-11-01: The breakable crates rebuilt

The breakable wooden crates (`break_crate`, 74 placements, and `break_crate_small`, 44: the same
model at 0.813 times the size) are built anew by `tools/blender/prop_crate.py`. Each side used
to be one flat panel under a frame. Now each side is a row of separate planks with gaps between
them, and the planks run the way the texture's grain runs. The gaps sit on the darkest lines
across each panel's picture, so they fall on the painted seams. The frame boards are butted at
the corners as a real crate's are: the top and bottom run over the front and back, and those run
over the sides. The cross boards stay where the original has them. Every board has eased edges,
and a solid core underneath means no gap looks through the crate.

New `prop_kit.plane_uvs`: each new face takes the mapping of the nearest original triangle
facing its way, carried across that triangle's plane, so the picture lands as before and
nothing stretches. There is no new texture. Original triangles drawn with far fewer texels than
the rest (thin walls given a few rows of the picture) are not carried across to wider faces.
Without that rule, the board edges picked up the texture's light and red border rows.
240 -> 2,652 triangles each. Not seen in the game yet.

## 2026-11-01: Surface depth (screen-space displacement), step 1: Santa Monica's brick walls

The author wants walls and paving with real depth: bricks that stand out past a wall's edge
and hide the mortar beside them when seen from the side. That is screen-space displacement
(SSDM), new on the Enhanced tab as **Surface Depth** (`BL_SURFACE_DEPTH`, default on).
- **Height maps for the brick walls.** `tex_chord.py --heights --only <names>` now also
  makes height maps for walls named exactly. Chord's bumps blur bricks and mortar together
  on small brick, so the brick folder's come from the picture (`height_from_bricks`). The
  joints are found as thin lines, lighter or darker than the bricks, whichever repeats more
  strongly row by row. Mortar is low, brick edges are a little rounded, and a fifth of the
  height is Chord's. These were made from the upscale, so they are crisper: sm_hub_1's
  building1door, floora, gangwlla, sewwllb and building/labldgbs09 (stone blocks, from
  Chord's bumps), and sm_pawnshop_1's galbrcka, galintwndwa, wlla, wllar, wllb and wllbr.
  All were baked with `tex_bake_maps.sh`. These walls now also get the existing parallax.
  sm_asylum_1's doora was remade from its bumps, as before. The 22 brick textures in
  sp_tutorial_1's folder have no Chord maps and were left out.
- **What the surfaces write.** Variant surface 2 adds `[[color(4)]]` (`disp_texture`,
  RGBA16F): the facing from the slope, and how far the surface stands out. That is the
  height map where the parallax ended, times `BL_SSDM_WALL` (1.5 world units) or
  `BL_SSDM_GROUND` (0.75), faded with the parallax's distance. It is attached with the
  surfaces' facing (`enc_disp`, `pipe_key.disp`, the clear pipeline's bit 3).
- **The pass** (`ssdm_run`, first in `post_run`):
  - `ssdm_scatter` pushes each pixel out along its facing as a column, and offers its
    colour to every pixel the column crosses on screen. Each offer is depth and source
    offset packed in 32 bits, and an atomic min keeps the nearest.
  - `ssdm_main` writes the winner's colour and depth over the picture, so the occlusion,
    haze, depth of field and the scaler's motion all see the relief.
  - Columns are kept within 24 pixels.
  - The relief casts no shadows of its own.
- `tests/shader_test.m` no longer sets the removed `base` variant field (it did not
  build), and its lightmap variant is surface 2. It compiles 7184 variants, none failed.
  The SSDM shader compiles with `xcrun metal`. Runtime builds, boot links, runtime_unit
  87 of 87 and objects_unit 2 of 2.
- Not verified in game.

## 2026-11-01: The palm tree rebuilt

The street palm tree (`palmtree`, 143 placements over 17 maps, `tools/blender/prop_palm.py`) is
rebuilt. It is jointed: the trunk is bone 0 and each of the nine fronds has its own bone, so
it sways in the wind. Each new point takes the bones of the original's nearest point, so every
new frond stays close over its own original. No fronds are added, because a frond between
two others would be torn between their bones. Each frond's flat card is fitted as a surface
(a cubic spine and a quadratic sideways direction along the leaf picture's v). It is laid out
again on a finer grid, its sides raised into a shallow V that dips towards the leaflets' tips,
and it keeps the picture's own UVs. The trunk used to be three straight runs with kinks between
them. It is rebuilt through the original's four rings of twelve points, Catmull-Rom between
them, with its texture tiling as before. The foot and the crown are kept. 489 -> 1,398
triangles.

Also tried and left out: the police car with the bodies smoothed (`prop_soft.py`). It barely
changed and warped the roof number. The street lamps (`streetlight`, `lamppost`) were already
reworked earlier and look right. Not seen in the game yet.

## 2026-11-01: The haven's television rebuilt

The Santa Monica haven's TV (`tvmodern`, `tools/blender/prop_tv.py`) is rebuilt as a real set.
Earlier remodels of the haven's furniture only smoothed it; from now on, props the player sees
close up get real parts instead. The TV now has:

- a bezel with rounded edges and a sloped lip round the screen;
- curved glass set in behind the lip;
- a chin that bows out, with a power button in its ring and a small light, both where the
  texture paints them;
- a parting line between the bezel and the back cover;
- a back cover lofted through sections sliced from the original, tapering to the tube's
  neck, with an inset back plate and a recessed connector panel;
- a plinth on four rubber feet.

In the haven a `func_monitor` (`tv_screen`) plays the news over the screen. So the glass's
middle sits on the old screen's plane and its edges curve back: nothing stands in front of the
old plane. Every face takes the mapping of the nearest original face (`plane_uvs`). 142 ->
2,532 triangles. `prop_render.py` now takes `PROP_VIEWS` (azimuth,elevation pairs) and
`PROP_SIZE`, for props that face away from the default camera.

The small crate was rebuilt with the turning `plane_uvs`, like the big one. Both crates and
the TV are packed (348 meshes, 0 refused). Not seen in the game yet.

## 2026-11-01: The haven's laptop and coffee table rebuilt

The Santa Monica haven has no desk: its computer is Carson's laptop (`laptop2clean`, a
`prop_hacking`) on the coffee table. The executive desk, office chair and CRT monitor in that
map belong to the news studio set that the TV camera films.

**Laptop** (`tools/blender/prop_laptop.py`, jointed: the base, the lid and the latch are its
bones).
- Real keys stand in a recessed keyboard. There are 90 of them, found in the deck's picture:
  rows by the share of keycap pixels across, then keys along each row. Each key is set out
  through the deck's fitted mapping, so it stands on its own picture.
- The touchpad is sunk into the palm rest, and its round button stands proud.
- The speaker grille's three slots are cut in, and the quick-launch strip is raised.
- Hinge barrels sit where the texture paints their covers.
- The base has rounded edges and stands on rubber feet.
- The lid is a wedge, thicker at the hinge, with its inner face, back and screen each fitted
  as a plane. The screen is set 0.14 into the bezel. The bezel takes the inner face's own
  picture, fitted directly, because the original's thin bezel strips are below the density
  bar of `plane_uvs`. The latch is kept as it was. 200 -> 1,924 triangles.

**Coffee table** (`tools/blender/prop_coffeetable.py`).
- The frame is square tubing with rounded corners, swept along the original's top rectangle
  and the two upturned U ends.
- The shelf's rails are round.
- The twelve slats were flat planes with no thickness; they are now real bars lying on the
  rails.
- There is a rubber glide under each leg.
- 726 -> 2,664 triangles.

Both packed (350 meshes, 0 refused). Not seen in the game yet.

## 2026-11-01: Surface depth, step 2: relief shadows, mortar shading, more walls

Follows step 1 (Surface Depth option, screen-space displacement on Santa Monica's brick
walls and roads). All of this is part of the same option; nothing changes with it off.

- Relief shadows: `ps_surface` marches the height map 10 steps towards the light, in the
  surface's plane, and darkens what the relief hides (`BL_SSDM_SHADE`, 0.6). The light's
  direction is the rebake's own (`_lmd`, Source's three bump directions) where the map has
  it, else the frame's lights weighted by how much each lights the pixel. Fades out with
  distance like the displacement.
- Mortar shading: displaced walls (not the ground) get the cavity term at 0.35
  (`BL_SSDM_CAVITY`); rock keeps its 1.
- Posters, decals and smoke drawn over a displaced wall stay flat: alpha-blended draws write
  only alpha into the displacement target (`disp_alpha` variant, pipeline `disp` 3: colour
  kept, alpha scaled by 1 - source alpha), so a poster cuts the wall's displacement under
  it instead of floating off the bricks.
- Height maps for 37 more walls: 22 sp_tutorial_1 brick walls (from their pictures' joints)
  and 15 Santa Monica stone walls (from their normals). `lawwlla`, `columna` and `wllkt`
  were made and dropped: a blown-out patch and smeared bands. Brick height maps now keep
  only joints that run along rows or down columns (`line_open` in `tex_chord.py`), which
  removes the grime specks that would have shown as pock marks; all 32 brick maps were
  remade with it (asylum `doora` stays on the normals method).
- `tests/shader_test.m` covers the new variants: 7184/7184. runtime_unit 87/87.

Not seen in the game yet.

## 2026-11-01: Surface depth, step 3: flat stone faces, softer relief shadows

From the author's first look (a Santa Monica stone wall): the stones stood out, but their
faces looked melted and rippled, and the wall was too dark.

- Stone walls' height maps now come from `height_from_stones` (`tools/tex_chord.py`), not
  the plain normals integration: joints are where the height is below its middle, kept only
  where they run as lines (rows, columns, 45 degrees for arches, `line_open` now takes a
  diagonal), so each stone's face is flat with its edges rounded a pixel and an eighth of
  fine grit. `--heights` uses it for the stone folder. Remade: sm_pawnshop_1 apawlla,
  apawndwa, apawndwb, gal, galarch, galb, galdoor, galdoorb, galwndwa, galwndwb and
  sm_beachhouse_1 warewllh. Trims (conftrima, giotrimd, lbtrima) and apadra stay on the
  normals method: their mouldings aren't stones.
- Relief shadows are softer: a part in the way darkens less the further along the ray it
  is (a penumbra), and less when only a little higher than the ray; walls' shadows are 0.7
  of `BL_SSDM_SHADE` (the ground keeps all of it).
- shader_test 7184/7184, runtime_unit 87/87.

Not seen in the game yet.
- Later the same day: the author's second look was at the asylum's grey block wall,
  `stone/wlla`, still rippled. Its height map (sm_asylum_1, from 2026-10-26) predates the
  surface depth; remade with `height_from_stones`. The sm_pawnshop_1 and sp_tutorial_1
  `stone/wlla_h.png` have no normal map beside them, so the renderer doesn't use them.

## 2026-11-01: Surface depth, step 4: plaster, concrete and tiles

The author picked five improvements; this is the first (the others, in order: puddles,
rounded edges, neon light, lamp light shapes).

- `height_from_plaster` (`tools/tex_chord.py`): from the Chord normals, the wall itself
  flat, what is clearly raised or sunk (window frames, panels, mouldings) kept, and of the
  finer detail only cracks, chips and holes, sunk. Plaster's lumps and swells are left out:
  under the surface depth they stand up as a melted wall (as stone did, step 3).
- Tiles from their joints (`height_from_bricks`, new `min_score`): only where the rows
  repeat clearly (score 12); patterned or stained tiles are left out.
- Wood is left out: Chord's bumps don't hold the boards' joints (tried: blotches and
  grain grooves), so wood floors would come out blotchy.
- Made 145, checked all on contact sheets, and kept 100. The 45 dropped were
  pock-marked or streaky (grimy concrete, ceilings, sewer bases, patterned floors). Two of
  those, sm_asylum_1 `concrete/wllb` and sm_pier_1 `plaster/giocryptwllb`, had normals-made
  height maps from 2026-10-26, which were put back as they were. The other 2026-10-26 ones
  in these folders (asylum `asceilinga`, `aswllc`, `pillara`, `wlla`, `wllb`, `tilea`) were
  remade with the new methods.
- No code change; `tex_bake_maps.sh` baked 102.

Not seen in the game yet.

## 2026-11-01: Puddles in any map

The second of the author's five picks: puddles that stay, as after rain earlier in the night.

- New option "Puddles" (`BL_PUDDLES`, Enhanced tab, Surfaces column, default on). The
  rain effects' pass (`wet_main`) now runs in every map, not just those that rain:
  `wet_on` is the pass, `wet_rains` the rain. On open, flat, hard ground (material_wet's 2,
  under the sky by the existing height-map cover test), the lowest patches of the rain's
  own slow noise (above 0.68, against 0.6 in the rain, so fewer) and the deepest cracks and
  potholes where it lets them hold water are puddles: flat, smooth, reflecting through the
  screen-space reflections, with the lamps' glints. Each has a damp rim (half wet); the
  ground between stays dry. In a map that rains they stay once the rest has dried.
- The wet_source MSL compiled with Metal's runtime compiler (the command-line toolchain is
  not installed). runtime_unit 87/87.
- The box sits at 576,365, one row under Surface Depth: not yet seen on the options page.

Not seen in the game yet.
- Later the same day: the author doesn't want a new menu setting for every change. The
  Puddles box is gone; the puddles come with Rain Effects (`BL_WET`), whose description
  now says so. `BL_PUDDLES` is no more.
- Removed again, at the author's word: the puddles in any map looked randomly placed and
  shimmered under the TAA. The rain effects are back exactly as before this entry (puddles
  only where it rains).

## 2026-11-01: Rounded edges

The third of the author's picks: the brushes' razor-sharp outside corners (walls, steps,
window frames) rounded on the screen. No new menu box (the author's rule): it comes with
Surface Depth, whose description now says so.

- `bevel_run` (new "rounded edges" section in metal_render.m), in post_run just before
  `ssdm_run`, from the surface depth's facing target (each surface's facing from its
  slope). Each pixel looks up to BEVEL_R (1.5) world units away, at most 10 pixels, in eight
  directions for another face turned more than about 40 degrees that joins it with no gap
  and falls away behind its plane: an outside corner only (inside corners, contact edges
  and things in front of others are left alone). Within that distance its colour goes
  halfway towards the other face's, read from as far across the edge, so the step becomes
  a smooth turn, and nearest the edge it brightens by up to 18%, a thin line of light. It
  fades out where BEVEL_R is under two pixels.
- The MSL compiled with Metal's runtime compiler. runtime_unit 87/87.

Not seen in the game yet.

## 2026-11-01: The haven's sofa and chairs rebuilt

- `tools/blender/prop_hotelchair.py` (recipe tools/props/chairfancyhotel.json, method build):
  the chair as a real one. The back posts are lofted through measured sections and lean
  back. The crest rail is swept along a serpentine top, its ends rounded. The front legs
  taper. There are four seat rails. The seat cushion is crowned over a rounded trapezoid,
  with piping round it. The shield back cushion is domed forward, with piping round it.
  The wood grain runs along each piece and is kept clear of the texture's carved strip and
  of the floor showing at its bottom. 406 -> 2,544 triangles.
- `tools/blender/prop_couch.py` (recipe tools/props/couchfancyhotel.json, now method build,
  replacing the soft one):
  - Side frames: the sabre-legged frames are cut from 1.66 plank along the original's
    outline, with the curves eased and the edges chamfered. Each scroll has a turned boss.
  - Crest rail: the frames' top section is moulded round and swept across, its top arched.
  - Front legs: tapering square posts stand in brass sabots, with a ring under each die and
    a rosette on every die. The corner legs carry a second rosette on their outer side.
    The corner legs now reach the floor (the original's stop 0.8 short).
  - Rails: eased boards, with a bead under the front rail. The long rails are in halves,
    because the original maps each half on its own; one board would run into photo junk.
  - Bolsters: round, with ends gathered in pleats to a button and piping round each end.
  - Seat: crowned, its front rolled over to an edge with piping along it, and rolling down
    at the ends under the bolsters.
  - Back: upholstered, its sides tucked into the frames, with piping under the crest and
    down both sides.
  - Fabric mapping: plane projections fitted from the original's faces. The bolsters wrap
    three repeats round.
  - Kept from the original: the back's rear panel and the arms' outer panels. Their
    imported normals are cleared, because they came across reversed.
  - 940 -> 4,858 triangles.
- Packed with prop_pack (350 meshes, 0 refused). Not seen in the game yet.

## 2026-11-01: Surface depth's on-screen push and relief shadows removed

The surface depth's push (ssdm_run: each pixel pushed out along its facing on the screen,
as columns scattered with an atomic min) flickered as the camera moved. First, dashed
lines in a grid around the middle of the screen, from holes where neighbouring pushed tops
landed over a pixel apart. Then the edges of doors, lamp posts and walls fizzled and
smeared, as the columns pushed past a silhouette changed from frame to frame. Three
attempts (unrounded depth, colour read between pixels, tops joined to their neighbours')
cured the grid but not the edges, which can't be steadied with a forward scatter on a
jittered picture. The push is gone: no scatter, no height in [[color(4)]] (only the facing,
for the rounded edges), no BL_SSDM_WALL or BL_SSDM_GROUND. The relief's own shadows
(ps_surface, p.shade, BL_SSDM_SHADE) are gone too: the author found their lines along the
floor's seams ugly. Surface Depth is now the rounded edges and the walls' darker mortar
(BL_SSDM_CAVITY); the bricks' depth is the parallax's, which is unchanged. The menu's
description says so. shader_test 5388/5388.

## 2026-11-01: Moving objects' own motion for the upscalers

Only characters had their own motion vectors (2026-10-28); everything else had the
camera's, so a swinging door, a rising lift or any other moving prop left a ghost trail
behind it under MetalFX. Now every world view draw with a vertex shader is noted
(`BLMotionDraw`, no longer only skinned ones). A rigid draw is drawn again in `motion_run`
only when its model matrix changed since last frame (`motion_moved`): the matrix is taken
from its constants as model-view-projection (c4..c7) times the inverse of the
view-projection (c8..c11), in doubles, so brushes and props that use c4..c7 alone are
covered too. Moved means turned by more than 1e-3 in any rotation element or shifted more
than 0.1 units, and under 64 units (another copy of the model). What stands still keeps
the camera's motion as before. The log says "[metal] TAA: moving objects' own motion, N
draws" the first time one is drawn. The motion variant of all 860 dumped vertex shaders
compiles. Not seen in the game yet.

## 2026-11-01: The haven's bedside tables rebuilt

The bedside table (`models/scenery/furniture/nightstandhotel`, five in sm_apartment_1) is now
built new by `tools/blender/prop_nightstand.py` (recipe switched to `"method": "build"`).

- The top's edge is moulded: a rounded lip, a shadow groove, a real row of beads in a groove
  (the original paints them on a flat edge), and a fascia under them. The beads are mapped onto
  the painted bead row, one painted bead on each, so the colour matches the shape.
- The case has rounded corners, a small round at its foot and a cove up under the top.
- The drawer front sits proud with eased edges and a low raised field; the knobs are turned
  (rose, neck, domed mushroom head).
- The legs have eased arrises and taper on their inner faces below the shelf.
- The shelf is a frame of rails with rebated end rails, and the slats are real bars lying in
  the rebates (the original's are flat planes).
- The original's big faces (top, case, drawer) are drawn with fewer texels than its legs and
  slats, so prop_kit's density filter skipped them and the slats' mapping was stretched over
  the top. This script lets every original face count, since each new face lies on the one
  it should take its picture from.
- 350 -> 5,904 triangles (the beads are about 3,500 of them). Packed with prop_pack.
  Not seen in the game yet.

## 2026-11-01: The haven's desk rebuilt

The executive desk (`models/scenery/furniture/desk_executive`, sm_apartment_1) is now built new
by `tools/blender/prop_desk.py` (recipe switched to `"method": "build"`).

- The top's edge is moulded with smooth curves (a round at the foot, a cove, a round back out,
  a lip rounded onto the top) where the original has flat facets.
- The plinth has a shadow gap at the floor and an ogee along its top, following its plan round
  the knee.
- The drawer fronts have eased edges, a moulded frame and a sunk panel; the bail pulls are
  brass bars bowed out between oval roses.
- The columns at the back corners are turned: base disc, torus, swelling lower shaft narrowing
  to a collar, upper shaft, capital (the original's are six-sided).
- The backs of both pedestals and the knee panel carry raised panels: a frame with its edge
  eased, a small step, the field's bevel rising to the flat.
- Every original face is allowed in the mapping (as for the bedside table).
- 1,412 -> 8,868 triangles (wood 3,444, drawers 2,472, brass 2,952). Packed with prop_pack.
  Not seen in the game yet.

## 2026-11-01: The haven's wardrobe rebuilt

`tools/blender/prop_armoire.py` builds `models/scenery/furniture/armoire/armoire` anew (recipe
`tools/props/armoire.json`, method "build"). The original paints the doors, panels and carving
on one flat front. Now:
- The doors stand proud of the case, each a frame round a veneered panel with an arched head
  and a stepped moulding down to the panel.
- The carved spandrels over the arches and the scrolls in the panels' lower corners are raised
  from the wood; an astragal covers the doors' meeting edges; a turned knob on each door.
- The cornice and the waist are moulded round the case; the crest has ogee shoulders under a
  bullnosed cap; the apron's scalloped edge is rounded over and its cartouche raised.
- The original's turned legs and stretcher are kept (their imported normals cleared, as they
  came across backwards).

2,208 -> 7,934 triangles. Checked in close-up renders. Packed with prop_pack. Not seen in the
game yet.

## 2026-11-01: The rebuilt props slimmed

Every prop built by a `tools/blender/prop_*.py` script through `prop_kit.finish` now has its
flat areas merged before it is cut into triangles: faces lying in one plane (within half a
degree) with one unbroken mapping become one, and points along straight edges are dropped. The
shapes and pictures are unchanged. On top of that the densest curves were cut down where the
difference can't be seen:
- bedside table: beads of three rings, not four; 10-sided knobs; corners of two steps
- desk: 12-sided columns, 8-sided roses, 6-sided bail wires; corners of two steps
- wardrobe: 10-sided knobs; the apron's edge eased once, not twice; fewer rings in the scrolls
  and the cartouche; corners of two steps

| prop | before | after |
|---|---|---|
| desk_executive | 8,868 | 6,648 |
| armoire | 7,934 | 6,682 |
| nightstandhotel | 5,904 | 4,560 |
| couchfancyhotel | 4,858 | 4,101 |
| fancy_trashcan | 2,944 | 2,428 |
| chaircafe | 2,708 | 2,186 |
| trashcan1_base | 2,650 | 2,310 |
| chairfancyhotel | 2,544 | 2,050 |
| tvmodern | 2,532 | 2,162 |
| palmtree | 1,398 | 1,202 |
| trashcan1_lid | 1,068 | 986 |

The crates, coffee table, news boxes, laptop and hydrant barely changed: almost every face of
theirs has its own mapping. The dumpsters, door locks and padlock have their own writers and
were already sized by tolerance. Bedside table and desk checked in renders. Packed with
prop_pack. Not seen in the game yet.

## 2026-11-01: Reactive mask for the MetalFX scaler

See-through world draws (smoke, sparks, glows, the sprites added on with ONE or SRCALPHA onto ONE, and SRCALPHA/INVSRCALPHA draws that write no depth) now mark how much of each pixel they cover in an R8 reactive mask (`reactive_texture` in metal_render.m, colour attachment 5 of the world view's passes, keeping the most of any draw over a pixel), which MetalFX reads as `reactiveMaskTexture`. They move with nothing the motion vectors say, so the scaler used to blend them with its history and left blotches and trails in them; now it takes those pixels more from the current frame. The value is 0.9 times the draw's alpha, its brightness, or both (shader variant `reactive`). Lightmapped surfaces (decals, posters, glass in the map's walls) and characters and their hair are left out, since they stay put and keep their anti-aliasing. FSR 4 takes no mask, so the mask is only drawn with MetalFX (and with None, which is MetalFX at the resolution itself). Shaders without the variant are unchanged, so the macOS shader cache still holds them. All 304 pixel shader variants with the mask compile.

## 2026-11-01: The haven's table lamp rebuilt

`tools/blender/prop_lamp.py` builds `models/scenery/furniture/lampfancyhotel/lampfancyhotel` anew
(recipe `tools/props/lampfancyhotel.json`, method "build"):
- the painted vase turned smooth on a moulded foot, with a rolled brass collar over its mouth;
- the socket as a shell with a groove and a rolled rim on a nut, its turn key on a stem; the
  bulb rounded with its screw cap;
- the shade given a wall's thickness and a rolled binding round both edges (the original is two
  bare cones);
- a brass harp holding the shade (the original's hangs on nothing): a saddle under the socket,
  arms round the bulb, a washer, a turned finial and three spokes to the shade's top ring.

The vase, foot, collar and shade keep the original's mappings exactly; the harp takes the brass
strip. 610 -> 3,912 triangles. Checked in renders from above and below. Packed with
prop_pack. Not seen in the game yet.

## 2026-11-02: The fluted column and the slatted street bin rebuilt

`tools/blender/prop_column.py` builds `models/scenery/structural/pillara/pillara` (the columns
outside the Asylum) anew. The original is a thirteen-sided tube flaring in a plain cone at each
end, its flutes only painted. Now:
- the shaft has fifteen real flutes between fillets, lined up with the painted ones (five to the
  picture's width, wrapped three times round), each ending in a rounded stop;
- the base is a plinth, two tori and a scotia rising in a cove to the shaft;
- the capital is an astragal, a neck, an ovolo and an abacus.

78 -> 3,794 triangles.

`tools/blender/prop_piertrash.py` builds `models/scenery/street/piertrash/piertrash` (the blue
bin outside the Asylum) anew. The original paints the gaps on a solid fourteen-sided wall and
cuts the top's gaps out of its picture. Now:
- the can is 32 real slats between a foot band and a head band, the bag inside showing through
  the gaps;
- the flared top is 32 real slats on the same lines, up to a rolled rim;
- the bag is the original's, kept as it is.

248 -> 3,416 triangles.

Both keep the original's mappings, so replacement pictures of the same layout still fit. Both
checked in renders. Packed with prop_pack. Not seen in the game yet.

## 2026-11-02: Moving objects' motion: solid draws only, matched to the nearest

The moving-objects motion (2026-11-01) gave ghosting far worse than before in the Asylum, where dancers stand in the stage's light beams, with motion blur on. Two faults. See-through rigid draws (the beams, glows) were redrawn into the motion vectors too, though they own no depth, so where a beam's surface passed through a dancer or the floor it wrote its own motion there. And rigid draws were paired with last frame's by "the nth draw of the same model", but identical props and beams are drawn in another order as the view changes, so one took another's place and got a false motion up to 64 units. Both fed MetalFX and the motion blur. Now a rigid draw is only noted when it is not blended and writes depth, and it is matched to the nearest of last frame's draws of its model (`rigid_seen`, `rigid_last`). Skinned draws are unchanged.

## 2026-11-02: Motion blur moved after the temporal scaler

Moving things still left trails of copies behind them with motion blur on. The blur ran before the scaler (MetalFX or FSR 4), so its smear lay over still pixels whose motion vectors said nothing moved there, and the scaler kept that smear in its history frame after frame. The blur now runs on the scaler's result (`taa_out`, in taa_resolve), before the sharpening copy, view model and HUD. Its motion is still worked out at the world view's size (from `taa_mv` and `taa_z`) and the blur is drawn at the picture's size (`mblur_params` out and ratio), so it looks the same with or without upscaling. The motion blur shader compiles.

## 2026-11-02: Reactive mask taken out again

With the reactive mask (2026-11-01) the ghosting behind moving characters got far worse, worst where they stood in the Asylum's stage beams, which the mask covered. It stayed after the two motion fixes and with motion blur off. So the mask is gone again: no colour attachment 5, no shader variant `reactive`, no `reactiveMaskTexture` handed to MetalFX. The other changes stay: moving objects' motion (solid draws, nearest match) and the motion blur after the scaler.

## 2026-11-02: The scaler's input made safe, and logged

Black blotches with ghost trails at Jeanette's feet and on the closing lift door. A colour that is not finite (or below 0) in MetalFX's input spreads through its history as such a blotch, and this renderer has made non-finite pixels before (the haze, the gather). The world view now goes into the scaler's input through `taa_clean` (taa_source) instead of a plain copy: not finite becomes black, below 0 becomes 0, and the top is held at what a half float stores. The own-motion pass discards a motion that is not finite. Every 100 frames through the scaler the log says how many input pixels were not finite or below 0, and how many draws a frame got their own motion (and how many of those were moving objects), to show what MetalFX is given. The shaders compile.

## 2026-11-02: Below-zero colours are HDR's; BL_TAA_DUMP

The count from `taa_clean` found millions of input pixels below 0 every 100 frames and none not finite. Those are not faults: with HDR the tone map writes the colours outside sRGB as negative values on purpose (post_apply's clamp to -1). So `taa_clean` now keeps them down to -1, as the tone map gives them, and only makes non-finite pixels black; the log counts those alone. Clamping them to 0 had dulled the stage lights' colours and did not help the ghosting. New: BL_TAA_DUMP=n writes every nth scaler frame's input, motion (`taa_mv_show`: grey none, 16 pixels to full red or green) and result to BL_DUMP_DIR, over the oldest of 80 slots, to see where the ghosting comes from.

### 2026-11-02 — The trails behind moving things were the occlusion's, not the scaler's

The BL_TAA_DUMP capture of Jeanette walking into the Asylum lift showed the scaler's output
matching its input almost everywhere (a few hundred pixels of 2 million differ much); the
dark smears behind her boots and the streak down her leg were already in the input. They
came from the ambient occlusion's own blend with last frame's (ao_history): it keeps 90% of
last frame's, followed along the motion vectors, within a range widened by the occlusion's
noise. The occlusion a moving foot or door casts goes with it while the floor or wall under
it follows only the camera, so last frame's stayed behind for about ten frames. Now, where a
neighbour's motion (16 taps, 3 and 8 half-resolution pixels out) differs from the pixel's by
more than a quarter of a pixel, the range is this frame's 3x3 alone and this frame's weighs
up to 0.5. Where no motion differs (a still scene, a turning camera) the blend is as before.

### 2026-11-02 — Live lamps on the Asylum street (sm_hub_1), step 1

On sm_hub_1, the street lamps now light the surfaces near the camera live, pixel by pixel,
and cast sharp shadows. Before, all of their light was baked. The map gets a second bake
(`bake_maps -l`, `Unofficial_Patch.sm_hub_1.bsp.live.bake`, 22 s), made once on the
development side, never in play. It leaves out each lamp's light within its reach:
`bl_bake_live_reach` is where the light falls to 0.02, capped by the lamp's radius. The light
fades back in over the last quarter of that reach, and the left-out light still bounces.
626 of the map's 666 point and spot lamps are lit live this way.

The renderer (metal_render.m, the live lamps; d3d9_shader.c `bl_lightmap_live`, variant
`live`) adds that light back per pixel. It uses the bake's own lamps, falloff, spot cones and
bump directions, so the brightness matches the old bake. It now follows each surface's normal
and bumps, though, and the lamps' shadows are no longer blurred into luxels.

- **Shadows.** Each lamp has six views (R16F, 384 texels across, BL_LIVE_RES). They hold the
  distance to the nearest caster: the map's faces as the bake has them, plus the props, with
  the lamp's own fittings left out. Views are drawn once and kept. At most 24 lamps get new
  views each frame, out of 160 slots.
- **The live zone.** Within 1200 units of the camera (BL_LIVE_ZONE), surfaces use the live
  bake plus the live light. Beyond that they use the full bake, blended over the zone's last
  quarter. The zone shrinks so that every lamp it needs has its views ready, so no light is
  ever missing. On a fresh map the zone grows outward as the views are drawn.
- **Props' shadows.** The object shadows the props cast give way to these on live maps; their
  views still shade the haze.
- **Unchanged.** Characters keep the game's own lighting. Other maps have no live bake and
  are unchanged.

BL_LIVE_LAMPS=0 turns all of this off (for debugging). shader_test now also compiles the
live variant (8082 compiled, 0 failed).

Not yet verified: seen in a window.

### 2026-11-02 — Live lamps made cheaper

In the first window run the frame rate dropped a lot. The cause was the per-pixel loop: every
lit pixel looked at every lamp near the camera, up to 160 of them. On sm_hub_1 only about 5
lamps reach any one spot, 20 at most (a 626-lamp survey: reaches of 128 to 935 units, median
192).

- **The lamp grid.** Each frame, a grid of 24 x 24 x 24 cells round the camera (the zone plus
  128 units) lists which lamps reach each cell. A pixel now looks only at its own cell's lamps
  (buffer 8, `bl_lg`).
- **The shadow views.** They draw only the casters near their lamp. The map's faces and the
  props are each sorted once, when the map opens, into runs 384 units across, each with its
  own bounds. A lamp's views draw only the runs within its reach (`live_chunks`).
- **New views per frame.** At most 6 lamps get new views each frame, down from 24.

shader_test: 8082 compiled, 0 failed. Not yet verified in a window.

### 2026-11-02 — Live lamps timed

Headless runs on sm_hub_1 at the start point, 1920x1080, BL_GPU_STATS=2.

- **Scene pass.** About 8.4 ms with BL_LIVE_LAMPS=0 and about 17.6 ms with the live lamps on;
  the other passes are unchanged. Total GPU time per frame goes from about 21.5 to about 30.7 ms.
- **Where the extra time goes.** A temporary switch timed the parts:
  - The live shader with no pixel lit live: about 11 ms.
  - Live pixels without the lamps' light: about 13 ms.
  - Everything on: about 17.7 ms.

  So the lamp loop itself costs about 4.6 ms, even though a pixel's grid cell holds only about
  2.6 lamps on average (10 at most).
- **No effect on the time.** Two changes were kept but left the time much the same:
  - Tighter culling: the exact distance to each cell, and spot cones.
  - Rewriting the shader without local arrays.
- **Also kept.** The shadow test now reads only the middle four texels where they agree.

The live lamps add mostly sharper shadow edges over the scale-4 bake, which already holds the
same lamps.

### 2026-11-02 — Live lamps taken out

The author saw little visual gain from the live lamps for the frame rate they cost, so they are
gone entirely: the live bake, the `live` shader variant, the views, the lamp grid and the
casters. The baked lighting on every map is as it was before them. `bake_maps` no longer
takes `-l`. The helpers that only the live lamps used are back to private in lm_bake.m
(`mirrored`, `casts`, `bake_lights`) or removed (`bl_bake_face_normals`,
`bl_bake_live_reach`). The props' object shadows have their usual strength on every map again.
The sm_hub_1 live bake file was deleted from build/lightmaps.

shader_test: 7184 compiled, 0 failed. Not yet seen in a window.

### 2026-11-02 — Real light in the bake, step 1 (sm_hub_1)

Goal: a less flat street. A survey of sm_hub_1's 666 lamps, all already falling off with the
square of distance, found two 2004 habits behind the even look:

- **Hard edges.** vrad cuts each lamp off at its radius (128 to 512 units), which ends every
  pool of light in a sharp ring. Now a point or spot lamp reaches twice its radius and fades
  out smoothly over it, (1 - x^4)^2 (`BAKE_REACH`).
- **Blue fill lights.** 195 dim blue or cyan lamps, about 28% of the map's light, were put in
  by hand to stand for light bounced round the night street, because vrad's own bounce was
  weak. The bake's three bounces give that light for real, so the blue lamps are turned down
  to 35% (`BAKE_FILL_COOL`).

Only sm_hub_1 was baked again (22 s). The other maps keep their bakes until this is approved.
Over the whole map, the mean light went from 0.158 to 0.150 and blue over red from 0.69 to
0.55. The old bake was kept outside the repository, to put back if the author prefers it.

Not yet seen in a window.

### 2026-11-02 — Real light in the bake, step 2: blue fill off (sm_hub_1)

The author saw no difference from step 1 in a window. `BAKE_FILL_COOL` is now 0: the dim blue
fill lights are left out of the bake entirely, and only its own bounces light the shade.
sm_hub_1 was baked again (21 s); the other maps are untouched.

Checked headless on the author's street save (`+load autosave01`, frame 900, through the
Asylum's archway), before and after: the archway's stone, lit bright blue before, is now
dark, with a faint teal from the neon windows' bounce. The lamp-lit street beyond looks
the same. The pictures are in `build/relight/` (game-derived, not committed). Both earlier
bakes are kept outside the repository. Not yet seen in a window.

2026-11-02, later: the author objected that the light above the Asylum doors is real (step 2 cut every bluish light, real fixtures included). The original bake was put back; the street is as it was before step 1.

## 2026-11-02 — Radiance cascades, tried on sm_hub_1 (BL_RC, off by default)

Real-time traced light, by radiance cascades (metal_render.m, "radiance cascades"; lm_bake.m,
bl_trace_build): screen-space probes with world-space hardware rays through the map, 6
cascades, the same rays every frame (no noise, nothing settles). The map's surfaces for
rays are built from the shipped bake as the map opens (no light is worked out).

Tried three ways, each checked headless on the author's street save (`+load autosave01`,
frame 900):
1. Lamps traced as glowing balls, in place of the bake's light. Blotchy (a small lamp falls
   between a cascade's rays), and where right it only repeats the bake, which already has
   these lamps with ray-traced shadows. Dropped.
2. Only what the bake leaves out: surfaces that glow (materials drawn unlit or lit from
   within: signs, lit windows), their light added onto what it falls on. The world's 139
   glowing faces and the static props' glowing meshes (76,232 triangles, read from the
   models with their texture coordinates, bl_props_glow) with small copies of their 50
   textures read from the game files (bl_glow_read), so each glows its real colour where
   its texture's alpha says.
3. Result: works, but from the save's spot there is almost no glowing surface near enough
   to show; the picture is all but the same as before. Not a visible improvement.

Left in, off by default (`BL_RC=1`, `BL_RC=show` for the traced light alone, `BL_RC_GLOW`
its strength). Not seen in a window. Material flags gained the glow kind and base texture
(bl_materials_see_through, texdata glow / texture / glow_texture).

## 2026-11-02 — Real light in the bake, step 3: stronger lamps, every fixture kept (sm_hub_1)

Step 2 cut every bluish light, the real lamp over the Asylum's doors with them. Now a light
is told apart by whether there is anything there to give it off (bl_bsp_worldlight's
`fixture`): a glow sprite (env_sprite with a glow material) or something that glows (a
glowing world face or static prop part, bl_glow) within 48 units. Lamps with a fixture
shine 1.5 times as strong (`BAKE_LAMP`); bluish lights with none (the hand-placed fill)
are off (`BAKE_FILL_COOL`); the rest as they were. On sm_hub_1: 378 lamps with fixtures,
90 bare blue fills off. Baked again in 21 s.

Checked headless on the author's street save (`+load autosave01`, frame 900): the archway
keeps its blue light from the door lamp; the pools under the street lamps are brighter and
the road between them darker. Stills in `build/relight/` (lamps_before_after.png,
lamps_street_closeup.png; game-derived, not committed). The original bake is kept outside
the repository. Not yet seen in a window. Test tools now link zlib (bl_props.c reads the
glow textures with it).

## 2026-11-02 — Live lamps with ray-traced shadows, step 1 (sm_hub_1)

The lamps' light now falls each frame instead of being baked, so characters cast real
shadows from every lamp around them and surfaces shine as the camera moves. Part of the
"Enhanced" shadows choice with the rebaked lighting (`BL_LIVE_LAMPS`, default on;
`BL_LIVE_LAMPS=show` shows the lamps' light alone, `BL_LIVE_LAMPS_SPEC` and
`BL_LIVE_LAMPS_SOFT` set the shine and the shadow softness). No new options box.

- Bake (`lm_bake.m`, `tests/bake_maps.m`): each bake also writes the light less the lamps'
  own (`<map>.bounce.bake`). The lamps are the steady point and spot lights with a fixture
  you can see (`bl_bake_lamp`: 378 on sm_hub_1); the hidden fills stay baked. Their light
  still bounces in the bounce file. The direct pass runs twice, once with every light and
  once without the lamps. sm_hub_1 baked again (20 s, denoised 6 s). `bake_maps` bakes a
  map again when its bounce file is missing.
- Renderer (`metal_render.m`, "live lamps"): with the bounce file there, the lightmap pages
  take it (`rebake_mode`), and `lamp_main` adds each lamp's light per pixel on the map's
  lightmapped surfaces. It uses the bake's own falloff, reach and strength, the surface's
  facing with its bumps, and a shadow ray to a point on a small ball round the lamp (new
  each frame, for the TAA). The rays are stopped by the map, its props and the characters.
  Lamps are culled per 16 x 16 tile. The lamps' shine is added too (GGX). The result is
  added in the picture's decoded light, as the game's shaders encode the lightmap.
- Characters (`d3d9_shader.c` variant `capture`): each frame the skinned draws are drawn
  again with no rasterizing, writing their world positions. A ray tracing structure is
  built from them (168 draws, 65,810 triangles on the save). The game's own character
  shadows (shadow atlas receivers) and the object shadows are not drawn while this is on.
  Moving physics props lose the game's shadow; their live shadow is not done yet.
- `BLCompute` builds acceleration structures, and compute passes wait at that stage too.

Checked headless on the street save (`+load autosave01`, frame 900, stills in
`build/relight/live0`, `live1`, `lshow`; game-derived, not committed). With the lamps live,
the picture's brightness matches the bake within a few percent (the maths is right). The
lamps-alone view shows the pools, the archway's blue door light and the characters'
shadows on the pavement. The lamp pass is a small part of the frame's GPU time. In a still
it looks close to the bake, because the lamps are the same; what is new shows in motion:
the characters' shadows from every lamp, and the shine. Not yet seen in a window. Only
sm_hub_1 has a bounce file; other maps are unchanged.

### Options: "Raytraced" shadows choice

- The Visual tab's Shadows drop-down now has "Raytraced" after "Enhanced"
  (`runtime/bl_vgui.c`). Both run Soft's `cl_v_shadows 3`. "Enhanced" is the renderer's
  shadows as before. "Raytraced" is those plus the live lamps, saved as the renderer
  setting `RaytracedShadows` (`BL_LIVE_LAMPS`, `BL_EFFECT_RTSHADOWS`). It is off until
  picked. Any other choice turns both off. Added a line to the Shadows hint.
- Verified headless: `BL_LIVE_LAMPS=1` turns the live lamps on through the setting, and it
  runs clean on the street save. Not verified: picking it in the options screen in a
  window.

## 2026-11-02: The street mailbox rebuilt

`tools/blender/prop_mailbox.py` builds `models/scenery/street/mailbox/mailbox` (the blue mailbox
in the Santa Monica hub) anew. The original is the same box in flat facets, its seams, rivets and
lock only painted. Now:
- each end cap is a raised rim with a rolled edge round a recessed panel, the panel in three
  sheets lapped where the picture draws its seams; the arch is a true half circle, and the legs'
  brackets curve;
- rivet heads run down the caps' flanges and along the foot of the panels, where the picture
  paints them;
- the roof is truly round, its edge over the drop opening is rolled, and the hopper's front lip
  is beaded;
- on the plain side the logo band stands proud as its own sheet; on the door side a groove parts
  the plaque from the door, and the door's lock is a real boss on the painted one;
- a bent pull handle sits on the hopper's back wall, and foot plates with bolts sit under the
  legs.

216 -> 2,762 triangles, about half of them rivets. It keeps the original's mapping, so a
replacement picture of the same layout still fits. Checked in renders. Packed with prop_pack. Not
seen in the game yet.

## 2026-11-02: Raytraced reflections

A new box on the Enhanced tab, "Raytraced Reflections" (the renderer setting
`RaytracedReflections`, `BL_RT_REFLECTIONS`, `BL_EFFECT_RTREFL`). It is off until ticked, and it
works only with "Reflections" on. It sits under Rebaked Lighting in the Lighting column, and it
has a hint.

When it is on, the reflections' rays go through the map's ray scene (`bl_trace`: the world,
displacements, brush entities, props, and this frame's characters from `lamp_chars`) instead of
being searched for in the screen's depth. A new kernel (`rtr_trace` in `metal_render.m`) takes
`ssr_trace`'s place. It works on the same pixels, takes the same facing, and writes the same two
outputs, so the filter, the blend over frames and `post_apply` stay as they were.
- **What the ray hits is on screen** (its depth there within about 1%): the hit takes the
  picture's colour, lit as drawn this frame.
- **What it hits is off screen or hidden:** the colour is worked out from the map instead.
  - A world face gives its texture times the bake's light at that point. The texture is a 64 x 64
    copy with levels, blurred to the ray's width. This matches how the game's shaders light a
    lightmapped surface.
  - A prop gives its colour, and a character gives a dark grey. Each is multiplied by the light
    where the ray started (the picture divided by the surface colour there).
- **What reaches the sky or nothing** keeps the game's cubemap.

`bl_trace` gained:
- `tri_tex`: for each triangle, its texture coordinates from the face's texture axes, which
  texture, and that texture's texels per unit;
- `world_textures`: the map materials' base textures, read by `bl_glow_read`;
- `light`: each luxel's flat light from the bake, plus each face's first luxel and size in
  `faces`;
- `scale`.

`bl_trace_build` now takes the BSP path. When a map opens, its trace is built if the reflections
are traced (`bl_render_traces_reflections`). If the box is ticked after the map opened,
`bl_rebake_want_trace` builds it on a background thread, once per map. A map freed while that
build is still running waits for it to finish (`tracing`/`gone`). Characters are noted and
captured for these rays as for the live lamps, once a frame. Maps without a shipped bake have no
trace, so their reflections stay screen-space.

Verified headless on the street save (`+load autosave01`):
- sm_hub_1's trace read 237 world textures;
- the kernel compiles and runs with the characters in;
- with reflections shown alone, the traffic-light pole and lamp posts now reflect the lit street
  and the lamps around them, where screen space left them black.

Stills: `build/relight/rtr`, `rtr_show`, `ssr_show`, `rtr_vs_ssr_show.png` (game-derived, not
committed). Not verified: wet streets and glass in a window, and the box itself in the options
screen.

## 2026-11-02: Bounced light rebuilt with a blurred light source and whole-screen reach

Bounced Light (`BL_SSIL`) was rebuilt to work more like the published screen-space GI methods.
No code was taken from any other shader; the methods are our own versions of published ideas.

- **Light source.** It used to read a mipmapped half-resolution copy of the picture. It now reads
  a quarter-resolution source in five levels (`ssil_vol0`, `ssil_vol`, `ssil_volume`):
  - Level 0 averages each 2x2 of the picture, weighting each pixel by how near it lies to the
    nearest one's plane. The sky is left out.
  - Each next level blurs the one before with 3x3 taps 1, 2, 4 and 8 texels apart, weighted the
    same way. So the blur stays on its own surface and does not bleed across edges.
  - Beside the light it keeps the surfaces' brightness-weighted facing. A sample then gives light
    only towards what it faces (`vol_light`), so the back of a wall gives nothing.
- **Reach.** The far steps now run to the screen's edge (`il_max_px` = the half-resolution width),
  10 a side, spaced out exponentially. `BL_SSIL_RADIUS` default 384 to 2000.
- **Thickness.** The bounced light's own thickness grows with the sample's distance. The
  occlusion's own thickness and its result are unchanged.
- **Filter.** One more a-trous pass (`BL_SSIL_BLUR` default 4 to 5: 1 to 16 pixels apart).

Verified headless on the street save (`+load autosave01`, `BL_SSIL=show`): shaders compile, the run
exits cleanly, and the street shows warm lamp light on the road and walls and the blue neon
tinting the arch. Still: `build/relight/ssil_new` (game-derived, not committed). Not verified: in
a window, in motion, in interiors (the club's coloured lights), and against the old look side by
side.

## 2026-11-02: The street payphones rebuilt

`tools/blender/prop_payphone.py` builds `models/scenery/street/payphone/payphone_pair` (the two
payphones by the mailbox in the Santa Monica hub) anew. The original's hood is a box of flat
planes and the phone a stepped box with everything on it painted. Now, for each phone:
- the hood has a real back plate, glass set in steel frames, its three signs sunk as light boxes
  under a cap plate with a lip, a shelf with a rounded front and a half-round lamp housing;
- the phone is shaped with rounded corners, with its twelve keys, display bezel, card slot, knobs,
  coin return and vault door raised where the picture paints them;
- the handset has round cups on a bowed handle, its armoured cord hanging in a loop;
- the post has rounded corners and a capped top, straps to the hood, and a flange on a base plate
  with chamfered edges and four anchor bolts. The lamp's cable is the original's.

656 -> 3,936 triangles for the pair. Faces looking backwards, which the original does not have,
take its rusted back panel. It keeps the original's mapping, so a replacement picture of the same
layout still fits. Checked in renders. Packed with prop_pack. Not seen in the game yet.

## 2026-11-02: Reflections: depth-pyramid trace, rough-surface rays, new history and filter

The reflections (`BL_SSR`, and the traced ones where they replace it) were reworked from
published methods. No code was taken from any other shader.

- **Depth-pyramid trace (screen space).** `ssr_hiz0`/`ssr_hiz` build a pyramid of one over the
  half-resolution view depth, each level keeping the nearest of each 2x2. `ssr_trace` walks it
  (hierarchical tracing, as in Uludag's Hi-Z reflections): whole cells are skipped while the ray
  stays in front, and it steps down a level where the ray goes behind. A ray reaches the screen's
  edge and lands on the exact pixel. This replaces the 24 fixed steps and 5 halvings, which missed
  thin things and stopped short. Thickness: the ray's own depth change across the pixel, at least
  3% of the depth.
- **Rough-surface rays (both traces).** `ray_dir` draws one direction a pixel from the surface's
  GGX lobe (Dupuy and Benyoub 2023's visible-normal sampling, far tail trimmed), turned each frame
  under TAA. Roughness comes from the surface facing map or wet surfaces' own. Surfaces with no
  known roughness (glass, the game's own shiny surfaces) stay exact mirrors with the old blur
  limit: treating them as 0.2 rough smeared the player's reflection out of windows (the author saw
  it in a window run), so that was taken back. Smooth surfaces stay mirror-like. Rough ones now get a real soft sheen instead of a blurred
  mirror image.
- **History before the filter.** The blend with last frame's now runs on the raw trace, before
  the filter. It still follows the reflected point. It is kept within the 3x3 neighbourhood's
  mean and spread (variance clipping), wider on rougher surfaces, and keeps more frames there
  (about 25 for rough, about 7 for a mirror).
- **Filter.** 5x5 taps over the reflection's footprint: the lobe's spread over the ray's length
  plus `BL_SSR_BLUR`. The taps are squeezed across the surface's slope on screen, weighted by
  nearness to the pixel's plane and by alike roughness, and down-weighted by brightness. The
  centre pixel is clamped to its taps' range.

Verified headless on the street save (`+load autosave01`, `BL_SSR=show`, screen-space): shaders
compile, the run exits cleanly. The traffic-light pole, lamp posts and the left building's windows
now show reflections where the old trace left them black. Stills: `build/relight/ssr_hiz`,
`ssr_old_vs_hiz.png`, `ssr_crop_old_vs_hiz.png` (game-derived, not committed). Not verified: in a
window, in motion (the history), wet streets, the traced reflections with the new ray directions,
and without TAA.

## 2026-11-02: Raytraced Reflections stands alone

"Raytraced Reflections" no longer needs the "Reflections" box: either one turns the reflections
on (`ssr_on`), and with Raytraced Reflections they are traced. Reflections alone stays screen
space. The options hint says it needs no other box. Verified headless (`BL_SSR=0
BL_RT_REFLECTIONS=1`, street save): the traced reflections run ("[rtr] traced reflections ...
characters in"), clean exit. Not checked in a window.

## 2026-11-02: Decals under a live lamp no longer vanish

The author found the "Public Beach Access" sign over Santa Monica's garage entrance gone, the
wall lamp aimed at bare brick (`decals/signs/sanbeachaccessb` and `sanbeachaccessi`, infodecals
on `brick/sntparkingwllb` under the two `lightc` lamps). The decal was drawn. The live lamps
(`lamp_compose`) add their light afterwards as the surface colour (albedo_texture) times the
lamps' light, and only draws without blending wrote that colour, so under the lamp the light
added was the bricks' and covered the sign.

- The map's decals and posters (lightmapped, SRCALPHA/INVSRCALPHA, with a depth bias) now blend
  their colour into it over the wall's by their own alpha: pipeline `albedo` 3, attachment 2
  blended with the wall's mark in alpha kept; shader variant `albedo` 4 writes the decal's
  alpha (`d3d9_shader.c`, both paths). The bounced light under a decal takes its colour too.
- Checked headless on the street save (`+load autosave01 -console`, then `BL_KEYS` typing
  `FindPlayer().SetOrigin((472,-2050,-80))` into the console, frame 900): the sign shows, and
  so does the "2nd Street / Beach Access" sign inside the garage. Runtime builds, boot links.
  Not checked in a window. The lamp's hot spot is as bright as before, so the sign's top
  letters are pale there.

### The sign lamps toned down

The spot light set close under each sign (light_spot, brightness 500, 30 units out in the
`lightc` fixtures at 475,-1798,86 and -154,303,86) washed the sign's top letters out in the
live lamps, which keep the light the game's lightmaps held at white. `bl_bake_lamps` now scales
listed lamps (`lamp_trim` in `lm_bake.m`, map and origin) and these two are at 0.3. Only the live
lamps use that list; the bakes are unchanged. Checked headless at the same spot: the sign
reads, still lit warm from below. Not checked in a window.

## 2026-11-02: The stop sign and the manhole covers rebuilt

`tools/blender/prop_stopsign.py` builds `models/scenery/signs/stop` anew. The original is a
sharp octagonal slab with its bolts only painted. Now the plate's corners are rounded and its
edges eased front and back, and the two bolts the picture paints are real domed heads on washers,
with their nuts on the back. 32 -> 644 triangles.

`tools/blender/prop_manhole.py` builds `models/scenery/structural/santamonica/manhole` (thirteen
of them in the Santa Monica hub) anew. The original is one flat disc, with its tread, gap and rim
only painted. Now:
- the frame's outer edge is rounded, and a real gap is sunk between the frame and the cover;
- the cover's edge is rounded;
- the tread is raised ribs on the painted lines, which were found from the picture's two rib
  frequencies and their phases; the ribs are parted along the band carrying the city's name.

Everything under the road (the collar and the cover's underside) is the original's.
256 -> 2,232 triangles.

Both keep the original's mappings. Checked in renders. Packed with prop_pack. Not seen in the game
yet.


## 2026-11-02: Global Illumination rebuilt as screen-space global illumination

The options' "Global Illumination" box only had the light probes (characters' and props' light
from the ambient cube), so on the street it did almost nothing. It now also runs a full
screen-space global illumination, built in the way of the standard screen-space ray traced GI
shaders (our own code, metal_render.m, "screen-space global illumination"):

- The light: the world view taken to light units with its highlights expanded (white counts as
  a light 20 times a white wall), stored at quarter resolution as first-order spherical
  harmonics per colour, with four more levels each blurred twice as wide over its own surface.
- The gather (half resolution): 2 slices a pixel, turned each frame under TAA, 24 steps a side
  spaced out exponentially to the screen's edge, far steps reading the smaller depth copies.
  Visibility bitmasks (64 cosine-weighted sectors a slice) with a thickness that grows with
  distance; each step's light counts only for the sectors it is first to cover and only from
  what faces the pixel.
- History along the motion vectors (depth-checked, clamped to the 3x3's spread, up to 24
  frames), then 5 edge-avoiding a-trous passes guided by plane distance, facing and variance,
  then depth-guided upscale.
- Compose in post_apply: the picture less most of the game's flat light (the light a pixel has
  up to a low level; BL_GI_AMBIENT, default 0.3, of it stays), plus the gathered light times the
  surface colour, times BL_GI_STRENGTH (default 4). Lit places keep their lamps' light.
  Characters take it too. BL_GI=show draws the gathered light alone.

Bounced Light, the occlusion (XeGTAO) and the probes are unchanged.

Verified headless on the sm_hub_1 street save (frame 900, off / on / show): the cyan windows
light the pavement and the man under them, the red wall on the right picks up its red, the woman
takes warm lamp light; brightness held, no noise, no black corners (an edge-normal bug fixed on
the way). Not yet seen in a window or at the Asylum sign.

### Signs light the street (same day)

At the Foxy Boxes sign (sm_hub_1) the street below stayed dark. Two causes, both fixed:

- The game draws its signs dim (the sign is about 70% blue, under 50% red and green), so the
  highlight expansion never made them lights. Glowing materials are now marked: the open map's
  materials drawn unlit or lit from within ($selfillum, from the map's world and static props;
  50 on sm_hub_1) are looked up by texture name, and while Global Illumination is on the
  surface-colour pass writes a mark in its alpha (0.1 on lightmapped surfaces, 0.15 on the rest;
  for $selfillum only where the texture's alpha says). The GI's light source takes those pixels
  as lights: their colour times BL_GI_GLOW (default 48). The live lamps take the 0.1 mark as
  lightmapped, as before.
- The gather's far steps lie far apart, so a thin sign was met at single points. Two steps in a
  row on the same surface now cover the sectors between them, half each.

Checked headless at the sign (off/on/show): the pavement, the wall round the door and the road
in front take its violet light; the lamp pool stays. Not yet seen in a window.

### HUD out of the effects, a second bounce, faster gather (same day)

- The health and blood vials (bl_hud, drawn by the renderer as images) went onto the back buffer
  before the world view's effects ran, because the effects start at the first HUD draw that goes
  through D3D and the vials don't. So the GI (and every other effect reading the world view) took
  them for part of the world: blue and red light on the street that trailed when moving.
  world_end_now (called before the renderer's own HUD images and the pause backdrop) now runs the
  effects and draws them in first when the world view is still open. Checked: the effects' input
  no longer has the vials; the frame still shows them on top.
- Second bounce: last frame's gathered light, followed back along the motion vectors, is given back
  off each surface's colour in the GI's light source (80% a bounce, strength taken off, so bounded).
- Speed, same look: the gather's horizon angles come from a closed form instead of acos and sin per
  step; the light's levels are 2D array layers read one at a time (bilinear) instead of a 3D
  texture blended across levels; a slice stops once all its sectors are covered; the filter's
  facing and depth are half floats. Gather about 13% and filter about 15% cheaper on the street
  save. The live lamps' shadow rays no longer ask for triangle data (no measurable change: the rays
  themselves are the cost). The traced reflections were already cheap; left as they are.

## 2026-11-02: The arches outside the Asylum rebuilt

The arcade in front of the Asylum (sm_hub_1) is part of the map itself, not a model: 104
wall faces in the world and the cornice's `func_lod` (`*55`) carry a photo of a carved
archway laid flat, and each of its seven arches is cut in six flat steps underneath. It now
has real shape.

**Renderer: map faces swapped one by one.** The world's draws batch many faces and are
rebuilt as the view changes, so a whole draw cannot be keyed as a door's is. Now any draw
with a texture some remodelled faces use (`obj.faces`, set from the face files' folders by
`prop_remodel_face_material`) is looked at: `prop_remodel_faces` (`prop_remodel.c`) groups
its triangles into faces by the vertices they share (a map's faces share none), keys each
by its corners as `brush_panels.py` does, and swaps the remodelled ones, keeping the rest
as they are. Remodel vertices take the face's other attributes (lightmap coordinates,
tangents turned with the new normals) from the nearest point of that face alone.
`face_swap_for` (`metal_render.m`) caches the result by the draw's buffers, range and a hash
of its indices, all let go past 512; the draw keeps the lightmap pass of the faces it stands
for, and gets no parallax (neither material has a height map in sm_hub_1). Face files live
under `build/remodels/faces/<map>/<material, @ for />/`. New check:
`tests/face_remodel_unit.c` (11/11), run by `tools/runtime_unit.sh` (runtime_unit 87/87,
objects_unit 2/2).

**The arches:** `tools/brush_arches.py` (recipe `tools/props/asylum_arches.json`) finds the
arches from their steps (span 79, rise 39, wall 23 thick) and builds, lined up with the
photo's carving:
- each underside one smooth curve through the steps' corners (30 steps a half), carried
  just past both faces of the wall, with the curve's own normals;
- round each opening on both faces of the wall the archivolt read off the photo's rings
  (fascia, groove, the broad roll, groove, outer fascia, cove, bead), the rings widening
  faster upward than sideways as the photo's do;
- the spandrel panels' frames as raised beads; the keystone mask raised (head and chin, the
  two scrolls beside it); the laurel sprays as single leaves with a midrib;
- the cornice's mouldings where the photo paints them, on the walls and its sloping front;
- cut ends at open edges (the wall's foot, the cornice's ends) closed down to the face.
The caryatids and columns are unchanged. 150 faces, 295 triangles drawn as 73,557 (most in
the archivolts, about 4,700 for each carved face). Checked in close-up renders (grey and
textured, street side, under the portico, the end arch, from below). Packed with prop_pack
(505 meshes listed). Not seen in the game yet: a window run's log should show
`[remodel] faces/sm_hub_1/plaster@archa/... swapped in a ...-triangle draw`.

## 2026-11-02: The bus-stop lamp post rebuilt

`tools/blender/prop_pierlight.py` builds `models/scenery/street/pierlightb/pierlightb` (38 of them
in the Santa Monica hub) anew. Before, the recipe only smoothed it. The original is twelve- and
eight-sided, its arm a five-sided tube of straight runs, and its flutes and rings only painted.
Now:
- the base is turned: a plinth with a groove, a cove, a roll and a slightly hollowed bell, with
  raised rings and a beaded collar where the picture paints its lines;
- the pole is round, with six real flutes on the painted bands, fading out at both ends (its
  v now runs 0 to 0.75 round it, so the picture's six bands close exactly);
- the swan-neck arm is a smooth round tube through the middle of each of the original's
  sections, ending in a drop at its foot, held to the pole by two straps;
- the lantern's hood has a rolled lip, rings on the painted lines, a collar, a ringed neck and a
  socket for the arm; the globe is smooth through the original's rings, with a drop at its foot;
- the finial is an urn, a bead, a ball and a point.

Every part keeps the original's mapping (the pole's widened as above), so replacement pictures of
the same layout still fit. 362 -> 6,742 triangles. Checked in renders. Packed with prop_pack. Not
seen in the game yet.

## 2026-11-02: The wooden power pole rebuilt

`tools/blender/prop_powerpole.py` builds `models/scenery/street/powerpole` anew (recipe now
`"method": "build"`; it was a soft-edge recipe). The pole is round (16 sides) and tapered as
before, its top cut with an eased edge and a low weathered dome. Both crossarms have chamfered
long edges and keep the original's mapping. Each arm is held by a through-bolt (square washer and
hex head on the arm; washer, nut and bolt end on the far side of the pole) and a pair of flat
steel braces down to one lag bolt in the pole, with domed bolt heads on the braces' top ends. The
insulators are turned porcelain with a hollow skirt, drip lip, crown and the tie-wire groove where
the picture paints its dark line (v 0.49). Each stands on a steel pin with a shoulder and a washer
on the arm, with a nut and the pin's end under the arm.

396 → 4,524 triangles (insulators 2,448, steel 1,876, wood 200); 13 placements in sm_hub_1.
Checked in Blender renders against the original, and the mesh checked closed and consistently
wound. Not yet seen in the game.

## 2026-11-02: The parking structure's stone pilaster rebuilt

`tools/blender/prop_parkingpillar.py` builds `models/scenery/structural/santamonica/parkingpillar`
anew (recipe now `"method": "build"`). The pier's front corners are eased. Its shaft courses are
parted by real V joints cut on the lines the picture paints, and the carved frieze (z -13.76 to
-5.59) stands out as a rounded course. The base torus is round, a cove rises to the shaft, the
cornice has a round astragal, and the plinth block carries a real sunk panel around its painted
rough field. Each of the twin pilasters has jointed courses, and its lower block's panel has two
sunk slots with six bell-flower bosses in each, on the painted chains. There is a bead at the
neck, and the bowl capital is curved and carries the two eggs the picture paints. UVs come from
the original's faces (`plane_uvs`); the carving is mapped as the face it is cut into.

236 → 3,658 triangles; 42 placements in sm_hub_1. Checked in Blender renders against the
original (joints, frieze, panels and eggs line up with the picture). Not yet seen in the game.

## 2026-11-02 — Live-lamp shadows: reuse tried and dropped; GI keeps off-screen signs (same day)

**Raytraced Shadows (live lamps).** Tried keeping each pixel's lamp shadows from earlier
frames (reprojected, a new ray every fourth frame) so fewer rays are cast. Measured on the
street save (`BL_GPU_STATS=2`, frames 500-900) it gave nothing: the rays are not cast less
often in practice, because a group of 32 pixels pays for a ray whenever any one of them
casts one, and a 1-in-4 pixel pattern leaves a caster in every group. Splitting the pass
showed the cost: about half is the per-pixel loop over the tile's lamps (dozens a pixel on
this street), half the rays (world and character rays overlap: either alone costs nearly
as much as both). Whole-group reuse would save about 3% of the frame, for about 40 bytes a
pixel of history and a risk of blocky flicker in soft shadow edges. Cheaper per-lamp maths
and copying the tile's lamps to threadgroup memory were also measured: no change. All of it
removed; the lamp shader is exactly as before.

**Global Illumination: light from glowing surfaces out of view.** The screen-space gather
only sees what is on screen, so a sign's light on the street went out as the sign left the
screen. The radiance cascades (the BL_RC experiment, "radiance cascades" in metal_render.m)
now run as part of GI wherever the map has its ray surfaces (the shipped bake's trace,
built as the map opens when GI is on: lm_bake.m, `bl_render_gi`). A ray that meets a
glowing surface the screen shows brings back nothing (the gather already has it: nothing
much nearer stands in front of the hit there, so a lamp globe's hidden underside counts as
seen); one that meets a glowing surface off screen or hidden brings back its light, with
shadows. The light is worked out at half resolution and added to the gather's in
`gi_upscale`, so it shares GI's depth-aware upscale and compose. Strength `RC_GLOW` 6,
matched on the sidewalk under the Foxy Boxes sign (GI's own light from the sign there,
measured against the traced light). Made cheaper for this job: probes 16 pixels apart
(`RC_S0`), 4 cascades out to 768 units (`BL_RC_CASCADES`), per-pixel facing from the depth
buffer instead of a ray, directions worked out once per threadgroup. The traced light now
costs about a quarter of what it did. `BL_RC`, `BL_RC_GLOW` and the separate compose are
gone. The option's hint says the light stays when you look away.

Checked headless (`+load autosave01 -console`, `BL_KEYS` SetOrigin under the sign):
- sign just out of view (-634,385,-110): the wall under it now takes its pink-purple light
  (`build/relight/sign_offscreen_before_after.png`);
- sign half in view (-634,330,-110): every area measured slightly brighter, none darker;
- sign fully in view (-634,100,-110): the added light is within run-to-run noise (no double
  counting).
Stills are game-derived, not committed. Maps without a shipped bake keep screen-space GI
only. Not yet seen in a window.

## 2026-11-02: The barbed-wire fence rebuilt (coil, post with arm, top rail)

- `tools/blender/prop_wirecoil.py` builds `models/scenery/street/barbedwire/barbedwire` anew.
  The coil was a sixteen-sided see-through tube with the wire painted on; it is now a real helix
  of wire, eight turns where the picture paints them, with four-pointed barbs where the picture
  paints them (two a turn). Each point of the wire takes the picture's texel on its own centre
  line, traced off the alpha (`TRACE`); a check found every UV landing on a solid texel, so the
  alpha test cuts no holes. 32 → 2,756 triangles.
- `tools/blender/prop_wiresupport.py` builds `barbedwiresupport`. The post is a round pipe, and a
  cast cap sleeves over its top, with a lip and bead at its foot, a set screw in its back and a
  shoulder rolling into the arm. The arm tapers, has eased edges, and has three notches in its
  top edge for the strands. 74 → 510 triangles.
- `tools/blender/prop_wirerail.py` builds `pole` (the top rail). It is round, with real walls at
  its open ends and one end swaged down. 16 → 256 triangles.

All recipes are now `"method": "build"`. Checked in Blender renders; not yet seen in the game.

## 2026-11-02: The fluorescent shop light rebuilt (all three models)

`tools/blender/prop_shoplight.py` builds `models/scenery/structural/shoplight/shoplight`,
`shoplightwithbulbs` and the loose tube `shoplightbulb` anew. The recipes were soft-edge ones;
they are now `"method": "build"`, and the variant is picked by the model's name.

- **Channel:** the bends are round, an end plate is set in behind a seam at each end, and two
  round knockouts are pressed up on its back.
- **Lampholders:** each is shaped round its two sockets, with its edges eased and a collar
  standing round each socket.
- **Tubes:** they are round, and their glass ends in metal caps the length the picture paints.

Each part takes its mapping only from the original's faces of that part. Without that, the
channel's long, thinly drawn back was passed over by the density floor in `Planes`, and the
tubeless model's top took the lampholders' mapping.

Triangles: shoplight 124 → 1,164; shoplightwithbulbs 164 → 1,804; shoplightbulb 20 → 320.
Checked in Blender renders against the originals; not yet seen in the game.

## 2026-11-02: The chain-link fence post rebuilt

`tools/blender/prop_fencepost.py` builds `models/scenery/street/fencepost` anew (recipe now
`"method": "build"`; it was a soft-edge recipe). The post is a round pipe, and its dome cap
sleeves over the top with a lip and a bead at its foot and a smooth crown. 62 → 360 triangles.
Checked in Blender renders; not yet seen in the game.

## 2026-11-02 — Live lamps: dark while jumping, washed out standing (sm_hub_1, Beach Access)

Reported in a window: at the Public Beach Access entrance the street lamps went out while
jumping, and standing, their light was overexposed. Two causes.

**Jumping.** `view_lights` worked out the camera's position (`frame_cam`) once a frame, the
first time anything asked, and draws before the world view's first one (the 3D sky's) asked
with the last frame's camera still in `view_rows`. The live lamps rebuild each pixel's position
from the depth with that camera, so while the camera moved they were a frame behind: mid-jump
(about 4.5 units a frame upwards) the pavement came out about 4 units under itself and every
shadow ray started below it and was blocked. Found with a probe on one pavement point: lamp
101 lit it standing, "blocked by the map" mid-jump, the rebuilt height 3.7 units lower.
`note_projection` now marks the lights to be worked out again (`view_lights_frame`) once it has
the frame's camera. The same lag darkened walls as one walked towards them.

**Overexposed.** The lamps' light was taken as it is; the street lamps here (spots of
117647, inverse square) put about 7 times white on the pavement below, where the game's
lightmaps held it at white; the global illumination then spread that over the walls. Past
white the light now rolls off towards `LAMP_PEAK` (2) times white, its colour kept; below
white nothing changes. Not the haze, the shine or the character shadows (each checked off).

Checked headless at (475,-2100,-110), frame 900, standing and mid-jump: mid-jump keeps the
lamps' light; standing, the pavement's texture reads in a warm pool with the posts' shadows
and the yellow wash is gone. Stills in `build/relight/fix_still` and `fix_jump` (game-derived,
not committed). Not yet seen in a window.

## 2026-11-02: The police car's wheels and light bar rebuilt

`tools/blender/prop_copcar.py` (recipe `tools/props/copcar.json`, method build) rebuilds the
four wheels and the roof light bar of `models/scenery/vehicles/omnishpere/copcar`. The body,
glass and interior are the original's faces, and after export each of their corners takes the
original's normal back, so their lighting is unchanged.

- Wheels (30 sides): round tyre with rounded shoulders and a bulging sidewall, four grooves
  cut round the tread where the picture paints them, a rim lip, the hubcap's 30 slots sunk as
  real pockets between their bars (lined up with the painted bars on both sides of the car),
  a domed hubcap with a groove and a raised ring round its dark centre. The tread now uses
  only the painted part of its strip, so the dark wedge the original showed on each tyre is
  gone.
- Light bar: chrome base rail, six lens blocks with dark gaps between them, a rounded centre
  housing, the arrow stick behind with its red, amber and blue lenses standing proud on two
  brackets, and two mounting feet with pads and clamp bolts.

3,091 -> 14,555 triangles (wheels about 2,580 each, light bar 1,860). Packed (514 meshes,
0 refused). Checked in Blender renders against the original from both sides and above. Not yet
seen in the game.

## 2026-11-02: Spot lamps shaped as real fixtures (IES), Santa Monica first

The live lamps' spots fell in the game's plain cone: full inside the inner cone, a straight
ramp to nothing at the outer one. Now, on the maps `ies_maps` in lm_bake.m names (only
sm_hub_1 for now, to try it), each spot's light falls in the shape of a real, measured light
fixture's, from its IES file (IESNA LM-63, the makers' published photometry; the three.js
examples' copies, examples/ies):

- narrow cones (outer under 45 degrees): a 15 degree LED track spot (Efficient Lighting
  Systems DT106, LightLab test) - a hot centre with a soft halo;
- medium (45 to 65): a BEGA 50899 downlight - peaked in the middle, a shoulder, then gone;
- wide (65 and up): a BEGA 50975 wall downlight - an even pool with a crisp edge and a faint
  spill past it, the scallop wall lights throw.

`tools/ies_table.py` turns `tools/ies/*.ies` into `runtime/d3d9/ies_profiles.h`: per fixture
its brightness each whole degree off its axis (the mean over its horizontal planes, peak 1)
and where it drops under 2%. Each spot's fixture is stretched so its light ends where the
spot's cone did (the map's footprint is kept) and scaled so it gives off as much light in all
as the game's cone did (`ies_shape`), so rooms are not brighter or darker overall, only the
light's shape changes. `lamp_at` (the live lamps' shader) reads the shape from a buffer
(buffer 5) by the lamp's `n.w` and `i.w`. Point lamps (bare bulbs) are unchanged. The bakes
are unchanged.

Checked headless at the Beach Access garage entrance: the sign lamp now throws a defined
scallop down the brick under the sign, the sign still reads. Not yet seen in a window.

### Every map now

The trial on sm_hub_1 approved, the map list (`ies_maps`) is gone: every map's live spot
lamps take a real fixture's shape. Point lamps and the bakes still unchanged. Not looked at
on other maps yet.

## 2026-11-02: The traffic-light post rebuilt

`tools/blender/prop_trafficlight.py` (recipe `tools/props/streetlight.json`, now method build)
rebuilds `models/scenery/street/streetlight/streetlight`, the traffic-light post with its
street lamp (7 in the Santa Monica hub, 15 maps). Before, the recipe only smoothed it
(`prop_round.py`). The original is six- and eight-sided throughout, and its flutes and grooves
are only painted. Now:
- the pole is round and tapering, with a domed cap;
- the cast base is turned with a plinth, twelve real flutes where the picture paints them, a
  bead and a stepped shoulder;
- the collar has chamfered ends and five real grooves on its painted lines;
- the mast arm and the lamp's swan-neck arm are smooth round tubes through the original's
  sections, and the lamp arm is held to the pole by two straps;
- the lamp's head is a rounded shell with a sleeve where the arm enters, and its lens is a
  shallow bowl underneath;
- each of the six signal lamps has a round can, a door ring, a domed lens and a visor with a
  real wall and rolled lip, cut on the slant like the original's;
- the back boxes and plates have eased edges; the walk sign has a real hood frame round its
  face (the face itself is the original's);
- the brackets are round pipes with bent elbows, fixed to clamp blocks strapped to the pole;
- the hanger at the mast's end is round, with its rod and a nut;
- the cross bar has eased edges.

Every part keeps the original's mapping, so replacement pictures in the same layout still fit.
1,011 -> 13,832 triangles (the smoothed version was 3,186). The old recipe is kept at
`$TMPDIR/streetlight.json.old`. Packed (prop_pack, 0 refused). Checked in Blender renders
against the original, textured and solid. Not seen in the game yet.

### Upscaling: the world view's smaller picture starts blank

Seen in the same window run: once the world view was drawn at 1280x720 for MetalFX, the
scaler's input counted every pixel not finite each frame (`[metal] TAA: its input`). Only the
alpha was (colours all finite; taa_clean already zeroed it, so nothing showed). The smaller
picture (`world_texture`) is a new private texture that nothing cleared, and the game never
writes its alpha, so it held whatever the memory held. New render targets already start black
and transparent as Direct3D's do (`blank`); the smaller picture now does too on its first pass
(`world_color_blank`). Not caused by the lamp or GI work: the same with either off. Checked
headless with `BL_UPSCALER_QUALITY=quality` on the street save: 0 pixels not finite, the
picture as before.

## 2026-11-02: Floating lamp glow, boiling fences, flickering lamp-post rims

The author's window run by the diner (sm_hub_1) showed three things.

- **A glow hanging in the sky over a street lamp.** It was not the lamp's: sm_hub_1 has three
  very strong spot lights (126,000) hanging 180 units over the crossing by the diner
  ((-1201, 165, 199), (-1311, 357, 199), (-1048, 240, 199)) with no lamp there, fills for the
  street's light. The haze lit by the map's lights drew a glowing ball in the empty air round
  each. `bl_bsp.c` now keeps each light's place in the lump (`light_src`) and, once the map's
  surfaces are read, copies `bl_bsp_worldlight`'s `fixture` (a glow sprite or something that
  glows within `BL_FIXTURE_REACH`) into `bl_light.fixture`. `fog_trace` gives lights without
  one no haze. They still light characters, glints and the rest as before.
- **Fences boiling in the distance.** Alpha-tested cut-outs (chain-link) were in or out per
  pixel; a wire thinner than a pixel at the 720p the temporal upscaler works from came and
  went with the jitter. `ps_alpha_and_fog` now, for GREATER/GREATEREQUAL tests at a real
  threshold (over 0.1) in the jittered world view (`p.atest`, the frame's phase plus 1, set
  in `setup_draw` only for jittered draws), works out the share of the pixel the texture's
  cut-out covers (from `fwidth` of its alpha) and keeps the pixel when that share is above a
  threshold that moves each frame (interleaved gradient noise), so the upscaler blends a thin
  wire to a steady one. Up close the share is 0 or 1 and the edges are as crisp as before.
  Hair, strands, dithered draws and shadow casters keep the plain test.
- **Flicker on lamp-post rims.** The props' normal is their flat facets' (from the slope), so a
  thin post's rim caught a facet's shine from the lamps one frame and not the next. In
  `ps_surface` a prop's (`p.tag`) shine now fades out as its facet turns edge on
  (`smoothstep(0.03, 0.3, N.V)`). The world's surfaces (roads, walls) keep theirs.

Checked headless at (-1173, 250) facing north up the street by the diner: no glow in the
sky over the lamps; the fence at the street's end the same across four frames; the bright
line on the lamp post's edge gone and its frame-to-frame change over the post's top about a
quarter less. Not yet seen in a window. That one view was not enough: the author still saw the
lamps' light apart from their globes, flicker under the lamps and purple, flickering power
lines. See "Lamp light from its globe, steady haze under the lamps" below.

### Characters keep their own light under the global illumination

Reported from a window at the Asylum (sm_hub_1): the woman at the phone under the sign was
nearly a black silhouette. Reproduced headless on the man walking past the Asylum's doors
(camera at -1150,110,-95, turned to face south): with the global illumination on he was
darker than with it off. post_apply takes most of a pixel's "flat light" (up to 0.3 times
its colour) away, for the gather to give back from where it comes; right for the
lightmapped walls, but characters are lit by the game from its lights as they stand, and
the gather gives little back to a figure, so they went near black. Characters (skinned
draws: the surfaces' colour's alpha 1, or 0.15 when glowing) now keep all of their own
light and still gain the gathered light on top. Checked headless: his face, hands and the
leather's highlights show, a little brighter than with the GI off; the walls unchanged.
Not yet seen in a window.

### Global illumination traced through the map (step 1, for judging)

The screen-space gather looked like a mess next to real ray tracing: it bounced the
picture's light back onto lightmapped walls whose bake already has it, took most of the
game's own light away to make room, and could only see what the screen showed. Its gather
(`gi_vol0`, `gi_vol`, `gi_trace`) is replaced by `gi_ray`: hardware ray tracing through the
map's surfaces (`bl_trace`, the same structure the traced reflections and live lamps use),
two cosine-weighted rays a half-resolution pixel each frame, 2000 units long.

- A ray that meets a glowing surface (`glow_accel`: signs, lit windows) brings back its
  texture's colour times `BL_GI_GLOW` (now 400); this light is in neither the lightmaps nor
  the bake, so every surface gets it, with the map's shadows.
- A ray that meets the map's surfaces brings back their texture times the bake's light there
  (as `rtr_trace` shades a hit); a prop its colour times the light where the ray started.
  This goes only onto what has no lightmap (characters, props). A lightmapped surface is
  known by the surfaces' colour's alpha (0.8, or 0.1 glowing), or, for what is drawn on a
  wall with its own alpha (posters, decals), by a short ray back from the camera's side
  meeting a lit face just behind it. Without that check the posters at the Asylum came out
  brighter.
- The history, the a-trous filter and the upscale are as before. `post_apply` now adds the
  traced light times the surface colour to the picture and no longer takes the game's flat
  light away. `BL_GI_STRENGTH` is now 1.
- GI needs the map's trace (`gi_trace_now`). The radiance cascades (`rc_run`) no longer run:
  the rays reach off-screen glows themselves.

Checked headless (sm_hub_1, `+load autosave01`) at the Asylum doors (-1150,110,-95, facing
south), the Foxy Boxes sign (-634,100,-110) and the Beach Access (475,-2100,-110), each
against the screen-space version. The walls keep their baked light with no blotches; the
posters are unchanged; the lamp posts and characters pick up a little bounce; the sign
throws a faint violet onto the pavement below it; the lit windows warm the facade. The
light-only view (`BL_GI=show`) is smooth after the filter, with no speckle in the stills.
Not yet seen in a window or in motion.

Still to do if it is kept: remove the old gather's kernels and textures, the radiance
cascades, `BL_GI_AMBIENT` and the glow marks the gather used. Then let characters block the
light as well.

## 2026-11-02: Lamp light from its globe, steady haze under the lamps, power lines

Checked headless at (-1173, 1100, -60) by the diner, tilted up a little (`720:m:0,-100`),
frames 900 to 903, comparing the change from frame to frame over each part of the picture.

- **The light 65 units above its lamp.** The map's light for the lamp at (-1313, 1667) sits
  well above the globe, and the haze and the live lamp's light came from there. `bl_bsp.c`'s
  `glow_of` finds a light's lamp: the glow sprite within 24 units, or, for a spot pointing
  down, a glow up to 100 units below it and within 16 across. `snap_to_glows` moves the haze's
  light there (171 lights in sm_hub_1), and `bl_bsp_worldlight.bulb` holds it for the live
  lamps (`bl_bake_lamps` takes it as the light's origin). The cone now starts at the globe.
- **The lamp lighting its own head.** With the light inside the globe, the live lamps lit the
  neck from a few units away, and the random point of the soft shadows switched that on and
  off: a blinking dot over the globe. `lamp_main` skips points within `LAMP_HEAD` (24) plus
  the softness of the light, and its shadow rays stop that far short of the light, so the
  globe and hood do not shadow their own light.
- **Grain just under the globe.** The haze's steps were even along the ray; with the light now
  in the globe, the rays just under it pass a few units from the light, where its light peaks,
  and the steps caught that peak on some frames and not others. `fog_at` now spaces each
  light's steps evenly in the angle the light sees them at (close together where the ray
  passes near it), each weighted by the stretch it stands for: the same haze on average,
  without the grain. Change there: worst 14.5 down to 1.9 (before today's work 3.4).
- **The post's edge against the bright haze.** The haze is traced at half resolution and was
  stretched to full size by plain blending, so a thin post's edge took the bright haze behind
  it on some frames. `fog_up` (a kernel after `fog_blur`) takes the four half-resolution
  texels round each pixel weighted by how close their depth is to the pixel's, and where none
  is within a tenth of it (a lamp's stem or a wire against the sky) traces that pixel's haze
  itself (`fog_at`, now taking the ray and depth). `fog_bind` binds the haze's lights,
  windows, shadow views and mist for both kernels. `post_fog` is full resolution
  (`ao_texture` 29).
- **Purple power lines.** The sharpening after the upscaler (`taa_copy`) sharpened red, green
  and blue apart, so a dark wire's edges got coloured fringes. It now sharpens the brightness
  only and scales the colour by it. Wire edges with a purple cast: 13 to 24% of them before,
  1 to 2% now.

Measured over frames with no lightning (sm_hub_1's lightning lights the clouds now and then,
and the frames after a flash change more while the upscaler catches up): the lamp posts, the
ground and walls under the lamps and the wires change from frame to frame about as little as,
or less than, before today's work. The wires are only a little steadier (mean change 0.63 to
0.55); they are thinner than a pixel at the upscaler's resolution. Not yet seen in a window or
in motion.

### The glints round the top of the globes

Bright spots on the metal rim just over each globe changed from frame to frame. Found by
turning effects off one at a time (eight frames each, same view): with all of them off the
rim was steady; the live lamps, the haze, the global illumination, the Fresnel boost and the
cut-out dithering were not it; the reflections' switch was, because it also turns on the dry
ground's lamp glints (`wet_main`, `DRY_SHEEN`). Those give hard surfaces a glint of every
lamp, and with the lamp's light now in its globe, the rim of the hood a few units away got
one as bright as they go, a texel thin at half resolution, which the jitter moved about.
`wet_main` now gives no glint from a light within 24 units (the lamp's own head). At 48 the
gold glints down the twisted pole by the diner went too, so it is 24. Rim's change from frame
to frame: worst 41.6 down to 2.9 (with every effect off, 2.7); the pole's glints and the
street's are as before.


#### Flicker under every lamp (fixed)

Seen in a window right after: the lights flickered under every lamp. The lamps' own fixtures
(the glowing parts of the lamp heads, 49,688 triangles on sm_hub_1) were in the glowing
structure, so they gave off light at `BL_GI_GLOW` times their colour. As tiny, very bright
targets they were hit by only a few of the random rays each frame, and the filter could not
smooth that out once the view moved. Their light is the lamp's anyway: it is already in the
bake and the live lamps. `bl_trace_build` now leaves out any glowing triangle whose middle
is within `BL_FIXTURE_REACH` of a lamp (`near_lamp`).

Measured headless at the Beach Access with the view swinging 40 one way, then back, every
frame. Every other frame has the same view, so any difference between them is flicker.
Pixels that changed by more than 8 levels: 3.9% with GI off (the anti-aliasing's edges),
5.6% with the traced GI before this fix, 4.2% after (more than 20 levels: 0.81%, 1.29%,
0.84%). Four rays a pixel instead of two made no further difference, so it stays at two.
Not yet seen in a window.

#### The traced global illumination taken out

Seen in a window after the fixture fix, it still flickered all over, with lights popping in
and out, trails, ghosting and flickering pixels. This comes from the design itself, not from
one bug: two random rays a pixel each frame, blended over many frames. The randomness is the
flicker and popping, and the blending is the trails. The test above only swung the view a
little at one spot, so it missed all of it. Every traced GI change has been reversed
(`gi_ray`, `gi_trace_now`, the new composite and defaults in `metal_render.m`, and
`near_lamp` in `lm_bake.m`). "Global Illumination" is back to the screen-space gather with
the radiance cascades, as it was before step 1. The lamp haze and glint fixes from the same
day stay. Rebuilt; one headless run on sm_hub_1 loads it without errors
(`[gi] screen-space global illumination: 640x360`, `[rc] tracing: 4 cascades`).

From now on, a lighting effect is only handed over after a scripted walk with full turns
past people and lamps, compared frame by frame with the effect off, at several spots on at
least three maps.

## 2026-11-03: The Unreal Engine 5 version, step 1 (one street)

The aim is the same split as a well-known remaster: the recompiled game keeps all of its
logic, scripts, physics, saves and sound, and Unreal Engine 5.8 draws the world with Lumen.
Step 1 is sm_hub_1 only: its streets, buildings, props, lamps and sky in a UE5 level, with
UE's camera following the running game's. It has no characters, menus, HUD or other maps,
and nothing players can install yet. See `unreal/README.md`.

- `tests/ue_export.c` writes the map's visible faces and displacements as OBJ meshes cut
  into 2048-unit squares (18 on sm_hub_1, 27,977 triangles), its materials and its 687
  world lights.
- `tools/ue_export_props.py` writes the 150 prop models (1,155 placements; three door
  knobs with two models in a body part are left out), the sky and every texture (441,
  SeedVR2 upscales where there are). The compiler's patched materials are read from the
  map's packed files and take the texture of the material they include. Only the two water
  materials have none.
- `unreal/build_level.py` builds the level in the editor without a window. Lights follow
  the rebake's rules (steady lamps only, fixtures 1.5 times stronger from their globe,
  blue fills dropped because Lumen bounces the light). Their strength is matched to the
  game's at 100 units, with a fixed exposure. Lumen is set to its lighter path, as asked:
  medium GI and reflection quality, and the irradiance field final gather.
- The game sends its camera each frame with `BL_UE_LINK=1` (`metal_render.m`
  ue_link_send: one UDP packet to 127.0.0.1:47800). `init_unreal.py` points the editor's
  viewport through the level's `GameCamera` and moves it to match.

Found on the way: Unreal will not open a project in the game's folder, because of the en
dash and the trailing space in its path, so the project lives at
`~/Documents/Unreal Projects/BloodlinesUE`. Its OBJ importer turns y round itself (an
OBJ's x, y, z become UE's x, -y, z). Script arguments are split at spaces, so the folders
are passed in the environment.

#### Inside-out walls, Lumen's missing walls, decals, and keeping hand-made changes

- Every wall came out facing away and was culled. The OBJ importer mirrors y but keeps
  each triangle's corner order, so both exporters now write the triangles reversed.
  Checked: the arcade's walls and arches show from the game's camera.
- Lumen added almost no bounced light (GI off and on measured nearly the same). Its
  distance fields had no walls or ceilings: the map's surfaces are open shells, and the
  world was cut into pieces up to 160 m tall. The world is now cut into 1024-unit cubes,
  and every mesh gets "as if two-sided" distance fields. That setting can't be changed
  without the editor open (the window-less build ignores it), so `init_unreal.py` sets it
  as the editor opens. Not yet seen to bring the walls up to the game's brightness: they
  are still far darker.
- The camera packet is 14 floats, not 12; the camera did not move until that was fixed.
- Lamp fittings shut their bulbs in, so the props round a lamp's bulb cast no shadow
  (267 on this street).
- Without a window, `spawn_actor_from_object` places nothing. The level is made as an
  asset, opened, and actors are spawned by class.
- The editor slows down behind other windows and stops drawing, so screenshots never came.
  The project's settings now turn that off (`DefaultEditorPerProjectUserSettings.ini`).
  Tools drive the open editor through `Saved/Remote` (`unreal/remote.py`).
- Decals: 214 of the street's 219 infodecals are placed (`write_decals`). Five fall on no
  face. Checked: "Public Beach Access" reads the right way round. A decal's texture runs
  along its box's z and y, not y and z, which first turned them 90 degrees.
- Ultra Dynamic Sky and Weather are in the level, added by hand, with the project's
  settings changed by hand too. `setup.sh` now copies settings only where missing, and
  `build_level.py` keeps the level, replacing only its own folders. It leaves out the
  game's skybox and its own sky light when a sky system is there.
- The editor no longer has to be closed for a rebuild: while the project is open,
  `setup.sh` runs the build inside it (through `Saved/Remote`), leaving the level unsaved
  for whoever is working in it. Unchanged files are not imported again (`Saved/
  bl_imported.json`, by hash), and material instances are only touched where something
  differs. Checked: a rebuild with nothing changed took about half a minute in the open
  editor, against three minutes before.

## 2026-11-03: ReSTIR lighting test, tried and removed

A live ReSTIR lighting test (direct and bounced light traced each frame, ReLAX-style
denoise, the baked light taken out) ran cleanly in sm_hub_1 but looked the same as the
bake, as it traces the same lights; removed whole.

## 2026-11-03: Planar reflections test (isolated, for judging)

A test of true mirror reflections on the floor, switched on only by `BL_PLANAR=1` (no menu
option), in `runtime/d3d9/planar_test.inc` with one-line hooks in `metal_render.m` marked
"planar test", so it can be removed whole. Off, everything is as before.

- Every world-view draw is noted as drawn (its state, with references held, and the vertex and
  index buffers it used) and drawn again at the world view's end into a picture of its own, its
  view-projection rows (c4..c7, c8..c11; fixed-function c0..c3) turned through V R V^-1 (the
  world mirrored in the floor's plane) with the near plane tilted onto the floor (oblique near
  plane) so nothing under it shows; the winding is flipped.
- The floor's height is found from the depth: a 32x16 grid over the lower part of the picture,
  flat points below the camera, the height most share (read back a few frames late, kept while
  it still holds most).
- The reflections (`post_ssr`, after their filter) take the mirror's picture where the pixel
  lies on that plane (within 3 units) and the mirror drew something, blurred from its levels by
  the surface's roughness. Their strength, Fresnel and the wet ground's blend are unchanged, so it
  shows only where the floor already reflects (wet ground, shiny floors). Needs Reflections or
  Raytraced Reflections on.
- `BL_PLANAR=show` applies it on all the floor's pixels in the reflections buffer (for checking
  its place in `BL_DUMP_FRAME` dumps: `planar_N.png`, the mirror; `planar_refl_N.png`, the
  reflections with it).

Checked headless: on the street save (`+load autosave01`) the floor is found (-120.3), all 650
world draws are mirrored, and with `show` the road holds the street mirrored about it, buildings
and lamp posts in place. That road is dry and does not reflect, so the normal picture there is
unchanged. On sm_beachhouse_1 (rain) it runs; the spawn view shows little ground. Not checked in a
window or in motion.

## 2026-11-03: The Unreal Engine 5 version, step 2 part 1 (playing in Unreal's window)

Pressing Play in the Unreal project now plays the game there (unreal/README.md, "Playing it
in Unreal's window"). The new BloodlinesLink plugin (unreal/Plugins) starts the game
headless with `BL_UE_PLAY=1` through unreal/play_game.sh, follows its camera (UDP 47802),
lays what it draws over the world on top of Unreal's picture (shared memory /bl_ue_hud) and
sends keys, mouse, buttons and wheel to it (UDP 47801). setup.sh copies the plugin and an
empty project code module into the project and builds them with Unreal's build tool
(about 20 seconds the first time).

Game side changes this step:
- In play mode the back buffer's alpha is the coverage: blends of source alpha over one
  minus source alpha onto the back buffer use one for the alpha's source factor, so a
  panel at alpha a gives a, not a * a.
- The HUD handover's sequence counter is now updated with ordered atomics.
- The 60 frames a second cap (`BL_FPS_MAX`) also applies in play mode, where there is no
  window; before, the headless game ran flat out next to Unreal.
- With `BL_UE_LINK=47802` (as play_game.sh sets it) the camera packet is sent once, not
  twice.

Verified: one run of the project with `-game -RenderOffScreen` and `BL_UE_SHOT=1500` (a
screenshot at that tick, then Unreal quits), the game loaded at autosave01 through
`BL_UE_ARGS`: Unreal's street under Lumen with the game's compass, health and blood bars
and discipline icons over it in the right places, the camera matching, and the game ended
when Unreal quit. Not verified: keys and mouse through Unreal's viewport (needs someone at
the keyboard), menus and loading screens over Unreal's picture, the cursor drawing.
People, doors and other moving objects are still not drawn in Unreal (parts 2 and 3).

Later the same day: on the Retina screen, Play showed only the top-left quarter of the
menu. Unreal's canvas counts in pixels but draws scaled by the screen's scale, so the
overlay is now sized in pixels over that scale. The offscreen check had no such scaling,
which is why it missed this. The project also no longer renders at the Retina screen's
full resolution: the plugin sets `r.Editor.Viewport.HighDPI 0` (editor viewports and
Play), and `bAllowHighDPIInGameMode=False` covers the game itself. Not yet checked on the
Retina screen.

## 2026-11-03: The Unreal Engine 5 version, the port's textures, and step 2 part 2 (models, doors, lights)

The street in Unreal now uses the port's own art and is lit and reflected as decided:
- Colour textures: the port's (`build/hires/materials/*.tex`, BC7, decoded to PNG through a
  DDS header) where it has them, 302 of the street's; the PBRify normal and roughness maps
  (408) and how metallic each material is, through a new master material (`M_SurfacePBR`,
  normal, roughness lerped from 0.8 by whether there is a map, metallic). The normal maps
  are in the game's bump convention, which Unreal takes as it is.
- Props: the port's remodels in place of the game's meshes (61 models).
- Lights: the blue fills are back, without shadows and with no indirect light of their
  own; medium Lumen global illumination is unchanged; reflections are screen space
  everywhere (the project's setting and every post process volume).
None of the Metal renderer's own effects are carried over.

Step 2 part 2: in play Unreal shows everything the game draws as a model, posed as the game
poses it, plus its doors and changing lights (unreal/README.md, "The game's models, doors
and lights in play"):
- `tools/ue_models.py`: the index of every strip of all 4445 models in the game's and the
  patch's files (13293 strips; 16 models not readable, 15 of them with several models in a
  body part), and the street's 199 models as glTF (173 skinned, with flat skeletons whose
  bones are named by number). `mdl_extract.py` now also reads bones, skin weights and
  strips (and a mesh's strip group count is only its low 16 bits).
- `runtime/d3d9/ue_scene.c`: in play mode, draws known as strips (key, triangle count and
  a checked point) or as brush entities (their first triangle's corners) are Unreal's: the
  game notes their matrices (c48 on) when drawn into the picture and does not draw them;
  each frame's models, brush entities, light styles and dynamic lights
  (`bl_engine_lights.c`, found by reading engine.dll) go to the shared memory
  `/bl_ue_scene`. The map's static props are left out (read from its prps lump).
- `tests/ue_export`: brush entities (55 on the street: 22 rotating doors, 13 func_lod, 10
  func_illusionary, 9 func_brush, 1 door) each as their own mesh in their own space.
- `build_level.py`: imports the models, tags the props the game moves (`bl_dynamic`), the
  brush entities (`bl_brush_<model>`) and lights with a light style (`bl_style_<n>`).
- The plugin: poseable meshes posed bone by bone, static meshes and brush entities moved,
  lights scaled by their style, the dynamic lights as point lights.

Verified: everything builds (runtime, game, plugin, exporter); the street's level rebuilt in
the open editor with no errors, the 199 models imported (one character checked: its bones
come through as b000_Bip01 and so on, its material slots as the glTF's). Not verified: any
of it in play. Not yet run: whether draws are recognised and put together into the right
models, whether a brush entity's matrix is in c48 as for models (the game's log prints the
first few brush entities drawn and where they stand), how bright the dynamic lights are.
`tools/build_tests.sh` stops at the bake tools, whose link fails on `bl_render_gi` and
`bl_render_traces_reflections` (not from this change); ue_export was built on its own.

## 2026-11-03: The Unreal Engine 5 version, step 2 part 2 fixed after the first Play

The first Play showed people in their reference pose (arms out), the player's own body in
front of the camera with its head, characters without the port's textures, and the editor
crashed when Play stopped.
- People: the game's last frame (still in `/bl_ue_scene`) showed each person split over
  several models. Lookalike models share parts: a woman came out as female_citizen, _2, _3
  and _d, each with some of her bones, the rest at rest. Strips were also listed only at
  the top level of detail (characters have seven). Now the index lists every level and each
  strip's material; a draw keeps the models whose part has the texture drawn (the game's
  name for it, `bl_tex_name`); strips are put together by the bone matrices they share, and
  each run is the model that has all its strips (`ue_scene.c`). Of a strip's lines, only the
  slots all of them load are used to tell its run (the others may hold the last draw's bones).
- Player's body: the game draws it under the camera with the head shrunk away; with its
  bones now all coming through, Unreal shows it that way too.
- Characters' textures: `ue_models.py` takes the port's maps for characters
  (`build/textures/characters`: `_u` colour, `_n` normal, `_r` roughness).
- Crash on stopping Play: the HUD texture was freed while its last draw was still queued.
  The plugin now flushes the render commands before it can go (and before a resized HUD
  replaces it).

Verified: `tools/ue_scene_check.py` (eight people, lookalikes side by side, levels of detail
0 to 4, one part drawn late, one drawn twice, the constants kept from draw to draw as the
game's are): 8 models for 8 people, each the right model, every bone at the matrix given. On
the last real frame, a person whose strips were all in one model posed right (56 of 57
bones; arms down, the right height). The imported character's skeleton is at rest at the
origin, bones named as written, materials assigned (checked headless). Everything builds;
the level rebuilt and saved headless with the character maps (1062 normal and roughness
maps). Not verified: Play itself (the author's test).

## 2026-11-03: The Unreal Engine 5 version, broken NPC faces (diagnosed)

The author's Play showed every NPC's face torn: dark patches, a flat red-orange block at the
chin. Checked without a window (UnrealEditor-Cmd with -AllowCommandletRendering, a scene
capture of the model posed with the game's last frame through the plugin's own conversion,
and an export of the imported mesh):
- Pose, bone numbering, texture coordinates (the imported mesh's match the glTF's at every
  vertex), textures and material instances are all right.
- The parent materials (M_SurfacePBR, M_SurfacePBRMasked) were not marked for skeletal
  meshes, so outside the editor Unreal drew people with its default material. Fixed:
  build_level.py marks them (and marks existing ones); the project's copies are saved.
- The real cause: the game never draws a face as the model file stores it. Bloodlines
  faces are shaped by flexes every frame (53 on a head; the eyelids' "neutral" shapes are
  fully on at rest, and the eyelid and mouth shapes are set by the game's own code), and
  the game draws them from a dynamic vertex buffer, which play mode does not match. Unreal
  gets the raw mesh: lips apart, gums and teeth in front of the chin, eyelids open wide.
  The model file's flex layout was worked out: per mesh, the count and offset at bytes 16
  and 20 of its 60-byte record; each flex 32 bytes (flex description, four targets, vertex
  count, offset from the flex, pair); each moved vertex 8 bytes (u16 vertex within the
  mesh, three half-float deltas). Evaluating the rules with every controller at 0 does not
  give the resting face (the eyelids are set outside the rules), so the faces must come
  from what the game draws.

Not done: sending the game's own drawn face vertices to Unreal.

## 2026-11-03: The Unreal Engine 5 version, faces sent as the game draws them

Built, not yet seen in Unreal.

The model files show which parts the game shapes itself. On bum_male, the head's first strip
group, the molars, the lower teeth and the tongue carry the flexed flag (0x01) and not the
hardware-skinned one (0x02). The game skins those parts on the CPU and draws them from dynamic
buffers. The head's other strip groups, the upper teeth and the eyes are drawn as ordinary strips.

Runtime (ue_scene.c, metal_render.m):
- `ue_face_for`: a draw from dynamic buffers whose texture the game names and whose triangles
  match a strip in the index with that material (`ue_scene_dynamic_strip`). The check point is
  not used, because flexes move it. Such a draw is left to Unreal, as matched strips are.
- `ue_scene_face`: the draw's vertices as its vertex shader puts them in the world. They are
  weighted by the matrices in the slots their blend indices name, or by c48 when there are no
  blend indices. They are kept with the draw's triangles.
- From the first time a material is drawn as a face (logged once: "is drawn as a face"), its
  ordinary strips are captured the same way, so Unreal gets that material whole.
- A face drawn from dynamic buffers belongs to the nearest model drawn that has its strip. Its
  distance is measured to the strips' check points, as their matrices place them, within 48
  units. A face with no such model is logged.
- The faces follow the models in /bl_ue_scene. The header's `faces` field takes the first
  pad word; struct ue_scene_face holds the model's number this frame, the vertex and triangle
  counts and the material name.

Plugin (BLLinkSubsystem.cpp `ShowFaces`, which now depends on ProceduralMeshComponent):
- Each actor gets a procedural mesh in the world, with one section per material, made from that
  material's faces.
- A section takes the model's own material for its slot, found by name.
- While a section is drawn, the model's own section for that material is hidden (`ShowMaterialSection`).
- Tangents are made as Unreal makes them for a mesh. Triangles keep the game's order, which
  Unreal sees as front faces.

Not verified: that the game's face draws match as expected (the "drawn as a face" lines in
build/ue_play/game.log say so). Also not verified: how the faces look in Unreal. The eyes still
use Unreal's mesh, and their iris placement is a separate job.

## 2026-11-03: The Unreal Engine 5 version, blocky dark patches on people (shadows), face fixes

The author's play test showed people with dark, blocky patches and lamp posts in deep shadow.
Unreal's own on-screen warnings named the cause: "[VSM] Page Pool overflow" and "One Pass
Projection max lights overflow". The level has 399 lamps that cast shadows, which used up the
virtual shadow map's default 2048 pages and 16 lights a pixel. The textures and normal maps
were checked and are right (femcitizenbody: colour, _n, _r).
- DefaultEngine.ini (the repo's and the project's), [SystemSettings]:
  r.Shadow.Virtual.MaxPhysicalPages=6144, r.Shadow.Virtual.OnePassProjection.MaxLightsPerPixel=32.
  These take effect when the editor next starts.

game.log from that test: faces were drawn and matched on every map. They were hardware
skinned (by blend indices and weights) and include body strips the flexes reach (necks, the
female citizens' body texture, which holds the face). Fixed:
- Shared teeth and tongues matched another model's line and found no model near them. A face
  now belongs to a model with any line of its triangles and material.
- One head (kilpatrick) came out at NaN. A vertex now uses only the slots its strip loads,
  with the weights renormalised, and a face with any value that is not finite is left out.
- Vertices in a face's range that no triangle uses are put at its middle, not at the origin
  (they were stretching the mesh's bounds).

Built (runtime). The plugin's change, a check for missing normals, is copied to the project
and built when the editor is next closed. Not yet seen.

## 2026-11-03: The Unreal Engine 5 version, people and models drawn inside out

The author reported every person's textures still broken and objects missing textures. I ran
the editor and the game myself (sm_hub_1) and took screenshots up close, lit and unlit.
- The streamed faces showed a dark box over the mouth and a flap across the face. Hiding the
  skinned mesh and the face mesh in turn, then flipping the face triangles live, showed the
  faces were inside out: from behind a woman, Unreal drew the inside of her face. The game's
  triangles turn clockwise about their normals (every face triangle disagreed with its normal
  in Unreal's axes). The earlier entry's "triangles keep the game's order, which Unreal sees as
  front faces" was wrong.
- The same was true of every model exported for play (tools/ue_models.py): its glTF triangles
  turned clockwise, against glTF's rule, so Unreal drew the inside of people, cars and street
  lights. A street light's base showed its far inner wall, dark when lit: the "missing
  textures" on objects.
Fixed:
- tools/ue_models.py writes each triangle reversed (as ue_export_props.py already did for the
  map's props).
- The plugin (ShowFaces) swaps each face triangle's second and third corners.
- unreal/build_level.py: a glTF's import is checked against its .bin as well as the .gltf
  (the triangles live in the .bin, so the fixed models were not re-imported at first).
Rebuilt the plugin, re-exported and re-imported all 200 play models (unreal/setup.sh). Seen in
my own run: the prostitute's face, body and skirt correct from the front, a street light's
base solid and lit, other people shaded normally.

Not fixed: the eyes are white. The game draws an eye with two textures, the eyeball (s0,
models/character/eyes/eyeball2) and an iris per character (s1, for example blue_dark,
hazel_green), placed by the vertex shader; that draw is not one of the index's strips. Unreal
has only the eyeball texture on the mesh's own coordinates. Also seen: stopping play in the
editor crashed it once (a canvas pass during the world's teardown), not looked into yet.

## 2026-11-04: Traced room echo test (Steam Audio, isolated, for judging; superseded below)

- `runtime/d3d9/traced_audio.c`, on only with `BL_TRACED_AUDIO=1` (no menu option). Steam Audio 4.8.1 (`third_party/steamaudio`: its macOS `libphonon.dylib`, universal with arm64, and headers) is loaded with `dlopen` only when the test is on.
- Each map's surfaces (`bl_bsp.c` hands them over with `bl_audio_note_map`) become one Steam Audio mesh: faces fanned into triangles, displacements as their point grids, brush entities at their origin. Sky, nodraw, `tools/` and see-through faces (but glass) are left out. Each triangle gets one of Steam Audio's eleven materials, guessed from words in its texture name (carpet, tile, concrete, plaster, wood, metal...). Map units are inches; Steam Audio's space is y up, -z ahead, metres.
- A thread traces four times a second from the world camera (`taa_frame_end` passes `taa_world_cam`'s place and rows): a source at the listener, 8192 rays, 16 bounces, 2 s of first-order Ambisonic response.
- The game's whole mix (`dsound.c` `mix`) is run through it: mixed to mono, convolved in 1024-frame blocks, decoded to stereo for the camera's facing, scaled by 0.25 (the traced response peaks about three times the mix) and added a block later. The engine's own echo presets are off while the test runs (`+dsp_on 0` added to the command line; `dsp_on` is a ConVar defaulting to 1).
- The engine mixes all its sounds into one stream before `dsound.dll`, so this is the echo of the room you stand in, not muffling of single sounds behind walls (that needs the engine's mixer).
- Verified (headless, silent mixer, `sm_asylum_1`): 6922 triangles handed over; traces run; echo peaks 0.15 to 0.24 against mix peaks 0.22 to 0.26. Not verified: how it sounds (a listening test).

## 2026-11-04: Traced room echo for the whole game (replaces the engine's room presets)

- The test above ran the whole finished mix through the echo, music included (the sound schemes mark music `"Dry" "1"`). Now the echo takes the place of the engine's room effect inside its mixer, so only what the engine meant to echo gets it, on every map.
- The mixer paints each non-dry sound's echo share (`dsp_mix_min` 0.6 to `dsp_mix_max` 0.99 by distance) into a room buffer and runs `DSP_Process` (engine `0x2012F310`, cdecl: idsp, front, rear, count; samples are int pairs) on it with the room handle (`0x21315EE4`, from `0x2012D0B0`). The other three calls in `0x20135AB0` are facing away (`0x2132AD10`), speaker (`0x213163E0`) and water (`0x21316390`), plus spatial (`0x213176D0`); names from the ConVars their presets come from.
- `modules/engine/instruction_replacements.manual.sci`: `0x2012F310` goes through `bl_engine_DspProcess` (`traced_audio.c`), which gets the room handle's and `dsp_on`'s labels pushed. For the room handle while `dsp_on` is set, the buffer is run through the traced echo (`TA_WET` 0.5 of the response, which peaks about three times its input) and the echo added; every other call goes to the original (`engine_DspProcessOrig`). Until the map is traced the room buffer passes unchanged.
- The Environmental Effects box on the Sound page is `dsp_on` (GameUI's `DSPEffect`), so it switches the traced echo as it did the presets. No new setting.
- Steam Audio loads with the game (`dlopen` of `native/third_party/steamaudio/libphonon.dylib` next to `build/tests/boot`); `BL_TRACED_AUDIO`, the full-mix path in `dsound.c` and the `+dsp_on 0` on the command line are gone.
- Verified (headless, silent mixer): `sm_hub_1` 27088 triangles, traced; `sm_asylum_1` traced; the room buffer carries little at load (the club music is dry). Not verified: how voices and footsteps sound (a listening test).

## 2026-11-04: FSR 3 at native resolution as the smoothing (first as a test, `BL_FSR3=1`; now the default, below)

- The author asked how FSR 3 at native compares with MetalFX's native smoothing (FSR 4 is too heavy at native). This runs AMD's FSR 3 upscaler at 1:1 in place of MetalFX when the Upscaler is None and `BL_FSR3=1`. No menu entry yet; MetalFX stays the default.
- `third_party/fsr3`: the upscaler's HLSL and the core headers from the FidelityFX SDK (MIT, `SOURCE.txt` names the commit). `tools/fsr3_to_metal.py` turns seven passes (prepare inputs, luma pyramid, shading change pyramid, shading change, prepare reactivity, luma instability, accumulate) into Metal with dxc and spirv-cross and writes `runtime/d3d9/fsr3_shaders.h` (checked in, so the build needs neither tool). Options: HDR input on (the picture can pass 1 on an HDR screen), render-size motion vectors (the same size here), no inverted depth, no sharpening of its own (`taa_copy`'s still follows). The sampler becomes a constexpr one; each kernel's resources are listed by name; the two atomic textures are R32 textures over buffers, rows 256 bytes apart.
- `runtime/d3d9/fsr3_native.inc` (included in `metal_render.m` before `taa_setup`): the host side from AMD's `ffx_fsr3upscaler.cpp`: its textures and history pairs, the clears (first run, reset, and every frame's nearest-depth and pyramid ones), the constants and the passes in AMD's order, in one compute pass. The game's depth `d = alpha + beta / w` gives FSR 3's view depth terms directly (`alpha`, `beta`, `1/p00`, `1/p11`); units are inches (0.0254 m). No reactive or transparency mask; the exposure left to FSR 3 (1). The depth is copied to an R32 texture first (the shaders read it as a colour texture).
- `taa_setup` makes FSR 3's textures instead of the MetalFX scaler; `taa_resolve` runs `fsr3_encode` into `taa_out`; with FSR 3 the native jitter spans the whole pixel (Halton, 8 phases, AMD's count at 1:1) instead of half.
- Verified: all seven kernels and the helpers compile and make pipelines on the Metal device; one headless run (`+load autosave01`, Kilpatrick's office, 1920x1080) ran 700 frames with every frame through FSR 3 and no fault, and frame 600 looks right (no garbage, edges smooth). Not verified: how it looks in motion against MetalFX (user's window test).

## 2026-11-04: FSR 3 is the anti-aliasing with Upscaler None (MetalFX's native path removed)

- The author: "FSR3 native AA should just be the default when upscaling is off", and no menu entry ("a user shouldn't see this").
- Upscaler None now always runs FSR 3 at 1:1 (`fsr3_native.inc`); `BL_FSR3` is gone, and MetalFX no longer runs with None (no fallback). MetalFX and FSR 4 as upscalers are unchanged, as is MetalFX's half-pixel jitter when it is chosen at native quality.
- The Upscaler help text (`bl_options.c`) no longer says None uses MetalFX: "None draws it at full size and only smooths the edges." The log line says "none (FSR 3 at full size)".
- Verified: one headless run, `BL_UPSCALER=none`, `+load autosave01`, 500 frames, every frame through FSR 3, exit 0. Not verified: how it looks in motion (user's window test).

## 2026-11-04: FSR 3's reactive mask from the world view's see-through draws

- The author asked to improve FSR 3 native AA (supersampling too heavy). It had no reactive mask, so smoke, glows and glass leaned on the history like solid surfaces and could smear.
- A frame's blended draws are spread through its solid ones (decals among the brushes, an asylum frame: about 30 blended in 250), so a copy of the "solid only" picture for AMD's own mask pass (autogen) cannot be taken at one moment. Instead the draws mark it themselves.
- With Upscaler None the world view's passes on the back buffer get a sixth attachment, `reactive_texture` (R8, cleared with the frame's first pass like the other world-view targets). `d3d_shader_variant reactive` makes the shader (both the translated and the fixed-function ones) write `[[color(5)]]`: a solid draw writes 0 (clearing what it covers); a see-through draw is blended in with Max, by its alpha (SRCALPHA or ONE over INVSRCALPHA), its brightest channel (ONE, ONE) or that times its alpha (SRCALPHA, ONE). Decals (a depth bias), darkening blends (ZERO or DESTCOLOR first: the shadows), draws without colour, depth-only overlays and hair strands leave it alone. `clear_pipeline` carries the attachment (bit 4).
- `fsr3_native.inc` reads it as FSR 3's `r_reactive_mask` when this frame drew it (otherwise the empty mask). No transparency/composition mask.
- `BL_TAA_DUMP` also writes the mask as `taa_<slot>_reactive.png` with Upscaler None.
- Verified: one headless `sm_asylum_1` run, 602 frames, every frame through FSR 3; the mask marks only the bar's light cones (faintly, as bright as they add), walls, floor and props 0; the result picture clean. Not verified: smoke and glows in motion (user's window test).

## 2026-11-04: Hair strands: hidden hair skipped, 8x8 tiles (the asylum bar's slowdown)

- The author saw the asylum bar drop to 17 fps. A window run with `BL_GPU_STATS=2` in the bar: the world drawing, the post traces and the hair strands take most of the frame; the hair alone 3.4 to 8 ms a frame there and nothing elsewhere. Only Jeanette has strand hair (`jeanette_hair_1_hair.bin`, 93246 points, 80395 segments).
- `hair_run` now opens one encoder per stage (`hair_seg`, `hair_bin`, `hair_fine` in `BL_GPU_STATS=2`). Headless (`+load autosave09`, the elevator hall, Jeanette behind the wall) `hair_fine` took 4.26 ms of a 28 ms frame while drawing nothing: every pixel of every tile her strands project into went through all their segments, only to find each behind the wall.
- `hair_tiledepth` (new) works out each tile's farthest drawn depth (as w, the way `hair_fine` does each pixel's; 1e30 where nothing is drawn). `hair_seg` and `hair_scatter` leave a segment out of a tile when its nearer end is at or behind that depth: its coverage there is `saturate((ws - w) / fade)` = 0 for every pixel, so the picture is the same. Hidden hair now costs 0.11 ms (the frame 28 to 24 ms).
- The tiles are 8x8 pixels instead of 16x16 (`hair_fine` a group of 64, segments read 64 at a time; reach 5.66 instead of 11.32): each segment is tested by the pixels near it, a quarter as many. The nearest 8 kept and the blended rest do not depend on the order segments are read, so the result is the same. Jeanette close up in the bar (`SetOrigin((-880,600,-273))`): `hair_fine` 2.23 to 1.70 ms.
- Verified: headless, the old and new code side by side at that close-up (built in turn, same save and spot): the same hair; the frames differ only by her idle animation and the stage lights between runs. No GPU faults. Not verified: across the room in the author's window.
- Seen while testing: typing `print FindEntityByName("Jeanette").GetOrigin()` in the console crashes the game (bus error in client.dll at 0x10190F30); `FindPlayer().SetOrigin(...)` works.

## 2026-11-05: Ambient occlusion without its own frame history (the trails)

- The author saw the ambient occlusion ghost and trail behind moving people. Cause: the occlusion kept its own history (`ao_history`, textures 21/22) and its sampling pattern turned every frame under TAA, so the history blended old shadows into new frames; FSR 3 then smoothed the result over time a second time.
- Now the occlusion is worked out cleanly each frame: a fixed pattern (`ao_a.frame = 0`) with all 3 slices, the 4x4 depth-aware blur, then the full-size step. The `ao_history` shader and its pass are gone; FSR 3 does the only smoothing over time. When bounced light is on it keeps its own turning trace (into texture 21) and the occlusion gets a separate still trace. Contact shadows, haze and the rest still use the unchanged parameters. Strength is unchanged.
- Verified headless (asylum bar, `autosave09`, `SetOrigin((-880,600,-273))`, `BL_AO=show`, frames 700-705): the dark arc at the lower left and the smears beside the dancers are gone. Frame-to-frame change on a still wall 0.58 to 0.02, whole picture 8.35 to 1.84. Cost: `post_traces` 4.82 to 5.89 ms (the extra trace), `ao_pass4` 1.10 to 0.49 ms. Not verified: in the author's window.

## 2026-11-05: Ambient occlusion: no trails through FSR 3, longer reach

- With its own history gone the author still saw some trailing. Cause: the occlusion is multiplied into the picture before FSR 3, and where it moves over something that stays still (a dancer's occlusion on the floor, her moving arms) the motion vectors say nothing changed, so FSR 3 blended old frames in.
- `ao_react` (in the AO shader library, run by `fsr3_react` at the start of `fsr3_encode`) compares last frame's applied darkening, moved by the motion vectors, against the range of this frame's in the 3x3 around; past a difference of 0.015 it rises to 1 at 0.065. The result, kept with the see-through draws' mask where larger, is FSR 3's reactive input (which FSR 3.1 reads as shading change: less history, tighter clamp) in `fsr3.react`. The full-resolution occlusion is now drawn into ao_texture 23 and 30 in turn so last frame's is kept (`ao_now`, `ao_before`). Only Upscaler None (FSR 3 at native) uses it.
- The occlusion's reach (BL_AO_RADIUS) is 64 units instead of 32: room corners, the stage's base and the floor round people darken softly instead of in a thin line. Only the occlusion applied (`ao_a`) takes it; the bounced light's occlusion, the depth copies and the other effects sharing the parameters keep 32.
- BL_TAA_DUMP_FROM=f (new) starts BL_TAA_DUMP at frame f; its _reactive.png is the mask FSR 3 got.
- Verified headless (asylum bar, `autosave09`, `SetOrigin((-880,600,-273))`, `BL_AO=show`, frames 700-705; FSR 3's output against its input): pixels more than 16 levels behind around the dancers 0.89% without the mask, 0.12% with it; a still wall unchanged. post_traces about the same. Not verified: in the author's window. Seen, not changed: hard-edged patches on Jeanette's face where her low-poly facets meet.

## 2026-11-18: Release audit: fixes before a first public release

- The whole runtime, the build scripts and the README were read for bugs, unfinished work and waste. Everything below is checked by the build (no warnings) and the unit tests (101 checks, was 87). Not verified: in the game; no run was made.
- Crashes and wrong pictures: `sheet()` in `bl_options.c` checks the dialog is still the Options screen (Save, Load and message boxes read freed memory); `d3d_render_free` drops a freed surface from the waiting clears before its early return; `flush_clear_of` and `d3d_render_color_fill` use the whole surface as the viewport, so a full clear is not taken for the shadow sheet; `stat_render` registers all 8 colour targets (the reactive mask is at 5); `lamps_run` keys its reach table on the buffer's generation too; `fx_retire` sweeps expired upscalers every frame; the pause menu takes exactly `PAUSE_GLOWS` glows; fan draws are checked against count + 2 indices.
- Maps: a map that is not read or fails its checks now passes an empty world on, so the previous map's shadows, rain, window light, lighting and echo do not stay. The face index loop is bounded. The shadow remodel reader and the character remodel refuse damaged counts.
- Room echo (`traced_audio.c`): the trace thread rests unless a sound went through the echo in the last second and the camera moved; a new map is traced at once with its own camera; a refused map clears the echo; the thread is joined at exit; the 5-second debug line is gone. A missing `libphonon.dylib` stops the game with a clear message.
- Windows layer: a critical section set up twice keeps its slot (`cs_owner`); SIGPIPE is ignored and the open-file limit raised to 4096; a sound buffer smaller than one block is refused; file names with high bytes are converted between code page 1252 and UTF-8 both ways (`bl_cp1252_to_utf8`, `bl_utf8_to_cp1252`), so saves with accented names work.
- The experimental scene export hooks (`ue_scene.c`) do nothing unless `BL_UE_PLAY` is set, and no longer write through a null list.
- Build: `tools/build_tests.sh` links again (weak hooks for `bl_audio_note_map`, `bl_render_gi`, `bl_render_traces_reflections`). `tests/zlib_pilot.c` is gone (it tested translated zlib exports that are native now); `runtime_unit` tests the native path through a guest stack instead. New `tools/play.sh` starts the game in a window. README: build order fixed, removed switches dropped, missing ones added, a section on what a fresh build includes.
- Rebaked Lighting has its help text in the Options screen.
- Found, not changed (need a run or a decision): no autorelease pool round the game frame on the main thread; per-draw allocations in `setup_draw`; `lightmap_for` copying dynamic draws every frame; the every-frame `hdr_world` copy; the light probes' cache key (it includes the program's date, and nothing writes the cache, so probes have not loaded since 30 October); no application menu (Cmd+Q), no display-sleep hold, fatal errors only in the Terminal; the quest compass covers Santa Monica only.

## 2026-12-02: MTSR as an upscaler choice

- The Video tab's Upscaler drop-down has a fourth choice, MTSR (temporal super resolution, the folder `MTSR` beside `native/`, prebuilt `lib/libMTSR.a`). MetalFX, FSR 4 and None are unchanged. `BL_UPSCALER=mtsr` picks it from the command line. It is saved as number 3, so earlier saved choices keep their meaning.
- `runtime/d3d9/mtsr_glue.mm` wraps MTSR's C++ interface in two C functions (`bl_mtsr_create`, `bl_mtsr_encode`). `tools/link_boot.sh` builds it into the game only, with the library copied to `build/mtsr/` and `MTSR.metallib` to `build/tests/` (beside the game, so its shaders are not compiled at start). Without `../MTSR` the functions are null (weak, `-U`, also in `build_tests.sh`), and the choice is refused with a log line.
- `mtsr_setup` / `mtsr_encode` in metal_render.m give it the same picture, depth (Depth32Float, 0 near), motion vectors (scale w, h) and offset as the other scalers. The offset is negated, since MTSR takes it with y down, the opposite of MetalFX. Near and far come from the game's depth terms (`view_proj`). The see-through draws' reactive mask is drawn for it as for None; on frames with none, an all-zero mask is used. It uses the Upscaling Quality setting, down to 3x like FSR 4, and a whole-pixel offset like None. Its sharpening (0.5) follows the Sharpening box. The upscaler is held by fx_retire when replaced. If it can't be made, the game stops and the saved choice goes back to MetalFX.
- Verified headless (asylum bar, `autosave09`, `SetOrigin((-880,600,-273))`, `BL_UPSCALER=mtsr BL_UPSCALER_QUALITY=quality`, 1280x720 to 1920x1080, frames 700-710): the picture is correct. On still areas (a pillar, the stairs, the ceiling) the output changes 0.13-0.69 levels a frame against 0.41-3.24 in its jittered input. Fine detail is at or above the input's. Not verified: in the author's window; the drop-down itself.

## 2026-12-02: A resolution picked while playing is the real output size

- The author picked 1280x720 on the Video tab and the Metal HUD still showed 1920x1080. A live resolution change only resized the world view: the back buffer, its depth and the window's picture stayed at the game's start-up size, so MTSR went from 640x360 to 1920x1080.
- Now `out_apply` lets go of the back buffer's and its depth's textures (held by `fx_retire` until no frame in flight uses them) and sets the layer's drawable to the new size. `target_full` makes them at that size (`out_bb`, `out_ds`), and the game's draws, still laid out for its own size, are scaled to them by the existing texture-over-surface scaling (`set_viewport`, partial clears, `d3d_render_stretch`, `d3d_render_read_back`). The upscalers bring the world view up to that size, and macOS scales the picture to the screen. The window and the mouse keep the game's size (`client_w`/`client_h` unchanged).
- Sizes larger than the game's own are taken live again (the back buffer grows with them). Another shape still needs a restart, as before.
- Built and linked. Not seen in the author's window.

## 2026-12-08: Strand hair physics with tinyNeDO (Jeanette)

- MTSR at native now jitters over half a pixel, as MetalFX and FSR 4 do (FSR 3 at native, under None, keeps the whole pixel). Built, not run.
- Jeanette's strand hair swings. tinyNeDO (github.com/wrong-nebula/tinyNeDO, Apache-2.0, cloned to `third_party/tinyNeDO` at 2385370d) is a small neural solver for cloth and soft bodies. Its Metal side has no hair rods, so `runtime/d3d9/hair_sim.inc` adds them in Metal (stretch and bending, as its `rod_grad.wgsl`) and drives tinyNeDO's own Metal kernels from our Metal 4 command buffer. Nothing waits on the CPU. `tools/link_boot.sh` copies its shader and 22.5 KB of weights to `build/tinynedo/`; if they are missing, the game stops with a message.
- Up to 512 guide strands, spread over the hair, are simulated, using every point of each. Each frame the points as the game animated them are the targets. Roots and points within 0.3 in of the scalp follow them exactly. The rest are pulled back by a spring that is stiff near the scalp and soft from 2 in out (the pigtails). Bending is measured against the pose's own curves, so the styling holds. There is no gravity: the modelled hair already hangs, so the ends swing about the pose instead of sagging below it. Every drawn strand moves with its three nearest guides. Each frame is 2 substeps of 6 solver iterations. The simulation restarts from the pose after a cut, a teleport or a gap of more than a quarter second.
- The captured strand points are clip positions. `hair_capture` keeps that draw's world-to-clip rows (c8-c11 with the narrower view's y, the half pixel and the TAA offset) and their inverse, so `hs_target`/`hs_apply` go to world space and back. `hair_run` runs it before `hair_seg`. `BL_HAIR_SIM=0` turns it off (a test switch; no menu box).
- Checked: the build (no warnings); the shaders compiled offline; every buffer slot compared against tinyNeDO's own step (`tinynedo_metal.mm`). Not verified: in the game. No run was made.
- First run: her hair flew up and out all over (seen in a screenshot). The likely cause, found by reading: the clip-to-world matrix came from the hair draw's own c8-c11, which a character's draw may use for something else (the TAA skips skinned draws for this reason). That put the simulation in a warped space. `hsim_run` now takes the frame's world camera (`taa_world_cam`, the same one the motion vectors use) and adds the draw's half pixel and TAA offset. A frame with no world camera leaves the hair as animated. Also fixed: the solver moves a loose point at most 1.35 cm a substep, so walking would have left the ends behind. Each loose point is now carried along with its strand root's movement each frame (`hs_shift`), and the physics handles only the swing about the head. The offset limit went from 12 in to 6 in. Built; not run.
- Second run: no better. An offline test of the physics on Jeanette's strand file, with no game (`tests/hair_sim_test.m`), found the real fault. With a still head the hair stayed put, but turning it sent the strands out to the 6 in limit, stretched to 24-35 times their length. Her guide segments average 1.2 cm, some only 1 mm, against tinyNeDO's 2.7 cm. Bending stiffness grows as one over the two segments' lengths, so it was far outside what the solver was trained on. `hs_rest` now scales each bend's strength by its two lengths over 2.7 cm squared. Damping went from 1.2 to 4, and the loose ends' follow spring from 64 to 225 (it was near the frequency of a head turn). Offline, the furthest a loose end leaves the pose: about 0.2 in with a still head, 1.4 in turning the head ±20° (stretch at most x1.2), 1 in turning while walking, and 2.2 in after a sudden 70° turn, settled within a second. Built; not seen in the game.
- Third run: the hair held its shape but boiled; with `BL_HAIR_SIM=0` the boiling went away. The offline test now also has idle sway and nodding while talking, at uneven frame times, and measures frame-to-frame jitter (the second difference of each drawn point's offset). Nodding drove the drawn strands to jump up to 0.5 in from frame to frame: the solver's 6 iterations leave a slightly different answer each frame. More damping barely helped, and 24 iterations brought it under 0.1 in at four times the cost. Now the guides' offsets from the pose are smoothed (`HSIM_SMOOTH`, a quarter of the way each frame, in `hs_keep`; `hs_apply` reads the smoothed ones), with one solver step a frame instead of two, which is calmer and half the cost. Offline: a still head holds exactly, the worst jump while nodding is 0.04 in, and the loose ends swing about 0.25-0.5 in on head turns and 1 in after a sudden turn, settling within a second. Built; not seen in the game.
- Fourth run: the boiling was gone but the pigtails hardly moved. Two earlier fixes held them back. Each loose point was carried with its own root's movement, which cancelled most of a head turn's swing. And the solver may move a point only 1.35 cm a step. Now the loose points are carried by the scalp's average movement only (`hs_mean`, then `hs_shift`). Walking still brings the ends along, while a turn or nod is left to the physics. The step limit is now about 11 cm, the follow spring 150 (was 225), and the smoothing an eighth a frame (was a quarter). Swinging freely, strands stretched up to twice their length on sharp turns, so a new pass, `hs_len` (one thread per guide, after each solver step), walks out from the root and puts every rod back to its rest length, correcting the velocity to match. The offline test gained a walk-off-and-stop motion, the peak swing, and a zigzag count (points whose push reverses from one frame to the next, i.e. boiling). Offline, the loose ends now swing up to 3 in on a head turn (was 0.65), 4.6 in after a sudden turn (was 1.2), settling in about a second; 3 in walking off (was 0.65). Stretch is at most x1.06, and the zigzag is the same as the build that looked calm (1.5% of points while nodding). A still head holds exactly. Built; not seen in the game.
- Fifth run: "near perfect". The author asked for Jeanette's original fringe back, keeping the new pigtails. `tools/hair/make_strands.py` now leaves out the groom's fringe strands (kind 0, 3724 of 12851) and writes after the scalp list a second list: the centres of the game's own triangles to draw as the game draws them. For hair_1 these are the 194 non-scalp triangles, all of them fringe locks (each one's nearest groom strand is a fringe strand). `bl_detail_hair` reads the list (`own`, version 3 only), `hair_swap_for` matches those triangles the same way as the scalp's (`own_ib`), and the draw puts them down with the game's own vertices, texture and states, after the base and before the strands. The new `jeanette_hair_1_hair.bin` has 9127 strands, 59730 points and 50603 segments (was 93246 points), with the same scalp. Run with the old file, the tool gave a byte-identical copy of it, so nothing else changed. Offline physics on the new file: a still head holds, the swing is as before, and the zigzag is 2.1% while nodding. Built; not seen in the game.
- Sixth run: the game's fringe was back. The author asked for the fringe to have physics too, "soft and subtle". The fringe is the game's own triangles, so a new vertex shader variant, `sway` (d3d9_shader.h), handles it: it writes each vertex's clip position to `[[buffer(24)]]` (two float4 a vertex) and adds the clip offset stored after it. The fringe is drawn from a copy of its vertices (`own_vb`), so the vertex ids start at 0, and the variant is used in the world view only. In `hsim_run` a new kernel, `hs_sway`, takes each vertex to the world and steps a soft spring around it: 3 swings a second, damping 0.45, pushed only by the change in the point's speed. That speed is smoothed (0.15 a frame), so steady walking leaves the fringe where it is and uneven frame times don't shake it. The offset is weighted from 0 at the roots to 1 at the tips by distance from the scalp, eased in. It is limited softly to 0.4 in, never moves in towards the head (from the scalp's middle, now `hs_mean`'s second output), and is written back as a clip offset for the next frame's draw. A first version, driven by the measured frame time, shook the fringe while walking in a quick numeric check, and so did one stepped per frame; smoothing the speed fixed it. Offline (the test now tries the sway on the strand points): a still head stays put (0.001 in), the tips sway up to 0.25 in on head turns, 0.18 in while nodding, and 0.35 in after a sudden turn or when walking starts or stops; the frame-to-frame jitter averages 0.003 in at most. Built; not seen in the game.
- Seventh run: the GPU stalled ("not done on the GPU after 5 s") once Jeanette was drawn. The strands' own swap carries the same `sway_cap` as the fringe's, so `setup_draw` gave the strand draw the sway variant as well and bound the fringe's buffer (194 triangles' vertices) at `[[buffer(24)]]` over the strands' capture buffer. The strand shader then wrote its 59,730 points far past that buffer's end. The sway variant now applies only to a swap without strands (the fringe's draw). Built; not seen in the game.
- Eighth run: still stalled on the GPU once, and where it ran the fringe did not move. The per-vertex sway is gone: no vertex shader writes memory during the draw any more. One spring now drives the whole fringe (`hs_sway`, one thread), stepped round the scalp's middle (`hs_mean` mean[1]) at 2.2 swings a second, damped 0.35, at most 0.6 in. It writes the swing's clip-space step to `sway_buf[0]`, and the sway variant adds that times the vertex's weight (`sway_buf` after the first float4; none at the roots, all at the tips) through a read-only `[[buffer(24)]]`. It applies in any pass drawn to the back buffer outside the 2D view, not only once `view_state` is 1. Offline (`tests/hair_sim_test`, Metal validation on): 0.000 in at rest; turn 0.17 in; walk start/stop 0.54 in; jitter mean 0.01 in at most. All 860 dumped vertex shaders compile in the variant. Built; not seen in the game.

## 2026-12-10: Ambient occlusion lighter on people
- The author saw a dark, odd look around Jeanette's face and asked for the ambient occlusion to be looked at. The occlusion reaches 64 units (BL_AO_RADIUS since 2026-11-05) at power 2.2, the same on everything. A head is about 9 units across, so the hair, collar and shoulders shaded the whole face, and the hard-edged patches where her low-poly facets meet (seen on 2026-11-05) showed through.
- `ao_apply` (and `ao_show`) now read the reflection info. Where it marks a person (w below -0.5: skin, a character, an eye), only `AO_PEOPLE` (0.3) of the occlusion's strength is applied. The world, its reach and its power are unchanged. This applies only on frames whose info was drawn (`ao_params.people`, 1 otherwise).
- Built; not seen in the game.

## 2026-12-10: Jeanette's face: bump map on her features only, colour stains lifted
- Dark, grime-like lines stayed on Jeanette's face with the occlusion lowered on people and with contact shadows off (`BL_CONTACT=0`, the author's run). The cause was her face maps.
  - `jeanette_face_n.png` (made from the colour picture on 2026-10-26) had hard ridges along every edge of the texture's islands, along the mascara drips and round the brows, plus grain over all the skin.
  - `jeanette_face_u.png` had mottled dark stains on the forehead, cheeks and chin.
- `jeanette_face_n.png` keeps its bumps only on the eyes and lids (not the drips), the nose, the lips and the ear (feathered masks; a cut takes off the island edge beside the ear). It is flat everywhere else, about 93% of the map. The renderer's pores (face mask) are unchanged.
- `jeanette_face_u.png`: dark spots smaller than about 70 texels at 4096 are lifted to the skin round them, on plain skin only: not the eyes and their make-up, brows, nose, lips, ear or the hair pieces. The skin round them is a grey closing at quarter size; it keeps the edge between the white paint and the tan skin. Pore-sized grain (under 3 texels) and the alpha are kept. Written in place, no backup (as before for her textures).
- Not seen in the game.
- The author saw no change in the game and asked for her face to go back to the game's own. `jeanette_face_u.png`, `_r.png` and `_n.png` were copied back from `build/textures/characters_backup/jeanette_face_skirt_before_newtex/`: the game's own face artwork as it was before the author's new picture (2026-10-26). The skirt was not touched. The author's picture is still in `.../jeanette/Newtex/`.
- 2026-12-11: The author asked for her original textures, not upscaled ones. `jeanette_face_u.png`, `_r.png` and `_n.png` were removed from the jeanette folder (copies stay in `characters_backup/jeanette_face_skirt_before_newtex/`), and her face's line was taken out of `normals.txt`. The game now draws its own face texture, with no upscale, no made-up bump map and no roughness map. Her other textures (body, skirt, hair) are unchanged. Found along the way: the dark lines on her face went away only with everything off (`BL_DETAIL=0` plus `BL_UPSCALE=0` and the effects). Turning off only `BL_DETAIL`, the sharpening, or the shadows and contact shadows left them.
- 2026-12-11: The author compared her with the original game in the same scene: theirs is matte and evenly lit, ours was glossy with harsher light. Her face texture is now drawn exactly as the game draws it (`drawn_as_game` in metal_render.m, a list of texture names). There is no ps_detail lighting, shine, bumps or pores on it, and it is not split and rounded. Other characters and her body, hair and eyes are unchanged. Built; not yet seen.

## 2026-12-11: Jeanette's face lines: the surface depth's rounded edges on characters

- Cause found: "Surface Depth" (BL_SURFACE_DEPTH, default on, not in the author's saved settings) rounds outside corners from each draw's flat facing (bevel_run). Characters wrote their facing too, so the creases between a low-poly face's triangles (nose sides, brow ridge, cheeks) were taken for corners: colour smeared across them and the ridge brightened 18%. That was the bright stripe down her nose, the dark lines beside it and the brows looking lifted off the face. The earlier texture and lighting changes never reached it (her face goes through the game's own shader with Skin Scattering off).
- How found (headless, the author's go-ahead): `autosave09`, `SetOrigin((-905,450,-273))`, `BL_DRAW_STATS=740 BL_DRAW_DUMP=p1708:3` (her face's main draw) with `BL_DUMP_FRAME=741`. Her mesh, constants and texture rebuilt offline with the game's own vertex lighting came out soft and even, like the original game; ours had the stripe already in the HDR picture, with lamp shadows off as well. Her in-game normals are smooth; the near light is the map's own (`light` at -924 478 -192).
- Fix: skinned draws use surface variant 3, which writes a cleared facing (d3d9_shader.c), so bevel_run leaves characters alone. Walls, props and the rest unchanged.
- New debug aid: with BL_DUMP_DIR, BL_DRAW_DUMP also writes an indexed draw's stream-0 vertices and indices as `draw_<n>_mesh.bin` (header: nverts, stride, prims, index size, min index).
- Verified headless (same spot, frame 741/742): the stripe and lines are gone and her face matches the offline rebuild of the game's output. Not verified: the author's own window.

## 2026-12-23: Release audit: the second round of fixes

Checked without the game: nothing here has been seen in a running game yet.

- **Memory.** No clean-up scope (autorelease pool) surrounded a game frame, so Metal's pass objects were never freed. `frame_scope` (metal_render.m) ends one with each frame shown. `tests/render_loop.m`, new, draws 4000 frames with the real renderer: 145.78 MB at frame 1000 and 146.03 MB at frame 4000 (148.88 and 155.69 MB before).
- **Map loading.** A map's file is read once and shared (`bl_map_file`), its surfaces go straight to the lighting rebake (`bl_map_note` is in lm_bake.m now), and each folder's pack lists are kept. The map before's textures are dropped within 64 frames instead of 300 (`mtl4_drop_unused`). A damaged map no longer reads outside its file (three checks in bl_bsp.c and bl_props.c); `tests/map_damage.c`, new, reads damaged copies under the address checker.
- **Light probes for characters are gone** (`gi_probes.m`, `tests/gi_view.m`, `BL_GI_MIX`, `BL_GI_LOG`). Their files were matched by the program's date, so they had not loaded since 30 October. The Global Illumination box is the screen's own light alone, as it has been since.
- **Upscalers.** The Video tab lists only those the build has. FSR 4 with a resolution above 3840x2160 used to end the game: the size is refused before it is saved, and the game's own "Please note" box says why.
- **Drawing.** The world view is copied only for the rain and the pause menu; Escape reaches the game once the copy is there (0.1 s at most). Shadow cells left by people long gone no longer crowd out those drawn last. A pipeline that fails is logged once, not tried at every draw. A texture taken as changing gets its upscaled version back after 600 still frames. A character left out of the live lamps' trace leaves no stray triangles. Turning Rebaked Lighting off with HDR on no longer restarts the lighting load each frame. The hair physics no longer reads past the arrays it copies.
- **Mac.** A menu bar with Hide, Hide Others, Show All, Quit and Minimize (Cmd+Q closes as the close button does); the screen stays awake while the game is in use; a trackpad scrolls in whole wheel notches; a borderless picture stays below a camera; a crash, a fatal error and the game's message boxes show in a window.
- **Windows layer.** 46 calls that ended the game now fail as Windows documents (`bl_unsupported.c`); no module uses the 22 left. Caught errors no longer use up the 256 nested calls. A disk that tells upper and lower case apart works. Saves that cannot be copied to the new folder are reported, and a copy that stops half way is not taken for the whole.
- **Publishing.** The needed tinyNeDO files are in `third_party/nedo`, Steam Audio is the Apple silicon half with its licences, and the project has `LICENSE` (GPL version 3) and `THIRD_PARTY_NOTICES.md`. `fsr3_shaders.h` carries AMD's MIT text alone. `tools/fresh_copy.sh`, new, builds from only what git would publish. The textures drawn exactly as the game draws them are listed in `assets/drawn_as_game.txt`, not in code.
- **Tests.** `build_tests.sh` also builds `hair_sim_test`, `ue_scene_unit`, `map_damage` and `render_loop`. `objects_unit` could fail on a busy Mac because its readers had not started; it now waits for them.
- **Open.** vtmb-tweaks holds the text of GPL version 2 and names no version; its author has to say whether version 3 is all right too.
