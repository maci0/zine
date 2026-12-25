# Linux DLL search

The Linux loader now rescans only when the case-insensitive parent lookup returns a directory with a different spelling. For a synthetic PE that imports only `ExitProcess`, a startup trace counted 218 `getdents64` calls, down from 308.

The baseline is commit `7f86d956aac1b6452f8d5ab8f6c8b7b300b11012`; the candidate changes the fallback in `src/loader/registry.zig`. Both are static x86 Linux builds in safe mode with Zig 0.17.1, run on a Ryzen 9 9950X with Linux 7.3.10-1-cachyos. Hyperfine 2.0.0 ran the native guests in separate processes, with warm filesystem caches and the host PATH. Timings include process startup. The MSVC workload compiled `int f(int a){ return a*3; }` with the local VC98 compiler and `/nologo /c /O2`; the generated `.text` sections were compared byte for byte.

| Workload | Runs per build | Baseline median | Candidate median | Change | Elapsed SD before → after |
|---|---:|---:|---:|---:|---:|
| Single import | 20 | 20.39 ms | 15.71 ms | −23.0% | 0.39 → 0.23 ms |
| MSVC compile | 12 | 224.88 ms | 175.52 ms | −21.9% | 4.79 → 2.81 ms |

Median retired instructions in Hyperfine fell from 477.34 to 361.57 million for the single import and from 5,316.68 to 3,982.43 million for the compile. Median peak RSS fell from 22.28 to 21.03 MiB and from 134.84 to 133.99 MiB respectively. `perf record` could not sample because event access was denied, and `bpftrace` reported a missing capability. The syscall counts come from a separate `strace -c` run.

The synthetic PATH sweep took 16 alternating samples per build at each measured size, after two warmup pairs. The data: [raw sweep](startup.json), [SVG chart](startup.svg), [single-import samples](comparison.json), and [MSVC samples](msvc.json). Short paths showed no consistent timing benefit. The change avoids repeated work within each search but does not change the scaling: at 1,000 sibling directories, parent directory scans and search-path registration still grow with the number of entries. Ten thousand through 100 billion entries are marked unavailable because the fixture caps the sweep at 1,000 directories. There are no projections.

The measured reduction comes from removing directory reads and filename comparisons; see the [baseline strace counts](loader-before-strace.txt) and [candidate strace counts](loader-after-strace.txt). The sweep covers short and long search lists, but not concurrent directory modification or cold storage.

The read-only audit also identified native import deduplication, interpreter decode work, the WASM heap fill on startup, repeated reads of modified web assets, and blocking WebSocket broadcasts. Each remains a candidate that needs its own workload and measurements.

To generate the sweep and chart from two existing x86 binaries, run this from the repository root with Bun and MinGW i686 GCC on PATH:

```sh
bun tests/performance/loader-startup.ts measure /path/to/baseline/zine.x86 /path/to/candidate/zine.x86 .scratch/loader-startup
```

To regenerate the SVG from the saved samples without running the benchmark:

```sh
bun tests/performance/loader-startup.ts plot docs/performance/startup.json
```

All 23 steps of `bash tests/check.sh` passed with Ubuntu's `dash` as `/bin/sh` in the isolated gate environment. The gate compiled the other supported targets and ran both native CLI suites. The candidate also passed a generated PE smoke test that loaded a DLL through a differently cased directory name, and Wasmtime 51.0.2 ran the single-import fixture with the wasm32 build. The timed comparisons above cover native x86 only.
