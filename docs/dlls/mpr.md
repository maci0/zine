# `mpr.dll` API Coverage

- **Registration module:** `src/win32/mpr.zig`
- **Standalone DLL (`-Ddll=all`):** None (embedded only)
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 25 (Full: 0, Partial: 0, Stub / No-op: 25, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `WNetAddConnectionA` | stdcall | Stub | `src/win32/mpr.zig:8` (`failing(3, 1222)`) |
| `WNetAddConnection2A` | stdcall | Stub | `src/win32/mpr.zig:9` (`failing(4, 1222)`) |
| `WNetAddConnection2W` | stdcall | Stub | `src/win32/mpr.zig:10` (`failing(4, 1222)`) |
| `WNetAddConnection3A` | stdcall | Stub | `src/win32/mpr.zig:11` (`failing(5, 1222)`) |
| `WNetCancelConnectionA` | stdcall | Stub | `src/win32/mpr.zig:12` (`failing(2, 1222)`) |
| `WNetCancelConnection2A` | stdcall | Stub | `src/win32/mpr.zig:13` (`failing(3, 1222)`) |
| `WNetCancelConnection2W` | stdcall | Stub | `src/win32/mpr.zig:14` (`failing(3, 1222)`) |
| `WNetGetConnectionA` | stdcall | Stub | `src/win32/mpr.zig:15` (`failing(3, 1222)`) |
| `WNetGetConnectionW` | stdcall | Stub | `src/win32/mpr.zig:16` (`failing(3, 1222)`) |
| `WNetOpenEnumA` | stdcall | Stub | `src/win32/mpr.zig:17` (`failing(5, 1222)`) |
| `WNetOpenEnumW` | stdcall | Stub | `src/win32/mpr.zig:18` (`failing(5, 1222)`) |
| `WNetEnumResourceA` | stdcall | Stub | `src/win32/mpr.zig:19` (`failing(4, 1222)`) |
| `WNetEnumResourceW` | stdcall | Stub | `src/win32/mpr.zig:20` (`failing(4, 1222)`) |
| `WNetCloseEnum` | stdcall | Stub | `src/win32/mpr.zig:21` (`failing(1, 1222)`) |
| `WNetGetUniversalNameA` | stdcall | Stub | `src/win32/mpr.zig:22` (`failing(4, 1222)`) |
| `WNetUseConnectionA` | stdcall | Stub | `src/win32/mpr.zig:23` (`failing(8, 1222)`) |
| `WNetGetNetworkInformationA` | stdcall | Stub | `src/win32/mpr.zig:24` (`failing(2, 1222)`) |
| `WNetGetResourceInformationA` | stdcall | Stub | `src/win32/mpr.zig:25` (`failing(4, 1222)`) |
| `WNetGetLastErrorA` | stdcall | Stub | `src/win32/mpr.zig:26` (`failing(5, 1222)`) |
| `WNetGetLastErrorW` | stdcall | Stub | `src/win32/mpr.zig:27` (`failing(5, 1222)`) |
| `WNetGetUserA` | stdcall | Stub | `src/win32/mpr.zig:28` (`failing(3, 1222)`) |
| `WNetGetProviderNameA` | stdcall | Stub | `src/win32/mpr.zig:29` (`failing(3, 1222)`) |
| `WNetAddConnection3W` | stdcall | Stub | `src/win32/mpr.zig:30` (`failing(5, 1222)`) |
| `WNetConnectionDialog` | stdcall | Stub | `src/win32/mpr.zig:31` (`failing(2, 1222)`) |
| `WNetDisconnectDialog` | stdcall | Stub | `src/win32/mpr.zig:32` (`failing(2, 1222)`) |
