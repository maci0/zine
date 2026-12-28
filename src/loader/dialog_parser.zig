//! PE dialog resource parser.
//!
//! This module handles parsing binary Win32 dialog (and DIALOGEX) resources
//! into a JSON structure for rendering on the GUI backend.

const std = @import("std");
const Module = @import("module.zig").Module;
const pe_resources = @import("../pe_resources.zig");
const json_utils = @import("json_utils.zig");
const renderer = @import("../gui/renderer.zig");

/// Reads a NUL-terminated UTF-16 string from a PE resource into `list` as
/// UTF-8 (clearing `list` first, retaining capacity). Surrogate pairs are
/// combined, so characters outside the BMP survive the trip into the JSON the
/// frontend parses; an unpaired half has no UTF-8 form and becomes U+FFFD.
/// `first` is the leading code unit when the caller has already read it.
fn readUtf16StringInto(allocator: std.mem.Allocator, list: *std.ArrayList(u8), reader: *std.Io.Reader, first: ?u16, comptime strip_cr: bool) !void {
    list.clearRetainingCapacity();

    var unit = first orelse try reader.takeInt(u16, .little);
    while (unit != 0) {
        const high = unit;
        unit = try reader.takeInt(u16, .little);
        const cp: u21 = switch (high) {
            '\r' => if (strip_cr) continue else '\r',
            0xD800...0xDBFF => switch (unit) {
                0xDC00...0xDFFF => |low| pair: {
                    unit = try reader.takeInt(u16, .little);
                    break :pair @as(u21, 0x10000) + ((@as(u21, high) - 0xD800) << 10) + (@as(u21, low) - 0xDC00);
                },
                else => 0xFFFD,
            },
            0xDC00...0xDFFF => 0xFFFD,
            else => high,
        };
        if (cp < 0x80) try list.append(allocator, @intCast(cp)) else try json_utils.appendCodepoint(allocator, list, cp);
    }
}

/// Position and size as both template formats store them: x, y, cx, cy.
fn takeRect(reader: *std.Io.Reader) ![4]u16 {
    var rect: [4]u16 = undefined;
    for (&rect) |*field| field.* = try reader.takeInt(u16, .little);
    return rect;
}

/// A menu or class field of a template.
pub const Name = union(enum) {
    none,
    ordinal: u16,
    /// UTF-16 with its NUL, inside the template.
    string: []const u8,

    /// 0xFFFF and an ordinal, or a NUL-terminated string.
    fn take(reader: *std.Io.Reader, data: []const u8) !Name {
        const start = reader.seek;
        var c = try reader.takeInt(u16, .little);
        if (c == 0xFFFF) return .{ .ordinal = try reader.takeInt(u16, .little) };
        if (c == 0) return .none;
        while (c != 0) c = try reader.takeInt(u16, .little);
        return .{ .string = data[start..reader.seek] };
    }
};

/// The menu and the window class a template names, and the title.
pub const Names = struct { menu: Name = .none, class: Name = .none, title: Name = .none };

