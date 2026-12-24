# Win32 DLL API Coverage

> **Interactive Explorer:** Search, filter, and inspect all 37 DLLs and 2,082 exported Win32 symbols in the Windows 2000-themed web explorer at [maci0.github.io/zine](https://maci0.github.io/zine/) ([`docs/index.html`](index.html)).

This document indexes the 37 embedded Win32 stub modules under `src/win32/` and their standalone x86-windows DLL counterparts under `src/dll/`. Each DLL row links to its per-DLL reference under `docs/dlls/`, listing every exported function and its implementation status.

Counts below are measured directly from `addBuiltinExport*` / `addBuiltinDataExport` registrations and function implementations in `src/win32/`. Note that:
- `mfc42` registers 41 ordinal exports in a loop.
- COM-heavy modules (`ddraw`, `d3d7`, `d3d8`, `dinput`, `dinput8`, `dsound`, `ole32`) expose few flat DLL entry points because most methods live on COM vtables (see [DX_VTABLES.md](DX_VTABLES.md)).
- `d3d7` is reached through `ddraw`'s `QueryInterface` and `display_surface.zig` is shared state between `ddraw` and `d3d7`; neither is a standalone DLL module.
- `mpr` has no standalone `src/dll/` build (`-Dexternal-stubs` produces 36 DLLs).
- `mspdb60` is registered on WASM only; the other 36 modules are registered on every target (Linux x86/x86_64, macOS aarch64/x86_64, and WASI wasm32/wasm64).

## Summary

- **Embedded DLL modules:** 37 (36 on native Linux & macOS, 37 on WASM)
- **Standalone DLL builds (`-Ddll=all`):** 36 (all except `mpr`)
- **Total exported symbols:** 2082 (Full: 214, Partial: 1029, Stub / No-op: 824, Data: 15; includes 12 variadic `VA` and 9 `__thiscall` exports)

## Per-DLL Coverage

| DLL | Category | Exports | Data | VA | Thiscall | Full | Partial | Stub / No-op | Standalone DLL | Notes |
|-----|----------|--------:|-----:|---:|---------:|-----:|--------:|-------------:|:--------------:|-------|
| [`user32.dll`](dlls/user32.md) | UI | 409 | 0 | 2 | 0 | 2 | 235 | 172 | Yes | Windows, messages, menus, dialogs, controls, clipboard, timers, `wsprintfA/W` |
| [`kernel32.dll`](dlls/kernel32.md) | Kernel | 392 | 0 | 0 | 0 | 57 | 241 | 94 | Yes | Files, heap, VirtualAlloc, threads, sync, modules, console, time, NLS |
| [`msvcrt.dll`](dlls/msvcrt.md) | CRT | 358 | 13 | 10 | 0 | 71 | 230 | 44 | Yes | stdio, printf/scanf, malloc/free, string, math, process/spawn, `_iob`/`__pioinfo` |
| [`gdi32.dll`](dlls/gdi32.md) | Graphics | 151 | 0 | 0 | 0 | 18 | 64 | 69 | Yes | DCs, bitmaps, pens, brushes, fonts, text metrics, Blt, palettes |
| [`advapi32.dll`](dlls/advapi32.md) | Security / Reg | 83 | 0 | 0 | 0 | 1 | 42 | 40 | Yes | Registry (`Reg*`, TOML-backed config), Crypto/RNG, security descriptors |
| [`ws2_32.dll`](dlls/ws2_32.md) | Networking | 76 | 0 | 0 | 0 | 8 | 54 | 14 | Yes | Winsock 2 (raw Linux sockets on Linux; stubbed on WASM/macOS) |
| [`winmm.dll`](dlls/winmm.md) | Multimedia | 66 | 0 | 0 | 0 | 11 | 12 | 43 | Yes | `timeGetTime`, waveOut, MIDI, joystick, mmio |
| [`wsock32.dll`](dlls/wsock32.md) | Networking | 62 | 0 | 0 | 0 | 8 | 54 | 0 | Yes | Winsock 1.1 forwarding to `ws2_32` |
| [`mss32.dll`](dlls/mss32.md) | Audio | 51 | 0 | 0 | 0 | 0 | 0 | 51 | Yes | Miles Sound System (AIL) |
| [`shlwapi.dll`](dlls/shlwapi.md) | Shell Utils | 50 | 0 | 0 | 0 | 20 | 12 | 18 | Yes | Path and string helpers |
| [`mfc42.dll`](dlls/mfc42.md) | MFC 4.2 | 41 | 0 | 0 | 0 | 0 | 0 | 41 | Yes | 41 ordinal stubs registered dynamically |
| [`msvcp60.dll`](dlls/msvcp60.md) | C++6 CRT | 39 | 2 | 0 | 9 | 0 | 15 | 22 | Yes | `ostrstream` inserters (thiscall members + cdecl free inserters) |
| [`comctl32.dll`](dlls/comctl32.md) | UI Controls | 39 | 0 | 0 | 0 | 0 | 11 | 28 | Yes | ListView, TreeView, Tab, Header, Toolbar, ImageList |
| [`shell32.dll`](dlls/shell32.md) | Shell | 38 | 0 | 0 | 0 | 1 | 6 | 31 | Yes | `ShellExecute`, `SHGetSpecialFolderPath`, drag-and-drop |
| [`ole32.dll`](dlls/ole32.md) | OLE / COM | 31 | 0 | 0 | 0 | 1 | 3 | 27 | Yes | `CoInitialize`, `CoCreateInstance`, `CoTaskMem*`, structured storage |
| [`mpr.dll`](dlls/mpr.md) | Networking | 25 | 0 | 0 | 0 | 0 | 0 | 25 | No | WNet stubs |
| [`ntdll.dll`](dlls/ntdll.md) | Kernel | 25 | 0 | 0 | 0 | 9 | 10 | 6 | Yes | `NtQuerySystemInformation`, `Rtl*` helpers |
| [`oleaut32.dll`](dlls/oleaut32.md) | OLE Automation | 22 | 0 | 0 | 0 | 7 | 9 | 6 | Yes | `SysAllocString`, `Variant*`, `SafeArray*` |
| [`mspdb60.dll`](dlls/mspdb60.md) | MSVC PDB | 18 | 0 | 0 | 0 | 0 | 0 | 18 | Yes | WASM-only PDB stub for MSVC 6.0 |
| [`comdlg32.dll`](dlls/comdlg32.md) | Common Dialogs | 17 | 0 | 0 | 0 | 0 | 14 | 3 | Yes | File open/save, font, color, print, find dialogs |
| [`nddeapi.dll`](dlls/nddeapi.md) | NetDDE | 26 | 0 | 0 | 0 | 0 | 0 | 26 | Yes | NetDDE stubs |
| [`winspool.drv`](dlls/winspool.md) | Printing | 11 | 0 | 0 | 0 | 0 | 1 | 10 | Yes | Printer enumeration and spooler stubs |
| [`imm32.dll`](dlls/imm32.md) | IME | 10 | 0 | 0 | 0 | 0 | 0 | 10 | Yes | Input Method Editor stubs |
| [`setupapi.dll`](dlls/setupapi.md) | Devices | 8 | 0 | 0 | 0 | 0 | 0 | 8 | Yes | Device info set stubs |
| [`version.dll`](dlls/version.md) | Version Info | 6 | 0 | 0 | 0 | 0 | 4 | 2 | Yes | `GetFileVersionInfo*`, `VerQueryValue*` |
| [`cards.dll`](dlls/cards.md) | Games | 5 | 0 | 0 | 0 | 0 | 0 | 5 | Yes | Solitaire card drawing (`cdtInit`, `cdtDraw`, etc.) |
| [`ddraw.dll`](dlls/ddraw.md) | DirectX | 3 | 0 | 0 | 0 | 0 | 3 | 0 | Yes | DirectDraw 1-7 + D3D 3/7 software rasterizer via COM vtables |
| [`dsound.dll`](dlls/dsound.md) | DirectX | 3 | 0 | 0 | 0 | 0 | 3 | 0 | Yes | DirectSound primary/secondary buffer COM vtables |
| [`icmp.dll`](dlls/icmp.md) | Networking | 3 | 0 | 0 | 0 | 0 | 0 | 3 | Yes | `IcmpCreateFile`, `IcmpSendEcho`, `IcmpCloseHandle` |
| [`mag_hook.dll`](dlls/mag_hook.md) | Misc | 3 | 0 | 0 | 0 | 0 | 0 | 3 | Yes | Hook helper stubs |
| [`rpcrt4.dll`](dlls/rpcrt4.md) | RPC | 3 | 0 | 0 | 0 | 0 | 3 | 0 | Yes | `UuidCreate` (honors `ZINE_SEED`), `UuidToStringA` |
| [`rcdll.dll`](dlls/rcdll.md) | MSVC RC | 2 | 0 | 0 | 0 | 0 | 1 | 1 | Yes | Built-in resource compiler (`RC.EXE` DIALOG template builder) |
| [`vdmdbg.dll`](dlls/vdmdbg.md) | Debug | 2 | 0 | 0 | 0 | 0 | 0 | 2 | Yes | VDM debug stubs |
| [`d3d8.dll`](dlls/d3d8.md) | DirectX | 1 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `Direct3DCreate8` + Device/Texture/Surface COM vtables |
| [`dinput.dll`](dlls/dinput.md) | DirectX | 1 | 0 | 0 | 0 | 0 | 0 | 1 | Yes | `DirectInputCreateA` + Keyboard/Mouse COM vtables |
| [`dinput8.dll`](dlls/dinput8.md) | DirectX | 1 | 0 | 0 | 0 | 0 | 0 | 1 | Yes | `DirectInput8Create` + COM vtables |
| [`imagehlp.dll`](dlls/imagehlp.md) | Debug | 1 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Symbol / image helper stubs |

## Platform Parity

| Capability | Linux x86 | Linux x86_64 | macOS aarch64 / x86_64 | WASI wasm32 / wasm64 |
|------------|-----------|--------------|------------------------|----------------------|
| Guest execution | Direct native (or `--interpret`) | Compat64 `CS=0x23` (or `--interpret`) | Software interpreter (`GuestMemory`) | Software interpreter (`GuestMemory`) |
| Embedded Win32 stubs | 36 | 36 | 36 | 37 (includes `mspdb60`) |
| Web UI (HTTP + WebSocket) | Yes | Yes | Yes | No |
| Native FLTK 1.4 GUI | Optional (`-Dfltk`) | Optional (`-Dfltk`) | Optional (`-Dfltk`) | No |
| POSIX threading / `pipe` / `dup` | Yes | Yes | Yes | No (single-threaded) |
| Host sockets (`ws2_32`) | Yes | Yes | Stubbed | Stubbed |
