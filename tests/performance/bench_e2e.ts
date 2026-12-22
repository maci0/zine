#!/usr/bin/env bun
/** Reproducible end-to-end, startup, memory, binary-size, and CPU-profile harness for Zine. */

import { existsSync, mkdirSync, mkdtempSync, rmSync, statSync } from "node:fs";
import { delimiter, dirname, extname, join, resolve } from "node:path";

const REPO_ROOT = resolve(import.meta.dir, "..", "..");
const FIXTURES_DIR = join(REPO_ROOT, ".scratch", "fixtures");

const MINIMAL_EXIT_C = String.raw`
typedef unsigned long DWORD;
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);
void mainCRTStartup(void) {
    ExitProcess(0);
}
`;

// Deterministic fixed-work CPU + string/memory interpreter benchmark with checksum.
const CPUBENCH_FIXED_C = String.raw`
typedef unsigned long DWORD;
typedef int BOOL;
typedef void* HANDLE;
#define STD_OUTPUT_HANDLE ((DWORD)-11)

__declspec(dllimport) HANDLE __stdcall GetStdHandle(DWORD nStdHandle);
__declspec(dllimport) BOOL __stdcall WriteFile(HANDLE hFile, const void* lpBuffer, DWORD nNumberOfBytesToWrite, DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);

static HANDLE hStdout;
static void print_str(const char* s) {
    DWORD len = 0, w = 0;
    while (s[len]) len++;
    WriteFile(hStdout, s, len, &w, 0);
}
static void print_hex(unsigned long v) {
    char buf[11];
    const char* hex = "0123456789abcdef";
    int i;
    buf[0] = '0'; buf[1] = 'x';
    for (i = 0; i < 8; i++) buf[2 + i] = hex[(v >> (28 - i * 4)) & 0xF];
    buf[10] = 0;
    print_str(buf);
}

static unsigned char mem_buf[65536];
static unsigned char sieve_flags[8192];

static unsigned long run_alu(int iters) {
    unsigned int a = 13, b = 7, c = 31, d = 0;
    int i;
    for (i = 0; i < iters; i++) {
        d = a * b + c; a = d ^ b; b = (c + a) >> 1; c = d - b + 17;
        d = a * b + c; a = d ^ b; b = (c + a) >> 1; c = d - b + 17;
    }
    return (unsigned long)(a ^ b ^ c ^ d);
}

static unsigned long run_sieve(int rounds) {
    unsigned long sum = 0;
    int r, i, k;
    for (r = 0; r < rounds; r++) {
        for (i = 0; i < 8192; i++) sieve_flags[i] = 1;
        for (i = 2; i < 8192; i++) {
            if (sieve_flags[i]) {
                for (k = i + i; k < 8192; k += i) sieve_flags[k] = 0;
            }
        }
        for (i = 0; i < 8192; i++) sum += sieve_flags[i];
    }
    return sum;
}

static unsigned long run_rep_ops(int rounds) {
    unsigned long acc = 0;
    int r;
    for (r = 0; r < rounds; r++) {
        unsigned int pattern = 0x5A5A5A5Au ^ (unsigned int)(r * 0x01010101u);
        unsigned char* dst = mem_buf;
        unsigned int dwords = 8192;
        __asm__ volatile (
            "cld\n\t"
            "rep stosl"
            : "+D"(dst), "+c"(dwords)
            : "a"(pattern)
            : "memory"
        );
        const unsigned char* src = mem_buf;
        unsigned char* dst2 = mem_buf + 32768;
        unsigned int bytes = 32768;
        __asm__ volatile (
            "cld\n\t"
            "rep movsb"
            : "+S"(src), "+D"(dst2), "+c"(bytes)
            :
            : "memory"
        );
        mem_buf[32768 + 32700] = 0;
        const unsigned char* scan = mem_buf + 32768;
        unsigned int scan_cnt = 32768;
        unsigned char needle = 0;
        __asm__ volatile (
            "cld\n\t"
            "repne scasb"
            : "+D"(scan), "+c"(scan_cnt)
            : "a"(needle)
            : "cc"
        );
        acc = (acc * 33u) ^ (unsigned long)(32768u - scan_cnt) ^ mem_buf[32768 + (r & 1023)];
    }
    return acc;
}

static unsigned long run_strings(int iters) {
    unsigned long acc = 0;
    char a[256], b[256];
    int i;
    const char* s = "The quick brown fox jumps over the lazy dog 0123456789";
    const char* s2 = " ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    for (i = 0; i < iters; i++) {
        int j = 0, k = 0, l = 0;
        while (s[j]) { a[j] = s[j]; j++; }
        a[j] = 0;
        while (s2[k]) { a[j + k] = s2[k]; k++; }
        a[j + k] = 0;
        while (a[l]) { b[l] = a[l]; l++; }
        b[l] = 0;
        acc += (unsigned char)b[i & 63];
    }
    return acc;
}

#ifndef SCALE_FACTOR
#define SCALE_FACTOR 1
#endif

void mainCRTStartup(void) {
    unsigned long c1, c2, c3, c4, total;
    hStdout = GetStdHandle(STD_OUTPUT_HANDLE);
    c1 = run_alu(60000 * SCALE_FACTOR);
    c2 = run_sieve(8 * SCALE_FACTOR);
    c3 = run_rep_ops(25 * SCALE_FACTOR);
    c4 = run_strings(1500 * SCALE_FACTOR);
    total = c1 ^ (c2 * 31u) ^ (c3 * 131u) ^ (c4 * 17u);
    print_str("CHECKSUM ");
    print_hex(total);
    print_str("\n");
    ExitProcess(0);
}
`;

