# `kernel32.dll` API Coverage

- **Registration module:** `src/win32/kernel32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/kernel32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 392 (Full: 59, Partial: 239, Stub / No-op: 94, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CreateFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:264` (`kernel32_file.CreateFileA`) |
| `CreateFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1368` (`kernel32_file.CreateFileW`) |
| `CloseHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:615` (`kernel32_file.CloseHandle`) |
| `ReadFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:733` (`kernel32_file.ReadFile`) |
| `WriteFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1347` (`kernel32_file.WriteFile`) |
| `SetFilePointer` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:667` (`kernel32_file.SetFilePointer`) |
| `SetEndOfFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:918` (`kernel32_file.SetEndOfFile`) |
| `GetFileSize` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:144` (`kernel32_file.GetFileSize`) |
| `GetFileType` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:159` (`kernel32_file.GetFileType`) |
| `GetFileInformationByHandle` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:245` (`kernel32_file.GetFileInformationByHandle`) |
| `GetFileAttributesA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:79` (`kernel32_file.GetFileAttributesA`) |
| `GetFileAttributesW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1420` (`kernel32_file.GetFileAttributesW`) |
| `SetFileAttributesA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1476` (`kernel32_file.SetFileAttributesA`) |
| `GetStdHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:774` (`kernel32_file.GetStdHandle`) |
| `SetStdHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1640` (`kernel32_file.SetStdHandle`) |
| `FlushFileBuffers` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1494` (`kernel32_file.FlushFileBuffers`) |
| `DeleteFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:896` (`kernel32_file.DeleteFileA`) |
| `FindFirstFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1255` (`kernel32_file.FindFirstFileA`) |
| `FindNextFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1303` (`kernel32_file.FindNextFileA`) |
| `FindClose` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1322` (`kernel32_file.FindClose`) |
| `CreateFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:443` (`kernel32_file.CreateFileMappingA`) |
| `MapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1377` (`kernel32_file.MapViewOfFile`) |
| `MapViewOfFileEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:487` (`kernel32_file.MapViewOfFileEx`) |
| `UnmapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:586` (`kernel32_file.UnmapViewOfFile`) |
| `OpenFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1386` (`kernel32_file.stub_OpenFileMappingA`) |
| `CopyFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1564` (`kernel32_file.CopyFileA`) |
| `SearchPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:938` (`kernel32_file.SearchPathA`) |
| `GetTempPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:790` (`kernel32_file.GetTempPathA`) |
| `GetTempFileNameA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:807` (`kernel32_file.GetTempFileNameA`) |
| `GetSystemDirectoryA` | stdcall | Stub | `src/win32/kernel32/file.zig:1335` (`kernel32_file.GetSystemDirectoryA`) |
| `GetDiskFreeSpaceA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1427` (`kernel32_file.GetDiskFreeSpaceA`) |
| `GetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1515` (`kernel32_file.GetFileTime`) |
| `SetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1541` (`kernel32_file.stub_SetFileTime`) |
| `SetHandleCount` | stdcall | Stub | `src/win32/kernel32/file.zig:1675` (`kernel32_file.SetHandleCount`) |
| `SetCommBreak` | stdcall | Stub | `src/win32/kernel32.zig:88` (`stub_args1`) |
| `ClearCommBreak` | stdcall | Stub | `src/win32/kernel32.zig:89` (`stub_args1`) |
| `GetCommState` | stdcall | Stub | `src/win32/kernel32.zig:90` (`stub_args2`) |
| `SetCommState` | stdcall | Stub | `src/win32/kernel32.zig:91` (`stub_args2`) |
| `SetCommTimeouts` | stdcall | Stub | `src/win32/kernel32.zig:92` (`stub_args2`) |
| `GetOverlappedResult` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:724` (`kernel32_file.GetOverlappedResult`) |
| `CreateFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1411` (`kernel32_file.CreateFileMappingW`) |
| `DeleteFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:901` (`kernel32_file.DeleteFileW`) |
| `HeapCreate` | stdcall | Stub | `src/win32/kernel32/mem.zig:254` (`kernel32_mem.HeapCreate`) |
| `HeapDestroy` | stdcall | Stub | `src/win32/kernel32/mem.zig:264` (`kernel32_mem.HeapDestroy`) |
| `HeapAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:278` (`kernel32_mem.HeapAlloc`) |
| `HeapReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:423` (`kernel32_mem.HeapReAlloc`) |
| `HeapFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:443` (`kernel32_mem.HeapFree`) |
| `HeapSetInformation` | stdcall | Stub | `src/win32/kernel32.zig:103` (`stub_args4`) |
| `HeapSize` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:131` (`kernel32_sysinfo.HeapSize`) |
| `HeapValidate` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:144` (`kernel32_sysinfo.stub_HeapValidate`) |
| `GetProcessHeap` | stdcall | Stub | `src/win32/kernel32/mem.zig:271` (`kernel32_mem.GetProcessHeap`) |
| `LocalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:479` (`kernel32_mem.LocalAlloc`) |
| `LocalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:488` (`kernel32_mem.LocalFree`) |
| `GlobalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:555` (`kernel32_mem.GlobalAlloc`) |
| `GlobalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:569` (`kernel32_mem.GlobalFree`) |
| `GlobalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:577` (`kernel32_mem.GlobalLock`) |
| `GlobalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:584` (`kernel32_mem.GlobalUnlock`) |
| `GlobalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:591` (`kernel32_mem.GlobalSize`) |
| `GlobalHandle` | stdcall | Stub | `src/win32/kernel32/mem.zig:644` (`kernel32_mem.GlobalHandle`) |
| `GlobalMemoryStatus` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:533` (`kernel32_mem.GlobalMemoryStatus`) |
| `VirtualAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:26` (`kernel32_mem.VirtualAlloc`) |
| `VirtualFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:115` (`kernel32_mem.VirtualFree`) |
| `VirtualProtect` | stdcall | Stub | `src/win32/kernel32/mem.zig:614` (`kernel32_mem.VirtualProtect`) |
| `VirtualQuery` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:235` (`kernel32_mem.VirtualQuery`) |
| `LocalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:495` (`kernel32_mem.LocalLock`) |
| `LocalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:502` (`kernel32_mem.LocalUnlock`) |
| `LocalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:509` (`kernel32_mem.LocalSize`) |
| `LocalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:519` (`kernel32_mem.LocalReAlloc`) |
| `ExitProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:166` (`kernel32_process.ExitProcess`) |
| `CreateProcessA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1176` (`kernel32_process.CreateProcessA`) |
| `GetCurrentProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:568` (`kernel32_process.GetCurrentProcess`) |
| `GetCurrentProcessId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:577` (`kernel32_process.GetCurrentProcessId`) |
| `GetCurrentThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2045` (`kernel32_process.GetCurrentThread`) |
| `GetCurrentThreadId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:582` (`kernel32_process.GetCurrentThreadId`) |
| `CreateThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1884` (`kernel32_process.CreateThread`) |
| `ExitThread` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1940` (`kernel32_process.ExitThread`) |
| `GetStartupInfoA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:431` (`kernel32_process.GetStartupInfoA`) |
| `GetCommandLineA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:503` (`kernel32_process.GetCommandLineA`) |
| `GetCommandLineW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1973` (`kernel32_process.GetCommandLineW`) |
| `LoadLibraryA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:203` (`kernel32_process.LoadLibraryA`) |
| `LoadLibraryW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:208` (`kernel32_process.LoadLibraryW`) |
| `FreeLibrary` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2050` (`kernel32_process.stub_FreeLibrary`) |
| `GetModuleHandleA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:437` (`kernel32_process.GetModuleHandleA`) |
| `GetProcAddress` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:372` (`kernel32_process.GetProcAddress`) |
| `GetModuleFileNameA` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:720` (`kernel32_process.GetModuleFileNameA`) |
| `GetModuleFileNameW` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:725` (`kernel32_process.GetModuleFileNameW`) |
| `SetConsoleCtrlHandler` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:189` (`kernel32_process.stub_SetConsoleCtrlHandler`) |
| `DisableThreadLibraryCalls` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:196` (`kernel32_process.stub_DisableThreadLibraryCalls`) |
| `OpenProcess` | stdcall | Stub | `src/win32/kernel32/process.zig:1990` (`kernel32_process.stub_OpenProcess`) |
| `TerminateProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2142` (`kernel32_process.TerminateProcess`) |
| `SetPriorityClass` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2056` (`kernel32_process.stub_SetPriorityClass`) |
| `SetThreadPriority` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2063` (`kernel32_process.stub_SetThreadPriority`) |
| `ResumeThread` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2084` (`kernel32_process.ResumeThread`) |
| `SuspendThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2102` (`kernel32_process.SuspendThread`) |
| `GetProcessTimes` | stdcall | Stub | `src/win32/kernel32.zig:155` (`stub_args5`) |
| `GetThreadTimes` | stdcall | Stub | `src/win32/kernel32.zig:156` (`stub_args5`) |
| `GetExitCodeProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2167` (`kernel32_process.GetExitCodeProcess`) |
| `DebugBreak` | stdcall | Stub | `src/win32/kernel32.zig:158` (`stub_args0`) |
| `SetHandleInformation` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1999` (`kernel32_process.SetHandleInformation`) |
| `CreatePipe` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2005` (`kernel32_process.CreatePipe`) |
| `PeekNamedPipe` | stdcall | Stub | `src/win32/kernel32.zig:161` (`stub_args6`) |
| `SetNamedPipeHandleState` | stdcall | Stub | `src/win32/kernel32.zig:162` (`stub_args4`) |
| `TransactNamedPipe` | stdcall | Stub | `src/win32/kernel32.zig:163` (`stub_args7`) |
| `CreateNamedPipeW` | stdcall | Stub | `src/win32/kernel32.zig:512` (`noNamedPipe`) |
| `DisconnectNamedPipe` | stdcall | Stub | `src/win32/kernel32.zig:165` (`stub_args1`) |
| `WaitNamedPipeA` | stdcall | Stub | `src/win32/kernel32.zig:166` (`stub_args2`) |
| `ConnectNamedPipe` | stdcall | Stub | `src/win32/kernel32.zig:167` (`stub_args2`) |
| `WinExec` | stdcall | Stub | `src/win32/kernel32.zig:168` (`stub_args2`) |
| `WriteProcessMemory` | stdcall | Stub | `src/win32/kernel32.zig:170` (`stub_args5`) |
| `WritePrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:549` (`kernel32_profile.stub_WritePrivateProfileSectionA`) |
| `WaitForMultipleObjectsEx` | stdcall | Partially implemented | `src/win32/kernel32.zig:494` (`WaitForMultipleObjectsEx`) |
| `SetVolumeLabelA` | stdcall | Stub | `src/win32/kernel32.zig:173` (`stub_args2`) |
| `QueryDosDeviceW` | stdcall | Stub | `src/win32/kernel32.zig:174` (`stub_args3`) |
| `OpenMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1258` (`kernel32_sync.OpenMutexA`) |
| `GetVolumeInformationA` | stdcall | Stub | `src/win32/kernel32.zig:176` (`stub_args8`) |
| `GetShortPathNameA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:363` (`kernel32_path.GetShortPathNameA`) |
| `GetProfileIntA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:735` (`kernel32_profile.GetProfileIntA`) |
| `GetPrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:296` (`kernel32_profile.GetPrivateProfileSectionA`) |
| `FlushInstructionCache` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:633` (`kernel32_mem.FlushInstructionCache`) |
| `ExpandEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2314` (`kernel32_process.ExpandEnvironmentStringsA`) |
| `EnumSystemCodePagesA` | stdcall | Stub | `src/win32/kernel32.zig:182` (`stub_args2`) |
| `EnumResourceNamesA` | stdcall | Stub | `src/win32/kernel32.zig:183` (`stub_args4`) |
| `SetVolumeLabelW` | stdcall | Stub | `src/win32/kernel32.zig:184` (`stub_args2`) |
| `DuplicateHandle` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1367` (`kernel32_sync.DuplicateHandle`) |
| `ReadProcessMemory` | stdcall | Stub | `src/win32/kernel32.zig:186` (`stub_args5`) |
| `GenerateConsoleCtrlEvent` | stdcall | Stub | `src/win32/kernel32.zig:187` (`stub_args2`) |
| `FindFirstFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1682` (`kernel32_file.FindFirstFileW`) |
| `FindNextFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1693` (`kernel32_file.FindNextFileW`) |
| `GetExitCodeThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2181` (`kernel32_process.GetExitCodeThread`) |
| `SetThreadAffinityMask` | stdcall | Stub | `src/win32/kernel32.zig:191` (`stub_args2`) |
| `SignalObjectAndWait` | stdcall | Partially implemented | `src/win32/kernel32.zig:500` (`SignalObjectAndWait`) |
| `GetEnvironmentStrings` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1399` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsA` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1399` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsW` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1407` (`kernel32_process.GetEnvironmentStringsW`) |
| `FreeEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1439` (`kernel32_process.FreeEnvironmentStringsA`) |
| `FreeEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1444` (`kernel32_process.FreeEnvironmentStringsW`) |
| `GetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:676` (`kernel32_process.GetEnvironmentVariableA`) |
| `SetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:587` (`kernel32_process.SetEnvironmentVariableA`) |
| `InitializeCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:127` (`kernel32_sync.InitializeCriticalSection`) |
| `EnterCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:137` (`kernel32_sync.EnterCriticalSection`) |
| `LeaveCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:164` (`kernel32_sync.LeaveCriticalSection`) |
| `DeleteCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:182` (`kernel32_sync.DeleteCriticalSection`) |
| `InterlockedIncrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:56` (`kernel32_sync.InterlockedIncrement`) |
| `InterlockedDecrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:60` (`kernel32_sync.InterlockedDecrement`) |
| `InterlockedExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1420` (`kernel32_sync.InterlockedExchange`) |
| `CreateEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:624` (`kernel32_sync.CreateEventA`) |
| `SetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:644` (`kernel32_sync.SetEvent`) |
| `ResetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:663` (`kernel32_sync.ResetEvent`) |
| `OpenEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:701` (`kernel32_sync.OpenEventA`) |
| `CreateMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1240` (`kernel32_sync.CreateMutexA`) |
| `ReleaseMutex` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1276` (`kernel32_sync.ReleaseMutex`) |
| `CreateSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1295` (`kernel32_sync.CreateSemaphoreA`) |
| `OpenSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1318` (`kernel32_sync.OpenSemaphoreA`) |
| `WaitForSingleObject` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:721` (`kernel32_sync.WaitForSingleObject`) |
| `WaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1001` (`kernel32_sync.WaitForMultipleObjects`) |
| `ReleaseSemaphore` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1336` (`kernel32_sync.ReleaseSemaphore`) |
| `TlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1169` (`kernel32_sync.TlsAlloc`) |
| `TlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1185` (`kernel32_sync.TlsGetValue`) |
| `TlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1197` (`kernel32_sync.TlsSetValue`) |
| `TlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1219` (`kernel32_sync.TlsFree`) |
| `GetTickCount` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:153` (`kernel32_time.GetTickCount`) |
| `GetTickCount64` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:166` (`kernel32_time.GetTickCount64`) |
| `Sleep` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:174` (`kernel32_time.Sleep`) |
| `QueryPerformanceCounter` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:28` (`kernel32_time.QueryPerformanceCounter`) |
| `QueryPerformanceFrequency` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:40` (`kernel32_time.QueryPerformanceFrequency`) |
| `GetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:79` (`kernel32_time.GetLocalTime`) |
| `GetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:250` (`kernel32_time.GetSystemTime`) |
| `GetSystemTimeAsFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:135` (`kernel32_time.GetSystemTimeAsFileTime`) |
| `GetSystemTimeAdjustment` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:145` (`kernel32_time.GetSystemTimeAdjustment`) |
| `GetTimeZoneInformation` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:18` (`kernel32_time.GetTimeZoneInformation`) |
| `SystemTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:259` (`kernel32_time.SystemTimeToFileTime`) |
| `FileTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:291` (`kernel32_time.FileTimeToSystemTime`) |
| `FileTimeToLocalFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:367` (`kernel32_time.FileTimeToLocalFileTime`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:381` (`kernel32_time.LocalFileTimeToFileTime`) |
| `SystemTimeToTzSpecificLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:394` (`kernel32_time.SystemTimeToTzSpecificLocalTime`) |
| `TzSpecificLocalTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:411` (`kernel32_time.TzSpecificLocalTimeToSystemTime`) |
| `GetVersion` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:189` (`kernel32_time.GetVersion`) |
| `GetVersionExA` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:50` (`kernel32_time.GetVersionExA`) |
| `GetUserDefaultLangID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:952` (`kernel32_locale.GetUserDefaultLangID`) |
| `GetACP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetOEMCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetCPInfo` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:50` (`kernel32_locale.GetCPInfo`) |
| `IsValidCodePage` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:67` (`kernel32_locale.IsValidCodePage`) |
| `IsDBCSLeadByte` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:81` (`kernel32_locale.IsDBCSLeadByte`) |
| `IsDBCSLeadByteEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:73` (`kernel32_locale.IsDBCSLeadByteEx`) |
| `MultiByteToWideChar` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:136` (`kernel32_locale.MultiByteToWideChar`) |
| `WideCharToMultiByte` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:164` (`kernel32_locale.WideCharToMultiByte`) |
| `FormatMessageA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:207` (`kernel32_locale.FormatMessageA`) |
| `GetStringTypeW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:409` (`kernel32_locale.GetStringTypeW`) |
| `GetStringTypeA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:415` (`kernel32_locale.GetStringTypeA`) |
| `CompareStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:508` (`kernel32_locale.CompareStringA`) |
| `CompareStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:515` (`kernel32_locale.CompareStringW`) |
| `LCMapStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:443` (`kernel32_locale.LCMapStringA`) |
| `LCMapStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:451` (`kernel32_locale.LCMapStringW`) |
| `GetSystemDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:553` (`kernel32_locale.GetSystemDefaultLCID`) |
| `GetUserDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:559` (`kernel32_locale.GetUserDefaultLCID`) |
| `GetLocaleInfoA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:661` (`kernel32_locale.GetLocaleInfoA`) |
| `GetLocaleInfoW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:668` (`kernel32_locale.GetLocaleInfoW`) |
| `GetThreadLocale` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:696` (`kernel32_locale.GetThreadLocale`) |
| `IsValidLocale` | stdcall | No-op fallback | `src/win32/kernel32/locale.zig:565` (`kernel32_locale.stub_IsValidLocale`) |
| `EnumSystemLocalesA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:573` (`kernel32_locale.EnumSystemLocalesA`) |
| `GetDateFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:812` (`kernel32_locale.stub_GetDateFormatA`) |
| `GetTimeFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:832` (`kernel32_locale.stub_GetTimeFormatA`) |
| `lstrcpynA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:902` (`kernel32_locale.lstrcpynA`) |
| `lstrcmpA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:926` (`kernel32_locale.lstrcmpA`) |
| `lstrcpyA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:878` (`kernel32_locale.lstrcpyA`) |
| `lstrlenA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:914` (`kernel32_locale.lstrlenA`) |
| `lstrcatA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:890` (`kernel32_locale.lstrcatA`) |
| `lstrcmpiA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:932` (`kernel32_locale.lstrcmpiA`) |
| `lstrcpyW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:884` (`kernel32_locale.lstrcpyW`) |
| `lstrcpynW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:908` (`kernel32_locale.lstrcpynW`) |
| `lstrcatW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:896` (`kernel32_locale.lstrcatW`) |
| `lstrcmpW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:938` (`kernel32_locale.lstrcmpW`) |
| `lstrcmpiW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:946` (`kernel32_locale.lstrcmpiW`) |
| `lstrlenW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:920` (`kernel32_locale.lstrlenW`) |
| `FormatMessageW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:215` (`kernel32_locale.FormatMessageW`) |
| `FoldStringW` | stdcall | Stub | `src/win32/kernel32.zig:287` (`stub_args5`) |
| `GetDateFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:819` (`kernel32_locale.stub_GetDateFormatW`) |
| `GetTimeFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:839` (`kernel32_locale.stub_GetTimeFormatW`) |
| `RaiseException` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:97` (`kernel32_error.RaiseException`) |
| `SetUnhandledExceptionFilter` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:542` (`kernel32_error.SetUnhandledExceptionFilter`) |
| `UnhandledExceptionFilter` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:114` (`kernel32_process.UnhandledExceptionFilter`) |
| `RtlUnwind` | stdcall | Fully implemented | `src/win32/kernel32/error.zig:262` (`kernel32_error.RtlUnwind`) |
| `FatalAppExitA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:558` (`kernel32_error.FatalAppExitA`) |
| `SetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:510` (`kernel32_error.SetLastError`) |
| `GetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:532` (`kernel32_error.GetLastError`) |
| `SetErrorMode` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:552` (`kernel32_error.SetErrorMode`) |
| `GetSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:16` (`kernel32_sysinfo.GetSystemInfo`) |
| `IsProcessorFeaturePresent` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:36` (`kernel32_sysinfo.IsProcessorFeaturePresent`) |
| `IsBadReadPtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:52` (`kernel32_sysinfo.IsBadReadPtr`) |
| `IsBadWritePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:59` (`kernel32_sysinfo.IsBadWritePtr`) |
| `IsBadCodePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:66` (`kernel32_sysinfo.IsBadCodePtr`) |
| `IsBadStringPtrA` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:72` (`kernel32_sysinfo.IsBadStringPtrA`) |
| `IsBadStringPtrW` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:79` (`kernel32_sysinfo.IsBadStringPtrW`) |
| `MulDiv` | stdcall | Fully implemented | `src/win32/kernel32/sysinfo.zig:88` (`kernel32_sysinfo.MulDiv`) |
| `Beep` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:153` (`kernel32_sysinfo.stub_Beep`) |
| `OutputDebugStringA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:566` (`kernel32_error.OutputDebugStringA`) |
| `GetConsoleMode` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:15` (`kernel32_console.GetConsoleMode`) |
| `GetConsoleCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetConsoleScreenBufferInfo` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:22` (`kernel32_console.GetConsoleScreenBufferInfo`) |
| `SetConsoleTitleA` | stdcall | Stub | `src/win32/kernel32.zig:325` (`stub_args1`) |
| `FreeConsole` | stdcall | Stub | `src/win32/kernel32.zig:326` (`stub_args0`) |
| `AllocConsole` | stdcall | Stub | `src/win32/kernel32.zig:327` (`stub_args0`) |
| `ReadConsoleInputA` | stdcall | Stub | `src/win32/kernel32.zig:328` (`stub_args4`) |
| `WriteConsoleA` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:94` (`kernel32_console.WriteConsoleA`) |
| `WriteConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:72` (`kernel32_console.WriteConsoleW`) |
| `GetCurrentDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:30` (`kernel32_path.GetCurrentDirectoryA`) |
| `SetCurrentDirectoryA` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:66` (`kernel32_path.SetCurrentDirectoryA`) |
| `GetWindowsDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:171` (`kernel32_path.GetWindowsDirectoryA`) |
| `GetFullPathNameA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:186` (`kernel32_path.GetFullPathNameA`) |
| `CreateDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:235` (`kernel32_path.CreateDirectoryA`) |
| `SetFileApisToOEM` | stdcall | Stub | `src/win32/kernel32/sysinfo.zig:161` (`kernel32_sysinfo.stub_SetFileApisToOEM`) |
| `AreFileApisANSI` | stdcall | Fully implemented | `src/win32/kernel32/console.zig:102` (`kernel32_console.AreFileApisANSI`) |
| `LoadLibraryExA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:214` (`kernel32_process.LoadLibraryExA`) |
| `GetDriveTypeA` | stdcall | No-op fallback | `src/win32/kernel32/path.zig:343` (`kernel32_path.stub_GetDriveTypeA`) |
| `MoveFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:849` (`kernel32_file.MoveFileA`) |
| `FindFirstFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1466` (`kernel32_file.FindFirstFileExA`) |
| `SleepEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:190` (`kernel32_sysinfo.SleepEx`) |
| `GlobalMemoryStatusEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:167` (`kernel32_sysinfo.GlobalMemoryStatusEx`) |
| `GetPrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:207` (`kernel32_profile.GetPrivateProfileStringA`) |
| `GetPrivateProfileIntA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:257` (`kernel32_profile.GetPrivateProfileIntA`) |
| `WritePrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:515` (`kernel32_profile.stub_WritePrivateProfileStringA`) |
| `GetProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:723` (`kernel32_profile.GetProfileStringA`) |
| `FindResourceA` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:64` (`kernel32_resource.FindResourceA`) |
| `FindResourceW` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:70` (`kernel32_resource.FindResourceW`) |
| `LoadResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:97` (`kernel32_resource.LoadResource`) |
| `SizeofResource` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:107` (`kernel32_resource.stub_SizeofResource`) |
| `LockResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:130` (`kernel32_resource.LockResource`) |
| `OpenFile` | stdcall | Stub | `src/win32/kernel32/file.zig:1703` (`kernel32_file.stub_OpenFile`) |
| `DeviceIoControl` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:558` (`kernel32_file.DeviceIoControl`) |
| `GetModuleHandleW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:442` (`kernel32_process.GetModuleHandleW`) |
| `CreateEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:631` (`kernel32_sync.CreateEventW`) |
| `GetStartupInfoW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:431` (`kernel32_process.GetStartupInfoA`) |
| `GlobalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:601` (`kernel32_mem.GlobalReAlloc`) |
| `GetProfileIntW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:741` (`kernel32_profile.GetProfileIntW`) |
| `GetProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:729` (`kernel32_profile.GetProfileStringW`) |
| `WriteProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:747` (`kernel32_profile.WriteProfileStringW`) |
| `GetPrivateProfileIntW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:274` (`kernel32_profile.GetPrivateProfileIntW`) |
| `GetPrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:592` (`kernel32_profile.GetPrivateProfileStringW`) |
| `WritePrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:521` (`kernel32_profile.stub_WritePrivateProfileStringW`) |
| `CreateProcessW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1368` (`kernel32_process.CreateProcessW`) |
| `ExpandEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2320` (`kernel32_process.ExpandEnvironmentStringsW`) |
| `CreateDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:243` (`kernel32_path.CreateDirectoryW`) |
| `SetCurrentDirectoryW` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:72` (`kernel32_path.SetCurrentDirectoryW`) |
| `GetCurrentDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:49` (`kernel32_path.GetCurrentDirectoryW`) |
| `GetShortPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:354` (`kernel32_path.GetLongPathNameW`) |
| `GetNumberFormatW` | stdcall | Stub | `src/win32/kernel32.zig:373` (`stub_args6`) |
| `GetVersionExW` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:56` (`kernel32_time.GetVersionExW`) |
| `GetComputerNameW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2275` (`kernel32_process.GetComputerNameW`) |
| `GetComputerNameA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2270` (`kernel32_process.GetComputerNameA`) |
| `GlobalAddAtomA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2240` (`kernel32_process.GlobalAddAtomA`) |
| `GlobalDeleteAtom` | stdcall | Stub | `src/win32/kernel32.zig:378` (`stub_args1`) |
| `GetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:681` (`kernel32_process.GetEnvironmentVariableW`) |
| `SetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:594` (`kernel32_process.SetEnvironmentVariableW`) |
| `OutputDebugStringW` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:576` (`kernel32_error.OutputDebugStringW`) |
| `SetConsoleTitleW` | stdcall | Stub | `src/win32/kernel32.zig:382` (`stub_args1`) |
| `GetWindowsDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:176` (`kernel32_path.GetWindowsDirectoryW`) |
| `GetFullPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:192` (`kernel32_path.GetFullPathNameW`) |
| `GetSystemDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1340` (`kernel32_file.GetSystemDirectoryW`) |
| `GlobalCompact` | stdcall | Stub | `src/win32/kernel32.zig:387` (`stub_args1`) |
| `FlushConsoleInputBuffer` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:107` (`kernel32_console.stub_ret_true_1`) |
| `FillConsoleOutputCharacterW` | stdcall | Stub | `src/win32/kernel32.zig:389` (`stub_args5`) |
| `SetConsoleCursorPosition` | stdcall | Stub | `src/win32/kernel32.zig:390` (`stub_args2`) |
| `ReadConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:40` (`kernel32_console.ReadConsoleW`) |
| `SetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:225` (`kernel32_time.SetLocalTime`) |
| `SetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:239` (`kernel32_time.SetSystemTime`) |
| `SetConsoleMode` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetVDMCurrentDirectories` | stdcall | Stub | `src/win32/kernel32.zig:395` (`stub_args2`) |
| `GetBinaryTypeW` | stdcall | Stub | `src/win32/kernel32.zig:396` (`stub_args2`) |
| `MoveFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:866` (`kernel32_file.MoveFileExW`) |
| `MoveFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:862` (`kernel32_file.MoveFileExA`) |
| `SearchPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:947` (`kernel32_file.SearchPathW`) |
| `GetVolumeInformationW` | stdcall | Stub | `src/win32/kernel32.zig:400` (`stub_args8`) |
| `GetConsoleTitleW` | stdcall | Stub | `src/win32/kernel32.zig:401` (`stub_args2`) |
| `GetDriveTypeW` | stdcall | Stub | `src/win32/kernel32/path.zig:350` (`kernel32_path.stub_GetDriveTypeW`) |
| `GetFileAttributesExW` | stdcall | Stub | `src/win32/kernel32.zig:403` (`stub_args3`) |
| `ScrollConsoleScreenBufferW` | stdcall | Stub | `src/win32/kernel32.zig:404` (`stub_args5`) |
| `SetConsoleTextAttribute` | stdcall | Stub | `src/win32/kernel32.zig:405` (`stub_args2`) |
| `FillConsoleOutputAttribute` | stdcall | Stub | `src/win32/kernel32.zig:406` (`stub_args5`) |
| `SetFileAttributesW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1482` (`kernel32_file.SetFileAttributesW`) |
| `CopyFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1569` (`kernel32_file.CopyFileW`) |
| `RemoveDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:320` (`kernel32_path.RemoveDirectoryW`) |
| `RemoveDirectoryA` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:301` (`kernel32_path.RemoveDirectoryA`) |
| `CompareFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:200` (`kernel32_time.CompareFileTime`) |
| `GetConsoleOutputCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `SetThreadLocale` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:107` (`kernel32_console.stub_ret_true_1`) |
| `CmdBatNotification` | stdcall | Stub | `src/win32/kernel32.zig:414` (`stub_args1`) |
| `MoveFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:854` (`kernel32_file.MoveFileW`) |
| `GetDiskFreeSpaceExW` | stdcall | Stub | `src/win32/kernel32.zig:416` (`stub_args4`) |
| `GetTempPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:798` (`kernel32_file.GetTempPathW`) |
| `GetTempFileNameW` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:813` (`kernel32_file.GetTempFileNameW`) |
| `CreateMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1247` (`kernel32_sync.CreateMutexW`) |
| `OpenMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1267` (`kernel32_sync.OpenMutexW`) |
| `SetProcessShutdownParameters` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetPriorityClass` | stdcall | Stub | `src/win32/kernel32/process.zig:2034` (`kernel32_process.stub_GetPriorityClass`) |
| `SetProcessAffinityMask` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetProcessAffinityMask` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:8` (`kernel32_sysinfo.GetProcessAffinityMask`) |
| `VerifyVersionInfoW` | stdcall | Stub | `src/win32/kernel32.zig:425` (`stub_args4`) |
| `DeleteAtom` | stdcall | Stub | `src/win32/kernel32.zig:427` (`stub_args1`) |
| `GlobalAddAtomW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2250` (`kernel32_process.GlobalAddAtomW`) |
| `GlobalGetAtomNameW` | stdcall | Stub | `src/win32/kernel32.zig:429` (`stub_args3`) |
| `EnumDateFormatsW` | stdcall | Stub | `src/win32/kernel32.zig:430` (`stub_args3`) |
| `EnumTimeFormatsW` | stdcall | Stub | `src/win32/kernel32.zig:431` (`stub_args3`) |
| `InterlockedCompareExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1413` (`kernel32_sync.InterlockedCompareExchange`) |
| `FreeResource` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:137` (`kernel32_resource.FreeResource`) |
| `FindFirstChangeNotificationW` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1431` (`kernel32_sync.stub_FindFirstChangeNotificationW`) |
| `FindNextChangeNotification` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1441` (`kernel32_sync.stub_FindNextChangeNotification`) |
| `FindCloseChangeNotification` | stdcall | Stub | `src/win32/kernel32.zig:438` (`stub_args1`) |
| `GetLongPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:354` (`kernel32_path.GetLongPathNameW`) |
| `GetPrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:302` (`kernel32_profile.GetPrivateProfileSectionW`) |
| `WritePrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:560` (`kernel32_profile.stub_WritePrivateProfileSectionW`) |
| `TerminateThread` | stdcall | Stub | `src/win32/kernel32.zig:444` (`stub_args2`) |
| `FileTimeToDosDateTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:326` (`kernel32_time.FileTimeToDosDateTime`) |
| `LoadLibraryExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:221` (`kernel32_process.LoadLibraryExW`) |
| `GetModuleHandleExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:449` (`kernel32_process.GetModuleHandleExW`) |
| `IsDebuggerPresent` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2040` (`kernel32_process.IsDebuggerPresent`) |
| `GetNativeSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:30` (`kernel32_sysinfo.GetNativeSystemInfo`) |
| `InitializeSListHead` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1449` (`kernel32_sync.InitializeSListHead`) |
| `InterlockedFlushSList` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1457` (`kernel32_sync.InterlockedFlushSList`) |
| `InitializeCriticalSectionEx` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1470` (`kernel32_sync.InitializeCriticalSectionEx`) |
| `InitializeCriticalSectionAndSpinCount` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1477` (`kernel32_sync.InitializeCriticalSectionAndSpinCount`) |
| `EncodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1486` (`kernel32_sync.EncodePointer`) |
| `DecodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1491` (`kernel32_sync.DecodePointer`) |
| `FlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1514` (`kernel32_sync.FlsAlloc`) |
| `FlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1533` (`kernel32_sync.FlsGetValue`) |
| `FlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1548` (`kernel32_sync.FlsSetValue`) |
| `FlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1560` (`kernel32_sync.FlsFree`) |
| `GetFileSizeEx` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1438` (`kernel32_file.GetFileSizeEx`) |
| `SetFilePointerEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1449` (`kernel32_file.SetFilePointerEx`) |
| `FindFirstFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1458` (`kernel32_file.FindFirstFileExW`) |
| `LCMapStringEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:595` (`kernel32_locale.LCMapStringEx`) |
| `EnumSystemLocalesW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:580` (`kernel32_locale.EnumSystemLocalesW`) |
| `AcquireSRWLockExclusive` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:215` (`kernel32_sync.AcquireSRWLockExclusive`) |
| `ReleaseSRWLockExclusive` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:239` (`kernel32_sync.ReleaseSRWLock`) |
| `AcquireSRWLockShared` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:220` (`kernel32_sync.AcquireSRWLockShared`) |
| `ReleaseSRWLockShared` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:239` (`kernel32_sync.ReleaseSRWLock`) |
| `InitializeSRWLock` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:210` (`kernel32_sync.InitializeSRWLock`) |
| `CreateToolhelp32Snapshot` | stdcall | Stub | `src/win32/kernel32.zig:517` (`noSnapshot`) |
| `Module32First` | stdcall | Stub | `src/win32/kernel32.zig:477` (`stub_args2`) |
| `Module32Next` | stdcall | Stub | `src/win32/kernel32.zig:478` (`stub_args2`) |
| `K32GetModuleFileNameExW` | stdcall | Stub | `src/win32/kernel32.zig:479` (`stub_args4`) |
| `RtlCaptureContext` | stdcall | Stub | `src/win32/kernel32.zig:480` (`stub_args1`) |
| `RtlCaptureStackBackTrace` | stdcall | Stub | `src/win32/kernel32.zig:481` (`stub_args4`) |
| `OpenEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:710` (`kernel32_sync.OpenEventW`) |
| `OpenFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1401` (`kernel32_file.OpenFileMappingW`) |
| `GetDiskFreeSpaceW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1427` (`kernel32_file.GetDiskFreeSpaceA`) |
| `GetLogicalDriveStringsW` | stdcall | Stub | `src/win32/kernel32.zig:487` (`stub_args2`) |
| `CreateSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1302` (`kernel32_sync.CreateSemaphoreW`) |
| `OpenSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1327` (`kernel32_sync.OpenSemaphoreW`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:381` (`kernel32_time.LocalFileTimeToFileTime`) |
| `DosDateTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:353` (`kernel32_time.DosDateTimeToFileTime`) |
| `PulseEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:676` (`kernel32_sync.PulseEvent`) |
