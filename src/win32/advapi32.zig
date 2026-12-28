//! ADVAPI32.dll registration.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;
const answering = @import("shared.zig").answering; // 1 is TRUE
const failing = @import("shared.zig").failing; // where 0 is ERROR_SUCCESS

const registry = @import("advapi32/registry.zig");
const security = @import("advapi32/security.zig");
const services = @import("advapi32/services.zig");

const ERROR_NO_MORE_ITEMS = 259;
const STATUS_NOT_IMPLEMENTED = 0xC0000002;

/// Every export by name, shared with the standalone DLL.
pub const exports = .{
    .{ "RegOpenKeyExA", &registry.RegOpenKeyExA },
    .{ "RegQueryValueExA", &registry.RegQueryValueExA },
    .{ "RegCloseKey", &registry.RegCloseKey },
    .{ "RegCreateKeyExA", &registry.RegCreateKeyExA },
    .{ "RegSetValueExA", &registry.RegSetValueExA },
    .{ "RegDeleteKeyA", &registry.RegDeleteKeyA },
    .{ "RegDeleteValueA", &registry.stub_RegDeleteValueA },
    .{ "RegEnumKeyExA", &registry.stub_RegEnumKeyExA },
    .{ "RegEnumKeyExW", &registry.RegEnumKeyExW },
    .{ "RegEnumKeyA", failing(4, ERROR_NO_MORE_ITEMS) },
    .{ "RegQueryInfoKeyA", &registry.RegQueryInfoKeyA },
    .{ "RegFlushKey", stub_args(1) },
    .{ "RegOpenKeyA", &registry.stub_RegOpenKeyA },
    .{ "RegQueryValueExW", &registry.RegQueryValueExW },
    .{ "RegSetValueExW", &registry.RegSetValueExW },
    .{ "OpenProcessToken", &security.OpenProcessToken },
    .{ "AdjustTokenPrivileges", answering(6, 1, .{}) },
    .{ "LookupPrivilegeValueW", stub_args(3) },
    .{ "GetUserNameA", &services.GetUserNameA },
    .{ "GetFileSecurityW", &security.GetFileSecurityW },
    .{ "SetFileSecurityW", stub_args(3) },
    .{ "RegCreateKeyA", &registry.stub_RegCreateKeyA },
    .{ "IsTextUnicode", &security.stub_IsTextUnicode },
    .{ "RegCreateKeyW", &registry.stub_RegCreateKeyW },
    // W variants needed by win2k apps (3-6x each)
    .{ "RegOpenKeyExW", &registry.RegOpenKeyExW },
    .{ "RegCreateKeyExW", &registry.RegCreateKeyExW },
    .{ "RegOpenKeyW", &registry.stub_RegOpenKeyW },
    .{ "RegDeleteKeyW", &registry.RegDeleteKeyW },
    .{ "RegDeleteValueW", &registry.stub_RegDeleteValueW },
    .{ "RegSetValueW", &registry.stub_RegSetValueW },
    .{ "RegEnumKeyW", failing(4, ERROR_NO_MORE_ITEMS) },
    .{ "LookupPrivilegeValueA", stub_args(3) },
    .{ "GetTokenInformation", &security.GetTokenInformation },
    .{ "OpenThreadToken", &security.stub_OpenThreadToken },
    .{ "RegQueryValueW", &registry.stub_RegQueryValueW },
    .{ "QueryServiceStatus", &services.QueryServiceStatus },
    .{ "EqualSid", &security.EqualSid },
    .{ "OpenServiceA", &services.OpenServiceA },
    .{ "OpenSCManagerA", &services.OpenSCManagerA },
    .{ "CloseServiceHandle", &services.CloseServiceHandle },
    .{ "GetAce", stub_args(3) },
    .{ "InitializeSecurityDescriptor", answering(2, 1, .{}) },
    .{ "GetLengthSid", &security.GetLengthSid },
    .{ "InitializeAcl", answering(3, 1, .{}) },
    .{ "AddAccessAllowedAce", answering(4, 1, .{}) },
    .{ "SetSecurityDescriptorDacl", answering(4, 1, .{}) },
    .{ "GetSecurityDescriptorOwner", &security.GetSecurityDescriptorOwner },
    .{ "IsValidSecurityDescriptor", answering(1, 1, .{}) },
    .{ "GetSecurityDescriptorLength", &security.GetSecurityDescriptorLength },
    .{ "MakeSelfRelativeSD", answering(3, 1, .{}) },
    .{ "GetSecurityInfoExW", failing(9, 120) }, // ERROR_CALL_NOT_IMPLEMENTED
    .{ "GetSiteSidFromToken", stub_args(1) },
    .{ "IsValidSid", answering(1, 1, .{}) },
    .{ "IsTokenRestricted", stub_args(1) },
    .{ "LookupAccountSidW", stub_args(7) },
    .{ "FreeSid", &security.FreeSid },
    .{ "GetUserNameW", &services.GetUserNameW },
    .{ "ConvertSidToStringSidA", &security.ConvertSidToStringSid(u8).convert },
    .{ "ConvertSidToStringSidW", &security.ConvertSidToStringSid(u16).convert },
    .{ "GetSidIdentifierAuthority", &security.GetSidIdentifierAuthority },
    .{ "GetSidSubAuthority", &security.GetSidSubAuthority },
    .{ "GetSidSubAuthorityCount", &security.GetSidSubAuthorityCount },
    .{ "LookupAccountNameA", &security.LookupAccountName(u8).lookup },
    .{ "LookupAccountNameW", &security.LookupAccountName(u16).lookup },
    .{ "LookupAccountSidA", stub_args(7) },
    .{ "DeleteAce", answering(2, 1, .{}) },
    .{ "LsaOpenPolicy", failing(4, STATUS_NOT_IMPLEMENTED) },
    .{ "LsaAddAccountRights", failing(4, STATUS_NOT_IMPLEMENTED) },
    .{ "LsaClose", stub_args(1) },
    .{ "RegSetValueA", &registry.stub_RegSetValueA },
    .{ "RegQueryValueA", &registry.stub_RegQueryValueA },
    .{ "RegEnumValueW", failing(8, ERROR_NO_MORE_ITEMS) },
    .{ "RegEnumValueA", failing(8, ERROR_NO_MORE_ITEMS) },
    .{ "MapGenericMask", stub_args(2) },
    .{ "GetSecurityDescriptorControl", stub_args(3) },
    .{ "QueryServiceConfigA", stub_args(4) },
    // --- Security / service stubs ---
    .{ "CheckTokenMembership", &security.CheckTokenMembership },
    .{ "AllocateAndInitializeSid", &security.stub_AllocateAndInitializeSid },
    .{ "SetEntriesInAclA", &security.SetEntriesInAcl },
    .{ "SetEntriesInAclW", &security.SetEntriesInAcl },
    .{ "DeregisterEventSource", answering(1, 1, .{}) },
    .{ "ReportEventW", stub_args(9) },
    .{ "RegisterEventSourceW", stub_args(2) },
    .{ "ImpersonateSelf", answering(1, 1, .{}) },
    .{ "SetSecurityDescriptorGroup", answering(3, 1, .{}) },
    .{ "SetSecurityDescriptorOwner", answering(3, 1, .{}) },
    .{ "AccessCheck", &security.AccessCheck },
    .{ "RevertToSelf", answering(0, 1, .{}) },
    .{ "ControlService", &services.ControlService },
    .{ "StartServiceA", answering(3, 1, .{}) },
    .{ "DeleteService", answering(1, 1, .{}) },
    .{ "CreateServiceA", &services.CreateServiceA },
    .{ "CryptAcquireContextA", &services.CryptAcquireContextA },
    .{ "CryptAcquireContextW", &services.CryptAcquireContextA },
    .{ "CryptGenRandom", &services.CryptGenRandom },
    .{ "CryptCreateHash", answering(5, 0, .{ .last_error = 120 }) },
    .{ "CryptHashData", answering(4, 0, .{ .last_error = 120 }) },
    .{ "CryptGetHashParam", answering(5, 0, .{ .last_error = 120 }) },
    .{ "CryptDestroyHash", answering(1, 1, .{}) },
    .{ "CryptReleaseContext", answering(2, 1, .{}) },
};

/// Registers ADVAPI32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("ADVAPI32.dll", exports);
}
