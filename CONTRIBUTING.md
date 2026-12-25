# Contributing

## Setup

Use exactly Zig 0.17.1 (`.minimum_zig_version` in `build.zig.zon`, enforced by `tests/check.sh`) and a POSIX shell. Patch releases can change the shipped codegen, so upgrading means bumping that pin. Only the first build needs network access, to fetch the TOML dependency.

Unit tests and the gate need no services and no Windows fixtures. The gate also needs:

- FLTK 1.4 headers (`brew install fltk`, `/usr/local/include/FL`, or `/usr/include/FL`) for `check_cxx`, which compiles `src/gui/fltk_bridge.cpp` without linking. It needs neither the FLTK libraries nor X11, and the FLTK GUI build itself is optional.
- The exact Bun version in `.bun-version`, which runs the gate validators, the WebSocket test helpers, and `check_web` (`Bun.Transpiler`).
- A real git work tree. The gate lists sources with `git ls-files`, so the tracked-file steps fail in a source archive.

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

`-Dtest-filter` matches a substring of the qualified test name, which is the source path with dots and without the extension. `-Dtest-filter=x86.decoder` runs the 14 tests in `src/x86/decoder.zig`, and `-Dtest-filter="decode: NOP"` runs one test by its declared name. Names with slashes or extensions, such as `x86/decoder` or `log.zig`, match nothing, so the build fails at configure time instead of passing with zero tests.

Unit tests start at the quietest log level because they drive failure paths that log warnings and errors on purpose; raise it with `ZINE_LOG_LEVEL`. They always run on the host, so `-Darch` has no effect on them. Only `test-cli` varies by architecture.

`-Doptimize` defaults to `safe`, which embeds no absolute build paths. `-Dtest-filter=...` and `zig build run` default to `debug` for faster iteration, and `zig build run` installs nothing. Pass `-Doptimize=` to override any of these defaults, for example to run the shipped-mode `safe` bytes. The startup line prints the active mode.

Run `bash tests/check.sh` before every PR. It matches the `static-analysis` job in `.github/workflows/ci.yml`. Add new checks to both files; `check_ci` rejects mismatches.

The gate covers formatting (`zig fmt --check`), ShellCheck, `zig cc` on tracked C sources, a warning-free compile of the FLTK C++ bridge, and parsing of JavaScript, inline HTML scripts, TypeScript, workflow YAML, menu JSON, registry TOML, SVG, HTML, and CSS. It then checks all four target builds, hardening, the external-stub DLLs, `-Dexternal-stubs`, byte-identical rebuilds, SBOMs, unit tests, test-file discovery, shipped-mode tests, both native `test-cli` runs, the benchmark self-checks, and fuzzing.

`bash tests/check.sh <step>...` runs a subset, still in gate order. `--list` prints the names, and an unknown name fails. The steps are `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`, `check_web`, `check_scripts`, `build`, `build-x86_64`, `hardening`, `build-wasm32`, `build-wasm64`, `dll`, `external-stubs`, `reproducible`, `check_sbom`, `test`, `check_tests`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench`, and `fuzz`. Commands and `git ls-files` lists live only in `tests/check.sh`.

`ZINE_FUZZ_SECONDS` sets how many seconds each fuzz target runs (default 10; CI uses 60).

CI keeps two caches:

- `.zig-cache/` and `zig-pkg/`, both content-addressed. The key covers `build.zig`, `build.zig.zon`, `src/gui/web_asset_paths.zig` and the assets it lists, the runner OS, and the image.
- `.apt-debs/`, keyed on the versions and pinned hashes of `fltk` (`fltk-1.4.5-source.tar.gz`), `shellcheck_version`, and `binutils_version` in the install step. An exact hit reinstalls the saved archives; a miss downloads them again and verifies each SHA-512.

Two suites are opt-in because they need extra fixtures. MSVC integration (`tests/test_msvc_cli.sh`) needs `tools/MSVC600/`, a WASM runtime on `PATH` for its WASM modes, and Bun for its WebSocket dialog checks (`tests/scripts/ws_dialog.ts`). The FLTK smoke tests (`tests/fltk_smoke.sh`) need Xvfb.

The web UI dialogs have a page-level harness that prints PASS or FAIL into the page:

    chromium --headless --dump-dom "file://$PWD/tests/gui_file_dialog.html" | grep 'id="result"'

## Adding a test

Unit tests are `test` blocks reachable from `src/test_root.zig`. Every new test-bearing file needs a direct `_ = @import("...")` in that file's `comptime` block. An import that reaches the file through another one is not enough, because a refactor could drop it and the tests with it: `src/win32/user32/message.zig` is listed even though `src/win32/user32.zig` imports it. `check_tests` fails on files that are unreachable or reached only transitively. Write the test first and watch it fail, which also shows that the root reaches it.

## Pull requests

Pass `bash tests/check.sh` before pushing. In the PR, summarize what changed and how it was tested.

Commit subjects are lowercase `type[(scope)]: subject`, with the type one of `fix`, `feat`, `docs`, `test`, `refactor`, `perf`, `build`, `ci`, or `chore`. Use the body to explain why when the reason is not obvious.

Do not bump `build.zig.zon` or `src/version.zig` outside a release; the build fails if they disagree.

## Releases

A release updates four things together: `.version` in `build.zig.zon`, `pub const string` in `src/version.zig` (printed by `--version` on native, WASI, and `zine-host`), [CHANGELOG.md](CHANGELOG.md), and the tag `v<version>` on the release commit. A `comptime` check in `build.zig` asserts that the versions agree. Tagged releases are immutable; fix mistakes in a later release.

Push the `v<version>` tag and publish its GitHub Release. Publishing triggers CI, which checks the tag against the package version, then builds and packages the hardened static Linux executables (`x86`, `x86_64`) and the standalone macOS executables (`aarch64`, `x86_64`, linking only `/usr/lib/libSystem.B.dylib`). The publish job attaches all four archives, each with `bin/zine`, the licenses, and a CycloneDX SBOM, plus the merged `SHA256SUMS`. Confirm with `gh release view v<version>`.

User-facing changes accumulate under `### Unreleased` in this order, with one heading per group: breaking changes (with the migration step), security fixes, added, fixed. On release, rename that heading to `### <version> (<date>)` and add a fresh empty `### Unreleased` above it. Never edit published notes or move published tags. (`0.2.0`, `0.8.0`, `0.15.0`, and `0.18.0` have no tag.)

`0.x` versions carry no compatibility promise: the guest ABI, CLI flags, environment variables, and virtual filesystem may all change. A breaking change takes a minor bump and a migration line, not a patch.

Before editing `src/win32/`, `src/x86/`, or `src/loader/`, read `AGENTS.md` for the core constraints: Zig 0.17.1, the `0x70000000` image base, `w32cc.WINAPI`, pointer translation in the thunk layer, and documented failure returns instead of Zig errors.
