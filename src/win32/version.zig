//! VERSION.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

/// Registers VERSION.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "VERSION.dll";
    try environment.addBuiltinExportComptime(m, "GetFileVersionInfoSizeA", stub_GetFileVersionInfoSizeA);
    try environment.addBuiltinExportComptime(m, "GetFileVersionInfoA", stub_GetFileVersionInfoA);
    try environment.addBuiltinExportComptime(m, "VerQueryValueA", stub_VerQueryValueA);
    try environment.addBuiltinExportComptime(m, "GetFileVersionInfoSizeW", stub_GetFileVersionInfoSizeW);
    try environment.addBuiltinExportComptime(m, "GetFileVersionInfoW", stub_GetFileVersionInfoW);
    try environment.addBuiltinExportComptime(m, "VerQueryValueW", stub_VerQueryValueW);
}

fn stub_GetFileVersionInfoSizeA(_: usize, lpdwHandle: usize) callconv(w32cc.WINAPI) u32 {
    if (lpdwHandle != 0) {
        @as(*u32, @ptrFromInt(lpdwHandle)).* = 0;
    }
    if (trace.enable_tracing) trace.print("VERSION: GetFileVersionInfoSizeA -> 0\n", .{});
    return 0;
}

fn stub_GetFileVersionInfoA(_: usize, _: u32, _: u32, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("VERSION: GetFileVersionInfoA -> 0\n", .{});
    return 0;
}

fn stub_VerQueryValueA(_: usize, _: usize, _: usize, puLen: usize) callconv(w32cc.WINAPI) i32 {
    if (puLen != 0) {
        @as(*u32, @ptrFromInt(puLen)).* = 0;
    }
    if (trace.enable_tracing) trace.print("VERSION: VerQueryValueA -> 0\n", .{});
    return 0;
}

fn stub_GetFileVersionInfoSizeW(_: usize, lpdwHandle: usize) callconv(w32cc.WINAPI) u32 {
    if (lpdwHandle != 0) {
        @as(*u32, @ptrFromInt(lpdwHandle)).* = 0;
    }
    if (trace.enable_tracing) trace.print("VERSION: GetFileVersionInfoSizeW -> 0\n", .{});
    return 0;
}

fn stub_GetFileVersionInfoW(_: usize, _: u32, _: u32, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("VERSION: GetFileVersionInfoW -> 0\n", .{});
    return 0;
}

fn stub_VerQueryValueW(_: usize, _: usize, _: usize, puLen: usize) callconv(w32cc.WINAPI) i32 {
    if (puLen != 0) {
        @as(*u32, @ptrFromInt(puLen)).* = 0;
    }
    if (trace.enable_tracing) trace.print("VERSION: VerQueryValueW -> 0\n", .{});
    return 0;
}
