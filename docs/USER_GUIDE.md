# Zine user guide

## Build

Use exactly [Zig 0.17.1](https://ziglang.org/download/), as the gate enforces.
Builds default to safe. Use `-Doptimize=debug` for debugging.

All non-debug builds strip debug info. Debug DWARF records absolute checkout
and toolchain library paths, so debug builds differ across checkouts. A cold
build verified that Zig 0.17.1 ignores `BUILD_PATH_PREFIX_MAP` for DWARF.
The build maps the physical checkout, symlinked `$PWD`, and toolchain library
directory for the C++ bridge with `-ffile-prefix-map`, `-fdebug-prefix-map`,
and `-fmacro-prefix-map`. Section inspection confirmed the shipped bridge
object contains neither checkout nor toolchain paths. Shipped `zine-host`
objects are also stripped.

The `reproducible` gate builds both native executables from two copies at
different paths, varying locale, timezone, and `SOURCE_DATE_EPOCH`. It
requires byte-identical installed files. Only shipped, stripped modes carry
this guarantee.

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

`-Dfltk` links the system FLTK 1.4 libraries on Linux (`x86` and `x86_64`) and
macOS (`aarch64` and `x86_64`), so they need to be installed first. On macOS,
the build probes Homebrew (`/opt/homebrew`, `/usr/local`) and MacPorts
(`/opt/local`):

```sh
brew install fltk
```

On Linux, the build probes `/usr/local/include/FL` and `/usr/include/FL`.
Install FLTK 1.4 development packages (`libfltk1.4-dev` or build FLTK 1.4.5
from source into `/usr/local`) along with the X11 dev packages:

```sh
sudo apt install libx11-dev libxext-dev libxft-dev \
    libfontconfig1-dev libxinerama-dev libxcursor-dev libxrender-dev \
    libxfixes-dev
```

For 32-bit `-Darch=x86 -Dfltk` on a 64-bit Linux host, install the matching
32-bit packages (`:i386` on Debian/Ubuntu or `lib32-fltk` on Arch).

CI installs the pinned `fltk-1.4.5-source.tar.gz` headers with its
SHA-512 verified (see `.github/workflows/ci.yml`);
an unpinned local install is fine for development, but the version the
headers declare is what a `-Dfltk` SBOM records.

`-Dhost` (the `zine-host` JIT wrapper) needs the Wasmer C API headers
(`/usr/include/wasmer.h`) and library (`-lwasmer`) plus a system `cc` on
`PATH`. These are undeclared system dependencies: no package name or version
is pinned, and the final link uses the host `cc` rather than Zig's linker
(see `build.zig`), so the installed `zine-host` is not covered by the
byte-identical-rebuild gate above.

### Third-party code

Two third-party components come from outside this repository, and each is pinned:

| Component | Version | How it arrives |
|---|---|---|
| `zig-toml` (the only Zig package dependency, MIT) | commit `4a13e49`, package `0.3.0` | `build.zig.zon` names a commit-pinned `git+https` URL with a Zig content hash; its license ships as `share/licenses/zine/zig-toml.LICENSE` |
| VanJS (MIT), embedded in the web UI | `1.6.2` global-script repackaging; SHA-256 pinned | vendored at `src/gui/van.min.js`, shipped as `share/licenses/zine/van.LICENSE` |

Two optional builds link system libraries that arrive from the host package
manager instead of a manifest, so no patch version is pinned in-tree for
Wasmer; FLTK's exact linked version is read from its headers (below):

| Component | When it is linked | Version recorded in-tree |
|---|---|---|
| FLTK 1.4 (+ X11 libraries on Linux or Cocoa framework on macOS), LGPL-2.0-or-later with a static-linking exception | `-Dfltk` | the exact version the found headers declare (`FL_MAJOR_VERSION`/`FL_MINOR_VERSION`/`FL_PATCH_VERSION`), read at configure; CI pins `1.4.5` |
| Wasmer C API (`-lwasmer`, `/usr/include/wasmer.h`) plus a system `cc`, MIT | `-Dhost` | the exact version the preflighted header declares (`WASMER_VERSION_MAJOR`/`WASMER_VERSION_MINOR`/`WASMER_VERSION_PATCH`), read at configure; a header without the triple fails configure |

`zig build sbom` writes a CycloneDX 1.5 inventory of the pinned components
(plus zine itself) to `zig-out/share/zine/sbom/zine.cdx.json`, and every
install ships it; a `-Dfltk` or `-Dhost` build lists the system library it
links as well, so the inventory never describes a component the artifact does
not contain. The build re-checks the `zig-toml` commit and version in the
inventory against `build.zig.zon` (including its Zig content hash, carried
as the `zine:zigContentHash` property: a multihash, not a SHA-256), and the
`websocket-client` and `PyYAML` pins and both hashes of each against
`tests/requirements.txt`, and fails if they have drifted,
so the list cannot describe a dependency the build no longer uses. It also
hashes the vendored `van.min.js` and fails if the digest is not the one
recorded in `build.zig`, so the copy that ships is the one that was reviewed.
The gate's `check_sbom` step then validates the generated document itself
(valid CycloneDX, every `dependsOn` ref resolving, no `NOASSERTION` license,
each pin still matching the manifest it transcribes, and the `-Dfltk`/`-Dhost`
system entries naming the exact header versions when those headers are
present), so a malformed inventory cannot install silently either.
Upgrading a component is a deliberate edit of its pin and of the inventory
together. Dependabot (`.github/dependabot.yml`) watches the SHA-pinned
GitHub actions and the pip pins above and opens review PRs for them; an
action bump changes only the pinned SHA, a pip bump still needs its hashes
re-derived from PyPI before the PR is merged.
CI's third-party actions are pinned by commit SHA and the gate's
`bun` and `python3` are version-checked exactly (the Zig pin above them),
so a moving tag cannot change the toolchain under a commit either;
`shellcheck` and `readelf` (binutils) are likewise pinned exactly, installed
in CI from SHA-512-verified `.deb` archives and version-checked by the gate
against the `version=` lines of that install step.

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

The archive must match its line in the release's `SHA256SUMS`. The new binary
replaces the old one in a single rename, and the old one stays as `<path>.prev`:
move it back to undo the update. On any failure the installed file is untouched.
Requests go to GitHub over HTTPS only. Set `GITHUB_TOKEN` if GitHub's rate limit
refuses the lookup; it is sent to `api.github.com` only.

The exit status is 0 when the check or update succeeded or nothing newer exists,
1 on failure, and 2 for a usage error. A `-Dfltk` build refuses to update, since
releases have no FLTK window. The WASM builds have no `update` command. A guest
program called `update` runs as `zine -- update` or `zine ./update`.

## Runtime diagnostics

Set native and WASI diagnostics through environment variables without rebuilding.
Startup reads log level, tracing, and profiling. The first diagnostic caches
color detection. Pass WASI variables through the runtime's environment options, for example
`wasmtime run --env ZINE_LOG_LEVEL=warn zig-out/bin/zine.wasm32.wasm --version`.

| Variable | Values and default |
|---|---|
| `ZINE_LOG_LEVEL` | `fatal`, `error` (alias `err`), `warn`, `info`, `trace`; default `trace` |
| `ZINE_TRACE` | Any value, including empty, enables API tracing; unset disables it |
| `ZINE_TRACE_INSN` | Any value, including empty, enables instruction tracing; unset disables it |
| `ZINE_PROFILE` | Any value, including empty, enables profiling; unset disables it |
| `ZINE_WEB_HOST` | IPv4 or IPv6 literal the native web UI binds; default `127.0.0.1` |
| `ZINE_WEB_PORT` | Native web UI port, 1-65535; default `1995` |
| `ZINE_VIRTUAL_CLOCK_NS` | Nanoseconds since the Unix epoch that the first guest clock read returns; unset uses the host clock |
| `ZINE_CLOCK_STEP_NS` | Nanoseconds the virtual clock advances per read, default `1000000`; requires `ZINE_VIRTUAL_CLOCK_NS` |
| `ZINE_CWD` | Absolute POSIX path used as the guest working directory, at most 1021 bytes; unset uses the current directory (`.` on WASI) |
| `ZINE_SEED` | Unsigned integer seed (decimal or `0x`-prefixed) for guest-visible randomness (`UuidCreate`); unset keeps host secure randomness |
| `NO_COLOR` | Any value disables native diagnostic colors; WASI never emits colors |

`ZINE_LOG_LEVEL` filters structured diagnostics on stderr. The default does not
itself enable API or instruction tracing. Values are case-sensitive; empty or
unknown log levels exit with status 2 and list the accepted values before guest
loading. `ZINE_LOG_LEVEL=warn ./zig-out/bin/zine.x86 --version` checks startup
validation without running a guest. `zine --quiet` (also `-q`) raises the level
to `warn` for the rest of the run and wins over `ZINE_LOG_LEVEL`, so a script can
quiet a noisy environment without rewriting it.

The host home directory is redacted from every diagnostic before it reaches
stderr, so a trace pasted into a bug report does not carry the local account
name. Only that prefix changes: `CreateFileA('/home/jane/notes.txt')` is
recorded as `CreateFileA('/~/notes.txt')`, and the `Z:\home\jane\...` form the
guest sees is redacted the same way. A run whose environment has neither `HOME`
nor `USERPROFILE` records paths unchanged.

Environment lookups add a second rule: `USER`, `USERNAME`, `LOGNAME`, and
`EMAIL` record `<redacted>` in place of the value, because those carry the
account name bare rather than inside a path. `getenv('PATH')` and every other
variable still record their value, so the trace stays useful for module
resolution.

`ZINE_WEB_HOST` and `ZINE_WEB_PORT` are read and validated at startup, before
the guest loads, and the startup log line and banner print the resolved URL.
An empty or malformed value exits with status 2 instead of falling back to the
default; two concurrent runs therefore need distinct ports:

```sh
ZINE_WEB_PORT=3000 ./zig-out/bin/zine.x86_64 drive_c/myapp/app.exe
```

The default binds loopback only. A non-loopback `ZINE_WEB_HOST` exposes the
emulator's screen and accepts synthetic input from the network, so it logs a
warning and restricts the accepted WebSocket origins to that address.

`ZINE_VIRTUAL_CLOCK_NS` replaces the host clock the guest reads through
`GetTickCount`, `GetSystemTime`, `QueryPerformanceCounter`, `time`, and the
rest, with a cursor that starts at the given number of nanoseconds since the
Unix epoch and advances by `ZINE_CLOCK_STEP_NS` on every read. A guest wait
(`Sleep`, `SleepEx`, `WaitForSingleObject`, `select`, a Win32 timer) advances
that cursor by the duration it asked for instead of blocking the host, as does
a host-waiting poll (the empty `GetMessage` queue, a modal dialog or file
dialog awaiting the frontend, the context menu, frame pacing), so a replay
reaches the same clock values without spending the run's worth of real time in
sleeps:

```sh
ZINE_VIRTUAL_CLOCK_NS=1700000000000000000 ./zig-out/bin/zine.x86_64 drive_c/myapp/app.exe
```

Emulator instrumentation (log timestamps, the profiler) always reads the host
clock, so simulated time never distorts the measurements of the run itself.
The identifiers the guest reads are emulated too: `GetCurrentProcessId` and
`GetCurrentThreadId` report a fixed process id and a per-thread id taken from
the thread registry in creation order, never the host's pid or pthread ids,
which differ on every run and on every backend. `ZINE_CLOCK_STEP_NS` without
`ZINE_VIRTUAL_CLOCK_NS` exits with status 2, as does a negative or malformed
value for either variable. The clock covers time only: file contents, network
results, and OS thread interleaving still come from the host, so a replay is
byte-for-byte reproducible only for a guest whose behavior does not depend on
them.

`ZINE_SEED` seeds the one stream behind guest-visible randomness
(`UuidCreate`, `CryptGenRandom`, `rand`). With it set, successive draws are the replay of that seed's
stream; unset, draws keep the host's secure randomness. A malformed value
exits with status 2 rather than falling back to a guessed stream. Together,
`ZINE_VIRTUAL_CLOCK_NS` and `ZINE_SEED` are the single seed a replay is
restarted from: the first line of a seeded run logs both, so the seed to
replay from is on the failure's own output. File metadata follows the same
rule: under a virtual clock the stamps a guest reads (`GetFileTime`,
`FindFirstFile`, `GetFileInformationByHandle`) come from the simulated
clock and the file index is a fixed constant, never the host's atime, ctime,
or inode, which change between runs.

`ZINE_CWD` is how a WASI runtime tells the build where the guest should run,
since WASI has no `realpath`. It must be an absolute POSIX path; a relative or
empty value exits with status 2 instead of silently running the guest in `.`.
The native build reads it too: a guest that starts a program in a directory
names it with this variable, so `drive_c/` stays where the first one found it.

## Build options

| Flag | Purpose |
|---|---|
| `-Darch=x86\|x86_64\|aarch64\|wasm32\|wasm64` | Target architecture (default: `x86` on Linux, host arch on macOS) |
| `-Dos=macos` | Override target OS to macOS (e.g. `-Darch=x86_64 -Dos=macos`) |
| `-Dall` | Build all Linux and WASI architectures |
| `-Doptimize=debug\|safe\|fast\|small` | Optimization mode (default: safe) |
| `-Dfltk` | Enable native FLTK GUI backend (Linux x86/x86_64 and macOS) |
| `-Djit_host` | Enable JIT host imports for WASM builds |
| `-Dexternal-stubs` | Load Win32 stubs from DLLs instead of embedding |
| `-Ddll=<name>\|all` | Build Windows DLL stubs as shared libraries |
| `-Dhost` | Build zine-host (wasmer-based WASM runner, see [Build](#build) for its undeclared system dependencies) |

## Testing

The unit suite runs with Zig alone. The optional MSVC integration suite requires
an existing MSVC 6.0 installation at `tools/MSVC600/`, including `VC98/Bin`,
`VC98/Include`, `VC98/Lib`, and `Common/`. These proprietary fixtures are not
included in a clone. The script builds the selected interpreter automatically;
WASM execution also requires the selected runtime on `PATH`. WebSocket tests
require pinned Bun (`.bun-version`).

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

CI has no fixtures, so these suites are not part of `tests/check.sh`. With the
fixtures in place, run them in one go before a pull request that touches the
loader, the Win32 stubs, or the x86 core:

```sh
# MSVC suite (native, native64, interpret) and FLTK smoke on a private Xvfb
bash tests/fixture_check.sh
```

### Fuzzing the PE parsers

`zig build fuzz` mutates the seed corpora of its 31 targets (the menu, dialog,
icon, and PE header parsers, the string-table, resource-directory,
export-directory, and import-descriptor walks, the batch script interpreter, the `.rc` resource
compiler, the x86 instruction decoder and JIT translator, PE icon extraction, printf formatting
including its wide variant, path handling, relocations, the WebSocket frame
parser, text conversion including code-page conversion, config origin, INI parsing, the WAV files of PlaySound, JSON escaping, MSVC name
demangling, the web UI static-asset path gate, date/time formatting, INI writing, registry lookup, the JIT block compiler, and the release archive of `zine update`; the
list is the `targets` array in `src/fuzz_main.zig`) and feeds every input to
the parser under Zig's safety checks.
A failing input is written to `zig-out/fuzz/<target>-<n>.bin`; minimize it, fix
the cause, and add its bytes to the `seeds` array of that target's harness in
`src/fuzz/`.

```sh
zig build fuzz -Dfuzz-seconds=30            # per target
zig build fuzz -Dfuzz-seconds=30 -- menu.bin pe.exe   # also replay captured files
```

The harnesses assert the parser's output contract, not just absence of
crashes: a menu that parses must render as a valid JSON menu object, a
successful `PEParser.parse` must place its headers inside the file, and a
resource or export lookup that resolves must hand back bytes the mapped image
actually holds, the same way twice.
A compiled `.rc` script must emit a `.res` image whose records all fit, and
must emit the same one twice, since the `#define` table lives in the process.
A decoded instruction's length must stay inside the bytes it was given and
inside the 15-byte encoding limit, and the same bytes must decode the same
way twice.
`zig build test` replays the same seeds plus a fixed mutation sweep under
`std.testing.allocator`, so a leak or a broken contract fails the normal gate.
libFuzzer or AFL++ can drive the same harnesses by calling `harness` in
`src/fuzz/menu.zig` and `src/fuzz/pe.zig`.

The CLI gate checks the built executable's version against `build.zig.zon`,
stdout/stderr separation, help aliases, and invalid-option status. Every build
also rejects disagreement between the manifest and `src/version.zig`.
`test-cli` supports native and plain wasm32 builds; wasm64's 64-bit WASI imports
and `-Djit_host` builds require a custom runtime and are not executed by this gate.
The CLI tests ignore an inherited `ZINE_LOG_LEVEL` and set their own values when
checking log-level validation.

### Before opening a pull request

Run from the repository root on x86_64 Linux with 32-bit executable support.
Besides Zig 0.17.1, the CI checks require Bash, Git, ShellCheck, `bun` (for
`check_web` and the wasm32 WASI test runner, pinned in `.bun-version`), the exact `python3` in `.python-version` (for `check_scripts`),
`sed`, `awk`, `cmp`, `readelf`, `grep`, `diff`, and GNU coreutils
(including `timeout`, `find` and `sort`). Zig fetches the pinned TOML
dependency on the first build; no Windows fixtures are needed for these
checks, and no WASM runtime is needed either (`test-cli` covers only the
native targets in the gate; the wasm32 CLI suite needs an unpinned
`wasmtime` on `PATH`, outside the gate). One system
package is: the `check_cxx` step compiles `src/gui/fltk_bridge.cpp`, so the
FLTK 1.4 development headers have to be installed (`brew install fltk` on macOS, or FLTK 1.4 headers in `/usr/local/include/FL` or `/usr/include/FL` on Linux). The headers alone are enough, because that step links nothing
and never reaches an X11 runtime. The gate exports
`LC_ALL=C` and `TZ=UTC` so its own output, and the sort order inside it, do
not follow the developer's locale, and pins `PYTHONHASHSEED=0` and
`PYTHONDONTWRITEBYTECODE=1` so Python hash order and `.pyc` mtimes do not
follow ambient process state either.

```sh
bash tests/check.sh
```

One command runs the whole gate: it names any missing tool or wrong Zig
version before starting, then runs the CI checks in order and stops at the
first failure. Build targets run sequentially to limit peak memory rather than
via `-Dall`, matching CI. Each step has a name, so you can run one on its own
while working; `bash tests/check.sh --list` prints them:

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

Named steps run in gate order, whatever order you pass them in. The
`static-analysis` job in `.github/workflows/ci.yml` runs each of them through
this script, and the script is where each one's command lives; a step added
there reaches CI without a second copy. `ZINE_FUZZ_SECONDS` sets the seconds
each fuzz target runs (10 locally, 60 in CI). `ZINE_FUZZ_SEED` selects the
mutation stream's seed, which the driver also prints on startup and on every
failure together with the case index, so a failing input can be regenerated;
a malformed value exits rather than running a different stream. The unit tests
replay the mutation sweep from the same default seed, so an input the driver
blames is one the test gate re-derives.

For the edit-test loop, use `zig build test -Dtest-filter=<substring>` above;
`-Darch` does not change the host target of unit tests. Run
`zig fmt src build.zig build.zig.zon` to fix formatting, and `zig build --help`
to list build steps and options.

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

~108K lines of Zig under `src/` (including fuzz harnesses).

See [`docs/`](README.md) for the documentation index: memory layout, JIT strategy, native execution, and Win32 API coverage. `docs/THREAT_MODEL.md` records the attack surface, trust boundaries, and known gaps. The web UI's HTTP routes and WebSocket message types are specified in [`docs/WEB_UI_PROTOCOL.md`](WEB_UI_PROTOCOL.md).
