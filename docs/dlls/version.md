# `version.dll` API Coverage

- **Registration module:** `src/win32/version.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/version_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 6 (Full: 0, Partial: 4, Stub / No-op: 2, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetFileVersionInfoSizeA` | stdcall | Partially implemented | `src/win32/version.zig:20` (`stub_GetFileVersionInfoSizeA`) |
| `GetFileVersionInfoA` | stdcall | Stub | `src/win32/version.zig:28` (`stub_GetFileVersionInfoA`) |
| `VerQueryValueA` | stdcall | Partially implemented | `src/win32/version.zig:33` (`stub_VerQueryValueA`) |
| `GetFileVersionInfoSizeW` | stdcall | Partially implemented | `src/win32/version.zig:41` (`stub_GetFileVersionInfoSizeW`) |
| `GetFileVersionInfoW` | stdcall | Stub | `src/win32/version.zig:49` (`stub_GetFileVersionInfoW`) |
| `VerQueryValueW` | stdcall | Partially implemented | `src/win32/version.zig:54` (`stub_VerQueryValueW`) |
