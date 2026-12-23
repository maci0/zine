# `oleaut32.dll` API Coverage

- **Registration module:** `src/win32/oleaut32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/oleaut32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 22 (Full: 7, Partial: 9, Stub / No-op: 6, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `SysFreeString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:111` (`stubs.SysFreeString`) |
| `SysAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:122` (`stubs.SysAllocStringLen`) |
| `SysReAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:141` (`stubs.SysReAllocStringLen`) |
| `SysAllocString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:201` (`stubs.SysAllocString`) |
| `SysStringLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:186` (`stubs.SysStringLen`) |
| `SysStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:195` (`stubs.SysStringByteLen`) |
| `VariantClear` | stdcall | Partially implemented | `src/win32/ole32/com.zig:160` (`stubs.VariantClear`) |
| `VariantInit` | stdcall | Fully implemented | `src/win32/ole32/com.zig:178` (`stubs.VariantInit`) |
| `VariantChangeTypeEx` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(5)`) |
| `VariantCopyInd` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `ordinals.OLEAUT32.SysAllocString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:201` (`stubs.SysAllocString`) |
| `ordinals.OLEAUT32.SysFreeString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:111` (`stubs.SysFreeString`) |
| `ordinals.OLEAUT32.SysAllocStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig` (`stubs.SysAllocStringByteLen`) |
| `ordinals.OLEAUT32.SysAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:122` (`stubs.SysAllocStringLen`) |
| `ordinals.OLEAUT32.SysStringLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:186` (`stubs.SysStringLen`) |
| `ordinals.OLEAUT32.SysStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:195` (`stubs.SysStringByteLen`) |
| `ordinals.OLEAUT32.VariantInit` | stdcall | Fully implemented | `src/win32/ole32/com.zig:178` (`stubs.VariantInit`) |
| `ordinals.OLEAUT32.VariantClear` | stdcall | Partially implemented | `src/win32/ole32/com.zig:160` (`stubs.VariantClear`) |
| `ordinals.OLEAUT32.VariantChangeType` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(4)`) |
| `ordinals.OLEAUT32.VariantCopy` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `ordinals.OLEAUT32.VariantCopyInd` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(2)`) |
| `ordinals.OLEAUT32.SafeArrayGetElement` | stdcall | Stub | `src/win32/shared.zig` (`stub.stub_args(3)`) |
