//! The clipboard: its formats, its owner, its viewers, and the text it shares with the
//! host. Partially implemented: of the conversions Windows does only those of text are
//! there, and a text of the host is seen only soon after input of the user
//! (`renderer.userActed`).
const std = @import("std");
const user32 = @import("state.zig");
const class = @import("class.zig");
const message = @import("message.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const mem = @import("../kernel32/mem.zig");
const gdi_object = @import("../gdi32/object.zig");
const SetLastError = @import("../kernel32/error.zig").SetLastError;
const testing = std.testing;

const CF_TEXT = 1;
const CF_BITMAP = 2;
const CF_OEMTEXT = 7;
const CF_PALETTE = 9;
const CF_UNICODETEXT = 13;
const CF_LOCALE = 16;
const CF_PRIVATEFIRST = 0x0200;
const CF_GDIOBJFIRST = 0x0300;
const CF_GDIOBJLAST = 0x03FF;

const WM_RENDERFORMAT = 0x0305;
const WM_RENDERALLFORMATS = 0x0306;
const WM_DESTROYCLIPBOARD = 0x0307;
const WM_DRAWCLIPBOARD = 0x0308;
const WM_CHANGECBCHAIN = 0x030D;

/// Handle 0: the owner is asked for it when somebody wants it. `made` is one that
/// Windows adds to those of the program.
const Entry = struct { format: u32, handle: usize, made: bool = false };

const State = struct {
    /// The window that has it open.
    open: ?usize = null,
    owner: usize = 0,
    viewer: usize = 0,
    entries: [64]Entry = undefined,
    count: usize = 0,
    changed: bool = false,
    sequence: u32 = 0,

    fn list(self: *State) []Entry {
        return self.entries[0..self.count];
    }
    fn find(self: *State, format: u32) ?*Entry {
        for (self.list()) |*entry| if (entry.format == format) return entry;
        return null;
    }
    fn put(self: *State, entry: Entry) bool {
        if (self.find(entry.format)) |old| {
            if (old.handle != entry.handle) release(old.*);
            old.* = entry;
            return true;
        }
        if (self.count == self.entries.len) return false;
        self.entries[self.count] = entry;
        self.count += 1;
        return true;
    }
    fn hasText(self: *State) bool {
        return self.find(CF_UNICODETEXT) != null or self.find(CF_TEXT) != null or self.find(CF_OEMTEXT) != null;
    }
    fn empty(self: *State) void {
        for (self.list()) |entry| release(entry);
        self.count = 0;
        self.changed = true;
        self.sequence +%= 1;
    }
};
var state: State = .{};
/// Not held while a window is sent a message.
var mutex: runtime.Mutex = .{};

/// The clipboard owns what it holds.
fn release(entry: Entry) void {
    if (entry.handle == 0) return;
    switch (entry.format) {
        CF_BITMAP, CF_PALETTE, CF_GDIOBJFIRST...CF_GDIOBJLAST => _ = gdi_object.stub_DeleteObject(entry.handle),
        CF_PRIVATEFIRST...CF_GDIOBJFIRST - 1 => {},
        else => _ = mem.GlobalFree(entry.handle),
    }
}

fn isText(format: u32) bool {
    return format == CF_TEXT or format == CF_OEMTEXT or format == CF_UNICODETEXT;
}

fn fail(code: u32) i32 {
    SetLastError(code);
    return 0;
}

const ERROR_ACCESS_DENIED = 5;
const ERROR_CLIPBOARD_NOT_OPEN = 1418;

/// Fully implemented
pub fn OpenClipboard(hWndNewOwner: usize) callconv(w32cc.WINAPI) i32 {
    mutex.lock();
    defer mutex.unlock();
    if (state.open) |by| if (by != hWndNewOwner) return fail(ERROR_ACCESS_DENIED);
    state.open = hWndNewOwner;
    return 1;
}

/// Fully implemented
pub fn CloseClipboard() callconv(w32cc.WINAPI) i32 {
    const viewer = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (state.open == null) return fail(ERROR_CLIPBOARD_NOT_OPEN);
        state.open = null;
        defer state.changed = false;
        break :blk if (state.changed) state.viewer else 0;
    };
    if (viewer != 0) _ = message.SendMessageA(viewer, WM_DRAWCLIPBOARD, 0, 0);
    return 1;
}

