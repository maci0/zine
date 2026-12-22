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

- `check.sh`: Single CI gate entrypoint. Verifies pinned toolchains (`zig` from `build.zig.zon`, `bun` from `.bun-version`, `python3` from `.python-version`, `shellcheck`, `binutils`), formatting, shell/C/C++/JS/Python checks, cross-builds, unit tests, CLI suites, hardening, and fuzzing.
- `test_cli.sh`: End-to-end CLI behavior suite invoked by `zig build test-cli` across native and `wasm32` (`wasmtime`) builds.
- `wasm_test_runner.mjs`: Bun WASI preview1 runner used by `zig build` shipped-level `wasm32-wasi` tests.
- `gui_file_dialog.html`: Standalone HTML harness for testing the Web UI file-dialog protocol (`check_web` validates its inline scripts with `Bun.Transpiler`).
- `requirements.txt`: Hash-pinned Python dependencies (`websocket-client`, `PyYAML`) installed via `uv pip sync --require-hashes tests/requirements.txt`.
- `fixture_check.sh`: Verifies optional local guest binary fixtures (e.g., MSVC 6.0) before running integration suites.
- `test_msvc_cli.sh`: Optional MSVC 6.0 `CL.EXE` / `LINK.EXE` / `RC.EXE` compile-and-link integration suite (requires local MSVC 6.0 binaries).
- `fltk_smoke.sh`: Optional native FLTK 1.3 GUI smoke test (Linux `-Dfltk` build).
- `benchmark.sh`, `cpubench_int.c`, `cpubench_win32.c`: Interpreter, native, and compat64 throughput benchmarks.
- `performance/loader-startup.py`: Microbenchmark and measurement script for DLL directory lookup and ASCII folding.