// Real Win32 GDI StretchDIBits + SetDIBitsToDevice + BitBlt + PatBlt workload.
const GDI_BENCH_C = String.raw`
typedef unsigned long DWORD;
typedef long LONG;
typedef unsigned short WORD;
typedef int BOOL;
typedef void* HANDLE;
typedef void* HDC;
typedef void* HBITMAP;
typedef void* HGDIOBJ;
typedef void* HWND;

#define STD_OUTPUT_HANDLE ((DWORD)-11)
#define SRCCOPY 0x00CC0020u
#define PATCOPY 0x00F00021u
#define DIB_RGB_COLORS 0u

typedef struct {
    DWORD biSize;
    LONG  biWidth;
    LONG  biHeight;
    WORD  biPlanes;
    WORD  biBitCount;
    DWORD biCompression;
    DWORD biSizeImage;
    LONG  biXPelsPerMeter;
    LONG  biYPelsPerMeter;
    DWORD biClrUsed;
    DWORD biClrImportant;
} BITMAPINFOHEADER;

typedef struct {
    unsigned char rgbBlue;
    unsigned char rgbGreen;
    unsigned char rgbRed;
    unsigned char rgbReserved;
} RGBQUAD;

typedef struct {
    BITMAPINFOHEADER bmiHeader;
    RGBQUAD bmiColors[256];
} BITMAPINFO256;

__declspec(dllimport) HANDLE __stdcall GetStdHandle(DWORD nStdHandle);
__declspec(dllimport) BOOL __stdcall WriteFile(HANDLE hFile, const void* lpBuffer, DWORD nNumberOfBytesToWrite, DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);
__declspec(dllimport) HDC __stdcall GetDC(HWND hWnd);
__declspec(dllimport) int __stdcall ReleaseDC(HWND hWnd, HDC hDC);
__declspec(dllimport) HDC __stdcall CreateCompatibleDC(HDC hdc);
__declspec(dllimport) BOOL __stdcall DeleteDC(HDC hdc);
__declspec(dllimport) HBITMAP __stdcall CreateCompatibleBitmap(HDC hdc, int cx, int cy);
__declspec(dllimport) HGDIOBJ __stdcall SelectObject(HDC hdc, HGDIOBJ h);
__declspec(dllimport) BOOL __stdcall DeleteObject(HGDIOBJ ho);
__declspec(dllimport) int __stdcall StretchDIBits(
    HDC hdc, int xDest, int yDest, int DestWidth, int DestHeight,
    int xSrc, int ySrc, int SrcWidth, int SrcHeight,
    const void* lpBits, const void* lpbmi, unsigned int iUsage, DWORD rop);
__declspec(dllimport) int __stdcall SetDIBitsToDevice(
    HDC hdc, int xDest, int yDest, DWORD w, DWORD h,
    int xSrc, int ySrc, unsigned int StartScan, unsigned int cLines,
    const void* lpvBits, const void* lpbmi, unsigned int ColorUse);
__declspec(dllimport) BOOL __stdcall BitBlt(HDC hdc, int x, int y, int cx, int cy, HDC hdcSrc, int x1, int y1, DWORD rop);
__declspec(dllimport) BOOL __stdcall PatBlt(HDC hdc, int x, int y, int w, int h, DWORD rop);

static unsigned long src32[160 * 144];
static unsigned char src8[160 * 144];
static unsigned long full32[320 * 240];
static BITMAPINFO256 bmi32;
static BITMAPINFO256 bmi8;
static BITMAPINFO256 bmifull;

static void print_str(HANDLE h, const char* s) {
    DWORD len = 0, w = 0;
    while (s[len]) len++;
    WriteFile(h, s, len, &w, 0);
}

#ifndef GDI_FRAMES
#define GDI_FRAMES 30
#endif

void mainCRTStartup(void) {
    HANDLE hOut = GetStdHandle(STD_OUTPUT_HANDLE);
    HDC screen = GetDC(0);
    HDC memdc = CreateCompatibleDC(screen);
    HBITMAP bmp = CreateCompatibleBitmap(screen, 640, 480);
    HGDIOBJ old = SelectObject(memdc, bmp);
    int i, f;
    long total = 0;

    for (i = 0; i < 160 * 144; i++) {
        src32[i] = 0xFF000000u | (unsigned long)((i * 37) & 0xFFFFFF);
        src8[i] = (unsigned char)(i & 255);
    }
    for (i = 0; i < 320 * 240; i++) {
        full32[i] = 0xFF000000u | (unsigned long)((i * 19) & 0xFFFFFF);
    }

    bmi32.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi32.bmiHeader.biWidth = 160;
    bmi32.bmiHeader.biHeight = -144;
    bmi32.bmiHeader.biPlanes = 1;
    bmi32.bmiHeader.biBitCount = 32;

    bmi8.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi8.bmiHeader.biWidth = 160;
    bmi8.bmiHeader.biHeight = -144;
    bmi8.bmiHeader.biPlanes = 1;
    bmi8.bmiHeader.biBitCount = 8;
    bmi8.bmiHeader.biClrUsed = 256;
    for (i = 0; i < 256; i++) {
        bmi8.bmiColors[i].rgbRed = (unsigned char)i;
        bmi8.bmiColors[i].rgbGreen = (unsigned char)(255 - i);
        bmi8.bmiColors[i].rgbBlue = (unsigned char)((i * 3) & 255);
    }

    bmifull.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmifull.bmiHeader.biWidth = 320;
    bmifull.bmiHeader.biHeight = -240;
    bmifull.bmiHeader.biPlanes = 1;
    bmifull.bmiHeader.biBitCount = 32;

    for (f = 0; f < GDI_FRAMES; f++) {
        total += StretchDIBits(memdc, 0, 0, 640, 480, 0, 0, 160, 144, src32, &bmi32, DIB_RGB_COLORS, SRCCOPY);
        total += StretchDIBits(memdc, 0, 0, 640, 480, 0, 0, 160, 144, src8, &bmi8, DIB_RGB_COLORS, SRCCOPY);
        total += SetDIBitsToDevice(memdc, 0, 0, 320, 240, 0, 0, 0, 240, full32, &bmifull, DIB_RGB_COLORS);
        total += PatBlt(memdc, 10, 10, 300, 200, PATCOPY);
        total += BitBlt(memdc, 320, 240, 320, 240, memdc, 0, 0, SRCCOPY);
    }

    SelectObject(memdc, old);
    DeleteObject(bmp);
    DeleteDC(memdc);
    ReleaseDC(0, screen);
    if (total > 0) print_str(hOut, "GDI_OK\n");
    ExitProcess(0);
}
`;

