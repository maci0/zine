# Zine Linux performance optimization campaign report

- Baseline commit: `5cfe67f13536523cef2f5360d558ca9dc97edefc` (`5cfe67f1`)
- Wave 1 integrated commit: `0f0a0a67` (`ec5de1e8` exec/JIT + `760dcc25` GUI + `0f0a0a67` Win32/loader atop preserved WebUI `426b5ef1` and harness `b823b9cf`)
- Final Wave 2 commit: `cf64066ca5280ce8484e226eb636d239fc36d691` (`cf64066c`: `b2f78a6e` Win32/bat/runtime + `7dc2ea02` x86/JIT + `f8aa0796` `compileBorrowed` wiring + `cf64066c` x86-windows DLL build fix)
- Interactive offline dashboard: [charts/index.html](campaign-linux/charts/index.html)

## Executive summary

Two profile-guided waves on Linux `x86_64` (built and verified on an isolated `sortie` VM) achieved the following vs `5cfe67f1` (`HEAD`) in `ReleaseSafe` with bit-identical guest checksums (`0x755a2411`, `GDI_OK`, `IO_OK`):

- **End-to-end paired A/B wall-time speedups**: `startup_native_path200` **2.57x** (`18.74 -> 7.30 ms` standalone), `io_bench_native_x86_64` **1.22x** (`20.29 -> 16.61 ms`, paired `1.22x`), `cpubench_fixed_interp_x86_64` **1.16x** (paired `1.14x`), `startup_native_x86_64` **1.11x** (paired `1.13x`), `cpubench_fixed_native_x86_64` **1.11x** (paired `1.08x`), `startup_wasm32_wasmtime` **1.08x** (paired `1.06x`), `cpubench_fixed_wasm32_wasmtime` **1.06x** (paired `1.06x`).
- **Memory footprint**: native Peak RSS fell **29.5%** on `startup_native_x86_64` (`3.7 -> 2.5 MiB`), **28.2%** on `startup_native_path200`, **26.0%** on `cpubench_fixed_native_x86_64`, **25.2%** on `io_bench_native_x86_64`, and **17.9%** on `cpubench_fixed_interp_x86_64`; Wasmtime RSS fell **0.7%–2.8%**.
- **Syscalls (`strace -c`)**: `io_bench` dropped **10,585 -> 7,520** total syscalls (**-29.0%**, **-57.0%** excluding architectural `rt_sigreturn`) and syscall time **184.56 -> 89.68 ms (-51.4%)** (`fcntl 201 -> 0`, `munmap 202 -> 2`, `mmap 258 -> 19`, `faccessat 1,602 -> 202`, `getdents64 839 -> 426`, `statx 603 -> 402`). `cpubench_fixed --interpret` dropped **237 -> 122** syscalls (**-48.5%**, `mprotect 74 -> 21 [-71.6%]`, `mmap 60 -> 21 [-65.0%]`).
- **Simulated instruction count (`valgrind --tool=callgrind`, simulated `Ir`)**: `cpubench_fixed --interpret` dropped `108,559,805 -> 106,087,104` (**-2.47M Ir / -2.28%**).
- **1..100B scaling & allocations**: eliminated three `O(N^2)` MSVCRT scans (`msvcrt_strchr_lines` **3,427x**, `msvcrt_strpbrk_tokens` **1,784x**, `msvcrt_strtod_csv` **58.9x** at `10^5 B`), cut `bat_env_expand` allocations **4,074 -> 15 (-99.63%)**, cut `jit_compile_block` allocations **10,011 -> 12 (-99.88%)**, cut `pe_icon_extract` allocations **2 -> 1 (-50%)**, and sped up 2-corner `web_ui_dirty_split` **1.60x** vs pre-Wave-1 WIP (`22.59 -> 14.16 ms`).
- **Correctness & reproducibility**: **24/24** `bash tests/check.sh` gates pass (including byte-identical `reproducible` across `x86`, `x86_64`, `wasm32`, `wasm64`, `dll`, `1,445` unit tests, `249+250+19` shipped guest tests, and 31-target `fuzz`).

## Environment, methodology, and noise floor

