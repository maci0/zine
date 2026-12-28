const std = @import("std");
const trace = @import("../../trace.zig");
const text_utils = @import("../../text_utils.zig");
const ansi = @import("../../ansi.zig");
const w32cc = @import("../../calling_convention.zig");

const browse = @import("browse.zig");
const icons = @import("icons.zig");
const icon = @import("../user32/icon.zig");
const process = @import("../kernel32/process.zig");
const files = @import("../kernel32/file.zig");
const user32 = @import("../user32/state.zig");

/// SHFILEINFO in ANSI or UTF-16.
fn ShFileInfo(comptime Unit: type) type {
    return extern struct {
        hIcon: u32 = 0,
        iIcon: i32 = 0,
        dwAttributes: u32 = 0,
        szDisplayName: [260]Unit = @splat(0),
        szTypeName: [80]Unit = @splat(0),
    };
}
const ShFileInfoA = ShFileInfo(u8);

/// Implementation status: Partially implemented. A program that is not loaded has the same
/// icon as any other.
pub fn SHGetFileInfoA(pszPath: usize, dwFileAttributes: u32, psfi: usize, cbFileInfo: u32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    return fileInfo(u8, pszPath, dwFileAttributes, psfi, cbFileInfo, uFlags);
}

/// Implementation status: Partially implemented, see SHGetFileInfoA.
pub fn SHGetFileInfoW(pszPath: usize, dwFileAttributes: u32, psfi: usize, cbFileInfo: u32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    return fileInfo(u16, pszPath, dwFileAttributes, psfi, cbFileInfo, uFlags);
}

fn fileInfo(comptime Unit: type, path_ptr: usize, given: u32, psfi: usize, size: u32, flags: u32) usize {
    const SHGFI_SMALLICON = 0x1;
    const SHGFI_OPENICON = 0x2;
    const SHGFI_PIDL = 0x8;
    const SHGFI_USEFILEATTRIBUTES = 0x10;
    const SHGFI_ICON = 0x100;
    const SHGFI_DISPLAYNAME = 0x200;
    const SHGFI_TYPENAME = 0x400;
    const SHGFI_SYSICONINDEX = 0x4000;
    const FILE_ATTRIBUTE_DIRECTORY = 0x10;
    const wide = Unit == u16;
    var path_buf: [1024]u8 = undefined;
    const is_pidl = flags & SHGFI_PIDL != 0;
    var path: []const u8 = "";
    const special = if (is_pidl and path_ptr != 0) browse.specialOf(path_ptr, &path_buf, &path) else null;
    if (path_ptr != 0 and !is_pidl) path = user32.guestText(path_ptr, wide, &path_buf);
    if (trace.enable_tracing) trace.print("SHELL32: SHGetFileInfo{s}('{s}', attrs=0x{X}, flags=0x{X})\n", .{ if (wide) "W" else "A", path, given, flags });

    var name_buf: [80]u8 = undefined;
    const is_root = (path.len == 2 or path.len == 3) and path[1] == ':';
    const missing = std.math.maxInt(u32);
    const attributes = if (is_pidl) FILE_ATTRIBUTE_DIRECTORY else if (path_ptr == 0) 0 else if (flags & SHGFI_USEFILEATTRIBUTES != 0) given else if (wide) files.GetFileAttributesW(path_ptr) else files.GetFileAttributesA(path_ptr);
    const kind: icons.Kind = if (special) |known|
        .{ .icon = known.icon, .name = "System Folder" }
    else if (is_root)
        .{ .icon = .drive, .name = "Local Disk" }
    else if (attributes != missing and attributes & FILE_ATTRIBUTE_DIRECTORY != 0)
        .{ .icon = if (flags & SHGFI_OPENICON != 0) .folder_open else .folder, .name = "File Folder" }
    else
        icons.kindOf(path, &name_buf);

    // A caller may pass less than the whole structure: fill a local one and
    // copy out only the bytes the guest's buffer holds.
    var info: ShFileInfo(Unit) = .{};
    const small = flags & SHGFI_SMALLICON != 0;
    if (flags & SHGFI_ICON != 0) {
        const own = if (kind.icon == .program and path_ptr != 0 and !is_pidl) icon.loadAt(if (wide) process.GetModuleHandleW(path_ptr) else process.GetModuleHandleA(path_ptr), 0, if (small) 16 else 32) else null;
        info.hIcon = @truncate(own orelse icons.handleOf(kind.icon, small));
    }
    if (flags & (SHGFI_SYSICONINDEX | SHGFI_ICON) != 0) info.iIcon = @backingInt(kind.icon);
    if (flags & SHGFI_DISPLAYNAME != 0) {
        const start = if (std.mem.findLastAny(u8, path, "\\/")) |sep| sep + 1 else 0;
        var drive_buf: [32]u8 = undefined;
        storeText(Unit, &info.szDisplayName, if (special) |known| known.name else if (is_root) std.mem.print(&drive_buf, "Local Disk ({c}:)", .{path[0]}) catch unreachable else path[start..]);
    }
    if (flags & SHGFI_TYPENAME != 0) storeText(Unit, &info.szTypeName, kind.name);
    if (psfi != 0) {
        const bytes = std.mem.asBytes(&info);
        const len = @min(size, bytes.len);
        @memcpy(@as([*]u8, @ptrFromInt(trace.addr(psfi)))[0..len], bytes[0..len]);
    }
    return if (flags & SHGFI_SYSICONINDEX != 0) icons.imageList(small) else 1;
}