// Real Win32 File I/O + MSVCRT stdio + string comparison workload.
const IO_BENCH_C = String.raw`
typedef unsigned long DWORD;
typedef int BOOL;
typedef void* HANDLE;

#define STD_OUTPUT_HANDLE ((DWORD)-11)
#define GENERIC_READ  0x80000000u
#define GENERIC_WRITE 0x40000000u
#define FILE_SHARE_READ 1u
#define CREATE_ALWAYS 2u
#define OPEN_EXISTING 3u
#define FILE_ATTRIBUTE_NORMAL 0x80u
#define INVALID_HANDLE_VALUE ((HANDLE)(long)-1)

__declspec(dllimport) HANDLE __stdcall GetStdHandle(DWORD nStdHandle);
__declspec(dllimport) BOOL __stdcall WriteFile(HANDLE hFile, const void* lpBuffer, DWORD nNumberOfBytesToWrite, DWORD* lpNumberOfBytesWritten, void* lpOverlapped);
__declspec(dllimport) BOOL __stdcall ReadFile(HANDLE hFile, void* lpBuffer, DWORD nNumberOfBytesToRead, DWORD* lpNumberOfBytesRead, void* lpOverlapped);
__declspec(dllimport) void __stdcall ExitProcess(DWORD uExitCode);
__declspec(dllimport) HANDLE __stdcall CreateFileA(const char* name, DWORD access, DWORD share, void* sa, DWORD disp, DWORD flags, HANDLE tmpl);
__declspec(dllimport) BOOL __stdcall CloseHandle(HANDLE h);
__declspec(dllimport) DWORD __stdcall GetFileAttributesA(const char* name);
__declspec(dllimport) int __stdcall lstrcmpiA(const char* a, const char* b);
__declspec(dllimport) DWORD __stdcall GetEnvironmentVariableA(const char* name, char* buf, DWORD size);

static void print_str(HANDLE h, const char* s) {
    DWORD len = 0, w = 0;
    while (s[len]) len++;
    WriteFile(h, s, len, &w, 0);
}

static unsigned char io_buf[4096];
static unsigned char rd_buf[4096];
static char env_buf[512];

void mainCRTStartup(void) {
    HANDLE hOut = GetStdHandle(STD_OUTPUT_HANDLE);
    int i, j;
    unsigned long acc = 0;

    /* 1. Create a file, write & read back, then probe hits and misses via CreateFileA & GetFileAttributesA */
    HANDLE h = CreateFileA("io_fixture_hit.dat", GENERIC_WRITE, 0, 0, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, 0);
    if (h != INVALID_HANDLE_VALUE) {
        DWORD w = 0;
        for (i = 0; i < 4096; i++) io_buf[i] = (unsigned char)((i * 13) & 255);
        for (i = 0; i < 8; i++) WriteFile(h, io_buf, 4096, &w, 0);
        CloseHandle(h);
    }
    for (i = 0; i < 200; i++) {
        HANDLE hr = CreateFileA("io_fixture_hit.dat", GENERIC_READ, FILE_SHARE_READ, 0, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
        if (hr != INVALID_HANDLE_VALUE) {
            DWORD r = 0;
            ReadFile(hr, rd_buf, 4096, &r, 0);
            acc += r + rd_buf[i & 255];
            CloseHandle(hr);
        }
        HANDLE hm = CreateFileA("io_fixture_missing_file_xyz.dat", GENERIC_READ, FILE_SHARE_READ, 0, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
        if (hm == INVALID_HANDLE_VALUE) acc += 2; else CloseHandle(hm);
        acc += (GetFileAttributesA("io_fixture_hit.dat") != 0xFFFFFFFFu) ? 1 : 0;
        acc += GetEnvironmentVariableA("PATH", env_buf, sizeof(env_buf));
    }

    /* 2. Case-insensitive string compare hot loop */
    for (j = 0; j < 2000; j++) {
        acc += (unsigned long)(lstrcmpiA("KERNEL32.DLL", "kernel32.dll") == 0);
        acc += (unsigned long)(lstrcmpiA("CreateFileMappingA", "createfilemappingw") != 0);
    }

    if (acc > 0) print_str(hOut, "IO_OK\n");
    ExitProcess(0);
}
`;

// Retain IO_BENCH_C reference for parity with the original harness.
void IO_BENCH_C;

type Metrics = Record<string, number>;

type SummaryStats =
  | { n: 0 }
  | {
      n: number;
      min: number;
      p50: number;
      p90: number;
      p95: number;
      p99: number;
      max: number;
      mean: number;
      stdev: number;
      iqr: number;
    };

interface WorkloadResult {
  name: string;
  cmd: string[];
  warmup: number;
  runs: number;
  checksums: string[];
  cold: Metrics;
  warm_summary: Record<string, SummaryStats>;
  warm_samples: Metrics[];
  rates_summary: Record<string, SummaryStats>;
}

interface ProfileEntry {
  fn: string;
  samples: number;
  pct: number;
}

interface ProfileResult {
  profiler: string;
  total_samples: number;
  folded_path: string;
  top_self: ProfileEntry[];
  top_inclusive: ProfileEntry[];
}

function roundTo(value: number, digits: number): number {
  return Number(value.toFixed(digits));
}

async function compileFixtures(): Promise<Record<string, string>> {
  mkdirSync(FIXTURES_DIR, { recursive: true });
  const fixtures: Record<string, string> = {};

  async function buildC(
    name: string,
    srcText: string | null,
    srcPath: string | null,
    extraFlags: string[],
    libs: string[],
  ): Promise<string> {
    const out = join(FIXTURES_DIR, `${name}.exe`);
    let cFile: string;
    if (srcText !== null) {
      cFile = join(FIXTURES_DIR, `${name}.c`);
      await Bun.write(cFile, srcText);
    } else {
      if (srcPath === null) {
        throw new Error(`buildC(${name}): srcText and srcPath cannot both be null`);
      }
      cFile = srcPath;
    }
    const cmd = [
      "zig",
      "cc",
      "-target",
      "x86-windows-gnu",
      "-O2",
      "-nostdlib",
      "-fno-builtin",
      "-Wl,--subsystem,console,-e,mainCRTStartup",
      ...extraFlags,
      cFile,
      ...libs,
      "-o",
      out,
    ];
    const proc = Bun.spawnSync({
      cmd,
      cwd: REPO_ROOT,
      stdout: "inherit",
      stderr: "inherit",
    });
    if (proc.exitCode !== 0) {
      throw new Error(`Command failed (${proc.exitCode}): ${cmd.join(" ")}`);
    }
    return out;
  }

  fixtures.minimal_exit = await buildC("minimal_exit", MINIMAL_EXIT_C, null, [], ["-lkernel32"]);
  fixtures.cpubench_fixed = await buildC(
    "cpubench_fixed",
    CPUBENCH_FIXED_C,
    null,
    ["-DSCALE_FACTOR=1"],
    ["-lkernel32"],
  );
  fixtures.cpubench_fixed_profile = await buildC(
    "cpubench_fixed_profile",
    CPUBENCH_FIXED_C,
    null,
    ["-DSCALE_FACTOR=20"],
    ["-lkernel32"],
  );
  fixtures.cpubench_win32 = await buildC(
    "cpubench_win32",
    null,
    join(REPO_ROOT, "tests", "cpubench_win32.c"),
    ["-DDURATION_MS=200", "-DBENCH_BATCH=500", '-DBENCH_RANK="bench"'],
    ["-lkernel32"],
  );
  fixtures.gdi_bench = await buildC(
    "gdi_bench",
    GDI_BENCH_C,
    null,
    ["-DGDI_FRAMES=30"],
    ["-lkernel32", "-luser32", "-lgdi32"],
  );
  fixtures.gdi_bench_profile = await buildC(
    "gdi_bench_profile",
    GDI_BENCH_C,
    null,
    ["-DGDI_FRAMES=1200"],
    ["-lkernel32", "-luser32", "-lgdi32"],
  );
  return fixtures;
}

/** Parse macOS `/usr/bin/time -l` output. */
function parseTimeL(stderrText: string): Metrics {
  const out: Metrics = {};
  const m = /([0-9.]+)\s+real\s+([0-9.]+)\s+user\s+([0-9.]+)\s+sys/.exec(stderrText);
  if (m) {
    out.real_s = Number.parseFloat(m[1]!);
    out.user_s = Number.parseFloat(m[2]!);
    out.sys_s = Number.parseFloat(m[3]!);
  }
  const patterns: Array<[string, RegExp]> = [
    ["max_rss_bytes", /(\d+)\s+maximum resident set size/],
    ["peak_footprint_bytes", /(\d+)\s+peak memory footprint/],
    ["page_reclaims", /(\d+)\s+page reclaims/],
    ["page_faults", /(\d+)\s+page faults/],
    ["voluntary_csw", /(\d+)\s+voluntary context switches/],
    ["involuntary_csw", /(\d+)\s+involuntary context switches/],
    ["instructions_retired", /(\d+)\s+instructions retired/],
    ["cycles_elapsed", /(\d+)\s+cycles elapsed/],
  ];
  for (const [key, pat] of patterns) {
    const mm = pat.exec(stderrText);
    if (mm) {
      out[key] = Number.parseInt(mm[1]!, 10);
    }
  }
  if (out.cycles_elapsed && out.instructions_retired) {
    out.ipc = roundTo(out.instructions_retired / out.cycles_elapsed, 4);
  }
  return out;
}

