# Contributing

## Setup

Use exact Zig 0.17.1 (`.minimum_zig_version` in `build.zig.zon`, enforced by `tests/check.sh`) and a POSIX shell. Bump that pin to upgrade: patch releases can change shipped codegen. Only the first build needs network access (TOML dependency).

Unit tests and the gate need no services or Windows fixtures. Optional/gate prerequisites:
- FLTK 1.4 headers (`brew install fltk` or `/usr/local/include/FL`, `/usr/include/FL`) for `check_cxx`, which compiles `src/gui/fltk_bridge.cpp` without linking; FLTK libs/X11 unnecessary, GUI build optional.
- Exact pinned Bun (`.bun-version`) for web/TS checks, gate validators, WebSocket test helpers, and `check_web` (`Bun.Transpiler`).
- Pinned Python (`check_scripts` runs ty and compiles inline Python snippets).
- Real git work tree (`git ls-files` enumerates sources; source archives fail tracked-file steps).

Run all commands below from the repo root.

| Task | Command |
|---|---|
| Build (default 32-bit x86) | `zig build` |
| debug build | `zig build -Doptimize=debug` |
| Unit tests | `zig build test` |
| Run the built interpreter | `zig build run -- drive_c/myapp/app.exe` (debug-mode compile, installs nothing; add `-Doptimize=safe` for the shipped-mode bytes) |
| One test or module | `zig build test -Dtest-filter=<substring> --summary all` |
| CLI output and exit status | `zig build test-cli` (add `-Darch=x86_64` or `-Darch=wasm32`) |
| Fix formatting | `zig fmt src build.zig build.zig.zon` |
| Lint shell scripts | `bash tests/check.sh check_shell` |
| Check C sources | `bash tests/check.sh check_c` |
| Check the C++ FLTK bridge | `bash tests/check.sh check_cxx` (needs the FLTK headers named above) |
| Check the Web UI scripts parse | `bash tests/check.sh check_web` |
| Check inline Python clients and workflow YAML parse | `bash tests/check.sh check_scripts` |
| One gate step by name | `bash tests/check.sh <step>` (see below) |
| Full gate, same as CI | `bash tests/check.sh` |
| List gate step names | `bash tests/check.sh --list` |
| List build steps and options | `zig build --help` |

`-Dtest-filter` matches a substring of the qualified test name (dot-separated source path without extension): `-Dtest-filter=x86.decoder` runs the 14 tests in `src/x86/decoder.zig`; `-Dtest-filter="decode: NOP"` runs one declared test. Slashes/extensions like `x86/decoder` or `log.zig` fail at configure time instead of silently matching zero tests.

Unit tests start at the quietest log level because deliberate failure paths log warnings/errors; raise with `ZINE_LOG_LEVEL`. `-Darch` has no effect on unit tests (host only); only `test-cli` varies by arch.

`-Doptimize` defaults to `safe` (no embedded absolute build paths). `-Dtest-filter=...` and `zig build run` default to `debug` for faster iteration; `zig build run` installs nothing. Pass `-Doptimize=` to override either default (e.g. shipped-mode `safe`). Startup prints the active mode.

Run `bash tests/check.sh` before every PR (matches `static-analysis` in `.github/workflows/ci.yml`). Add new checks to both files; `check_ci` rejects mismatches.

Gate checks: `zig fmt --check`, ShellCheck, `zig cc` on tracked C, warning-free FLTK C++ bridge compile, JS/inline-HTML parsing, Python ty + inline WebSocket client compile, workflow YAML / menu JSON / SVG parsing, all four target builds, hardening, external-stub DLLs, `-Dexternal-stubs`, byte-identical rebuilds, test-file discovery, SBOMs, unit + shipped-mode tests, native `test-cli`, benchmark self-checks, and fuzzing.

Steps (run subsets via `bash tests/check.sh <step>...`, gate order kept; `--list` prints names; unknown name fails): `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`, `check_web`, `check_scripts`, `build`, `build-x86_64`, `hardening`, `build-wasm32`, `build-wasm64`, `dll`, `external-stubs`, `reproducible`, `check_tests`, `check_sbom`, `test`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench`, `fuzz`. Commands and `git ls-files` lists live only in `tests/check.sh`.

`ZINE_FUZZ_SECONDS` sets per-target fuzz duration (default 10; CI 60).

CI caches:
- `.zig-cache/` and `zig-pkg/` (content-addressed), keyed on `build.zig`, `build.zig.zon`, `src/gui/web_asset_paths.zig`, `tests/requirements.txt`, runner OS, and image.
- `.apt-debs/`, keyed on `fltk` (`fltk-1.4.5-source.tar.gz`), `shellcheck_version`, and `binutils_version` from the install step; exact hit reinstalls saved archives, miss downloads SHA-512-verified packages.

Opt-in tests needing extra fixtures: MSVC integration (`tests/test_msvc_cli.sh`, needs `tools/MSVC600/` + WASM runtime on `PATH`), FLTK smoke (`tests/fltk_smoke.sh`, needs Xvfb), WebSocket tests (Python 3 + `tests/requirements.txt`).

Web UI dialog harness:

    chromium --headless --dump-dom "file://$PWD/tests/gui_file_dialog.html" | grep 'id="result"'

## Adding a test

Unit tests are `test` blocks reachable from `src/test_root.zig`. New test-bearing files need a direct `_ = @import("...")` in its `comptime` block (transitive imports like `src/win32/user32/message.zig` via `src/win32/user32.zig` already run, but `check_tests` expects reachability and fails on unreached files). Write the failing test first to verify reachability.

## Pull requests

Pass `bash tests/check.sh` before pushing. Summarize what changed and how it was tested.

Commit subjects: lowercase `type[(scope)]: subject` with type in `fix`, `feat`, `docs`, `test`, `refactor`, `perf`, `build`, `ci`, `chore`. Body explains why when non-obvious.

Do not bump `build.zig.zon` or `src/version.zig` outside releases (build fails if they disagree).

## Releases

A release updates four things together: `.version` in `build.zig.zon`, `pub const string` in `src/version.zig` (printed by `--version` on native, WASI, `zine-host`), [CHANGELOG.md](CHANGELOG.md), and tag `v<version>` on the release commit. `build.zig` `comptime`-asserts version agreement. Tagged releases are immutable; fix mistakes in later releases.

Pushing `v<version>` or publishing its GitHub Release triggers CI: verifies tag vs package version, builds/packages hardened static Linux (`x86`, `x86_64`) and standalone macOS (`aarch64`, `x86_64`, linking only `/usr/lib/libSystem.B.dylib`). The publish job attaches all four archives (each containing `bin/zine`, licenses, CycloneDX SBOM) plus merged `SHA256SUMS`. Confirm with `gh release view v<version>`.

User-facing changes accumulate under `### Unreleased` in order: breaking changes (with migration step), security fixes, added, fixed (one heading per group). On release, rename to `### <version> (<date>)` with a fresh empty `### Unreleased` above. Never edit published notes or move published tags (`0.2.0` has no tag).

`0.x` carries no compatibility promise (guest ABI, CLI flags, env vars, VFS may change). Breaking changes take a minor bump and migration line, not a patch.

See `AGENTS.md` for core constraints (Zig 0.17.1, `0x70000000` image base, `w32cc.WINAPI`, thunk pointer translation, documented failure returns instead of Zig errors) before editing `src/win32/`, `src/x86/`, or `src/loader/`.