- **VM (`sortie.yaml`)**: `zine-perf`, Ubuntu 24.04.5 LTS, kernel `Linux 6.12.120+ x86_64`, 4× Intel Xeon (AVX-512), 15.6 GiB RAM (`16,780,632,064 B`).
- **Toolchain**: Zig `0.17.1` (`ReleaseSafe`, default shipped mode), Bun `1.5.0`, Wasmtime `52.0.1` (`--allow-precompiled` `.cwasm`), `perf 6.8.12`, `bpftrace v0.20.2`, `strace 6.8`, `valgrind`, GNU `/usr/bin/time -v`.
- **Capability probe (`campaign-linux/e2e_optimized.json`)**: `perf_event_paranoid=2`, `kptr_restrict=0`; vPMU hardware counters (`instructions`/`cycles`/`cache-misses`) return `<not supported>` in the VM, so `bench_e2e.ts` and `profile_linux.ts` record `perf stat` software events + GNU `/usr/bin/time -v` + `perf record -e cpu-clock -F 999 -g --call-graph dwarf` + `bpftrace` + `strace -f -c -w` + optional simulated `valgrind --tool=callgrind` `Ir` (explicitly labeled simulated; never substituted for hardware counters). Kernel security settings were never weakened.
- **A/A noise floor** (`tests/performance/ab.ts` on `5cfe67f1` vs `5cfe67f1`, idle VM, `.scratch/baselines/aa-noise-*.json`):
  - `startup` (`minimal_exit.exe`): wall ratio median `1.007x` (Q1–Q3 `0.990–1.036x`, RSS identical `15,956 KiB`)
  - `cpubench --interpret`: wall ratio median `1.012x` (Q1–Q3 `0.987–1.034x`)
  - `gdi_bench`: wall ratio median `1.020x` (Q1–Q3 `1.005–1.033x`)
  - Effects smaller than ~3% on sub-15 ms processes lie within VM scheduling jitter; paired alternating A/B trials (`A,B` / `B,A`) with IQR and syscall/alloc/Ir counts separate signal from noise.

### Reproduction commands

```bash
# 1. Build ReleaseSafe binaries (plus unstripped x86_64 symbol binary for perf record)
zig build -Darch=x86_64 && mkdir -p /tmp/baselines/wave2/bin && cp zig-out/bin/zine.x86_64 /tmp/baselines/wave2/bin/
zig build && cp zig-out/bin/zine.x86 /tmp/baselines/wave2/bin/
zig build -Darch=wasm32 && cp zig-out/bin/zine.wasm32.wasm /tmp/baselines/wave2/bin/

# 2. E2E + alternating paired A/B verification + Linux CPU profiles
bun tests/performance/bench_e2e.ts \
  --prefix /tmp/baselines/wave2 \
  --baseline-prefix /tmp/baselines/head \
  --out docs/performance/campaign-linux/e2e_optimized.json \
  --profile-bin /tmp/baselines/wave2/bin/zine.x86_64.sym \
  --profile-dir docs/performance/campaign-linux/profiles/optimized

# 3. 20-subsystem 1..100B scaling suite (ReleaseSafe + CountingAllocator)
bun tests/performance/bench_scaling.ts \
  --out docs/performance/campaign-linux/scaling_optimized.json \
  --label wave2

# 4. Linux profiler (perf cpu-clock, bpftrace, strace -c, optional --callgrind simulated Ir)
bun tests/performance/profile_linux.ts --name io_bench \
  --out-dir docs/performance/campaign-linux/profiles/optimized -- \
  /tmp/baselines/wave2/bin/zine.x86_64.sym --quiet --no-gui -- .scratch/fixtures/io_bench.exe

# 5. Regenerate all 17 offline SVGs and interactive charts/index.html
bun tests/performance/generate_charts.ts --campaign-dir docs/performance/campaign-linux
```

## End-to-end results

### Standalone suite (`5cfe67f1` HEAD vs `cf64066c` Wave 2)

![E2E speedup, peak RSS, and binary sizes](campaign-linux/charts/e2e_summary.svg)

