//! VERSION.dll registration. No file has a version resource here, so the A and W functions agree.

const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const stub_args = @import("shared.zig").stub_args;

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "GetFileVersionInfoSizeA", &stub_GetFileVersionInfoSize },
    .{ "GetFileVersionInfoSizeW", &stub_GetFileVersionInfoSize },
    .{ "GetFileVersionInfoA", stub_args(4) },
    .{ "GetFileVersionInfoW", stub_args(4) },
    .{ "VerQueryValueA", &stub_VerQueryValue },
    .{ "VerQueryValueW", &stub_VerQueryValue },
};

/// Registers VERSION.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("VERSION.dll", exports);
}

pub fn stub_GetFileVersionInfoSize(_: usize, lpdwHandle: usize) callconv(w32cc.WINAPI) u32 {
    if (lpdwHandle != 0) trace.writeGuestPtr(lpdwHandle, 0);
    if (trace.enable_tracing) trace.print("VERSION: GetFileVersionInfoSize -> 0\n", .{});
    return 0;
}

pub fn stub_VerQueryValue(_: usize, _: usize, _: usize, puLen: usize) callconv(w32cc.WINAPI) i32 {
    if (puLen != 0) trace.writeGuestPtr(puLen, 0);
    if (trace.enable_tracing) trace.print("VERSION: VerQueryValue -> 0\n", .{});
    return 0;
}
