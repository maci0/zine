# `shell32.dll` API Coverage

- **Registration module:** `src/win32/shell32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/shell32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 38 (Full: 1, Partial: 6, Stub / No-op: 31, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ShellExecuteA` | stdcall | Stub | `src/win32/shell32/shell.zig:7` (`stubs.stub_ShellExecuteA`) |
| `DragFinish` | stdcall | Stub | `src/win32/shell32/shell.zig:21` (`stubs.stub_DragFinish`) |
| `DragAcceptFiles` | stdcall | Stub | `src/win32/shell32/shell.zig:27` (`stubs.stub_DragAcceptFiles`) |
| `DragQueryFileA` | stdcall | Stub | `src/win32/shell32/shell.zig:34` (`stubs.stub_DragQueryFileA`) |
| `DragQueryFileW` | stdcall | Stub | `src/win32/shell32/shell.zig:44` (`stubs.stub_DragQueryFileW`) |
| `SHGetFileInfoA` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:62` (`stubs.SHGetFileInfoA`) |
| `SHGetPathFromIDListA` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:114` (`stubs.stub_SHGetPathFromIDListA`) |
| `SHBrowseForFolderA` | stdcall | Stub | `src/win32/shell32/shell.zig:146` (`stubs.stub_SHBrowseForFolderA`) |
| `ExtractIconA` | stdcall | Stub | `src/win32/shell32/shell.zig:153` (`stubs.stub_ExtractIconA`) |
| `Shell_NotifyIconA` | stdcall | No-op fallback | `src/win32/shell32/shell.zig:166` (`stubs.stub_Shell_NotifyIconA`) |
| `ShellAboutW` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:174` (`stubs.ShellAboutW`) |
| `SHAppBarMessage` | stdcall | Stub | `src/win32/shell32.zig:27` (`kernel32.stub_args2`) |
| `ord.SHGetSpecialFolderPath` | stdcall | Stub | `src/win32/shell32.zig:28` (`kernel32.stub_args4`) |
| `ShellExecuteW` | stdcall | Stub | `src/win32/shell32/shell.zig:7` (`stubs.stub_ShellExecuteA`) |
| `ExtractIconW` | stdcall | Stub | `src/win32/shell32/shell.zig:153` (`stubs.stub_ExtractIconA`) |
| `CommandLineToArgvW` | stdcall | Fully implemented | `src/win32/shell32.zig:63` (`CommandLineToArgvW`) |
| `Shell_NotifyIconW` | stdcall | No-op fallback | `src/win32/shell32/shell.zig:166` (`stubs.stub_Shell_NotifyIconA`) |
| `ord.SHRestricted` | stdcall | Stub | `src/win32/shell32.zig:33` (`kernel32.stub_args1`) |
| `ord.RunFileDlg` | stdcall | Stub | `src/win32/shell32.zig:34` (`kernel32.stub_args6`) |
| `SHGetSpecialFolderPathW` | stdcall | Stub | `src/win32/shell32.zig:35` (`kernel32.stub_args4`) |
| `SHGetPathFromIDList` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:114` (`stubs.stub_SHGetPathFromIDListA`) |
| `SHGetSpecialFolderLocation` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:93` (`stubs.SHGetSpecialFolderLocation`) |
| `SHBrowseForFolder` | stdcall | Stub | `src/win32/shell32/shell.zig:146` (`stubs.stub_SHBrowseForFolderA`) |
| `ShellExecuteExA` | stdcall | Stub | `src/win32/shell32.zig:41` (`kernel32.stub_args1`) |
| `SHFileOperationA` | stdcall | Stub | `src/win32/shell32.zig:42` (`kernel32.stub_args1`) |
| `FindExecutableA` | stdcall | Stub | `src/win32/shell32.zig:43` (`kernel32.stub_args3`) |
| `FindExecutableW` | stdcall | Stub | `src/win32/shell32.zig:44` (`kernel32.stub_args3`) |
| `SHAddToRecentDocs` | stdcall | Stub | `src/win32/shell32.zig:46` (`kernel32.stub_args2`) |
| `SHBrowseForFolderW` | stdcall | Stub | `src/win32/shell32.zig:47` (`kernel32.stub_args1`) |
| `SHCreateDirectoryExW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:282` (`@import("kernel32/path.zig").SHCreateDirectoryExW`) |
| `ShellExecuteExW` | stdcall | Stub | `src/win32/shell32.zig:49` (`kernel32.stub_args1`) |
| `SHGetDataFromIDListW` | stdcall | Stub | `src/win32/shell32.zig:50` (`kernel32.stub_args5`) |
| `SHGetDesktopFolder` | stdcall | Stub | `src/win32/shell32.zig:51` (`kernel32.stub_args1`) |
| `SHGetFileInfoW` | stdcall | Stub | `src/win32/shell32.zig:52` (`kernel32.stub_args5`) |
| `SHGetFolderPathW` | stdcall | Stub | `src/win32/shell32.zig:53` (`kernel32.stub_args5`) |
| `SHGetPathFromIDListW` | stdcall | Stub | `src/win32/shell32.zig:54` (`kernel32.stub_args2`) |
| `ord.SHGetNewLinkInfoW` | stdcall | Stub | `src/win32/shell32.zig:55` (`kernel32.stub_args5`) |
| `ord.LinkWindow_RegisterClass` | stdcall | Stub | `src/win32/shell32.zig:56` (`kernel32.stub_args0`) |