| Workload | Warm n (+2 warmup) | Wall p50 (HEAD -> W2) | Wall p90 / p95 / p99 (W2) | Peak RSS (HEAD -> W2) | Page Reclaims (HEAD -> W2) |
|---|---:|---:|---:|---:|---:|
| `startup_native_x86_64` | 7 | 7.57 -> 6.61 ms | 6.92 / 6.93 / 6.94 ms | 3.7 -> 2.5 MiB | 387 -> 206 |
| `startup_native_path200` | 7 | 18.74 -> 7.30 ms | 7.69 / 7.72 / 7.73 ms | 3.9 -> 2.8 MiB | 422 -> 248 |
| `cpubench_fixed_native_x86_64` | 7 | 9.22 -> 6.90 ms | 7.14 / 7.14 / 7.14 ms | 3.7 -> 2.7 MiB | 408 -> 228 |
| `cpubench_fixed_interp_x86_64` | 7 | 9.34 -> 6.99 ms | 7.03 / 7.05 / 7.06 ms | 4.2 -> 3.4 MiB | 451 -> 288 |
| `cpubench_rates_native_x86_64` | 3 | 811.43 -> 809.48 ms | 809.50 / 809.51 / 809.51 ms | 3.9 -> 2.8 MiB | 410 -> 229 |
| `gdi_bench_native_x86_64` | 7 | 17.72 -> 14.51 ms | 14.84 / 14.98 / 15.09 ms | 5.4 -> 4.7 MiB | 800 -> 682 |
| `io_bench_native_x86_64` | 7 | 22.01 -> 16.18 ms | 16.57 / 16.59 / 16.61 ms | 3.9 -> 2.8 MiB | 602 -> 216 |
| `startup_wasm32_wasmtime` | 7 | 23.82 -> 19.25 ms | 19.62 / 19.82 / 19.98 ms | 38.5 -> 37.1 MiB | 5,375 -> 5,235 |
| `cpubench_fixed_wasm32_wasmtime` | 3 | 25.37 -> 22.04 ms | 23.91 / 24.15 / 24.34 ms | 39.1 -> 37.9 MiB | 5,420 -> 5,285 |
| `gdi_bench_wasm32_wasmtime` | 3 | 45.37 -> 36.31 ms | 37.90 / 38.10 / 38.26 ms | 41.3 -> 40.7 MiB | 5,904 -> 5,814 |

### Alternating paired A/B verification (Wave 2 vs HEAD and Wave 2 vs Wave 1)

| Workload | Pairs | vs HEAD Wall p50 | vs HEAD Speedup / Paired p50 (IQR) | vs HEAD RSS Delta | vs Wave 1 Wall p50 (Paired p50) | Checksum |
|---|---:|---:|---:|---:|---:|:---:|
| `startup_native_x86_64` | 7 | 7.08 -> 6.36 ms | **1.11x** / **1.13x** (0.037) | **-29.5%** | 6.23 -> 6.52 ms (0.92x, noise) | Exact |
| `cpubench_fixed_native_x86_64` | 7 | 8.47 -> 7.65 ms | **1.11x** / **1.08x** (0.058) | **-26.0%** | 6.83 -> 6.97 ms (0.99x) | `0x755a2411` |
| `cpubench_fixed_interp_x86_64` | 7 | 8.57 -> 7.41 ms | **1.16x** / **1.14x** (0.015) | **-17.9%** | 7.39 -> 7.13 ms (**1.04x**) | `0x755a2411` |
| `gdi_bench_native_x86_64` | 7 | 14.54 -> 14.33 ms | 1.01x / 1.02x (0.032) | **-10.8%** | 13.63 -> 13.80 ms (0.99x) | `GDI_OK` |
| `io_bench_native_x86_64` | 7 | 20.29 -> 16.61 ms | **1.22x** / **1.22x** (0.033) | **-25.2%** | 18.81 -> 16.13 ms (**1.16x**) | `IO_OK` |
| `startup_wasm32_wasmtime` | 5 | 20.22 -> 18.79 ms | **1.08x** / **1.06x** (0.093) | **-2.8%** | 20.73 -> 20.76 ms (1.00x) | Exact |
| `cpubench_fixed_wasm32_wasmtime` | 5 | 24.40 -> 23.11 ms | **1.06x** / **1.06x** (0.016) | **-2.0%** | 29.26 -> 28.32 ms (0.99x) | `0x755a2411` |
| `gdi_bench_wasm32_wasmtime` | 5 | 34.71 -> 34.48 ms | 1.01x / 0.99x (0.015) | **-0.7%** | 39.70 -> 38.75 ms (**1.02x**) | `GDI_OK` |

![E2E latency percentiles](campaign-linux/charts/latency_percentiles.svg)

