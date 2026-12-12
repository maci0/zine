/* _POSIX_C_SOURCE before the includes: the timed loops below use
   clock_gettime(CLOCK_MONOTONIC), which a strict -std=c99 hides. */
#define _POSIX_C_SOURCE 199309L
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* Guest budget in milliseconds (the runner overrides it with
   -DDURATION_MS= for short runs). Rates divide by the measured
   elapsed, so any budget stays per-second comparable. */
#ifndef DURATION_MS
#define DURATION_MS 3000
#endif
#define DURATION (DURATION_MS / 1000.0)

/* Rank tag printed on every result line. The runner
   (tests/benchmark.sh) refuses a run whose lines do not carry the
   rank it built with, so a stale or foreign binary cannot pass with
   four rate-shaped lines of its own. Overridable at build time with
   -DBENCH_RANK="..."; the default matches the runner. */
#ifndef BENCH_RANK
#define BENCH_RANK "rank"
#endif

/* Guest budget in seconds. ZINE_BENCH_DURATION_MS (ms) in the
   environment overrides it for smoke runs (the check_bench gate
   step); unset or unparsable keeps DURATION. */
static double bench_duration = DURATION;

/* Monotonic wall clock, not clock(): the Win32 guest times with
   GetTickCount64 (wall ms), so the host side of a cross-mode rate
   comparison must time the same unit. clock() is CPU time: under
   load it advances slower than wall time, the host loop runs past
   its budget in wall seconds it never charges, and its printed
   rate reads high against every guest mode timed by the wall.
   clock_gettime(CLOCK_MONOTONIC) is the host twin of
   GetTickCount64 and pauses neither for preemption nor sleeps. */
static struct timespec bench_start;
static void start_timer(void) { clock_gettime(CLOCK_MONOTONIC, &bench_start); }
static double elapsed_sec(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)(now.tv_sec - bench_start.tv_sec)
         + (double)(now.tv_nsec - bench_start.tv_nsec) / 1000000000.0;
}

/* Measured elapsed seconds of the last timed loop. Rates divide by
   this, not by DURATION: a loop that checks the clock once per batch
   overshoots DURATION by up to one batch, and dividing the count by
   the budget credits that overshoot batch's work to a second it did
   not run in. At 3 s native the overshoot is a fraction of a percent;
   it is still the wrong denominator. */
static double bench_elapsed;

/* Observable sink for the timed loops' results. The sink must keep
   every batch live at -O2 without being counted as work done: it
   used to be folded into the returned op count masked to 255,
   which inflated the printed rate by up to 255 phantom ops --
   negligible at native speed, but on the 100 ms interpreter PE the
   sieve runs only ~40 iterations, so the phantom count overstated
   its rate by over 10%. A volatile file-scope accumulator is an
   observable use the compiler cannot delete or fold, and it stays
   out of `iters`, so the rate is exactly ops/elapsed. */
static volatile long bench_sink;