function summarize(values: number[]): SummaryStats {
  if (values.length === 0) {
    return { n: 0 };
  }
  const s = [...values].sort((a, b) => a - b);
  const n = s.length;
  function pct(p: number): number {
    const idx = (n - 1) * p;
    const lo = Math.floor(idx);
    const hi = Math.ceil(idx);
    if (lo === hi) {
      return s[lo]!;
    }
    return s[lo]! + (s[hi]! - s[lo]!) * (idx - lo);
  }
  const q1 = pct(0.25);
  const q3 = pct(0.75);
  const mean = s.reduce((acc, v) => acc + v, 0) / n;
  const stdev =
    n > 1
      ? Math.sqrt(s.reduce((acc, v) => acc + (v - mean) ** 2, 0) / (n - 1))
      : 0.0;
  return {
    n,
    min: roundTo(s[0]!, 4),
    p50: roundTo(pct(0.5), 4),
    p90: roundTo(pct(0.9), 4),
    p95: roundTo(pct(0.95), 4),
    p99: roundTo(pct(0.99), 4),
    max: roundTo(s[n - 1]!, 4),
    mean: roundTo(mean, 4),
    stdev: roundTo(stdev, 4),
    iqr: roundTo(q3 - q1, 4),
  };
}

function runOnce(
  cmd: string[],
  cwd: string,
  expectSubstr: string | null = null,
  timeout = 120,
): { metrics: Metrics; stdout: string } {
  const env: Record<string, string | undefined> = { ...process.env };
  for (const k of [
    "ZINE_VIRTUAL_CLOCK_NS",
    "ZINE_CLOCK_STEP_NS",
    "ZINE_TRACE",
    "ZINE_TRACE_INSN",
    "ZINE_PROFILE",
  ]) {
    delete env[k];
  }
  const t0 = Bun.nanoseconds();
  const proc = Bun.spawnSync({
    cmd: ["/usr/bin/time", "-l", ...cmd],
    cwd,
    env,
    stdout: "pipe",
    stderr: "pipe",
    timeout: timeout * 1000,
  });
  const elapsedMs = (Bun.nanoseconds() - t0) / 1e6;
  const stdout = proc.stdout.toString("utf8");
  const stderr = proc.stderr.toString("utf8");
  if (proc.exitCode !== 0) {
    throw new Error(
      `Command failed (${proc.exitCode}): ${cmd.join(" ")}\nstdout:\n${stdout}\nstderr:\n${stderr}`,
    );
  }
  if (expectSubstr !== null && !stdout.includes(expectSubstr)) {
    throw new Error(
      `Validation failed: expected ${JSON.stringify(expectSubstr)} in stdout:\n${stdout}`,
    );
  }
  const metrics = parseTimeL(stderr);
  metrics.wall_ms = roundTo(elapsedMs, 4);
  return { metrics, stdout };
}

function parseCpubenchRates(stdout: string): Record<string, number> {
  const rates: Record<string, number> = {};
  const patterns: Array<[string, RegExp]> = [
    ["integer_kops_s", /1\. Integer Arithmetic\.\.\.\s+(\d+)\s+Kops\/s/],
    ["memory_kb_s", /2\. Memory Bandwidth\.\.\.\s+(\d+)\s+KB\/s/],
    ["string_kops_s", /3\. String Operations\.\.\.\s+(\d+)\s+Kops\/s/],
    ["sieve_iter_s", /4\. Sieve \(primes\)\.\.\.\s+(\d+)\s+iterations\/sec/],
  ];
  for (const [key, pat] of patterns) {
    const m = pat.exec(stdout);
    if (m) {
      rates[key] = Number.parseFloat(m[1]!);
    }
  }
  return rates;
}

async function wasmSectionSizes(wasmPath: string): Promise<Record<string, number>> {
  const data = await Bun.file(wasmPath).bytes();
  if (
    data.length < 8 ||
    data[0] !== 0x00 ||
    data[1] !== 0x61 ||
    data[2] !== 0x73 ||
    data[3] !== 0x6d
  ) {
    return {};
  }
  const names: Record<number, string> = {
    0: "custom",
    1: "type",
    2: "import",
    3: "function",
    4: "table",
    5: "memory",
    6: "global",
    7: "export",
    8: "start",
    9: "element",
    10: "code",
    11: "data",
    12: "datacount",
  };
  let pos = 8;
  const sections: Record<string, number> = {};
  while (pos < data.length) {
    const secId = data[pos]!;
    pos += 1;
    let size = 0;
    let shift = 0;
    while (pos < data.length) {
      const b = data[pos]!;
      pos += 1;
      size += (b & 0x7f) * 2 ** shift;
      if ((b & 0x80) === 0) {
        break;
      }
      shift += 7;
    }
    const name = names[secId] ?? `sec_${secId}`;
    sections[name] = (sections[name] ?? 0) + size;
    pos += size;
  }
  return sections;
}

function machoSegmentSizes(binPath: string): Record<string, number> {
  const proc = Bun.spawnSync({
    cmd: ["size", "-m", binPath],
    stdout: "pipe",
    stderr: "pipe",
  });
  if (proc.exitCode !== 0) {
    return {};
  }
  const segs: Record<string, number> = {};
  for (const line of proc.stdout.toString("utf8").split(/\r?\n/)) {
    const m = /^Segment\s+(\S+):\s+(\d+)/.exec(line);
    if (m) {
      segs[m[1]!] = Number.parseInt(m[2]!, 10);
    }
  }
  return segs;
}

async function collectBinaryInfo(prefix: string): Promise<Record<string, Record<string, unknown>>> {
  const info: Record<string, Record<string, unknown>> = {};
  const bins: Record<string, string> = {
    zine_aarch64: join(prefix, "bin", "zine.aarch64"),
    zine_wasm32: join(prefix, "bin", "zine.wasm32.wasm"),
    zine_wasm32_browser: join(prefix, "bin", "zine.wasm32-browser.wasm"),
  };
  for (const [name, binPath] of Object.entries(bins)) {
    if (!existsSync(binPath)) {
      continue;
    }
    const entry: Record<string, unknown> = {
      path: binPath,
      bytes: statSync(binPath).size,
    };
    if (extname(binPath) === ".wasm") {
      entry.sections = await wasmSectionSizes(binPath);
    } else {
      entry.segments = machoSegmentSizes(binPath);
    }
    info[name] = entry;
  }
  return info;
}

