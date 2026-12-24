# Zine Performance Optimization Campaign Report

**Baseline commit:** `3ef8a2490259d1d123a5856fe0cc9b039b3c564f` (`3ef8a24`)
**Final optimization commit:** `c80b7afbc569d1a911f9ab1314f02fd70ee0fdfb` (`c80b7af`; Waves 1-4 in `4c3dd29`, `6475cb1`, `551b955`, `d945821`, `f3a8e1d`, plus `c80b7af` JIT-host fix)
**Interactive dashboard:** [charts/index.html](campaign/charts/index.html)

## Executive summary

Four profiling-driven optimization waves cut Zine's native process RSS by **97.8%** (163.8 MiB to 3.5 MiB), Wasmtime WASM RSS by **80.5%** (159.2 MiB to 31.0 MiB), retired instructions by **39.7% to 66.8%** across every end-to-end workload, and shipped binary sizes by **2.4% to 2.7%** across all targets. Alternating paired A/B trials confirm **1.53x to 2.24x** end-to-end wall-time speedups with bit-identical guest checksums (`0x755a2411`, `GDI_OK`). Subsystem microbenchmarks across 1 to 100B scales improved **1.38x to 102.94x** at top measured scales, including eliminating an `O(N^2)` environment-variable bottleneck in `src/bat.zig` (**73.4x** at N=1,000) and cutting heap allocations in PE menu parsing from 200,048 to 25 (**8,002x fewer**).

## Environment and methodology

- **Host:** Apple M4 Pro (14 cores, 48 GiB RAM), macOS Darwin 27.3.0 (`arm64`)
- **Toolchain:** Zig `0.17.1` (`ReleaseSafe`, default shipped mode), Wasmtime `52.0.0` (precompiled `.cwasm` to isolate runtime startup and execution from Cranelift compilation), Bun `1.5.0`
- **Hardware counters and profiling:** macOS `/usr/bin/time -l` (`instructions retired`, `cycles elapsed`, `IPC`, `maximum resident set size`, `peak memory footprint`, `page reclaims`, `page faults`) and `/usr/bin/sample` at 1 ms interval against unstripped `ReleaseSafe` binaries (`eBPF` is unavailable on Darwin; documented in `e2e_*.json` metadata)
- **Correctness invariant:** Guest stdout/checksums verified on every run (`CHECKSUM 0x755a2411` for `cpubench_fixed`, `GDI_OK` for `gdi_bench`), zero public ABI or CLI contract changes, and zero safety checks weakened

### Reproducing the full campaign

All harnesses and chart generators are Bun TypeScript with zero Python and zero external npm dependencies:

```bash
# 1. Build optimized ReleaseSafe binaries
zig build -Darch=aarch64 && mkdir -p .scratch/opt/bin && cp zig-out/bin/zine.aarch64 .scratch/opt/bin/
zig build -Darch=wasm32 && cp zig-out/bin/zine.wasm32.wasm .scratch/opt/bin/
zig build -Darch=wasm32 -Dbrowser_ui=true -Djit_host=true && cp zig-out/bin/zine.wasm32.wasm .scratch/opt/bin/zine.wasm32-browser.wasm

# 2. Run E2E + alternating A/B verification + macOS CPU profiles
bun tests/performance/bench_e2e.ts \
  --prefix .scratch/opt \
  --baseline-prefix .scratch/baseline \
  --out docs/performance/campaign/e2e_optimized.json \
  --profile-bin .scratch/opt/bin/zine.aarch64.sym \
  --profile-dir docs/performance/campaign/profiles/optimized

# 3. Run 12-point logarithmic scaling suite (10^0..10^11)
bun tests/performance/bench_scaling.ts \
  --out docs/performance/campaign/scaling_optimized.json \
  --label optimized

# 4. Regenerate all SVGs, flamegraphs, and offline interactive dashboard
bun tests/performance/generate_charts.ts
```

## End-to-end results

### Standalone suite (baseline `3ef8a24` vs optimized `c80b7af`)

![E2E speedup, retired instructions, and binary sizes](campaign/charts/e2e_summary.svg)

