# `advapi32.dll` API Coverage

- **Registration module:** `src/win32/advapi32.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/advapi32_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 83 (Full: 1, Partial: 42, Stub / No-op: 40, Data: 0)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `RegOpenKeyExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:133` (`registry.RegOpenKeyExA`) |
| `RegQueryValueExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:478` (`registry.RegQueryValueExA`) |
| `RegCloseKey` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:440` (`registry.RegCloseKey`) |
| `RegCreateKeyExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:597` (`registry.RegCreateKeyExA`) |
| `RegSetValueExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:639` (`registry.RegSetValueExA`) |
| `RegDeleteKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:660` (`registry.RegDeleteKeyA`) |
| `RegDeleteValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:678` (`registry.stub_RegDeleteValueA`) |
| `RegEnumKeyExA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:693` (`registry.stub_RegEnumKeyExA`) |
| `RegEnumKeyA` | stdcall | Stub | `src/win32/advapi32.zig:24` (`failing(4, ERROR_NO_MORE_ITEMS)`) |
| `RegQueryInfoKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:718` (`registry.RegQueryInfoKeyA`) |
| `RegFlushKey` | stdcall | Stub | `src/win32/advapi32.zig:26` (`stub_args(1)`) |
| `RegOpenKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:733` (`registry.stub_RegOpenKeyA`) |
| `RegQueryValueExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:738` (`registry.RegQueryValueExW`) |
| `RegSetValueExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:747` (`registry.RegSetValueExW`) |
| `OpenProcessToken` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:8` (`security.OpenProcessToken`) |
| `AdjustTokenPrivileges` | stdcall | Stub | `src/win32/advapi32.zig:31` (`answering(6, 1, .{})`) |
| `LookupPrivilegeValueW` | stdcall | Stub | `src/win32/advapi32.zig:32` (`stub_args(3)`) |
| `GetUserNameA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:13` (`services.GetUserNameA`) |
| `GetFileSecurityW` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:38` (`security.GetFileSecurityW`) |
| `SetFileSecurityW` | stdcall | Stub | `src/win32/advapi32.zig:35` (`stub_args(3)`) |
| `RegCreateKeyA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:755` (`registry.stub_RegCreateKeyA`) |
| `IsTextUnicode` | stdcall | Stub | `src/win32/advapi32/security.zig:51` (`security.stub_IsTextUnicode`) |
| `RegCreateKeyW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:762` (`registry.stub_RegCreateKeyW`) |
| `RegOpenKeyExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:767` (`registry.RegOpenKeyExW`) |
| `RegCreateKeyExW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:774` (`registry.RegCreateKeyExW`) |
| `RegOpenKeyW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:789` (`registry.stub_RegOpenKeyW`) |
| `RegDeleteKeyW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:794` (`registry.RegDeleteKeyW`) |
| `RegDeleteValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:801` (`registry.stub_RegDeleteValueW`) |
| `RegSetValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:811` (`registry.stub_RegSetValueW`) |
| `RegEnumKeyW` | stdcall | Stub | `src/win32/advapi32.zig:46` (`failing(4, ERROR_NO_MORE_ITEMS)`) |
| `LookupPrivilegeValueA` | stdcall | Stub | `src/win32/advapi32.zig:47` (`stub_args(3)`) |
| `GetTokenInformation` | stdcall | Stub | `src/win32/advapi32/security.zig:17` (`security.stub_GetTokenInformation`) |
| `OpenThreadToken` | stdcall | No-op fallback | `src/win32/advapi32/security.zig:28` (`security.stub_OpenThreadToken`) |
| `RegQueryValueW` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:856` (`registry.stub_RegQueryValueW`) |
| `QueryServiceStatus` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:178` (`services.QueryServiceStatus`) |
| `EqualSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:60` (`security.EqualSid`) |
| `OpenServiceA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:142` (`services.OpenServiceA`) |
| `OpenSCManagerA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:135` (`services.OpenSCManagerA`) |
| `CloseServiceHandle` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:125` (`services.CloseServiceHandle`) |
| `GetAce` | stdcall | Stub | `src/win32/advapi32.zig:56` (`stub_args(3)`) |
| `InitializeSecurityDescriptor` | stdcall | Stub | `src/win32/advapi32.zig:57` (`answering(2, 1, .{})`) |
| `GetLengthSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:74` (`security.GetLengthSid`) |
| `InitializeAcl` | stdcall | Stub | `src/win32/advapi32.zig:59` (`answering(3, 1, .{})`) |
| `AddAccessAllowedAce` | stdcall | Stub | `src/win32/advapi32.zig:60` (`answering(4, 1, .{})`) |
| `SetSecurityDescriptorDacl` | stdcall | Stub | `src/win32/advapi32.zig:61` (`answering(4, 1, .{})`) |
| `GetSecurityDescriptorOwner` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:84` (`security.GetSecurityDescriptorOwner`) |
| `IsValidSecurityDescriptor` | stdcall | Stub | `src/win32/advapi32.zig:63` (`answering(1, 1, .{})`) |
| `GetSecurityDescriptorLength` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:95` (`security.GetSecurityDescriptorLength`) |
| `MakeSelfRelativeSD` | stdcall | Stub | `src/win32/advapi32.zig:65` (`answering(3, 1, .{})`) |
| `GetSecurityInfoExW` | stdcall | Stub | `src/win32/advapi32.zig:66` (`failing(9, 120)`) |
| `GetSiteSidFromToken` | stdcall | Stub | `src/win32/advapi32.zig:67` (`stub_args(1)`) |
| `IsValidSid` | stdcall | Stub | `src/win32/advapi32.zig:68` (`answering(1, 1, .{})`) |
| `IsTokenRestricted` | stdcall | Stub | `src/win32/advapi32.zig:69` (`stub_args(1)`) |
| `LookupAccountSidW` | stdcall | Stub | `src/win32/advapi32.zig:70` (`stub_args(7)`) |
| `FreeSid` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:103` (`security.FreeSid`) |
| `GetUserNameW` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:20` (`services.GetUserNameW`) |
| `LookupAccountNameW` | stdcall | Stub | `src/win32/advapi32.zig:73` (`stub_args(7)`) |
| `LookupAccountSidA` | stdcall | Stub | `src/win32/advapi32.zig:74` (`stub_args(7)`) |
| `DeleteAce` | stdcall | Stub | `src/win32/advapi32.zig:75` (`answering(2, 1, .{})`) |
| `RegSetValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:819` (`registry.stub_RegSetValueA`) |
| `RegQueryValueA` | stdcall | Partially implemented | `src/win32/advapi32/registry.zig:842` (`registry.stub_RegQueryValueA`) |
| `RegEnumValueW` | stdcall | Stub | `src/win32/advapi32.zig:78` (`failing(8, ERROR_NO_MORE_ITEMS)`) |
| `RegEnumValueA` | stdcall | Stub | `src/win32/advapi32.zig:79` (`failing(8, ERROR_NO_MORE_ITEMS)`) |
| `MapGenericMask` | stdcall | Stub | `src/win32/advapi32.zig:80` (`stub_args(2)`) |
| `GetSecurityDescriptorControl` | stdcall | Stub | `src/win32/advapi32.zig:81` (`stub_args(3)`) |
| `QueryServiceConfigA` | stdcall | Stub | `src/win32/advapi32.zig:82` (`stub_args(4)`) |
| `CheckTokenMembership` | stdcall | Stub | `src/win32/advapi32.zig:84` (`answering(3, 1, .{})`) |
| `AllocateAndInitializeSid` | stdcall | Fully implemented | `src/win32/advapi32/security.zig:170` (`security.stub_AllocateAndInitializeSid`) |
| `DeregisterEventSource` | stdcall | Stub | `src/win32/advapi32.zig:86` (`answering(1, 1, .{})`) |
| `ReportEventW` | stdcall | Stub | `src/win32/advapi32.zig:87` (`stub_args(9)`) |
| `RegisterEventSourceW` | stdcall | Stub | `src/win32/advapi32.zig:88` (`stub_args(2)`) |
| `ImpersonateSelf` | stdcall | Stub | `src/win32/advapi32.zig:89` (`answering(1, 1, .{})`) |
| `SetSecurityDescriptorGroup` | stdcall | Stub | `src/win32/advapi32.zig:90` (`answering(3, 1, .{})`) |
| `SetSecurityDescriptorOwner` | stdcall | Stub | `src/win32/advapi32.zig:91` (`answering(3, 1, .{})`) |
| `AccessCheck` | stdcall | Partially implemented | `src/win32/advapi32/security.zig:200` (`security.AccessCheck`) |
| `RevertToSelf` | stdcall | Stub | `src/win32/advapi32.zig:93` (`answering(0, 1, .{})`) |
| `ControlService` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:162` (`services.ControlService`) |
| `StartServiceA` | stdcall | Stub | `src/win32/advapi32.zig:95` (`answering(3, 1, .{})`) |
| `DeleteService` | stdcall | Stub | `src/win32/advapi32.zig:96` (`answering(1, 1, .{})`) |
| `CreateServiceA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:152` (`services.CreateServiceA`) |
| `CryptAcquireContextA` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:58` (`services.CryptAcquireContextA`) |
| `CryptAcquireContextW` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:58` (`services.CryptAcquireContextA`) |
| `CryptGenRandom` | stdcall | Partially implemented | `src/win32/advapi32/services.zig:81` (`services.CryptGenRandom`) |
