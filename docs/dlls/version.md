# `version.dll` API Coverage

- **Registration module:** `src/win32/version.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/version_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 6 (Full: 0, Partial: 4, Stub / No-op: 2, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetFileVersionInfoSizeA` | stdcall | Partially implemented | `src/win32/version.zig:24` (`stub_GetFileVersionInfoSize`) |
| `GetFileVersionInfoA` | stdcall | Stub | `src/win32/version.zig:12` (`stub_args(4)`) |
| `VerQueryValueA` | stdcall | Partially implemented | `src/win32/version.zig:30` (`stub_VerQueryValue`) |
| `GetFileVersionInfoSizeW` | stdcall | Partially implemented | `src/win32/version.zig:24` (`stub_GetFileVersionInfoSize`) |
| `GetFileVersionInfoW` | stdcall | Stub | `src/win32/version.zig:13` (`stub_args(4)`) |
| `VerQueryValueW` | stdcall | Partially implemented | `src/win32/version.zig:30` (`stub_VerQueryValue`) |
