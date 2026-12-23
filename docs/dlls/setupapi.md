# `setupapi.dll` API Coverage

- **Registration module:** `src/win32/setupapi.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/setupapi_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 8 (Full: 0, Partial: 0, Stub / No-op: 8, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `SetupDiGetClassDevsA` | stdcall | Stub | `src/win32/setupapi.zig:9` (`shared.failing(4, 0xFFFFFFFF)`) |
| `SetupDiGetClassDevsW` | stdcall | Stub | `src/win32/setupapi.zig:10` (`shared.failing(4, 0xFFFFFFFF)`) |
| `SetupDiEnumDeviceInfo` | stdcall | Stub | `src/win32/setupapi.zig:11` (`shared.stub_args(3)`) |
| `SetupDiGetDeviceRegistryPropertyA` | stdcall | Stub | `src/win32/setupapi.zig:12` (`shared.stub_args(7)`) |
| `SetupDiGetDeviceRegistryPropertyW` | stdcall | Stub | `src/win32/setupapi.zig:13` (`shared.stub_args(7)`) |
| `SetupDiDestroyDeviceInfoList` | stdcall | Stub | `src/win32/setupapi.zig:14` (`shared.stub_args(1)`) |
| `SetupDiEnumDeviceInterfaces` | stdcall | Stub | `src/win32/setupapi.zig:15` (`shared.stub_args(5)`) |
| `SetupDiGetDeviceInterfaceDetailA` | stdcall | Stub | `src/win32/setupapi.zig:16` (`shared.stub_args(6)`) |
