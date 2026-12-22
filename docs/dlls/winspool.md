# `winspool.drv` API Coverage

- **Registration module:** `src/win32/winspool.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/winspool_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 11 (Full: 0, Partial: 2, Stub / No-op: 9, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `OpenPrinterA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `ClosePrinter` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `StartDocPrinterA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `EndDocPrinter` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `StartPagePrinter` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `EndPagePrinter` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `WritePrinter` | stdcall | Partially implemented | `src/win32/winspool.zig:25` (`stub_WritePrinter`) |
| `EnumPrintersA` | stdcall | Partially implemented | `src/win32/winspool.zig:31` (`stub_EnumPrintersA`) |
| `DocumentPropertiesA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
| `OpenPrinterW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `GetPrinterDriverW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args6`) |
