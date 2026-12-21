<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" alt="Zine" width="300">
  </picture>
</h1>

A Win32 PE interpreter that runs 32-bit Windows executables on Linux and in the browser. Software x86 CPU, PE loader, Win32 API compatibility layer, and GUI backends (native FLTK, and a web UI served by the
native process). Targets Win98/Win2K era applications and games.

No Windows installation, no Wine.

Supported hosts are x86/x86_64 Linux (native, incl. the 32-bit x86 target,
which needs IA32 emulation enabled on the host) and WASI runtimes
(wasm32/wasm64). The native backend is Linux-only code (`src/platform/native.zig`:
`mmap`/`MAP_32BIT`, `arch_prctl`, `/proc/self/maps`); there is no macOS,
Windows, BSD, or Alpine/musl-native claim, so do not rely on it there.

## Linux downloads

Get a statically linked build from [GitHub Releases](https://github.com/maci0/zine/releases/latest).
Choose `linux-x86_64-static` for 64-bit Linux or `linux-x86-static` for the
32-bit host build. Both run 32-bit Windows programs and include the web UI
and embedded Win32 stubs. The optional FLTK backend requires a source build.

Download the archive and `SHA256SUMS` into the same directory. For example,
to verify and run the 64-bit build of 0.13.0 on Linux, use

```sh
sha256sum --check --ignore-missing SHA256SUMS &&
  tar -xzf zine-0.13.0-linux-x86_64-static.tar.gz &&
  ./zine-0.13.0-linux-x86_64-static/bin/zine --version
```

## What works

- MSVC 6.0 toolchain: CL.EXE, LINK.EXE, RC.EXE, and NMAKE.EXE run to completion, and the
  other utilities in `docs/CLI_STATUS.md` print help or delegate as recorded there
- Unit tests run on the host with `zig build test`; the gate in `tests/check.sh` adds
  the CLI suites on native x86 and x86_64
- Integration suites need the external MSVC binaries, so their last recorded counts
  and date live in `docs/STATUS.md` as a dated baseline, not a current run
- x86 interpreter with SSE/SSE2, x87 FPU, SEH, TLS
- PE loader with import resolution, relocations, resource parsing (dialogs, menus, icons, string tables)
- 37 embedded Win32 stub modules (36 on native, plus `mspdb60` on WASM; 36 also build as standalone DLLs, all but `mpr`): kernel32, user32, gdi32, advapi32, shell32, ws2_32, comctl32, ole32, msvcrt, and more
- x86-to-WASM JIT compiler (basic block level, interleaves with interpreter)
- Web GUI with Win2K-style desktop, or native FLTK window
- Virtual filesystem rooted at `drive_c/` (guest `Z:\` and absolute POSIX paths still reach the host filesystem; see `docs/THREAT_MODEL.md`)

## Usage

```sh
# Run a Windows executable
./zig-out/bin/zine.x86 path/to/app.exe

# Place files under drive_c/ to populate the virtual C: drive
mkdir -p drive_c/myapp
cp app.exe drive_c/myapp/
./zig-out/bin/zine.x86 drive_c/myapp/app.exe
```

For runtime options and diagnostics, see the [user guide](docs/USER_GUIDE.md#runtime-diagnostics).

## Build

Install the exact version of Zig named in [build.zig.zon](build.zig.zon), then run

```sh
zig build
zig build -Darch=x86_64
zig build -Darch=wasm32
```

See [build requirements and options](docs/USER_GUIDE.md#build) for FLTK, Wasmer, and other targets.

## Testing

Run `zig build test` for unit tests or `bash tests/check.sh` for the CI gate.
See the [testing guide](docs/USER_GUIDE.md#testing) for toolchain pins and optional MSVC and FLTK fixtures.

## Releases and upgrades

See the [changelog](CHANGELOG.md) for release notes and upgrade guidance.

## Architecture

- [Documentation index](docs/README.md)
- [Implementation status](docs/STATUS.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Threat model](docs/THREAT_MODEL.md)
- [Contributing](CONTRIBUTING.md)