function measureWorkload(
  name: string,
  cmd: string[],
  cwd: string,
  warmup: number,
  runs: number,
  expectSubstr: string | null = null,
  parseRates = false,
): WorkloadResult {
  const coldSample = runOnce(cmd, cwd, expectSubstr);
  for (let i = 0; i < Math.max(0, warmup - 1); i++) {
    runOnce(cmd, cwd, expectSubstr);
  }
  const warmSamples: Metrics[] = [];
  const rateSamples: Record<string, number[]> = {};
  const checksums = new Set<string>();
  for (let i = 0; i < runs; i++) {
    const res = runOnce(cmd, cwd, expectSubstr);
    warmSamples.push(res.metrics);
    const cm = /CHECKSUM\s+(0x[0-9a-fA-F]+)/.exec(res.stdout);
    if (cm) {
      checksums.add(cm[1]!);
    }
    if (parseRates) {
      for (const [k, v] of Object.entries(parseCpubenchRates(res.stdout))) {
        let arr = rateSamples[k];
        if (!arr) {
          arr = [];
          rateSamples[k] = arr;
        }
        arr.push(v);
      }
    }
  }

  const metricKeys = [
    "wall_ms",
    "user_s",
    "sys_s",
    "max_rss_bytes",
    "peak_footprint_bytes",
    "page_reclaims",
    "page_faults",
    "instructions_retired",
    "cycles_elapsed",
    "ipc",
    "voluntary_csw",
    "involuntary_csw",
  ];
  const summary: Record<string, SummaryStats> = {};
  for (const k of metricKeys) {
    const vals: number[] = [];
    for (const s of warmSamples) {
      if (k in s) {
        vals.push(Number(s[k]));
      }
    }
    if (vals.length > 0) {
      summary[k] = summarize(vals);
    }
  }
  const ratesSummary: Record<string, SummaryStats> = {};
  for (const [k, v] of Object.entries(rateSamples)) {
    ratesSummary[k] = summarize(v);
  }
  return {
    name,
    cmd,
    warmup,
    runs,
    checksums: [...checksums].sort(),
    cold: coldSample.metrics,
    warm_summary: summary,
    warm_samples: warmSamples,
    rates_summary: ratesSummary,
  };
}

interface SampleNode {
  name: string;
  count: number;
  children: SampleNode[];
}

/** Convert macOS `sample` Call graph text into flamegraph folded stacks. */
function parseMacosSampleToFolded(sampleText: string): Record<string, number> {
  const lines = sampleText.split(/\r?\n/);
  let inGraph = false;
  const folded: Record<string, number> = {};

  function cleanFrame(raw: string): string {
    // Strip address & multi-offset tails like `+ 60,2568,... [0x...,...]`
    let s = raw.replace(/\s+\[0x[^\]]*\].*$/, "").trim();
    s = s.replace(/\s+\+\s+[0-9,.\s]+$/, "").trim();
    s = s.replace(/\s+\(in\s+[^)]+\)/g, "").trim();
    s = s.replaceAll(";", ":");
    return s || "unknown";
  }

  // Parse tree into nodes with inclusive counts, then derive self counts.
  const roots: SampleNode[] = [];
  const nodeStack: Array<[number, SampleNode]> = [];

  for (const line of lines) {
    if (line.startsWith("Call graph:")) {
      inGraph = true;
      continue;
    }
    if (
      inGraph &&
      (line.startsWith("Total number in stack") || line.startsWith("Sort by top of stack"))
    ) {
      break;
    }
    if (!inGraph) {
      continue;
    }
    const m = /^([ +!:|]*)(\d+)\s+(.+)$/.exec(line);
    if (!m) {
      continue;
    }
    const indent = m[1]!.length;
    const count = Number.parseInt(m[2]!, 10);
    let frame = cleanFrame(m[3]!);
    if (frame.startsWith("Thread_")) {
      frame = "thread";
    }
    const node: SampleNode = { name: frame, count, children: [] };
    while (nodeStack.length > 0 && nodeStack[nodeStack.length - 1]![0] >= indent) {
      nodeStack.pop();
    }
    if (nodeStack.length > 0) {
      nodeStack[nodeStack.length - 1]![1].children.push(node);
    } else {
      roots.push(node);
    }
    nodeStack.push([indent, node]);
  }

  function walk(node: SampleNode, prefix: string[]): void {
    const childSum = node.children.reduce((acc, c) => acc + c.count, 0);
    const selfCount = Math.max(0, node.count - childSum);
    const path = [...prefix, node.name];
    if (selfCount > 0) {
      const key = path.join(";");
      folded[key] = (folded[key] ?? 0) + selfCount;
    }
    for (const c of node.children) {
      walk(c, path);
    }
  }

  for (const r of roots) {
    walk(r, []);
  }
  return folded;
}

/** Launch workload and attach macOS `sample` at 1 ms interval. */
async function profileWithSample(
  cmd: string[],
  cwd: string,
  outFolded: string,
  rawOut: string,
  durationS = 5,
): Promise<ProfileResult> {
  const proc = Bun.spawn({
    cmd,
    cwd,
    stdout: "ignore",
    stderr: "ignore",
  });
  await Bun.sleep(15);
  const sampleProc = Bun.spawnSync({
    cmd: ["sample", String(proc.pid), String(durationS), "1", "-file", rawOut],
    stdout: "pipe",
    stderr: "pipe",
  });

  const timedOut = Symbol("timeout");
  const result = await Promise.race([
    proc.exited,
    Bun.sleep(30_000).then(() => timedOut),
  ]);
  if (result === timedOut) {
    proc.kill();
    await proc.exited;
  }

  if (!existsSync(rawOut)) {
    throw new Error(
      `macOS sample produced no output: ${sampleProc.stderr.toString("utf8")}`,
    );
  }
  const rawBytes = await Bun.file(rawOut).bytes();
  const rawText = new TextDecoder("utf-8", { fatal: false }).decode(rawBytes);
  const folded = parseMacosSampleToFolded(rawText);
  const totalSamples = Object.values(folded).reduce((acc, v) => acc + v, 0);
  const sortedKeys = Object.keys(folded).sort();
  await Bun.write(
    outFolded,
    sortedKeys.map((k) => `${k} ${folded[k]}\n`).join(""),
  );

  // Top self and inclusive functions
  const selfByFn: Record<string, number> = {};
  const inclByFn: Record<string, number> = {};
  for (const [stackStr, cnt] of Object.entries(folded)) {
    const frames = stackStr.split(";");
    const leaf = frames[frames.length - 1]!;
    selfByFn[leaf] = (selfByFn[leaf] ?? 0) + cnt;
    for (const f of new Set(frames)) {
      inclByFn[f] = (inclByFn[f] ?? 0) + cnt;
    }
  }
  const topSelf = Object.entries(selfByFn)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 15);
  const topIncl = Object.entries(inclByFn)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 15);

  return {
    profiler: "macOS /usr/bin/sample (1 ms sampling interval)",
    total_samples: totalSamples,
    folded_path: outFolded,
    top_self: topSelf.map(([k, v]) => ({
      fn: k,
      samples: v,
      pct: totalSamples ? roundTo((100.0 * v) / totalSamples, 2) : 0.0,
    })),
    top_inclusive: topIncl.map(([k, v]) => ({
      fn: k,
      samples: v,
      pct: totalSamples ? roundTo((100.0 * v) / totalSamples, 2) : 0.0,
    })),
  };
}

