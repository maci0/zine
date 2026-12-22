# `shlwapi.dll` API Coverage

- **Registration module:** `src/win32/shlwapi.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/shlwapi_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 50 (Full: 0, Partial: 50, Stub / No-op: 0, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `PathAppendW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:20` (`s2`) |
| `PathCanonicalizeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:21` (`s2`) |
| `PathCommonPrefixW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:22` (`s3`) |
| `PathCompactPathExW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:23` (`s3`) |
| `PathFileExistsW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:24` (`s1`) |
| `PathFindExtensionW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:138` (`stub_PathFindExtensionW`) |
| `PathFindFileNameW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:124` (`stub_PathFindFileNameW`) |
| `PathGetDriveNumberW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:163` (`stub_PathGetDriveNumberW`) |
| `PathIsDirectoryW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:28` (`s1`) |
| `PathIsPrefixW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:29` (`s2`) |
| `PathIsRelativeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:174` (`stub_PathIsRelativeW`) |
| `PathIsRootW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:31` (`s1`) |
| `PathIsUNCW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:32` (`s1`) |
| `PathMatchSpecW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:33` (`s2`) |
| `PathQuoteSpacesW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:34` (`s1`) |
| `PathRelativePathToW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:35` (`s5`) |
| `PathRemoveFileSpecW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:93` (`stub_PathRemoveFileSpecW`) |
| `PathRenameExtensionW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:37` (`s2`) |
| `PathStripToRootW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:38` (`s1`) |
| `PathUnExpandEnvStringsW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:39` (`s3`) |
| `PathUnquoteSpacesW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:40` (`s1`) |
| `SHAutoComplete` | stdcall | Partially implemented | `src/win32/shlwapi.zig:43` (`s2`) |
| `StrCatBuffA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:44` (`s3`) |
| `StrCatBuffW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:45` (`s3`) |
| `StrCatW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:46` (`s2`) |
| `StrChrA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:47` (`s2`) |
| `StrChrIA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:48` (`s2`) |
| `StrChrIW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:49` (`s2`) |
| `StrChrW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:50` (`s2`) |
| `StrCmpIW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:51` (`s2`) |
| `StrCmpNA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:52` (`s3`) |
| `StrCmpNIA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:53` (`s3`) |
| `StrCmpNIW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:54` (`s3`) |
| `StrCmpW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:55` (`s2`) |
| `StrCpyNW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:56` (`s3`) |
| `StrCpyW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:57` (`s2`) |
| `StrDupA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:76` (`stub_identity`) |
| `StrDupW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:76` (`stub_identity`) |
| `StrFormatByteSizeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:60` (`s3`) |
| `StrNCatW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:61` (`s3`) |
| `StrRChrW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:62` (`s2`) |
| `StrRetToBufW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:63` (`s4`) |
| `StrStrA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:64` (`s2`) |
| `StrStrIA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:65` (`s2`) |
| `StrStrIW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:66` (`s2`) |
| `StrStrW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:67` (`s2`) |
| `StrTrimA` | stdcall | Partially implemented | `src/win32/shlwapi.zig:68` (`s2`) |
| `StrTrimW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:69` (`s2`) |
| `UrlEscapeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:70` (`s4`) |
| `UrlUnescapeW` | stdcall | Partially implemented | `src/win32/shlwapi.zig:71` (`s4`) |
