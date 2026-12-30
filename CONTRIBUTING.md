# Contributing

## Setup

Use Zig 0.17.1 (`.minimum_zig_version` in `build.zig.zon`, enforced by `tests/check.sh`) and a POSIX shell; upgrading requires bumping that pin. Only the first build needs network access (to fetch the TOML dependency).

Unit tests and the gate need no services or Windows fixtures. The gate additionally requires:

- FLTK 1.4 headers (`brew install fltk`, `/usr/local/include/FL`, or `/usr/include/FL`) for `check_cxx`, which compiles `src/gui/fltk_bridge.cpp` without linking (no FLTK libraries or X11 needed; FLTK GUI builds are optional).
- Exact Bun version from `.bun-version` for gate validators, WebSocket test helpers, and `check_web` (`Bun.Transpiler`).
- A git work tree (`git ls-files` fails in a source archive).

Run all commands from the repo root.

| Task | Command |
|---|---|
| Build (default 32-bit x86) | `zig build` |
| Debug build | `zig build -Doptimize=debug` |
| Unit tests | `zig build test` |
| Run built interpreter | `zig build run -- drive_c/myapp/app.exe` (debug compile, no install; add `-Doptimize=safe` for shipped-mode bytes) |
| One test or module | `zig build test -Dtest-filter=<substring> --summary all` |
| CLI output and exit status | `zig build test-cli` (add `-Darch=x86_64` or `-Darch=wasm32`) |
| Fix formatting | `zig fmt src build.zig build.zig.zon` |
| Lint shell scripts | `bash tests/check.sh check_shell` |
| Check C sources | `bash tests/check.sh check_c` |
| Check C++ FLTK bridge | `bash tests/check.sh check_cxx` (needs FLTK headers above) |
| Check Web UI scripts | `bash tests/check.sh check_web` |
| Check TS/YAML/JSON/TOML/SVG/HTML/CSS | `bash tests/check.sh check_scripts` |
| One gate step | `bash tests/check.sh <step>` (see below) |
| Full gate (matches CI) | `bash tests/check.sh` |
| List gate steps | `bash tests/check.sh --list` |
| List build steps/options | `zig build --help` |

`-Dtest-filter` matches a substring of the qualified test name (dotted path without extension): `-Dtest-filter=x86.decoder` runs the 14 tests in `src/x86/decoder.zig`; `-Dtest-filter="decode: NOP"` runs one test. Slashes or extensions (`x86/decoder`, `log.zig`) fail at configure time.

Unit tests start at the quietest log level (raise with `ZINE_LOG_LEVEL`) and always run on the host (`-Darch` ignored); only `test-cli` varies by architecture.

`-Doptimize` defaults to `safe` (no embedded absolute build paths); `-Dtest-filter=...` and `zig build run` default to `debug` (override with `-Doptimize=`; startup prints active mode).

Run `bash tests/check.sh` before every PR; it matches `static-analysis` and `macos` in `.github/workflows/ci.yml` (`check_ci` enforces parity). Both run on Linux. Tests that need a Mac run in `.github/workflows/macos-tests.yml` after a push to `main` or by hand (`gh workflow run macos-tests.yml`); pull requests and releases do not wait for them.

`bash tests/check.sh <step>...` runs steps in gate order (`--list` prints names; unknown names fail): `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`, `check_web`, `check_scripts`, `build`, `build-x86_64`, `build-aarch64-linux`, `hardening`, `build-aarch64-macos`, `build-x86_64-macos`, `check_macho`, `test-build-macos`, `reproducible-macos`, `build-wasm32`, `build-wasm64`, `dll`, `external-stubs`, `reproducible`, `check_sbom`, `test`, `check_tests`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench`, `fuzz`. Commands and `git ls-files` lists live only in `tests/check.sh`. `ZINE_FUZZ_SECONDS` sets per-target fuzz duration (default 10; CI 60).

CI caches:

- `.zig-cache/` and `zig-pkg/` (content-addressed), keyed on `build.zig`, `build.zig.zon`, `src/gui/web_asset_paths.zig` + listed assets, runner OS, and image.
- `.apt-debs/`, keyed on versions and SHA-512 hashes of `fltk-1.4.5-source.tar.gz`, `shellcheck_version`, and `binutils_version`. Hits reinstall saved archives; misses re-download and verify SHA-512.

Opt-in fixture suites: MSVC integration (`tests/test_msvc_cli.sh`, needs `tools/MSVC600/`, a WASM runtime on `PATH` for WASM modes, and Bun for `tests/scripts/ws_dialog.ts`) and FLTK smoke (`tests/fltk_smoke.sh`, needs Xvfb).

Web UI dialog page-level harness (prints PASS/FAIL):

    chromium --headless --dump-dom "file://$PWD/tests/gui_file_dialog.html" | grep 'id="result"'

## Adding a test

Every new test-bearing file requires a direct `_ = @import("...")` in `src/test_root.zig`'s `comptime` block (transitive imports are insufficient because refactors can drop them; `check_tests` fails on unreachable or transitively-only reached files). Write the test first and watch it fail to confirm reachability.

## Pull requests

Pass `bash tests/check.sh` before pushing, and summarize changes and testing in the PR.

Commit subjects: lowercase `type[(scope)]: subject` (`fix`, `feat`, `docs`, `test`, `refactor`, `perf`, `build`, `ci`, `chore`). Explain non-obvious rationale in the body.

Do not bump `build.zig.zon` or `src/version.zig` outside a release (`build.zig` fails if they disagree).

## Releases

Update four items together: `.version` in `build.zig.zon`, `pub const string` in `src/version.zig` (printed by `--version` on native, WASI, and `zine-host`; `build.zig` asserts agreement), [CHANGELOG.md](CHANGELOG.md), and tag `v<version>`. Tagged releases are immutable; fix mistakes in a later release.

Pushing `v<version>` and publishing its GitHub Release triggers CI, which checks the tag against the package version, builds and packages static Linux (`x86`, `x86_64`) and standalone macOS (`aarch64`, `x86_64`, linking only `/usr/lib/libSystem.B.dylib`) archives (each with `bin/zine`, licenses, and CycloneDX SBOM) plus merged `SHA256SUMS`. The macOS programs are cross-compiled on Linux and not run before publishing, so check the latest `macos tests` run on `main` before tagging. Confirm with `gh release view v<version>`.

Accumulate user-facing changes under `### Unreleased` in order: breaking changes (with migration step), security fixes, added, fixed. On release, rename to `### <version> (<date>)` and add an empty `### Unreleased` above. Never edit published notes or move published tags (`0.2.0`, `0.8.0`, `0.15.0`, `0.18.0` have no tag).

`0.x` versions carry no compatibility promise (guest ABI, CLI flags, env vars, virtual FS may change). Breaking changes take a minor bump and migration line.

Before editing `src/win32/`, `src/x86/`, or `src/loader/`, read `AGENTS.md` for core constraints: Zig 0.17.1, `0x70000000` image base, `w32cc.WINAPI`, thunk-layer pointer translation, and documented failure returns instead of Zig errors.