/// Fully implemented
pub fn EmptyClipboard() callconv(w32cc.WINAPI) i32 {
    const owner = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (state.open == null) return fail(ERROR_CLIPBOARD_NOT_OPEN);
        break :blk state.owner;
    };
    if (owner != 0) _ = message.SendMessageA(owner, WM_DESTROYCLIPBOARD, 0, 0);
    mutex.lock();
    defer mutex.unlock();
    state.empty();
    state.owner = state.open orelse 0;
    return 1;
}

/// Partially implemented: also without OpenClipboard, as the owner that is asked for a
/// format does.
pub fn SetClipboardData(uFormat: u32, hMem: usize) callconv(w32cc.WINAPI) usize {
    const kept = blk: {
        mutex.lock();
        defer mutex.unlock();
        const kept = state.put(.{ .format = uFormat, .handle = hMem });
        // What was made of another text.
        var i = state.count;
        while (isText(uFormat) and i > 0) {
            i -= 1;
            if (!state.entries[i].made) continue;
            release(state.entries[i]);
            state.count -= 1;
            state.entries[i] = state.entries[state.count];
        }
        state.changed = true;
        state.sequence +%= 1;
        break :blk kept;
    };
    if (!kept) return @intCast(fail(8)); // ERROR_NOT_ENOUGH_MEMORY
    if ((uFormat == CF_TEXT or uFormat == CF_UNICODETEXT) and hMem > 0xFFFF) {
        const text = user32.dupGuestText(runtime.gpa(), hMem, uFormat == CF_UNICODETEXT) orelse return hMem;
        defer runtime.gpa().free(text);
        renderer.setClipboard(text);
        // The clipboard may hold text that must not leave the machine (a copied
        // password, an address, a token), so the trace records the size of the
        // transfer, never its content.
        if (trace.enable_tracing) trace.print("USER32: SetClipboardData(text, {d} bytes)\n", .{text.len});
    }
    return hMem;
}

/// What WM_COPY and WM_CUT do. For the thread of the guest.
pub fn setText(text: []const u8) void {
    renderer.setClipboard(text);
    const viewer = blk: {
        mutex.lock();
        defer mutex.unlock();
        state.empty();
        state.owner = 0;
        _ = state.put(.{ .format = CF_UNICODETEXT, .handle = allocText(text, CF_UNICODETEXT) });
        if (state.open != null) break :blk 0; // CloseClipboard tells it
        state.changed = false;
        break :blk state.viewer;
    };
    if (viewer != 0) _ = message.SendMessageA(viewer, WM_DRAWCLIPBOARD, 0, 0);
}

/// A memory object with `text` in a CF_* text format, 0 for none.
fn allocText(text: []const u8, format: u32) usize {
    const units = text.len + 1; // no character has more units than bytes
    const wide = format == CF_UNICODETEXT;
    const handle = mem.GlobalAlloc(0, if (wide) units * 2 else units);
    if (handle == 0) return 0;
    const most = std.math.lossyCast(i32, units);
    _ = if (wide) user32.copyWideToGuest(text, handle, most) else user32.copyAnsiToGuest(text, handle, most);
    return handle;
}

/// The handle of an entry, for which its owner is asked if it has none yet.
fn rendered(format: u32) usize {
    const owner = blk: {
        mutex.lock();
        defer mutex.unlock();
        const entry = state.find(format) orelse return 0;
        if (entry.handle != 0 or state.owner == 0) return entry.handle;
        break :blk state.owner;
    };
    _ = message.SendMessageA(owner, WM_RENDERFORMAT, format, 0);
    mutex.lock();
    defer mutex.unlock();
    return if (state.find(format)) |entry| entry.handle else 0;
}

/// The text on the clipboard, null for none. Freed by the caller.
pub fn copyText() ?[]u8 {
    takeHostText();
    return ownText();
}

/// Takes in a text that another program copied since.
fn takeHostText() void {
    const text = renderer.readClipboard(runtime.gpa()) orelse return;
    defer runtime.gpa().free(text);
    const own = ownText();
    defer if (own) |copy| runtime.gpa().free(copy);
    if (own != null and std.mem.eql(u8, own.?, text)) return;
    mutex.lock();
    defer mutex.unlock();
    state.empty();
    state.changed = false;
    state.owner = 0;
    _ = state.put(.{ .format = CF_UNICODETEXT, .handle = allocText(text, CF_UNICODETEXT) });
}

fn ownText() ?[]u8 {
    for ([_]u32{ CF_UNICODETEXT, CF_TEXT, CF_OEMTEXT }) |format| {
        const handle = rendered(format);
        if (handle > 0xFFFF) return user32.dupGuestText(runtime.gpa(), handle, format == CF_UNICODETEXT);
    }
    return null;
}

