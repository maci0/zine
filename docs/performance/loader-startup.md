# Linux DLL search

The Linux loader skips a second module scan when its case-insensitive parent lookup returns the exact directory it already scanned. It still attempts the fallback when the spelling differs. A startup trace for a synthetic PE importing only `ExitProcess` recorded 308 → 218 `getdents64` calls.

Baseline commit `049c04634c9300d185ad1c7bc61ffb8d86f4aeee`. The candidate changes the fallback in `src/loader/registry.zig`. Both measurements use static x86 Linux builds in safe mode with Zig 0.17.1 on a Ryzen 9 9950X, Linux 7.3.10-1-cachyos. Hyperfine 2.0.0 ran the native guests in separate processes with warm filesystem caches under the host PATH. Timings include process startup. The MSVC workload used the local VC98 compiler and compiled `int f(int a){ return a*3; }` with `/nologo /c /O2`. The benchmark compared the generated `.text` sections byte for byte.

| Workload | Runs per build | Baseline median | Candidate median | Change | Elapsed SD before → after |
|---|---:|---:|---:|---:|---:|
| Single import | 20 | 20.39 ms | 15.71 ms | −23.0% | 0.39 → 0.23 ms |
| MSVC compile | 12 | 224.88 ms | 175.52 ms | −21.9% | 4.79 → 2.81 ms |

Median retired instructions in Hyperfine were 477.34 → 361.57 million for the single import and 5,316.68 → 3,982.43 million for the compile. Peak RSS medians were 22.28 → 21.03 MiB and 134.84 → 133.99 MiB respectively. Sampling with `perf record` failed because event access was denied. `bpftrace` reported a missing capability. The syscall observations came from a separate `strace -c` run.

The synthetic PATH sweep used 16 alternating samples per build at each measured size, after two warmup pairs. See the [raw sweep](startup.json), [SVG chart](startup.svg), [single-import samples](comparison.json), and [MSVC samples](msvc.json). Short paths showed no consistent timing benefit. At 1,000 sibling directories, parent directory scans and search-path registration still grow with the number of entries. The change avoids repeated work within each search, leaving that scaling behavior intact. Ten thousand through 100 billion entries are marked unavailable because the fixture caps the sweep at 1,000 directories. No projections are included.

The measured reduction comes from removing directory reads and filename comparisons. The instrumentation runs are available as [baseline strace counts](loader-before-strace.txt) and [candidate strace counts](loader-after-strace.txt). The sweep brackets short and long search lists but does not exercise concurrent directory modification or cold storage.

The read-only audit also identified native import deduplication, interpreter decode work, the WASM heap fill on startup, repeated reads of modified web assets, and blocking WebSocket broadcasts. These remain candidates for separate workloads and measurements.

To generate the sweep and chart from two existing x86 binaries, run from the repository root with Python 3 and MinGW i686 GCC on PATH.

```sh
python3 tests/performance/loader-startup.py measure /path/to/baseline/zine.x86 /path/to/candidate/zine.x86 .scratch/loader-startup
```

To regenerate the SVG from the saved samples without running the benchmark, use

```sh
python3 tests/performance/loader-startup.py plot docs/performance/startup.json
```

All 23 steps of `bash tests/check.sh` passed using Ubuntu's `dash` as `/bin/sh` in the isolated gate environment. The candidate also passed a generated PE smoke test that loaded a DLL through a differently cased directory name. Wasmtime 51.0.2 ran the single-import fixture with the wasm32 build. The timed comparisons above cover native x86. The gate compiled the other supported targets and ran both native CLI suites.
