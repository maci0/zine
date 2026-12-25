/*
 * Console demo for Zine: a table of answers from kernel32.dll and of primes,
 * printed by a 32-bit Windows program without a C runtime.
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
__declspec(dllimport) DWORD __stdcall GetVersion(void);
__declspec(dllimport) HANDLE __stdcall GetModuleHandleA(const char *lpModuleName);
__declspec(dllimport) DWORD __stdcall GetTickCount(void);
__declspec(dllimport) DWORD __stdcall GetCurrentProcessId(void);
__declspec(dllimport) const char *__stdcall GetCommandLineA(void);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);

#define RULE 23              /* the column of the line between label and value */
#define END 59               /* the column of the right border */
#define LIMIT 3000           /* the primes are counted up to here */

static char line[END + 3];
static char composite[LIMIT + 1];

/* Copies what fits of `text` before the right border; returns the next column. */
static int put(int at, const char *text) {
    while (*text && at < END - 1) line[at++] = *text++;
    return at;
}

static int put_number(int at, DWORD v, DWORD base, int digits) {
    char text[12];
    int i = 11;
    text[i] = '\0';
    do {
        text[--i] = "0123456789ABCDEF"[v % base];
        v /= base;
    } while (v > 0 || 11 - i < digits);
    return put(at, text + i);
}

/* Fills the line with blanks between borders, or with a rule. */
static void begin(int is_rule, int columns) {
    int i;
    for (i = 0; i <= END; i++) line[i] = is_rule ? '-' : ' ';
    line[0] = line[END] = is_rule ? '+' : '|';
    if (columns == 2) line[RULE] = line[0];
}

static void end(void) {
    DWORD written;
    line[END + 1] = '\r';
    line[END + 2] = '\n';
    WriteFile(GetStdHandle((DWORD)-11), line, sizeof(line), &written, (void *)0);
}

static void rule(int columns) {
    begin(1, columns);
    end();
}

/* Starts a row and returns the column of its value. */
static int row(const char *label) {
    begin(0, 2);
    put(2, label);
    return RULE + 2;
}

static void cross_out_composites(void) {
    int n, m;
    for (n = 2; n * n <= LIMIT; n++)
        if (!composite[n])
            for (m = n * n; m <= LIMIT; m += n) composite[m] = 1;
}

void mainCRTStartup(void);

void mainCRTStartup(void) {
    DWORD version = GetVersion();
    int at, from, n;

    rule(1);
    begin(0, 1);
    put(2, "Zine console demo: 32-bit, imports only kernel32.dll");
    end();
    rule(2);
    at = put_number(put(row("GetVersion"), "Windows "), version & 0xFF, 10, 1);
    at = put_number(put(at, "."), version >> 8 & 0xFF, 10, 1);
    put_number(put(at, ", build "), version >> 16, 10, 1);
    end();
    put_number(put(row("GetModuleHandleA"), "loaded at 0x"), (DWORD)(uintptr_t)GetModuleHandleA((void *)0), 16, 8);
    end();
    put_number(row("GetCurrentProcessId"), GetCurrentProcessId(), 10, 1);
    end();
    put(put_number(row("GetTickCount"), GetTickCount(), 10, 1), " ms");
    end();
    put(row("GetCommandLineA"), GetCommandLineA());
    end();
    rule(2);
    cross_out_composites();
    for (from = 1; from < LIMIT; from += 1000) {
        DWORD primes = 0, i;
        for (n = from; n < from + 1000; n++) primes += n > 1 && !composite[n];
        at = row("Primes");
        put_number(put(put_number(9, (DWORD)from, 10, 1), " to "), (DWORD)from + 999, 10, 1);
        for (i = 0; i < primes / 6; i++) at = put(at, "#");
        put_number(at + 1, primes, 10, 1);
        end();
    }
    rule(2);
    ExitProcess(0);
}

#else

#include <stdio.h>

int main(void) {
    puts("Zine console demo source (cross-compile with -target x86-windows-gnu).");
    return 0;
}

#endif
