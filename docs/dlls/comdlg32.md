# `comdlg32.dll` API Coverage

- **Registration module:** `src/win32/comdlg32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/comdlg32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 17 (Full: 0, Partial: 14, Stub / No-op: 3, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetOpenFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:221` (`stubs.GetOpenFileNameA`) |
| `GetSaveFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:228` (`stubs.GetSaveFileNameA`) |
| `GetOpenFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:235` (`stubs.GetOpenFileNameW`) |
| `GetSaveFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:242` (`stubs.GetSaveFileNameW`) |
| `ChooseColorA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:253` (`stubs.ChooseColorA`) |
| `ChooseFontA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:414` (`stubs.ChooseFontA`) |
| `PrintDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:475` (`stubs.PrintDlgA`) |
| `CommDlgExtendedError` | stdcall | Stub | `src/win32/comdlg32.zig:16` (`stub_args(0)`) |
| `PageSetupDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:722` (`stubs.PageSetupDlgA`) |
| `FindTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:650` (`stubs.FindTextA`) |
| `ReplaceTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:656` (`stubs.ReplaceTextA`) |
| `PrintDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:481` (`stubs.PrintDlgW`) |
| `ChooseColorW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:253` (`stubs.ChooseColorA`) |
| `ChooseFontW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:420` (`stubs.ChooseFontW`) |
| `PageSetupDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:728` (`stubs.PageSetupDlgW`) |
| `FindTextW` | stdcall | Stub | `src/win32/comdlg32.zig:25` (`stub_args(1)`) |
| `ReplaceTextW` | stdcall | Stub | `src/win32/comdlg32.zig:26` (`stub_args(1)`) |
