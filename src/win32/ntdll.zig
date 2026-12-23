//! NTDLL.dll registration.

const env = @import("../loader/env.zig");
const failing = @import("shared.zig").failing;
const stubs = @import("ntdll/ntapi.zig");

/// 0 is STATUS_SUCCESS.
const STATUS_NOT_IMPLEMENTED = 0xC0000002;

/// The stdcall exports, shared with the standalone DLL.
pub const exports = .{
    // Core NT functions
    .{ "RtlFreeAnsiString", &stubs.stub_RtlFreeAnsiString },
    .{ "RtlUnicodeStringToAnsiString", &stubs.stub_RtlUnicodeStringToAnsiString },
    .{ "NtQuerySystemInformation", &stubs.NtQuerySystemInformation },
    .{ "RtlTimeToElapsedTimeFields", &stubs.stub_RtlTimeToElapsedTimeFields },
    .{ "RtlElapsedTimeToTimeFields", &stubs.stub_RtlElapsedTimeToTimeFields },

    // Version/SID functions
    .{ "VerSetConditionMask", &stubs.VerSetConditionMask },
    .{ "NtOpenProcessToken", failing(3, STATUS_NOT_IMPLEMENTED) },
    .{ "RtlAllocateAndInitializeSid", &stubs.RtlAllocateAndInitializeSid },
    .{ "NtQueryInformationToken", failing(5, STATUS_NOT_IMPLEMENTED) },
    .{ "RtlFreeSid", &stubs.stub_RtlFreeSid },
    .{ "RtlEqualSid", &stubs.RtlEqualSid },
    .{ "NtClose", &stubs.stub_NtClose },
    .{ "RtlInitUnicodeString", &stubs.RtlInitUnicodeString },
    .{ "RtlUnicodeStringToInteger", failing(3, STATUS_NOT_IMPLEMENTED) },
    .{ "RtlLargeIntegerToChar", failing(4, STATUS_NOT_IMPLEMENTED) },
    .{ "RtlAnsiStringToUnicodeString", &stubs.stub_RtlAnsiStringToUnicodeString },
    .{ "NtOpenThread", failing(4, STATUS_NOT_IMPLEMENTED) },

    // CRT intrinsics
    .{ "_allmul", &stubs.allmul },
    .{ "_alldiv", &stubs.alldiv },

    .{ "RtlUnwind", &stubs.RtlUnwind },
};

/// The cdecl exports, shared with the standalone DLL.
pub const cdecl_exports = .{
    .{ "strrchr", &stubs.strrchr },
    .{ "_wcsicmp", &stubs.wcsicmp },
    .{ "memmove", &stubs.memmove },
};

/// Registers NTDLL.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "ntdll.dll";
    try environment.addBuiltinExport(m, "_chkstk", @intFromPtr(stubs.stub_chkstk));
    try environment.addBuiltinExport(m, "_alloca_probe", @intFromPtr(stubs.stub_chkstk));
    try environment.addBuiltinExports(m, exports);
    inline for (cdecl_exports) |e| try environment.addBuiltinExportComptimeCC(m, e[0], e[1], .cdecl);
}
