//! IMM32.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

/// Registers IMM32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "imm32.dll";
    try environment.addBuiltinExportComptime(m, "ImmGetContext", stub_ImmGetContext);
    try environment.addBuiltinExportComptime(m, "ImmReleaseContext", stub_ImmReleaseContext);
    try environment.addBuiltinExportComptime(m, "ImmGetCompositionStringW", stub_ImmGetCompositionStringW);
    try environment.addBuiltinExportComptime(m, "ImmSetCompositionWindow", stub_ImmSetCompositionWindow);
    try environment.addBuiltinExportComptime(m, "ImmSetCompositionFontA", stub_ImmSetCompositionFontA);
    try environment.addBuiltinExportComptime(m, "ImmGetVirtualKey", stub_ImmGetVirtualKey);

    // --- Remaining IMM32 stubs for 100% win2k coverage ---
    const kernel32 = @import("kernel32.zig");
    try environment.addBuiltinExportComptime(m, "ImmNotifyIME", kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "ImmGetCompositionWindow", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "ImmAssociateContext", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "ImmGetDefaultIMEWnd", kernel32.stub_args1);
}

pub fn stub_ImmGetContext(_: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("IMM32: ImmGetContext\n", .{});
    return 0;
}

fn stub_ImmReleaseContext(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("IMM32: ImmReleaseContext\n", .{});
    return 1;
}

fn stub_ImmGetCompositionStringW(_: usize, _: u32, _: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("IMM32: ImmGetCompositionStringW\n", .{});
    return 0;
}

fn stub_ImmSetCompositionWindow(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("IMM32: ImmSetCompositionWindow\n", .{});
    return 0;
}

fn stub_ImmSetCompositionFontA(_: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("IMM32: ImmSetCompositionFontA\n", .{});
    return 0;
}

fn stub_ImmGetVirtualKey(_: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("IMM32: ImmGetVirtualKey\n", .{});
    return 0;
}