/// Reads them from a template, none when it ends before.
pub fn parseNames(data: []const u8) Names {
    var reader = std.Io.Reader.fixed(data);
    // Before them: DLGTEMPLATEEX has 26 bytes, DLGTEMPLATE 18.
    const is_dialogex = data.len >= 4 and std.mem.readInt(u32, data[0..4], .little) == 0xFFFF_0001;
    reader.discardAll(if (is_dialogex) 26 else 18) catch return .{};
    var names: Names = .{};
    inline for (.{ "menu", "class", "title" }) |name| @field(names, name) = Name.take(&reader, data) catch break;
    return names;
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

    // DIALOGEX: dlgVer(2) + signature(2) [already read], helpID(4), exStyle(4), style(4)
    // DIALOG: style(4) [already read], exStyle(4)
    // Both continue with cDlgItems(2), x(2), y(2), cx(2), cy(2)
    try reader.discardAll(if (is_dialogex) 8 else 4);
    const style = if (is_dialogex)
        try reader.takeInt(u32, .little)
    else
        @as(u32, second_word) << 16 | first_word;
    const cdit = try reader.takeInt(u16, .little);
    const dlg = try takeRect(&reader);

    _ = try Name.take(&reader, data); // menu
    _ = try Name.take(&reader, data); // window class

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(allocator);

    try readUtf16StringInto(allocator, &scratch, &reader, null, false);

    // DS_SETFONT = 0x40
    if ((style & 0x40) != 0) {
        // pointsize(2), and for DIALOGEX weight(2) + italic(1) + charset(1)
        try reader.discardAll(if (is_dialogex) 6 else 2);
        while (try reader.takeInt(u16, .little) != 0) {} // typeface name
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"type\": \"custom_dialog\", \"title\": \"");
    try json_utils.writeJsonString(w, scratch.items);
    try w.print("\", \"x\": {d}, \"y\": {d}, \"cx\": {d}, \"cy\": {d}, \"items\": [", .{ dlg[0], dlg[1], dlg[2], dlg[3] });

    var used: std.StaticBitSet(1 << 16) = .empty;
    var i: usize = 0;
    while (i < cdit) : (i += 1) {
        // align to DWORD
        const pos = reader.seek;
        if ((pos % 4) != 0) {
            try reader.discardAll(4 - (pos % 4));
        }

        // DLGITEMTEMPLATEEX: helpID(4), exStyle(4), style(4), x(2), y(2), cx(2), cy(2), id(4)
        // DLGITEMTEMPLATE: style(4), exStyle(4), x(2), y(2), cx(2), cy(2), id(2)
        if (is_dialogex) try reader.discardAll(4);
        const first = try reader.takeInt(u32, .little);
        const second = try reader.takeInt(u32, .little);
        const item_style, const exstyle = if (is_dialogex) .{ second, first } else .{ first, second };
        const rect = try takeRect(&reader);
        // Several controls can have the id IDC_STATIC, 0xFFFF, or by mistake another.
        // Each then gets one past the 16 bits of the others, by which the frontend tells
        // them apart, and `ctrl_id` has that of the template.
        const template_id = try reader.takeInt(u16, .little);
        const repeated = template_id != 0xFFFF and used.isSet(template_id);
        used.set(template_id);
        const id: usize = if (template_id == 0xFFFF or repeated) 0x10000 + i else template_id;
        if (is_dialogex) try reader.discardAll(2); // the id's high word

        // Window Class array - capture the class name
        var class_name: []const u8 = "Unknown";
        var c = try reader.takeInt(u16, .little);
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
            // String class name; capture it (e.g. SysTabControl32, SysListView32).
            // `c` is the first code unit, already consumed; pass it on or the
            // first character of every string class name is lost.
            try readUtf16StringInto(allocator, &scratch, &reader, c, false);
            if (scratch.items.len > 0) {
                class_name = renderer.controlClass(scratch.items);
            }
        }

        if (i > 0) try w.writeAll(", ");
        try w.print("{{\"id\": {d}, \"x\": {d}, \"y\": {d}, \"cx\": {d}, \"cy\": {d}, \"style\": {d}, \"exstyle\": {d}, \"class\": \"", .{ id, rect[0], rect[1], rect[2], rect[3], item_style, exstyle });
        try json_utils.writeJsonString(w, class_name);
        try w.writeAll("\", \"text\": \"");

        // Title array (reuse scratch now that class_name has been written)
        c = try reader.takeInt(u16, .little);
        var resource: u16 = 0; // An ordinal: the icon or bitmap of a static.
        if (c == 0xFFFF) {
            resource = try reader.takeInt(u16, .little);
        } else {
            // The first unit was already consumed; CR/LF pairs become a single
            // LF, as the resource compiler stores multi-line text that way.
            try readUtf16StringInto(allocator, &scratch, &reader, c, true);
            try json_utils.writeJsonString(w, scratch.items);
        }
        try w.writeAll("\"");
        if (resource != 0) try w.print(", \"resource\": {d}", .{resource});
        if (repeated) try w.print(", \"ctrl_id\": {d}", .{template_id});
        try w.writeByte('}');

        const creation_data_len = try reader.takeInt(u16, .little);
        try reader.discardAll(creation_data_len);
    }

    try w.writeAll("]}");

    var list = aw.toArrayList();
    const slice = try list.toOwnedSlice(allocator);
    return slice;
}

const testing = std.testing;

