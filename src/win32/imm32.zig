//! IMM32.dll registration. There is no input method: no window has a context.

const env = @import("../loader/env.zig");
const shared = @import("shared.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "ImmGetContext", shared.stub_args(1) },
    .{ "ImmReleaseContext", shared.answering(2, 1, .{}) }, // TRUE
    .{ "ImmGetCompositionStringW", shared.stub_args(4) },
    .{ "ImmSetCompositionWindow", shared.stub_args(2) },
    .{ "ImmSetCompositionFontA", shared.stub_args(2) },
    .{ "ImmGetVirtualKey", shared.stub_args(1) },
    .{ "ImmNotifyIME", shared.stub_args(4) },
    .{ "ImmGetCompositionWindow", shared.stub_args(2) },
    .{ "ImmAssociateContext", shared.stub_args(2) },
    .{ "ImmGetDefaultIMEWnd", shared.stub_args(1) },
};

/// Registers imm32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("imm32.dll", exports);
}