static long bench_integer(void) {
    long iters = 0; int a = 13, b = 7, c = 31, d = 0;
    start_timer();
    while (elapsed_sec() < bench_duration) {
        int i; for (i = 0; i < 10000; i++) {
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
        } iters += 20000;
    }
    bench_elapsed = elapsed_sec();
    /* Result sink (see bench_sink): without an observable use -O2
       deletes the batch (a..d dead) and test 1 times only clock(). */
    bench_sink = (long)(a ^ b ^ c ^ d);
    return iters;
}
static long bench_memory(void) {
    long iters = 0; char *buf = (char*)malloc(1024*1024);
    long batch_sink = 0;
    /* A failed allocation did no work: leave bench_elapsed a
       non-positive value so main refuses this test (no rate for
       work that did not run) instead of dividing by the previous
       test's elapsed under a fresh-looking rate. */
    if (!buf) { bench_elapsed = 0; return 0; }
    start_timer();
    while (elapsed_sec() < bench_duration) {
        memset(buf,0xAA,1024*1024); memcpy(buf+512*1024,buf,512*1024); iters+=1;
        /* Per-iteration sink into a masked accumulator: without an
           observable use the -O2 loop was deleted whole (buf freed
           unread) and test 2 timed only clock(). One byte per 1.5 MiB. */
        batch_sink = (batch_sink + (unsigned char)buf[0] + (unsigned char)buf[512*1024]) & 255;
    }
    bench_elapsed = elapsed_sec();
    /* Result sink: summing the final bytes keeps the writes live;
       buf[512K] was copied from buf[0] after the last fill, so it is
       0xAA unless the final iteration stopped between fill and copy. */
    { long sink = batch_sink; int j;
      for (j = 0; j < 512; j++) sink += (unsigned char)buf[512*1024 + j];
      for (j = 0; j < 4096; j += 64) sink += (unsigned char)buf[j];
      bench_sink = sink;
      free(buf); return iters; }
}
static long bench_string(void) {
    long iters = 0; char a[256], b[256];
    long batch_sink = 0;
    a[0] = 0; b[0] = 0;
    start_timer();
    while (elapsed_sec() < bench_duration) {
        int i; for (i=0;i<10000;i++) {
            strcpy(a,"The quick brown fox jumps over the lazy dog 0123456789");
            strcat(a," ABCDEFGHIJKLMNOPQRSTUVWXYZ"); strcpy(b,a);
            if(strcmp(a,b)!=0) break;
        }
        /* Per-batch sink: the post-loop sum alone observes only the
           last batch, so a compiler that proves a/b constant could
           collapse earlier batches. Folding one byte per batch into
           a masked accumulator keeps every batch live without
           inflating the op count. */
        iters += 40000;
        batch_sink = (batch_sink + (unsigned char)a[0] + (unsigned char)b[0]) & 255;
    }
    bench_elapsed = elapsed_sec();
    /* Result sink: keeps the strcpy/strcat writes live at -O2 (they
       were deleted as dead stores; only the strcmp escaped). */
    {
        int j; long sink = batch_sink;
        for (j = 0; a[j]; j++) sink += (unsigned char)a[j];
        for (j = 0; b[j]; j++) sink += (unsigned char)b[j];
        bench_sink = sink;
        return iters;
    }
}
static long bench_sieve(void) {
    long iters = 0; char flags[8192];
    long batch_sink = 0;
    start_timer();
    while (elapsed_sec() < bench_duration) {
        int i, k; memset(flags,1,sizeof(flags));
        for(i=2;i<8192;i++) if(flags[i]) for(k=i+i;k<8192;k+=i) flags[k]=0;
        iters++;
        /* Per-iteration sink: the post-loop sum alone observes only
           the last iteration, so a compiler that proves every
           iteration rewrites identical flags could collapse all
           but the last (the memory/string tests fold per batch
           for the same reason). One byte per iteration keeps
           every iteration live without inflating the count. */
        batch_sink = (batch_sink + (unsigned char)flags[8191] + (unsigned char)flags[4096]) & 255;
    }
    bench_elapsed = elapsed_sec();
    /* Result sink (see bench_sink): count the final sieve state
       once, outside the timed loop. */
    {
        int i; long sink = batch_sink;
        for (i = 0; i < 8192; i++) sink += flags[i];
        bench_sink = sink;
        return iters;
    }
}
static int refuse_if_frozen(void) {
    /* A non-positive elapsed means the clock never advanced: refuse
       (no rate for this test, non-zero exit) rather than dividing by
       zero and printing inf/undefined rates for work that did not run. */
    if (bench_elapsed > 0) {
        /* Read the sink so its volatile writes stay observable end
           to end; the value itself decides nothing. */
        volatile long sink_read = bench_sink;
        (void)sink_read;
        return 0;
    }
    printf("REFUSED: non-positive elapsed (clock did not advance); no rate measured\n");
    return 1;
}

int main(void) {
    long r;
    { const char *e = getenv("ZINE_BENCH_DURATION_MS");
      if (e && *e) { long ms = atol(e); if (ms > 0) bench_duration = (double)ms / 1000.0; } }
    printf("=== CPU Benchmark (Integer) ===\n");
    printf("Running 4 tests, %.3f seconds each...\n\n", bench_duration);
    printf("1. Integer Arithmetic... "); fflush(stdout);
    r=bench_integer();
    if (refuse_if_frozen()) return 1;
    printf("%ld Kops/s %s\n", (long)((double)r/bench_elapsed/1000.0), BENCH_RANK);
    printf("2. Memory Bandwidth...   "); fflush(stdout);
    /* Bytes written per iteration: 1 MiB memset + 512 KiB memcpy
       destination = 1.5 MiB. bench_memory counts one op per
       iteration, so r * 1.5 is MiB written per second; the label
       reads MiB-based rates (reads not counted). */
    r=bench_memory();
    if (refuse_if_frozen()) return 1;
    printf("%.0f MB/s %s\n", (double)r*1.5/bench_elapsed, BENCH_RANK);
    printf("3. String Operations...  "); fflush(stdout);
    r=bench_string();
    if (refuse_if_frozen()) return 1;
    printf("%ld Kops/s %s\n", (long)((double)r/bench_elapsed/1000.0), BENCH_RANK);
    printf("4. Sieve (primes)...     "); fflush(stdout);
    r=bench_sieve();
    if (refuse_if_frozen()) return 1;
    printf("%ld iterations/sec %s\n", (long)((double)r/bench_elapsed), BENCH_RANK);
    printf("\n=== Done ===\n");
    return 0;
}
