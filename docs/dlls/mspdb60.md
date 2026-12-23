# `mspdb60.dll` API Coverage

- **Registration module:** `src/win32/mspdb60.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/mspdb60_dll.zig`
- **Target availability:** WASM only
- **Total exports:** 18 (Full: 0, Partial: 0, Stub / No-op: 18, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_MREDrvOneTimeInit@4` | stdcall | Stub | `src/win32/mspdb60.zig:27` (`stub_args(1)`) |
| `_MREQueryMreDrv@8` | stdcall | Stub | `src/win32/mspdb60.zig:28` (`stub_args(2)`) |
| `_MREFOpenByName@24` | stdcall | Stub | `src/win32/mspdb60.zig:29` (`stub_args(6)`) |
| `_MREDrvFUpdateTargetFile@12` | stdcall | Stub | `src/win32/mspdb60.zig:30` (`stub_args(3)`) |
| `_MREDrvFFilesOutOfDate@8` | stdcall | Stub | `src/win32/mspdb60.zig:31` (`stub_args(2)`) |
| `_MREDrvFRelease@4` | stdcall | Stub | `src/win32/mspdb60.zig:32` (`stub_args(1)`) |
| `_MREFClose@8` | stdcall | Stub | `src/win32/mspdb60.zig:33` (`stub_args(2)`) |
| `_MREDrvFSuccessfulCompile@16` | stdcall | Stub | `src/win32/mspdb60.zig:34` (`stub_args(4)`) |
| `?OpenValidate3@PDB@@SAHPBD0PAJQAD2PAK3PAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:36` (`&cdeclStub(0)`) |
| `TruncStFromSz` | cdecl | Stub | `src/win32/mspdb60.zig:37` (`&cdeclStub(0)`) |
| `SigForPbCb` | cdecl | Stub | `src/win32/mspdb60.zig:38` (`&cdeclStub(0)`) |
| `?OpenEx@PDB@@SAHPAD0KJPAJQADPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:39` (`&cdeclStub(0)`) |
| `?open@NameMap@@SAHPAUPDB@@HPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:40` (`&cdeclStub(0)`) |
| `?open@ILStore@@SAHPAUPDB@@HPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:41` (`&cdeclStub(0)`) |
| `PDBQueryLastError` | cdecl | Stub | `src/win32/mspdb60.zig:42` (`&cdeclStub(0)`) |
| `PDBExportValidateInterface` | cdecl | Stub | `src/win32/mspdb60.zig:43` (`&cdeclStub(1)`) |
| `TypesQueryTiForCVRecordEx` | cdecl | Stub | `src/win32/mspdb60.zig:44` (`&cdeclStub(0)`) |
| `?FOpen@MREngine@@SGHPAPAU1@PAUMreToPdb@@HH@Z` | stdcall | Stub | `src/win32/mspdb60.zig:45` (`stub_args(4)`) |
