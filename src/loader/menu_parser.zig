//! PE menu resource parser.
//!
//! This module handles parsing binary Win32 menu resources into a hierarchical
//! JSON structure suitable for the GUI backend.

const std = @import("std");
const json_utils = @import("json_utils.zig");

/// The item is a popup submenu; a command item carries an id word instead.
const MF_POPUP: u16 = 0x0010;
/// The item is the last of its list.
const MF_END: u16 = 0x0080;

/// Parses a binary menu resource, a MENU or a MENUEX, and returns a JSON string
/// representing the menu. The `flags` of an item are its MF_*, MFT_* and MFS_* bits.
pub fn parseMenuResource(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    // MENUITEMTEMPLATEHEADER: versionNumber(2), then the bytes between the
    // header and the first item(2). Version 1 is MENUEX, another item layout.
    var offset: usize = 0;
    const version = try takeU16(data, &offset);
    if (version > 1) return error.InvalidMenuResource;
    const gap = try takeU16(data, &offset);
    offset += gap;
    if (offset > data.len) return error.InvalidMenuResource;

    // Stream directly into the JSON writer using one reusable scratch buffer
    // for UTF-16LE -> UTF-8 name decoding (eliminates O(items) AST allocations).
    var name_utf8: std.ArrayList(u8) = .empty;
    defer name_utf8.deinit(allocator);

    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const writer = &aw.writer;
    try writer.writeAll("{\"type\":\"menu\",\"menu\":[");

    try parseItems(allocator, writer, &name_utf8, data, &offset, 0, version == 1);
    try writer.writeAll("]}");

    var list = aw.toArrayList();
    errdefer list.deinit(allocator);
    return list.toOwnedSlice(allocator);
}

/// Maximum popup nesting accepted. Each level costs one stack frame, and a
/// crafted resource adds a level every four bytes (flags, empty name), so an
/// unbounded walk overflows the stack well before the input is exhausted.
pub const max_popup_depth = 32;

const Item = struct { flags: u16, id: u16 };

/// The part of an item before its name. MENUEX: dwType(4), dwState(4), uId(4), then a
/// word with 1 for a popup and MF_END, on a boundary of 4 bytes.
fn takeItem(data: []const u8, offset: *usize, extended: bool) error{InvalidMenuResource}!Item {
    if (!extended) {
        const flags = try takeU16(data, offset);
        return .{ .flags = flags, .id = if ((flags & MF_POPUP) != 0) 0 else try takeU16(data, offset) };
    }
    try alignTo4(data, offset);
    const kind = try takeU32(data, offset);
    const state = try takeU32(data, offset);
    const id: u16 = @truncate(try takeU32(data, offset));
    const place = try takeU16(data, offset);
    const is_popup = (place & 1) != 0;
    var flags: u16 = @truncate((kind & 0x0A00) | (state & 0x100B)); // MFT_SEPARATOR, MFT_RADIOCHECK; MFS_*
    if (is_popup) flags |= MF_POPUP;
    return .{ .flags = flags | (place & MF_END), .id = if (is_popup) 0 else id };
}

/// Parses one item list, up to and including its MF_END item, into the
/// elements of a JSON array.
fn parseItems(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    name_utf8: *std.ArrayList(u8),
    data: []const u8,
    offset: *usize,
    depth: u32,
    extended: bool,
) !void {
    var first = true;
    while (offset.* < data.len) {
        if (!first) try writer.writeAll(",");
        first = false;
        if (depth > max_popup_depth) return error.MenuNestingTooDeep;
        const item = try takeItem(data, offset, extended);
        const is_popup = (item.flags & MF_POPUP) != 0;

        // Decode UTF-16LE name straight into the reusable UTF-8 buffer, preserving
        // the exact surrogate validation errors of std.unicode.utf16LeToUtf8Alloc.
        name_utf8.clearRetainingCapacity();
        while (true) {
            const c = try takeU16(data, offset);
            if (c == 0) break;
            if (c >= 0xD800 and c < 0xDC00) {
                // High surrogate: must be followed by a low surrogate before NUL.
                const low = try takeU16(data, offset);
                if (low == 0) return error.DanglingSurrogateHalf;
                if (low < 0xDC00 or low >= 0xE000) return error.ExpectedSecondSurrogateHalf;
                try json_utils.appendCodepoint(allocator, name_utf8, 0x10000 + ((@as(u21, c) - 0xD800) << 10) + (low - 0xDC00));
            } else if (c >= 0xDC00 and c < 0xE000) {
                return error.UnexpectedSecondSurrogateHalf;
            } else {
                try json_utils.appendCodepoint(allocator, name_utf8, c);
            }
        }

        try writer.print("{{\"id\":{d},\"name\":\"", .{item.id});
        try json_utils.writeJsonString(writer, name_utf8.items);
        try writer.print("\",\"flags\":{d}", .{item.flags});
        if (is_popup) {
            if (extended) {
                try alignTo4(data, offset);
                _ = try takeU32(data, offset); // dwHelpId
            }
            try writer.writeAll(",\"popup\":[");
            try parseItems(allocator, writer, name_utf8, data, offset, depth + 1, extended);
            try writer.writeAll("]");
        }
        try writer.writeAll("}");
        if ((item.flags & MF_END) != 0) return;
    }
}

