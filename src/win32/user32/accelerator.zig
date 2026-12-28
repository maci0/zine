//! Accelerator tables: the keys that stand for the commands of a menu.

const std = @import("std");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const user32 = @import("state.zig");
const menu = @import("menu.zig");
const message = @import("message.zig");
const resource = @import("resource.zig");
const kernel32_error = @import("../kernel32/error.zig");

/// An entry of an RT_ACCELERATOR resource.
const Entry = extern struct {
    flags: u16 align(1),
    /// A virtual key with `virtual_key`, else a character.
    key: u16 align(1),
    command: u16 align(1),
    padding: u16 align(1),

    const virtual_key = 0x01;
    const shift = 0x04;
    const control = 0x08;
    const alt = 0x10;
    const last = 0x80;
};

const first_handle = 0xACCE_0001;
/// The tables that were loaded, in the images they are in. A handle is `first_handle`
/// and the place here.
var tables: [32][]align(1) const Entry = undefined;
var table_count: usize = 0;
var mutex: runtime.Mutex = .{};

/// The entries of a resource, up to the one marked as the last.
fn parse(data: []const u8) []align(1) const Entry {
    const all = std.mem.bytesAsSlice(Entry, data[0 .. data.len - data.len % @sizeOf(Entry)]);
    for (all, 1..) |entry, count| if (entry.flags & Entry.last != 0) return all[0..count];
    return all;
}

fn load(comptime api: []const u8, hInstance: usize, name: usize, wide: bool) usize {
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "(name={x})\n", .{name});
    const RT_ACCELERATOR = 9;
    const table = parse(resource.find(RT_ACCELERATOR, hInstance, name, wide) orelse {
        kernel32_error.SetLastError(1814); // ERROR_RESOURCE_NAME_NOT_FOUND
        return 0;
    });
    mutex.lock();
    defer mutex.unlock();
    for (tables[0..table_count], 0..) |known, i| if (known.ptr == table.ptr) return first_handle + i;
    if (table_count == tables.len) {
        kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0;
    }
    tables[table_count] = table;
    table_count += 1;
    return first_handle + table_count - 1;
}

pub fn LoadAcceleratorsA(hInstance: usize, lpTableName: usize) callconv(w32cc.WINAPI) usize {
    return load("LoadAcceleratorsA", hInstance, lpTableName, false);
}

pub fn LoadAcceleratorsW(hInstance: usize, lpTableName: usize) callconv(w32cc.WINAPI) usize {
    return load("LoadAcceleratorsW", hInstance, lpTableName, true);
}

fn commandOf(table: []align(1) const Entry, msg: *const user32.MSG, held: message.Modifiers) ?u16 {
    const by_key = switch (msg.message) {
        w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN => true,
        w32.WM_CHAR, w32.WM_SYSCHAR => false,
        else => return null,
    };
    for (table) |entry| {
        if (entry.key != msg.wParam or (entry.flags & Entry.virtual_key != 0) != by_key) continue;
        const alt = entry.flags & Entry.alt != 0;
        // A character has Shift and Control in it.
        if (!by_key and alt == (msg.message == w32.WM_SYSCHAR)) return entry.command;
        if (by_key and alt == held.alt and (entry.flags & Entry.shift != 0) == held.shift and (entry.flags & Entry.control != 0) == held.control) return entry.command;
    }
    return null;
}

/// Sends the command of a key to the window. A command that is disabled in the menu
/// takes the key and does nothing.
pub fn TranslateAccelerator(hWnd: usize, hAccTable: usize, lpMsg: ?*user32.MSG) callconv(w32cc.WINAPI) i32 {
    const msg = lpMsg orelse return 0;
    if (msg.message < w32.WM_KEYDOWN or msg.message > w32.WM_SYSCHAR) return 0;
    const table = table: {
        mutex.lock();
        defer mutex.unlock();
        const place = hAccTable -% first_handle;
        break :table if (place < table_count) tables[place] else return 0;
    };
    const command = commandOf(table, msg, message.heldModifiers()) orelse return 0;
    if (trace.enable_tracing) trace.print("USER32: TranslateAccelerator -> command {d}\n", .{command});
    if (isEnabled(hWnd, command)) _ = message.SendMessageA(hWnd, w32.WM_COMMAND, 1 << 16 | @as(usize, command), 0);
    return 1;
}

/// Has the program set the state of its menu, as before the menu opens.
fn isEnabled(hWnd: usize, command: u32) bool {
    const bar = menu.GetMenu(hWnd);
    if (bar == 0) return true;
    const unknown = std.math.maxInt(u32);
    if (menu.GetMenuState(bar, command, 0) == unknown) return true;
    _ = message.SendMessageA(hWnd, menu.WM_INITMENU, bar, 0);
    var position: i32 = 0;
    while (position < menu.GetMenuItemCount(bar)) : (position += 1) {
        const popup = menu.GetSubMenu(bar, position);
        if (popup == 0 or menu.GetMenuState(popup, command, 0) == unknown) continue;
        _ = message.SendMessageA(hWnd, menu.WM_INITMENUPOPUP, popup, position);
        break;
    }
    const MF_GRAYED = 1;
    const MF_DISABLED = 2;
    return menu.GetMenuState(bar, command, 0) & (MF_GRAYED | MF_DISABLED) == 0;
}

const testing = std.testing;

test "a table ends at its last entry or with the data" {
    const data = [_]u8{ 9, 0, 'F', 0, 1, 0, 0, 0, 0x81, 0, 0x72, 0, 2, 0, 0, 0, 1, 0, 0x73, 0, 3, 0, 0, 0, 7 };
    try testing.expectEqual(@as(usize, 2), parse(&data).len);
    try testing.expectEqual(@as(usize, 1), parse(data[0..15]).len);
    try testing.expectEqual(@as(usize, 0), parse(data[0..7]).len);
}

test "keys match with their modifiers, characters with Alt" {
    const table = [_]Entry{
        .{ .flags = Entry.virtual_key | Entry.control, .key = 'F', .command = 1, .padding = 0 },
        .{ .flags = Entry.virtual_key | Entry.control | Entry.shift, .key = 'F', .command = 2, .padding = 0 },
        .{ .flags = 0, .key = '?', .command = 3, .padding = 0 },
        .{ .flags = Entry.alt, .key = 'x', .command = 4, .padding = 0 },
    };
    const cases = [_]struct { u32, usize, message.Modifiers, ?u16 }{
        .{ w32.WM_KEYDOWN, 'F', .{ .control = true }, 1 },
        .{ w32.WM_KEYDOWN, 'F', .{ .control = true, .shift = true }, 2 },
        .{ w32.WM_KEYDOWN, 'F', .{}, null },
        .{ w32.WM_KEYDOWN, '?', .{}, null },
        .{ w32.WM_CHAR, '?', .{ .shift = true }, 3 },
        .{ w32.WM_CHAR, 'x', .{}, null },
        .{ w32.WM_SYSCHAR, 'x', .{ .alt = true }, 4 },
        .{ w32.WM_KEYUP, 'F', .{ .control = true }, null },
    };
    for (cases) |case| {
        const msg = user32.makeMsg(0x123, case[0], case[1], 0);
        try testing.expectEqual(case[3], commandOf(&table, &msg, case[2]));
    }
}
