# `winspool.drv` API Coverage

- **Registration module:** `src/win32/winspool.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/winspool_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 11 (Full: 0, Partial: 1, Stub / No-op: 10, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `OpenPrinterA` | stdcall | Stub | `src/win32/winspool.zig:10` (`stub_args(3)`) |
| `ClosePrinter` | stdcall | Stub | `src/win32/winspool.zig:11` (`stub_args(1)`) |
| `StartDocPrinterA` | stdcall | Stub | `src/win32/winspool.zig:12` (`stub_args(3)`) |
| `EndDocPrinter` | stdcall | Stub | `src/win32/winspool.zig:13` (`stub_args(1)`) |
| `StartPagePrinter` | stdcall | Stub | `src/win32/winspool.zig:14` (`stub_args(1)`) |
| `EndPagePrinter` | stdcall | Stub | `src/win32/winspool.zig:15` (`stub_args(1)`) |
| `WritePrinter` | stdcall | Stub | `src/win32/winspool.zig:16` (`stub_args(4)`) |
| `EnumPrintersA` | stdcall | Partially implemented | `src/win32/winspool.zig:29` (`stub_EnumPrintersA`) |
| `DocumentPropertiesA` | stdcall | Stub | `src/win32/winspool.zig:18` (`stub_args(6)`) |
| `OpenPrinterW` | stdcall | Stub | `src/win32/winspool.zig:19` (`stub_args(3)`) |
| `GetPrinterDriverW` | stdcall | Stub | `src/win32/winspool.zig:20` (`stub_args(6)`) |
