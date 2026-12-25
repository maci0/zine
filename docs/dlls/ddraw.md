# `ddraw.dll` API coverage

- Registration module: `src/win32/ddraw.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/ddraw_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 3 (Full: 0, Partial: 3, Stub / No-op: 0, Data: 0)

Guests reach most of this DLL through COM vtables, not flat exports. See [DX_VTABLES.md](../DX_VTABLES.md).

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `DirectDrawCreate` | stdcall | Partially implemented | `src/win32/ddraw.zig:1349` (`stub_DirectDrawCreate`) |
| `DirectDrawCreateEx` | stdcall | Partially implemented | `src/win32/ddraw.zig:1359` (`stub_DirectDrawCreateEx`) |
| `DirectDrawEnumerateExA` | stdcall | Partially implemented | `src/win32/ddraw.zig:1367` (`stub_DirectDrawEnumerateExA`) |
