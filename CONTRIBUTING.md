# Contributing

## Setup

Zig 0.17.1 and a POSIX shell environment. The pinned toolchain lives in
`build.zig.zon` (`.minimum_zig_version`); `tests/check.sh` compares it against
the installed `zig version` for equality and tells you what to install when
they differ, because a patch release is free to change codegen and the shipped
artifacts are the ones the pinned compiler produces. Bumping that field is
what moves the project to a newer Zig.
Zig fetches the one TOML dependency on the first build, so that first build
needs network access and later ones do not.

No services and no Windows fixtures are needed for the unit suite or the
pre-pull-request gate, but the gate does need one system package: the FLTK 1.3
development headers, `libfltk1.3-dev` on Debian/Ubuntu, because its `check_cxx`
step compiles `src/gui/fltk_bridge.cpp`. The headers are enough: that step
links nothing, so no FLTK library and no X11 runtime is needed, and the FLTK
GUI build itself is still optional. The gate names the package and stops if the
headers are absent. The `check_scripts` step likewise needs the pinned
PyYAML from `tests/requirements.txt` importable by the pinned Python —
install both test dependencies once with
`python3 -m pip install --require-hashes -r tests/requirements.txt`, so the
sha256 pins in that manifest are enforced as CI enforces them — and the gate refuses any
other PyYAML version by name. The `check_web` step parses the tracked JavaScript with
`node --check`, so the gate also needs the Node.js version `.nvmrc` pins
(exactly, like Zig) on the path. The gate
enumerates sources with `git ls-files`, so it needs a real work tree; a source archive has none and the
tracked-file steps stop there. Everything below runs from the repository root.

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

The filter is a substring of the qualified test name, which spells the source
path with dots and without the extension, and it applies to the whole suite:
`-Dtest-filter=x86.decoder` runs the 14 tests in `src/x86/decoder.zig`, and
`-Dtest-filter="decode: NOP"` runs one by its declared name. `x86/decoder` and
`log.zig` select nothing, which the compiler reports as a green run with no
test count, so the build fails at configure time and names the filter instead.

The unit suite starts with diagnostics at their quietest level, because the
loader, stub and parser tests drive the deliberate failure paths and each logs
a warning or an error. `ZINE_LOG_LEVEL` raises it when a test needs to see
them.

`-Darch` does not change the target of the unit tests: they always run on the
host. Only `test-cli` varies by architecture.

`-Doptimize` defaults to safe so the installed artifacts are the
optimized ones and stay free of the absolute build path that a debug binary
embeds. Pass `-Doptimize=debug` when stepping through code. A filtered
unit-test run (`-Dtest-filter=...`) defaults to debug instead, since it
compiles the whole test root to run a handful of tests; the unfiltered run
keeps the shipped mode, and `-Doptimize=` overrides either default.
`zig build run` likewise defaults to a debug-mode compile of its own
artifact and installs nothing, so the edit loop does not pay the safe
compile or overwrite the shipped-mode binary scripts launch; pass
`-Doptimize=` to run the shipped-mode bytes. The startup line prints
the mode either way.

`tests/check.sh` is the single pre-pull-request gate. It runs the same checks,
in the same order, as the `static-analysis` job in `.github/workflows/ci.yml`:
the `check_ci` match between the two step lists, `zig fmt --check`,
shellcheck over every tracked script, a warning-free
`zig cc` compile of every tracked C source, a warning-free compile of the C++
FLTK bridge, a parse of every tracked JavaScript file and every inline script in tracked HTML, a warning-free compile of the inline Python websocket clients and a parse of the workflow YAML, menu JSON and GUI SVGs, all four architecture
builds, the linked-artifact hardening check,
the external-stub DLL and
`-Dexternal-stubs` builds, the byte-identical rebuild, the test-bearing-file
and SBOM checks, the unit tests and the shipped-optimization test run, both
native `test-cli` runs, the benchmark self-check, and the fuzz budget. If you add a check,
add it in both places or local runs stop predicting CI; `check_ci` fails
locally and in CI when one file has a step the other does not.

Each check is a named step, and `bash tests/check.sh <step> [step...]` runs
only those, still in gate order: `check_ci`, `fmt`, `check_shell`, `check_c`, `check_cxx`,
`check_web`, `check_scripts`, `build`, `build-x86_64`, `hardening`, `build-wasm32`, `build-wasm64`, `dll`,
`external-stubs`, `reproducible`, `check_tests`, `check_sbom`, `test`, `test-shipped`, `test-cli`, `test-cli-x86_64`, `check_bench`, `fuzz`.
`bash tests/check.sh --list` prints the names, and
`bash tests/check.sh test build` runs those two in gate
order. Every CI step calls this script by name, so the commands and the
`git ls-files` lists live in one place. An unknown name fails with the list of
known steps. The pre-pull-request run is the bare `bash tests/check.sh`, which
runs all of them.

`ZINE_FUZZ_SECONDS` sets the seconds each fuzz target runs (10 by default).
CI sets it to 60, which is why that step passes the budget as an environment
variable rather than repeating the build command.

