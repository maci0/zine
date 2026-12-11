/* Minimal CPU benchmark — uses only KERNEL32.dll (no CRT) */
/* Compiled with: zig cc -target x86-windows-gnu -O2 -nostdlib -fno-builtin -lkernel32 */
/* -fno-builtin keeps the hand-written strcpy/strcat/fill loops below as loops:
   without it the compiler rewrites them into calls to the CRT's memcpy and
   memset, which -nostdlib has no definition for. The two large arrays are
   static for the same reason: a local this size is allocated through
   __alloca, which only the CRT provides. Both measure memory the same way a
   local would, so the numbers are unaffected. */

typedef unsigned long DWORD;
typedef int BOOL;
typedef void* HANDLE;

#define STD_OUTPUT_HANDLE ((DWORD)-11)

__declspec(dllimport) HANDLE __stdcall GetStdHandle(DWORD nStdHandle);
__declspec(dllimport) BOOL __stdcall WriteFile(HANDLE hFile, const void* lpBuffer, DWORD nNumberOfBytesToWrite, DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);
__declspec(dllimport) unsigned long long __stdcall GetTickCount64(void);

static HANDLE hStdout;

static void print(const char* s) {
    DWORD len = 0, written;
    while (s[len]) len++;
    WriteFile(hStdout, s, len, &written, 0);
}

static void print_num(long n) {
    char buf[20];
    int i = 19;
    int neg = 0;
    if (n < 0) { neg = 1; n = -n; }
    buf[i] = 0;
    if (n == 0) buf[--i] = '0';
    while (n > 0) { buf[--i] = '0' + (char)(n % 10); n /= 10; }
    if (neg) buf[--i] = '-';
    print(&buf[i]);
}

/* Monotonic ms timer: GetTickCount64, never GetSystemTime.
   GetSystemTime steps with NTP/manual changes, so elapsed time can
   go backwards or jump past the budget; GetTickCount64 is monotonic
   (zine: runtime.monoMilliTimestamp; Windows: uptime ms) and returns
   ms directly, so no 64-bit division is needed — ___divdi3 has no
   definition under -nostdlib and the link would fail. 32-bit rates
   below divide `r` (up to ~2e9 for integer at native speed) by
   SECONDS (1, 3, ...); that division is 32-bit and links. */
static long get_ms(void) {
    return (long)GetTickCount64();
}

/* How long each test runs, in guest milliseconds. The runner overrides it
   (-DDURATION_MS=) for the modes whose interpreter makes 3 seconds of guest
   time cost minutes of wall time; the rates printed below are per second
   whatever the duration, so two durations stay comparable. */
#ifndef DURATION_MS
#define DURATION_MS 3000
#endif
/* Iterrations between the two clock reads of the timed loops. The duration
   can only end on a batch boundary, so this, not DURATION_MS, is what sets how
   long a loop can overshoot: on the software interpreters one 10000-iteration
   batch of bench_integer already costs minutes, and no shorter guest duration
   can cut that. The runner lowers it for those modes. */
#ifndef BENCH_BATCH
#define BENCH_BATCH 10000
#endif
/* Rates are per guest second: divide by the actual duration in ms
   (x1000 below via the *1000 forms in main), never by a rounded-up
   SECONDS — at the 100 ms interpreter budget that divisor was 1 s,
   understating every slow-mode rate 10x against the 3000 ms modes. */

static long bench_sieve(void) {
    long iters = 0;
    static char flags[8192];
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i, k;
        for (i = 0; i < 8192; i++) flags[i] = 1;
        for (i = 2; i < 8192; i++)
            if (flags[i]) for (k = i+i; k < 8192; k += i) flags[k] = 0;
        iters++;
    }
    return iters;
}

