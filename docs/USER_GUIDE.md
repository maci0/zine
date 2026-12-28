# Zine user guide

## Build

Use Zig 0.17.1 (`build.zig.zon`; enforced by the gate). Builds default to `safe`; use `-Doptimize=debug` for debugging.

Non-debug builds strip debug info. Debug DWARF embeds absolute checkout/toolchain paths (Zig 0.17.1 ignores `BUILD_PATH_PREFIX_MAP` for DWARF). The C++ bridge uses `-ffile-prefix-map`/`-fdebug-prefix-map`/`-fmacro-prefix-map` for the physical checkout, `$PWD`, and toolchain lib dir; shipped `zine-host` objects are stripped.

`reproducible` builds x86, x86_64, wasm32, wasm64, and stub DLLs from two checkout paths with different locale/timezone/`SOURCE_DATE_EPOCH` and requires byte-identical output (guaranteed only in shipped stripped modes).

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

`-Dfltk` links system FLTK 1.4 on Linux (`x86`, `x86_64`) and macOS (`aarch64`, `x86_64`). macOS probes Homebrew (`/opt/homebrew`, `/usr/local`) and MacPorts (`/opt/local`):

```sh
brew install fltk
```

Linux probes `/usr/local/include/FL` and `/usr/include/FL`. Install `libfltk1.4-dev` (or build FLTK 1.4.5 into `/usr/local`) plus X11 dev packages:

```sh
sudo apt install libx11-dev libxext-dev libxft-dev \
    libfontconfig1-dev libxinerama-dev libxcursor-dev libxrender-dev \
    libxfixes-dev
```

For `-Darch=x86 -Dfltk` on 64-bit Linux, install 32-bit equivalents (`:i386` on Debian/Ubuntu, `lib32-fltk` on Arch). CI builds headers from SHA-512-verified `fltk-1.4.5-source.tar.gz` (`.github/workflows/ci.yml`); `-Dfltk` SBOMs record the installed header version.

`-Dhost` (`zine-host` JIT wrapper) requires `/usr/include/wasmer.h`, `-lwasmer`, and a system `cc` on `PATH` (undeclared, unpinned system deps). Because the final link uses host `cc` (`build.zig`), `reproducible` does not cover `zine-host`.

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

`zig build sbom` writes a CycloneDX 1.5 inventory to `zig-out/share/zine/sbom/zine.cdx.json` (shipped with every install; `-Dfltk`/`-Dhost` include their linked system library).

Inventory checks:
- Build verifies `zig-toml` commit, version, and Zig content hash (`zine:zigContentHash`, a multihash) against `build.zig.zon`.
- Build verifies vendored `van.min.js` SHA-256 against `build.zig`.
- `check_sbom` validates CycloneDX schema, `dependsOn` refs, absence of `NOASSERTION` licenses, manifest pins, and `-Dfltk`/`-Dhost` header versions.

To upgrade a component, update its pin and SBOM entry together. Dependabot (`.github/dependabot.yml`) opens PRs for SHA-pinned GitHub Actions. CI pins actions by SHA and installs `shellcheck`/`binutils` from SHA-512-verified `.deb` archives; the gate enforces exact versions for `bun`, Zig, `shellcheck`, and `readelf`.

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

The archive must match `SHA256SUMS`. Replacement is an atomic rename; the previous binary stays at `<path>.prev` for rollback, and failures leave the installed file untouched. Requests use HTTPS to GitHub only; `GITHUB_TOKEN` (for rate limits) is sent only to `api.github.com`.

Exit codes: `0` (success or already current), `1` (failure), `2` (usage error). `-Dfltk` builds refuse to update (releases lack FLTK); WASM builds have no `update` command. Run a guest named `update` as `zine -- update` or `zine ./update`.

## Runtime diagnostics

Environment variables configure native and WASI runs without rebuilding (under WASI, pass via runtime env flags, e.g. `wasmtime run --env ZINE_LOG_LEVEL=warn zig-out/bin/zine.wasm32.wasm --version`).

