<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" alt="Zine" width="300">
  </picture>
</h1>

**[Interactive Win32 API Explorer](https://maci0.github.io/zine/)** · **[Architecture](docs/ARCHITECTURE.md)** · **[API Coverage](docs/API_COVERAGE.md)** · **[User Guide](docs/USER_GUIDE.md)** · **[Releases](https://github.com/maci0/zine/releases/latest)**

Zine runs Win98/Win2K-era 32-bit Windows apps and games on Linux, macOS, and in
the browser without Windows or Wine. It includes a software x86 CPU, PE loader,
Win32 stubs, native FLTK (Linux and macOS), and a web UI served by the native process.

Supported hosts: x86/x86_64 Linux, aarch64/x86_64 macOS, wasm32/wasm64 WASI.
Linux x86 runs guests directly (needs host IA32 emulation); Linux x86_64 uses
32-bit compat mode (`CS=0x23` + `MAP_32BIT`); macOS and WASI use the software
x86 interpreter with `GuestMemory` translation (`src/platform/macos.zig`,
`src/platform/wasm.zig`). Windows, BSD, and Alpine/musl-native hosts are
unsupported.

## Downloads

Get standalone builds from [GitHub Releases](https://github.com/maci0/zine/releases/latest):

- **Linux (static):** `linux-x86_64-static` (64-bit) or `linux-x86-static` (32-bit)
- **macOS (standalone, links `/usr/lib/libSystem.B.dylib` only):** `macos-aarch64-static` (Apple Silicon) or `macos-x86_64-static` (Intel)

All archives run 32-bit Windows programs with the web UI and embedded Win32
stubs. Optional FLTK (Linux x86/x86_64, macOS) requires a source build.

Download an archive and `SHA256SUMS` into the same directory, verify, and run (e.g. 0.20.0):

```sh
# Linux (x86_64)
sha256sum --check --ignore-missing SHA256SUMS &&
  tar -xzf zine-0.20.0-linux-x86_64-static.tar.gz &&
  ./zine-0.20.0-linux-x86_64-static/bin/zine --version

# macOS (Apple Silicon)
shasum -a 256 --check --ignore-missing SHA256SUMS &&
  tar -xzf zine-0.20.0-macos-aarch64-static.tar.gz &&
  ./zine-0.20.0-macos-aarch64-static/bin/zine --version
```

`zine update` (alias `upgrade`) verifies the latest archive against `SHA256SUMS`,
replaces the binary, and saves the old one as `<path>.prev`.
`zine update --check` only prints the release page.

Try the [browser demo](https://maci0.github.io/zine/#demo) (games, SQLite, C
compiler, or your own `.exe` files).

## What works

- MSVC 6.0 toolchain: CL.EXE, LINK.EXE, RC.EXE, NMAKE.EXE run to completion; other utilities documented in `docs/CLI_STATUS.md`
- Unit tests via `zig build test`; `tests/check.sh` adds native x86/x86_64 CLI suites
- Integration suites require external MSVC binaries; last recorded baseline lives in `docs/STATUS.md`
- x86 interpreter with SSE/SSE2, x87 FPU, SEH, TLS
- PE loader with import resolution, relocations, resource parsing (dialogs, menus, icons, string tables)
- 37 embedded Win32 stub modules (36 on native, plus `mspdb60` on WASM; 36 also build as standalone DLLs, all but `mpr`): kernel32, user32, gdi32, advapi32, shell32, ws2_32, comctl32, ole32, msvcrt, and more
- x86-to-WASM JIT compiler (basic block level, interleaves with interpreter)
- Web GUI with Win2K-style desktop, or native FLTK window
- DirectDraw (8/16/32 bpp), untextured/unlit software Direct3D 3/7 triangles, mixed DirectSound to web GUI; unsupported features listed in `docs/STATUS.md`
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
zig build                           # host default (x86 on Linux, host arch on macOS)
zig build -Darch=x86_64             # Linux x86_64
zig build -Darch=aarch64            # macOS Apple Silicon (aarch64-macos)
zig build -Darch=x86_64 -Dos=macos  # macOS Intel (x86_64-macos)
zig build -Darch=wasm32             # WASI wasm32
```

See [build requirements and options](docs/USER_GUIDE.md#build) for FLTK, Wasmer, and other targets.

## Testing

Run `zig build test` for unit tests or `bash tests/check.sh` for the CI gate.
See the [testing guide](docs/USER_GUIDE.md#testing) for toolchain pins and optional MSVC and FLTK fixtures.

## Releases and upgrades

See the [changelog](CHANGELOG.md) for release notes and upgrade guidance.

## Architecture

- [Documentation index](docs/README.md)
- [Win32 DLL API coverage](docs/API_COVERAGE.md)
- [Implementation status](docs/STATUS.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Threat model](docs/THREAT_MODEL.md)
- [Contributing](CONTRIBUTING.md)