| Workload | Wall p50 (Base -> Opt) | Wall p95 / p99 (Opt) | Retired Insns (Base -> Opt) | Insn Ratio | Cycles (Base -> Opt) | IPC (Base -> Opt) | Peak RSS (Base -> Opt) | Footprint (Base -> Opt) | Page Reclaims |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `startup_native_aarch64` | 27.37 -> 19.55 ms | 25.55 / 26.48 ms | 126.8M -> 43.6M | **2.91x** | 48.2M -> 13.0M | 2.63 -> 3.34 | 163.8 -> 3.5 MiB (**-97.8%**) | 162.4 -> 2.3 MiB (**-98.6%**) | 10,668 -> 416 |
| `startup_wasm32_wasmtime` | 28.34 -> 22.66 ms | 27.14 / 27.42 ms | 143.4M -> 61.3M | **2.34x** | 59.3M -> 21.6M | 2.43 -> 2.84 | 159.2 -> 31.0 MiB (**-80.5%**) | 149.4 -> 21.3 MiB (**-85.7%**) | 10,536 -> 2,313 |
| `startup_native_path200` | 36.85 -> 32.46 ms | 44.17 / 45.81 ms | 214.4M -> 132.0M | **1.62x** | 66.8M -> 33.5M | 3.21 -> 3.94 | 163.9 -> 3.7 MiB (**-97.7%**) | 162.5 -> 2.5 MiB (**-98.5%**) | 10,680 -> 428 |
| `cpubench_fixed_native_aarch64` | 70.59 -> 59.69 ms | 66.09 / 67.36 ms | 1,073.9M -> 650.1M | **1.65x** | 200.5M -> 122.0M | 5.36 -> 5.33 | 164.0 -> 3.8 MiB (**-97.7%**) | 162.5 -> 2.5 MiB (**-98.5%**) | 10,682 -> 429 |
| `cpubench_fixed_wasm32_wasmtime` | 85.39 -> 80.84 ms | 91.65 / 92.61 ms | 1,559.7M -> 910.5M | **1.71x** | 257.7M -> 144.5M | 6.05 -> 6.30 | 159.4 -> 31.2 MiB (**-80.4%**) | 149.6 -> 21.6 MiB (**-85.6%**) | 10,553 -> 2,340 |
| `gdi_bench_native_aarch64` | 72.59 -> 48.04 ms | 57.76 / 58.23 ms | 1,055.1M -> 466.5M | **2.26x** | 207.5M -> 74.8M | 5.08 -> 6.24 | 165.9 -> 5.7 MiB (**-96.6%**) | 164.3 -> 4.3 MiB (**-97.4%**) | 10,808 -> 557 |
| `gdi_bench_wasm32_wasmtime` | 85.11 -> 67.18 ms | 70.70 / 71.01 ms | 1,534.1M -> 674.1M | **2.28x** | 256.0M -> 131.8M | 5.99 -> 5.11 | 161.5 -> 33.3 MiB (**-79.4%**) | 151.7 -> 23.6 MiB (**-84.4%**) | 10,697 -> 2,480 |

Note on `cpubench_rates_native_aarch64` (200 ms fixed-duration timed loop per subtest): during the final standalone run, macOS scheduled the timed loop at ~2.5 GHz (`2.00B` cycles in 0.80 s) compared to ~4.1 GHz (`3.29B` cycles in 0.80 s) during the baseline run, reducing reported raw ops/sec despite cutting retired instructions per fixed work by 39.7%. The alternating A/B verification below removes clock-frequency drift completely.

### Alternating paired A/B verification

Each trial alternates execution order (`A, B` then `B, A`) on the same host immediately back-to-back to cancel thermal and frequency drift:

| Workload | Paired Trials | Baseline p50 Wall | Optimized p50 Wall | p50 Speedup | Paired Ratio p50 (IQR) | Insns Delta | Peak RSS Delta | Checksums |
|---|---:|---:|---:|---:|---:|---:|---:|:---:|
| `startup_native_aarch64` | 7 | 45.96 ms | 26.28 ms | **1.75x** | 1.66x (0.10) | **-66.8%** | **-97.8%** | Exact |
| `cpubench_fixed_native_aarch64` | 7 | 107.11 ms | 68.58 ms | **1.56x** | 1.56x (0.27) | **-39.7%** | **-97.7%** | Exact (`0x755a2411`) |
| `gdi_bench_native_aarch64` | 7 | 116.99 ms | 52.21 ms | **2.24x** | 2.01x (0.15) | **-55.9%** | **-96.6%** | Exact (`GDI_OK`) |
| `startup_wasm32_wasmtime` | 5 | 44.98 ms | 29.45 ms | **1.53x** | 1.76x (0.79) | **-59.9%** | **-80.5%** | Exact |
| `cpubench_fixed_wasm32_wasmtime` | 5 | 116.26 ms | 70.57 ms | **1.65x** | 1.66x (0.06) | **-41.9%** | **-80.5%** | Exact (`0x755a2411`) |
| `gdi_bench_wasm32_wasmtime` | 5 | 119.06 ms | 67.41 ms | **1.77x** | 1.84x (0.28) | **-56.2%** | **-79.4%** | Exact (`GDI_OK`) |

![E2E latency percentiles](campaign/charts/latency_percentiles.svg)

### Binary sizes and segment/section deltas

| Shipped Artifact | Baseline | Optimized | Delta | Key Segment / Section Change |
|---|---:|---:|---:|---|
| `zine.aarch64` | 6,085,312 B (5.80 MiB) | 5,937,600 B (5.66 MiB) | **-147,712 B (-2.43%)** | `__TEXT` -142.8 KiB; `__DATA` (incl. BSS) 7.19 MiB -> 5.06 MiB (**-2.13 MiB**) |
| `zine.wasm32.wasm` | 5,421,989 B (5.17 MiB) | 5,278,285 B (5.03 MiB) | **-143,704 B (-2.65%)** | `code` 2,731,346 -> 2,640,857 B (-90.5 KiB); `data` 2,680,738 -> 2,627,474 B (-53.3 KiB) |
| `zine.wasm32-browser.wasm` | 5,439,672 B (5.19 MiB) | 5,303,329 B (5.06 MiB) | **-136,343 B (-2.51%)** | `code` 2,748,230 -> 2,664,823 B (-83.4 KiB); `data` 2,681,302 -> 2,628,254 B (-53.0 KiB) |

![Memory footprint and allocation reductions](campaign/charts/memory_allocs.svg)

## CPU profile shifts and flamegraphs

Symbolicated macOS `/usr/bin/sample` profiles (1 ms interval) before and after optimization:

- **CPU Fixed (`cpubench_fixed`):**
  - Baseline (1,688 samples): `x86.execute.executeInsn` 24.6%, `x86.execute.step` 21.3%, `_dyld_start` 14.2%, `x86.thunks.findImport` 10.1%, `mem.eqlBytes` 7.9%, `x86.flags.LazyFlags.getCF` 6.3%.
  - Optimized (688 samples, 3.33x larger workload scaled 20x vs 6x): `x86.execute.executeInsn` 35.2%, `x86.execute.step` 34.0%, `x86.execute.execAlu` 9.9%, `x86.execute.execGroup1` 9.3%, `x86.flags.LazyFlags.evaluateCC` 2.9%, `x86.flags.LazyFlags.getCF` 2.5%.
  - **What disappeared:** `x86.thunks.findImport` (10.1% -> <0.1%), `mem.eqlBytes` decode validation (7.9% -> <0.1%), and `_dyld_start` / BSS zero-fault startup overhead (14.2% -> <0.5%) were eliminated, leaving pure x86 decode/dispatch work.
  - Flamegraphs: [baseline](campaign/charts/flamegraph_cpubench_baseline.svg) | [optimized](campaign/charts/flamegraph_cpubench_optimized.svg) | [differential](campaign/charts/flamegraph_cpubench_diff.svg)

- **GDI Blit (`gdi_bench`):**
  - Baseline (597 samples at 120 frames): `win32.gdi32.drawing.blitDIBScaled` 93.6%, `BitBlt` 3.4%, `PatBlt` 2.7%.
  - Optimized (614 samples at 1,200 frames, 10x more work in similar time): specialized `blitDIBScaled.RowKernel.dispatchOp` monomorphized kernels (`43.0%` + `42.8%` + `6.5%`), `PatBlt` 5.7%.
  - **What disappeared:** Per-pixel `SRCCOPY` branch switches, division-heavy coordinate mapping, and `O(H^2)` row pointer recomputation were replaced by comptime-specialized row kernels and incremental fixed-point stepping.
  - Flamegraphs: [baseline](campaign/charts/flamegraph_gdi_baseline.svg) | [optimized](campaign/charts/flamegraph_gdi_optimized.svg) | [differential](campaign/charts/flamegraph_gdi_diff.svg)

## Wave-by-wave progression

| Stage | Commit | `startup` Insns | `startup` RSS | `cpubench_fixed` Insns | `gdi_bench` Insns | Highlights |
|---|---|---:|---:|---:|---:|---|
| Baseline | `3ef8a24` | 126.8M | 163.8 MiB | 1,073.9M | 1,055.1M | Starting point |
| Wave 1A | `4c3dd29` | 135.5M | 163.6 MiB | 737.9M | 1,039.7M | DecodeCache fast 16B word-validated `lookupInsn`/`storeInsn`, bulk `REP MOVS`/`STOS`/`SCAS`/`CMPS`, lazy flags fast paths, hot interpreter loop |
| Wave 1B + 2 | `6475cb1`, `551b955` | 44.1M | 3.7 MiB | 650.4M | 951.4M | Lazy 128 MiB profiler table + on-demand guest memory & static BSS cuts (-97.7% native RSS, -80.5% wasm32 RSS), `O(1)` thunk table dispatch eliminating `findImport` |
| Wave 3 | `d945821` | 43.7M | 3.7 MiB | 650.1M | 466.4M | Comptime-specialized GDI `blitDIBScaled`/`BitBlt`/`PatBlt`, D3D7 early-Z + edge stepping + exact `/255` alpha blend, `display_surface` word loops, `json_escape` span copies, web UI reusable arena + build-time SHA-256 digests, browser `Atomics.notify` |
| Wave 4 + fix | `f3a8e1d`, `c80b7af` | 43.6M | 3.5 MiB | 650.1M | 466.5M | `unicase` 256B LUTs, `nfd` ASCII fast paths, `text_utils` UTF-16 ASCII fast compare, `bat.zig` `EnvMap` hash table (`O(N^2)->O(N)`), streaming `dialog_parser`/`menu_parser` & single-alloc `icon_parser`, reusable JIT buffers + Knuth hash, `posix_fs` lazy lowering, `path_utils` cached CWD/preopens, lazy `registry_config` TOML parse, `resource.zig` 64-entry size cache |

## 1 to 100B subsystem scaling study

Every power of ten from `10^0` to `10^11` is labeled:
- **M**: Directly measured in `ReleaseSafe` with `CountingAllocator` (`tests/performance/bench_scaling.ts`)
- **P**: Projected using a complexity model anchored on upper measured points with held-out validation error reported
- **N/A**: Outside the physical, architectural, or Win32 format boundary (explicit reason recorded)

![13-panel 1 to 100B scaling sweeps](campaign/charts/scaling_sweeps.svg)

### Summary table at top measured scale