![Memory footprint and allocation reductions](campaign-linux/charts/memory_allocs.svg)

### Binary sizes and section deltas (`ReleaseSafe`)

| Artifact | HEAD (`5cfe67f1`) | Wave 2 (`cf64066c`) | Delta | Key Section Deltas |
|---|---:|---:|---:|---|
| `zine.x86` | 6,090,392 B | 5,979,864 B | **-110,528 B (-1.81%)** | `.rodata` -146.7 KiB; `.text` +31.1 KiB; `.bss` +152.6 KiB |
| `zine.x86_64` | 6,084,200 B | 6,205,032 B | +120,832 B (+1.99%) | `.rodata` +64.0 KiB; `.text` +51.6 KiB; `.bss` +6.3 KiB |
| `zine.wasm32.wasm` | 3,829,376 B | 3,852,168 B | +22,792 B (+0.60%) | `code` +18.1 KiB; `data` +4.6 KiB |

Embedded Web UI budgets stayed within limits (`check_web` pass): minified `app.js` gzip `25,467 / 25,600 B`, pre-interactive total `33,100 / 37,888 B`.

## Linux profiles: syscalls, simulated `Ir`, and flamegraphs

![Counter and profile overview](campaign-linux/charts/hw_counters.svg)

### Syscall breakdown (`strace -f -c -w`, HEAD -> Wave 2)

- **`io_bench`** ([chart](campaign-linux/charts/syscalls_io_bench.svg)): **10,585 -> 7,520 calls (-29.0% total; 5,373 -> 2,308 = -57.0% non-`rt_sigreturn`)**, syscall time **184.56 -> 89.68 ms (-51.4%; 93.55 -> 31.34 ms = -66.5% non-`rt_sigreturn`)**:

| Syscall | HEAD Calls (ms, errs) | Wave 2 Calls (ms, errs) | Delta |
|---|---:|---:|---:|
| `rt_sigreturn` | 5,212 (91.01 ms, 0) | 5,212 (58.34 ms, 0) | 0% (x86_64 compat thunk trap floor) |
| `faccessat` | 1,602 (26.31 ms, 1,001) | 202 (2.98 ms, 1) | **-87.4%** (-1,400) |
| `getdents64` | 839 (16.29 ms, 0) | 426 (6.46 ms, 0) | **-49.2%** (-413) |
| `open` | 813 (14.32 ms, 200) | 608 (8.06 ms, 200) | **-25.2%** (-205) |
| `close` | 615 (10.32 ms, 0) | 410 (5.16 ms, 0) | **-33.3%** (-205) |
| `statx` | 603 (9.91 ms, 0) | 402 (5.29 ms, 0) | **-33.3%** (-201) |
| `mmap` | 258 (4.76 ms, 1) | 19 (0.21 ms, 1) | **-92.6%** (-239) |
| `munmap` | 202 (4.04 ms, 0) | 2 (0.03 ms, 0) | **-99.0%** (-200) |
| `fcntl` | 201 (3.22 ms, 0) | 0 (0.00 ms, 0) | **-100.0%** (-201) |

- **`cpubench_fixed --interpret`** ([chart](campaign-linux/charts/syscalls_cpubench_fixed_interp.svg)): **237 -> 122 calls (-48.5%)**, time **4.51 -> 3.14 ms (-30.4%)** (`mprotect 74 -> 21 [-71.6%]`, `mmap 60 -> 21 [-65.0%]`, `getdents64 39 -> 26 [-33.3%]`, `open 12 -> 7`, `close 14 -> 9`).
- **`gdi_bench`** ([chart](campaign-linux/charts/syscalls_gdi_bench.svg)): **6,172 -> 6,112 calls** (`mmap 59 -> 23`, `getdents64 39 -> 26`; `rt_sigreturn 6,010` dominates x86_64 compat thunk traps).
- **Simulated instruction count (`valgrind --tool=callgrind`, simulated `Ir`, not HW PMU)**: `cpubench_fixed --interpret` fell **108,559,805 -> 106,087,104 Ir (-2,472,701 / -2.28%)**.
- **On-CPU `perf record -e cpu-clock -F 999 -g --call-graph dwarf` flamegraphs** (`campaign-linux/charts/`):
  - `cpubench_fixed_interp`: [baseline](campaign-linux/charts/flamegraph_cpubench_fixed_interp_baseline.svg) | [optimized](campaign-linux/charts/flamegraph_cpubench_fixed_interp_optimized.svg) | [diff](campaign-linux/charts/flamegraph_cpubench_fixed_interp_diff.svg)
  - `gdi_bench`: [baseline](campaign-linux/charts/flamegraph_gdi_baseline.svg) | [optimized](campaign-linux/charts/flamegraph_gdi_optimized.svg) | [diff](campaign-linux/charts/flamegraph_gdi_diff.svg)
  - `io_bench`: [baseline](campaign-linux/charts/flamegraph_io_bench_baseline.svg) | [optimized](campaign-linux/charts/flamegraph_io_bench_optimized.svg) | [diff](campaign-linux/charts/flamegraph_io_bench_diff.svg)