function hostMetadata(): Record<string, unknown> {
  function cmdOut(c: string[]): string {
    const proc = Bun.spawnSync({ cmd: c, stdout: "pipe", stderr: "pipe" });
    return proc.stdout.toString("utf8").trim();
  }
  const wasmtimePath = Bun.which("wasmtime");
  return {
    git_rev: cmdOut(["git", "rev-parse", "HEAD"]),
    git_short: cmdOut(["git", "rev-parse", "--short", "HEAD"]),
    os: cmdOut(["uname", "-srm"]),
    cpu: cmdOut(["sysctl", "-n", "machdep.cpu.brand_string"]),
    ncpu: Number.parseInt(cmdOut(["sysctl", "-n", "hw.ncpu"]) || "0", 10),
    ram_bytes: Number.parseInt(cmdOut(["sysctl", "-n", "hw.memsize"]) || "0", 10),
    zig: cmdOut(["zig", "version"]),
    wasmtime: wasmtimePath ? cmdOut(["wasmtime", "--version"]) : null,
    ebpf_available: false,
    ebpf_note:
      "Linux eBPF (bpftrace/BCC/libbpf) unavailable on macOS Darwin; using native macOS /usr/bin/time -l hardware counters (instructions retired, cycles, RSS, footprint, page faults) and /usr/bin/sample CPU sampling.",
    timestamp_utc: new Date().toISOString().replace(/\.\d{3}Z$/, "Z"),
  };
}

interface AbPairResult {
  name: string;
  pairs: number;
  baseline_p50_wall_ms: number;
  optimized_p50_wall_ms: number;
  wall_speedup: number;
  baseline_p50_insns: number;
  optimized_p50_insns: number;
  insns_reduction_pct: number;
  baseline_p50_rss_bytes: number;
  optimized_p50_rss_bytes: number;
  rss_reduction_pct: number;
  paired_wall_ratio_p50: number;
  paired_wall_ratio_iqr: number;
  checksums_match: boolean;
}

function measureAlternatingAB(
  name: string,
  baseCmd: string[],
  optCmd: string[],
  cwd: string,
  warmup: number,
  pairs: number,
  expectSubstr: string | null = null,
): AbPairResult {
  for (let i = 0; i < warmup; i++) {
    runOnce(baseCmd, cwd, expectSubstr);
    runOnce(optCmd, cwd, expectSubstr);
  }
  const baseSamples: Metrics[] = [];
  const optSamples: Metrics[] = [];
  const ratios: number[] = [];
  const baseChks = new Set<string>();
  const optChks = new Set<string>();

  for (let i = 0; i < pairs; i++) {
    // Alternate order every pair (A,B then B,A) to cancel drift
    let bRes: { metrics: Metrics; stdout: string };
    let oRes: { metrics: Metrics; stdout: string };
    if (i % 2 === 0) {
      bRes = runOnce(baseCmd, cwd, expectSubstr);
      oRes = runOnce(optCmd, cwd, expectSubstr);
    } else {
      oRes = runOnce(optCmd, cwd, expectSubstr);
      bRes = runOnce(baseCmd, cwd, expectSubstr);
    }
    baseSamples.push(bRes.metrics);
    optSamples.push(oRes.metrics);
    ratios.push(bRes.metrics.wall_ms! / Math.max(oRes.metrics.wall_ms!, 1e-6));
    const bm = /CHECKSUM\s+(0x[0-9a-fA-F]+)/.exec(bRes.stdout);
    const om = /CHECKSUM\s+(0x[0-9a-fA-F]+)/.exec(oRes.stdout);
    if (bm) baseChks.add(bm[1]!);
    if (om) optChks.add(om[1]!);
  }

  const p50Of = (arr: Metrics[], key: string): number => {
    const vals = arr.filter((m) => key in m).map((m) => Number(m[key]));
    const s = summarize(vals);
    return "p50" in s ? s.p50 : 0;
  };
  const ratioStats = summarize(ratios);
  const bWall = p50Of(baseSamples, "wall_ms");
  const oWall = p50Of(optSamples, "wall_ms");
  const bIns = p50Of(baseSamples, "instructions_retired");
  const oIns = p50Of(optSamples, "instructions_retired");
  const bRss = p50Of(baseSamples, "max_rss_bytes");
  const oRss = p50Of(optSamples, "max_rss_bytes");

  const chksMatch =
    baseChks.size === optChks.size &&
    [...baseChks].every((c) => optChks.has(c));

  return {
    name,
    pairs,
    baseline_p50_wall_ms: roundTo(bWall, 4),
    optimized_p50_wall_ms: roundTo(oWall, 4),
    wall_speedup: oWall > 0 ? roundTo(bWall / oWall, 4) : 0,
    baseline_p50_insns: Math.round(bIns),
    optimized_p50_insns: Math.round(oIns),
    insns_reduction_pct: bIns > 0 ? roundTo(((bIns - oIns) / bIns) * 100, 2) : 0,
    baseline_p50_rss_bytes: Math.round(bRss),
    optimized_p50_rss_bytes: Math.round(oRss),
    rss_reduction_pct: bRss > 0 ? roundTo(((bRss - oRss) / bRss) * 100, 2) : 0,
    paired_wall_ratio_p50: "p50" in ratioStats ? roundTo(ratioStats.p50, 4) : 0,
    paired_wall_ratio_iqr: "iqr" in ratioStats ? roundTo(ratioStats.iqr, 4) : 0,
    checksums_match: chksMatch,
  };
}