| Variable | Values and default |
|---|---|
| `ZINE_LOG_LEVEL` | `fatal`, `error` (alias `err`), `warn`, `info`, `trace`; default `trace` |
| `ZINE_TRACE` | Any value (including empty) enables API tracing; unset disables |
| `ZINE_TRACE_INSN` | Any value enables API + instruction tracing; unset disables |
| `ZINE_PROFILE` | Any value enables profiling; unset disables |
| `ZINE_WEB_HOST` | IPv4/IPv6 literal for native web UI; default `127.0.0.1` |
| `ZINE_WEB_PORT` | Native web UI port, 1–65535; default `1995` |
| `ZINE_SANDBOX` | Any value enables `--sandbox` (Linux Landlock / macOS Seatbelt); native-only |
| `ZINE_VIRTUAL_CLOCK_NS` | Initial guest clock in ns since Unix epoch; unset uses host clock |
| `ZINE_CLOCK_STEP_NS` | Virtual clock advance per read (ns), default `1000000`; requires `ZINE_VIRTUAL_CLOCK_NS` |
| `ZINE_CWD` | Absolute POSIX guest working directory (≤1021 bytes); unset uses CWD (`.` on WASI) |
| `ZINE_SEED` | Unsigned integer seed (decimal or `0x`-hex) for guest RNG (`UuidCreate`, `CryptGenRandom`, `rand`); unset uses host CSPRNG |
| `NO_COLOR` | Any value disables native diagnostic colors (WASI never emits colors) |

`ZINE_LOG_LEVEL` is case-sensitive; invalid/empty values exit 2 before guest load. `trace` does not enable API/instruction tracing. `-q`/`--quiet` sets `warn` and overrides `ZINE_LOG_LEVEL`.

Diagnostics redact `HOME`/`USERPROFILE` to `/~/` (including `Z:\...`) and mask `USER`, `USERNAME`, `LOGNAME`, and `EMAIL` as `<redacted>`; other vars (e.g. `PATH`) print verbatim.

Invalid `ZINE_WEB_HOST`/`ZINE_WEB_PORT` exit 2. Concurrent runs need distinct ports. Non-loopback binds log a warning and restrict WebSocket origins to that address.

`ZINE_VIRTUAL_CLOCK_NS` replaces guest clocks (`GetTickCount`, `GetSystemTime`, `QueryPerformanceCounter`, `time`, etc.) with a cursor advancing by `ZINE_CLOCK_STEP_NS` per read; guest waits (`Sleep`, `SleepEx`, `WaitForSingleObject`, `select`, timers) and host-blocking polls (`GetMessage`, dialogs, context menus, frame pacing) advance the cursor instead of sleeping:

```sh
ZINE_VIRTUAL_CLOCK_NS=1700000000000000000 ./zig-out/bin/zine.x86_64 drive_c/myapp/app.exe
```

Emulator instrumentation (logs, profiler) stays on the host clock. `GetCurrentProcessId` returns a fixed PID and `GetCurrentThreadId` assigns IDs in creation order. Negative/malformed values or `ZINE_CLOCK_STEP_NS` without `ZINE_VIRTUAL_CLOCK_NS` exit 2. File contents, network results, and OS thread interleaving still come from the host.

`ZINE_SEED` seeds guest RNG (`UuidCreate`, `CryptGenRandom`, `rand`); malformed values exit 2. Startup logs both `ZINE_VIRTUAL_CLOCK_NS` and `ZINE_SEED`. Under a virtual clock, file timestamps (`GetFileTime`, `FindFirstFile`, `GetFileInformationByHandle`) use the simulated clock and file index is constant.

`ZINE_CWD` must be an absolute POSIX path (empty/relative exits 2); native also reads it so spawned children inherit the parent's `drive_c/`.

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

`zig build fuzz` mutates the seed corpora of 31 targets (`targets` in `src/fuzz_main.zig`) under Zig safety checks:

- PE data: menu, dialog, icon, PE header, string-table, resource/export/import walks, PE icon extraction, relocations;
- code: x86 decoder, JIT translator, JIT block compiler;
- scripts/settings: batch interpreter, `.rc` resource compiler, INI parse/write, registry lookup, config origin;
- text: `printf`/wide `printf`, text/code-page conversion, date/time formatting, JSON escaping, MSVC demangling;
- paths/network/files: path handling, WebSocket frame parser, web UI static-asset path gate, PlaySound WAVs, `zine update` release archives.

Failing inputs write to `zig-out/fuzz/<target>-<n>.bin`; minimize, fix, and add bytes to the target's `seeds` in `src/fuzz/`.

