# `ole32.dll` API Coverage

- **Registration module:** `src/win32/ole32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/ole32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 31 (Full: 1, Partial: 3, Stub / No-op: 27, Data: 0)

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
| `StringFromCLSID` | stdcall | Stub | `src/win32/ole32.zig:33` (`missing(2)`) |
| `WriteFmtUserTypeStg` | stdcall | Stub | `src/win32/ole32.zig:34` (`missing(3)`) |
| `WriteClassStg` | stdcall | Stub | `src/win32/ole32.zig:35` (`missing(2)`) |
| `OleUninitialize` | stdcall | No-op fallback | `src/win32/ole32/com.zig:37` (`stubs.stub_CoUninitialize`) |
| `StgOpenStorage` | stdcall | Stub | `src/win32/ole32.zig:36` (`missing(6)`) |
| `OleRegGetUserType` | stdcall | Stub | `src/win32/ole32.zig:37` (`missing(3)`) |
| `ReadClassStg` | stdcall | Stub | `src/win32/ole32.zig:38` (`missing(2)`) |
| `StgCreateDocfileOnILockBytes` | stdcall | Stub | `src/win32/ole32.zig:39` (`missing(4)`) |
| `CreateILockBytesOnHGlobal` | stdcall | Stub | `src/win32/ole32.zig:40` (`missing(3)`) |
| `ReleaseStgMedium` | stdcall | Stub | `src/win32/ole32.zig:26` (`shared.stub_args(1)`) |
| `OleInitialize` | stdcall | Stub | `src/win32/ole32/com.zig:8` (`stubs.stub_CoInitialize`) |
| `RegisterDragDrop` | stdcall | Stub | `src/win32/ole32.zig:28` (`shared.stub_args(2)`) |
| `RevokeDragDrop` | stdcall | Stub | `src/win32/ole32.zig:29` (`shared.stub_args(1)`) |
| `CoInitializeSecurity` | stdcall | Stub | `src/win32/ole32.zig:30` (`shared.stub_args(9)`) |
| `CoSetProxyBlanket` | stdcall | Stub | `src/win32/ole32.zig:31` (`shared.stub_args(8)`) |
| `CreateStreamOnHGlobal` | stdcall | Stub | `src/win32/ole32.zig:41` (`missing(3)`) |
| `CreateItemMoniker` | stdcall | Stub | `src/win32/ole32.zig:42` (`missing(3)`) |
| `StgCreateDocfile` | stdcall | Stub | `src/win32/ole32.zig:43` (`missing(4)`) |
| `CLSIDFromString` | stdcall | Stub | `src/win32/ole32.zig:44` (`missing(2)`) |
| `CoGetInterfaceAndReleaseStream` | stdcall | Stub | `src/win32/ole32.zig:45` (`missing(3)`) |
| `CoMarshalInterThreadInterfaceInStream` | stdcall | Stub | `src/win32/ole32.zig:46` (`missing(3)`) |
| `CoGetMalloc` | stdcall | Stub | `src/win32/ole32.zig:47` (`missing(2)`) |
| `IsEqualGUID` | stdcall | Fully implemented | `src/win32/ole32.zig:58` (`IsEqualGUID`) |
