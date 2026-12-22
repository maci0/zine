/*
 * Minimal 32-bit Win32 PE console demo for Zine's browser WASM sandbox.
 * Cross-compiled in CI with:
 *   zig cc -target x86-windows-gnu -Os -fno-builtin -nostdlib -lkernel32 -Wl,--subsystem,console -Wl,--entry,mainCRTStartup docs/site/demo.c -o demo.exe
 * Also compiles cleanly under host cc -Wall -Wextra -Werror (tests/check.sh check_c).
 */

#ifdef _WIN32

#include <stdint.h>

typedef uint32_t DWORD;
typedef int32_t BOOL;
typedef void *HANDLE;

__declspec(dllimport) HANDLE __stdcall GetStdHandle(DWORD nStdHandle);
__declspec(dllimport) BOOL __stdcall WriteFile(
    HANDLE hFile, const void *lpBuffer, DWORD nNumberOfBytesToWrite,
    DWORD *lpNumberOfBytesWritten, void *lpOverlapped);
__declspec(dllimport) DWORD __stdcall GetTickCount(void);
__declspec(dllimport) DWORD __stdcall GetCurrentProcessId(void);
__declspec(dllimport) const char *__stdcall GetCommandLineA(void);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);

static void write_str(HANDLE h, const char *s) {
    DWORD len = 0;
    DWORD written = 0;
    while (s[len] != '\0') {
        len++;
    }
    if (len > 0) {
        WriteFile(h, s, len, &written, (void *)0);
    }
}

static void write_u32(HANDLE h, DWORD v) {
    char buf[16];
    int i = 0;
    if (v == 0) {
        write_str(h, "0");
        return;
    }
    while (v > 0 && i < 15) {
        buf[i++] = (char)('0' + (v % 10));
        v /= 10;
    }
    while (i > 0) {
        char c = buf[--i];
        DWORD written = 0;
        WriteFile(h, &c, 1, &written, (void *)0);
    }
}

void mainCRTStartup(void);

void mainCRTStartup(void) {
    HANDLE out = GetStdHandle((DWORD)-11);
    write_str(out, "=============================================\r\n");
    write_str(out, " Zine Browser WASM Demo (32-bit Win32 PE)\r\n");
    write_str(out, "=============================================\r\n");
    write_str(out, "Executed x86 PE instructions inside zine.wasm32.wasm.\r\n");
    write_str(out, "GetCurrentProcessId() = ");
    write_u32(out, GetCurrentProcessId());
    write_str(out, "\r\nGetTickCount()        = ");
    write_u32(out, GetTickCount());
    write_str(out, " ms\r\nGetCommandLineA()     = ");
    write_str(out, GetCommandLineA());
    write_str(out, "\r\nStatus: kernel32.dll thunks dispatched cleanly via INT 0xFE.\r\n");
    ExitProcess(0);
}

#else

#include <stdio.h>

int main(void) {
    puts("Zine browser WASM demo source (cross-compile with -target x86-windows-gnu).");
    return 0;
}

#endif
