# `ntdll.dll` API Coverage

- **Registration module:** `src/win32/ntdll.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/ntdll_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 25 (Full: 2, Partial: 12, Stub / No-op: 11, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `RtlFreeAnsiString` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:15` (`stubs.stub_RtlFreeAnsiString`) |
| `RtlUnicodeStringToAnsiString` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:20` (`stubs.stub_RtlUnicodeStringToAnsiString`) |
| `NtQuerySystemInformation` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:190` (`stubs.NtQuerySystemInformation`) |
| `RtlTimeToElapsedTimeFields` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:63` (`stubs.stub_RtlTimeToElapsedTimeFields`) |
| `RtlElapsedTimeToTimeFields` | stdcall | Fully implemented | `src/win32/ntdll/ntapi.zig:95` (`stubs.stub_RtlElapsedTimeToTimeFields`) |
| `VerSetConditionMask` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:290` (`stubs.VerSetConditionMask`) |
| `NtOpenProcessToken` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `RtlAllocateAndInitializeSid` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:340` (`stubs.RtlAllocateAndInitializeSid`) |
| `NtQueryInformationToken` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args5`) |
| `RtlFreeSid` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:175` (`stubs.stub_RtlFreeSid`) |
| `RtlEqualSid` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:377` (`stubs.RtlEqualSid`) |
| `NtClose` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:169` (`stubs.stub_NtClose`) |
| `RtlInitUnicodeString` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:312` (`stubs.RtlInitUnicodeString`) |
| `RtlUnicodeStringToInteger` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `RtlLargeIntegerToChar` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `RtlAnsiStringToUnicodeString` | stdcall | Stub | `src/win32/ntdll/ntapi.zig:20` (`stubs.stub_RtlUnicodeStringToAnsiString`) |
| `NtOpenThread` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `_chkstk` | stdcall | Partially implemented | `src/win32/ntdll.zig:35` (`@intFromPtr(stubs.stub_chkstk)`) |
| `_alloca_probe` | stdcall | Partially implemented | `src/win32/ntdll.zig:36` (`@intFromPtr(stubs.stub_chkstk)`) |
| `_allmul` | stdcall | Partially implemented | `src/win32/ntdll.zig:36` (`@intFromPtr(stubs.stub_allmul)`) |
| `_alldiv` | stdcall | Partially implemented | `src/win32/ntdll.zig:37` (`@intFromPtr(stubs.stub_alldiv)`) |
| `RtlUnwind` | stdcall | No-op fallback | `src/win32/ntdll/ntapi.zig:181` (`stubs.stub_RtlUnwind`) |
| `strrchr` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:521` (`stubs.strrchr`) |
| `_wcsicmp` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:536` (`stubs.wcsicmp`) |
| `memmove` | stdcall | Partially implemented | `src/win32/ntdll/ntapi.zig:546` (`stubs.memmove`) |
