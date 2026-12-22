# `mspdb60.dll` API Coverage

- **Registration module:** `src/win32/mspdb60.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/mspdb60_dll.zig`
- **Target availability:** WASM only
- **Total exports:** 18 (Full: 0, Partial: 0, Stub / No-op: 18, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_MREDrvOneTimeInit@4` | stdcall | Stub | `src/win32/mspdb60.zig:14` (`mre_stub_1`) |
| `_MREQueryMreDrv@8` | stdcall | Stub | `src/win32/mspdb60.zig:20` (`mre_stub_2`) |
| `_MREFOpenByName@24` | stdcall | Stub | `src/win32/mspdb60.zig:38` (`mre_stub_6`) |
| `_MREDrvFUpdateTargetFile@12` | stdcall | Stub | `src/win32/mspdb60.zig:26` (`mre_stub_3`) |
| `_MREDrvFFilesOutOfDate@8` | stdcall | Stub | `src/win32/mspdb60.zig:20` (`mre_stub_2`) |
| `_MREDrvFRelease@4` | stdcall | No-op fallback | `src/win32/mspdb60.zig:44` (`mre_release`) |
| `_MREFClose@8` | stdcall | Stub | `src/win32/mspdb60.zig:20` (`mre_stub_2`) |
| `_MREDrvFSuccessfulCompile@16` | stdcall | Stub | `src/win32/mspdb60.zig:32` (`mre_stub_4`) |
| `?OpenValidate3@PDB@@SAHPBD0PAJQAD2PAK3PAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:52` (`pdb_open_validate3`) |
| `TruncStFromSz` | cdecl | No-op fallback | `src/win32/mspdb60.zig:58` (`trunc_st_from_sz`) |
| `SigForPbCb` | cdecl | Stub | `src/win32/mspdb60.zig:62` (`sig_for_pb_cb`) |
| `?OpenEx@PDB@@SAHPAD0KJPAJQADPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:69` (`pdb_open_ex`) |
| `?open@NameMap@@SAHPAUPDB@@HPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:75` (`pdb_open_3`) |
| `?open@ILStore@@SAHPAUPDB@@HPAPAU1@@Z` | cdecl | Stub | `src/win32/mspdb60.zig:75` (`pdb_open_3`) |
| `PDBQueryLastError` | cdecl | Stub | `src/win32/mspdb60.zig:81` (`pdb_query_last_error`) |
| `PDBExportValidateInterface` | cdecl | Stub | `src/win32/mspdb60.zig:86` (`pdb_export_validate`) |
| `TypesQueryTiForCVRecordEx` | cdecl | Stub | `src/win32/mspdb60.zig:91` (`types_query_ti`) |
| `?FOpen@MREngine@@SGHPAPAU1@PAUMreToPdb@@HH@Z` | stdcall | Stub | `src/win32/mspdb60.zig:96` (`mr_fopen`) |