fn takeU16(data: []const u8, offset: *usize) error{InvalidMenuResource}!u16 {
    if (data.len - offset.* < 2) return error.InvalidMenuResource;
    defer offset.* += 2;
    return std.mem.readInt(u16, data[offset.*..][0..2], .little);
}

fn takeU32(data: []const u8, offset: *usize) error{InvalidMenuResource}!u32 {
    if (data.len - offset.* < 4) return error.InvalidMenuResource;
    defer offset.* += 4;
    return std.mem.readInt(u32, data[offset.*..][0..4], .little);
}

fn alignTo4(data: []const u8, offset: *usize) error{InvalidMenuResource}!void {
    const aligned = std.mem.alignForward(usize, offset.*, 4);
    if (aligned > data.len) return error.InvalidMenuResource;
    offset.* = aligned;
}

// Tests

const testing = std.testing;

fn u16le(value: u16) [2]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u16, value));
}

/// Append one MENUITEMTEMPLATE entry: flags [+ id] + UTF-16LE name + NUL.
fn appendItem(items: *std.ArrayList(u8), allocator: std.mem.Allocator, flags: u16, id: ?u16, name: []const u16) !void {
    try items.appendSlice(allocator, &u16le(flags));
    if (id) |v| try items.appendSlice(allocator, &u16le(v));
    for (name) |c| try items.appendSlice(allocator, &u16le(c));
    try items.appendSlice(allocator, &u16le(0));
}

test "parseMenuResource: flat menu renders items in order" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    // MENUITEMTEMPLATEHEADER: version 0, cbHeader 0
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    try appendItem(&data, testing.allocator, MF_END, 0x1001, &.{ 'E', 'x', 'i', 't' });

    const json = try parseMenuResource(testing.allocator, data.items);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[{\"id\":4097,\"name\":\"Exit\",\"flags\":128}]}",
        json,
    );
}

test "parseMenuResource: items start after the declared header bytes" {
    const json = try parseMenuResource(testing.allocator, &.{ 0, 0, 2, 0, 0xEE, 0xEE, 0x80, 0, 5, 0, 'A', 0, 0, 0 });
    defer testing.allocator.free(json);
    try testing.expectEqualStrings("{\"type\":\"menu\",\"menu\":[{\"id\":5,\"name\":\"A\",\"flags\":128}]}", json);
}

test "parseMenuResource: popup submenu nests children" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    // "&File" popup containing Open then Exit; root list ends after the
    // following Help item carries MF_END.
    try appendItem(&data, testing.allocator, MF_POPUP, null, &.{ '&', 'F', 'i', 'l', 'e' });
    try appendItem(&data, testing.allocator, 0, 1, &.{ 'O', 'p', 'e', 'n' });
    try appendItem(&data, testing.allocator, MF_END, 2, &.{ 'E', 'x', 'i', 't' });
    try appendItem(&data, testing.allocator, MF_END, 3, &.{ 'H', 'e', 'l', 'p' });

    const json = try parseMenuResource(testing.allocator, data.items);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[" ++
            "{\"id\":0,\"name\":\"&File\",\"flags\":16,\"popup\":[" ++
            "{\"id\":1,\"name\":\"Open\",\"flags\":0}," ++
            "{\"id\":2,\"name\":\"Exit\",\"flags\":128}]}," ++
            "{\"id\":3,\"name\":\"Help\",\"flags\":128}" ++
            "]}",
        json,
    );
}

test "parseMenuResource: tabs and JSON metacharacters escape" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    const name = [_]u16{ 'O', '\t', '"', 'q', '\\', 0 };
    try appendItem(&data, testing.allocator, MF_END, 7, &name);

    const json = try parseMenuResource(testing.allocator, data.items);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[{\"id\":7,\"name\":\"O\\u0009\\\"q\\\\\",\"flags\":128}]}",
        json,
    );
}