static long bench_integer(void) {
    long iters = 0;
    int a = 13, b = 7, c = 31, d = 0;
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i;
        for (i = 0; i < BENCH_BATCH; i++) {
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
        }
        iters += 2 * BENCH_BATCH;
    }
    /* Result sink: without an observable use the -O2 compiler proves
       a..d dead and deletes the whole batch (add $0x4e20, no imul
       in the loop), so test 1 timed only the clock read. Folding the
       final state into the return keeps every iteration live; the
       cost is one add per timed run, outside the loops. */
    return iters + ((a ^ b ^ c ^ d) & 255);
}

static long bench_string(void) {
    long iters = 0;
    char a[256], b[256];
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i;
        for (i = 0; i < BENCH_BATCH; i++) {
            /* manual strcpy */
            const char* s = "The quick brown fox jumps over the lazy dog 0123456789";
            const char* s2 = " ABCDEFGHIJKLMNOPQRSTUVWXYZ";
            int j = 0;
            int k = 0;
            int l = 0;
            while (s[j]) { a[j] = s[j]; j++; }
            a[j] = 0;
            /* manual strcat */
            while (s2[k]) { a[j+k] = s2[k]; k++; }
            a[j+k] = 0;
            /* manual strcpy */
            while (a[l]) { b[l] = a[l]; l++; }
            b[l] = 0;
        }
        iters += 4 * BENCH_BATCH;
    }
    /* Result sink, same reason as bench_integer: the strcpy/strcat
       writes to stack a[]/b[] were dead at -O2 and deleted. Sum the
       final buffers so each batch's writes stay observable. */
    {
        int j;
        long sink = 0;
        for (j = 0; a[j]; j++) sink += a[j];
        for (j = 0; b[j]; j++) sink += b[j];
        return iters + sink;
    }
}

static long bench_memory(void) {
    long iters = 0;
    static char buf[65536];
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i;
        for (i = 0; i < 65536; i++) buf[i] = (char)0xAA;
        for (i = 0; i < 32768; i++) buf[32768+i] = buf[i];
        iters++;
    }
    return iters;
}

/* The mingw entry point: named by the linker, not called from here. */
void mainCRTStartup(void);

void mainCRTStartup(void) {
    long r;
    hStdout = GetStdHandle(STD_OUTPUT_HANDLE);

    print("=== CPU Benchmark ===\n");
    print_num(DURATION_MS / 1000);
    print(".");
    print_num((DURATION_MS % 1000) / 100);
    print_num((DURATION_MS % 100) / 10);
    print_num(DURATION_MS % 10);
    print(" second(s) per test, 4 tests\n\n");

    /* Per-second rates from the actual ms budget: ops*1000/DURATION_MS.
       Integer/string count 2/4 ops per inner iteration (see the
       benches); memory moves 64 KiB per iteration (64 KiB fill +
       32 KiB copy = 96 KiB in the host build's units was 1.5 MiB;
       here print KB/s = iters*96 KiB = iters*98304 B ~ iters*96 KB,
       kept as iters*64*3/2 to stay in 32-bit: iters*192/2 = iters*96). */
    /* per_sec without overflow: r*1000 wraps 32-bit long at native
       rates, so split r into quotient/remainder over DURATION_MS. */
    print("1. Integer Arithmetic... ");
    r = bench_integer();
    print_num(((r / DURATION_MS) * 1000L + ((r % DURATION_MS) * 1000L) / DURATION_MS) / 1000); print(" Kops/s\n");

    print("2. Memory Bandwidth...   ");
    r = bench_memory();
    print_num(((r / DURATION_MS) * 1000L + ((r % DURATION_MS) * 1000L) / DURATION_MS) * 96); print(" KB/s\n");

    print("3. String Operations...  ");
    r = bench_string();
    print_num(((r / DURATION_MS) * 1000L + ((r % DURATION_MS) * 1000L) / DURATION_MS) / 1000); print(" Kops/s\n");

    print("4. Sieve (primes)...     ");
    r = bench_sieve();
    print_num((r / DURATION_MS) * 1000L + ((r % DURATION_MS) * 1000L) / DURATION_MS); print(" iterations/sec\n");

    print("\n=== Done ===\n");
    ExitProcess(0);
}
