# Tests

Automated checks, harnesses, and benchmarks live under `tests/`. Run from the repo root.

## Fast local checks

| Suite | Command | Coverage |
|---|---|---|
| Unit tests | `zig build test` (or `-Doptimize=debug`) | Host unit tests (`src/test_root.zig`), fuzz corpus replay, `fmt_check` |
| CLI contract | `zig build test-cli` | `tests/test_cli.sh`: `--help`, `--version`, `NO_COLOR`, env validation, `zine schema`, exit codes, stdout/stderr separation |
| Formatting | `zig fmt --check src build.zig build.zig.zon` | Zig source formatting |
| Full CI gate (Linux) | `bash tests/check.sh` | All CI steps (`--list` to list; pass step names for a subset) |

## Files in `tests/`

- `check.sh`: single CI gate. Verifies pinned toolchains (`zig` from `build.zig.zon`, `bun` from `.bun-version`, `shellcheck`, `binutils`), then runs formatting, shell/C/C++/JS/TS/data checks, cross-builds, unit/CLI tests, hardening, and fuzzing.
- `test_cli.sh`: end-to-end CLI suite run by `zig build test-cli` (native and `wasm32` via `wasmtime`).
- `wasm_test_runner.mjs`: Bun WASI preview1 runner for shipped-mode `wasm32-wasi` tests.
- `gui_file_dialog.html`: web UI dialog/control harness; `check_web` parses its inline scripts via `Bun.Transpiler`.
- `scripts/`: Bun utilities — gate validators (`check_web.ts`, `check_scripts.ts`, `check_sbom.ts`, `check_macho.ts`), dialog driver for `test_msvc_cli.sh` (`ws_dialog.ts`), and LOC counter (`loc.ts`).
- `fixture_check.sh`: verifies optional local fixtures (MSVC 6.0, Xvfb), then runs MSVC suite (native, native64, interpreter) and FLTK smoke test.
- `test_msvc_cli.sh`: optional MSVC 6.0 (`CL.EXE`/`LINK.EXE`/`RC.EXE`) integration suite (requires local fixtures).
- `fltk_smoke.sh`: optional FLTK GUI smoke test (Linux `-Dfltk`).
- `benchmark.sh`, `cpubench_int.c`, `cpubench_win32.c`: interpreter, native, and compat64 throughput benchmarks.
- `performance/`: `loader-startup.ts` (startup scaling vs. `PATH` entries/files), `ab.ts` (A/B process benchmark), `bench_e2e.ts`, `bench_scaling.ts`, `generate_charts.ts`.
