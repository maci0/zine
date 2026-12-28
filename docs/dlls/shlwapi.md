# `shlwapi.dll` API coverage

- Registration module: `src/win32/shlwapi.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/shlwapi_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 50 (Full: 20, Partial: 20, Stub / No-op: 10, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `PathAppendW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:320` (`PathAppendW`) |
| `PathCanonicalizeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:314` (`PathCanonicalizeW`) |
| `PathCommonPrefixW` | stdcall | Stub | `src/win32/shlwapi.zig:17` (`stub_args(3)`) |
| `PathCompactPathExW` | stdcall | Stub | `src/win32/shlwapi.zig:18` (`stub_args(4)`) |
| `PathFileExistsW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:189` (`PathFileExistsW`) |
| `PathFindExtensionW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:230` (`stub_PathFindExtensionW`) |
| `PathFindFileNameW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:225` (`stub_PathFindFileNameW`) |
| `PathGetDriveNumberW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:238` (`stub_PathGetDriveNumberW`) |
| `PathIsDirectoryW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:194` (`PathIsDirectoryW`) |
| `PathIsPrefixW` | stdcall | Stub | `src/win32/shlwapi.zig:24` (`stub_args(2)`) |
| `PathIsRelativeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:250` (`stub_PathIsRelativeW`) |
| `PathIsRootW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:275` (`PathIsRootW`) |
| `PathIsUNCW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:199` (`PathIsUNCW`) |
| `PathMatchSpecW` | stdcall | Stub | `src/win32/shlwapi.zig:28` (`stub_args(2)`) |
| `PathQuoteSpacesW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:340` (`PathQuoteSpacesW`) |
| `PathRelativePathToW` | stdcall | Stub | `src/win32/shlwapi.zig:30` (`stub_args(5)`) |
| `PathRemoveFileSpecW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:210` (`stub_PathRemoveFileSpecW`) |
| `PathRenameExtensionW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:359` (`PathRenameExtensionW`) |
| `PathStripToRootW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:280` (`PathStripToRootW`) |
| `PathUnExpandEnvStringsW` | stdcall | Stub | `src/win32/shlwapi.zig:34` (`stub_args(3)`) |
| `PathUnquoteSpacesW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:351` (`PathUnquoteSpacesW`) |
| `SHAutoComplete` | stdcall | Stub | `src/win32/shlwapi.zig:36` (`stub_args(2)`) |
| `StrCatBuffA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:37` (`Str(u8).CatBuff`) |
| `StrCatBuffW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:38` (`Str(u16).CatBuff`) |
| `StrCatW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:933` (`locale.lstrcatW`) |
| `StrChrA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:40` (`Str(u8).Chr`) |
| `StrChrIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:41` (`Str(u8).ChrI`) |
| `StrChrIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:42` (`Str(u16).ChrI`) |
| `StrChrW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:43` (`Str(u16).Chr`) |
| `StrCmpIW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:983` (`locale.lstrcmpiW`) |
| `StrCmpNA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:45` (`Str(u8).CmpN`) |
| `StrCmpNIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:46` (`Str(u8).CmpNI`) |
| `StrCmpNIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:47` (`Str(u16).CmpNI`) |
| `StrCmpW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:975` (`locale.lstrcmpW`) |
| `StrCpyNW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:945` (`locale.lstrcpynW`) |
| `StrCpyW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:921` (`locale.lstrcpyW`) |
| `StrDupA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:90` (`StrDupA`) |
| `StrDupW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:95` (`StrDupW`) |
| `StrFormatByteSizeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:368` (`StrFormatByteSizeW`) |
| `StrNCatW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:177` (`StrNCatW`) |
| `StrRChrW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:183` (`StrRChrW`) |
| `StrRetToBufW` | stdcall | Stub | `src/win32/shlwapi.zig:56` (`failing(4, 0x80004001)`) |
| `StrStrA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:57` (`Str(u8).StrStr`) |
| `StrStrIA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:58` (`Str(u8).StrStrI`) |
| `StrStrIW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:59` (`Str(u16).StrStrI`) |
| `StrStrW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:60` (`Str(u16).StrStr`) |
| `StrTrimA` | stdcall | Fully implemented | `src/win32/shlwapi.zig:61` (`Str(u8).Trim`) |
| `StrTrimW` | stdcall | Fully implemented | `src/win32/shlwapi.zig:62` (`Str(u16).Trim`) |
| `UrlEscapeW` | stdcall | Stub | `src/win32/shlwapi.zig:63` (`failing(4, 0x80004001)`) |
| `UrlUnescapeW` | stdcall | Stub | `src/win32/shlwapi.zig:64` (`failing(4, 0x80004001)`) |
