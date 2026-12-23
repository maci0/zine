# `shlwapi.dll` API Coverage

- **Registration module:** `src/win32/shlwapi.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/shlwapi_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 50 (Full: 17, Partial: 15, Stub / No-op: 18, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `PathAppendW` | stdcall | Stub | `src/win32/shlwapi.zig:15` (`stub_args(2)`) |
| `PathCanonicalizeW` | stdcall | Stub | `src/win32/shlwapi.zig:16` (`stub_args(2)`) |
| `PathCommonPrefixW` | stdcall | Stub | `src/win32/shlwapi.zig:17` (`stub_args(3)`) |
| `PathCompactPathExW` | stdcall | Stub | `src/win32/shlwapi.zig:18` (`stub_args(4)`) |
| `PathFileExistsW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:189` (`PathFileExistsW`) |
| `PathFindExtensionW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:230` (`stub_PathFindExtensionW`) |
| `PathFindFileNameW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:225` (`stub_PathFindFileNameW`) |
| `PathGetDriveNumberW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:238` (`stub_PathGetDriveNumberW`) |
| `PathIsDirectoryW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:194` (`PathIsDirectoryW`) |
| `PathIsPrefixW` | stdcall | Stub | `src/win32/shlwapi.zig:24` (`stub_args(2)`) |
| `PathIsRelativeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:250` (`stub_PathIsRelativeW`) |
| `PathIsRootW` | stdcall | Stub | `src/win32/shlwapi.zig:26` (`stub_args(1)`) |
| `PathIsUNCW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:199` (`PathIsUNCW`) |
| `PathMatchSpecW` | stdcall | Stub | `src/win32/shlwapi.zig:28` (`stub_args(2)`) |
| `PathQuoteSpacesW` | stdcall | Stub | `src/win32/shlwapi.zig:29` (`stub_args(1)`) |
| `PathRelativePathToW` | stdcall | Stub | `src/win32/shlwapi.zig:30` (`stub_args(5)`) |
| `PathRemoveFileSpecW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:210` (`stub_PathRemoveFileSpecW`) |
| `PathRenameExtensionW` | stdcall | Stub | `src/win32/shlwapi.zig:32` (`stub_args(2)`) |
| `PathStripToRootW` | stdcall | Stub | `src/win32/shlwapi.zig:33` (`stub_args(1)`) |
| `PathUnExpandEnvStringsW` | stdcall | Stub | `src/win32/shlwapi.zig:34` (`stub_args(3)`) |
| `PathUnquoteSpacesW` | stdcall | Stub | `src/win32/shlwapi.zig:35` (`stub_args(1)`) |
| `SHAutoComplete` | stdcall | Stub | `src/win32/shlwapi.zig:36` (`stub_args(2)`) |
| `StrCatBuffA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:157` (`Str(u8).CatBuff`) |
| `StrCatBuffW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:157` (`Str(u16).CatBuff`) |
| `StrCatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1168` (`locale.lstrcatW`) |
| `StrChrA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:132` (`Str(u8).Chr`) |
| `StrChrIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:136` (`Str(u8).ChrI`) |
| `StrChrIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:136` (`Str(u16).ChrI`) |
| `StrChrW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:132` (`Str(u16).Chr`) |
| `StrCmpIW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1200` (`locale.lstrcmpiW`) |
| `StrCmpNA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:148` (`Str(u8).CmpN`) |
| `StrCmpNIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:152` (`Str(u8).CmpNI`) |
| `StrCmpNIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:152` (`Str(u16).CmpNI`) |
| `StrCmpW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1194` (`locale.lstrcmpW`) |
| `StrCpyNW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1143` (`locale.lstrcpynW`) |
| `StrCpyW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1130` (`locale.lstrcpyW`) |
| `StrDupA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:90` (`StrDupA`) |
| `StrDupW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:95` (`StrDupW`) |
| `StrFormatByteSizeW` | stdcall | Stub | `src/win32/shlwapi.zig:53` (`stub_args(4)`) |
| `StrNCatW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:177` (`StrNCatW`) |
| `StrRChrW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:183` (`StrRChrW`) |
| `StrRetToBufW` | stdcall | Stub | `src/win32/shlwapi.zig:56` (`failing(4, 0x80004001)`) |
| `StrStrA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:140` (`Str(u8).StrStr`) |
| `StrStrIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:144` (`Str(u8).StrStrI`) |
| `StrStrIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:144` (`Str(u16).StrStrI`) |
| `StrStrW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:140` (`Str(u16).StrStr`) |
| `StrTrimA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:165` (`Str(u8).Trim`) |
| `StrTrimW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:165` (`Str(u16).Trim`) |
| `UrlEscapeW` | stdcall | Stub | `src/win32/shlwapi.zig:63` (`failing(4, 0x80004001)`) |
| `UrlUnescapeW` | stdcall | Stub | `src/win32/shlwapi.zig:64` (`failing(4, 0x80004001)`) |