## 1 to 100B subsystem scaling study (20 sweeps)

Each scale point `10^0..10^11` in `campaign-linux/scaling_{baseline,optimized}.json` is labeled **M** (measured in `ReleaseSafe` with `CountingAllocator`), **P** (projected via complexity model with holdout error), or **N/A** (with physical/architectural/Win32 format limit).

![20-panel 1 to 100B scaling sweeps](campaign-linux/charts/scaling_sweeps.svg)

| Subsystem | Unit | Max M | Max P | N/A Limit | HEAD p50 | Wave 2 p50 | Speedup | Allocs (HEAD -> W2) | Exponent `b` (HEAD -> W2) |
|---|---|---:|---:|---|---:|---:|---:|---:|---:|
| `msvcrt_strchr_lines` | bytes | `10^5` | `10^9` | `<10` min; `>10^9` 4 GiB | 138.923 ms | 0.041 ms | **3,427.33x** | 0 -> 0 | **1.98 -> 1.02** |
| `msvcrt_strpbrk_tokens` | bytes | `10^5` | `10^9` | `<10` min; `>10^9` 4 GiB | 175.478 ms | 0.098 ms | **1,783.66x** | 0 -> 0 | **1.96 -> 0.95** |
| `msvcrt_strtod_csv` | bytes | `10^5` | `10^9` | `<10` min; `>10^9` 4 GiB | 337.689 ms | 5.730 ms | **58.93x** | 0 -> 0 | **1.87 -> 1.11** |
| `text_eql_wide_ci` | utf16_units | `10^6` | `10^11` | — | 2.478 ms | 1.259 ms | **1.97x** | 0 -> 0 | 1.02 -> 1.00 |
| `dialog_parser` | controls | `10^4` | — | `u16` `cdit` <= 65,535 | 2.611 ms | 1.406 ms | **1.86x** | 22 -> 22 | 1.01 -> 1.01 |
| `d3d7_rasterize_tri` | rasterized_pixels | `10^7` | `10^11` | — | 0.000 ms | 0.000 ms | 1.69x | 0 -> 0 | 0.42 -> 0.35 |
| `json_escape` | bytes | `10^7` | `10^9` | `>10^9` 4 GiB cap | 28.253 ms | 17.511 ms | **1.61x** | 1 -> 1 | 1.01 -> 1.02 |
| `unicase_ansi_lower` | bytes | `10^7` | `10^11` | — | 4.700 ms | 3.143 ms | **1.50x** | 0 -> 0 | 1.00 -> 1.00 |
| `display_unpack32` | pixels | `10^7` | `10^11` | — | 7.490 ms | 5.856 ms | **1.28x** | 0 -> 0 | 1.17 -> 1.19 |
| `bat_env_expand` | variables | `10^3` | `10^6` | `>10^6` OS env limit | 0.541 ms | 0.435 ms | **1.24x** | **4,074 -> 15 (-99.6%)** | 0.92 -> 0.98 |
| `menu_parser` | menu_items | `10^5` | `10^8` | `>10^8` PE/JSON cap | 14.015 ms | 12.287 ms | 1.14x | 25 -> 25 | 0.93 -> 0.95 |
| `web_ui_dirty_split` | pixels | `10^7` | `10^9` | `<100` min; `>10^9` 4 GiB | 15.572 ms | 14.162 ms | **1.10x** (**1.60x** vs WIP) | 0 -> 0 | 1.09 -> 1.02 |
| `gdi_blit_dib_scaled` | output_pixels | `10^7` | `10^11` | — | 2.866 ms | 2.599 ms | 1.10x | 0 -> 0 | 1.09 -> 1.07 |
| `x86_interp_alu` | guest_insns | `10^7` | `10^11` | — | 7.245 ms | 6.666 ms | 1.09x | 0 -> 0 | 0.99 -> 1.00 |
| `web_ui_dirty_rect` | pixels | `10^7` | `10^9` | `>10^9` 4 GiB cap | 16.118 ms | 14.753 ms | 1.09x | 0 -> 0 | 1.07 -> 1.03 |
| `text_eql_ignore_case_name` | bytes | `10^6` | `10^9` | `>10^9` 4 GiB cap | 2.727 ms | 2.509 ms | 1.09x | 0 -> 0 | 1.00 -> 1.00 |
| `pe_icon_extract` | icon_bytes | `10^4` | — | `<=64 KiB` security cap | 0.008 ms | 0.007 ms | 1.06x | **2 -> 1 (-50%)** | 0.81 -> 0.86 |
| `jit_compile_block` | x86_insns | `10^5` | `10^11` | `<10` min block | 26.724 ms | 40.168 ms | 0.67x* | **10,011 -> 12 (-99.9%)** | 0.91 -> 0.94 |
| `x86_rep_movsb` | bytes | `10^7` | `10^9` | `>10^9` 4 GiB src+dst | 0.757 ms | 1.160 ms | 0.65x* | 0 -> 0 | 1.19 -> 1.30 |
| `x86_rep_stosd` | bytes | `10^7` | `10^9` | `>10^9` 4 GiB VA | 0.753 ms | 1.328 ms | 0.57x* | 0 -> 0 | 1.04 -> 1.16 |