```sh
zig build fuzz -Dfuzz-seconds=30            # per target
zig build fuzz -Dfuzz-seconds=30 -- menu.bin pe.exe   # also replay captured files
```

Harnesses check output contracts as well as crash freedom:

- Parsed menus render valid JSON menu objects.
- `PEParser.parse` places headers inside the file.
- Resolved resource/export lookups return bytes inside the mapped image, deterministically.
- `.rc` compilation emits `.res` images whose records fit, deterministically (`#define` table is process-global).
- Decoded instruction lengths stay within input bounds and the 15-byte limit, deterministically.

`zig build test` replays these seeds plus a fixed mutation sweep under `std.testing.allocator`. libFuzzer/AFL++ can drive `harness` in `src/fuzz/menu.zig` and `src/fuzz/pe.zig`.

### CLI tests

`test-cli` checks `--version` against `build.zig.zon`, stdout/stderr separation, help aliases, and invalid-option exit codes (every build also enforces `build.zig.zon` vs `src/version.zig` agreement). It covers native and plain `wasm32` (not `wasm64` or `-Djit_host`, which need custom runtimes) and ignores inherited `ZINE_LOG_LEVEL` during log-level validation.

### Before opening a pull request

Run `bash tests/check.sh` from the repo root on x86_64 Linux with 32-bit execution support. Required tools: Zig 0.17.1, Bash, Git, ShellCheck, `bun` (`.bun-version`), `sed`, `awk`, `cmp`, `readelf`, `grep`, `diff`, `find`, `dpkg-query`, GNU coreutils (`timeout`, `sort`), and FLTK 1.4 headers (`/usr/local/include/FL`, `/usr/include/FL`, or `brew install fltk`) for `check_cxx` (compile-only, no X11 needed). No Windows fixtures or WASM runtime are required (the out-of-gate `wasm32` CLI suite needs `wasmtime`).

The gate exports `LC_ALL=C`, `TZ=UTC`, and `SOURCE_DATE_EPOCH=0` (if unset), rejects missing/mismatched tools up front, builds targets sequentially to limit memory, and stops on first failure. Run a subset by step name (`--list` prints all names; steps always run in gate order; `.github/workflows/ci.yml` delegates to `tests/check.sh`):

```sh
bash tests/check.sh fmt
bash tests/check.sh check_shell    # all tracked scripts
bash tests/check.sh check_c        # warning-free compile of tracked C sources
bash tests/check.sh check_cxx      # FLTK bridge compile-only check
bash tests/check.sh build build-x86_64 build-wasm32 build-wasm64
bash tests/check.sh hardening      # static link + non-exec stack via readelf
bash tests/check.sh check_web      # JS + inline HTML script parse via Bun.Transpiler
bash tests/check.sh dll external-stubs
bash tests/check.sh reproducible   # byte-identical rebuilds from two paths
bash tests/check.sh test
bash tests/check.sh test-cli test-cli-x86_64
bash tests/check.sh fuzz
bash tests/check.sh check_ci       # gate/ci.yml step parity
```

`ZINE_FUZZ_SECONDS` sets per-target fuzz budget (10 locally, 60 in CI). `ZINE_FUZZ_SEED` sets the mutation seed (logged at startup and on failure; malformed seeds exit instead of falling back). Unit tests replay the default seed sweep.

For fast iteration: `zig build test -Dtest-filter=<substring>` (`-Darch` is ignored), `zig fmt src build.zig build.zig.zon`, and `zig build --help`.

## Architecture

```
src/
  x86/         x86 interpreter (decoder, executor, FPU, SSE, thunks)
  loader/      PE loader, import resolution, resource parsers
  win32/       Win32 API stubs (38 embedded modules; 37 standalone DLLs)
  jit/         x86-to-WASM basic block JIT compiler
  gui/         Web UI (HTTP server + JS frontend) and FLTK native backend
  platform/    Linux/WASM platform abstraction
  main.zig     Native CLI entry point
  wasm_main.zig  WASM entry point
```

`src/` holds about 108K lines of Zig, including the fuzz harnesses.

[`docs/`](README.md) is the documentation index: memory layout, JIT strategy, native execution, and Win32 API coverage. `docs/THREAT_MODEL.md` records the attack surface, trust boundaries, and known gaps. [`docs/WEB_UI_PROTOCOL.md`](WEB_UI_PROTOCOL.md) specifies the web UI's HTTP routes and WebSocket message types.
