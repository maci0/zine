# `dinput8.dll` API coverage

- Registration module: `src/win32/dinput8.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/dinput8_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 1 (Full: 0, Partial: 0, Stub / No-op: 1, Data: 0)

Guests reach most of this DLL through COM vtables, not flat exports. [DX_VTABLES.md](../DX_VTABLES.md) does not list them; they are in `src/win32/dinput.zig`.

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `DirectInput8Create` | stdcall | Stub | `src/win32/dinput.zig:426` (`stubs.stub_DirectInput8Create`) |
