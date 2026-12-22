//! PE dialog resource parser.
//!
//! This module handles parsing binary Win32 dialog (and DIALOGEX) resources
//! into a JSON structure for rendering on the GUI backend.

const std = @import("std");
const Module = @import("module.zig").Module;
const pe_resources = @import("../pe_resources.zig");
const json_utils = @import("json_utils.zig");

/// Represents a single control within a dialog.
pub const DialogItem = struct {
    /// Control identifier (ID).
    id: u16,
    /// X coordinate in dialog units.
    x: u16,
    /// Y coordinate in dialog units.
    y: u16,
    /// Width in dialog units.
    cx: u16,
    /// Height in dialog units.
    cy: u16,
    /// Win32 window style flags.
    style: u32,
    /// Text content (e.g., button label).
    text: []const u8,
    /// Window class name (e.g., "Button", "Static").
    class: []const u8,
};

/// Reads a NUL-terminated UTF-16 string from a PE resource into `list` as
/// UTF-8 (clearing `list` first, retaining capacity). Surrogate pairs are
/// combined, so characters outside the BMP survive the trip into the JSON the
/// frontend parses; an unpaired half has no UTF-8 form and becomes U+FFFD.
/// `first` is the leading code unit when the caller has already read it.
fn readUtf16StringInto(allocator: std.mem.Allocator, list: *std.ArrayList(u8), reader: *std.Io.Reader, first: ?u16, comptime strip_cr: bool) !void {
    list.clearRetainingCapacity();

    var unit = first orelse try reader.takeInt(u16, .little);
    while (unit != 0) {
        if (unit < 0x80) {
            if (!strip_cr or unit != '\r') {
                try list.append(allocator, @intCast(unit));
            }
            unit = try reader.takeInt(u16, .little);
            continue;
        }
        var cp: u21 = unit;
        if (unit >= 0xD800 and unit < 0xDC00) {
            cp = 0xFFFD;
            if (reader.buffered().len >= 2) {
                const next = try reader.takeInt(u16, .little);
                if (next >= 0xDC00 and next < 0xE000) {
                    cp = @as(u21, 0x10000) + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, next) - 0xDC00);
                } else {
                    // `next` is already consumed and is not part of the pair,
                    // so it must be emitted as a code point of its own or the
                    // character is lost from the string.
                    try appendCodepoint(allocator, list, 0xFFFD);
                    if (!strip_cr or next != '\r') {
                        try appendCodepoint(allocator, list, next);
                    }
                }
            }
        } else if (unit >= 0xDC00 and unit < 0xE000) {
            cp = 0xFFFD;
        }
        try appendCodepoint(allocator, list, cp);
        unit = try reader.takeInt(u16, .little);
    }
}

fn appendCodepoint(allocator: std.mem.Allocator, list: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try list.appendSlice(allocator, buf[0..n]);
}

/// Parses a binary dialog resource from a PE module and returns its JSON representation.
pub fn parseDialogResource(allocator: std.mem.Allocator, module: *Module, dialog_id: u32) !?[]const u8 {
    const data = module.getResource(pe_resources.RT_DIALOG, dialog_id) orelse return null;
    return parseDialogData(allocator, data);
}

