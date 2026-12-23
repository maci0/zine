# `icmp.dll` API Coverage

- **Registration module:** `src/win32/icmp.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/icmp_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 3 (Full: 0, Partial: 0, Stub / No-op: 3, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `IcmpCreateFile` | stdcall | Stub | `src/win32/icmp.zig:8` (`shared.failing(0, 0xFFFFFFFF)`) |
| `IcmpSendEcho2` | stdcall | Stub | `src/win32/icmp.zig:9` (`shared.stub_args(8)`) |
| `IcmpCloseHandle` | stdcall | Stub | `src/win32/icmp.zig:10` (`shared.stub_args(1)`) |
