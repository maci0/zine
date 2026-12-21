# ASCII filename folding

`foldKeyUtf8` now uses ASCII lowercase directly for ASCII input. It retains the existing Unicode normalization and CP1252 handling for other inputs. The regression test compares all 128 ASCII values against the Unicode folding iterator and checks truncation. A generated PE also loaded its DLL when the PATH directory used different casing.

The comparison uses the original baseline `049c046`, the accepted duplicate-scan change `3dbc4a2`, and the ASCII folding candidate. All are static safe-mode x86 builds with Zig 0.17.1 on the same Ryzen 9 9950X and Linux 7.3.10 host as the [previous cycle](loader-startup.md). Hyperfine 2.0.0 ran each build through warm filesystem caches with the host PATH.

| Workload | Runs per build | Original median | Accepted median | ASCII median | Reduction from accepted | Elapsed SD accepted → ASCII |
|---|---:|---:|---:|---:|---:|---:|
| Single-import PE startup | 20 | 20.59 ms | 16.95 ms | 6.39 ms | 62.3% | 0.72 → 0.42 ms |
| MSVC 6 one-line compile | 12 | 225.18 ms | 175.04 ms | 65.11 ms | 62.8% | 3.13 → 2.70 ms |

Median retired instructions fell from 361.26 to 68.69 million for startup and from 3,994.96 to 638.46 million for MSVC. Median peak RSS stayed within 1 MiB in both comparisons. The PE still issued 218 `getdents64` calls, and the compiler's generated `.text` matched byte for byte. See the [startup counters and timings](ascii-folding/ascii.json) and [MSVC counters and timings](ascii-folding/ascii-msvc-all.json).

The [PATH sweep](ascii-folding/startup.json) and [SVG chart](ascii-folding/startup.svg) use 16 alternating pairs per size. Empty directories provided little opportunity for filename folding. At 1,000 entries the medians were 326.47 ms and 324.75 ms. This change reduces per-name CPU cost and keeps search order, directory I/O, and asymptotic complexity. The sweep measures 1 through 1,000 directories and marks larger sizes unavailable under the fixture limit.

The [directory contents sweep](ascii-folding/directory-files.json) and [SVG chart](ascii-folding/directory-files.svg) keep one directory on PATH and vary the number of ASCII filenames it contains. With 1,000 filenames, median startup fell from 3.48 to 2.89 ms (17.0%). Both sweeps include startup and process launch. Add `--directory-files` to the measurement command to reproduce the contents sweep.

```sh
python3 tests/performance/loader-startup.py measure /path/to/accepted/zine.x86 /path/to/ascii/zine.x86 .scratch/ascii-fold
python3 tests/performance/loader-startup.py plot docs/performance/ascii-folding/startup.json
```

For the MSVC workload, run each binary with `--quiet --no-gui -- /path/to/CL.EXE /nologo /c /O2 t.c` against `int f(int x) { return x*3; }`. Compare the resulting object code with `objcopy -O binary -j .text` and `cmp`.

## Rejected experiments

- Comparing the decode cache's full 16-byte input as a fixed-width integer raised median guest-loop time from 805.87 to 918.37 ms on native x86 and from 1,112.28 to 1,382.32 ms under Wasmtime 51.0.2. Both comparisons used ten alternating pairs. The workload ran 20 million iterations of an integer multiply, add, decrement, and conditional jump and checked the final accumulator. [Native samples](ascii-folding/decode-native.json) and [Wasmtime samples](ascii-folding/decode-wasi.json).
- Consolidating buffered guest-read bounds checks gave no consistent speedup. The same loop went from 824.00 to 846.87 ms on native x86 and from 1,113.00 to 1,091.17 ms in Wasmtime. [Native samples](ascii-folding/decode-bounds-native.json) and [Wasmtime samples](ascii-folding/decode-bounds-wasi.json).
- Using the existing address filter to skip duplicate import-registration searches changed total retired instructions by less than 0.3% for synthetic PEs with up to 389 kernel32 imports. At 389 imports, it saved about 101,000 of 243 million instructions. At smaller sizes it increased total instructions.

All 23 local gate steps passed, including 982 unit tests, 30 shipped-mode tests, the reproducibility check, and fuzzing. Both native architectures passed all five MSVC CLI integration cases. The x86 interpreter compiled the MSVC sample to identical machine code, and the wasm32 build executed the checked loop under Wasmtime.
