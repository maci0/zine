//! SHBrowseForFolder and the item ID lists of folders.

const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const user32 = @import("../user32/state.zig");
const mem = @import("../kernel32/mem.zig");
const shared = @import("../shared.zig");
const dialogs = @import("../comdlg32/dialogs.zig");
const icons = @import("icons.zig");

const max_path = 1024;
/// A list of zine holds one item: this word and a path in UTF-8 with a NUL, or a CSIDL_*.
const path_mark: u16 = 0xFFFE;
const CSIDL_DRIVES: u16 = 0x11;

/// A new list in guest memory, for the guest to free. Null when that is full.
fn makeList(path: []const u8) ?usize {
    const text = if (path.len > 0) path.len + 1 else 0;
    const item = 4 + std.mem.alignForward(usize, text, 2);
    const memory: [*]u8 = @ptrCast(mem.raw_alloc(item + 2) orelse return null);
    @memset(memory[0 .. item + 2], 0);
    std.mem.writeInt(u16, memory[0..2], @intCast(item), .little);
    std.mem.writeInt(u16, memory[2..4], if (path.len > 0) path_mark else CSIDL_DRIVES, .little);
    @memcpy(memory[4..][0..path.len], path);
    return shared.hostToGuest(@intFromPtr(memory));
}

/// The path of a folder by its list; "" for My Computer and for a list of another kind.
fn pathOf(pidl: usize, buf: *[max_path]u8) []const u8 {
    const list: [*]align(1) const u16 = @ptrFromInt(trace.addr(pidl));
    if (list[0] < 4) return "";
    if (list[1] != path_mark) return switch (list[1]) {
        0x00 => "C:\\Desktop", // CSIDL_DESKTOP
        0x05 => "C:\\My Documents", // CSIDL_PERSONAL
        CSIDL_DRIVES => "",
        0x14 => "C:\\WINDOWS\\Fonts", // CSIDL_FONTS
        0x1A => "C:\\Users\\User\\AppData\\Roaming", // CSIDL_APPDATA
        0x24 => "C:\\WINDOWS", // CSIDL_WINDOWS
        0x25 => "C:\\WINDOWS\\SYSTEM32", // CSIDL_SYSTEM
        0x26 => "C:\\Program Files", // CSIDL_PROGRAM_FILES
        else => "C:\\",
    };
    const text = std.mem.sliceAsBytes(list[0 .. list[0] / 2])[4..];
    const len = @min(std.mem.findScalar(u8, text, 0) orelse text.len, buf.len);
    @memcpy(buf[0..len], text[0..len]);
    return buf[0..len];
}

/// The icon and the name of a folder the shell knows by a CSIDL_*. Null for a list with a
/// path, which goes to `buf`.
pub fn specialOf(pidl: usize, buf: *[max_path]u8, path: *[]const u8) ?icons.Kind {
    const list: [*]align(1) const u16 = @ptrFromInt(trace.addr(pidl));
    if (list[0] >= 4 and list[1] != path_mark) switch (list[1]) {
        0x00 => return .{ .icon = .desktop, .name = "Desktop" },
        0x03 => return .{ .icon = .settings, .name = "Control Panel" },
        0x04 => return .{ .icon = .printers, .name = "Printers" },
        0x05 => return .{ .icon = .documents, .name = "My Documents" },
        0x06 => return .{ .icon = .add_favorite, .name = "Favorites" },
        0x0A => return .{ .icon = .trash, .name = "Recycle Bin" },
        CSIDL_DRIVES => return .{ .icon = .computer, .name = "My Computer" },
        0x12, 0x13 => return .{ .icon = .network, .name = "My Network Places" },
        0x14 => return .{ .icon = .fonts, .name = "Fonts" },
        else => {},
    };
    path.* = pathOf(pidl, buf);
    return null;
}

/// Fully implemented for the lists of SHBrowseForFolder and SHGetSpecialFolderLocation.
pub fn SHGetPathFromIDListA(pidl: usize, pszPath: usize) callconv(w32cc.WINAPI) i32 {
    return pathFromList(pidl, pszPath, false);
}

/// Fully implemented, see SHGetPathFromIDListA.
pub fn SHGetPathFromIDListW(pidl: usize, pszPath: usize) callconv(w32cc.WINAPI) i32 {
    return pathFromList(pidl, pszPath, true);
}

fn pathFromList(pidl: usize, out: usize, wide: bool) i32 {
    if (pidl == 0 or out == 0) return 0;
    var buf: [max_path]u8 = undefined;
    const path = pathOf(pidl, &buf);
    if (trace.enable_tracing) trace.print("SHELL32: SHGetPathFromIDList({x}) -> '{s}'\n", .{ pidl, path });
    copyText(path, out, wide);
    return @intFromBool(path.len > 0);
}

/// To a buffer of MAX_PATH characters.
fn copyText(text: []const u8, out: usize, wide: bool) void {
    _ = if (wide) user32.copyWideToGuest(text, out, 260) else user32.copyAnsiToGuest(text, out, 260);
}

/// The guest's BROWSEINFO, alike for ANSI and UTF-16.
const BrowseInfo = extern struct {
    hwndOwner: u32,
    pidlRoot: u32,
    pszDisplayName: u32,
    lpszTitle: u32,
    ulFlags: u32,
    lpfn: u32,
    lParam: u32,
    iImage: i32,
};

/// The dialog's window for the guest's callback, which can select a folder with it.
pub const dialog_hwnd: usize = 0xB0FD;
const Selection = struct { buf: [max_path]u8 = undefined, path: []const u8 = "" };
var selection: ?*Selection = null;

