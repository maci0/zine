# `mpr.dll` API Coverage

- **Registration module:** `src/win32/mpr.zig`
- **Standalone DLL (`-Ddll=all`):** None (embedded only)
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 25 (Full: 0, Partial: 0, Stub / No-op: 25, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `WNetAddConnectionA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetAddConnection2A` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetAddConnection2W` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetAddConnection3A` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetCancelConnectionA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `WNetCancelConnection2A` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetCancelConnection2W` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetGetConnectionA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetGetConnectionW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetOpenEnumA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetOpenEnumW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetEnumResourceA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetEnumResourceW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetCloseEnum` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `WNetGetUniversalNameA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetUseConnectionA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `WNetGetNetworkInformationA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `WNetGetResourceInformationA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `WNetGetLastErrorA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetGetLastErrorW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetGetUserA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetGetProviderNameA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WNetAddConnection3W` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `WNetConnectionDialog` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `WNetDisconnectDialog` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