async function runSuite(
  prefix: string,
  outJson: string,
  runs: number,
  warmup: number,
  profileBin: string | null,
  profileDir: string | null,
  baselinePrefix: string | null,
): Promise<void> {
  const fixtures = await compileFixtures();
  const zineNative = join(prefix, "bin", "zine.aarch64");
  const zineWasm = join(prefix, "bin", "zine.wasm32.wasm");
  const wasmtime = Bun.which("wasmtime");

  mkdirSync(join(REPO_ROOT, ".scratch"), { recursive: true });
  const workDir = mkdtempSync(join(REPO_ROOT, ".scratch", "zine-bench-"));
  try {
    const workloads: WorkloadResult[] = [];

    // 1. Native startup (minimal ExitProcess)
    workloads.push(
      measureWorkload(
        "startup_native_aarch64",
        [zineNative, "--quiet", "--no-gui", "--", fixtures.minimal_exit!],
        workDir,
        warmup,
        runs,
      ),
    );

    // Precompile WASM with wasmtime to separate Wasmtime Cranelift compile time
    // from Zine's own WASM runtime startup & execution.
    let cwasmPath: string | null = null;
    let wasmCompileMs: number | null = null;
    if (wasmtime && existsSync(zineWasm)) {
      cwasmPath = join(workDir, "zine.wasm32.cwasm");
      const tc0 = Bun.nanoseconds();
      const compileProc = Bun.spawnSync({
        cmd: [wasmtime, "compile", zineWasm, "-o", cwasmPath],
        stdout: "inherit",
        stderr: "inherit",
      });
      if (compileProc.exitCode !== 0) {
        throw new Error(`wasmtime compile failed (${compileProc.exitCode})`);
      }
      wasmCompileMs = roundTo((Bun.nanoseconds() - tc0) / 1e6, 2);
    }

    // 2. WASM startup (minimal ExitProcess via Wasmtime precompiled)
    if (wasmtime && cwasmPath !== null) {
      workloads.push(
        measureWorkload(
          "startup_wasm32_wasmtime",
          [
            wasmtime,
            "--allow-precompiled",
            "--dir",
            `${FIXTURES_DIR}::/fixtures`,
            cwasmPath,
            "--quiet",
            "--",
            "/fixtures/minimal_exit.exe",
          ],
          workDir,
          warmup,
          runs,
        ),
      );
    }

    // 3. Deterministic fixed-work x86 interpreter benchmark (native aarch64)
    workloads.push(
      measureWorkload(
        "cpubench_fixed_native_aarch64",
        [zineNative, "--quiet", "--no-gui", "--", fixtures.cpubench_fixed!],
        workDir,
        warmup,
        runs,
        "CHECKSUM ",
      ),
    );

    // 4. Deterministic fixed-work x86 interpreter benchmark (wasm32 Wasmtime)
    if (wasmtime && cwasmPath !== null) {
      workloads.push(
        measureWorkload(
          "cpubench_fixed_wasm32_wasmtime",
          [
            wasmtime,
            "--allow-precompiled",
            "--dir",
            `${FIXTURES_DIR}::/fixtures`,
            cwasmPath,
            "--quiet",
            "--",
            "/fixtures/cpubench_fixed.exe",
          ],
          workDir,
          Math.max(1, Math.floor(warmup / 2)),
          Math.max(3, Math.floor(runs / 2)),
          "CHECKSUM ",
        ),
      );
    }

    // 5. Repo's cpubench_win32 throughput rates (native aarch64)
    workloads.push(
      measureWorkload(
        "cpubench_rates_native_aarch64",
        [zineNative, "--quiet", "--no-gui", "--", fixtures.cpubench_win32!],
        workDir,
        Math.max(1, Math.floor(warmup / 2)),
        Math.max(3, Math.floor(runs / 2)),
        "=== Done ===",
        true,
      ),
    );

    // 6. Win32 GDI StretchDIBits/SetDIBitsToDevice/BitBlt/PatBlt (native aarch64)
    workloads.push(
      measureWorkload(
        "gdi_bench_native_aarch64",
        [zineNative, "--quiet", "--no-gui", "--", fixtures.gdi_bench!],
        workDir,
        warmup,
        runs,
        "GDI_OK",
      ),
    );

    // 7. Win32 GDI benchmark (wasm32 Wasmtime)
    if (wasmtime && cwasmPath !== null) {
      workloads.push(
        measureWorkload(
          "gdi_bench_wasm32_wasmtime",
          [
            wasmtime,
            "--allow-precompiled",
            "--dir",
            `${FIXTURES_DIR}::/fixtures`,
            cwasmPath,
            "--quiet",
            "--",
            "/fixtures/gdi_bench.exe",
          ],
          workDir,
          Math.max(1, Math.floor(warmup / 2)),
          Math.max(3, Math.floor(runs / 2)),
          "GDI_OK",
        ),
      );
    }

    // 8. Startup with 200 PATH directories (DLL search + filesystem probe)
    const pathDirs: string[] = [];
    for (let i = 0; i < 200; i++) {
      const d = join(workDir, "path_sweep", `dir_${String(i).padStart(3, "0")}`);
      mkdirSync(d, { recursive: true });
      pathDirs.push(d);
    }
    const pathEnv = pathDirs.join(delimiter);
    const oldPath = process.env.PATH;
    try {
      process.env.PATH = pathEnv;
      workloads.push(
        measureWorkload(
          "startup_native_path200",
          [zineNative, "--quiet", "--no-gui", "--", fixtures.minimal_exit!],
          workDir,
          warmup,
          runs,
        ),
      );
    } finally {
      if (oldPath === undefined) {
        delete process.env.PATH;
      } else {
        process.env.PATH = oldPath;
      }
    }

    const profiles: Record<string, ProfileResult> = {};
    if (profileBin && profileDir) {
      mkdirSync(profileDir, { recursive: true });
      profiles.cpubench_fixed = await profileWithSample(
        [profileBin, "--quiet", "--no-gui", "--", fixtures.cpubench_fixed_profile!],
        workDir,
        join(profileDir, "cpubench_fixed.folded"),
        join(profileDir, "cpubench_fixed.sample.txt"),
        5,
      );
      profiles.gdi_bench = await profileWithSample(
        [profileBin, "--quiet", "--no-gui", "--", fixtures.gdi_bench_profile!],
        workDir,
        join(profileDir, "gdi_bench.folded"),
        join(profileDir, "gdi_bench.sample.txt"),
        5,
      );
    }

    const abComparisons: AbPairResult[] = [];
    if (baselinePrefix) {
      const baseNative = join(baselinePrefix, "bin", "zine.aarch64");
      const baseWasm = join(baselinePrefix, "bin", "zine.wasm32.wasm");
      if (existsSync(baseNative)) {
        abComparisons.push(
          measureAlternatingAB(
            "startup_native_aarch64",
            [baseNative, "--quiet", "--no-gui", "--", fixtures.minimal_exit!],
            [zineNative, "--quiet", "--no-gui", "--", fixtures.minimal_exit!],
            workDir,
            warmup,
            runs,
          ),
        );
        abComparisons.push(
          measureAlternatingAB(
            "cpubench_fixed_native_aarch64",
            [baseNative, "--quiet", "--no-gui", "--", fixtures.cpubench_fixed!],
            [zineNative, "--quiet", "--no-gui", "--", fixtures.cpubench_fixed!],
            workDir,
            warmup,
            runs,
            "CHECKSUM ",
          ),
        );
        abComparisons.push(
          measureAlternatingAB(
            "gdi_bench_native_aarch64",
            [baseNative, "--quiet", "--no-gui", "--", fixtures.gdi_bench!],
            [zineNative, "--quiet", "--no-gui", "--", fixtures.gdi_bench!],
            workDir,
            warmup,
            runs,
            "GDI_OK",
          ),
        );
      }
      if (wasmtime && cwasmPath !== null && existsSync(baseWasm)) {
        const baseCwasm = join(workDir, "base_zine.wasm32.cwasm");
        const compileBase = Bun.spawnSync({
          cmd: [wasmtime, "compile", baseWasm, "-o", baseCwasm],
          stdout: "inherit",
          stderr: "inherit",
        });
        if (compileBase.exitCode === 0) {
          abComparisons.push(
            measureAlternatingAB(
              "startup_wasm32_wasmtime",
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                baseCwasm,
                "--quiet",
                "--",
                "/fixtures/minimal_exit.exe",
              ],
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                cwasmPath,
                "--quiet",
                "--",
                "/fixtures/minimal_exit.exe",
              ],
              workDir,
              Math.max(1, Math.floor(warmup / 2)),
              Math.max(5, Math.floor(runs / 2) + 2),
            ),
          );
          abComparisons.push(
            measureAlternatingAB(
              "cpubench_fixed_wasm32_wasmtime",
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                baseCwasm,
                "--quiet",
                "--",
                "/fixtures/cpubench_fixed.exe",
              ],
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                cwasmPath,
                "--quiet",
                "--",
                "/fixtures/cpubench_fixed.exe",
              ],
              workDir,
              Math.max(1, Math.floor(warmup / 2)),
              Math.max(5, Math.floor(runs / 2) + 2),
              "CHECKSUM ",
            ),
          );
          abComparisons.push(
            measureAlternatingAB(
              "gdi_bench_wasm32_wasmtime",
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                baseCwasm,
                "--quiet",
                "--",
                "/fixtures/gdi_bench.exe",
              ],
              [
                wasmtime,
                "--allow-precompiled",
                "--dir",
                `${FIXTURES_DIR}::/fixtures`,
                cwasmPath,
                "--quiet",
                "--",
                "/fixtures/gdi_bench.exe",
              ],
              workDir,
              Math.max(1, Math.floor(warmup / 2)),
              Math.max(5, Math.floor(runs / 2) + 2),
              "GDI_OK",
            ),
          );
        }
      }
    }

    const report = {
      meta: hostMetadata(),
      binaries: await collectBinaryInfo(prefix),
      wasmtime_compile_ms: wasmCompileMs,
      workloads,
      ab_comparisons: abComparisons,
      profiles,
    };
    mkdirSync(dirname(outJson), { recursive: true });
    await Bun.write(outJson, JSON.stringify(report, null, 2) + "\n");
    console.log(`Wrote E2E benchmark report to ${outJson}`);
    for (const w of workloads) {
      const ws = w.warm_summary;
      const p50 = (key: string): number => {
        const s = ws[key];
        return s && "p50" in s ? s.p50 : 0;
      };
      const wall = p50("wall_ms");
      const rss = p50("max_rss_bytes") / (1024 * 1024);
      const fp = p50("peak_footprint_bytes") / (1024 * 1024);
      const ins = p50("instructions_retired") / 1e6;
      const ipc = p50("ipc");
    console.log(
      `  ${w.name.padEnd(32)}  wall=${wall.toFixed(2).padStart(8)} ms  RSS=${rss.toFixed(1).padStart(6)} MiB  fp=${fp.toFixed(1).padStart(6)} MiB  ins=${ins.toFixed(1).padStart(8)}M  IPC=${ipc.toFixed(2)}`,
    );
    }
    if (abComparisons.length > 0) {
      console.log("\nAlternating A/B Verification (baseline vs optimized):");
      for (const ab of abComparisons) {
        console.log(
          `  ${ab.name.padEnd(32)}  wall=${ab.baseline_p50_wall_ms.toFixed(2)}->${ab.optimized_p50_wall_ms.toFixed(2)} ms (${ab.wall_speedup.toFixed(2)}x, paired=${ab.paired_wall_ratio_p50.toFixed(2)}x)  ins=-${ab.insns_reduction_pct.toFixed(1)}%  RSS=-${ab.rss_reduction_pct.toFixed(1)}%`,
        );
      }
    }
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
}

