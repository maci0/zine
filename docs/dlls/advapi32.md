# `advapi32.dll` API Coverage

- **Registration module:** `src/win32/advapi32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/advapi32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 83 (Full: 0, Partial: 35, Stub / No-op: 48, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `RegOpenKeyExA` | stdcall | Stub | `src/win32/advapi32/registry.zig:129` (`registry.RegOpenKeyExA`) |
| `RegQueryValueExA` | stdcall | Stub | `src/win32/advapi32/registry.zig:524` (`registry.RegQueryValueExA`) |
| `RegCloseKey` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:462` (`registry.RegCloseKey`) |
| `RegCreateKeyExA` | stdcall | Stub | `src/win32/advapi32/registry.zig:638` (`registry.RegCreateKeyExA`) |
| `RegSetValueExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:690` (`registry.RegSetValueExA`) |
| `RegDeleteKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:706` (`registry.RegDeleteKeyA`) |
| `RegDeleteValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:722` (`registry.stub_RegDeleteValueA`) |
| `RegEnumKeyExA` | stdcall | Stub | `src/win32/advapi32/registry.zig:734` (`registry.stub_RegEnumKeyExA`) |
| `RegEnumKeyA` | stdcall | Stub | `src/win32/advapi32/registry.zig:759` (`registry.RegEnumKeyA`) |
| `RegQueryInfoKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:769` (`registry.RegQueryInfoKeyA`) |
| `RegFlushKey` | stdcall | Stub | `src/win32/advapi32/registry.zig:788` (`registry.stub_RegFlushKey`) |
| `RegOpenKeyA` | stdcall | No-op fallback | `src/win32/advapi32/registry.zig:795` (`registry.stub_RegOpenKeyA`) |
| `RegQueryValueExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:806` (`registry.RegQueryValueExW`) |
| `RegSetValueExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:911` (`registry.RegSetValueExW`) |
| `OpenProcessToken` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:6` (`security.OpenProcessToken`) |
| `AdjustTokenPrivileges` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:15` (`security.AdjustTokenPrivileges`) |
| `LookupPrivilegeValueW` | stdcall | Stub | `src/win32/advapi32/security.zig:27` (`security.stub_LookupPrivilegeValueW`) |
| `GetUserNameA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:11` (`services.GetUserNameA`) |
| `GetFileSecurityW` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:57` (`security.GetFileSecurityW`) |
| `SetFileSecurityW` | stdcall | Stub | `src/win32/advapi32/security.zig:70` (`security.stub_SetFileSecurityW`) |
| `RegCreateKeyA` | stdcall | Stub | `src/win32/advapi32/registry.zig:924` (`registry.stub_RegCreateKeyA`) |
| `IsTextUnicode` | stdcall | Stub | `src/win32/advapi32/security.zig:79` (`security.stub_IsTextUnicode`) |
| `RegCreateKeyW` | stdcall | Stub | `src/win32/advapi32/registry.zig:931` (`registry.stub_RegCreateKeyW`) |
| `RegOpenKeyExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:937` (`registry.RegOpenKeyExW`) |
| `RegCreateKeyExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:979` (`registry.RegCreateKeyExW`) |
| `RegOpenKeyW` | stdcall | No-op fallback | `src/win32/advapi32/registry.zig:1006` (`registry.stub_RegOpenKeyW`) |
| `RegDeleteKeyW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1015` (`registry.RegDeleteKeyW`) |
| `RegDeleteValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1030` (`registry.stub_RegDeleteValueW`) |
| `RegSetValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1045` (`registry.stub_RegSetValueW`) |
| `RegEnumKeyW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1088` (`registry.RegEnumKeyW`) |
| `LookupPrivilegeValueA` | stdcall | Stub | `src/win32/advapi32/security.zig:27` (`security.stub_LookupPrivilegeValueW`) |
| `GetTokenInformation` | stdcall | Stub | `src/win32/advapi32/security.zig:36` (`security.stub_GetTokenInformation`) |
| `OpenThreadToken` | stdcall | No-op fallback | `src/win32/advapi32/security.zig:47` (`security.stub_OpenThreadToken`) |
| `RegQueryValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1098` (`registry.stub_RegQueryValueW`) |
| `QueryServiceStatus` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:221` (`services.QueryServiceStatus`) |
| `EqualSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:88` (`security.EqualSid`) |
| `OpenServiceA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:176` (`services.OpenServiceA`) |
| `OpenSCManagerA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:169` (`services.OpenSCManagerA`) |
| `CloseServiceHandle` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:159` (`services.CloseServiceHandle`) |
| `GetAce` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `InitializeSecurityDescriptor` | stdcall | Stub | `src/win32/advapi32/services.zig:118` (`services.stub_ret_true_2`) |
| `GetLengthSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:102` (`security.GetLengthSid`) |
| `InitializeAcl` | stdcall | Stub | `src/win32/advapi32/services.zig:122` (`services.stub_ret_true_3`) |
| `AddAccessAllowedAce` | stdcall | Stub | `src/win32/advapi32/services.zig:126` (`services.stub_ret_true_4`) |
| `SetSecurityDescriptorDacl` | stdcall | Stub | `src/win32/advapi32/services.zig:126` (`services.stub_ret_true_4`) |
| `GetSecurityDescriptorOwner` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:112` (`security.GetSecurityDescriptorOwner`) |
| `IsValidSecurityDescriptor` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `GetSecurityDescriptorLength` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:123` (`security.GetSecurityDescriptorLength`) |
| `MakeSelfRelativeSD` | stdcall | Stub | `src/win32/advapi32/services.zig:122` (`services.stub_ret_true_3`) |
| `GetSecurityInfoExW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `GetSiteSidFromToken` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `IsValidSid` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `IsTokenRestricted` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args1`) |
| `LookupAccountSidW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args7`) |
| `FreeSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:131` (`security.FreeSid`) |
| `GetUserNameW` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:30` (`services.GetUserNameW`) |
| `LookupAccountNameW` | stdcall | Stub | `src/win32/advapi32/security.zig:228` (`security.stub_LookupAccountNameW`) |
| `LookupAccountSidA` | stdcall | Stub | `src/win32/advapi32/security.zig:235` (`security.stub_LookupAccountSidA`) |
| `DeleteAce` | stdcall | Stub | `src/win32/advapi32/security.zig:242` (`security.stub_DeleteAce`) |
| `RegSetValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1059` (`registry.stub_RegSetValueA`) |
| `RegQueryValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:1071` (`registry.stub_RegQueryValueA`) |
| `RegEnumValueW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `RegEnumValueA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `MapGenericMask` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `GetSecurityDescriptorControl` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args3`) |
| `QueryServiceConfigA` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args4`) |
| `CheckTokenMembership` | stdcall | Stub | `src/win32/advapi32/services.zig:122` (`services.stub_ret_true_3`) |
| `AllocateAndInitializeSid` | stdcall | Stub | `src/win32/advapi32/security.zig:187` (`security.stub_AllocateAndInitializeSid`) |
| `DeregisterEventSource` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `ReportEventW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args9`) |
| `RegisterEventSourceW` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args2`) |
| `ImpersonateSelf` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `SetSecurityDescriptorGroup` | stdcall | Stub | `src/win32/advapi32/services.zig:122` (`services.stub_ret_true_3`) |
| `SetSecurityDescriptorOwner` | stdcall | Stub | `src/win32/advapi32/services.zig:122` (`services.stub_ret_true_3`) |
| `AccessCheck` | stdcall | Stub | `src/win32/shared.zig` (`kernel32.stub_args8`) |
| `RevertToSelf` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `ControlService` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:203` (`services.ControlService`) |
| `StartServiceA` | stdcall | Stub | `src/win32/advapi32/services.zig:196` (`services.StartServiceA`) |
| `DeleteService` | stdcall | Stub | `src/win32/advapi32/services.zig:114` (`services.stub_ret_true_1`) |
| `CreateServiceA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:186` (`services.CreateServiceA`) |
| `CryptAcquireContextA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:65` (`services.CryptAcquireContextA`) |
| `CryptAcquireContextW` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:79` (`services.CryptAcquireContextW`) |
| `CryptGenRandom` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:95` (`services.CryptGenRandom`) |
