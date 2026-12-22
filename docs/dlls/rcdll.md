# `rcdll.dll` API Coverage

- **Registration module:** `src/win32/rcdll.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/rcdll_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 2 (Full: 0, Partial: 1, Stub / No-op: 1, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `RC` | stdcall | Partially implemented | `src/win32/rcdll.zig:159` (`rc_main`) |
| `Handler` | stdcall | No-op fallback | `src/win32/rcdll.zig:1521` (`rc_handler`) |