function printUsage(stream: "stdout" | "stderr" = "stdout"): void {
  const text =
    "usage: bench_e2e.ts [-h] --prefix PREFIX --out OUT [--runs RUNS] [--warmup WARMUP]\n" +
    "                    [--baseline-prefix BASELINE_PREFIX]\n" +
    "                    [--profile-bin PROFILE_BIN] [--profile-dir PROFILE_DIR]\n\n" +
    "Reproducible end-to-end, startup, memory, binary-size, and CPU-profile harness for Zine.\n\n" +
    "options:\n" +
    "  -h, --help                         show this help message and exit\n" +
    "  --prefix PREFIX                    Install prefix containing bin/zine.aarch64 etc.\n" +
    "  --out OUT                          Output JSON path\n" +
    "  --runs RUNS                        Warm samples per workload (default: 7)\n" +
    "  --warmup WARMUP                    Warmup runs per workload (default: 2)\n" +
    "  --baseline-prefix BASELINE_PREFIX  Optional baseline prefix for alternating A/B trials\n" +
    "  --profile-bin PROFILE_BIN          Unstripped safe binary for macOS `sample` profiling\n" +
    "  --profile-dir PROFILE_DIR          Directory for folded stacks and raw sample output\n";
  if (stream === "stdout") {
    process.stdout.write(text);
  } else {
    process.stderr.write(text);
  }
}

function parseIntArg(flag: string, raw: string): number {
  if (!/^-?\d+$/.test(raw)) {
    console.error(`bench_e2e.ts: error: argument ${flag}: invalid int value: ${JSON.stringify(raw)}`);
    printUsage("stderr");
    process.exit(2);
  }
  return Number.parseInt(raw, 10);
}

async function main(): Promise<void> {
  const argv = Bun.argv.slice(2);
  let prefix: string | null = null;
  let out: string | null = null;
  let runs = 7;
  let warmup = 2;
  let profileBin: string | null = null;
  let profileDir: string | null = null;
  let baselinePrefix: string | null = null;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "-h" || arg === "--help") {
      printUsage("stdout");
      process.exit(0);
    }

    let flag = arg;
    let inlineVal: string | null = null;
    const eqIdx = arg.indexOf("=");
    if (arg.startsWith("--") && eqIdx !== -1) {
      flag = arg.slice(0, eqIdx);
      inlineVal = arg.slice(eqIdx + 1);
    }

    const nextVal = (): string => {
      if (inlineVal !== null) {
        return inlineVal;
      }
      if (i + 1 >= argv.length) {
        console.error(`bench_e2e.ts: error: argument ${flag}: expected one argument`);
        printUsage("stderr");
        process.exit(2);
      }
      i += 1;
      return argv[i]!;
    };

    switch (flag) {
      case "--prefix":
        prefix = nextVal();
        break;
      case "--out":
        out = nextVal();
        break;
      case "--runs":
        runs = parseIntArg(flag, nextVal());
        break;
      case "--warmup":
        warmup = parseIntArg(flag, nextVal());
        break;
      case "--profile-bin":
        profileBin = nextVal();
        break;
      case "--profile-dir":
        profileDir = nextVal();
        break;
      case "--baseline-prefix":
        baselinePrefix = nextVal();
        break;
      default:
        console.error(`bench_e2e.ts: error: unrecognized arguments: ${arg}`);
        printUsage("stderr");
        process.exit(2);
    }
  }

  const missing: string[] = [];
  if (prefix === null) missing.push("--prefix");
  if (out === null) missing.push("--out");
  if (missing.length > 0) {
    console.error(
      `bench_e2e.ts: error: the following arguments are required: ${missing.join(", ")}`,
    );
    printUsage("stderr");
    process.exit(2);
  }

  await runSuite(
    resolve(prefix!),
    resolve(out!),
    runs,
    warmup,
    profileBin !== null ? resolve(profileBin) : null,
    profileDir !== null ? resolve(profileDir) : null,
    baselinePrefix !== null ? resolve(baselinePrefix) : null,
  );
}

if (import.meta.main) {
  await main();
}
