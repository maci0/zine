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
| `SysAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:124` (`stubs.SysAllocStringLen`) |
| `SysReAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:154` (`stubs.SysReAllocStringLen`) |
| `SysAllocString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:203` (`stubs.SysAllocString`) |
| `SysStringLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:190` (`stubs.SysStringLen`) |
| `SysStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:196` (`stubs.SysStringByteLen`) |
| `VariantClear` | stdcall | Partially implemented | `src/win32/ole32/com.zig:172` (`stubs.VariantClear`) |
| `VariantInit` | stdcall | Fully implemented | `src/win32/ole32/com.zig:184` (`stubs.VariantInit`) |
| `VariantChangeTypeEx` | stdcall | Stub | `src/win32/oleaut32.zig:22` (`failing(5, DISP_E_TYPEMISMATCH)`) |
| `VariantCopyInd` | stdcall | Stub | `src/win32/oleaut32.zig:23` (`failing(2, DISP_E_BADVARTYPE)`) |
| `ordinals.OLEAUT32.SysAllocString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:203` (`stubs.SysAllocString`) |
| `ordinals.OLEAUT32.SysFreeString` | stdcall | Partially implemented | `src/win32/ole32/com.zig:111` (`stubs.SysFreeString`) |
| `ordinals.OLEAUT32.SysAllocStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:131` (`stubs.SysAllocStringByteLen`) |
| `ordinals.OLEAUT32.SysAllocStringLen` | stdcall | Partially implemented | `src/win32/ole32/com.zig:124` (`stubs.SysAllocStringLen`) |
| `ordinals.OLEAUT32.SysStringLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:190` (`stubs.SysStringLen`) |
| `ordinals.OLEAUT32.SysStringByteLen` | stdcall | Fully implemented | `src/win32/ole32/com.zig:196` (`stubs.SysStringByteLen`) |
| `ordinals.OLEAUT32.VariantInit` | stdcall | Fully implemented | `src/win32/ole32/com.zig:184` (`stubs.VariantInit`) |
| `ordinals.OLEAUT32.VariantClear` | stdcall | Partially implemented | `src/win32/ole32/com.zig:172` (`stubs.VariantClear`) |
| `ordinals.OLEAUT32.VariantChangeType` | stdcall | Stub | `src/win32/oleaut32.zig:39` (`failing(4, DISP_E_TYPEMISMATCH)`) |
| `ordinals.OLEAUT32.VariantCopy` | stdcall | Stub | `src/win32/oleaut32.zig:40` (`failing(2, DISP_E_BADVARTYPE)`) |
| `ordinals.OLEAUT32.VariantCopyInd` | stdcall | Stub | `src/win32/oleaut32.zig:41` (`failing(2, DISP_E_BADVARTYPE)`) |
| `ordinals.OLEAUT32.SafeArrayGetElement` | stdcall | Stub | `src/win32/oleaut32.zig:42` (`failing(3, 0x80070057)`) |
