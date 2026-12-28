# `msimg32.dll` API coverage

- Registration module: `src/win32/msimg32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/msimg32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 3 (Full: 0, Partial: 3, Stub / No-op: 0, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `AlphaBlend` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:90` (`drawing.AlphaBlend`) |
| `GradientFill` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:109` (`drawing.GradientFill`) |
| `TransparentBlt` | stdcall | Partially implemented | `src/win32/gdi32/drawing.zig:101` (`drawing.TransparentBlt`) |
