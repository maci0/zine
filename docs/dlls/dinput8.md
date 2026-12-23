# `dinput8.dll` API Coverage

- **Registration module:** `src/win32/dinput8.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/dinput8_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 1 (Full: 0, Partial: 0, Stub / No-op: 1, Data: 0)

Most functionality for this DLL is exposed through COM vtables rather than flat DLL exports. See [DX_VTABLES.md](../DX_VTABLES.md).

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `DirectInput8Create` | stdcall | Stub | `src/win32/dinput.zig:426` (`stubs.stub_DirectInput8Create`) |
