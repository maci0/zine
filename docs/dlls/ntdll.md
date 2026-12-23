# `ntdll.dll` API Coverage

- **Registration module:** `src/win32/ntdll.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/ntdll_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 25 (Full: 9, Partial: 10, Stub / No-op: 6, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `RtlFreeAnsiString` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:22` (`stubs.stub_RtlFreeAnsiString`) |
| `RtlUnicodeStringToAnsiString` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:49` (`stubs.stub_RtlUnicodeStringToAnsiString`) |
| `NtQuerySystemInformation` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:235` (`stubs.NtQuerySystemInformation`) |
| `RtlTimeToElapsedTimeFields` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:121` (`stubs.stub_RtlTimeToElapsedTimeFields`) |
| `RtlElapsedTimeToTimeFields` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:148` (`stubs.stub_RtlElapsedTimeToTimeFields`) |
| `VerSetConditionMask` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:284` (`stubs.VerSetConditionMask`) |
| `NtOpenProcessToken` | stdcall | Stub | `src/win32/ntdll.zig:22` (`kernel32.stub_args3`) |
| `RtlAllocateAndInitializeSid` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:325` (`stubs.RtlAllocateAndInitializeSid`) |
| `NtQueryInformationToken` | stdcall | Stub | `src/win32/ntdll.zig:24` (`kernel32.stub_args5`) |
| `RtlFreeSid` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:228` (`stubs.stub_RtlFreeSid`) |
| `RtlEqualSid` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:348` (`stubs.RtlEqualSid`) |
| `NtClose` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:222` (`stubs.stub_NtClose`) |
| `RtlInitUnicodeString` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:296` (`stubs.RtlInitUnicodeString`) |
| `RtlUnicodeStringToInteger` | stdcall | Stub | `src/win32/ntdll.zig:29` (`kernel32.stub_args3`) |
| `RtlLargeIntegerToChar` | stdcall | Stub | `src/win32/ntdll.zig:30` (`kernel32.stub_args4`) |
| `RtlAnsiStringToUnicodeString` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:67` (`stubs.stub_RtlAnsiStringToUnicodeString`) |
| `NtOpenThread` | stdcall | Stub | `src/win32/ntdll.zig:32` (`kernel32.stub_args4`) |
| `_chkstk` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:357` (`@intFromPtr(stubs.stub_chkstk)`) |
| `_alloca_probe` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:357` (`@intFromPtr(stubs.stub_chkstk)`) |
| `_allmul` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:391` (`stubs.allmul`) |
| `_alldiv` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:396` (`stubs.alldiv`) |
| `RtlUnwind` | stdcall | Fully implemented | `src/win32/kernel32/error.zig:262` (`stubs.RtlUnwind`) |
| `strrchr` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:417` (`stubs.strrchr`) |
| `_wcsicmp` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:426` (`stubs.wcsicmp`) |
| `memmove` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:436` (`stubs.memmove`) |
