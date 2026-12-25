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

- `check.sh`: Single CI gate; verifies pinned toolchains (`zig` from `build.zig.zon`, `bun` from `.bun-version`, `python3` from `.python-version`, `shellcheck`, `binutils`), formatting, shell/C/C++/JS/Python checks, cross-builds, unit/CLI tests, hardening, and fuzzing.
- `test_cli.sh`: End-to-end CLI suite invoked by `zig build test-cli` (native and `wasm32`/`wasmtime`).
- `wasm_test_runner.mjs`: Bun WASI preview1 runner for shipped-level `wasm32-wasi` tests.
- `gui_file_dialog.html`: Standalone file-dialog protocol harness (`check_web` parses inline scripts with `Bun.Transpiler`).
- `requirements.txt`: Hash-pinned Python deps (`websocket-client`, `PyYAML`) for `uv pip sync --require-hashes`.
- `fixture_check.sh`: Verifies optional local fixtures (e.g. MSVC 6.0) before integration suites.
- `test_msvc_cli.sh`: Optional MSVC 6.0 `CL.EXE`/`LINK.EXE`/`RC.EXE` integration suite (needs local fixtures).
- `fltk_smoke.sh`: Optional FLTK GUI smoke test (Linux `-Dfltk`).
- `benchmark.sh`, `cpubench_int.c`, `cpubench_win32.c`: Interpreter/native/compat64 throughput benchmarks.
- `performance/loader-startup.py`: DLL directory lookup and ASCII folding microbenchmark.
