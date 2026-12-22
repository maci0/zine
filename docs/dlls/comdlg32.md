# `comdlg32.dll` API Coverage

- **Registration module:** `src/win32/comdlg32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/comdlg32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 17 (Full: 0, Partial: 14, Stub / No-op: 3, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `GetOpenFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:282` (`stubs.GetOpenFileNameA`) |
| `GetSaveFileNameA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:289` (`stubs.GetSaveFileNameA`) |
| `GetOpenFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:300` (`stubs.GetOpenFileNameW`) |
| `GetSaveFileNameW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:307` (`stubs.GetSaveFileNameW`) |
| `ChooseColorA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:322` (`stubs.ChooseColorA`) |
| `ChooseFontA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:542` (`stubs.ChooseFontA`) |
| `PrintDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:630` (`stubs.PrintDlgA`) |
| `CommDlgExtendedError` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args0`) |
| `PageSetupDlgA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:922` (`stubs.PageSetupDlgA`) |
| `FindTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:819` (`stubs.FindTextA`) |
| `ReplaceTextA` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:825` (`stubs.ReplaceTextA`) |
| `PrintDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:636` (`stubs.PrintDlgW`) |
| `ChooseColorW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:322` (`stubs.ChooseColorA`) |
| `ChooseFontW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:548` (`stubs.ChooseFontW`) |
| `PageSetupDlgW` | stdcall | Partially implemented | `src/win32/comdlg32/dialogs.zig:928` (`stubs.PageSetupDlgW`) |
| `FindTextW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `ReplaceTextW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