/// Partially implemented: see the conversions above.
pub fn GetClipboardData(uFormat: u32) callconv(w32cc.WINAPI) usize {
    {
        mutex.lock();
        defer mutex.unlock();
        if (state.open == null) return @intCast(fail(ERROR_CLIPBOARD_NOT_OPEN));
    }
    if (isText(uFormat)) takeHostText();
    const ready = rendered(uFormat);
    if (ready != 0) return ready;
    if (uFormat == CF_LOCALE) {
        mutex.lock();
        defer mutex.unlock();
        if (!state.hasText()) return 0;
        const handle = mem.GlobalAlloc(0, 4);
        if (handle == 0) return 0;
        @as(*align(1) u32, @ptrFromInt(trace.addr(handle))).* = 0x0409; // US English
        _ = state.put(.{ .format = CF_LOCALE, .handle = handle, .made = true });
        return handle;
    }
    if (!isText(uFormat)) return 0;
    const text = ownText() orelse return 0;
    defer runtime.gpa().free(text);
    const handle = allocText(text, uFormat);
    mutex.lock();
    defer mutex.unlock();
    if (handle != 0) _ = state.put(.{ .format = uFormat, .handle = handle, .made = true });
    return handle;
}

/// The formats there are, those of the program first, then those Windows makes of a text.
fn formats(out: *[68]u32) []const u32 {
    mutex.lock();
    defer mutex.unlock();
    var count: usize = 0;
    for (state.list()) |entry| {
        if (entry.made) continue;
        out[count] = entry.format;
        count += 1;
    }
    if (!state.hasText() and !renderer.clipboard_has_text.load(.acquire)) return out[0..count];
    for ([_]u32{ CF_UNICODETEXT, CF_LOCALE, CF_TEXT, CF_OEMTEXT }) |format| {
        if (std.mem.findScalar(u32, out[0..count], format) != null) continue;
        out[count] = format;
        count += 1;
    }
    return out[0..count];
}

/// Fully implemented
pub fn IsClipboardFormatAvailable(format: u32) callconv(w32cc.WINAPI) i32 {
    var buf: [68]u32 = undefined;
    return @intFromBool(std.mem.findScalar(u32, formats(&buf), format) != null);
}

/// Fully implemented
pub fn CountClipboardFormats() callconv(w32cc.WINAPI) i32 {
    var buf: [68]u32 = undefined;
    return @intCast(formats(&buf).len);
}

/// Fully implemented
pub fn EnumClipboardFormats(format: u32) callconv(w32cc.WINAPI) u32 {
    var buf: [68]u32 = undefined;
    const list = formats(&buf);
    const at = if (format == 0) 0 else 1 + (std.mem.findScalar(u32, list, format) orelse return 0);
    SetLastError(0);
    return if (at < list.len) list[at] else 0;
}

/// The first of a program's formats that is there: 0 without a clipboard, -1 for none.
/// Fully implemented
pub fn GetPriorityClipboardFormat(list: usize, count: i32) callconv(w32cc.WINAPI) i32 {
    var buf: [68]u32 = undefined;
    const there = formats(&buf);
    if (there.len == 0 or list == 0 or count <= 0) return 0;
    const wanted: [*]align(1) const u32 = @ptrFromInt(trace.addr(list));
    for (wanted[0..@intCast(count)]) |format| if (std.mem.findScalar(u32, there, format) != null) return @bitCast(format);
    return -1;
}

fn formatName(format: u32, buffer: usize, size: i32, wide: bool) i32 {
    var buf: [64]u8 = undefined;
    const name = class.registeredName(format, &buf);
    if (name.len == 0 or buffer == 0 or size <= 0) return fail(87); // ERROR_INVALID_PARAMETER
    return if (wide) user32.copyWideToGuest(name, buffer, size) else user32.copyAnsiToGuest(name, buffer, size);
}

/// Fully implemented: only registered formats have names.
pub fn GetClipboardFormatNameA(format: u32, lpszFormatName: usize, cchMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    return formatName(format, lpszFormatName, cchMaxCount, false);
}

/// Fully implemented
pub fn GetClipboardFormatNameW(format: u32, lpszFormatName: usize, cchMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    return formatName(format, lpszFormatName, cchMaxCount, true);
}

/// Fully implemented
pub fn GetClipboardOwner() callconv(w32cc.WINAPI) usize {
    mutex.lock();
    defer mutex.unlock();
    return state.owner;
}