/// Parses one raw RT_DIALOG resource blob and returns its JSON representation.
/// `data` comes from the PE resource directory and is untrusted: every read is
/// bounds-checked by the fixed reader, so a truncated or self-contradictory
/// resource rejects rather than reading past the blob.
pub fn parseDialogData(allocator: std.mem.Allocator, data: []const u8) !?[]const u8 {
    if (data.len < 18) return null;

    var reader = std.Io.Reader.fixed(data);

    // Detect DIALOGEX vs DIALOG
    // DIALOGEX starts with: dlgVer(u16)=1, signature(u16)=0xFFFF
    // DIALOG starts with: style(u32) which does NOT start with 0x0001FFFF
    const first_word = try reader.takeInt(u16, .little);
    const second_word = try reader.takeInt(u16, .little);
    const is_dialogex = (first_word == 1 and second_word == 0xFFFF);

    var style: u32 = undefined;
    var cdit: u16 = undefined;
    var dlg_x: u16 = undefined;
    var dlg_y: u16 = undefined;
    var dlg_cx: u16 = undefined;
    var dlg_cy: u16 = undefined;

    if (is_dialogex) {
        // DIALOGEX header:
        //   dlgVer(2) + signature(2) [already read]
        //   helpID(4), exStyle(4), style(4), cDlgItems(2), x(2), y(2), cx(2), cy(2)
        _ = try reader.takeInt(u32, .little); // helpID
        _ = try reader.takeInt(u32, .little); // exStyle
        style = try reader.takeInt(u32, .little);
        cdit = try reader.takeInt(u16, .little);
        dlg_x = try reader.takeInt(u16, .little);
        dlg_y = try reader.takeInt(u16, .little);
        dlg_cx = try reader.takeInt(u16, .little);
        dlg_cy = try reader.takeInt(u16, .little);
    } else {
        // DIALOG header — first 4 bytes we already read are the style
        style = @as(u32, second_word) << 16 | @as(u32, first_word);
        _ = try reader.takeInt(u32, .little); // exstyle
        cdit = try reader.takeInt(u16, .little);
        dlg_x = try reader.takeInt(u16, .little);
        dlg_y = try reader.takeInt(u16, .little);
        dlg_cx = try reader.takeInt(u16, .little);
        dlg_cy = try reader.takeInt(u16, .little);
    }

    var c = try reader.takeInt(u16, .little);
    if (c == 0xFFFF) {
        _ = try reader.takeInt(u16, .little);
    } else {
        while (c != 0) {
            c = try reader.takeInt(u16, .little);
        }
    }

    c = try reader.takeInt(u16, .little);
    if (c == 0xFFFF) {
        _ = try reader.takeInt(u16, .little);
    } else {
        while (c != 0) {
            c = try reader.takeInt(u16, .little);
        }
    }

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    try readUtf16StringInto(allocator, &scratch, &reader, null, false);

    // DS_SETFONT = 0x40
    if ((style & 0x40) != 0) {
        _ = try reader.takeInt(u16, .little); // pointsize
        if (is_dialogex) {
            _ = try reader.takeInt(u16, .little); // weight
            _ = try reader.takeInt(u16, .little); // italic + charset
        }
        // Read typeface name
        while (true) {
            c = try reader.takeInt(u16, .little);
            if (c == 0) break;
        }
    }

    // Stream directly into the JSON writer instead of building an intermediate
    // DialogItem AST (eliminates O(cdit) per-item heap allocations).
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"type\": \"custom_dialog\", \"title\": \"");
    try json_utils.writeJsonString(w, scratch.items);
    try w.print("\", \"x\": {d}, \"y\": {d}, \"cx\": {d}, \"cy\": {d}, \"items\": [", .{ dlg_x, dlg_y, dlg_cx, dlg_cy });

    var i: usize = 0;
    while (i < cdit) : (i += 1) {
        // align to DWORD
        const pos = reader.seek;
        if ((pos % 4) != 0) {
            try reader.discardAll(4 - (pos % 4));
        }

        var item_style: u32 = undefined;
        var item_x: u16 = undefined;
        var item_y: u16 = undefined;
        var item_cx: u16 = undefined;
        var item_cy: u16 = undefined;
        var id: u16 = undefined;

        if (is_dialogex) {
            // DLGITEMTEMPLATEEX: helpID(4), exStyle(4), style(4), x(2), y(2), cx(2), cy(2), id(4)
            _ = try reader.takeInt(u32, .little); // helpID
            _ = try reader.takeInt(u32, .little); // exStyle
            item_style = try reader.takeInt(u32, .little);
            item_x = try reader.takeInt(u16, .little);
            item_y = try reader.takeInt(u16, .little);
            item_cx = try reader.takeInt(u16, .little);
            item_cy = try reader.takeInt(u16, .little);
            const id32 = try reader.takeInt(u32, .little);
            id = @truncate(id32);
        } else {
            // DLGITEMTEMPLATE: style(4), exStyle(4), x(2), y(2), cx(2), cy(2), id(2)
            item_style = try reader.takeInt(u32, .little);
            _ = try reader.takeInt(u32, .little); // exStyle
            item_x = try reader.takeInt(u16, .little);
            item_y = try reader.takeInt(u16, .little);
            item_cx = try reader.takeInt(u16, .little);
            item_cy = try reader.takeInt(u16, .little);
            id = try reader.takeInt(u16, .little);
        }

        // Window Class array - capture the class name
        var class_name: []const u8 = "Unknown";
        c = try reader.takeInt(u16, .little);
        if (c == 0xFFFF) {
            const class_atom = try reader.takeInt(u16, .little);
            class_name = switch (class_atom) {
                0x0080 => "Button",
                0x0081 => "Edit",
                0x0082 => "Static",
                0x0083 => "ListBox",
                0x0084 => "ScrollBar",
                0x0085 => "ComboBox",
                else => "Unknown",
            };
        } else {
            // String class name — capture it (e.g. SysTabControl32, SysListView32).
            // `c` is the first code unit, already consumed; pass it on or the
            // first character of every string class name is lost.
            try readUtf16StringInto(allocator, &scratch, &reader, c, false);
            if (scratch.items.len > 0) {
                class_name = scratch.items;
            }
        }

        if (i > 0) try w.writeAll(", ");
        try w.print("{{\"id\": {d}, \"x\": {d}, \"y\": {d}, \"cx\": {d}, \"cy\": {d}, \"style\": {d}, \"class\": \"", .{ id, item_x, item_y, item_cx, item_cy, item_style });
        try json_utils.writeJsonString(w, class_name);
        try w.writeAll("\", \"text\": \"");

        // Title array (reuse scratch now that class_name has been written)
        c = try reader.takeInt(u16, .little);
        if (c == 0xFFFF) {
            _ = try reader.takeInt(u16, .little);
        } else {
            // The first unit was already consumed; CR/LF pairs become a single
            // LF, as the resource compiler stores multi-line text that way.
            try readUtf16StringInto(allocator, &scratch, &reader, c, true);
            try json_utils.writeJsonString(w, scratch.items);
        }
        try w.writeAll("\"}");

        const creation_data_len = try reader.takeInt(u16, .little);
        try reader.discardAll(creation_data_len);
    }

    try w.writeAll("]}");

    var list = aw.toArrayList();
    const slice = try list.toOwnedSlice(allocator);
    return slice;
}

