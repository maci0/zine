# `vdmdbg.dll` API Coverage

- **Registration module:** `src/win32/vdmdbg.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/vdmdbg_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 2 (Full: 0, Partial: 0, Stub / No-op: 2, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `VDMTerminateTaskWOW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `VDMEnumTaskWOWEx` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
