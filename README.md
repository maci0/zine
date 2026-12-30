<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-dark.svg">
    <img src="docs/logo-light.svg" alt="Zine" width="300">
  </picture>
</h1>

Zine runs 32-bit Windows apps and games from the Win98 and Win2K era on Linux, macOS, and in the browser, without Windows or Wine.

[Browser demo](https://maci0.github.io/zine/) · [Releases](https://github.com/maci0/zine/releases/latest) · [User guide](docs/USER_GUIDE.md) · [Win32 API explorer](https://maci0.github.io/zine/#overview) · [API coverage](docs/API_COVERAGE.md) · [Architecture](docs/ARCHITECTURE.md)

<a href="https://maci0.github.io/zine/"><img src="docs/screenshots/browser.png" width="824" alt="The browser demo: a Windows 2000 style desktop with a Welcome window, Minesweeper and the Plasma demo running"></a>

Zine includes a PE loader, a software x86 CPU, Win32 stubs, a web UI served by the native process, and a native FLTK UI (Linux and macOS).

## Supported hosts

| Host | How guest code runs |
|---|---|
| Linux x86 | Directly on the CPU. Needs host IA32 emulation. |
| Linux x86_64 | In 32-bit compat mode (`CS=0x23` + `MAP_32BIT`) |
| Linux aarch64 | In the software x86 interpreter, with `GuestMemory` translation (`src/platform/native.zig`) |
| macOS x86_64 | In 32-bit compat mode (LDT CS/DS/FS + Mach VM low-4GB mappings, `src/platform/macos.zig`) |
| macOS aarch64 | In the software x86 interpreter, with `GuestMemory` translation (`src/platform/macos.zig`) |
| WASI wasm32, wasm64 | In the same interpreter, with the same translation (`src/platform/wasm.zig`) |

Windows, BSD, and Alpine/musl-native hosts are unsupported.

## Downloads

Get standalone builds from [GitHub Releases](https://github.com/maci0/zine/releases/latest):

| Archive | Host |
|---|---|
| `linux-x86_64-static` | Linux, 64-bit (x86_64) |
| `linux-x86-static` | Linux, 32-bit (x86) |
| `linux-aarch64-static` | Linux, 64-bit (aarch64) |
| `macos-aarch64-static` | macOS, Apple Silicon |
| `macos-x86_64-static` | macOS, Intel |

The Linux builds are static. The macOS builds link `/usr/lib/libSystem.B.dylib` only.
All archives run 32-bit Windows programs with the web UI and embedded Win32 stubs.
Optional FLTK (Linux x86/x86_64, macOS) requires a source build.

Download an archive and `SHA256SUMS` into the same directory, verify, and run (e.g. 0.22.0):

```sh
# Linux (x86_64)
sha256sum --check --ignore-missing SHA256SUMS &&
  tar -xzf zine-0.22.0-linux-x86_64-static.tar.gz &&
  ./zine-0.22.0-linux-x86_64-static/bin/zine --version

# macOS (Apple Silicon)
shasum -a 256 --check --ignore-missing SHA256SUMS &&
  tar -xzf zine-0.22.0-macos-aarch64-static.tar.gz &&
  ./zine-0.22.0-macos-aarch64-static/bin/zine --version
```

`zine update` (alias `upgrade`) verifies the latest archive against `SHA256SUMS`, replaces the binary, and saves the old one as `<path>.prev`.
`zine update --check` only prints the release page.

## Browser demo

The [demo](https://maci0.github.io/zine/#demo) runs games, SQLite, a C compiler, or your own `.exe` files in the browser.
The native build serves the same kind of desktop at `http://127.0.0.1:1995`:

<img src="docs/screenshots/desktop.png" width="824" alt="Minesweeper, a 32-bit Windows program, in the Zine web UI on Linux: a desktop with program icons, the game window and a taskbar">

## What works

- MSVC 6.0 toolchain: CL.EXE, LINK.EXE, RC.EXE, and NMAKE.EXE run to completion. [CLI status](docs/CLI_STATUS.md) covers other utilities.
- x86 interpreter with SSE/SSE2, x87 FPU, SEH, and TLS
- x86-to-WASM JIT compiler that works on basic blocks and interleaves with the interpreter
- PE loader with import resolution, relocations, and resource parsing (dialogs, menus, icons, string tables)
- 38 embedded Win32 stub modules: kernel32, user32, gdi32, advapi32, shell32, ws2_32, comctl32, ole32, msvcrt, and more. Native builds have 37, and `mspdb60` is WASM only. 37 also build as standalone DLLs, all but `mpr`.
- Web GUI with a Win2K-style desktop, or a native FLTK window
- DirectDraw (8/16/32 bpp), untextured and unlit software Direct3D 3/7 triangles, and mixed DirectSound to the web GUI. [Implementation status](docs/STATUS.md) lists unsupported features.
- Virtual filesystem rooted at `drive_c/`

## Usage

> [!WARNING]
> Zine is not sandboxed by default: guest `Z:\` and absolute POSIX paths reach the host filesystem. Pass `--sandbox` (or `ZINE_SANDBOX=1`) to confine the process with Linux Landlock or macOS Seatbelt (`drive_c/` rw, target dir ro, network blocked; extend with `--sandbox-ro`, `--sandbox-rw`, `--sandbox-net`). See the [threat model](docs/THREAT_MODEL.md).

```sh
# Run a Windows executable
./zig-out/bin/zine.x86 path/to/app.exe

# Place files under drive_c/ to populate the virtual C: drive
mkdir -p drive_c/myapp
cp app.exe drive_c/myapp/
./zig-out/bin/zine.x86 drive_c/myapp/app.exe
```

The web UI listens on `http://127.0.0.1:1995` by default.
For runtime options and diagnostics, see the [user guide](docs/USER_GUIDE.md#runtime-diagnostics).

## Build

Install the exact version of Zig named in [build.zig.zon](build.zig.zon), then run:

```sh
zig build                           # host default (x86 on x86/x86_64 Linux, host arch on aarch64 Linux and macOS)
zig build -Darch=x86_64             # Linux x86_64
zig build -Darch=aarch64 -Dos=linux # Linux aarch64 (aarch64-linux-gnu)
zig build -Darch=aarch64            # macOS Apple Silicon (aarch64-macos), also from Linux
zig build -Darch=x86_64 -Dos=macos  # macOS Intel (x86_64-macos), also from Linux
zig build -Darch=wasm32             # WASI wasm32
```

See [build requirements and options](docs/USER_GUIDE.md#build) for FLTK, Wasmer, and other targets.

## Testing

Run `zig build test` for unit tests or `bash tests/check.sh` for the CI gate, which adds native x86/x86_64 CLI suites.
Integration suites require external MSVC binaries. [Implementation status](docs/STATUS.md) has the last recorded baseline.
See the [testing guide](docs/USER_GUIDE.md#testing) for toolchain pins and optional MSVC and FLTK fixtures.

## Releases and upgrades

See the [changelog](CHANGELOG.md) for release notes and upgrade guidance.

## Documentation

- [Documentation index](docs/README.md)
- [Win32 DLL API coverage](docs/API_COVERAGE.md)
- [Implementation status](docs/STATUS.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Threat model](docs/THREAT_MODEL.md)
- [Contributing](CONTRIBUTING.md)