const testing = std.testing;

test "parseDialogData: string class name keeps its first character" {
    // DIALOG (not DIALOGEX), one item whose class is the string
    // "SysTabControl32" and whose title is "Hi". The first class code unit
    // is read by the caller before dispatching on it, so it must be handed
    // to the string reader or the class comes out as "ysTabControl32".
    const data = [_]u8{
        0, 0, 0, 0, // style
        0, 0, 0, 0, // exStyle
        1, 0, // cdit 1
        0, 0, 0, 0, 0, 0, 0, 0, // x, y, cx, cy
        0, 0, // menu name: empty
        0, 0, // window class: empty string
        'T', 0, 0, 0, // title "T" (ends on the DWORD boundary, no pad needed)
        0, 0, // padding to the DWORD boundary the item starts on
        0x50, 0, 0, 0, // item style
        0, 0, 0, 0, // item exStyle
        10, 0, 10, 0, 60, 0, 20, 0, // x, y, cx, cy
        1,   0, // id 1
        'S', 0,
        'y', 0,
        's', 0,
        'T', 0,
        'a', 0,
        'b', 0,
        'C', 0,
        'o', 0,
        'n', 0,
        't', 0,
        'r', 0,
        'o', 0,
        'l', 0,
        '3', 0,
        '2', 0,
        0,   0,
        'H', 0, 'i', 0, 0, 0, // title "Hi"
        0, 0, // creation data length 0
    };
    const json = (try parseDialogData(testing.allocator, &data)).?;
    defer testing.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array;
    try testing.expectEqual(@as(usize, 1), items.items.len);
    try testing.expectEqualStrings("SysTabControl32", items.items[0].object.get("class").?.string);
    try testing.expectEqualStrings("Hi", items.items[0].object.get("text").?.string);
}