/// Stores UTF-8 for the guest in a cleared buffer, cut to what fits with its terminator.
fn storeText(comptime Unit: type, to: []Unit, text: []const u8) void {
    if (Unit == u16) {
        _ = text_utils.utf8ToWide(text, to[0 .. to.len - 1]);
    } else {
        _ = ansi.fromUtf8(text, to[0 .. to.len - 1]);
    }
}

/// SHGetSpecialFolderLocation: returns a PIDL for a special folder.
/// We use a simple encoding: the PIDL is a small allocated buffer containing
/// the CSIDL value so SHGetPathFromIDList can decode it.
pub fn SHGetSpecialFolderLocation(hwndOwner: usize, nFolder: i32, ppidl: usize) callconv(w32cc.WINAPI) i32 {
    _ = hwndOwner;
    if (trace.enable_tracing) trace.print("SHELL32: SHGetSpecialFolderLocation(folder={d})\n", .{nFolder});
    if (ppidl == 0) return @bitCast(@as(u32, 0x80004003)); // E_POINTER

    // Allocate a fake PIDL: [cb=6(u16)][csidl(u16)][padding(u16)][terminator cb=0(u16)]
    const mem = @import("../kernel32/mem.zig");
    const pidl_size: usize = 8;
    const pidl_ptr = mem.raw_alloc(pidl_size) orelse return @bitCast(@as(u32, 0x8007000E)); // E_OUTOFMEMORY
    const buf = @as([*]u16, @ptrCast(@alignCast(pidl_ptr)));
    buf[0] = 6; // cb = size of this SHITEMID (6 bytes: cb + 4 data bytes)
    buf[1] = @bitCast(@as(i16, @truncate(nFolder))); // store CSIDL
    buf[2] = 0; // padding
    buf[3] = 0; // terminator SHITEMID (cb=0)

    trace.writeGuestPtr(ppidl, @import("../shared.zig").hostToGuest(@intFromPtr(pidl_ptr)));
    return 0; // S_OK
}

/// Partially implemented: see `shellAbout`.
pub fn ShellAboutA(_: usize, szApp: usize, szOtherStuff: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return shellAbout(szApp, szOtherStuff, false);
}

/// Partially implemented: see `shellAbout`.
pub fn ShellAboutW(_: usize, szApp: usize, szOtherStuff: usize, _: usize) callconv(w32cc.WINAPI) i32 {
    return shellAbout(szApp, szOtherStuff, true);
}

/// Shows the program's own icon, not the one the caller names.
fn shellAbout(szApp: usize, szOtherStuff: usize, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("SHELL32: ShellAbout\n", .{});

    const guestText = @import("../user32/state.zig").guestText;
    const renderer = if (@import("builtin").target.os.tag != .windows) @import("../../gui/renderer.zig") else return 1;

    var app_buf: [128]u8 = undefined;
    var extra_buf: [512]u8 = undefined;
    const app_name = if (szApp != 0) guestText(szApp, wide, &app_buf) else "Application";
    const extra = if (szOtherStuff != 0) guestText(szOtherStuff, wide, &extra_buf) else "";

    var buf: [1024]u8 = undefined;
    const text = std.mem.print(
        &buf,
        "{s}\n" ++
            "{s}" ++
            "{s}" ++
            "\n" ++
            "Microsoft Windows 2000\n" ++
            "5.00.2195\n" ++
            "\n" ++
            "Powered by zine, a Win2K emulation layer\n" ++
            "github.com/maci0/zine",
        .{
            app_name,
            extra,
            if (extra.len > 0) "\n" else "",
        },
    ) catch app_name;

    var title_buf: [160]u8 = undefined;
    const title = std.mem.print(&title_buf, "About {s}", .{app_name}) catch "About";

    renderer.showMessageBox(title, text, 0x80); // MB_USERICON
    return 1;
}

test "SHGetFileInfoA writes only the bytes the caller's structure holds" {
    const everything = 0x100 | 0x200 | 0x400 | 0x4000;
    const path = "C:\\dir\\game.exe";
    var small: [32]u8 = @splat(0xAA);
    const list = icons.imageList(false);
    defer _ = @import("../comctl32/controls.zig").stub_ImageList_Destroy(list);
    try std.testing.expectEqual(list, SHGetFileInfoA(@intFromPtr(path.ptr), 0, @intFromPtr(&small), 16, everything));
    try std.testing.expectEqualStrings("game", small[12..16]);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xAA)), small[16..]);

    var info: ShFileInfoA = undefined;
    try std.testing.expectEqual(list, SHGetFileInfoA(@intFromPtr(path.ptr), 0, @intFromPtr(&info), @sizeOf(ShFileInfoA), everything));
    try std.testing.expectEqualStrings("game.exe", std.mem.sliceTo(&info.szDisplayName, 0));
    try std.testing.expectEqualStrings("Application", std.mem.sliceTo(&info.szTypeName, 0));
}
