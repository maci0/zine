# `imagehlp.dll` API Coverage

- **Registration module:** `src/win32/imagehlp.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/imagehlp_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 1 (Full: 0, Partial: 1, Stub / No-op: 0, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `UnDecorateSymbolName` | stdcall | Partially implemented | `src/win32/imagehlp.zig:19` (`stub_UnDecorateSymbolName`) |