The job takes its Zig version from `build.zig.zon` and restores `.zig-cache/`
and `zig-pkg/` from a cache keyed on a digest of `build.zig`, `build.zig.zon`,
`src/gui/web_asset_paths.zig` and `tests/requirements.txt` (plus the runner
OS and image), which pins the toolchain and the dependency set. Both paths are content addressed, so a restored entry
that no longer matches is recompiled rather than reused; a run that misses the
cache pays the full build. A second cache, keyed on every pinned package
version in its install step (`version=` for `libfltk1.3-dev`,
`shellcheck_version=` and `binutils_version=` for the gate tools), holds
`.apt-debs/`: the exact archives the job installed. The step names
`libfltk1.3-dev_1.3.8-6.1build2_amd64.deb` (the version ubuntu-24.04 shipped)
and reinstalls the saved archives on an exact hit, so a mirror outage or a
later archive rebuild cannot change the headers or gate tools under one
commit, and bumping any of the three versions misses that cache instead of
reinstalling a stale set. A miss still downloads those versions (each
SHA-512-verified in its install step) and records them for the next run.

Tests that need more than Zig are opt-in and say so in the README: the MSVC
integration suite (`tests/test_msvc_cli.sh`, needs MSVC 6.0 fixtures under
`tools/MSVC600/` and a runtime on `PATH` for WASM), the FLTK smoke tests
(`tests/fltk_smoke.sh`, needs Xvfb), and the WebSocket tests (need Python 3 and
`tests/requirements.txt`).

The browser UI has one page-level harness, `tests/gui_file_dialog.html`: it
loads `src/gui/app.js` against a stubbed WebSocket, drives the dialogs, and
prints PASS or FAIL into the page. Run it headless and read the result:

    chromium --headless --dump-dom "file://$PWD/tests/gui_file_dialog.html" | grep 'id="result"'

## Adding a test

Unit tests are Zig `test` blocks in the same file as the code they cover, and
they only run when `zig build test` can reach them from `src/test_root.zig`.
A new file therefore needs a `_ = @import("...")` line in that `comptime`
block, or its tests are silently not run. The list is not exhaustive of every
file holding tests: a file already imported by one that the root imports gets
its tests through that import (`src/win32/user32/message.zig` through
`src/win32/user32.zig`, for instance), so a new file is the case that needs the
line. Write the failing test first and watch it fail for the reason you expect,
which is also how you know the root can reach it. The gate's `check_tests`
step walks the import graph from the root and fails on any test-bearing source
it does not reach, so a forgotten import fails before the suite runs instead
of passing with the tests absent.

## Pull requests

Run `bash tests/check.sh` and let it pass before pushing. A pull request
describes what changed and how it was tested, in a few lines.

Commit subjects are lowercase `type: subject`, with the type from `fix`,
`feat`, `docs`, `test`, `refactor`, `perf`, `build`, `ci`, or `chore`. A scope
is optional and names the subsystem, as in `fix(wasm)` or `feat(gdi)`. The
subject states the change; a body explains why, when the reason is not obvious
from the diff.

Do not bump the version in `build.zig.zon` or `src/version.zig`. The build fails
if those two disagree, and releases cut both together.

## Releases

A release is four things changed together: `.version` in `build.zig.zon`,
`pub const string` in `src/version.zig` (which `--version` prints on native,
WASI, and `zine-host`), the release notes in the README's "Releases and
upgrades" section, and a `v<version>` tag on the release commit. The `comptime`
check in `build.zig` fails the build when the first two disagree, so a
half-applied bump cannot ship. The tag is what makes the notes immutable: past
that point the heading is read-only history, and a mistake is corrected by a
later release, not by editing the old one.

Publish a GitHub Release for that tag to trigger CI. The workflow checks the
tag against the package version and packages both static Linux executables
after the hardening check. Once the full gate passes, the publish job attaches
the two archives and `SHA256SUMS` to the release. Each archive contains
`bin/zine`, the licenses and the CycloneDX SBOM. Confirm all three assets
are present with `gh release view v<version>`.

Until then, user-facing changes accumulate under the README's `### Unreleased`
heading, grouped by impact: breaking changes with the migration step first,
then security fixes, added, and fixed, in that order, with a single heading per
group. A commit that changes behavior a guest or
a host operator can observe belongs in one of those groups, however small.
When the version is cut, rename that heading to `### <version> (<date>)` and
start a fresh empty `### Unreleased` above it. Never edit the notes of a version
that has already been published, and never move a published tag: 0.2.0 shipped
without one, so the README tells a reader how to identify it without a tag.

`0.x` means no compatibility promise between versions: the guest ABI, the CLI
flags, the environment variables, and the virtual filesystem behavior can all
change in any release. A change that would break a consumer gets a minor bump
and a migration line, not a patch.

`AGENTS.md` holds the project rules that apply to any change: the 0.17.1
toolchain, image base `0x70000000` for native executables, `w32cc.WINAPI` for
Win32 stubs, guest pointers translated in the thunk layer rather than in stubs,
and the rule that stubs return the documented failure value and set last error
instead of propagating Zig errors. Read it before editing `src/win32/`,
`src/x86/`, or `src/loader/`.
