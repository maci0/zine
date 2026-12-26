# Zine user guide

## Build

Use exactly [Zig 0.17.1](https://ziglang.org/download/); the gate enforces it. Builds
default to safe mode. Use `-Doptimize=debug` for debugging.

Non-debug builds strip debug info. Debug DWARF embeds absolute checkout and toolchain
paths, and Zig 0.17.1 ignores `BUILD_PATH_PREFIX_MAP` for DWARF, so debug builds differ
between checkouts. The build compiles the C++ bridge with `-ffile-prefix-map`,
`-fdebug-prefix-map`, and `-fmacro-prefix-map` for the physical checkout, the symlinked
`$PWD`, and the toolchain library directory; its object was verified to contain neither
checkout nor toolchain paths. Shipped `zine-host` objects are also stripped.

The `reproducible` gate step builds the x86, x86_64, wasm32, and wasm64 executables and
the stub DLLs from two copies at different paths, with a different locale, timezone, and
`SOURCE_DATE_EPOCH`, and requires byte-identical output. Only the shipped, stripped
modes guarantee this.

```sh
# Default (32-bit x86 on Linux, host architecture on macOS)
zig build

# Linux or macOS with native FLTK GUI
zig build -Dfltk
zig build -Darch=x86_64 -Dfltk
zig build -Darch=x86 -Dfltk

# macOS Apple Silicon / Intel
zig build -Darch=aarch64
zig build -Darch=x86_64 -Dos=macos

# WASM target
zig build -Darch=wasm32

# All targets
zig build -Dall
```

`-Dfltk` links the system FLTK 1.4 libraries on Linux (`x86` and `x86_64`) and macOS
(`aarch64` and `x86_64`), so install them first. On macOS, the build probes Homebrew (`/opt/homebrew`, `/usr/local`) and MacPorts
(`/opt/local`):

```sh
brew install fltk
```

On Linux, the build probes `/usr/local/include/FL` and `/usr/include/FL`.
Install the FLTK 1.4 development package (`libfltk1.4-dev`), or build FLTK 1.4.5 from
source into `/usr/local`, and install the X11 dev packages:

```sh
sudo apt install libx11-dev libxext-dev libxft-dev \
    libfontconfig1-dev libxinerama-dev libxcursor-dev libxrender-dev \
    libxfixes-dev
```

For 32-bit `-Darch=x86 -Dfltk` on a 64-bit Linux host, install the matching
32-bit packages (`:i386` on Debian/Ubuntu or `lib32-fltk` on Arch).

CI installs the headers from the pinned `fltk-1.4.5-source.tar.gz` after verifying its
SHA-512 (see `.github/workflows/ci.yml`). An unpinned local install is fine for
development, but a `-Dfltk` SBOM records the version the installed headers declare.

`-Dhost` (the `zine-host` JIT wrapper) needs the Wasmer C API headers
(`/usr/include/wasmer.h`) and library (`-lwasmer`) plus a system `cc` on
`PATH`. These are undeclared system dependencies: no package name or version is pinned.
The final link uses the host `cc` rather than Zig's linker (see `build.zig`), so the
byte-identical-rebuild gate above does not cover the installed `zine-host`.

### Third-party code

Two third-party components come from outside this repository, both pinned:

| Component | Version | How it arrives |
|---|---|---|
| `zig-toml` (the only Zig package dependency, MIT) | commit `4a13e49`, package `0.3.0` | `build.zig.zon` names a commit-pinned `git+https` URL with a Zig content hash; its license ships as `share/licenses/zine/zig-toml.LICENSE` |
| VanJS (MIT), embedded in the web UI | `1.6.2` global-script repackaging; SHA-256 pinned | vendored at `src/gui/van.min.js`, shipped as `share/licenses/zine/van.LICENSE` |

Two optional builds link system libraries from the host package manager instead of a
manifest, so the tree pins no version of Wasmer or of a local FLTK. The build reads the
exact versions from their headers:

| Component | When it is linked | Version recorded in-tree |
|---|---|---|
| FLTK 1.4 (+ X11 libraries on Linux or Cocoa framework on macOS), LGPL-2.0-or-later with a static-linking exception | `-Dfltk` | the exact version the found headers declare (`FL_MAJOR_VERSION`/`FL_MINOR_VERSION`/`FL_PATCH_VERSION`), read at configure; CI pins `1.4.5` |
| Wasmer C API (`-lwasmer`, `/usr/include/wasmer.h`) plus a system `cc`, MIT | `-Dhost` | the exact version the preflighted header declares (`WASMER_VERSION_MAJOR`/`WASMER_VERSION_MINOR`/`WASMER_VERSION_PATCH`), read at configure; a header without the triple fails configure |

`zig build sbom` writes a CycloneDX 1.5 inventory of the pinned components and zine
itself to `zig-out/share/zine/sbom/zine.cdx.json`, and every install ships it. A
`-Dfltk` or `-Dhost` build also lists the system library it links, so the inventory
matches what the artifact contains.

Three checks keep the inventory correct:

- The build compares the `zig-toml` commit, version, and Zig content hash in the
  inventory with `build.zig.zon` and fails if they differ. The hash is carried as the
  `zine:zigContentHash` property; it is a multihash, not a SHA-256.
- The build hashes the vendored `van.min.js` and fails if the digest is not the one
  recorded in `build.zig`, so the copy that ships is the one that was reviewed.
- The gate's `check_sbom` step validates the generated document: valid CycloneDX, every
  `dependsOn` ref resolving, no `NOASSERTION` license, each pin still matching its
  manifest, and the `-Dfltk`/`-Dhost` system entries naming the exact header versions
  when those headers are present.

To upgrade a component, edit its pin and the inventory together. Dependabot
(`.github/dependabot.yml`) watches the SHA-pinned GitHub actions and opens review PRs
for them; an action bump changes only the pinned SHA.

A moving tag cannot change the toolchain under a commit. CI pins its third-party actions
by commit SHA, and the gate checks the exact versions of `bun`, Zig, `shellcheck`, and
`readelf` (binutils). CI installs the last two from SHA-512-verified `.deb` archives, and
the gate compares them with the `version=` lines of that install step.

## Usage

```sh
# Run a Windows executable
./zig-out/bin/zine.x86 path/to/app.exe

# Place files under drive_c/ to populate the virtual C: drive
mkdir -p drive_c/myapp
cp app.exe drive_c/myapp/
./zig-out/bin/zine.x86 drive_c/myapp/app.exe
```

### Updating

`zine update` (alias `zine upgrade`) replaces the running executable with the
latest GitHub release for its platform.

```sh
zine update --check     # print the page of the latest release, install nothing
zine update             # install it
zine -o json update -c  # the same report as one JSON document
```

The archive must match its line in the release's `SHA256SUMS`. The new binary replaces
the old one in a single rename, and the old one stays at `<path>.prev`; move it back to
undo the update. If anything fails, the installed file is untouched. Requests go only to
GitHub, over HTTPS. Set `GITHUB_TOKEN` if GitHub's rate limit refuses the lookup; it is
sent only to `api.github.com`.

The exit status is `0` when the check or update succeeded or nothing newer exists, `1` on
failure, and `2` for a usage error. A `-Dfltk` build refuses to update because releases
have no FLTK window. WASM builds have no `update` command. Run a guest named `update` as
`zine -- update` or `zine ./update`.

## Runtime diagnostics

Environment variables control native and WASI diagnostics without a rebuild. Startup
reads the log level, tracing, and profiling settings, and the first diagnostic decides
whether to use color. Under WASI, pass the variables through the runtime's environment
options, for example
`wasmtime run --env ZINE_LOG_LEVEL=warn zig-out/bin/zine.wasm32.wasm --version`.

| Variable | Values and default |
|---|---|
| `ZINE_LOG_LEVEL` | `fatal`, `error` (alias `err`), `warn`, `info`, `trace`; default `trace` |
| `ZINE_TRACE` | Any value, including empty, enables API tracing; unset disables it |
| `ZINE_TRACE_INSN` | Any value, including empty, enables API and instruction tracing; unset disables it |
| `ZINE_PROFILE` | Any value, including empty, enables profiling; unset disables it |
| `ZINE_WEB_HOST` | IPv4 or IPv6 literal the native web UI binds; default `127.0.0.1` |
| `ZINE_WEB_PORT` | Native web UI port, 1-65535; default `1995` |
| `ZINE_VIRTUAL_CLOCK_NS` | Nanoseconds since the Unix epoch that the first guest clock read returns; unset uses the host clock |
| `ZINE_CLOCK_STEP_NS` | Nanoseconds the virtual clock advances per read, default `1000000`; requires `ZINE_VIRTUAL_CLOCK_NS` |
| `ZINE_CWD` | Absolute POSIX path used as the guest working directory, at most 1021 bytes; unset uses the current directory (`.` on WASI) |
| `ZINE_SEED` | Unsigned integer seed (decimal or `0x`-prefixed) for guest-visible randomness (`UuidCreate`); unset keeps host secure randomness |
| `NO_COLOR` | Any value disables native diagnostic colors; WASI never emits colors |

`ZINE_LOG_LEVEL` filters the diagnostics on stderr. Its values are case-sensitive. An
empty or unknown value exits with status 2 before the guest loads and lists the accepted
values. The default level, `trace`, does not itself enable API or instruction tracing.
`zine -q`/`--quiet` sets the level to `warn` and overrides `ZINE_LOG_LEVEL`.

Diagnostics hide the account name. The host home directory (`HOME`/`USERPROFILE`) becomes
`/~/`, also in the matching `Z:\...` form, and environment lookups of `USER`, `USERNAME`,
`LOGNAME`, and `EMAIL` print `<redacted>`. Other variables (e.g. `PATH`) print verbatim.

`ZINE_WEB_HOST` and `ZINE_WEB_PORT` are validated at startup, and an empty or malformed
value exits with status 2. Concurrent runs need distinct ports. The default binds
loopback. A non-loopback host logs a warning and restricts the accepted WebSocket origins
to that address.

`ZINE_VIRTUAL_CLOCK_NS` replaces the clocks the guest reads (`GetTickCount`,
`GetSystemTime`, `QueryPerformanceCounter`, `time`, etc.) with a cursor. It starts at the
given number of nanoseconds since the Unix epoch and advances by `ZINE_CLOCK_STEP_NS` on
every read. Guest waits (`Sleep`, `SleepEx`, `WaitForSingleObject`, `select`, Win32
timers) and polls that wait for the host (`GetMessage`, modal/file dialogs, context menu,
frame pacing) advance the cursor instead of blocking:

```sh
ZINE_VIRTUAL_CLOCK_NS=1700000000000000000 ./zig-out/bin/zine.x86_64 drive_c/myapp/app.exe
```

Emulator instrumentation (log timestamps, the profiler) stays on the host clock.
`GetCurrentProcessId` reports a fixed process ID and `GetCurrentThreadId` a per-thread ID
assigned in creation order. `ZINE_CLOCK_STEP_NS` without `ZINE_VIRTUAL_CLOCK_NS` exits
with status 2, as does a negative or malformed value. File contents, network results, and
OS thread interleaving still come from the host.

`ZINE_SEED` seeds the randomness the guest sees (`UuidCreate`, `CryptGenRandom`, `rand`).
Unset keeps the host's secure randomness, and a malformed value exits with status 2. The
first line of a seeded run logs both `ZINE_VIRTUAL_CLOCK_NS` and `ZINE_SEED`. Under a
virtual clock, file timestamps (`GetFileTime`, `FindFirstFile`,
`GetFileInformationByHandle`) come from the simulated clock and the file index is a
constant.

`ZINE_CWD` sets the guest working directory on WASI and native. It must be an absolute
POSIX path; an empty or relative value exits with status 2. Native reads it too, so that a
spawned child keeps the `drive_c/` of its parent.

## Build options

| Flag | Purpose |
|---|---|
| `-Darch=x86\|x86_64\|aarch64\|wasm32\|wasm64` | Target architecture (default: `x86` on x86/x86_64 Linux, host arch on aarch64 Linux and macOS) |
| `-Dos=linux\|macos` | Override target OS (e.g. `-Darch=aarch64 -Dos=linux`, `-Darch=x86_64 -Dos=macos`) |
| `-Dall` | Build all Linux and WASI architectures |
| `-Doptimize=debug\|safe\|fast\|small` | Optimization mode (default: safe) |
| `-Dfltk` | Enable native FLTK GUI backend (Linux x86/x86_64/aarch64 and macOS) |
| `-Djit_host` | Enable JIT host imports for WASM builds |
| `-Dexternal-stubs` | Load Win32 stubs from DLLs instead of embedding |
| `-Ddll=<name>\|all` | Build Windows DLL stubs as shared libraries |
| `-Dhost` | Build zine-host (wasmer-based WASM runner, see [Build](#build) for its undeclared system dependencies) |

Four more options serve narrower cases. `-Dbrowser_ui` adds the browser host imports to a
WASM build, `-Dtest-filter` and `-Dfuzz-seconds` control the test and fuzz steps, and
`-Dshipped-optimize` selects the mode of the shipped-mode tests. `zig build --help` lists
every option.

## Testing

The unit suite runs with Zig alone. The optional MSVC integration suite needs an existing
MSVC 6.0 installation at `tools/MSVC600/`, including `VC98/Bin`, `VC98/Include`,
`VC98/Lib`, and `Common/`. A clone does not include these proprietary fixtures. The script
builds the selected interpreter itself. Running it on WASM also needs the selected runtime
on `PATH`, and its WebSocket tests need the pinned Bun (`.bun-version`).

```sh
# Unit tests (no Windows binaries or GUI dependencies needed)
zig build test

# Focus on one module or test-name substring (debug-mode compile: the fast
# edit loop; add -Doptimize=safe to rerun it in the shipped mode)
zig build test -Dtest-filter=x86.decoder --summary all

# CLI output and exit status (no Windows binaries needed)
zig build test-cli
zig build test-cli -Darch=x86_64
zig build test-cli -Darch=wasm32  # requires wasmtime
zig build test-cli -Dhost       # also checks zine-host; requires Wasmer headers/libs

# Optional integration suite (requires MSVC fixtures described above)
./tests/test_msvc_cli.sh --native
./tests/test_msvc_cli.sh --native64
./tests/test_msvc_cli.sh --wasmtime

# FLTK smoke tests (requires Xvfb)
./tests/fltk_smoke.sh
```

CI has no fixtures, so the MSVC and FLTK suites are not part of `tests/check.sh`. If you
have the fixtures, run both suites with one command before a pull request that touches the
loader, the Win32 stubs, or the x86 core:

```sh
# MSVC suite (native, native64, interpret) and FLTK smoke on a private Xvfb
bash tests/fixture_check.sh
```

### Fuzzing the PE parsers

`zig build fuzz` mutates the seed corpora of its 31 targets and feeds every input to the
parser under Zig's safety checks. The `targets` array in `src/fuzz_main.zig` lists them.
They cover:

- PE data: the menu, dialog, icon, and PE header parsers, the string-table,
  resource-directory, export-directory, and import-descriptor walks, PE icon extraction,
  and relocations;
- code: the x86 instruction decoder, the JIT translator, and the JIT block compiler;
- scripts and settings: the batch script interpreter, the `.rc` resource compiler, INI
  parsing and writing, registry lookup, and config origin;
- text: printf formatting including its wide variant, text conversion including code-page
  conversion, date/time formatting, JSON escaping, and MSVC name demangling;
- paths, network input, and files: path handling, the WebSocket frame parser, the web UI
  static-asset path gate, the WAV files of PlaySound, and the release archive of
  `zine update`.

A failing input is written to `zig-out/fuzz/<target>-<n>.bin`. Minimize it, fix the cause,
and add its bytes to the `seeds` array of that target's harness in `src/fuzz/`.

```sh
zig build fuzz -Dfuzz-seconds=30            # per target
zig build fuzz -Dfuzz-seconds=30 -- menu.bin pe.exe   # also replay captured files
```

The harnesses check the parser's output as well as the absence of crashes:

- A menu that parses must render as a valid JSON menu object.
- A successful `PEParser.parse` must place its headers inside the file.
- A resource or export lookup that resolves must return bytes the mapped image holds, and
  the same ones twice.
- A compiled `.rc` script must emit a `.res` image whose records all fit, and the same
  image twice, since the `#define` table lives in the process.
- The length of a decoded instruction must stay inside the bytes it was given and inside
  the 15-byte encoding limit, and the same bytes must decode the same way twice.

`zig build test` replays the same seeds plus a fixed mutation sweep under
`std.testing.allocator`, so a leak or a broken contract fails the normal gate. libFuzzer
or AFL++ can drive the same harnesses by calling `harness` in `src/fuzz/menu.zig` and
`src/fuzz/pe.zig`.

### CLI tests

`test-cli` checks the built executable's version against `build.zig.zon`, stdout/stderr
separation, help aliases, and the status of invalid options. Every build also fails when
the manifest and `src/version.zig` disagree. `test-cli` supports native and plain wasm32
builds. It does not run wasm64, whose 64-bit WASI imports need a custom runtime, or
`-Djit_host` builds, which need one too. The tests ignore an inherited `ZINE_LOG_LEVEL`
and set their own values when they check log-level validation.

### Before opening a pull request

Run the gate from the repository root on x86_64 Linux with 32-bit executable support.
Besides Zig 0.17.1, it needs Bash, Git, ShellCheck, `bun` (pinned in `.bun-version`; it
runs `check_web`, `check_scripts`, `check_sbom`, and the wasm32 WASI tests), `sed`, `awk`,
`cmp`, `readelf`, `grep`, `diff`, `find`, `dpkg-query`, and GNU coreutils (including
`timeout` and `sort`). Zig fetches the pinned TOML dependency on the first build.

The gate needs no Windows fixtures and no WASM runtime: it runs `test-cli` only on the
native targets, and the wasm32 CLI suite, outside the gate, needs an unpinned `wasmtime`
on `PATH`. It does need one system package. The `check_cxx` step compiles
`src/gui/fltk_bridge.cpp`, so install the FLTK 1.4 development headers
(`brew install fltk` on macOS; `/usr/local/include/FL` or `/usr/include/FL` on Linux). The
headers alone are enough, because that step links nothing and needs no X11 runtime.

The gate exports `LC_ALL=C`, `TZ=UTC`, and `SOURCE_DATE_EPOCH` (0 unless already set), so
its output and the sort order inside it do not follow the developer's locale.

```sh
bash tests/check.sh
```

This one command runs the whole gate. It names any missing tool or wrong tool version
before starting, then runs the CI checks in order and stops at the first failure. Like CI,
it builds the targets one after another rather than with `-Dall`, which limits peak
memory. Each step has a name, so you can run one on its own while working;
`bash tests/check.sh --list` prints them:

```sh
bash tests/check.sh fmt
bash tests/check.sh check_shell    # every tracked script, not just tests/
bash tests/check.sh check_c        # warning-free compile of every tracked C source
bash tests/check.sh check_cxx      # the FLTK bridge, compiled without linking it
bash tests/check.sh build build-x86_64 build-wasm32 build-wasm64
bash tests/check.sh hardening       # static link and non-executable stack, read from the binaries
bash tests/check.sh check_web       # every tracked JavaScript file, and every inline script in tracked HTML, parses under Bun's built-in Bun.Transpiler
bash tests/check.sh dll external-stubs
bash tests/check.sh reproducible  # two builds of one source tree, byte-identical
bash tests/check.sh test
bash tests/check.sh test-cli test-cli-x86_64
bash tests/check.sh fuzz
bash tests/check.sh check_ci       # the gate step list and ci.yml agree
```

Named steps run in gate order, whatever order you pass them in. The `static-analysis` job
in `.github/workflows/ci.yml` runs each of them through this script, so each command lives
only here.

`ZINE_FUZZ_SECONDS` sets the seconds each fuzz target runs (10 locally, 60 in CI).
`ZINE_FUZZ_SEED` selects the seed of the mutation stream. The driver prints the seed on
startup, and again with the case index on every failure, so a failing input can be
regenerated. A malformed seed exits instead of running a different stream. The unit tests
replay the mutation sweep from the same default seed, so they reproduce the inputs that
fail in the driver.

For the edit-test loop, use `zig build test -Dtest-filter=<substring>` as above. `-Darch`
does not change the host target of unit tests. Run `zig fmt src build.zig build.zig.zon`
to fix formatting, and `zig build --help` to list build steps and options.

## Architecture

```
src/
  x86/         x86 interpreter (decoder, executor, FPU, SSE, thunks)
  loader/      PE loader, import resolution, resource parsers
  win32/       Win32 API stubs (37 embedded modules; 36 standalone DLLs)
  jit/         x86-to-WASM basic block JIT compiler
  gui/         Web UI (HTTP server + JS frontend) and FLTK native backend
  platform/    Linux/WASM platform abstraction
  main.zig     Native CLI entry point
  wasm_main.zig  WASM entry point
```

`src/` holds about 108K lines of Zig, including the fuzz harnesses.

[`docs/`](README.md) is the documentation index: memory layout, JIT strategy, native execution, and Win32 API coverage. `docs/THREAT_MODEL.md` records the attack surface, trust boundaries, and known gaps. [`docs/WEB_UI_PROTOCOL.md`](WEB_UI_PROTOCOL.md) specifies the web UI's HTTP routes and WebSocket message types.
