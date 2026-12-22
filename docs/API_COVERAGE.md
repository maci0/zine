# Win32 DLL API Coverage

This document tracks the 37 embedded Win32 stub modules under `src/win32/` and their standalone x86-windows DLL counterparts under `src/dll/`.

Counts below are measured directly from `addBuiltinExport*` / `addBuiltinDataExport` registrations and `Implementation status:` annotations in `src/win32/`. Note that:
- `mfc42` registers ordinal exports dynamically in a loop (counted as 1 registration call in source).
- COM-heavy modules (`ddraw`, `d3d7`, `d3d8`, `dinput`, `dinput8`, `dsound`, `ole32`) expose few flat DLL entry points because most methods live on COM vtables (see [DX_VTABLES.md](DX_VTABLES.md)).
- `d3d7` is reached through `ddraw`'s `QueryInterface` and `display_surface.zig` is shared state between `ddraw` and `d3d7`; neither is a standalone DLL module.
- `mpr` has no standalone `src/dll/` build (`-Dexternal-stubs` produces 36 DLLs).
- `mspdb60` is registered on WASM only; the other 36 modules are registered on every target (Linux x86/x86_64, macOS aarch64/x86_64, and WASI wasm32/wasm64).

## Summary

- **Embedded DLL modules:** 37 (36 on native Linux & macOS, 37 on WASM)
- **Standalone DLL builds (`-Ddll=all`):** 36 (all except `mpr`)
- **Total export registration calls:** 1,950 (including 14 data exports, 10 variadic `VA` exports, 9 `__thiscall` exports)

## Per-DLL Coverage

