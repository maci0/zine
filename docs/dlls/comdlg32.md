# `comdlg32.dll` API Coverage

- **Registration module:** `src/win32/comdlg32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/comdlg32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 17 (Full: 0, Partial: 14, Stub / No-op: 3, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetOpenFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:227` (`stubs.GetOpenFileNameA`) |
| `GetSaveFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:234` (`stubs.GetSaveFileNameA`) |
| `GetOpenFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:241` (`stubs.GetOpenFileNameW`) |
| `GetSaveFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:248` (`stubs.GetSaveFileNameW`) |
| `ChooseColorA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:259` (`stubs.ChooseColorA`) |
| `ChooseFontA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:420` (`stubs.ChooseFontA`) |
| `PrintDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:481` (`stubs.PrintDlgA`) |
| `CommDlgExtendedError` | stdcall | Stub | `src/win32/comdlg32.zig:16` (`stub_args(0)`) |
| `PageSetupDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:735` (`stubs.PageSetupDlgA`) |
| `FindTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:656` (`stubs.FindTextA`) |
| `ReplaceTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:662` (`stubs.ReplaceTextA`) |
| `PrintDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:487` (`stubs.PrintDlgW`) |
| `ChooseColorW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:259` (`stubs.ChooseColorA`) |
| `ChooseFontW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:426` (`stubs.ChooseFontW`) |
| `PageSetupDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:741` (`stubs.PageSetupDlgW`) |
| `FindTextW` | stdcall | Stub | `src/win32/comdlg32.zig:25` (`stub_args(1)`) |
| `ReplaceTextW` | stdcall | Stub | `src/win32/comdlg32.zig:26` (`stub_args(1)`) |
