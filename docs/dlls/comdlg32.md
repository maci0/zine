# `comdlg32.dll` API coverage

- Registration module: `src/win32/comdlg32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/comdlg32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 21 (Full: 2, Partial: 18, Stub / No-op: 1, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetOpenFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:330` (`stubs.GetOpenFileNameA`) |
| `GetSaveFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:337` (`stubs.GetSaveFileNameA`) |
| `GetOpenFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:344` (`stubs.GetOpenFileNameW`) |
| `GetSaveFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:351` (`stubs.GetSaveFileNameW`) |
| `GetFileTitleA` | stdcall | Fully implemented | `src/win32/comdlg32/dialogs.zig:364` (`stubs.GetFileTitleA`) |
| `GetFileTitleW` | stdcall | Fully implemented | `src/win32/comdlg32/dialogs.zig:370` (`stubs.GetFileTitleW`) |
| `ChooseColorA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:389` (`stubs.ChooseColorA`) |
| `ChooseFontA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:550` (`stubs.ChooseFontA`) |
| `PrintDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:613` (`stubs.PrintDlgA`) |
| `CommDlgExtendedError` | stdcall | Stub | `src/win32/comdlg32.zig:18` (`stub_args(0)`) |
| `PageSetupDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:929` (`stubs.PageSetupDlgA`) |
| `FindTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:838` (`stubs.FindTextA`) |
| `ReplaceTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:850` (`stubs.ReplaceTextA`) |
| `PrintDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:619` (`stubs.PrintDlgW`) |
| `PrintDlgExA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:651` (`stubs.PrintDlgEx`) |
| `PrintDlgExW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:651` (`stubs.PrintDlgEx`) |
| `ChooseColorW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:389` (`stubs.ChooseColorA`) |
| `ChooseFontW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:556` (`stubs.ChooseFontW`) |
| `PageSetupDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:935` (`stubs.PageSetupDlgW`) |
| `FindTextW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:844` (`stubs.FindTextW`) |
| `ReplaceTextW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:856` (`stubs.ReplaceTextW`) |
