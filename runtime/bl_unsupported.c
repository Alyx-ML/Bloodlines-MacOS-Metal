// Windows calls the game's modules contain and this runtime does not do: consoles, other
// programs, debug symbols, drag and drop, drawing with GDI. Each fails the way Windows
// documents for it, with the error code set, so the code that called it takes its own way
// out; each is logged the first time. Opening a web page is the one done for real.
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

#include "bl_win32.h"
#include "llasm_cpu.h"

enum { NOT_IMPLEMENTED = 120, INVALID_HANDLE = 6, PRIVILEGE_NOT_HELD = 1314 };

static uint32_t failed(const char *name, atomic_flag *said, uint32_t error, uint32_t result)
{
    if (!atomic_flag_test_and_set(said)) fprintf(stderr, "[win32] %s is not supported: it fails\n", name);
    if (error) bl_set_last_error(error);
    return result;
}

// name, arguments, error code (0: this call sets none), result
#define FAILS(name, args, error, result) \
    uint32_t bl_no_##name##_c args { static atomic_flag said; return failed(#name, &said, error, result); }
#define A1 (uint32_t)
#define A2 (uint32_t, uint32_t)
#define A3 (uint32_t, uint32_t, uint32_t)
#define A4 (uint32_t, uint32_t, uint32_t, uint32_t)
#define A5 (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t)
#define A7 (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t)
#define A9 (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t)
#define A10 (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t)
#define A12 (uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t)

FAILS(DialogBoxParamA, A5, NOT_IMPLEMENTED, 0xFFFFFFFF)
FAILS(RegQueryInfoKeyA, A12, 0, 120)  // the result is the error code
FAILS(CreateBitmap, A5, NOT_IMPLEMENTED, 0)
FAILS(CreateCompatibleBitmap, A3, NOT_IMPLEMENTED, 0)
FAILS(CreatePen, A3, NOT_IMPLEMENTED, 0)
FAILS(CreateRectRgn, A4, NOT_IMPLEMENTED, 0)
FAILS(DPtoLP, A3, NOT_IMPLEMENTED, 0)
FAILS(GetDIBits, A7, NOT_IMPLEMENTED, 0)
FAILS(GetPixel, A3, NOT_IMPLEMENTED, 0xFFFFFFFF)  // CLR_INVALID
FAILS(LPtoDP, A3, NOT_IMPLEMENTED, 0)
FAILS(Polyline, A3, NOT_IMPLEMENTED, 0)
FAILS(SetMapMode, A2, NOT_IMPLEMENTED, 0)
FAILS(SetPixel, A4, NOT_IMPLEMENTED, 0xFFFFFFFF)
FAILS(SetRectRgn, A5, NOT_IMPLEMENTED, 0)
FAILS(SetViewportOrgEx, A4, NOT_IMPLEMENTED, 0)
FAILS(Beep, A2, NOT_IMPLEMENTED, 0)
FAILS(CreateProcessA, A10, NOT_IMPLEMENTED, 0)
FAILS(GetConsoleMode, A2, INVALID_HANDLE, 0)
FAILS(GetExitCodeProcess, A2, INVALID_HANDLE, 0)
FAILS(GetThreadContext, A2, NOT_IMPLEMENTED, 0)
FAILS(HeapWalk, A2, NOT_IMPLEMENTED, 0)
FAILS(LockFile, A5, NOT_IMPLEMENTED, 0)
FAILS(OpenFile, A3, NOT_IMPLEMENTED, 0xFFFFFFFF)  // HFILE_ERROR
FAILS(PeekConsoleInputA, A4, INVALID_HANDLE, 0)
FAILS(ReadConsoleA, A5, INVALID_HANDLE, 0)
FAILS(SetConsoleMode, A2, INVALID_HANDLE, 0)
FAILS(SetFileTime, A4, NOT_IMPLEMENTED, 0)
FAILS(SetLocalTime, A1, PRIVILEGE_NOT_HELD, 0)
FAILS(SuspendThread, A1, NOT_IMPLEMENTED, 0xFFFFFFFF)
FAILS(UnlockFile, A5, NOT_IMPLEMENTED, 0)
FAILS(WriteConsoleA, A5, INVALID_HANDLE, 0)
FAILS(StackWalk64, A9, NOT_IMPLEMENTED, 0)
FAILS(SymFromAddr, A5, NOT_IMPLEMENTED, 0)
FAILS(SymFunctionTableAccess64, A3, NOT_IMPLEMENTED, 0)
FAILS(SymGetLineFromAddr64, A5, NOT_IMPLEMENTED, 0)
FAILS(SymGetModuleInfo64, A4, NOT_IMPLEMENTED, 0)
FAILS(RegisterDragDrop, A2, 0, 0x80004001)  // E_NOTIMPL
FAILS(RevokeDragDrop, A1, 0, 0x80040100)  // DRAGDROP_E_NOTREGISTERED
FAILS(DragQueryFileA, A4, 0, 0)
FAILS(Shell_NotifyIconA, A2, NOT_IMPLEMENTED, 0)
FAILS(mciSendCommandA, A4, 0, 306)  // MCIERR_DEVICE_NOT_INSTALLED

// A 64-bit result, its high half in edx.
uint32_t bl_no_SymGetModuleBase64_c(uint32_t, uint32_t, uint32_t)
{
    static atomic_flag said;
    _cpu *cpu = bl_thread_cpu;
    edx = 0;
    return failed("SymGetModuleBase64", &said, NOT_IMPLEMENTED, 0);
}

uint32_t bl_no_CoCreateInstance_c(uint32_t, uint32_t, uint32_t, uint32_t, uint32_t out)
{
    static atomic_flag said;
    if (out) *(uint32_t *)bl_g2h(out) = 0;
    return failed("CoCreateInstance", &said, 0, 0x80040154);  // REGDB_E_CLASSNOTREG
}

void bl_no_ReleaseStgMedium_c(uint32_t) {}

// The one drive there is, as GetLogicalDrives says.
uint32_t bl_k32_GetLogicalDriveStringsA_c(uint32_t len, uint32_t buf)
{
    static const char drives[] = "C:\\\0";
    if (len < sizeof drives - 1 || !buf) return sizeof drives;  // the room it needs
    memcpy(bl_g2h(buf), drives, sizeof drives);
    return sizeof drives - 1;  // less the last 0
}

// Opens web pages in the browser. Any other file or program is "not found".
uint32_t bl_shell_ShellExecuteA_c(uint32_t, uint32_t, uint32_t file, uint32_t, uint32_t, uint32_t)
{
    extern char **environ;
    const char *url = file ? bl_g2h(file) : "";
    pid_t pid;
    char *argv[] = {"open", (char *)url, NULL};
    if ((!strncasecmp(url, "https://", 8) || !strncasecmp(url, "http://", 7)) &&
        !posix_spawn(&pid, "/usr/bin/open", NULL, NULL, argv, environ))
        return 42;  // over 32: done
    fprintf(stderr, "[win32] ShellExecute: not opened: %s\n", url);
    return 2;  // SE_ERR_FNF
}