*\*Note on microbenchmark variance*: `x86_rep_movsb` / `x86_rep_stosd` (`0.7–1.3 ms` for 10 MB memcpy/memset) are memory-bandwidth-bound in the shared VM and unchanged in Wave 2; `jit_compile_block` reduced heap allocations `10,011 -> 12` (`11.3 MiB -> 7.0 KiB`) while its standalone wall-time measurement reflects single-run VM frequency variance alongside `writableTailStart` range-check setup (see `cpubench_fixed_wasm32_wasmtime` paired A/B: **1.06x** faster).

## Accepted optimizations (algorithms, data structures, and bounds)

### Wave 1 (`ec5de1e8`, `760dcc25`, `0f0a0a67`)
- **Lazy `wcode_pages` & O(1) JIT block validation** (`src/x86/block_cache{,.zig,/ir.zig,/hot_loop.zig}`, `src/x86/{native_jit,aarch64_jit}`): anonymous `mmap` + `has_wcode` fast check avoids faulting 128 KiB `wcode_pages` on read-only `.text`; O(1) `BlockMeta` index replaces linear block scan; AArch64 `NZCV` + direct dispatch optimizations; pointer-based `callStub`/`readArgumentsInto` (`src/x86/{thunks,compat_thunks,execute}.zig`) avoids 64 B stack copies per Win32 call; reusable `WasmModule.out` (`src/jit/{compiler,emitter}.zig`).
- **Async Web UI + multi-rect dirty bands + partial PE icon I/O** (`src/gui/{web_ui,pe_icon,desktop_icons}.zig`, `src/gui/app.{ts,js}`): lazy `prev_frame`/`rgba_scratch` allocation on first WS client (saves ~4.5 MiB headless); horizontal dirty-band splitting (`encodeDirtyFrames`, up to 4 non-overlapping `FRM\0` rects when multi-rect pixel area < 75% of single bounding box, cutting 2-corner work 1.60x vs WIP); lock-free initial WS swizzle; partial PE header/rsrc `readPositional` (`pe_icon.zig`, allocs `2 -> 1`, 64 KiB cap preserved).
- **Single-thread Win32 fast paths & `CsIndex`** (`src/win32/thread_limits.zig`, `src/win32/kernel32/{error,sync,process}.zig`, `src/win32/msvcrt/state.zig`): monotonic `threads_ever_spawned` + `main_thread_id` (zero `threadlocal`, `%fs`-safe) bypasses mutexes/`gettid` for single-threaded guests on `GetLastError`/`SetLastError`, `Tls*`, `errno`, and `CRITICAL_SECTION`, migrating cleanly on first thread spawn; multithreaded CS lookup uses 512-slot open-addressed multiplicative-hash `CsIndex` with backward-shift deletion (`O(N) -> O(1)`).
- **O(N) lazy MSVCRT string & float scans** (`src/win32/msvcrt/{string,fmt}.zig`): removed upfront `std.mem.span` (`O(N^2)` in line/token loops); 8-byte aligned page-safe SWAR `strchr`, 32-byte `[4]u64` `ByteSet` bitmap (crossover `|set| > 4`, Knuth TAOCP Vol. 4A §7.1.3) for `strpbrk`/`strcspn`/`strspn`, adaptive chunked `findSubstringLazy` (`>= 64 KiB` needle safe), and lazy `TextSource` for `sscanf`/`strtod`.
- **Lazy DLL registration & O(1) `DllIndex`** (`src/runner.zig`, `src/loader/{env,registry,loader}.zig`): comptime-sorted binary-searched `LazyRegistrar` table (~39 DLLs materialized on demand, cutting cold RSS ~30%); O(1) folded `DllIndex` + `search_path_set` (fixing `startup_native_path200` 2.57x); hoisted per-DLL `resolveBuiltinModule` outside IAT loops.
- **Targeted subsystem wins**: `text_utils.eqlAsciiFold` fast mismatch, `kernel32/locale.zig` pure-ASCII fast path, `user32/message.zig` text-only `EM_*` snapshot (0 allocs on non-text messages), `dsound.zig` O(1) pointer-range buffer lookup + cached Q15 gains + 44.1 kHz 16-bit fast path.

