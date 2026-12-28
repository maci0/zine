# `kernel32.dll` API coverage

- Registration module: `src/win32/kernel32.zig`
- Standalone DLL (`-Ddll=all`): `src/dll/kernel32_dll.zig`
- Target availability: Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- Total exports: 392 (Full: 57, Partial: 241, Stub / No-op: 94, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported functions and symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `CreateFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:263` (`kernel32_file.CreateFileA`) |
| `CreateFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1370` (`kernel32_file.CreateFileW`) |
| `CloseHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:609` (`kernel32_file.CloseHandle`) |
| `ReadFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:726` (`kernel32_file.ReadFile`) |
| `WriteFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1350` (`kernel32_file.WriteFile`) |
| `SetFilePointer` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:660` (`kernel32_file.SetFilePointer`) |
| `SetEndOfFile` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:911` (`kernel32_file.SetEndOfFile`) |
| `GetFileSize` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:144` (`kernel32_file.GetFileSize`) |
| `GetFileType` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:159` (`kernel32_file.GetFileType`) |
| `GetFileInformationByHandle` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:244` (`kernel32_file.GetFileInformationByHandle`) |
| `GetFileAttributesA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:79` (`kernel32_file.GetFileAttributesA`) |
| `GetFileAttributesW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1422` (`kernel32_file.GetFileAttributesW`) |
| `SetFileAttributesA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1478` (`kernel32_file.SetFileAttributesA`) |
| `GetStdHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:767` (`kernel32_file.GetStdHandle`) |
| `SetStdHandle` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1642` (`kernel32_file.SetStdHandle`) |
| `FlushFileBuffers` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1496` (`kernel32_file.FlushFileBuffers`) |
| `DeleteFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:889` (`kernel32_file.DeleteFileA`) |
| `FindFirstFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1253` (`kernel32_file.FindFirstFileA`) |
| `FindNextFileA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1307` (`kernel32_file.FindNextFileA`) |
| `FindClose` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1326` (`kernel32_file.FindClose`) |
| `CreateFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:441` (`kernel32_file.CreateFileMappingA`) |
| `MapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1379` (`kernel32_file.MapViewOfFile`) |
| `MapViewOfFileEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:483` (`kernel32_file.MapViewOfFileEx`) |
| `UnmapViewOfFile` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:580` (`kernel32_file.UnmapViewOfFile`) |
| `OpenFileMappingA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1388` (`kernel32_file.stub_OpenFileMappingA`) |
| `CopyFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1566` (`kernel32_file.CopyFileA`) |
| `SearchPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:931` (`kernel32_file.SearchPathA`) |
| `GetTempPathA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:783` (`kernel32_file.GetTempPathA`) |
| `GetTempFileNameA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:800` (`kernel32_file.GetTempFileNameA`) |
| `GetSystemDirectoryA` | stdcall | Stub | `src/win32/kernel32/file.zig:1338` (`kernel32_file.GetSystemDirectoryA`) |
| `GetDiskFreeSpaceA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1429` (`kernel32_file.GetDiskFreeSpaceA`) |
| `GetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1517` (`kernel32_file.GetFileTime`) |
| `SetFileTime` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1543` (`kernel32_file.stub_SetFileTime`) |
| `SetHandleCount` | stdcall | Stub | `src/win32/kernel32/file.zig:1677` (`kernel32_file.SetHandleCount`) |
| `SetCommBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `ClearCommBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetCommState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SetCommState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SetCommTimeouts` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetOverlappedResult` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:717` (`kernel32_file.GetOverlappedResult`) |
| `CreateFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1413` (`kernel32_file.CreateFileMappingW`) |
| `DeleteFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:894` (`kernel32_file.DeleteFileW`) |
| `HeapCreate` | stdcall | Stub | `src/win32/kernel32/mem.zig:275` (`kernel32_mem.HeapCreate`) |
| `HeapDestroy` | stdcall | Stub | `src/win32/kernel32/mem.zig:285` (`kernel32_mem.HeapDestroy`) |
| `HeapAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:299` (`kernel32_mem.HeapAlloc`) |
| `HeapReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:443` (`kernel32_mem.HeapReAlloc`) |
| `HeapFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:463` (`kernel32_mem.HeapFree`) |
| `HeapSetInformation` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `HeapSize` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:131` (`kernel32_sysinfo.HeapSize`) |
| `HeapValidate` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:144` (`kernel32_sysinfo.stub_HeapValidate`) |
| `GetProcessHeap` | stdcall | Stub | `src/win32/kernel32/mem.zig:292` (`kernel32_mem.GetProcessHeap`) |
| `LocalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:499` (`kernel32_mem.LocalAlloc`) |
| `LocalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:508` (`kernel32_mem.LocalFree`) |
| `GlobalAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:574` (`kernel32_mem.GlobalAlloc`) |
| `GlobalFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:588` (`kernel32_mem.GlobalFree`) |
| `GlobalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:596` (`kernel32_mem.GlobalLock`) |
| `GlobalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:603` (`kernel32_mem.GlobalUnlock`) |
| `GlobalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:610` (`kernel32_mem.GlobalSize`) |
| `GlobalHandle` | stdcall | Stub | `src/win32/kernel32/mem.zig:663` (`kernel32_mem.GlobalHandle`) |
| `GlobalMemoryStatus` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:553` (`kernel32_mem.GlobalMemoryStatus`) |
| `VirtualAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:27` (`kernel32_mem.VirtualAlloc`) |
| `VirtualFree` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:116` (`kernel32_mem.VirtualFree`) |
| `VirtualProtect` | stdcall | Stub | `src/win32/kernel32/mem.zig:633` (`kernel32_mem.VirtualProtect`) |
| `VirtualQuery` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:234` (`kernel32_mem.VirtualQuery`) |
| `LocalLock` | stdcall | Stub | `src/win32/kernel32/mem.zig:515` (`kernel32_mem.LocalLock`) |
| `LocalUnlock` | stdcall | Stub | `src/win32/kernel32/mem.zig:522` (`kernel32_mem.LocalUnlock`) |
| `LocalSize` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:529` (`kernel32_mem.LocalSize`) |
| `LocalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:539` (`kernel32_mem.LocalReAlloc`) |
| `ExitProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:162` (`kernel32_process.ExitProcess`) |
| `CreateProcessA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1202` (`kernel32_process.CreateProcessA`) |
| `GetCurrentProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:577` (`kernel32_process.GetCurrentProcess`) |
| `GetCurrentProcessId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:586` (`kernel32_process.GetCurrentProcessId`) |
| `GetCurrentThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2115` (`kernel32_process.GetCurrentThread`) |
| `GetCurrentThreadId` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:591` (`kernel32_process.GetCurrentThreadId`) |
| `CreateThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1955` (`kernel32_process.CreateThread`) |
| `ExitThread` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2011` (`kernel32_process.ExitThread`) |
| `GetStartupInfoA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:440` (`kernel32_process.GetStartupInfoA`) |
| `GetCommandLineA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:512` (`kernel32_process.GetCommandLineA`) |
| `GetCommandLineW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2043` (`kernel32_process.GetCommandLineW`) |
| `LoadLibraryA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:197` (`kernel32_process.LoadLibraryA`) |
| `LoadLibraryW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:202` (`kernel32_process.LoadLibraryW`) |
| `FreeLibrary` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2120` (`kernel32_process.stub_FreeLibrary`) |
| `GetModuleHandleA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:446` (`kernel32_process.GetModuleHandleA`) |
| `GetProcAddress` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:381` (`kernel32_process.GetProcAddress`) |
| `GetModuleFileNameA` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:746` (`kernel32_process.GetModuleFileNameA`) |
| `GetModuleFileNameW` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:751` (`kernel32_process.GetModuleFileNameW`) |
| `SetConsoleCtrlHandler` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:183` (`kernel32_process.stub_SetConsoleCtrlHandler`) |
| `DisableThreadLibraryCalls` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:190` (`kernel32_process.stub_DisableThreadLibraryCalls`) |
| `OpenProcess` | stdcall | Stub | `src/win32/kernel32/process.zig:2060` (`kernel32_process.stub_OpenProcess`) |
| `TerminateProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2212` (`kernel32_process.TerminateProcess`) |
| `SetPriorityClass` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2126` (`kernel32_process.stub_SetPriorityClass`) |
| `SetThreadPriority` | stdcall | No-op fallback | `src/win32/kernel32/process.zig:2133` (`kernel32_process.stub_SetThreadPriority`) |
| `ResumeThread` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2154` (`kernel32_process.ResumeThread`) |
| `SuspendThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2172` (`kernel32_process.SuspendThread`) |
| `GetProcessTimes` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetThreadTimes` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetExitCodeProcess` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:2237` (`kernel32_process.GetExitCodeProcess`) |
| `DebugBreak` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `SetHandleInformation` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2069` (`kernel32_process.SetHandleInformation`) |
| `CreatePipe` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2075` (`kernel32_process.CreatePipe`) |
| `PeekNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args6`) |
| `SetNamedPipeHandleState` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `TransactNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args7`) |
| `CreateNamedPipeW` | stdcall | Stub | `src/win32/kernel32.zig:512` (`noNamedPipe`) |
| `DisconnectNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `WaitNamedPipeA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `ConnectNamedPipe` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `WinExec` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `WriteProcessMemory` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `WritePrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:546` (`kernel32_profile.stub_WritePrivateProfileSectionA`) |
| `WaitForMultipleObjectsEx` | stdcall | Partially implemented | `src/win32/kernel32.zig:499` (`WaitForMultipleObjectsEx`) |
| `SetVolumeLabelA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `QueryDosDeviceW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `OpenMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1300` (`kernel32_sync.OpenMutexA`) |
| `GetVolumeInformationA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args8`) |
| `GetShortPathNameA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:362` (`kernel32_path.GetShortPathNameA`) |
| `GetProfileIntA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:732` (`kernel32_profile.GetProfileIntA`) |
| `GetPrivateProfileSectionA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:296` (`kernel32_profile.GetPrivateProfileSectionA`) |
| `FlushInstructionCache` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:652` (`kernel32_mem.FlushInstructionCache`) |
| `ExpandEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2416` (`kernel32_process.ExpandEnvironmentStringsA`) |
| `EnumSystemCodePagesA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `EnumResourceNamesA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `SetVolumeLabelW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `DuplicateHandle` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1419` (`kernel32_sync.DuplicateHandle`) |
| `ReadProcessMemory` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GenerateConsoleCtrlEvent` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FindFirstFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1684` (`kernel32_file.FindFirstFileW`) |
| `FindNextFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1695` (`kernel32_file.FindNextFileW`) |
| `GetExitCodeThread` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2251` (`kernel32_process.GetExitCodeThread`) |
| `SetThreadAffinityMask` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `SignalObjectAndWait` | stdcall | Partially implemented | `src/win32/kernel32.zig:505` (`SignalObjectAndWait`) |
| `GetEnvironmentStrings` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1425` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsA` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1425` (`kernel32_process.GetEnvironmentStringsA`) |
| `GetEnvironmentStringsW` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:1433` (`kernel32_process.GetEnvironmentStringsW`) |
| `FreeEnvironmentStringsA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1465` (`kernel32_process.FreeEnvironmentStringsA`) |
| `FreeEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1470` (`kernel32_process.FreeEnvironmentStringsW`) |
| `GetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:702` (`kernel32_process.GetEnvironmentVariableA`) |
| `SetEnvironmentVariableA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:596` (`kernel32_process.SetEnvironmentVariableA`) |
| `InitializeCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:115` (`kernel32_sync.InitializeCriticalSection`) |
| `EnterCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:125` (`kernel32_sync.EnterCriticalSection`) |
| `LeaveCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:152` (`kernel32_sync.LeaveCriticalSection`) |
| `DeleteCriticalSection` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:170` (`kernel32_sync.DeleteCriticalSection`) |
| `InterlockedIncrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:48` (`kernel32_sync.InterlockedIncrement`) |
| `InterlockedDecrement` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:52` (`kernel32_sync.InterlockedDecrement`) |
| `InterlockedExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1471` (`kernel32_sync.InterlockedExchange`) |
| `CreateEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:617` (`kernel32_sync.CreateEventA`) |
| `SetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:637` (`kernel32_sync.SetEvent`) |
| `ResetEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:665` (`kernel32_sync.ResetEvent`) |
| `OpenEventA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:703` (`kernel32_sync.OpenEventA`) |
| `CreateMutexA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1282` (`kernel32_sync.CreateMutexA`) |
| `ReleaseMutex` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1318` (`kernel32_sync.ReleaseMutex`) |
| `CreateSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1347` (`kernel32_sync.CreateSemaphoreA`) |
| `OpenSemaphoreA` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1370` (`kernel32_sync.OpenSemaphoreA`) |
| `WaitForSingleObject` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:723` (`kernel32_sync.WaitForSingleObject`) |
| `WaitForMultipleObjects` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1047` (`kernel32_sync.WaitForMultipleObjects`) |
| `ReleaseSemaphore` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1388` (`kernel32_sync.ReleaseSemaphore`) |
| `TlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1212` (`kernel32_sync.TlsAlloc`) |
| `TlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1228` (`kernel32_sync.TlsGetValue`) |
| `TlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1240` (`kernel32_sync.TlsSetValue`) |
| `TlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1261` (`kernel32_sync.TlsFree`) |
| `GetTickCount` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:151` (`kernel32_time.GetTickCount`) |
| `GetTickCount64` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:166` (`kernel32_time.GetTickCount64`) |
| `Sleep` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:174` (`kernel32_time.Sleep`) |
| `QueryPerformanceCounter` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:28` (`kernel32_time.QueryPerformanceCounter`) |
| `QueryPerformanceFrequency` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:40` (`kernel32_time.QueryPerformanceFrequency`) |
| `GetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:79` (`kernel32_time.GetLocalTime`) |
| `GetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:250` (`kernel32_time.GetSystemTime`) |
| `GetSystemTimeAsFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:133` (`kernel32_time.GetSystemTimeAsFileTime`) |
| `GetSystemTimeAdjustment` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:143` (`kernel32_time.GetSystemTimeAdjustment`) |
| `GetTimeZoneInformation` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:18` (`kernel32_time.GetTimeZoneInformation`) |
| `SystemTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:259` (`kernel32_time.SystemTimeToFileTime`) |
| `FileTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:291` (`kernel32_time.FileTimeToSystemTime`) |
| `FileTimeToLocalFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:366` (`kernel32_time.FileTimeToLocalFileTime`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:380` (`kernel32_time.LocalFileTimeToFileTime`) |
| `SystemTimeToTzSpecificLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:392` (`kernel32_time.SystemTimeToTzSpecificLocalTime`) |
| `TzSpecificLocalTimeToSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:409` (`kernel32_time.TzSpecificLocalTimeToSystemTime`) |
| `GetVersion` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:189` (`kernel32_time.GetVersion`) |
| `GetVersionExA` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:50` (`kernel32_time.GetVersionExA`) |
| `GetUserDefaultLangID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:989` (`kernel32_locale.GetUserDefaultLangID`) |
| `GetACP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetOEMCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetCPInfo` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:50` (`kernel32_locale.GetCPInfo`) |
| `IsValidCodePage` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:67` (`kernel32_locale.IsValidCodePage`) |
| `IsDBCSLeadByte` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:81` (`kernel32_locale.IsDBCSLeadByte`) |
| `IsDBCSLeadByteEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:73` (`kernel32_locale.IsDBCSLeadByteEx`) |
| `MultiByteToWideChar` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:136` (`kernel32_locale.MultiByteToWideChar`) |
| `WideCharToMultiByte` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:163` (`kernel32_locale.WideCharToMultiByte`) |
| `FormatMessageA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:245` (`kernel32_locale.FormatMessageA`) |
| `GetStringTypeW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:447` (`kernel32_locale.GetStringTypeW`) |
| `GetStringTypeA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:453` (`kernel32_locale.GetStringTypeA`) |
| `CompareStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:546` (`kernel32_locale.CompareStringA`) |
| `CompareStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:553` (`kernel32_locale.CompareStringW`) |
| `LCMapStringA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:481` (`kernel32_locale.LCMapStringA`) |
| `LCMapStringW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:489` (`kernel32_locale.LCMapStringW`) |
| `GetSystemDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:591` (`kernel32_locale.GetSystemDefaultLCID`) |
| `GetUserDefaultLCID` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:597` (`kernel32_locale.GetUserDefaultLCID`) |
| `GetLocaleInfoA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:699` (`kernel32_locale.GetLocaleInfoA`) |
| `GetLocaleInfoW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:706` (`kernel32_locale.GetLocaleInfoW`) |
| `GetThreadLocale` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:734` (`kernel32_locale.GetThreadLocale`) |
| `IsValidLocale` | stdcall | No-op fallback | `src/win32/kernel32/locale.zig:603` (`kernel32_locale.stub_IsValidLocale`) |
| `EnumSystemLocalesA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:611` (`kernel32_locale.EnumSystemLocalesA`) |
| `GetDateFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:849` (`kernel32_locale.stub_GetDateFormatA`) |
| `GetTimeFormatA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:869` (`kernel32_locale.stub_GetTimeFormatA`) |
| `lstrcpynA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:939` (`kernel32_locale.lstrcpynA`) |
| `lstrcmpA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:963` (`kernel32_locale.lstrcmpA`) |
| `lstrcpyA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:915` (`kernel32_locale.lstrcpyA`) |
| `lstrlenA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:951` (`kernel32_locale.lstrlenA`) |
| `lstrcatA` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:927` (`kernel32_locale.lstrcatA`) |
| `lstrcmpiA` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:969` (`kernel32_locale.lstrcmpiA`) |
| `lstrcpyW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:921` (`kernel32_locale.lstrcpyW`) |
| `lstrcpynW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:945` (`kernel32_locale.lstrcpynW`) |
| `lstrcatW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:933` (`kernel32_locale.lstrcatW`) |
| `lstrcmpW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:975` (`kernel32_locale.lstrcmpW`) |
| `lstrcmpiW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:983` (`kernel32_locale.lstrcmpiW`) |
| `lstrlenW` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:957` (`kernel32_locale.lstrlenW`) |
| `FormatMessageW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:253` (`kernel32_locale.FormatMessageW`) |
| `FoldStringW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `GetDateFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:856` (`kernel32_locale.stub_GetDateFormatW`) |
| `GetTimeFormatW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:876` (`kernel32_locale.stub_GetTimeFormatW`) |
| `RaiseException` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:96` (`kernel32_error.RaiseException`) |
| `SetUnhandledExceptionFilter` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:540` (`kernel32_error.SetUnhandledExceptionFilter`) |
| `UnhandledExceptionFilter` | stdcall | Fully implemented | `src/win32/kernel32/process.zig:111` (`kernel32_process.UnhandledExceptionFilter`) |
| `RtlUnwind` | stdcall | Fully implemented | `src/win32/kernel32/error.zig:260` (`kernel32_error.RtlUnwind`) |
| `FatalAppExitA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:556` (`kernel32_error.FatalAppExitA`) |
| `SetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:508` (`kernel32_error.SetLastError`) |
| `GetLastError` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:530` (`kernel32_error.GetLastError`) |
| `SetErrorMode` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:550` (`kernel32_error.SetErrorMode`) |
| `GetSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:16` (`kernel32_sysinfo.GetSystemInfo`) |
| `IsProcessorFeaturePresent` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:36` (`kernel32_sysinfo.IsProcessorFeaturePresent`) |
| `IsBadReadPtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:52` (`kernel32_sysinfo.IsBadReadPtr`) |
| `IsBadWritePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:59` (`kernel32_sysinfo.IsBadWritePtr`) |
| `IsBadCodePtr` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:66` (`kernel32_sysinfo.IsBadCodePtr`) |
| `IsBadStringPtrA` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:72` (`kernel32_sysinfo.IsBadStringPtrA`) |
| `IsBadStringPtrW` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:79` (`kernel32_sysinfo.IsBadStringPtrW`) |
| `MulDiv` | stdcall | Fully implemented | `src/win32/kernel32/sysinfo.zig:88` (`kernel32_sysinfo.MulDiv`) |
| `Beep` | stdcall | No-op fallback | `src/win32/kernel32/sysinfo.zig:153` (`kernel32_sysinfo.stub_Beep`) |
| `OutputDebugStringA` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:564` (`kernel32_error.OutputDebugStringA`) |
| `GetConsoleMode` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:15` (`kernel32_console.GetConsoleMode`) |
| `GetConsoleCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `GetConsoleScreenBufferInfo` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:22` (`kernel32_console.GetConsoleScreenBufferInfo`) |
| `SetConsoleTitleA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `FreeConsole` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `AllocConsole` | stdcall | Stub | `src/win32/shared.zig` (`stub_args0`) |
| `ReadConsoleInputA` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `WriteConsoleA` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:94` (`kernel32_console.WriteConsoleA`) |
| `WriteConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:72` (`kernel32_console.WriteConsoleW`) |
| `GetCurrentDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:30` (`kernel32_path.GetCurrentDirectoryA`) |
| `SetCurrentDirectoryA` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:66` (`kernel32_path.SetCurrentDirectoryA`) |
| `GetWindowsDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:171` (`kernel32_path.GetWindowsDirectoryA`) |
| `GetFullPathNameA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:186` (`kernel32_path.GetFullPathNameA`) |
| `CreateDirectoryA` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:235` (`kernel32_path.CreateDirectoryA`) |
| `SetFileApisToOEM` | stdcall | Stub | `src/win32/kernel32/sysinfo.zig:161` (`kernel32_sysinfo.stub_SetFileApisToOEM`) |
| `AreFileApisANSI` | stdcall | Fully implemented | `src/win32/kernel32/console.zig:102` (`kernel32_console.AreFileApisANSI`) |
| `LoadLibraryExA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:208` (`kernel32_process.LoadLibraryExA`) |
| `GetDriveTypeA` | stdcall | No-op fallback | `src/win32/kernel32/path.zig:342` (`kernel32_path.stub_GetDriveTypeA`) |
| `MoveFileA` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:842` (`kernel32_file.MoveFileA`) |
| `FindFirstFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1468` (`kernel32_file.FindFirstFileExA`) |
| `SleepEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:190` (`kernel32_sysinfo.SleepEx`) |
| `GlobalMemoryStatusEx` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:167` (`kernel32_sysinfo.GlobalMemoryStatusEx`) |
| `GetPrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:207` (`kernel32_profile.GetPrivateProfileStringA`) |
| `GetPrivateProfileIntA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:257` (`kernel32_profile.GetPrivateProfileIntA`) |
| `WritePrivateProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:512` (`kernel32_profile.stub_WritePrivateProfileStringA`) |
| `GetProfileStringA` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:720` (`kernel32_profile.GetProfileStringA`) |
| `FindResourceA` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:57` (`kernel32_resource.FindResourceA`) |
| `FindResourceW` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:63` (`kernel32_resource.FindResourceW`) |
| `LoadResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:93` (`kernel32_resource.LoadResource`) |
| `SizeofResource` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:103` (`kernel32_resource.stub_SizeofResource`) |
| `LockResource` | stdcall | Partially implemented | `src/win32/kernel32/resource.zig:126` (`kernel32_resource.LockResource`) |
| `OpenFile` | stdcall | Stub | `src/win32/kernel32/file.zig:1705` (`kernel32_file.stub_OpenFile`) |
| `DeviceIoControl` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:552` (`kernel32_file.DeviceIoControl`) |
| `GetModuleHandleW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:451` (`kernel32_process.GetModuleHandleW`) |
| `CreateEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:624` (`kernel32_sync.CreateEventW`) |
| `GetStartupInfoW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:440` (`kernel32_process.GetStartupInfoA`) |
| `GlobalReAlloc` | stdcall | Partially implemented | `src/win32/kernel32/mem.zig:620` (`kernel32_mem.GlobalReAlloc`) |
| `GetProfileIntW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:738` (`kernel32_profile.GetProfileIntW`) |
| `GetProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:726` (`kernel32_profile.GetProfileStringW`) |
| `WriteProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:744` (`kernel32_profile.WriteProfileStringW`) |
| `GetPrivateProfileIntW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:274` (`kernel32_profile.GetPrivateProfileIntW`) |
| `GetPrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:589` (`kernel32_profile.GetPrivateProfileStringW`) |
| `WritePrivateProfileStringW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:518` (`kernel32_profile.stub_WritePrivateProfileStringW`) |
| `CreateProcessW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:1394` (`kernel32_process.CreateProcessW`) |
| `ExpandEnvironmentStringsW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2422` (`kernel32_process.ExpandEnvironmentStringsW`) |
| `CreateDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:243` (`kernel32_path.CreateDirectoryW`) |
| `SetCurrentDirectoryW` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:72` (`kernel32_path.SetCurrentDirectoryW`) |
| `GetCurrentDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:49` (`kernel32_path.GetCurrentDirectoryW`) |
| `GetShortPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:353` (`kernel32_path.GetLongPathNameW`) |
| `GetNumberFormatW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args6`) |
| `GetVersionExW` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:56` (`kernel32_time.GetVersionExW`) |
| `GetComputerNameW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2377` (`kernel32_process.GetComputerNameW`) |
| `GetComputerNameA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2372` (`kernel32_process.GetComputerNameA`) |
| `GlobalAddAtomA` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2310` (`kernel32_process.GlobalAddAtomA`) |
| `GlobalDeleteAtom` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:707` (`kernel32_process.GetEnvironmentVariableW`) |
| `SetEnvironmentVariableW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:603` (`kernel32_process.SetEnvironmentVariableW`) |
| `OutputDebugStringW` | stdcall | Partially implemented | `src/win32/kernel32/error.zig:573` (`kernel32_error.OutputDebugStringW`) |
| `SetConsoleTitleW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetWindowsDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:176` (`kernel32_path.GetWindowsDirectoryW`) |
| `GetFullPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:192` (`kernel32_path.GetFullPathNameW`) |
| `GetSystemDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1343` (`kernel32_file.GetSystemDirectoryW`) |
| `GlobalCompact` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `FlushConsoleInputBuffer` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:107` (`kernel32_console.stub_ret_true_1`) |
| `FillConsoleOutputCharacterW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetConsoleCursorPosition` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `ReadConsoleW` | stdcall | Partially implemented | `src/win32/kernel32/console.zig:40` (`kernel32_console.ReadConsoleW`) |
| `SetLocalTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:225` (`kernel32_time.SetLocalTime`) |
| `SetSystemTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:239` (`kernel32_time.SetSystemTime`) |
| `SetConsoleMode` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetVDMCurrentDirectories` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetBinaryTypeW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `MoveFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:859` (`kernel32_file.MoveFileExW`) |
| `MoveFileExA` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:855` (`kernel32_file.MoveFileExA`) |
| `SearchPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:940` (`kernel32_file.SearchPathW`) |
| `GetVolumeInformationW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args8`) |
| `GetConsoleTitleW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `GetDriveTypeW` | stdcall | Stub | `src/win32/kernel32/path.zig:349` (`kernel32_path.stub_GetDriveTypeW`) |
| `GetFileAttributesExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `ScrollConsoleScreenBufferW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetConsoleTextAttribute` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FillConsoleOutputAttribute` | stdcall | Stub | `src/win32/shared.zig` (`stub_args5`) |
| `SetFileAttributesW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1484` (`kernel32_file.SetFileAttributesW`) |
| `CopyFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1571` (`kernel32_file.CopyFileW`) |
| `RemoveDirectoryW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:319` (`kernel32_path.RemoveDirectoryW`) |
| `RemoveDirectoryA` | stdcall | Fully implemented | `src/win32/kernel32/path.zig:301` (`kernel32_path.RemoveDirectoryA`) |
| `CompareFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:200` (`kernel32_time.CompareFileTime`) |
| `GetConsoleOutputCP` | stdcall | Fully implemented | `src/win32/kernel32/locale.zig:61` (`kernel32_locale.GetACP`) |
| `SetThreadLocale` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:107` (`kernel32_console.stub_ret_true_1`) |
| `CmdBatNotification` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `MoveFileW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:847` (`kernel32_file.MoveFileW`) |
| `GetDiskFreeSpaceExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `GetTempPathW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:791` (`kernel32_file.GetTempPathW`) |
| `GetTempFileNameW` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:806` (`kernel32_file.GetTempFileNameW`) |
| `CreateMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1289` (`kernel32_sync.CreateMutexW`) |
| `OpenMutexW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1309` (`kernel32_sync.OpenMutexW`) |
| `SetProcessShutdownParameters` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetPriorityClass` | stdcall | Stub | `src/win32/kernel32/process.zig:2104` (`kernel32_process.stub_GetPriorityClass`) |
| `SetProcessAffinityMask` | stdcall | No-op fallback | `src/win32/kernel32/console.zig:113` (`kernel32_console.stub_ret_true_2`) |
| `GetProcessAffinityMask` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:8` (`kernel32_sysinfo.GetProcessAffinityMask`) |
| `VerifyVersionInfoW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `DeleteAtom` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GlobalAddAtomW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2320` (`kernel32_process.GlobalAddAtomW`) |
| `GlobalGetAtomNameW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `EnumDateFormatsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `EnumTimeFormatsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args3`) |
| `InterlockedCompareExchange` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1464` (`kernel32_sync.InterlockedCompareExchange`) |
| `FreeResource` | stdcall | Fully implemented | `src/win32/kernel32/resource.zig:133` (`kernel32_resource.FreeResource`) |
| `FindFirstChangeNotificationW` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1482` (`kernel32_sync.stub_FindFirstChangeNotificationW`) |
| `FindNextChangeNotification` | stdcall | No-op fallback | `src/win32/kernel32/sync.zig:1492` (`kernel32_sync.stub_FindNextChangeNotification`) |
| `FindCloseChangeNotification` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `GetLongPathNameW` | stdcall | Partially implemented | `src/win32/kernel32/path.zig:353` (`kernel32_path.GetLongPathNameW`) |
| `GetPrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:302` (`kernel32_profile.GetPrivateProfileSectionW`) |
| `WritePrivateProfileSectionW` | stdcall | Partially implemented | `src/win32/kernel32/profile.zig:557` (`kernel32_profile.stub_WritePrivateProfileSectionW`) |
| `TerminateThread` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `FileTimeToDosDateTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:325` (`kernel32_time.FileTimeToDosDateTime`) |
| `LoadLibraryExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:215` (`kernel32_process.LoadLibraryExW`) |
| `GetModuleHandleExW` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:458` (`kernel32_process.GetModuleHandleExW`) |
| `IsDebuggerPresent` | stdcall | Partially implemented | `src/win32/kernel32/process.zig:2110` (`kernel32_process.IsDebuggerPresent`) |
| `GetNativeSystemInfo` | stdcall | Partially implemented | `src/win32/kernel32/sysinfo.zig:30` (`kernel32_sysinfo.GetNativeSystemInfo`) |
| `InitializeSListHead` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1500` (`kernel32_sync.InitializeSListHead`) |
| `InterlockedFlushSList` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1508` (`kernel32_sync.InterlockedFlushSList`) |
| `InitializeCriticalSectionEx` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1521` (`kernel32_sync.InitializeCriticalSectionEx`) |
| `InitializeCriticalSectionAndSpinCount` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1528` (`kernel32_sync.InitializeCriticalSectionAndSpinCount`) |
| `EncodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1537` (`kernel32_sync.EncodePointer`) |
| `DecodePointer` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1542` (`kernel32_sync.DecodePointer`) |
| `FlsAlloc` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1562` (`kernel32_sync.FlsAlloc`) |
| `FlsGetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1581` (`kernel32_sync.FlsGetValue`) |
| `FlsSetValue` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1596` (`kernel32_sync.FlsSetValue`) |
| `FlsFree` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1608` (`kernel32_sync.FlsFree`) |
| `GetFileSizeEx` | stdcall | Fully implemented | `src/win32/kernel32/file.zig:1440` (`kernel32_file.GetFileSizeEx`) |
| `SetFilePointerEx` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1451` (`kernel32_file.SetFilePointerEx`) |
| `FindFirstFileExW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1460` (`kernel32_file.FindFirstFileExW`) |
| `LCMapStringEx` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:633` (`kernel32_locale.LCMapStringEx`) |
| `EnumSystemLocalesW` | stdcall | Partially implemented | `src/win32/kernel32/locale.zig:618` (`kernel32_locale.EnumSystemLocalesW`) |
| `AcquireSRWLockExclusive` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:203` (`kernel32_sync.AcquireSRWLockExclusive`) |
| `ReleaseSRWLockExclusive` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:227` (`kernel32_sync.ReleaseSRWLock`) |
| `AcquireSRWLockShared` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:208` (`kernel32_sync.AcquireSRWLockShared`) |
| `ReleaseSRWLockShared` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:227` (`kernel32_sync.ReleaseSRWLock`) |
| `InitializeSRWLock` | stdcall | Fully implemented | `src/win32/kernel32/sync.zig:198` (`kernel32_sync.InitializeSRWLock`) |
| `CreateToolhelp32Snapshot` | stdcall | Stub | `src/win32/kernel32.zig:517` (`noSnapshot`) |
| `Module32First` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `Module32Next` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `K32GetModuleFileNameExW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `RtlCaptureContext` | stdcall | Stub | `src/win32/shared.zig` (`stub_args1`) |
| `RtlCaptureStackBackTrace` | stdcall | Stub | `src/win32/shared.zig` (`stub_args4`) |
| `OpenEventW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:712` (`kernel32_sync.OpenEventW`) |
| `OpenFileMappingW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1403` (`kernel32_file.OpenFileMappingW`) |
| `GetDiskFreeSpaceW` | stdcall | Partially implemented | `src/win32/kernel32/file.zig:1429` (`kernel32_file.GetDiskFreeSpaceA`) |
| `GetLogicalDriveStringsW` | stdcall | Stub | `src/win32/shared.zig` (`stub_args2`) |
| `CreateSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1354` (`kernel32_sync.CreateSemaphoreW`) |
| `OpenSemaphoreW` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:1379` (`kernel32_sync.OpenSemaphoreW`) |
| `LocalFileTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:380` (`kernel32_time.LocalFileTimeToFileTime`) |
| `DosDateTimeToFileTime` | stdcall | Partially implemented | `src/win32/kernel32/time.zig:352` (`kernel32_time.DosDateTimeToFileTime`) |
| `PulseEvent` | stdcall | Partially implemented | `src/win32/kernel32/sync.zig:678` (`kernel32_sync.PulseEvent`) |
