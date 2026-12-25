# `dsound.dll` API coverage

- Registration module: `src/win32/dsound.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/dsound_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 3 (Full: 0, Partial: 3, Stub / No-op: 0, Data: 0)

Guests reach most of this DLL through COM vtables, not flat exports. [DX_VTABLES.md](../DX_VTABLES.md) does not list them; they are in `src/win32/dsound.zig`.

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ordinals.DSOUND.DirectSoundCreate` | stdcall | Partially implemented | `src/win32/dsound.zig:865` (`stub_DirectSoundCreate`) |
| `DirectSoundCreate` | stdcall | Partially implemented | `src/win32/dsound.zig:865` (`stub_DirectSoundCreate`) |
| `DirectSoundEnumerateA` | stdcall | Partially implemented | `src/win32/dsound.zig:873` (`stub_DirectSoundEnumerateA`) |