/// Fully implemented
pub fn GetClipboardViewer() callconv(w32cc.WINAPI) usize {
    mutex.lock();
    defer mutex.unlock();
    return state.viewer;
}

/// Fully implemented
pub fn GetOpenClipboardWindow() callconv(w32cc.WINAPI) usize {
    mutex.lock();
    defer mutex.unlock();
    return state.open orelse 0;
}

/// Partially implemented: does not count what other programs copy.
pub fn GetClipboardSequenceNumber() callconv(w32cc.WINAPI) u32 {
    mutex.lock();
    defer mutex.unlock();
    return state.sequence;
}

/// Partially implemented: a viewer is not told of what other programs copy.
pub fn SetClipboardViewer(hWndNewViewer: usize) callconv(w32cc.WINAPI) usize {
    const before = blk: {
        mutex.lock();
        defer mutex.unlock();
        defer state.viewer = hWndNewViewer;
        break :blk state.viewer;
    };
    SetLastError(0);
    if (hWndNewViewer != 0) _ = message.SendMessageA(hWndNewViewer, WM_DRAWCLIPBOARD, 0, 0);
    return before;
}

/// Fully implemented
pub fn ChangeClipboardChain(hWndRemove: usize, hWndNewNext: usize) callconv(w32cc.WINAPI) i32 {
    const first = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (state.viewer == hWndRemove) {
            state.viewer = hWndNewNext;
            return 1;
        }
        break :blk state.viewer;
    };
    if (first == 0) return 0;
    return @truncate(message.SendMessageA(first, WM_CHANGECBCHAIN, hWndRemove, @bitCast(hWndNewNext)));
}

/// Before a window is destroyed: it still can give what it has promised.
pub fn leaving(hwnd: usize) void {
    const owes = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (state.viewer == hwnd) state.viewer = 0;
        if (state.open == hwnd) state.open = null;
        if (state.owner != hwnd) return;
        break :blk for (state.list()) |entry| {
            if (entry.handle == 0) break true;
        } else false;
    };
    if (owes) _ = message.SendMessageA(hwnd, WM_RENDERALLFORMATS, 0, 0);
    mutex.lock();
    defer mutex.unlock();
    state.owner = 0;
}

fn reset() void {
    mutex.lock();
    defer mutex.unlock();
    state.empty();
    state = .{};
}

test "the clipboard gives a text in every text format" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer reset();
    reset();
    try testing.expectEqual(0, SetClipboardViewer(0));
    try testing.expectEqual(0, GetClipboardData(CF_TEXT)); // not open
    try testing.expectEqual(1, OpenClipboard(0x10));
    try testing.expectEqual(0, OpenClipboard(0x20));
    try testing.expectEqual(1, EmptyClipboard());
    try testing.expectEqual(0x10, GetClipboardOwner());
    try testing.expectEqual(0, IsClipboardFormatAvailable(CF_UNICODETEXT));
    const handle = allocText("caf\u{e9}", CF_TEXT);
    try testing.expectEqual(handle, SetClipboardData(CF_TEXT, handle));
    try testing.expectEqual(1, IsClipboardFormatAvailable(CF_UNICODETEXT));
    const wide: [*:0]align(1) const u16 = @ptrFromInt(trace.addr(GetClipboardData(CF_UNICODETEXT)));
    for ([_]u16{ 'c', 'a', 'f', 0xE9, 0 }, wide[0..5]) |want, unit| try testing.expectEqual(want, unit);
    var seen: [5]u32 = @splat(0);
    var last: u32 = 0;
    for (&seen) |*format| {
        last = EnumClipboardFormats(last);
        format.* = last;
        if (last == 0) break;
    }
    try testing.expectEqualSlices(u32, &.{ CF_TEXT, CF_UNICODETEXT, CF_LOCALE, CF_OEMTEXT, 0 }, &seen);
    // Another text: nothing is left of the first.
    const other = allocText("b", CF_TEXT);
    _ = SetClipboardData(CF_TEXT, other);
    const again: [*:0]align(1) const u16 = @ptrFromInt(trace.addr(GetClipboardData(CF_UNICODETEXT)));
    for ([_]u16{ 'b', 0 }, again[0..2]) |want, unit| try testing.expectEqual(want, unit);
    try testing.expectEqual(1, CloseClipboard());
    try testing.expectEqual(0, CloseClipboard());
    try testing.expectEqual(4, CountClipboardFormats());
    leaving(0x10);
    try testing.expectEqual(0, GetClipboardOwner());
}
