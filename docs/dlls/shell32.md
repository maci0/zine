# `shell32.dll` API coverage

- Registration module: `src/win32/shell32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/shell32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 39 (Full: 1, Partial: 8, Stub / No-op: 30, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `ShellExecuteA` | stdcall | Stub | `src/win32/shell32.zig:18` (`failing(6, 31)`) |
| `DragFinish` | stdcall | Stub | `src/win32/shell32.zig:19` (`stub_args(1)`) |
| `DragAcceptFiles` | stdcall | Stub | `src/win32/shell32.zig:20` (`stub_args(2)`) |
| `DragQueryFileA` | stdcall | Stub | `src/win32/shell32.zig:21` (`stub_args(4)`) |
| `DragQueryFileW` | stdcall | Stub | `src/win32/shell32.zig:22` (`stub_args(4)`) |
| `SHGetFileInfoA` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:25` (`stubs.SHGetFileInfoA`) |
| `SHGetPathFromIDListA` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:113` (`stubs.stub_SHGetPathFromIDListA`) |
| `SHBrowseForFolderA` | stdcall | Stub | `src/win32/shell32.zig:25` (`stub_args(1)`) |
| `ExtractIconA` | stdcall | Stub | `src/win32/shell32.zig:26` (`answering(3, 0xBEEF, .{})`) |
| `Shell_NotifyIconA` | stdcall | Stub | `src/win32/shell32.zig:27` (`answering(2, 1, .{})`) |
| `ShellAboutA` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:145` (`stubs.ShellAboutA`) |
| `ShellAboutW` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:150` (`stubs.ShellAboutW`) |
| `SHAppBarMessage` | stdcall | Stub | `src/win32/shell32.zig:30` (`stub_args(2)`) |
| `ord.SHGetSpecialFolderPath` | stdcall | Stub | `src/win32/shell32.zig:59` (`stub_args(4)`) |
| `ShellExecuteW` | stdcall | Stub | `src/win32/shell32.zig:31` (`failing(6, 31)`) |
| `ExtractIconW` | stdcall | Stub | `src/win32/shell32.zig:32` (`answering(3, 0xBEEF, .{})`) |
| `CommandLineToArgvW` | stdcall | Fully implemented | `src/win32/shell32.zig:71` (`CommandLineToArgvW`) |
| `Shell_NotifyIconW` | stdcall | Stub | `src/win32/shell32.zig:33` (`answering(2, 1, .{})`) |
| `ord.SHRestricted` | stdcall | Stub | `src/win32/shell32.zig:60` (`stub_args(1)`) |
| `ord.RunFileDlg` | stdcall | Stub | `src/win32/shell32.zig:61` (`stub_args(6)`) |
| `SHGetSpecialFolderPathW` | stdcall | Stub | `src/win32/shell32.zig:34` (`stub_args(4)`) |
| `SHGetPathFromIDList` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:113` (`stubs.stub_SHGetPathFromIDListA`) |
| `SHGetSpecialFolderLocation` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:92` (`stubs.SHGetSpecialFolderLocation`) |
| `SHBrowseForFolder` | stdcall | Stub | `src/win32/shell32.zig:38` (`stub_args(1)`) |
| `ShellExecuteExA` | stdcall | Stub | `src/win32/shell32.zig:39` (`stub_args(1)`) |
| `SHFileOperationA` | stdcall | Stub | `src/win32/shell32.zig:40` (`failing(1, 120)`) |
| `FindExecutableA` | stdcall | Stub | `src/win32/shell32.zig:41` (`stub_args(3)`) |
| `FindExecutableW` | stdcall | Stub | `src/win32/shell32.zig:42` (`stub_args(3)`) |
| `SHAddToRecentDocs` | stdcall | Stub | `src/win32/shell32.zig:43` (`stub_args(2)`) |
| `SHBrowseForFolderW` | stdcall | Stub | `src/win32/shell32.zig:44` (`stub_args(1)`) |
| `SHCreateDirectoryExW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:282` (`@import("kernel32/path.zig").SHCreateDirectoryExW`) |
| `ShellExecuteExW` | stdcall | Stub | `src/win32/shell32.zig:46` (`stub_args(1)`) |
| `SHGetDataFromIDListW` | stdcall | Stub | `src/win32/shell32.zig:47` (`failing(5, E_NOTIMPL)`) |
| `SHGetDesktopFolder` | stdcall | Stub | `src/win32/shell32.zig:48` (`failing(1, E_NOTIMPL)`) |
| `SHGetFileInfoW` | stdcall | Partially implemented | `src/win32/shell32/shell.zig:30` (`stubs.SHGetFileInfoW`) |
| `SHGetFolderPathW` | stdcall | Stub | `src/win32/shell32.zig:50` (`failing(5, E_NOTIMPL)`) |
| `SHGetPathFromIDListW` | stdcall | Stub | `src/win32/shell32.zig:51` (`stub_args(2)`) |
| `ord.SHGetNewLinkInfoW` | stdcall | Stub | `src/win32/shell32.zig:62` (`stub_args(5)`) |
| `ord.LinkWindow_RegisterClass` | stdcall | Stub | `src/win32/shell32.zig:63` (`stub_args(0)`) |
