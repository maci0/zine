# `imm32.dll` API Coverage

- **Registration module:** `src/win32/imm32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/imm32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 10 (Full: 0, Partial: 0, Stub / No-op: 10, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ImmGetContext` | stdcall | Stub | `src/win32/imm32.zig:26` (`stub_ImmGetContext`) |
| `ImmReleaseContext` | stdcall | Stub | `src/win32/imm32.zig:31` (`stub_ImmReleaseContext`) |
| `ImmGetCompositionStringW` | stdcall | Stub | `src/win32/imm32.zig:36` (`stub_ImmGetCompositionStringW`) |
| `ImmSetCompositionWindow` | stdcall | Stub | `src/win32/imm32.zig:41` (`stub_ImmSetCompositionWindow`) |
| `ImmSetCompositionFontA` | stdcall | Stub | `src/win32/imm32.zig:46` (`stub_ImmSetCompositionFontA`) |
| `ImmGetVirtualKey` | stdcall | Stub | `src/win32/imm32.zig:51` (`stub_ImmGetVirtualKey`) |
| `ImmNotifyIME` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `ImmGetCompositionWindow` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ImmAssociateContext` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ImmGetDefaultIMEWnd` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