/// What the callback sends to `dialog_hwnd`.
pub fn dialogMessage(msg: u32, wParam: usize, lParam: isize) isize {
    const BFFM_SETSELECTIONA, const BFFM_SETSELECTIONW = .{ 0x0466, 0x0467 };
    if (msg != BFFM_SETSELECTIONA and msg != BFFM_SETSELECTIONW) return 0;
    const to = selection orelse return 0;
    const from: usize = @as(u32, @truncate(@as(usize, @bitCast(lParam))));
    if (from == 0) return 0;
    to.path = if (wParam == 0) pathOf(from, &to.buf) else user32.guestText(from, msg == BFFM_SETSELECTIONW, &to.buf);
    return 0;
}

/// Partially implemented: a dialog of the FLTK UI, without the edit box and the new folder
/// button some flags ask for. The callback hears BFFM_INITIALIZED only. 0, as for Cancel,
/// in the other UIs.
pub fn SHBrowseForFolderA(lpbi: usize) callconv(w32cc.WINAPI) usize {
    return browse(lpbi, false);
}

/// Partially implemented, see SHBrowseForFolderA.
pub fn SHBrowseForFolderW(lpbi: usize) callconv(w32cc.WINAPI) usize {
    return browse(lpbi, true);
}

fn browse(lpbi: usize, wide: bool) usize {
    if (lpbi == 0) return 0;
    const info: *align(1) BrowseInfo = @ptrFromInt(trace.addr(lpbi));
    var title_buf: [1024]u8 = undefined;
    var root_buf: [max_path]u8 = undefined;
    const title = if (info.lpszTitle != 0) user32.guestText(info.lpszTitle, wide, &title_buf) else "";
    var root = if (info.pidlRoot != 0) pathOf(info.pidlRoot, &root_buf) else "C:\\Desktop";
    if (root.len == 0) root = "\\"; // My Computer
    if (std.mem.eql(u8, root, "C:\\Desktop")) root = "";

    var first: Selection = .{};
    if (info.lpfn != 0) {
        selection = &first;
        defer selection = null;
        const BFFM_INITIALIZED = 1;
        _ = @import("../com.zig").callGuest(info.lpfn, .{ dialog_hwnd, BFFM_INITIALIZED, 0, info.lParam });
    }
    // "C:\Folder\" and "C:\Folder" are one, "C:\" stays.
    if (first.path.len > 3) first.path = std.mem.trimEnd(u8, first.path, "\\/");

    var texts: [2 * max_path + 1024 + 2]u8 = undefined;
    const joined = std.mem.print(&texts, "{s}\x00{s}\x00{s}", .{ title, root, first.path }) catch return 0;
    var chosen_buf: [max_path]u8 = undefined;
    const BIF_RETURNONLYFSDIRS = 1;
    const chosen = dialogs.browseForFolder(joined, info.ulFlags & BIF_RETURNONLYFSDIRS != 0, &chosen_buf) orelse return 0;
    if (info.pszDisplayName != 0) copyText(displayName(chosen), info.pszDisplayName, wide);
    info.iImage = 0;
    return makeList(chosen) orelse 0;
}

fn displayName(path: []const u8) []const u8 {
    if (path.len == 0) return "My Computer";
    const name = path[if (std.mem.findScalarLast(u8, path, '\\')) |at| at + 1 else 0..];
    return if (name.len > 0) name else path;
}

const testing = std.testing;

test "a chosen folder comes back from its item ID list, in either character set" {
    const list = makeList("C:\\Caf\u{e9}").?;
    defer mem.raw_free(@ptrFromInt(trace.addr(list)));
    var ansi: [260]u8 = undefined;
    var wide: [260]u16 = undefined;
    try testing.expectEqual(1, SHGetPathFromIDListA(list, @intFromPtr(&ansi)));
    try testing.expectEqualStrings("C:\\Caf\xe9", std.mem.sliceTo(&ansi, 0));
    try testing.expectEqual(1, SHGetPathFromIDListW(list, @intFromPtr(&wide)));
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("C:\\Caf\u{e9}"), std.mem.sliceTo(&wide, 0));

    const computer = makeList("").?;
    defer mem.raw_free(@ptrFromInt(trace.addr(computer)));
    try testing.expectEqual(0, SHGetPathFromIDListA(computer, @intFromPtr(&ansi)));
    try testing.expectEqual(0, ansi[0]);

    const special = [4]u16{ 6, 0x24, 0, 0 };
    try testing.expectEqual(1, SHGetPathFromIDListA(@intFromPtr(&special), @intFromPtr(&ansi)));
    try testing.expectEqualStrings("C:\\WINDOWS", std.mem.sliceTo(&ansi, 0));
}

test "the callback of the dialog chooses the first folder by path or by list" {
    var first: Selection = .{};
    selection = &first;
    defer selection = null;
    const path = "C:\\Program Files";
    _ = dialogMessage(0x0466, 1, @bitCast(@intFromPtr(path.ptr)));
    try testing.expectEqualStrings(path, first.path);
    const list = [4]u16{ 6, 0x05, 0, 0 };
    _ = dialogMessage(0x0467, 0, @bitCast(@intFromPtr(&list)));
    try testing.expectEqualStrings("C:\\My Documents", first.path);
    _ = dialogMessage(0x0465, 1, 1); // BFFM_ENABLEOK
    try testing.expectEqualStrings("C:\\My Documents", first.path);
}

test "the display name of a folder is its last part" {
    try testing.expectEqualStrings("System", displayName("C:\\WINDOWS\\System"));
    try testing.expectEqualStrings("C:\\", displayName("C:\\"));
    try testing.expectEqualStrings("My Computer", displayName(""));
}
