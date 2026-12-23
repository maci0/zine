# `rpcrt4.dll` API Coverage

- **Registration module:** `src/win32/rpcrt4.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/rpcrt4_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 3 (Full: 0, Partial: 3, Stub / No-op: 0, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `UuidCreate` | stdcall | Partially implemented | `src/win32/rpcrt4.zig:28` (`stub_UuidCreate`) |
| `UuidToStringA` | stdcall | Partially implemented | `src/win32/rpcrt4.zig:53` (`stub_UuidToStringA`) |
| `RpcStringFreeA` | stdcall | Partially implemented | `src/win32/rpcrt4.zig:72` (`stub_RpcStringFreeA`) |
