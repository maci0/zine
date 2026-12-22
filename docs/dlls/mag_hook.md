# `mag_hook.dll` API Coverage

- **Registration module:** `src/win32/mag_hook.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/mag_hook_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 3 (Full: 0, Partial: 0, Stub / No-op: 3, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_FakeCursorMove@8` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `_SetZoomRect@8` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `_InstallEventHook@4` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