| DLL | Category | Exports | Data | VA | Thiscall | Full | Partial | Stub / No-op | Standalone DLL | Notes |
|-----|----------|--------:|-----:|---:|---------:|-----:|--------:|-------------:|:--------------:|-------|
| `kernel32.dll` | Kernel | 393 | 0 | 0 | 0 | 20 | 214 | 34 | Yes | Files, heap, VirtualAlloc, threads, sync, modules, console, time, NLS |
| `user32.dll` | UI | 406 | 0 | 2 | 0 | 2 | 18 | 0 | Yes | Windows, messages, menus, dialogs, controls, clipboard, timers, `wsprintfA/W` |
| `msvcrt.dll` | CRT | 295 | 12 | 8 | 0 | 29 | 132 | 9 | Yes | stdio, printf/scanf, malloc/free, string, math, process/spawn, `_iob`/`__pioinfo` |
| `gdi32.dll` | Graphics | 152 | 0 | 0 | 0 | 12 | 33 | 12 | Yes | DCs, bitmaps, pens, brushes, fonts, text metrics, Blt, palettes |
| `advapi32.dll` | Security / Reg | 83 | 0 | 0 | 0 | 0 | 26 | 16 | Yes | Registry (`Reg*`, TOML-backed config), Crypto/RNG, security descriptors |
| `ws2_32.dll` | Networking | 76 | 0 | 0 | 0 | 2 | 28 | 1 | Yes | Winsock 2 (raw Linux sockets on Linux; stubbed on WASM/macOS) |
| `winmm.dll` | Multimedia | 60 | 0 | 0 | 0 | 0 | 11 | 9 | Yes | `timeGetTime`, waveOut, MIDI, joystick, mmio |
| `wsock32.dll` | Networking | 58 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Winsock 1.1 forwarding to `ws2_32` |
| `mss32.dll` | Audio | 51 | 0 | 0 | 0 | 0 | 2 | 11 | Yes | Miles Sound System (AIL) |
| `shlwapi.dll` | Shell Utils | 50 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Path and string helpers |
| `comctl32.dll` | UI Controls | 38 | 0 | 0 | 0 | 0 | 3 | 8 | Yes | ListView, TreeView, Tab, Header, Toolbar, ImageList |
| `msvcp60.dll` | C++6 CRT | 37 | 2 | 0 | 9 | 0 | 1 | 0 | Yes | `ostrstream` inserters (thiscall members + cdecl free inserters) |
| `shell32.dll` | Shell | 37 | 0 | 0 | 0 | 0 | 3 | 8 | Yes | `ShellExecute`, `SHGetSpecialFolderPath`, drag-and-drop |
| `ole32.dll` | OLE / COM | 31 | 0 | 0 | 0 | 3 | 9 | 5 | Yes | `CoInitialize`, `CoCreateInstance`, `CoTaskMem*`, structured storage |
| `mpr.dll` | Networking | 25 | 0 | 0 | 0 | 0 | 0 | 0 | No | WNet stubs |
| `ntdll.dll` | Kernel | 24 | 0 | 0 | 0 | 2 | 9 | 5 | Yes | `NtQuerySystemInformation`, `Rtl*` helpers |
| `oleaut32.dll` | OLE Automation | 22 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `SysAllocString`, `Variant*`, `SafeArray*` |
| `mspdb60.dll` | MSVC PDB | 18 | 0 | 0 | 0 | 0 | 0 | 0 | Yes | WASM-only PDB stub for MSVC 6.0 |
| `comdlg32.dll` | Common Dialogs | 17 | 0 | 0 | 0 | 0 | 5 | 0 | Yes | File open/save, font, color, print dialogs |
| `nddeapi.dll` | NetDDE | 13 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | NetDDE stubs |
| `winspool.drv` | Printing | 11 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Printer enumeration and spooler stubs |
| `imm32.dll` | IME | 10 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Input Method Editor stubs |
| `setupapi.dll` | Devices | 8 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Device info set stubs |
| `version.dll` | Version Info | 6 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `GetFileVersionInfo*`, `VerQueryValue*` |
| `cards.dll` | Games | 5 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Solitaire card drawing (`cdtInit`, `cdtDraw`, etc.) |
| `ddraw.dll` | DirectX | 3 | 0 | 0 | 0 | 0 | 18 | 12 | Yes | DirectDraw 1–7 + D3D 3/7 software rasterizer via COM vtables |
| `dsound.dll` | DirectX | 3 | 0 | 0 | 0 | 0 | 1 | 1 | Yes | DirectSound primary/secondary buffer COM vtables |
| `icmp.dll` | Networking | 3 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `IcmpCreateFile`, `IcmpSendEcho`, `IcmpCloseHandle` |
| `mag_hook.dll` | Misc | 3 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Hook helper stubs |
| `rpcrt4.dll` | RPC | 3 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `UuidCreate` (honors `ZINE_SEED`), `UuidToStringA` |
| `rcdll.dll` | MSVC RC | 2 | 0 | 0 | 0 | 0 | 0 | 0 | Yes | Built-in resource compiler (`RC.EXE` DIALOG template builder) |
| `vdmdbg.dll` | Debug | 2 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | VDM debug stubs |
| `d3d8.dll` | DirectX | 1 | 0 | 0 | 0 | 0 | 11 | 0 | Yes | `Direct3DCreate8` + Device/Texture/Surface COM vtables |
| `dinput.dll` | DirectX | 1 | 0 | 0 | 0 | 0 | 9 | 2 | Yes | `DirectInputCreateA` + Keyboard/Mouse COM vtables |
| `dinput8.dll` | DirectX | 1 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `DirectInput8Create` + COM vtables |
| `imagehlp.dll` | Debug | 1 | 0 | 0 | 0 | 0 | 1 | 0 | Yes | Symbol / image helper stubs |
| `mfc42.dll` | MFC 4.2 | 1* | 0 | 0 | 0 | 0 | 1 | 0 | Yes | `*`Dynamic ordinal registration loop for MFC42 exports |

## Platform Parity

| Capability | Linux x86 | Linux x86_64 | macOS aarch64 / x86_64 | WASI wasm32 / wasm64 |
|------------|-----------|--------------|------------------------|----------------------|
| Guest execution | Direct native (or `--interpret`) | Compat64 `CS=0x23` (or `--interpret`) | Software interpreter (`GuestMemory`) | Software interpreter (`GuestMemory`) |
| Embedded Win32 stubs | 36 | 36 | 36 | 37 (includes `mspdb60`) |
| Web UI (HTTP + WebSocket) | Yes | Yes | Yes | No |
| Native FLTK 1.3 GUI | No | Optional (`-Dfltk`) | No | No |
| POSIX threading / `pipe` / `dup` | Yes | Yes | Yes | No (single-threaded) |
| Host sockets (`ws2_32`) | Yes | Yes | Stubbed | Stubbed |
