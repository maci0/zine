/* Minimal CPU benchmark that uses only KERNEL32.dll (no CRT) */
/* Compiled with: zig cc -target x86-windows-gnu -O2 -nostdlib -fno-builtin -lkernel32 */
/* -fno-builtin keeps strcpy/strcat/fill loops from becoming CRT memcpy
   or memset calls unavailable under -nostdlib. The two large arrays are
   static to avoid CRT __alloca. They measure memory like local arrays. */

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
   ms directly, so no 64-bit division is needed: ___divdi3 has no definition
   under -nostdlib and the link would fail. 32-bit rates below divide `r` (up to
   ~2e9 for integer at native speed) over the measured elapsed ms; that division
   is 32-bit and links. */
static long get_ms(void) {
    return (long)GetTickCount64();
}

/* Measured elapsed guest ms of the last timed loop, set by each
   bench_* at loop exit. main divides by this, not DURATION_MS: a
   loop checked once per BENCH_BATCH overshoots the budget by up to
   one batch, and at the 100 ms slow budget that overshoot is a
   large share of the run. */
static long bench_elapsed_ms;

/* Observable sink for the timed loops' results. It must keep every
   batch live at -O2 without being counted as work done, which would inflate the
   rate where the count is small (the 100 ms interpreter PE's sieve completes
   only ~40 iterations). A volatile file-scope accumulator is an observable use
   the compiler cannot delete or fold, and it stays out of `iters`, so each rate
   is exactly ops/elapsed. main reads it once per test. */
static volatile long bench_sink;

/* How long each test runs, in guest milliseconds. The runner overrides it
   (-DDURATION_MS=) for the modes whose interpreter makes 3 seconds of guest
   time cost minutes of wall time; the rates printed below are per second
   whatever the duration, so two durations stay comparable. */
#ifndef DURATION_MS
#define DURATION_MS 3000
#endif
/* Iterations between the two clock reads of the timed loops. The duration
   can only end on a batch boundary, so this, not DURATION_MS, is what sets how
   long a loop can overshoot: on the software interpreters one 10000-iteration
   batch of bench_integer already costs minutes, and no shorter guest duration
   can cut that. The runner lowers it for those modes. */
#ifndef BENCH_BATCH
#define BENCH_BATCH 10000
#endif
/* Rank tag printed on every result line; the runner refuses a run
   whose lines do not carry the rank it built with, which catches a stale or
   foreign PE. Overridable with -DBENCH_RANK="..."; default matches the runner. */
#ifndef BENCH_RANK
#define BENCH_RANK "rank"
#endif
/* Rates are per guest second: ops * 1000 / elapsed_ms (the *1000
   forms in main). Never a rounded SECONDS divisor, which would be 1 s at the
   100 ms interpreter budget and understate every slow-mode rate 10x, and never
   the budget DURATION_MS, which overstates by the final batch's overshoot.
   bench_elapsed_ms is the measured loop time. */

static long bench_sieve(void) {
    long iters = 0;
    static char flags[8192];
    long batch_sink = 0;
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i, k;
        for (i = 0; i < 8192; i++) flags[i] = 1;
        for (i = 2; i < 8192; i++)
            if (flags[i]) for (k = i+i; k < 8192; k += i) flags[k] = 0;
        iters++;
        /* Per-iteration sink, same reason as bench_memory: the
           post-loop sum observes only the last iteration, so -O2
           could collapse all but the last identical sieve run.
           One byte per iteration keeps every run live without
           inflating the count. */
        batch_sink = (batch_sink + (unsigned char)flags[8191] + (unsigned char)flags[4096]) & 255;
    }
    bench_elapsed_ms = get_ms() - start;
    /* Result sink (see bench_sink): count the final sieve state
       once, outside the loops. */
    {
        int i;
        long sink = batch_sink;
        for (i = 0; i < 8192; i++) sink += flags[i];
        bench_sink = sink;
        return iters;
    }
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
    bench_elapsed_ms = get_ms() - start;
    /* Result sink (see bench_sink): without an observable use the
       -O2 compiler proves a..d dead and deletes the whole batch, and test 1
       would time only the clock read. The volatile store keeps every iteration
       live. */
    bench_sink = (long)(a ^ b ^ c ^ d);
    return iters;
}

