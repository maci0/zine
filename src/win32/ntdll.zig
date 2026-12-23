//! NTDLL.dll registration.

const env = @import("../loader/env.zig");

const kernel32 = @import("kernel32.zig");
const stubs = @import("ntdll/ntapi.zig");

/// Registers NTDLL.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "ntdll.dll";

    // Core NT functions
    try environment.addBuiltinExportComptime(m, "RtlFreeAnsiString", stubs.stub_RtlFreeAnsiString);
    try environment.addBuiltinExportComptime(m, "RtlUnicodeStringToAnsiString", stubs.stub_RtlUnicodeStringToAnsiString);
    try environment.addBuiltinExportComptime(m, "NtQuerySystemInformation", stubs.NtQuerySystemInformation);
    try environment.addBuiltinExportComptime(m, "RtlTimeToElapsedTimeFields", stubs.stub_RtlTimeToElapsedTimeFields);
    try environment.addBuiltinExportComptime(m, "RtlElapsedTimeToTimeFields", stubs.stub_RtlElapsedTimeToTimeFields);

    // Version/SID functions
    try environment.addBuiltinExportComptime(m, "VerSetConditionMask", stubs.VerSetConditionMask);
    try environment.addBuiltinExportComptime(m, "NtOpenProcessToken", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "RtlAllocateAndInitializeSid", stubs.RtlAllocateAndInitializeSid);
    try environment.addBuiltinExportComptime(m, "NtQueryInformationToken", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "RtlFreeSid", stubs.stub_RtlFreeSid);
    try environment.addBuiltinExportComptime(m, "RtlEqualSid", stubs.RtlEqualSid);
    try environment.addBuiltinExportComptime(m, "NtClose", stubs.stub_NtClose);
    try environment.addBuiltinExportComptime(m, "RtlInitUnicodeString", stubs.RtlInitUnicodeString);
    try environment.addBuiltinExportComptime(m, "RtlUnicodeStringToInteger", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "RtlLargeIntegerToChar", kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "RtlAnsiStringToUnicodeString", stubs.stub_RtlAnsiStringToUnicodeString);
    try environment.addBuiltinExportComptime(m, "NtOpenThread", kernel32.stub_args4);

    // CRT intrinsics
    try environment.addBuiltinExport(m, "_chkstk", @intFromPtr(stubs.stub_chkstk));
    try environment.addBuiltinExport(m, "_alloca_probe", @intFromPtr(stubs.stub_chkstk));
    try environment.addBuiltinExportComptime(m, "_allmul", stubs.allmul);
    try environment.addBuiltinExportComptime(m, "_alldiv", stubs.alldiv);

    // String/memory functions
    try environment.addBuiltinExportComptime(m, "RtlUnwind", stubs.stub_RtlUnwind);
    try environment.addBuiltinExportComptimeCC(m, "strrchr", stubs.strrchr, .cdecl);
    try environment.addBuiltinExportComptimeCC(m, "_wcsicmp", stubs.wcsicmp, .cdecl);
    try environment.addBuiltinExportComptimeCC(m, "memmove", stubs.memmove, .cdecl);
}
