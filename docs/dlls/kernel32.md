# `kernel32.dll` API Coverage

- **Registration module:** `src/win32/kernel32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/kernel32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 391 (Full: 20, Partial: 252, Stub / No-op: 119, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CreateFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:183` (`kernel32_file.CreateFileA`) |
| `CreateFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1950` (`kernel32_file.CreateFileW`) |
| `CloseHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:706` (`kernel32_file.CloseHandle`) |
| `ReadFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:794` (`kernel32_file.ReadFile`) |
| `WriteFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1928` (`kernel32_file.WriteFile`) |
| `SetFilePointer` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:770` (`kernel32_file.SetFilePointer`) |
| `SetEndOfFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1023` (`kernel32_file.SetEndOfFile`) |
| `GetFileSize` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:82` (`kernel32_file.GetFileSize`) |
| `GetFileType` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:101` (`kernel32_file.GetFileType`) |
| `GetFileInformationByHandle` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:158` (`kernel32_file.GetFileInformationByHandle`) |
| `GetFileAttributesA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:56` (`kernel32_file.GetFileAttributesA`) |
| `GetFileAttributesW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2017` (`kernel32_file.GetFileAttributesW`) |
| `SetFileAttributesA` | stdcall | Stub | `src/win32/kernel32/file.zig:2104` (`kernel32_file.stub_SetFileAttributesA`) |
| `GetStdHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:819` (`kernel32_file.GetStdHandle`) |
| `SetStdHandle` | stdcall | Stub | `src/win32/kernel32/file.zig:2428` (`kernel32_file.stub_SetStdHandle`) |
| `FlushFileBuffers` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2115` (`kernel32_file.FlushFileBuffers`) |
| `DeleteFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:991` (`kernel32_file.DeleteFileA`) |
| `FindFirstFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1669` (`kernel32_file.FindFirstFileA`) |
| `FindNextFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1831` (`kernel32_file.FindNextFileA`) |
| `FindClose` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1874` (`kernel32_file.FindClose`) |
| `CreateFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:416` (`kernel32_file.CreateFileMappingA`) |
| `MapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1962` (`kernel32_file.MapViewOfFile`) |
| `MapViewOfFileEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:473` (`kernel32_file.MapViewOfFileEx`) |
| `UnmapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:631` (`kernel32_file.UnmapViewOfFile`) |
| `OpenFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1971` (`kernel32_file.stub_OpenFileMappingA`) |
| `CopyFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:2224` (`kernel32_file.CopyFileA`) |
| `SearchPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1045` (`kernel32_file.SearchPathA`) |
| `GetTempPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:850` (`kernel32_file.GetTempPathA`) |
| `GetTempFileNameA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:889` (`kernel32_file.GetTempFileNameA`) |
| `GetSystemDirectoryA` | stdcall | Stub | `src/win32/kernel32/file.zig:1902` (`kernel32_file.GetSystemDirectoryA`) |
| `GetDiskFreeSpaceA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2029` (`kernel32_file.GetDiskFreeSpaceA`) |
| `GetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2136` (`kernel32_file.GetFileTime`) |
| `SetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2186` (`kernel32_file.stub_SetFileTime`) |
| `SetHandleCount` | stdcall | Stub | `src/win32/kernel32/file.zig:2435` (`kernel32_file.SetHandleCount`) |
| `SetCommBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `ClearCommBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetCommState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SetCommState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SetCommTimeouts` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetOverlappedResult` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `CreateFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2003` (`kernel32_file.CreateFileMappingW`) |
| `DeleteFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:997` (`kernel32_file.DeleteFileW`) |
| `HeapCreate` | stdcall | Stub | `src/win32/kernel32/mem.zig:254` (`kernel32_mem.HeapCreate`) |
| `HeapDestroy` | stdcall | Stub | `src/win32/kernel32/mem.zig:264` (`kernel32_mem.HeapDestroy`) |
| `HeapAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:278` (`kernel32_mem.HeapAlloc`) |
| `HeapReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:446` (`kernel32_mem.HeapReAlloc`) |
| `HeapFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:466` (`kernel32_mem.HeapFree`) |
| `HeapSetInformation` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `HeapSize` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:131` (`kernel32_sysinfo.HeapSize`) |
| `HeapValidate` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:144` (`kernel32_sysinfo.stub_HeapValidate`) |
| `GetProcessHeap` | stdcall | Stub | `src/win32/kernel32/mem.zig:271` (`kernel32_mem.GetProcessHeap`) |
| `LocalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:502` (`kernel32_mem.LocalAlloc`) |
| `LocalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:510` (`kernel32_mem.LocalFree`) |
| `GlobalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:577` (`kernel32_mem.GlobalAlloc`) |
| `GlobalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:591` (`kernel32_mem.GlobalFree`) |
| `GlobalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:599` (`kernel32_mem.GlobalLock`) |
| `GlobalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:606` (`kernel32_mem.GlobalUnlock`) |
| `GlobalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:613` (`kernel32_mem.GlobalSize`) |
| `GlobalHandle` | stdcall | Stub | `src/win32/kernel32/mem.zig:666` (`kernel32_mem.GlobalHandle`) |
| `GlobalMemoryStatus` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:555` (`kernel32_mem.GlobalMemoryStatus`) |
| `VirtualAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:26` (`kernel32_mem.VirtualAlloc`) |
| `VirtualFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:115` (`kernel32_mem.VirtualFree`) |
| `VirtualProtect` | stdcall | Stub | `src/win32/kernel32/mem.zig:636` (`kernel32_mem.VirtualProtect`) |
| `VirtualQuery` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:235` (`kernel32_mem.VirtualQuery`) |
| `LocalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:517` (`kernel32_mem.LocalLock`) |
| `LocalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:524` (`kernel32_mem.LocalUnlock`) |
| `LocalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:531` (`kernel32_mem.LocalSize`) |
| `LocalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:541` (`kernel32_mem.LocalReAlloc`) |
| `ExitProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:144` (`kernel32_process.ExitProcess`) |
| `CreateProcessA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1113` (`kernel32_process.CreateProcessA`) |
| `GetCurrentProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:716` (`kernel32_process.GetCurrentProcess`) |
| `GetCurrentProcessId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:725` (`kernel32_process.GetCurrentProcessId`) |
| `GetCurrentThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2293` (`kernel32_process.GetCurrentThread`) |
| `GetCurrentThreadId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:730` (`kernel32_process.GetCurrentThreadId`) |
| `CreateThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2049` (`kernel32_process.CreateThread`) |
| `ExitThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2095` (`kernel32_process.ExitThread`) |
| `GetStartupInfoA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:524` (`kernel32_process.GetStartupInfoA`) |
| `GetCommandLineA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:621` (`kernel32_process.GetCommandLineA`) |
| `GetCommandLineW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2151` (`kernel32_process.GetCommandLineW`) |
| `LoadLibraryA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:181` (`kernel32_process.LoadLibraryA`) |
| `LoadLibraryW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2183` (`kernel32_process.LoadLibraryW`) |
| `FreeLibrary` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2298` (`kernel32_process.stub_FreeLibrary`) |
| `GetModuleHandleA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:530` (`kernel32_process.GetModuleHandleA`) |
| `GetProcAddress` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:438` (`kernel32_process.GetProcAddress`) |
| `GetModuleFileNameA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2421` (`kernel32_process.GetModuleFileNameA_Full`) |
| `GetModuleFileNameW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2118` (`kernel32_process.GetModuleFileNameW`) |
| `SetConsoleCtrlHandler` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:167` (`kernel32_process.stub_SetConsoleCtrlHandler`) |
| `DisableThreadLibraryCalls` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:174` (`kernel32_process.stub_DisableThreadLibraryCalls`) |
| `OpenProcess` | stdcall | Stub | `src/win32/kernel32/process.zig:2195` (`kernel32_process.stub_OpenProcess`) |
| `TerminateProcess` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2324` (`kernel32_process.stub_TerminateProcess`) |
| `SetPriorityClass` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2304` (`kernel32_process.stub_SetPriorityClass`) |
| `SetThreadPriority` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2311` (`kernel32_process.stub_SetThreadPriority`) |
| `ResumeThread` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2318` (`kernel32_process.stub_ResumeThread`) |
| `SuspendThread` | stdcall | Stub | `src/win32/kernel32/process.zig:2413` (`kernel32_process.stub_SuspendThread`) |
| `GetProcessTimes` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetThreadTimes` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetExitCodeProcess` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2378` (`kernel32_process.GetExitCodeProcess`) |
| `DebugBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `SetHandleInformation` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2204` (`kernel32_process.stub_SetHandleInformation`) |
| `CreatePipe` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2212` (`kernel32_process.CreatePipe`) |
| `PeekNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args6`) |
| `SetNamedPipeHandleState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `TransactNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args7`) |
| `CreateNamedPipeW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args8`) |
| `DisconnectNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `WaitNamedPipeA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `ConnectNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `WinExec` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `WriteProcessMemory` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `WritePrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:791` (`kernel32_profile.stub_WritePrivateProfileSectionA`) |
| `WaitForMultipleObjectsEx` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetVolumeLabelA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `QueryDosDeviceW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `OpenMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1036` (`kernel32_sync.OpenMutexA`) |
| `GetVolumeInformationA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args8`) |
| `GetShortPathNameA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `GetProfileIntA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `GetPrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:275` (`kernel32_profile.GetPrivateProfileSectionA`) |
| `FlushInstructionCache` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:655` (`kernel32_mem.FlushInstructionCache`) |
| `ExpandEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2663` (`kernel32_process.ExpandEnvironmentStringsA`) |
| `EnumSystemCodePagesA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `EnumResourceNamesA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `SetVolumeLabelW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `DuplicateHandle` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1142` (`kernel32_sync.DuplicateHandle`) |
| `ReadProcessMemory` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GenerateConsoleCtrlEvent` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FindFirstFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2442` (`kernel32_file.FindFirstFileW`) |
| `FindNextFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2469` (`kernel32_file.FindNextFileW`) |
| `GetExitCodeThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2397` (`kernel32_process.GetExitCodeThread`) |
| `SetThreadAffinityMask` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SignalObjectAndWait` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `GetEnvironmentStrings` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1519` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1519` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1562` (`kernel32_process.GetEnvironmentStringsW`) |
| `FreeEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1550` (`kernel32_process.FreeEnvironmentStringsA`) |
| `FreeEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1556` (`kernel32_process.FreeEnvironmentStringsW`) |
| `GetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:821` (`kernel32_process.GetEnvironmentVariableA`) |
| `SetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:735` (`kernel32_process.SetEnvironmentVariableA`) |
| `InitializeCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:100` (`kernel32_sync.InitializeCriticalSection`) |
| `EnterCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:108` (`kernel32_sync.EnterCriticalSection`) |
| `LeaveCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:127` (`kernel32_sync.LeaveCriticalSection`) |
| `DeleteCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:141` (`kernel32_sync.DeleteCriticalSection`) |
| `InterlockedIncrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:27` (`kernel32_sync.InterlockedIncrement`) |
| `InterlockedDecrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:31` (`kernel32_sync.InterlockedDecrement`) |
| `InterlockedExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1194` (`kernel32_sync.InterlockedExchange`) |
| `CreateEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:429` (`kernel32_sync.CreateEventA`) |
| `SetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:451` (`kernel32_sync.SetEvent`) |
| `ResetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:474` (`kernel32_sync.ResetEvent`) |
| `OpenEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:489` (`kernel32_sync.OpenEventA`) |
| `CreateMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1013` (`kernel32_sync.CreateMutexA`) |
| `ReleaseMutex` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1049` (`kernel32_sync.ReleaseMutex`) |
| `CreateSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1075` (`kernel32_sync.CreateSemaphoreA`) |
| `OpenSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1098` (`kernel32_sync.OpenSemaphoreA`) |
| `WaitForSingleObject` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:504` (`kernel32_sync.WaitForSingleObject`) |
| `WaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:807` (`kernel32_sync.WaitForMultipleObjects`) |
| `ReleaseSemaphore` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1111` (`kernel32_sync.ReleaseSemaphore`) |
| `TlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:942` (`kernel32_sync.TlsAlloc`) |
| `TlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:958` (`kernel32_sync.TlsGetValue`) |
| `TlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:970` (`kernel32_sync.TlsSetValue`) |
| `TlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:992` (`kernel32_sync.TlsFree`) |
| `GetTickCount` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:150` (`kernel32_time.GetTickCount`) |
| `GetTickCount64` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:163` (`kernel32_time.GetTickCount64`) |
| `Sleep` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:171` (`kernel32_time.Sleep`) |
| `QueryPerformanceCounter` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:25` (`kernel32_time.QueryPerformanceCounter`) |
| `QueryPerformanceFrequency` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:37` (`kernel32_time.QueryPerformanceFrequency`) |
| `GetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:83` (`kernel32_time.GetLocalTime`) |
| `GetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:245` (`kernel32_time.GetSystemTime`) |
| `GetSystemTimeAsFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:132` (`kernel32_time.GetSystemTimeAsFileTime`) |
| `GetSystemTimeAdjustment` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:142` (`kernel32_time.GetSystemTimeAdjustment`) |
| `GetTimeZoneInformation` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:15` (`kernel32_time.GetTimeZoneInformation`) |
| `SystemTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:254` (`kernel32_time.SystemTimeToFileTime`) |
| `FileTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:286` (`kernel32_time.FileTimeToSystemTime`) |
| `FileTimeToLocalFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:373` (`kernel32_time.FileTimeToLocalFileTime`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:387` (`kernel32_time.LocalFileTimeToFileTime`) |
| `SystemTimeToTzSpecificLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:400` (`kernel32_time.SystemTimeToTzSpecificLocalTime`) |
| `TzSpecificLocalTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:417` (`kernel32_time.TzSpecificLocalTimeToSystemTime`) |
| `GetVersion` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:184` (`kernel32_time.GetVersion`) |
| `GetVersionExA` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:47` (`kernel32_time.GetVersionExA`) |
| `GetUserDefaultLangID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1337` (`kernel32_locale.GetUserDefaultLangID`) |
| `GetACP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:24` (`kernel32_locale.GetACP`) |
| `GetOEMCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:24` (`kernel32_locale.GetACP`) |
| `GetCPInfo` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:13` (`kernel32_locale.GetCPInfo`) |
| `IsValidCodePage` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:30` (`kernel32_locale.IsValidCodePage`) |
| `IsDBCSLeadByte` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:45` (`kernel32_locale.IsDBCSLeadByte`) |
| `IsDBCSLeadByteEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:37` (`kernel32_locale.IsDBCSLeadByteEx`) |
| `MultiByteToWideChar` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:80` (`kernel32_locale.MultiByteToWideChar`) |
| `WideCharToMultiByte` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:154` (`kernel32_locale.WideCharToMultiByte`) |
| `FormatMessageA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:234` (`kernel32_locale.FormatMessageA`) |
| `GetStringTypeW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:501` (`kernel32_locale.GetStringTypeW`) |
| `GetStringTypeA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:534` (`kernel32_locale.GetStringTypeA`) |
| `CompareStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:682` (`kernel32_locale.CompareStringA`) |
| `CompareStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:721` (`kernel32_locale.CompareStringW`) |
| `LCMapStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:571` (`kernel32_locale.LCMapStringA`) |
| `LCMapStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:623` (`kernel32_locale.LCMapStringW`) |
| `GetSystemDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:789` (`kernel32_locale.GetSystemDefaultLCID`) |
| `GetUserDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:795` (`kernel32_locale.GetUserDefaultLCID`) |
| `GetLocaleInfoA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:998` (`kernel32_locale.GetLocaleInfoA`) |
| `GetLocaleInfoW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1024` (`kernel32_locale.GetLocaleInfoW`) |
| `GetThreadLocale` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1053` (`kernel32_locale.GetThreadLocale`) |
| `IsValidLocale` | stdcall | No-op fallback | `src/win32/kernel32/locale.zig:801` (`kernel32_locale.stub_IsValidLocale`) |
| `EnumSystemLocalesA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:809` (`kernel32_locale.EnumSystemLocalesA`) |
| `GetDateFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1126` (`kernel32_locale.stub_GetDateFormatA`) |
| `GetTimeFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1168` (`kernel32_locale.stub_GetTimeFormatA`) |
| `lstrcpynA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1252` (`kernel32_locale.lstrcpynA`) |
| `lstrcmpA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1272` (`kernel32_locale.lstrcmpA`) |
| `lstrcpyA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1285` (`kernel32_locale.lstrcpyA`) |
| `lstrlenA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1296` (`kernel32_locale.lstrlenA`) |
| `lstrcatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1304` (`kernel32_locale.lstrcatA`) |
| `lstrcmpiA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1319` (`kernel32_locale.lstrcmpiA`) |
| `lstrcpyW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1359` (`kernel32_locale.lstrcpyW`) |
| `lstrcpynW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1372` (`kernel32_locale.lstrcpynW`) |
| `lstrcatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1397` (`kernel32_locale.lstrcatW`) |
| `lstrcmpW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1432` (`kernel32_locale.lstrcmpW`) |
| `lstrcmpiW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1438` (`kernel32_locale.lstrcmpiW`) |
| `lstrlenW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1352` (`kernel32_locale.lstrlenW`) |
| `FormatMessageW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:304` (`kernel32_locale.FormatMessageW`) |
| `FoldStringW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetDateFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1221` (`kernel32_locale.stub_GetDateFormatW`) |
| `GetTimeFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:1231` (`kernel32_locale.stub_GetTimeFormatW`) |
| `RaiseException` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:61` (`kernel32_error.RaiseException`) |
| `SetUnhandledExceptionFilter` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:510` (`kernel32_error.SetUnhandledExceptionFilter`) |
| `UnhandledExceptionFilter` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:74` (`kernel32_process.UnhandledExceptionFilter`) |
| `RtlUnwind` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:365` (`kernel32_error.RtlUnwind`) |
| `FatalAppExitA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:525` (`kernel32_error.FatalAppExitA`) |
| `SetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:490` (`kernel32_error.SetLastError`) |
| `GetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:499` (`kernel32_error.GetLastError`) |
| `SetErrorMode` | stdcall | Stub | `src/win32/kernel32/error.zig:518` (`kernel32_error.stub_SetErrorMode`) |
| `GetSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:16` (`kernel32_sysinfo.GetSystemInfo`) |
| `IsProcessorFeaturePresent` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:36` (`kernel32_sysinfo.IsProcessorFeaturePresent`) |
| `IsBadReadPtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:52` (`kernel32_sysinfo.IsBadReadPtr`) |
| `IsBadWritePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:59` (`kernel32_sysinfo.IsBadWritePtr`) |
| `IsBadCodePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:66` (`kernel32_sysinfo.IsBadCodePtr`) |
| `IsBadStringPtrA` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:72` (`kernel32_sysinfo.IsBadStringPtrA`) |
| `IsBadStringPtrW` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:79` (`kernel32_sysinfo.IsBadStringPtrW`) |
| `MulDiv` | stdcall | Fully implemented | `src/win32/kernel32/sysinfo.zig:88` (`kernel32_sysinfo.MulDiv`) |
| `Beep` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:153` (`kernel32_sysinfo.stub_Beep`) |
| `OutputDebugStringA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:536` (`kernel32_error.OutputDebugStringA`) |
| `GetConsoleMode` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:15` (`kernel32_console.GetConsoleMode`) |
| `GetConsoleCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:24` (`kernel32_locale.GetACP`) |
| `GetConsoleScreenBufferInfo` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:22` (`kernel32_console.GetConsoleScreenBufferInfo`) |
| `SetConsoleTitleA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `FreeConsole` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `AllocConsole` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `ReadConsoleInputA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `WriteConsoleA` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:89` (`kernel32_console.WriteConsoleA`) |
| `WriteConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:67` (`kernel32_console.WriteConsoleW`) |
| `GetCurrentDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:17` (`kernel32_path.GetCurrentDirectoryA`) |
| `SetCurrentDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:74` (`kernel32_path.SetCurrentDirectoryA`) |
| `GetWindowsDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:109` (`kernel32_path.GetWindowsDirectoryA`) |
| `GetFullPathNameA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:137` (`kernel32_path.GetFullPathNameA`) |
| `CreateDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:230` (`kernel32_path.CreateDirectoryA`) |
| `SetFileApisToOEM` | stdcall | Stub | `src/win32/kernel32/sysinfo.zig:161` (`kernel32_sysinfo.stub_SetFileApisToOEM`) |
| `AreFileApisANSI` | stdcall | Stub | `src/win32/kernel32/console.zig:112` (`kernel32_console.stub_ret_true_1`) |
| `LoadLibraryExA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2252` (`kernel32_process.LoadLibraryExA`) |
| `GetDriveTypeA` | stdcall | No-op fallback | `src/win32/kernel32/path.zig:454` (`kernel32_path.stub_GetDriveTypeA`) |
| `MoveFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:930` (`kernel32_file.MoveFileA`) |
| `FindFirstFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2094` (`kernel32_file.FindFirstFileExA`) |
| `SleepEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:190` (`kernel32_sysinfo.SleepEx`) |
| `GlobalMemoryStatusEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:167` (`kernel32_sysinfo.GlobalMemoryStatusEx`) |
| `GetPrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:145` (`kernel32_profile.GetPrivateProfileStringA`) |
| `GetPrivateProfileIntA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:220` (`kernel32_profile.GetPrivateProfileIntA`) |
| `WritePrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:640` (`kernel32_profile.stub_WritePrivateProfileStringA`) |
| `GetProfileStringA` | stdcall | Stub | `src/win32/kernel32/profile.zig:1042` (`kernel32_profile.stub_GetProfileStringA`) |
| `FindResourceA` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:44` (`kernel32_resource.FindResourceA`) |
| `FindResourceW` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:55` (`kernel32_resource.FindResourceW`) |
| `LoadResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:92` (`kernel32_resource.LoadResource`) |
| `SizeofResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:103` (`kernel32_resource.stub_SizeofResource`) |
| `LockResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:144` (`kernel32_resource.LockResource`) |
| `OpenFile` | stdcall | Stub | `src/win32/kernel32/file.zig:2483` (`kernel32_file.stub_OpenFile`) |
| `DeviceIoControl` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:598` (`kernel32_file.DeviceIoControl`) |
| `GetModuleHandleW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:582` (`kernel32_process.GetModuleHandleW`) |
| `CreateEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:429` (`kernel32_sync.CreateEventA`) |
| `GetStartupInfoW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:524` (`kernel32_process.GetStartupInfoA`) |
| `GlobalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:623` (`kernel32_mem.GlobalReAlloc`) |
| `GetProfileIntW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `GetProfileStringW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `WriteProfileStringW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `GetPrivateProfileIntW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:239` (`kernel32_profile.GetPrivateProfileIntW`) |
| `GetPrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:863` (`kernel32_profile.GetPrivateProfileStringW`) |
| `WritePrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:653` (`kernel32_profile.stub_WritePrivateProfileStringW`) |
| `CreateProcessW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1475` (`kernel32_process.CreateProcessW`) |
| `ExpandEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2679` (`kernel32_process.ExpandEnvironmentStringsW`) |
| `CreateDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:237` (`kernel32_path.CreateDirectoryW`) |
| `SetCurrentDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:89` (`kernel32_path.SetCurrentDirectoryW`) |
| `GetCurrentDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:49` (`kernel32_path.GetCurrentDirectoryW`) |
| `GetShortPathNameW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `GetNumberFormatW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args6`) |
| `GetVersionExW` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:66` (`kernel32_time.GetVersionExW`) |
| `GetComputerNameW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2568` (`kernel32_process.GetComputerNameW`) |
| `GetComputerNameA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2552` (`kernel32_process.GetComputerNameA`) |
| `GlobalAddAtomA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2524` (`kernel32_process.GlobalAddAtomA`) |
| `GlobalDeleteAtom` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:840` (`kernel32_process.GetEnvironmentVariableW`) |
| `SetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2586` (`kernel32_process.SetEnvironmentVariableW`) |
| `OutputDebugStringW` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:546` (`kernel32_error.OutputDebugStringW`) |
| `SetConsoleTitleW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetWindowsDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:122` (`kernel32_path.GetWindowsDirectoryW`) |
| `GetFullPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:175` (`kernel32_path.GetFullPathNameW`) |
| `GetSystemDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1914` (`kernel32_file.GetSystemDirectoryW`) |
| `GlobalCompact` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `FlushConsoleInputBuffer` | stdcall | Stub | `src/win32/kernel32/console.zig:112` (`kernel32_console.stub_ret_true_1`) |
| `FillConsoleOutputCharacterW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetConsoleCursorPosition` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `ReadConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:40` (`kernel32_console.ReadConsoleW`) |
| `SetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:220` (`kernel32_time.SetLocalTime`) |
| `SetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:234` (`kernel32_time.SetSystemTime`) |
| `SetConsoleMode` | stdcall | Stub | `src/win32/kernel32/console.zig:118` (`kernel32_console.stub_ret_true_2`) |
| `GetVDMCurrentDirectories` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetBinaryTypeW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `MoveFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:983` (`kernel32_file.MoveFileExW`) |
| `MoveFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:973` (`kernel32_file.MoveFileExA`) |
| `SearchPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1192` (`kernel32_file.SearchPathW`) |
| `GetVolumeInformationW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args8`) |
| `GetConsoleTitleW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetDriveTypeW` | stdcall | Stub | `src/win32/kernel32/path.zig:461` (`kernel32_path.stub_GetDriveTypeW`) |
| `GetFileAttributesExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `ScrollConsoleScreenBufferW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetConsoleTextAttribute` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FillConsoleOutputAttribute` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetFileAttributesW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `CopyFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2265` (`kernel32_file.CopyFileW`) |
| `RemoveDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:429` (`kernel32_path.RemoveDirectoryW`) |
| `RemoveDirectoryA` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:399` (`kernel32_path.RemoveDirectoryA`) |
| `CompareFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:195` (`kernel32_time.CompareFileTime`) |
| `GetConsoleOutputCP` | stdcall | Stub | `src/win32/kernel32/console.zig:107` (`kernel32_console.stub_GetConsoleOutputCP`) |
| `SetThreadLocale` | stdcall | Stub | `src/win32/kernel32/console.zig:112` (`kernel32_console.stub_ret_true_1`) |
| `CmdBatNotification` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `MoveFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:963` (`kernel32_file.MoveFileW`) |
| `GetDiskFreeSpaceExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `GetTempPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:871` (`kernel32_file.GetTempPathW`) |
| `GetTempFileNameW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1235` (`kernel32_file.GetTempFileNameW`) |
| `CreateMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1013` (`kernel32_sync.CreateMutexA`) |
| `OpenMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1036` (`kernel32_sync.OpenMutexA`) |
| `SetProcessShutdownParameters` | stdcall | Stub | `src/win32/kernel32/console.zig:118` (`kernel32_console.stub_ret_true_2`) |
| `GetPriorityClass` | stdcall | Stub | `src/win32/kernel32/process.zig:2245` (`kernel32_process.stub_GetPriorityClass`) |
| `SetProcessAffinityMask` | stdcall | Stub | `src/win32/kernel32/console.zig:118` (`kernel32_console.stub_ret_true_2`) |
| `GetProcessAffinityMask` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:8` (`kernel32_sysinfo.GetProcessAffinityMask`) |
| `VerifyVersionInfoW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `DeleteAtom` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GlobalAddAtomW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2535` (`kernel32_process.GlobalAddAtomW`) |
| `GlobalGetAtomNameW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `EnumDateFormatsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `EnumTimeFormatsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `InterlockedCompareExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1187` (`kernel32_sync.InterlockedCompareExchange`) |
| `FreeResource` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:152` (`kernel32_resource.FreeResource`) |
| `FindFirstChangeNotificationW` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1205` (`kernel32_sync.stub_FindFirstChangeNotificationW`) |
| `FindNextChangeNotification` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1215` (`kernel32_sync.stub_FindNextChangeNotification`) |
| `FindCloseChangeNotification` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetLongPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:468` (`kernel32_path.GetLongPathNameW`) |
| `GetPrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:317` (`kernel32_profile.GetPrivateProfileSectionW`) |
| `WritePrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:803` (`kernel32_profile.stub_WritePrivateProfileSectionW`) |
| `TerminateThread` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FileTimeToDosDateTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:332` (`kernel32_time.FileTimeToDosDateTime`) |
| `LoadLibraryExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2259` (`kernel32_process.LoadLibraryExW`) |
| `GetModuleHandleExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2266` (`kernel32_process.GetModuleHandleExW`) |
| `IsDebuggerPresent` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2287` (`kernel32_process.IsDebuggerPresent`) |
| `GetNativeSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:30` (`kernel32_sysinfo.GetNativeSystemInfo`) |
| `InitializeSListHead` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1223` (`kernel32_sync.InitializeSListHead`) |
| `InterlockedFlushSList` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1231` (`kernel32_sync.InterlockedFlushSList`) |
| `InitializeCriticalSectionEx` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1244` (`kernel32_sync.InitializeCriticalSectionEx`) |
| `InitializeCriticalSectionAndSpinCount` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1251` (`kernel32_sync.InitializeCriticalSectionAndSpinCount`) |
| `EncodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1260` (`kernel32_sync.EncodePointer`) |
| `DecodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1265` (`kernel32_sync.DecodePointer`) |
| `FlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1288` (`kernel32_sync.FlsAlloc`) |
| `FlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1307` (`kernel32_sync.FlsGetValue`) |
| `FlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1322` (`kernel32_sync.FlsSetValue`) |
| `FlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1334` (`kernel32_sync.FlsFree`) |
| `GetFileSizeEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2050` (`kernel32_file.GetFileSizeEx`) |
| `SetFilePointerEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2066` (`kernel32_file.SetFilePointerEx`) |
| `FindFirstFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:2086` (`kernel32_file.FindFirstFileExW`) |
| `LCMapStringEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:859` (`kernel32_locale.LCMapStringEx`) |
| `EnumSystemLocalesW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:820` (`kernel32_locale.EnumSystemLocalesW`) |
| `AcquireSRWLockExclusive` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `ReleaseSRWLockExclusive` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `AcquireSRWLockShared` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `ReleaseSRWLockShared` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `InitializeSRWLock` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `CreateToolhelp32Snapshot` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `Module32First` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `Module32Next` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `K32GetModuleFileNameExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `RtlCaptureContext` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `RtlCaptureStackBackTrace` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `OpenEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:489` (`kernel32_sync.OpenEventA`) |
| `OpenFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1990` (`kernel32_file.OpenFileMappingW`) |
| `GetDiskFreeSpaceW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetLogicalDriveStringsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `CreateSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1075` (`kernel32_sync.CreateSemaphoreA`) |
| `OpenSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1098` (`kernel32_sync.OpenSemaphoreA`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:387` (`kernel32_time.LocalFileTimeToFileTime`) |
| `DosDateTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:359` (`kernel32_time.DosDateTimeToFileTime`) |