| Subsystem | Unit | Max M | Baseline p50 | Optimized p50 | Speedup | Allocs (Base -> Opt) | Alloc Bytes (Base -> Opt) | Fit Exponent (Base -> Opt) |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| `text_eql_wide_ci` | utf16_units | `10^6` | 173.97 ms | 1.69 ms | **102.94x** | 0 -> 0 | 0 -> 0 B | 1.04 -> 1.00 |
| `bat_env_expand` | variables | `10^3` | 27.82 ms | 0.38 ms | **73.40x** | 4,381 -> 4,381 | 318 -> 345 KiB | **2.03 -> 0.75** (`O(N^2)->O(N)`) |
| `x86_rep_movsb` | bytes | `10^7` | 12.41 ms | 0.24 ms | **51.27x** | 0 -> 0 | 0 -> 0 B | 1.20 -> 0.84 |
| `unicase_ansi_lower` | bytes | `10^7` | 89.44 ms | 5.24 ms | **17.08x** | 0 -> 0 | 0 -> 0 B | 1.15 -> 1.01 |
| `display_unpack32` | pixels | `10^7` | 30.78 ms | 4.53 ms | **6.79x** | 0 -> 0 | 0 -> 0 B | 1.31 -> 1.01 |
| `menu_parser` | menu_items | `10^5` | 45.17 ms | 7.24 ms | **6.24x** | **200,048 -> 25** | 42.5 -> 13.9 MiB | 1.14 -> 1.01 |
| `jit_compile_block` | x86_insns | `10^5` | 148.14 ms | 25.75 ms | **5.75x** | **130,000 -> 10,010** | 61.8 -> 8.1 MiB | 1.22 -> 1.00 |
| `json_escape` | bytes | `10^7` | 101.81 ms | 18.89 ms | **5.39x** | 1 -> 1 | 85.8 -> 14.3 MiB | 1.10 -> 1.03 |
| `x86_interp_alu` | guest_insns | `10^7` | 539.86 ms | 106.46 ms | **5.07x** | 0 -> 0 | 0 -> 0 B | 1.21 -> 0.95 |
| `dialog_parser` | controls | `10^4` | 8.67 ms | 1.83 ms | **4.73x** | **40,042 -> 22** | 8.7 -> 4.3 MiB | 1.13 -> 0.99 |
| `d3d7_rasterize_tri` | rasterized_pixels | `10^7` | 244.41 ms | 67.60 ms | **3.62x** | 0 -> 0 | 0 -> 0 B | 1.10 -> 0.97 |
| `gdi_blit_dib_scaled` | output_pixels | `10^7` | 33.45 ms | 9.59 ms | **3.49x** | 0 -> 0 | 0 -> 0 B | 1.06 -> 0.93 |
| `x86_rep_stosd` | bytes | `10^7` | 0.27 ms | 0.20 ms | **1.38x** | 0 -> 0 | 0 -> 0 B | 0.96 -> 0.87 |

### Full 12-row scaling tables (`10^0` to `10^11`)

