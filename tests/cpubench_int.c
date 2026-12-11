#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define DURATION 3

static clock_t bench_start;
static void start_timer(void) { bench_start = clock(); }
static double elapsed_sec(void) { return (double)(clock() - bench_start) / CLOCKS_PER_SEC; }

static long bench_integer(void) {
    long iters = 0; int a = 13, b = 7, c = 31, d = 0;
    start_timer();
    while (elapsed_sec() < DURATION) {
        int i; for (i = 0; i < 10000; i++) {
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
            d=a*b+c; a=d^b; b=(c+a)>>1; c=d-b+17;
        } iters += 20000;
    }
    /* Result sink: without it -O2 deletes the batch (a..d dead) and
       test 1 times only clock(). Bounded so the rate cannot wrap. */
    return iters + ((a ^ b ^ c ^ d) & 255);
}
static long bench_memory(void) {
    long iters = 0; char *buf = (char*)malloc(1024*1024);
    if (!buf) return 0;
    start_timer();
    while (elapsed_sec() < DURATION) { memset(buf,0xAA,1024*1024); memcpy(buf+512*1024,buf,512*1024); iters+=2; }
    /* Result sink: buf was freed unread, so -O2 deleted the whole
       memset/memcpy loop as dead stores and test 2 timed only clock().
       Summing the final half keeps the writes live; buf[512K] was
       copied from buf[0] after the last fill, so it is 0xAA unless
       the final iteration stopped between fill and copy. */
    { long sink = 0; int j;
      for (j = 0; j < 512; j++) sink += (unsigned char)buf[512*1024 + j];
      free(buf); return iters + (sink & 255); }
}
static long bench_string(void) {
    long iters = 0; char a[256], b[256];
    a[0] = 0; b[0] = 0;
    start_timer();
    while (elapsed_sec() < DURATION) {
        int i; for (i=0;i<10000;i++) {
            strcpy(a,"The quick brown fox jumps over the lazy dog 0123456789");
            strcat(a," ABCDEFGHIJKLMNOPQRSTUVWXYZ"); strcpy(b,a);
            if(strcmp(a,b)!=0) break;
        } iters += 40000;
    }
    /* Result sink: keeps the strcpy/strcat writes live at -O2 (they
       were deleted as dead stores; only the strcmp escaped). */
    {
        int j; long sink = 0;
        for (j = 0; a[j]; j++) sink += (unsigned char)a[j];
        for (j = 0; b[j]; j++) sink += (unsigned char)b[j];
        return iters + sink;
    }
}
static long bench_sieve(void) {
    long iters = 0; char flags[8192];
    start_timer();
    while (elapsed_sec() < DURATION) {
        int i, k; memset(flags,1,sizeof(flags));
        for(i=2;i<8192;i++) if(flags[i]) for(k=i+i;k<8192;k+=i) flags[k]=0;
        iters++;
    } return iters;
}
int main(void) {
    long r;
    printf("=== CPU Benchmark (Integer) ===\n");
    printf("Running 4 tests, %d seconds each...\n\n", DURATION);
    printf("1. Integer Arithmetic... "); fflush(stdout);
    r=bench_integer(); printf("%ld Kops/s\n", r/DURATION/1000);
    printf("2. Memory Bandwidth...   "); fflush(stdout);
    r=bench_memory(); printf("%.0f MB/s\n", (double)r*1.5/DURATION);
    printf("3. String Operations...  "); fflush(stdout);
    r=bench_string(); printf("%ld Kops/s\n", r/DURATION/1000);
    printf("4. Sieve (primes)...     "); fflush(stdout);
    r=bench_sieve(); printf("%ld iterations/sec\n", r/DURATION);
    printf("\n=== Done ===\n");
    return 0;
}
