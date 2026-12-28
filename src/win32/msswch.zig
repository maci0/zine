//! MSSWCH.dll registration: the switches with which somebody who cannot type scans the
//! keys of the On-Screen Keyboard. No switch is ever there.

const env = @import("../loader/env.zig");
const stub_args = @import("shared.zig").stub_args;
const answering = @import("shared.zig").answering;
const ordStr = @import("ordinals.zig").ordStr;

/// Every export, shared with the standalone DLL. Programs import them by number.
pub const exports = .{
    .{ ordStr(1), answering(2, 1, .{}) }, // the window that hears of switches, and with which message
    .{ ordStr(8), stub_args(1) }, // a tick of its timer
    .{ ordStr(9), answering(1, 1, .{}) }, // closes a port
    .{ ordStr(10), stub_args(2) }, // the state of a device: not there
    .{ ordStr(11), stub_args(3) }, // reads the settings of a device
    .{ ordStr(12), answering(3, 1, .{}) }, // finds a device of a kind
    .{ ordStr(13), answering(2, 1, .{}) }, // opens a port
    .{ ordStr(14), stub_args(3) }, // writes the settings of a device
};

/// Registers MSSWCH.dll functions with the environment.
/// Implementation status: Stub
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("MSSWCH.dll", exports);
}