static long bench_string(void) {
    long iters = 0;
    long batch_sink = 0;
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
        /* Per-batch sink, same reason as bench_memory: the post-loop
           sum observes only the last batch. Masked so the op count
           iters stays exact: three string ops per iteration
           (strcpy, strcat, strcpy). The strcmp the host bench counts as its
           fourth op has no counterpart here. */
        iters += 3 * BENCH_BATCH;
        batch_sink = (batch_sink + (unsigned char)a[0] + (unsigned char)b[0]) & 255;
    }
    bench_elapsed_ms = get_ms() - start;
    /* Result sink, same reason as bench_integer: the strcpy/strcat writes to
       stack a[]/b[] are dead at -O2 without it. Sum the final buffers so each
       batch's writes stay observable. */
    {
        int j;
        long sink = batch_sink;
        for (j = 0; a[j]; j++) sink += a[j];
        for (j = 0; b[j]; j++) sink += b[j];
        bench_sink = sink;
        return iters;
    }
}

static long bench_memory(void) {
    long iters = 0;
    long batch_sink = 0;
    static char buf[65536];
    long start = get_ms();
    while (get_ms() - start < DURATION_MS) {
        int i;
        for (i = 0; i < 65536; i++) buf[i] = (char)0xAA;
        for (i = 0; i < 32768; i++) buf[32768+i] = buf[i];
        /* Per-iteration sink into a masked accumulator: the count
           iters stays exact, and every fill/copy stays observable.
           One byte read per 96 KiB moved. */
        iters++;
        batch_sink = (batch_sink + (unsigned char)buf[0]) & 255;
    }
    bench_elapsed_ms = get_ms() - start;
    /* Result sink, same reason as bench_integer: the fill and copy
       touch only a static buffer nothing else reads, so -O2 may
       delete every batch but the last on another compiler. */
    {
        int i;
        long sink = batch_sink;
        for (i = 0; i < 65536; i += 64) sink += (unsigned char)buf[i];
        bench_sink = sink;
        return iters;
    }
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

    /* Per-second rates from the measured elapsed ms: ops*1000/elapsed.
       Integer/string count 2/3 ops per inner iteration (see the benches);
       memory moves 96 KiB per iteration (64 KiB fill + 32 KiB copy), so its
       KB/s is iters/s * 96 (the host build moves 1.5 MiB per iteration).
       r*1000 wraps a 32-bit long at native rates, so split r into quotient and
       remainder over the elapsed ms: the per-second value is p = (r/e)*1000 +
       ((r%e)*1000)/e, and the Kops/s print is p/1000.
       bench_elapsed_ms is set by each bench before it returns. A non-positive
       elapsed means the clock never advanced (budget 0, or a virtual/frozen
       guest clock): refuse by exiting non-zero without a rate. Checked after
       every bench below, before its rate prints. */
    {
        long e, p;
        print("1. Integer Arithmetic... ");
        r = bench_integer();
        if (bench_elapsed_ms <= 0) { print("REFUSED: non-positive elapsed ms (clock did not advance); no rate measured\n"); ExitProcess(1); }
        e = bench_elapsed_ms;
        { volatile long sink_read = bench_sink; (void)sink_read; }
        p = (r / e) * 1000L + ((r % e) * 1000L) / e;
        print_num(p / 1000); print(" Kops/s "); print(BENCH_RANK); print("\n");

        print("2. Memory Bandwidth...   ");
        r = bench_memory();
        if (bench_elapsed_ms <= 0) { print("REFUSED: non-positive elapsed ms (clock did not advance); no rate measured\n"); ExitProcess(1); }
        e = bench_elapsed_ms;
        { volatile long sink_read = bench_sink; (void)sink_read; }
        print_num(((r / e) * 1000L + ((r % e) * 1000L) / e) * 96); print(" KB/s "); print(BENCH_RANK); print("\n");

        print("3. String Operations...  ");
        r = bench_string();
        if (bench_elapsed_ms <= 0) { print("REFUSED: non-positive elapsed ms (clock did not advance); no rate measured\n"); ExitProcess(1); }
        e = bench_elapsed_ms;
        { volatile long sink_read = bench_sink; (void)sink_read; }
        p = (r / e) * 1000L + ((r % e) * 1000L) / e;
        print_num(p / 1000); print(" Kops/s "); print(BENCH_RANK); print("\n");

        print("4. Sieve (primes)...     ");
        r = bench_sieve();
        if (bench_elapsed_ms <= 0) { print("REFUSED: non-positive elapsed ms (clock did not advance); no rate measured\n"); ExitProcess(1); }
        e = bench_elapsed_ms;
        { volatile long sink_read = bench_sink; (void)sink_read; }
        print_num((r / e) * 1000L + ((r % e) * 1000L) / e); print(" iterations/sec "); print(BENCH_RANK); print("\n");
    }

    print("\n=== Done ===\n");
    ExitProcess(0);
}
