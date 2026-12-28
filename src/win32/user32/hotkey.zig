//! The text of a hot key control, "Ctrl + Shift + F5", and the virtual key with
//! HOTKEYF_* bits it stands for. The key names are those of both frontends.

const std = @import("std");

const HOTKEYF_EXT = 8;
const modifiers = [_]struct { bit: u16, text: []const u8 }{
    .{ .bit = 2, .text = "Ctrl + " }, // HOTKEYF_CONTROL
    .{ .bit = 1, .text = "Shift + " },
    .{ .bit = 4, .text = "Alt + " },
};

const names = [_]struct { vk: u8, text: []const u8 }{
    .{ .vk = 0x08, .text = "Backspace" }, .{ .vk = 0x09, .text = "Tab" },         .{ .vk = 0x0D, .text = "Enter" },
    .{ .vk = 0x13, .text = "Pause" },     .{ .vk = 0x1B, .text = "Esc" },         .{ .vk = 0x20, .text = "Space" },
    .{ .vk = 0x21, .text = "Page Up" },   .{ .vk = 0x22, .text = "Page Down" },   .{ .vk = 0x23, .text = "End" },
    .{ .vk = 0x24, .text = "Home" },      .{ .vk = 0x25, .text = "Left" },        .{ .vk = 0x26, .text = "Up" },
    .{ .vk = 0x27, .text = "Right" },     .{ .vk = 0x28, .text = "Down" },        .{ .vk = 0x2D, .text = "Insert" },
    .{ .vk = 0x2E, .text = "Delete" },    .{ .vk = 0x6A, .text = "Num *" },       .{ .vk = 0x6B, .text = "Num +" },
    .{ .vk = 0x6D, .text = "Num -" },     .{ .vk = 0x6E, .text = "Num ." },       .{ .vk = 0x6F, .text = "Num /" },
    .{ .vk = 0x90, .text = "Num Lock" },  .{ .vk = 0x91, .text = "Scroll Lock" }, .{ .vk = 0xBA, .text = ";" },
    .{ .vk = 0xBB, .text = "=" },         .{ .vk = 0xBC, .text = "," },           .{ .vk = 0xBD, .text = "-" },
    .{ .vk = 0xBE, .text = "." },         .{ .vk = 0xBF, .text = "/" },           .{ .vk = 0xC0, .text = "`" },
    .{ .vk = 0xDB, .text = "[" },         .{ .vk = 0xDC, .text = "\\" },          .{ .vk = 0xDD, .text = "]" },
    .{ .vk = 0xDE, .text = "'" },
};

fn printKey(vk: u8, buf: []u8) []const u8 {
    for (names) |name| if (name.vk == vk) return name.text;
    return switch (vk) {
        '0'...'9', 'A'...'Z' => std.mem.print(buf, "{c}", .{vk}),
        0x60...0x69 => std.mem.print(buf, "Num {d}", .{vk - 0x60}),
        0x70...0x87 => std.mem.print(buf, "F{d}", .{vk - 0x6F}),
        else => "",
    } catch "";
}

/// "None" for no key and for one without a name.
pub fn print(hotkey: u16, buf: []u8) []const u8 {
    var name: [8]u8 = undefined;
    const key = printKey(@truncate(hotkey), &name);
    if (key.len == 0) return "None";
    var out: std.Io.Writer = .fixed(buf);
    for (modifiers) |modifier| if (hotkey >> 8 & modifier.bit != 0) out.writeAll(modifier.text) catch return "None";
    out.writeAll(key) catch return "None";
    return out.buffered();
}

/// 0 for a text that names no key.
pub fn parse(text: []const u8) u16 {
    var key = text;
    var bits: u16 = 0;
    for (modifiers) |modifier| if (std.ascii.startsWithIgnoreCase(key, modifier.text)) {
        bits |= modifier.bit;
        key = key[modifier.text.len..];
    };
    for (1..256) |vk| {
        var name: [8]u8 = undefined;
        if (key.len == 0 or !std.ascii.eqlIgnoreCase(printKey(@intCast(vk), &name), key)) continue;
        switch (vk) {
            0x21...0x28, 0x2D, 0x2E => bits |= HOTKEYF_EXT, // not of the number pad
            else => {},
        }
        return bits << 8 | @as(u16, @intCast(vk));
    }
    return 0;
}

test "a hot key reads back from its text" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Ctrl + Shift + Alt + F5", print(0x0774, &buf));
    try std.testing.expectEqualStrings("Num +", print(0x006B, &buf));
    try std.testing.expectEqualStrings("None", print(0x0200, &buf));
    for ([_]u16{ 0x0774, 0x0341, 0x0A21, 0x0469, 0x02BD, 0x016B, 0x0087 }) |hotkey| {
        try std.testing.expectEqual(hotkey, parse(print(hotkey, &buf)));
    }
    for ([_][]const u8{ "None", "", "Ctrl + ", "F99" }) |text| try std.testing.expectEqual(@as(u16, 0), parse(text));
}
