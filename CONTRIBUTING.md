# Contributing

## Setup

Use Zig 0.17.1 (`.minimum_zig_version` in `build.zig.zon`, enforced by `tests/check.sh`) and a POSIX shell. Patch releases can change codegen, so upgrading requires bumping that pin. Only the first build needs network access to fetch the TOML dependency.

Unit tests and the gate need no services or Windows fixtures. The gate also requires:

- FLTK 1.4 headers (`brew install fltk`, `/usr/local/include/FL`, or `/usr/include/FL`) for `check_cxx`, which compiles `src/gui/fltk_bridge.cpp` without linking (neither FLTK libraries nor X11 are needed; the FLTK GUI build is optional).
- The exact Bun version in `.bun-version` for gate validators, WebSocket test helpers, and `check_web` (`Bun.Transpiler`).
- A real git work tree (`git ls-files` fails in a source archive).

Run all commands below from the repo root.

| Task | Command |
|---|---|
| Build (default 32-bit x86) | `zig build` |
| Debug build | `zig build -Doptimize=debug` |
| Unit tests | `zig build test` |
| Run the built interpreter | `zig build run -- drive_c/myapp/app.exe` (debug-mode compile, installs nothing; add `-Doptimize=safe` for the shipped-mode bytes) |
| One test or module | `zig build test -Dtest-filter=<substring> --summary all` |
| CLI output and exit status | `zig build test-cli` (add `-Darch=x86_64` or `-Darch=wasm32`) |
| Fix formatting | `zig fmt src build.zig build.zig.zon` |
| Lint shell scripts | `bash tests/check.sh check_shell` |
| Check C sources | `bash tests/check.sh check_c` |
| Check the C++ FLTK bridge | `bash tests/check.sh check_cxx` (needs the FLTK headers named above) |
| Check the Web UI scripts parse | `bash tests/check.sh check_web` |
| Check that TypeScript, YAML, JSON, TOML, SVG, HTML and CSS files parse | `bash tests/check.sh check_scripts` |
| One gate step by name | `bash tests/check.sh <step>` (see below) |
| Full gate, same as CI | `bash tests/check.sh` |
| List gate step names | `bash tests/check.sh --list` |
| List build steps and options | `zig build --help` |

`-Dtest-filter` matches a substring of the qualified test name (dotted source path without extension): `-Dtest-filter=x86.decoder` runs the 14 tests in `src/x86/decoder.zig`; `-Dtest-filter="decode: NOP"` runs one test. Paths with slashes or extensions (`x86/decoder`, `log.zig`) fail at configure time instead of passing with zero tests.

Unit tests start at the quietest log level because they exercise failure paths; raise it with `ZINE_LOG_LEVEL`. They always run on the host (`-Darch` is ignored); only `test-cli` varies by architecture.

`-Doptimize` defaults to `safe` (no embedded absolute build paths). `-Dtest-filter=...` and `zig build run` default to `debug`; `zig build run` installs nothing. Override with `-Doptimize=` (the startup line prints the active mode).

Run `bash tests/check.sh` before every PR; it matches `static-analysis` in `.github/workflows/ci.yml` (`check_ci` enforces parity).

The gate runs formatting (`zig fmt --check`), ShellCheck, `zig cc` on tracked C sources, warning-free `fltk_bridge.cpp` compile, and syntax checks (JS, inline HTML scripts, TS, YAML, JSON, TOML, SVG, HTML, CSS), then target builds, hardening, external-stub DLLs, `-Dexternal-stubs`, byte-identical rebuilds, SBOMs, unit tests, test discovery, shipped-mode tests, native `test-cli`, benchmark self-checks, and fuzzing.

`bash tests/check.sh <step>...` runs a subset in gate order (`--list` prints names; unknown names fail): `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`, `check_web`, `check_scripts`, `build`, `build-x86_64`, `hardening`, `build-wasm32`, `build-wasm64`, `dll`, `external-stubs`, `reproducible`, `check_sbom`, `test`, `check_tests`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench`, `fuzz`. Commands and `git ls-files` lists live only in `tests/check.sh`.

`ZINE_FUZZ_SECONDS` sets per-target fuzz duration in seconds (default 10; CI 60).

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

Pushing `v<version>` and publishing its GitHub Release triggers CI, which checks the tag against the package version, builds and packages static Linux (`x86`, `x86_64`) and standalone macOS (`aarch64`, `x86_64`, linking only `/usr/lib/libSystem.B.dylib`) archives (each with `bin/zine`, licenses, and CycloneDX SBOM) plus merged `SHA256SUMS`. Confirm with `gh release view v<version>`.

Accumulate user-facing changes under `### Unreleased` in order: breaking changes (with migration step), security fixes, added, fixed. On release, rename to `### <version> (<date>)` and add an empty `### Unreleased` above. Never edit published notes or move published tags (`0.2.0`, `0.8.0`, `0.15.0`, `0.18.0` have no tag).

`0.x` versions carry no compatibility promise (guest ABI, CLI flags, env vars, virtual FS may change). Breaking changes take a minor bump and migration line.

Before editing `src/win32/`, `src/x86/`, or `src/loader/`, read `AGENTS.md` for core constraints: Zig 0.17.1, `0x70000000` image base, `w32cc.WINAPI`, thunk-layer pointer translation, and documented failure returns instead of Zig errors.
