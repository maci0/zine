# `imm32.dll` API Coverage

- **Registration module:** `src/win32/imm32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/imm32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 10 (Full: 0, Partial: 0, Stub / No-op: 10, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ImmGetContext` | stdcall | Stub | `src/win32/imm32.zig:8` (`shared.stub_args(1)`) |
| `ImmReleaseContext` | stdcall | Stub | `src/win32/imm32.zig:9` (`shared.answering(2, 1, .{})`) |
| `ImmGetCompositionStringW` | stdcall | Stub | `src/win32/imm32.zig:10` (`shared.stub_args(4)`) |
| `ImmSetCompositionWindow` | stdcall | Stub | `src/win32/imm32.zig:11` (`shared.stub_args(2)`) |
| `ImmSetCompositionFontA` | stdcall | Stub | `src/win32/imm32.zig:12` (`shared.stub_args(2)`) |
| `ImmGetVirtualKey` | stdcall | Stub | `src/win32/imm32.zig:13` (`shared.stub_args(1)`) |
| `ImmNotifyIME` | stdcall | Stub | `src/win32/imm32.zig:14` (`shared.stub_args(4)`) |
| `ImmGetCompositionWindow` | stdcall | Stub | `src/win32/imm32.zig:15` (`shared.stub_args(2)`) |
| `ImmAssociateContext` | stdcall | Stub | `src/win32/imm32.zig:16` (`shared.stub_args(2)`) |
| `ImmGetDefaultIMEWnd` | stdcall | Stub | `src/win32/imm32.zig:17` (`shared.stub_args(1)`) |