test "an unpaired high surrogate becomes one U+FFFD and keeps the unit after it" {
    const cases = [_]struct { units: []const u16, want: []const u8 }{
        .{ .units = &.{ 'a', 0xD83D, 'b', 0 }, .want = "a\u{FFFD}b" },
        // The terminator is not swallowed: the unit after it stays unread.
        .{ .units = &.{ 0xD83D, 0, 'x' }, .want = "\u{FFFD}" },
        .{ .units = &.{ 0xD83D, 0xD83D, 0xDE00, 0 }, .want = "\u{FFFD}\u{1F600}" },
        .{ .units = &.{ 0xDE00, '\r', 0xE9, 0 }, .want = "\u{FFFD}\u{E9}" },
    };
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    for (cases) |case| {
        var reader: std.Io.Reader = .fixed(std.mem.sliceAsBytes(case.units));
        try readUtf16StringInto(std.testing.allocator, &list, &reader, null, true);
        try std.testing.expectEqualStrings(case.want, list.items);
        const terminator = std.mem.findScalar(u16, case.units, 0).?;
        try std.testing.expectEqual(2 * (terminator + 1), reader.seek);
    }
}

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

test "parseDialogData: a string class name gets the spelling the UIs compare" {
    // The template above with one item of class "BUTTON" and no title.
    const header = [_]u16{ 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 };
    const item = [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 'B', 'U', 'T', 'T', 'O', 'N', 0, 0, 0 };
    const json = (try parseDialogData(testing.allocator, std.mem.sliceAsBytes(&(header ++ item)))).?;
    defer testing.allocator.free(json);
    try testing.expect(std.mem.find(u8, json, "\"class\": \"Button\"") != null);
}

test "parseNames reads the menu and class of both template forms" {
    const names = [_]u16{ 0xFFFF, 107, 'S', 'c', 'i', 0 };
    const plain = [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ names;
    const extended = [_]u16{ 1, 0xFFFF } ++ [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ names;
    for ([_][]const u8{ std.mem.sliceAsBytes(&plain), std.mem.sliceAsBytes(&extended) }) |data| {
        const got = parseNames(data);
        try std.testing.expectEqual(@as(u16, 107), got.menu.ordinal);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(names[2..]), got.class.string);
        // Cut short, it names what came before.
        try std.testing.expectEqual(Name.none, parseNames(data[0 .. data.len - 1]).class);
        try std.testing.expectEqual(Name.none, parseNames(data[0..10]).menu);
    }
}

test "parseDialogData: controls without an id get one each, a numbered title its resource" {
    // Two STATIC controls (class ordinal 0x0082) with id 0xFFFF, the first of the
    // icon 5 and with WS_EX_CLIENTEDGE.
    const header = [_]u16{ 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0 };
    const icon = [_]u16{ 3, 0, 0x200, 0, 0, 0, 0, 0, 0xFFFF, 0xFFFF, 0x82, 0xFFFF, 5, 0 };
    const text = [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0, 0xFFFF, 0xFFFF, 0x82, 'a', 0, 0 };
    const data = header ++ icon ++ text;
    const json = (try parseDialogData(std.testing.allocator, std.mem.sliceAsBytes(&data))).?;
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array.items;
    try std.testing.expectEqual([2]i64{ 0x10000, 0x10001 }, [2]i64{ items[0].object.get("id").?.integer, items[1].object.get("id").?.integer });
    try std.testing.expectEqual(@as(i64, 5), items[0].object.get("resource").?.integer);
    try std.testing.expectEqual(@as(i64, 0x200), items[0].object.get("exstyle").?.integer);
    try std.testing.expectEqualStrings("a", items[1].object.get("text").?.string);
}

test "parseDialogData: the second control with an id gets another, and keeps its own beside it" {
    const header = [_]u16{ 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0 };
    const control = [_]u16{ 0, 0, 0, 0, 0, 0, 0, 0, 7, 0xFFFF, 0x82, 'a', 0, 0 };
    const data = header ++ control ++ control;
    const json = (try parseDialogData(std.testing.allocator, std.mem.sliceAsBytes(&data))).?;
    defer std.testing.allocator.free(json);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.object.get("items").?.array.items;
    try std.testing.expectEqual([2]i64{ 7, 0x10001 }, [2]i64{ items[0].object.get("id").?.integer, items[1].object.get("id").?.integer });
    try std.testing.expectEqual(null, items[0].object.get("ctrl_id"));
    try std.testing.expectEqual(7, items[1].object.get("ctrl_id").?.integer);
}
