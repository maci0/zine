# Subsystem pass: CPU, idle power proxies and code size

**Baseline:** `c04d5cf` (0.17.1 plus the measuring scripts). **Result:** `affabd6`.
**Host:** 4-core x86_64 Linux VM, no RAPL and no hardware counters. CPU time and
voluntary context switches stand in for energy; no power was measured.
**Data:** [subsystems/](subsystems/).

## Measured

`bun tests/performance/ab.ts <baseline> <result> -- --no-gui <guest>`, sides
alternating, medians, machine otherwise idle.

| Guest | Metric | Before | After | Median paired ratio |
|---|---|---:|---:|---:|
| console hello, x86_64 (40 rounds) | CPU ms | 5.34 | 3.46 | 0.65 |
| console hello, x86 (40 rounds) | CPU ms | 9.70 | 5.33 | 0.55 |
| `GetMessage` idle 4 s, x86_64 (2 rounds) | context switches | 3602.5 | 250 | 0.07 |
| | CPU ms | 81.3 | 19.1 | 0.24 |
| the same with a 100 ms timer | context switches | 3974.5 | 323 | 0.08 |
| | CPU ms | 99.7 | 21.3 | 0.21 |
| `MsgWaitForMultipleObjects` idle 4 s | context switches | 397 | 3 | 0.01 |
| | CPU ms | 17.2 | 5.4 | 0.31 |

Stripped binaries: x86_64 6,179,688 to 4,320,360 bytes; x86 6,342,104 to
4,163,608 bytes.

## Slower than before

Measured during the work on a busy machine and not repeated on the result.

| Case | Cost | Reason |
|---|---|---|
| Uncontended mutex wait and release | about +42 ns a pair | ownership and abandonment are tracked |
| Event ping-pong between threads | x86 8.0 to 13.3 ms, x86_64 25 to 33 ms | waits sleep instead of spinning |
| Contended mutex, x86_64 | 62 to 81 ms | the same |
| Interpreted floating point | about 2.4 times the instructions | 80-bit x87 results match the CPU |

## Production lines

`bun tests/scripts/loc.ts`: handwritten source without tests, blank lines and
comments as that script defines them.

| Subsystem | Before | After | Change |
|---|---:|---:|---:|
| kernel32 | 8,637 | 7,012 | -18.8% |
| core, platform, CLI | 8,629 | 6,437 | -25.4% |
| other Win32 DLLs | 8,627 | 6,671 | -22.7% |
| graphics, audio, input | 8,088 | 7,333 | -9.3% |
| user32 | 6,908 | 6,673 | -3.4% |
| x86 interpreter and thunks | 6,166 | 4,368 | -29.2% |
| C runtime | 5,936 | 4,972 | -16.2% |
| native GUI and web server | 5,681 | 3,829 | -32.6% |
| web UI | 4,720 | 4,046 | -14.3% |
| JIT and WASM host | 3,480 | 2,510 | -27.9% |
| docs site | 2,765 | 2,590 | -6.3% |
| loader | 2,674 | 2,060 | -23.0% |
| build script | 1,253 | 1,048 | -16.4% |
| **Total** | **73,564** | **59,549** | **-19.1%** |

## Not verified

- macOS and `zine-host` runs, and `test-cli` for wasm32 (no wasmtime here).
- `tests/test_msvc_cli.sh` and other tests that need MSVC-built guests; no real
  MFC program was run.
- Browsers other than Chromium. Nobody looked at the graphics or listened to the
  audio; test guests, pixels and one recording were compared.
- Scaling beyond the sizes in [campaign-report.md](campaign-report.md).
- The pass stopped before every subsystem had a review that found nothing.