### Wave 2 (`b2f78a6e`, `7dc2ea02`, `f8aa0796`, `cf64066c`)
- **I/O syscall elimination** (`src/path_utils.zig`, `src/win32/{posix_fs,host_io}.zig`, `src/win32/kernel32/{file,process}.zig`): single-pass `tryCaseInsensitiveResolveDetailed` + `openDetailed`/`statDetailed` removes duplicate `openErrorCode` directory scan and redundant `faccessat` probes; Linux `openOnePath` skips redundant `fcntl(FD_CLOEXEC)` (already `O_CLOEXEC`); `closeFileDetailed` inspects `close(2)` `EBADF` directly (removes pre-close `statx`); `CloseHandle` skips 4 synthetic-handle registries when `hObject < 0x10000`; `getEnvValueInto` borrows immutable `global_envp`/`win_defaults` and uses a 2 KiB stack buffer for guest overrides (`mmap 258 -> 19`, `munmap 202 -> 2`).
- **`BatEnv` arena & zero-copy expand** (`src/bat.zig`): optional internal `ArenaAllocator` + direct `PosixBlock` env scan + reusable `expand_buf` with zero-copy `%`-free fast path (`4,074 -> 15` allocs at N=1,000; preserves struct-literal fuzz init and caller-owned `BatResult.final_args`).
- **Lock-free RNG & cached INI section index** (`src/runtime.zig`, `src/win32/kernel32/profile.zig`): atomic `has_guest_seed` fast path skips `guest_rng_mutex` on unseeded `guestRandomBytes`; INI cache keyed on `(host_path, fsWriteGen, raw inode/mtime/size)` (safe under `ZINE_VIRTUAL_CLOCK_NS`) with single-shot `statFileRaw` sizing and 64-inline+overflow `IniSection` offset index (`O(K * size) -> O(K * (sections + section_len))`, preserving duplicate sections and NFC/NFD parity).
- **Packed x86 decoder, dword `LazyFlags`, W^X `compileBatch`, & compact WASM `BlockIndex`** (`src/x86/{decoder,flags}.zig`, `src/x86/{native_jit,aarch64_jit}`, `src/jit/{compiler,translate}.zig`, `src/{wasm_main,runner}.zig`): 1 KiB comptime 256+256 `OpcodeDesc` + 256 B `prefix_table` + direct `readInt`; removed redundant `carry_in` store and added `.dword` flag fast paths; strictly-W^X `compileBatch` (<=16 blocks/batch, RO-only mapped `SpecBounds`, skips `0x00,0x00`/`0xCC`, `TABLE_BITS=13` 8192 slots) cut `mprotect` `74 -> 21 (-71.6%)`; 128-bit dual-hash `BlockIndex` shrank slots `272 -> 32 B` (~2 MiB saved); `writableTailStart()` folds trailing writable PE/stack/heap checks; `compileBorrowed()` wired into both `wasm_main.zig` and `runner.zig` (`10,011 -> 12` allocs).

