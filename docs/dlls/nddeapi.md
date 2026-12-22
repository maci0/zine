# `nddeapi.dll` API Coverage

- **Registration module:** `src/win32/nddeapi.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/nddeapi_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 13 (Full: 0, Partial: 0, Stub / No-op: 13, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ord.NDdeShareAddW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.NDdeShareDelW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.NDdeShareGetInfoW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `ord.NDdeShareSetInfoW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ord.NDdeShareEnumW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `ord.NDdeGetShareSecurityW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ord.NDdeSetShareSecurityW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.NDdeSetTrustedShareW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `ord.NDdeGetTrustedShareW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `ord.NDdeGetErrorStringW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.NDdeIsValidShareNameW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ord.NDdeIsValidAppTopicListW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `ord.NDdeTrustedShareEnumW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
