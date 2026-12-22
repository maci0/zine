# `ole32.dll` API Coverage

- **Registration module:** `src/win32/ole32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/ole32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 31 (Full: 0, Partial: 3, Stub / No-op: 28, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CoInitialize` | stdcall | Stub | `src/win32/ole32/com.zig:8` (`stubs.stub_CoInitialize`) |
| `CoInitializeEx` | stdcall | Stub | `src/win32/ole32/com.zig:15` (`stubs.stub_CoInitializeEx`) |
| `CoUninitialize` | stdcall | No-op fallback | `src/win32/ole32/com.zig:37` (`stubs.stub_CoUninitialize`) |
| `CoCreateInstance` | stdcall | No-op fallback | `src/win32/ole32/com.zig:42` (`stubs.stub_CoCreateInstance`) |
| `CoCreateGuid` | stdcall | Partially implemented | `src/win32/ole32/com.zig:25` (`stubs.stub_CoCreateGuid`) |
| `CoTaskMemAlloc` | stdcall | Partially implemented | `src/win32/ole32/com.zig:71` (`stubs.CoTaskMemAlloc`) |
| `CoTaskMemFree` | stdcall | Partially implemented | `src/win32/ole32/com.zig:88` (`stubs.stub_CoTaskMemFree`) |
| `DoDragDrop` | stdcall | No-op fallback | `src/win32/ole32/com.zig:95` (`stubs.stub_DoDragDrop`) |
| `StringFromCLSID` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `WriteFmtUserTypeStg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `WriteClassStg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `OleUninitialize` | stdcall | No-op fallback | `src/win32/ole32/com.zig:37` (`stubs.stub_CoUninitialize`) |
| `StgOpenStorage` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `OleRegGetUserType` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ReadClassStg` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `StgCreateDocfileOnILockBytes` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `CreateILockBytesOnHGlobal` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ReleaseStgMedium` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `OleInitialize` | stdcall | Stub | `src/win32/ole32/com.zig:8` (`stubs.stub_CoInitialize`) |
| `RegisterDragDrop` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `RevokeDragDrop` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `CoInitializeSecurity` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args9`) |
| `CoSetProxyBlanket` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `CreateStreamOnHGlobal` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `CreateItemMoniker` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `StgCreateDocfile` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `CLSIDFromString` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `CoGetInterfaceAndReleaseStream` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `CoMarshalInterThreadInterfaceInStream` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `CoGetMalloc` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `IsEqualGUID` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