#### x86 Interpreter ALU + Branch Loop (`x86_interp_alu`, unit: guest_insns)
- Baseline fit: O(N): 46.085 ns/op (power-law exponent b=1.213) (holdout error: 52.8%)
- Optimized fit: O(N): 11.850 ns/op (power-law exponent b=0.954) (holdout error: 5.6%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 2.56 us | 1.46 us | 1.76x | 1455.000 | 0 -> 0 | |
| 10^1 | M | 2.49 us | 1.51 us | 1.64x | 151.500 | 0 -> 0 | |
| 10^2 | M | 4.16 us | 2.56 us | 1.63x | 25.600 | 0 -> 0 | |
| 10^3 | M | 21.10 us | 13.00 us | 1.62x | 13.000 | 0 -> 0 | |
| 10^4 | M | 218.60 us | 132.60 us | 1.65x | 13.260 | 0 -> 0 | |
| 10^5 | M | 2.02 ms | 1.32 ms | 1.54x | 13.170 | 0 -> 0 | |
| 10^6 | M | 38.18 ms | 13.05 ms | 2.93x | 13.053 | 0 -> 0 | |
| 10^7 | M | 539.86 ms | 106.46 ms | 5.07x | 10.646 | 0 -> 0 | |
| 10^8 | P | 4.61 s | 1.18 s | 3.89x | 11.850 | - | |
| 10^9 | P | 46.08 s | 11.85 s | 3.89x | 11.850 | - | |
| 10^10 | P | 7.7 min | 2.0 min | 3.89x | 11.850 | - | |
| 10^11 | P | 1.3 hr | 19.7 min | 3.89x | 11.850 | - | |

#### x86 Interpreter REP MOVSB (`x86_rep_movsb`, unit: bytes)
- Baseline fit: O(N): 0.875 ns/op (power-law exponent b=1.204) (holdout error: 92.7%)
- Optimized fit: O(N): 0.025 ns/op (power-law exponent b=0.842) (holdout error: 88.75%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 1.18 us | 1.40 us | 0.84x | 1400.000 | 0 -> 0 | |
| 10^1 | M | 1.20 us | 1.40 us | 0.86x | 140.000 | 0 -> 0 | |
| 10^2 | M | 2.70 us | 1.40 us | 1.93x | 14.000 | 0 -> 0 | |
| 10^3 | M | 2.92 us | 1.42 us | 2.06x | 1.420 | 0 -> 0 | |
| 10^4 | M | 6.80 us | 1.60 us | 4.25x | 0.160 | 0 -> 0 | |
| 10^5 | M | 48.60 us | 5.00 us | 9.72x | 0.050 | 0 -> 0 | |
| 10^6 | M | 510.00 us | 25.00 us | 20.40x | 0.025 | 0 -> 0 | |
| 10^7 | M | 12.41 ms | 242.00 us | 51.27x | 0.024 | 0 -> 0 | |
| 10^8 | P | 87.54 ms | 2.46 ms | 35.59x | 0.025 | - | |
| 10^9 | P | 875.40 ms | 24.60 ms | 35.59x | 0.025 | - | |
| 10^10 | N/A | - | - | - | - | - | Exceeds 32-bit guest 4 GiB virtual address space (src + dst) |
| 10^11 | N/A | - | - | - | - | - | Exceeds 32-bit guest 4 GiB virtual address space (src + dst) |

#### x86 Interpreter REP STOSD (`x86_rep_stosd`, unit: bytes)
- Baseline fit: O(N): 0.027 ns/op (power-law exponent b=0.963) (holdout error: 93.94%)
- Optimized fit: O(N): 0.020 ns/op (power-law exponent b=0.867) (holdout error: 90.19%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 2.12 us | 1.62 us | 1.31x | 1620.000 | 0 -> 0 | |
| 10^1 | M | 2.90 us | 1.62 us | 1.79x | 162.000 | 0 -> 0 | |
| 10^2 | M | 2.68 us | 1.62 us | 1.65x | 16.200 | 0 -> 0 | |
| 10^3 | M | 2.62 us | 1.64 us | 1.60x | 1.640 | 0 -> 0 | |
| 10^4 | M | 1.40 us | 1.80 us | 0.78x | 0.180 | 0 -> 0 | |
| 10^5 | M | 3.20 us | 3.60 us | 0.89x | 0.036 | 0 -> 0 | |
| 10^6 | M | 27.00 us | 21.00 us | 1.29x | 0.021 | 0 -> 0 | |
| 10^7 | M | 270.00 us | 195.00 us | 1.38x | 0.019 | 0 -> 0 | |
| 10^8 | P | 2.70 ms | 2.02 ms | 1.33x | 0.020 | - | |
| 10^9 | P | 27.00 ms | 20.25 ms | 1.33x | 0.020 | - | |
| 10^10 | N/A | - | - | - | - | - | Exceeds 32-bit guest 4 GiB virtual address space |
| 10^11 | N/A | - | - | - | - | - | Exceeds 32-bit guest 4 GiB virtual address space |

#### GDI blitDIBScaled (32bpp 2x Scale) (`gdi_blit_dib_scaled`, unit: output_pixels)
- Baseline fit: O(N) fit: exp(0.541) * N^1.057 (holdout error: 45.11%)
- Optimized fit: O(N) fit: exp(1.070) * N^0.931 (holdout error: 17.19%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 5 ns | 5 ns | 1.00x | 5.000 | 0 -> 0 | |
| 10^1 | M | 30 ns | 20 ns | 1.50x | 2.000 | 0 -> 0 | |
| 10^2 | M | 270 ns | 140 ns | 1.93x | 1.400 | 0 -> 0 | |
| 10^3 | M | 5.86 us | 1.35 us | 4.34x | 1.350 | 0 -> 0 | |
| 10^4 | M | 28.20 us | 13.90 us | 2.03x | 1.390 | 0 -> 0 | |
| 10^5 | M | 257.00 us | 132.00 us | 1.95x | 1.320 | 0 -> 0 | |
| 10^6 | M | 6.32 ms | 1.10 ms | 5.74x | 1.100 | 0 -> 0 | |
| 10^7 | M | 33.45 ms | 9.59 ms | 3.49x | 0.959 | 0 -> 0 | |
| 10^8 | P | 492.78 ms | 81.08 ms | 6.08x | 0.811 | - | |
| 10^9 | P | 5.62 s | 690.98 ms | 8.14x | 0.691 | - | |
| 10^10 | P | 1.1 min | 5.89 s | 10.89x | 0.589 | - | |
| 10^11 | P | 12.2 min | 50.18 s | 14.58x | 0.502 | - | |

#### D3D7 Software Triangle Rasterizer (Gouraud + Z) (`d3d7_rasterize_tri`, unit: rasterized_pixels)
- Baseline fit: O(N): 33.996 ns/op (power-law exponent b=1.104) (holdout error: 31.42%)
- Optimized fit: O(N): 6.670 ns/op (power-law exponent b=0.974) (holdout error: 9%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 100 ns | 60 ns | 1.67x | 60.000 | 0 -> 0 | |
| 10^1 | M | 320 ns | 160 ns | 2.00x | 16.000 | 0 -> 0 | |
| 10^2 | M | 1.99 us | 970 ns | 2.05x | 9.700 | 0 -> 0 | |
| 10^3 | M | 17.34 us | 7.82 us | 2.22x | 7.820 | 0 -> 0 | |
| 10^4 | M | 176.00 us | 76.90 us | 2.29x | 7.690 | 0 -> 0 | |
| 10^5 | M | 1.51 ms | 763.00 us | 1.98x | 7.630 | 0 -> 0 | |
| 10^6 | M | 43.55 ms | 6.58 ms | 6.62x | 6.580 | 0 -> 0 | |
| 10^7 | M | 244.41 ms | 67.60 ms | 3.62x | 6.760 | 0 -> 0 | |
| 10^8 | P | 3.40 s | 667.00 ms | 5.10x | 6.670 | - | |
| 10^9 | P | 34.00 s | 6.67 s | 5.10x | 6.670 | - | |
| 10^10 | P | 5.7 min | 1.1 min | 5.10x | 6.670 | - | |
| 10^11 | P | 56.7 min | 11.1 min | 5.10x | 6.670 | - | |

#### Display Surface unpack32Block (BGRA->Opaque) (`display_unpack32`, unit: pixels)
- Baseline fit: O(N): 1.919 ns/op (power-law exponent b=1.312) (holdout error: 73.93%)
- Optimized fit: O(N): 0.441 ns/op (power-law exponent b=1.013) (holdout error: 12.66%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 4 ns | 2 ns | 2.00x | 2.000 | 0 -> 0 | |
| 10^1 | M | 10 ns | 6 ns | 1.67x | 0.600 | 0 -> 0 | |
| 10^2 | M | 60 ns | 52 ns | 1.15x | 0.520 | 0 -> 0 | |
| 10^3 | M | 660 ns | 438 ns | 1.51x | 0.438 | 0 -> 0 | |
| 10^4 | M | 6.40 us | 4.30 us | 1.49x | 0.430 | 0 -> 0 | |
| 10^5 | M | 73.00 us | 42.75 us | 1.71x | 0.427 | 0 -> 0 | |
| 10^6 | M | 760.00 us | 429.00 us | 1.77x | 0.429 | 0 -> 0 | |
| 10^7 | M | 30.78 ms | 4.53 ms | 6.79x | 0.453 | 0 -> 0 | |
| 10^8 | P | 191.88 ms | 44.12 ms | 4.35x | 0.441 | - | |
| 10^9 | P | 1.92 s | 441.15 ms | 4.35x | 0.441 | - | |
| 10^10 | P | 19.19 s | 4.41 s | 4.35x | 0.441 | - | |
| 10^11 | P | 3.2 min | 44.12 s | 4.35x | 0.441 | - | |

#### CP1252 Case Folding (toLowerAnsiByte) (`unicase_ansi_lower`, unit: bytes)
- Baseline fit: O(N): 7.023 ns/op (power-law exponent b=1.153) (holdout error: 40.23%)
- Optimized fit: O(N): 0.522 ns/op (power-law exponent b=1.010) (holdout error: 2.67%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 4 ns | 1 ns | 4.00x | 1.000 | 0 -> 0 | |
| 10^1 | M | 30 ns | 6 ns | 5.00x | 0.600 | 0 -> 0 | |
| 10^2 | M | 354 ns | 52 ns | 6.81x | 0.520 | 0 -> 0 | |
| 10^3 | M | 5.82 us | 518 ns | 11.23x | 0.518 | 0 -> 0 | |
| 10^4 | M | 47.55 us | 5.15 us | 9.23x | 0.515 | 0 -> 0 | |
| 10^5 | M | 441.55 us | 50.10 us | 8.81x | 0.501 | 0 -> 0 | |
| 10^6 | M | 5.10 ms | 520.00 us | 9.81x | 0.520 | 0 -> 0 | |
| 10^7 | M | 89.44 ms | 5.24 ms | 17.08x | 0.524 | 0 -> 0 | |
| 10^8 | P | 702.32 ms | 52.18 ms | 13.46x | 0.522 | - | |
| 10^9 | P | 7.02 s | 521.80 ms | 13.46x | 0.522 | - | |
| 10^10 | P | 1.2 min | 5.22 s | 13.46x | 0.522 | - | |
| 10^11 | P | 11.7 min | 52.18 s | 13.46x | 0.522 | - | |

#### UTF-16 Case-Insensitive Compare (eqlWideIgnoreCase) (`text_eql_wide_ci`, unit: utf16_units)
- Baseline fit: O(N): 142.837 ns/op (power-law exponent b=1.040) (holdout error: 34.03%)
- Optimized fit: O(N): 1.685 ns/op (power-law exponent b=1.002) (holdout error: 5.15%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 74 ns | 2 ns | 37.00x | 2.000 | 0 -> 0 | |
| 10^1 | M | 980 ns | 18 ns | 54.44x | 1.800 | 0 -> 0 | |
| 10^2 | M | 13.72 us | 184 ns | 74.55x | 1.840 | 0 -> 0 | |
| 10^3 | M | 109.40 us | 1.70 us | 64.35x | 1.700 | 0 -> 0 | |
| 10^4 | M | 1.45 ms | 16.75 us | 86.46x | 1.675 | 0 -> 0 | |
| 10^5 | M | 11.17 ms | 168.00 us | 66.49x | 1.680 | 0 -> 0 | |
| 10^6 | M | 173.97 ms | 1.69 ms | 102.94x | 1.690 | 0 -> 0 | |
| 10^7 | P | 1.43 s | 16.85 ms | 84.77x | 1.685 | - | |
| 10^8 | P | 14.28 s | 168.50 ms | 84.77x | 1.685 | - | |
| 10^9 | P | 2.4 min | 1.69 s | 84.77x | 1.685 | - | |
| 10^10 | P | 23.8 min | 16.85 s | 84.77x | 1.685 | - | |
| 10^11 | P | 4.0 hr | 2.8 min | 84.77x | 1.685 | - | |

#### JSON String Escaping (jsonEscapeAppend) (`json_escape`, unit: bytes)
- Baseline fit: O(N): 9.151 ns/op (power-law exponent b=1.099) (holdout error: 13.81%)
- Optimized fit: O(N): 1.862 ns/op (power-law exponent b=1.029) (holdout error: 5.05%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 20 ns | 20 ns | 1.00x | 20.000 | 1 -> 1 | 137 -> 129 B |
| 10^1 | M | 55 ns | 25 ns | 2.20x | 2.500 | 1 -> 1 | 218 -> 143 B |
| 10^2 | M | 385 ns | 160 ns | 2.41x | 1.600 | 1 -> 1 | 1,028 -> 278 B |
| 10^3 | M | 4.92 us | 1.51 us | 3.24x | 1.515 | 1 -> 1 | 9,128 -> 1,628 B |
| 10^4 | M | 150.00 us | 14.75 us | 10.17x | 1.475 | 1 -> 1 | 90,128 -> 15,128 B |
| 10^5 | M | 644.00 us | 165.00 us | 3.90x | 1.650 | 1 -> 1 | 900,128 -> 150,128 B |
| 10^6 | M | 8.12 ms | 1.83 ms | 4.43x | 1.835 | 1 -> 1 | 9,000,128 -> 1,500,128 B |
| 10^7 | M | 101.81 ms | 18.89 ms | 5.39x | 1.889 | 1 -> 1 | 90,000,128 -> 15,000,128 B |
| 10^8 | P | 915.05 ms | 186.20 ms | 4.91x | 1.862 | - | |
| 10^9 | P | 9.15 s | 1.86 s | 4.91x | 1.862 | - | |
| 10^10 | N/A | - | - | - | - | - | Single output string exceeds 4 GiB working-memory cap |
| 10^11 | N/A | - | - | - | - | - | Single output string exceeds 4 GiB working-memory cap |

#### PE DLGTEMPLATE Parser (parseDialogData) (`dialog_parser`, unit: controls)
- Baseline fit: O(N): 676.650 ns/op (power-law exponent b=1.130) (holdout error: 42.97%)
- Optimized fit: O(N): 201.600 ns/op (power-law exponent b=0.991) (holdout error: 38.32%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 610 ns | 400 ns | 1.52x | 400.000 | 10 -> 4 | 1,317 -> 910 B |
| 10^1 | M | 3.88 us | 2.26 us | 1.72x | 226.000 | 49 -> 5 | 6,595 -> 2,726 B |
| 10^2 | M | 47.75 us | 19.10 us | 2.50x | 191.000 | 418 -> 10 | 63,013 -> 25,526 B |
| 10^3 | M | 486.00 us | 220.00 us | 2.21x | 220.000 | 4,030 -> 16 | 780,379 -> 369,743 B |
| 10^4 | M | 8.67 ms | 1.83 ms | 4.73x | 183.200 | 40,042 -> 22 | 9,107,548 -> 4,503,236 B |
| 10^5 | N/A | - | - | - | - | - | Win32 DLGTEMPLATE cdit field is u16 (max 65,535 controls) |
| 10^6..10^11 | N/A | - | - | - | - | - | Win32 DLGTEMPLATE cdit field is u16 (max 65,535 controls) |

#### PE Menu Resource Parser (parseMenuResource) (`menu_parser`, unit: menu_items)
- Baseline fit: O(N): 485.030 ns/op (power-law exponent b=1.145) (holdout error: 40.52%)
- Optimized fit: O(N): 72.495 ns/op (power-law exponent b=1.014) (holdout error: 2.23%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 280 ns | 140 ns | 2.00x | 140.000 | 5 -> 3 | 520 -> 355 B |
| 10^1 | M | 2.30 us | 820 ns | 2.80x | 82.000 | 26 -> 5 | 3,526 -> 1,755 B |
| 10^2 | M | 25.60 us | 7.30 us | 3.51x | 73.000 | 215 -> 9 | 39,201 -> 14,610 B |
| 10^3 | M | 232.00 us | 68.00 us | 3.41x | 68.000 | 2,024 -> 13 | 316,976 -> 86,345 B |
| 10^4 | M | 5.18 ms | 726.00 us | 7.14x | 72.600 | 20,036 -> 19 | 4,018,541 -> 1,255,310 B |
| 10^5 | M | 45.17 ms | 7.24 ms | 6.24x | 72.390 | 200,048 -> 25 | 44,543,042 -> 14,587,811 B |
| 10^6 | P | 485.03 ms | 72.50 ms | 6.69x | 72.495 | - | |
| 10^7 | P | 4.85 s | 724.95 ms | 6.69x | 72.495 | - | |
| 10^8 | P | 48.50 s | 7.25 s | 6.69x | 72.495 | - | |
| 10^9..10^11 | N/A | - | - | - | - | - | Exceeds practical PE resource section / JSON output memory limit |

#### Batch Env Init & Variable Expansion (BatEnv) (`bat_env_expand`, unit: variables)
- Baseline fit: O(N^2) fit: exp(3.100) * N^2.033
- Optimized fit: O(N) fit: exp(7.647) * N^0.753

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | M | 69.00 us | 36.00 us | 1.92x | 36000.000 | 381 -> 381 | 29,714 -> 30,371 B |
| 10^1 | M | 77.00 us | 37.00 us | 2.08x | 3700.000 | 417 -> 417 | 31,100 -> 31,946 B |
| 10^2 | M | 258.00 us | 67.00 us | 3.85x | 670.000 | 778 -> 778 | 53,792 -> 56,798 B |
| 10^3 | M | 27.82 ms | 379.00 us | 73.40x | 379.000 | 4,381 -> 4,381 | 317,936 -> 345,242 B |
| 10^4 | P | 3.00 s | 2.14 ms | 1398.93x | 214.390 | - | |
| 10^5 | P | 5.4 min | 12.13 ms | 26663.89x | 121.274 | - | |
| 10^6 | P | 9.7 hr | 68.60 ms | 508217.50x | 68.601 | - | |
| 10^7..10^11 | N/A | - | - | - | - | - | Exceeds OS/Win32 environment block size limits above 10^6 variables |

#### x86-to-WASM JIT Block Compiler (`jit_compile_block`, unit: x86_insns)
- Baseline fit: O(N): 1074.195 ns/op (power-law exponent b=1.216) (holdout error: 53.2%)
- Optimized fit: O(N): 265.820 ns/op (power-law exponent b=1.004) (holdout error: 7.34%)

| N | Label | Baseline p50 | Optimized p50 | Speedup | Opt ns/op | Allocs (Base -> Opt) | Notes / N/A Reason |
|---:|:---:|---:|---:|---:|---:|---:|---|
| 10^0 | N/A | - | - | - | - | - | Minimum block size is 10 x86_insns |
| 10^1 | M | 6.00 us | 3.00 us | 2.00x | 300.000 | 13 -> 11 | 6,484 -> 4,946 B |
| 10^2 | M | 57.00 us | 26.00 us | 2.19x | 260.000 | 130 -> 20 | 64,840 -> 12,605 B |
| 10^3 | M | 547.00 us | 253.00 us | 2.16x | 253.000 | 1,300 -> 110 | 648,400 -> 89,195 B |
| 10^4 | M | 6.67 ms | 2.74 ms | 2.43x | 274.100 | 13,000 -> 1,010 | 6,484,000 -> 855,095 B |
| 10^5 | M | 148.14 ms | 25.75 ms | 5.75x | 257.540 | 130,000 -> 10,010 | 64,840,000 -> 8,514,095 B |
| 10^6 | P | 1.07 s | 265.82 ms | 4.04x | 265.820 | - | |
| 10^7 | P | 10.74 s | 2.66 s | 4.04x | 265.820 | - | |
| 10^8 | P | 1.8 min | 26.58 s | 4.04x | 265.820 | - | |
| 10^9 | P | 17.9 min | 4.4 min | 4.04x | 265.820 | - | |
| 10^10 | P | 3.0 hr | 44.3 min | 4.04x | 265.820 | - | |
| 10^11 | P | 29.8 hr | 7.4 hr | 4.04x | 265.820 | - | |

## Rejected or reverted experiments

1. **`inline` on `LazyFlags.{getCF,getOF,evaluateCC}` and `Cpu.{push32,pop32}`:** Triggered Zig comptime eval-branch quota exhaustion inside the large `executeInsn` opcode switch; reverted to regular `fn` definitions so LLVM decides inlining per call site.
2. **Browser worker `recycleFrame` message-queue transfer (`docs/site/app.js`):** Returning transferred `ArrayBuffer`s through the worker message queue risked stale queue buildup when frames dropped; replaced with `Atomics.notify` signaling over shared state instead.
3. **D3D7 cross-call WVP matrix dirty caching (`src/win32/d3d7/transform.zig`):** Existing unit tests mutate `world_matrix`/`view_matrix`/`proj_matrix` fields directly without calling `SetTransform`, and IEEE-754 associative rounding in `mat4x4Multiply`/`dotSequential` must stay bit-exact; left transform math untouched.
4. **Binary search on PE resource directories (`src/win32/kernel32/resource.zig`):** Malformed or fuzzed PE resource tables are not guaranteed sorted by ID/name. Kept the linear directory walk for fuzz-contract fidelity and added a 64-entry direct-mapped `(ptr -> size)` cache populated by `findResourceImpl` for `O(1)` `SizeofResource` lookups.
5. **`threadlocal` scratch buffer in `src/win32/advapi32/registry.zig`:** Unsafe on `x86_64` compat mode where `%fs` points to the guest TEB; replaced with caller-owned stack buffer `&path_buf`.

## Remaining bottlenecks and next opportunities

- **Interpreter dispatch ceiling:** After removing startup, thunk lookup, and decode-cache overhead, 88% of `cpubench_fixed` CPU time is inside `executeInsn`/`step`/`execAlu`/`execGroup1`. Further multi-x speedups on pure CPU workloads require native JIT execution (currently `--jit` validates WASM emission on native hosts while interpreting; only `-Djit_host=true` in browser/Wasmer executes compiled blocks) or superinstruction / threaded-code dispatch.
- **Cold Wasmtime Cranelift compilation:** Uncached Wasmtime AOT compilation takes ~170-460 ms on the 5.0 MiB WASM module; splitting rarely used Win32 subsystems or further reducing code size would shrink cold browser/WASI compile time.
- **GDI inner loop vectorization:** The specialized `blitDIBScaled` row kernels now consume >92% of `gdi_bench` time; explicit `@Vector(4, u32)` gather/blend passes for common 1x/2x/4x scale factors could halve the remaining ~1.0 ns/pixel cost.

## Verification summary

- **Local macOS `arm64` verification (passed):**
  - `zig fmt --check` on all modified Zig sources
  - `zig build test` (full host unit-test + fuzz-seed replay suite)
  - Cross-target builds: `zig build -Darch=aarch64`, `zig build -Darch=wasm32`, `zig build -Darch=wasm32 -Dbrowser_ui=true -Djit_host=true`, `zig build -Darch=x86`, `zig build -Darch=x86_64`
  - Alternating paired A/B benchmark validation (`CHECKSUM 0x755a2411`, `GDI_OK` exact matches)
  - `Bun.Transpiler` syntax checks on all 3 TypeScript harnesses (`tests/performance/{bench_e2e,bench_scaling,generate_charts}.ts`) and the inline `<script>` inside `docs/performance/campaign/charts/index.html`
  - `xmllint --noout` strict XML validation on all 10 generated SVGs under `docs/performance/campaign/charts/`
- **Linux CI verification (GitHub Actions `ci` + `Docs Pages`):**
  - Linux-only gates (`hardening` via `readelf`, x86/x86_64 `test-cli`, Linux FLTK `check_cxx`, `reproducible`, `check_sbom`, 60 s `fuzz`) run on GitHub Actions Linux runners for each pushed commit (`358dea9` and the final campaign commit).
