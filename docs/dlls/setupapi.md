# `setupapi.dll` API Coverage

- **Registration module:** `src/win32/setupapi.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/setupapi_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 8 (Full: 0, Partial: 2, Stub / No-op: 6, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `SetupDiGetClassDevsA` | stdcall | Partially implemented | `src/win32/setupapi.zig:12` (`&stubInvalidHandle4`) |
| `SetupDiGetClassDevsW` | stdcall | Partially implemented | `src/win32/setupapi.zig:13` (`&stubInvalidHandle4`) |
| `SetupDiEnumDeviceInfo` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `SetupDiGetDeviceRegistryPropertyA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args7`) |
| `SetupDiGetDeviceRegistryPropertyW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args7`) |
| `SetupDiDestroyDeviceInfoList` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `SetupDiEnumDeviceInterfaces` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `SetupDiGetDeviceInterfaceDetailA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
