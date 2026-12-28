//! Writes DLGTEMPLATEs for the dialogs of zine's own, with places in dialog units.
const std = @import("std");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const w32 = @import("../constants.zig");

pub const WS_TABSTOP = 0x0001_0000;
pub const WS_DISABLED = 0x0800_0000;
const WS_POPUP = 0x8000_0000;
const WS_SYSMENU = 0x0008_0000;
const DS_MODALFRAME = 0x80;

/// The head of a dialog `size` large that `count` items follow.
pub fn begin(out: *std.Io.Writer, size: [2]i16, count: usize, title: []const u8) !void {
    try out.writeInt(u32, WS_POPUP | user32.WS_CAPTION | WS_SYSMENU | DS_MODALFRAME | user32.WS_VISIBLE, .little);
    try out.writeInt(u32, 0, .little);
    try out.writeInt(u16, @intCast(count), .little);
    for ([_]i16{ 0, 0, size[0], size[1] }) |v| try out.writeInt(i16, v, .little);
    try out.writeInt(u32, 0, .little); // no menu, no class
    try writeText(out, title);
}

/// One control, at x, y, width and height. `style` is without WS_CHILD.
pub fn item(out: *std.Io.Writer, style: u32, at: [4]i16, id: u16, class: []const u8, text: []const u8) !void {
    while (out.end % 4 != 0) try out.writeByte(0);
    try out.writeInt(u32, style | w32.WS_CHILD, .little);
    try out.writeInt(u32, 0, .little);
    for (at) |v| try out.writeInt(i16, v, .little);
    try out.writeInt(u16, id, .little);
    try writeText(out, class);
    try writeText(out, text);
    try out.writeInt(u16, 0, .little);
}

fn writeText(out: *std.Io.Writer, text: []const u8) !void {
    var units: [300]u16 = undefined;
    for (units[0..text_utils.utf8ToWide(text, &units)]) |unit| try out.writeInt(u16, unit, .little);
    try out.writeInt(u16, 0, .little);
}