test "parseMenuResource: UTF-16 astral text survives as UTF-8" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    try appendItem(&data, testing.allocator, MF_END, 9, &.{ 0xE9, 0xD801, 0xDC00, 'e', 0x301 });

    const json = try parseMenuResource(testing.allocator, data.items);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[{\"id\":9,\"name\":\"\u{00e9}\u{10400}e\u{301}\",\"flags\":128}]}",
        json,
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("\u{00e9}\u{10400}e\u{301}", parsed.value.object.get("menu").?.array.items[0].object.get("name").?.string);
}

test "parseMenuResource: malformed UTF-16 is rejected without leaking popup names" {
    const cases = .{
        .{ &[_]u16{0xD801}, error.DanglingSurrogateHalf },
        .{ &[_]u16{ 0xD801, 'a' }, error.ExpectedSecondSurrogateHalf },
        .{ &[_]u16{0xDC00}, error.UnexpectedSecondSurrogateHalf },
    };
    inline for (cases) |case| {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(testing.allocator);
        try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
        try appendItem(&data, testing.allocator, MF_POPUP | MF_END, null, &.{0xE9});
        try appendItem(&data, testing.allocator, 0, 1, &.{'a'});
        try appendItem(&data, testing.allocator, MF_END, 2, case[0]);
        try testing.expectError(case[1], parseMenuResource(testing.allocator, data.items));
    }
}

fn checkMenuAllocationFailures(allocator: std.mem.Allocator) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    try data.appendSlice(allocator, &.{ 0, 0, 0, 0 });
    try appendItem(&data, allocator, MF_POPUP | MF_END, null, &.{ 0xE9, '\t' });
    try appendItem(&data, allocator, MF_END, 1, &.{ 0xD801, 0xDC00 });
    const json = parseMenuResource(allocator, data.items) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer allocator.free(json);
}

test "parseMenuResource: Unicode menus release every allocation on failure" {
    try testing.checkAllAllocationFailures(testing.allocator, checkMenuAllocationFailures, .{});
}

test "parseMenuResource: truncated input is rejected" {
    // Shorter than the 4-byte template header.
    try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, &.{ 0, 0 }));
    // The items of a MENUEX (version 1) are longer, and there is no version 2.
    try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, &.{ 1, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80, 0, 1, 0, 0, 0 }));
    try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, &.{ 2, 0, 0, 0, 0x80, 0, 1, 0, 0, 0 }));
    // The declared header offset runs past the resource.
    try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, &.{ 0, 0, 9, 0, 0x80, 0, 1, 0, 0, 0 }));
    // Header present but first item's flags are cut off.
    try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, &.{ 0, 0, 0, 0, 0x80 }));
    for ([_][]const u8{ &.{}, &.{0xE9}, &.{ 0xE9, 0 }, &.{ 0xE9, 0, 0 } }) |name| {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(testing.allocator);
        try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0, 0x80, 0, 1, 0 });
        try data.appendSlice(testing.allocator, name);
        try testing.expectError(error.InvalidMenuResource, parseMenuResource(testing.allocator, data.items));
    }
}

/// A MENUEX with a popup of a default, a separator and a checked radio item, then "Help".
const extended_menu = [_]u8{ 1, 0, 4, 0, 0, 0, 0, 0 } ++ // header, dwHelpId
    [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 'F', 0, 0, 0, 0, 0 } ++ [_]u8{ 0, 0, 0, 0 } ++ // popup, padding, dwHelpId
    [_]u8{ 0, 0, 0, 0, 0, 0x10, 0, 0, 1, 0, 0, 0, 0, 0, 'O', 0, 0, 0, 0, 0 } ++
    [_]u8{ 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++
    [_]u8{ 0, 2, 0, 0, 8, 0, 0, 0, 2, 0, 0, 0, 0x80, 0, 'R', 0, 0, 0, 0, 0 } ++
    [_]u8{ 0, 0, 0, 0, 3, 0, 0, 0, 3, 0, 0, 0, 0x80, 0, 'H', 0, 0, 0 };

test "parseMenuResource: MENUEX items carry their type and state" {
    const json = try parseMenuResource(testing.allocator, &extended_menu);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[" ++
            "{\"id\":0,\"name\":\"F\",\"flags\":16,\"popup\":[" ++
            "{\"id\":1,\"name\":\"O\",\"flags\":4096}," ++
            "{\"id\":0,\"name\":\"\",\"flags\":2048}," ++
            "{\"id\":2,\"name\":\"R\",\"flags\":648}]}," ++
            "{\"id\":3,\"name\":\"H\",\"flags\":131}" ++
            "]}",
        json,
    );
    for (0..extended_menu.len) |length| {
        if (parseMenuResource(testing.allocator, extended_menu[0..length])) |shorter| testing.allocator.free(shorter) else |_| {}
    }
}

test "parseMenuResource: popup nesting past max_popup_depth is rejected" {
    // A crafted resource nests one popup every four bytes (MF_POPUP, an
    // empty name). Without a bound this recurses until the stack overflows.
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    const levels = max_popup_depth + 8;
    for (0..levels) |_| {
        try data.appendSlice(testing.allocator, &u16le(MF_POPUP) ++ &u16le(0));
    }
    try testing.expectError(error.MenuNestingTooDeep, parseMenuResource(testing.allocator, data.items));
}

test "parseMenuResource: control characters are escaped as \\uXXXX" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try data.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 });
    // Name containing raw ESC (0x1B) and BEL (0x07) from a crafted resource.
    try appendItem(&data, testing.allocator, MF_END, 5, &.{ 'A', 0x1B, 'B', 0x07 });

    const json = try parseMenuResource(testing.allocator, data.items);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        "{\"type\":\"menu\",\"menu\":[{\"id\":5,\"name\":\"A\\u001bB\\u0007\",\"flags\":128}]}",
        json,
    );
    // The output must remain valid JSON.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
}