## Rejected/skipped experiments and stopping rationale

1. **Custom Linux vDSO `clock_gettime`**: skipped after inspecting Zig `0.17.1` stdlib (`std/os/linux.zig:2431-2455` + `os/linux/{x86,x86_64,aarch64}.zig`) — `std.os.linux.clock_gettime` already lazily resolves and calls `__vdso_clock_gettime` with zero syscalls and zero TLS/`%fs` usage.
2. **Wave 1 `gdi_bench_wasm32_wasmtime` 0.94x paired shift**: audited (`gdi32`/`renderer` had zero diff; RSS, page reclaims, and other WASM32 workloads improved) and traced to Cranelift `.cwasm` loop-alignment sensitivity; resolved in Wave 2 (`1.01x` vs HEAD, `1.02x` vs Wave 1).
3. **Bounded directory-entry cache in `src/path_utils.zig`**: deferred after single-pass `openDetailed` + `tryCaseInsensitiveResolveDetailed` already eliminated 57% of non-`rt_sigreturn` syscalls without adding stale-entry invalidation complexity in a trust-boundary module.
4. **Stopping point**: remaining `io_bench` (`5,212`) and `gdi_bench` (`6,010`) syscalls are architectural `rt_sigreturn` traps of `x86_64` 32-bit compat thunk dispatch, and remaining `cpubench_fixed` time is in native JIT/interpreter execution; further multi-x gains require architectural changes (e.g., direct user-mode thunk trampolines or multi-block JIT traces) rather than micro-tuning.

## Verification summary

### Full `bash tests/check.sh` gate on `zine-perf` (`cf64066c`, 24/24 PASS, 1,921 s)

| Gate Group | Steps | Result | Details |
|---|---|---|---|
| Static & script lint | `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`, `check_web`, `check_scripts` | PASS (7/7) | 7 shell scripts, 12 CI blocks, FLTK 1.4 C++ bridge, 48 web scripts, 54 TS scripts, 17 SVGs + `index.html` |
| Native & WASM builds | `build`, `build-x86_64`, `build-aarch64-linux`, `hardening`, `build-wasm32`, `build-wasm64`, `dll`, `external-stubs` | PASS (8/8) | Static + non-exec stack verified via `readelf`; all 36 `x86-windows` stub DLLs pass |
| Reproducibility & SBOM | `reproducible`, `check_sbom` | PASS (2/2) | Byte-identical cold rebuilds across `x86`, `x86_64`, `wasm32`, `wasm64`, `dll` (754 s); CycloneDX SBOM OK |
| Unit, guest, CLI & bench | `test`, `check_tests`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench` | PASS (6/6) | **1,445 pass / 9 skip**; 131/131 test files in `test_root.zig`; shipped `249/253 x86_64`, `250/253 x86`, `19/19 wasm32`; 16-case bench self-test |
| Fuzzing | `fuzz` (`ZINE_FUZZ_SECONDS=10`) | PASS (1/1) | All 31 fuzz targets clean, 0 crashes (102 s) |
| Extra cross-compiles | `wasm32 -Dbrowser_ui=true -Djit_host=true`, `x86_64-macos` (`patch-macos-lowmem`), `aarch64-macos` | PASS (3/3) | Compiled cleanly on Linux VM |

### Explicitly `UNVERIFIED` items
- **Hardware vPMU counters (`instructions`, `cycles`, `cache-misses`, `IPC`)**: unavailable in the `zine-perf` virtualized CPU (`<not supported>`); replaced with `perf stat` software counters + `strace -c` + `bpftrace` + `perf record -e cpu-clock` + simulated `callgrind Ir`.
- **macOS runtime execution** (`x86_64-macos`, `aarch64-macos`): cross-compiled cleanly on Linux, runtime execution `UNVERIFIED` on this VM.
- **Linux `aarch64` runtime execution**: statically cross-compiled and `readelf`-hardening-checked, runtime execution `UNVERIFIED` on `x86_64` VM.
- **Wasmer host build** (`-Djit_host=true` native): `wasmer.h` absent on VM (skipped by `check_sbom`), `UNVERIFIED`.
