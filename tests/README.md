# Tests

All automated checks, harnesses, and benchmarks live under `tests/`. Run every command from the repository root.

## Fast local checks

| Suite | Command | What it covers |
|---|---|---|
| Unit tests | `zig build test` (or `-Doptimize=debug`) | Host unit tests from `src/test_root.zig`, fuzz corpus replay, formatting check |
| CLI contract | `zig build test-cli` | `tests/test_cli.sh`: `--help`, `--version`, `NO_COLOR`, env validation, `zine schema`, exit codes, stdout/stderr separation |
| Formatting | `zig fmt --check src build.zig build.zig.zon` | Zig source formatting |
| Full CI gate (Linux) | `bash tests/check.sh` | Every gate step CI runs (`bash tests/check.sh --list` to list steps; pass step names to run a subset) |

## Files in `tests/`

- `check.sh`: the single CI gate. It verifies the pinned toolchains (`zig` from `build.zig.zon`, `bun` from `.bun-version`, `shellcheck`, `binutils`), then runs the formatting, shell, C, C++, JavaScript, TypeScript, and data-file checks, the cross-builds, the unit and CLI tests, hardening, and fuzzing.
- `test_cli.sh`: the end-to-end CLI suite that `zig build test-cli` runs, native and `wasm32` (under `wasmtime`).
- `wasm_test_runner.mjs`: a WASI preview1 runner on Bun for the shipped-mode `wasm32-wasi` tests.
- `gui_file_dialog.html`: a standalone harness for the web UI's file-dialog protocol and its other dialogs and controls. `check_web` parses its inline scripts with `Bun.Transpiler`.
- `scripts/`: Bun programs. `check_web.ts`, `check_scripts.ts`, and `check_sbom.ts` are gate validators, `ws_dialog.ts` answers web UI dialogs for `test_msvc_cli.sh`, and `loc.ts` counts production code lines.
- `fixture_check.sh`: checks that the optional local fixtures (MSVC 6.0, Xvfb) are present, then runs the MSVC suite in native, native64, and interpreter modes and the FLTK smoke test.
- `test_msvc_cli.sh`: the optional MSVC 6.0 `CL.EXE`/`LINK.EXE`/`RC.EXE` integration suite, which needs local fixtures.
- `fltk_smoke.sh`: an optional smoke test of the FLTK GUI (Linux `-Dfltk`).
- `benchmark.sh`, `cpubench_int.c`, `cpubench_win32.c`: throughput benchmarks for the interpreter, native, and compat64 modes.
- `performance/loader-startup.ts`: compares the startup time of two native builds as the number of `PATH` entries, or of files in one `PATH` directory, grows (the DLL directory lookup). The same directory holds an A/B process benchmark (`ab.ts`), the end-to-end and scaling harnesses (`bench_e2e.ts`, `bench_scaling.ts`), and the chart generator (`generate_charts.ts`).
