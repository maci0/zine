const std = @import("std");
const trace = @import("../../trace.zig");
const text_utils = @import("../../text_utils.zig");
const w32cc = @import("../../calling_convention.zig");

/// Implementation status: Stub
pub fn stub_ShellExecuteA(hwnd: usize, lpOperation: usize, lpFile: usize, lpParameters: usize, lpDirectory: usize, nShowCmd: i32) callconv(w32cc.WINAPI) usize {
    _ = hwnd;
    _ = lpOperation;
    _ = lpParameters;
    _ = lpDirectory;
    _ = nShowCmd;
    if (trace.enable_tracing) {
        const file = if (lpFile != 0) trace.c_span(lpFile) else "(null)";
        trace.print("SHELL32: ShellExecuteA('{s}')\n", .{file});
    }
    return 33; // > 32 means success
}

/// Implementation status: Stub
pub fn stub_DragFinish(hDrop: usize) callconv(w32cc.WINAPI) void {
    _ = hDrop;
    if (trace.enable_tracing) trace.print("SHELL32: DragFinish\n", .{});
}

/// Implementation status: Stub
pub fn stub_DragAcceptFiles(hWnd: usize, fAccept: i32) callconv(w32cc.WINAPI) void {
    _ = hWnd;
    _ = fAccept;
    if (trace.enable_tracing) trace.print("SHELL32: DragAcceptFiles\n", .{});
}

/// Implementation status: Stub
pub fn stub_DragQueryFileA(hDrop: usize, iFile: u32, lpszFile: usize, cch: u32) callconv(w32cc.WINAPI) u32 {
    _ = hDrop;
    _ = iFile;
    _ = lpszFile;
    _ = cch;
    if (trace.enable_tracing) trace.print("SHELL32: DragQueryFileA\n", .{});
    return 0;
}

/// Implementation status: Stub
pub fn stub_DragQueryFileW(hDrop: usize, iFile: u32, lpszFile: usize, cch: u32) callconv(w32cc.WINAPI) u32 {
    _ = hDrop;
    _ = iFile;
    _ = lpszFile;
    _ = cch;
    if (trace.enable_tracing) trace.print("SHELL32: DragQueryFileW\n", .{});
    return 0;
}

const ShFileInfoA = extern struct {
    hIcon: u32 = 0,
    iIcon: i32 = 0,
    dwAttributes: u32 = 0,
    szDisplayName: [260]u8 = @splat(0),
    szTypeName: [80]u8 = @splat(0),
};

/// Implementation status: Partially implemented
pub fn SHGetFileInfoA(pszPath: usize, dwFileAttributes: u32, psfi: usize, cbFileInfo: u32, uFlags: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        const path = if (pszPath != 0) trace.c_span(pszPath) else "(null)";
        trace.print("SHELL32: SHGetFileInfoA('{s}', attrs=0x{X}, flags=0x{X})\n", .{ path, dwFileAttributes, uFlags });
    }

    // A caller may pass less than the whole structure: fill a local one and
    // copy out only the bytes the guest's buffer holds.
    var info: ShFileInfoA = .{};
    if ((uFlags & 0x100) != 0) info.hIcon = 0x0000BEEF; // SHGFI_ICON: a dummy HICON
    if ((uFlags & 0x4000) != 0) info.iIcon = 1; // SHGFI_SYSICONINDEX
    if ((uFlags & 0x200) != 0 and pszPath != 0 and uFlags & 0x8 == 0) { // SHGFI_DISPLAYNAME, not SHGFI_PIDL
        const name = trace.c_span(pszPath);
        const basename_start = if (std.mem.findLastAny(u8, name, "\\/")) |sep| sep + 1 else 0;
        const stored = text_utils.truncateUtf8(name[basename_start..], info.szDisplayName.len - 1);
        @memcpy(info.szDisplayName[0..stored.len], stored);
    }
    if ((uFlags & 0x400) != 0) info.szTypeName[0.."Application".len].* = "Application".*; // SHGFI_TYPENAME

    if (psfi != 0) {
        const bytes = std.mem.asBytes(&info);
        const len = @min(cbFileInfo, bytes.len);
        @memcpy(@as([*]u8, @ptrFromInt(trace.addr(psfi)))[0..len], bytes[0..len]);
    }

    return 1; // Success (non-zero)
}

/// SHGetSpecialFolderLocation — returns a PIDL for a special folder.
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

/// SHGetPathFromIDListA — converts a PIDL to a filesystem path.
/// Recognizes our fake PIDLs from SHGetSpecialFolderLocation.
pub fn stub_SHGetPathFromIDListA(pidl: usize, pszPath: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("SHELL32: SHGetPathFromIDListA(pidl={x})\n", .{pidl});
    if (pidl == 0 or pszPath == 0) return 0;

    const buf = @as(*align(1) const [4]u16, @ptrFromInt(trace.addr(pidl)));
    const cb = buf[0];
    if (cb == 6) {
        // Our fake PIDL — decode CSIDL
        const csidl = @as(i16, @bitCast(buf[1]));
        const path: []const u8 = switch (csidl) {
            0x00 => "C:\\Desktop", // CSIDL_DESKTOP
            0x05 => "C:\\My Documents", // CSIDL_PERSONAL
            0x14 => "C:\\WINDOWS\\Fonts", // CSIDL_FONTS
            0x1A => "C:\\Users\\User\\AppData\\Roaming", // CSIDL_APPDATA
            0x24 => "C:\\WINDOWS", // CSIDL_WINDOWS
            0x25 => "C:\\WINDOWS\\SYSTEM32", // CSIDL_SYSTEM
            0x26 => "C:\\Program Files", // CSIDL_PROGRAM_FILES
            else => "C:\\",
        };
        const dst = @as([*]u8, @ptrFromInt(trace.addr(pszPath)));
        @memcpy(dst[0..path.len], path);
        dst[path.len] = 0;
        if (trace.enable_tracing) trace.print("SHELL32: SHGetPathFromIDListA -> '{s}'\n", .{path});
        return 1; // TRUE
    }

    // Unknown PIDL format — return empty
    @as(*u8, @ptrFromInt(trace.addr(pszPath))).* = 0;
    return 0;
}

/// Implementation status: Stub
pub fn stub_SHBrowseForFolderA(lpbi: usize) callconv(w32cc.WINAPI) usize {
    _ = lpbi;
    if (trace.enable_tracing) trace.print("SHELL32: SHBrowseForFolderA\n", .{});
    return 0; // cancelled
}

/// Implementation status: Stub
pub fn stub_ExtractIconA(hInst: usize, pszExeFileName: usize, nIconIndex: u32) callconv(w32cc.WINAPI) usize {
    _ = hInst;
    if (trace.enable_tracing) {
        const name = if (pszExeFileName != 0) trace.c_span(pszExeFileName) else "(null)";
        trace.print("SHELL32: ExtractIconA('{s}', index={d})\n", .{ name, nIconIndex });
    }
    // Return a dummy non-zero HICON handle to indicate success.
    // Win32 contract: returns NULL on failure, 1 if file has no icons,
    // or a valid HICON on success.
    return 0x0000BEEF; // Dummy icon handle
}

/// Implementation status: No-op fallback
pub fn stub_Shell_NotifyIconA(dwMessage: u32, lpData: usize) callconv(w32cc.WINAPI) i32 {
    _ = dwMessage;
    _ = lpData;
    if (trace.enable_tracing) trace.print("SHELL32: Shell_NotifyIconA\n", .{});
    return 1;
}

/// Implementation status: Partially implemented
pub fn ShellAboutW(hWnd: usize, szApp: usize, szOtherStuff: usize, hIcon: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = hIcon;
    if (trace.enable_tracing) trace.print("SHELL32: ShellAboutW\n", .{});

    const window = @import("../user32/window.zig");
    const renderer = if (@import("builtin").target.os.tag != .windows) @import("../../gui/renderer.zig") else return 1;

    const app_name = if (szApp != 0) window.wideToUtf8(szApp) else "Application";
    const extra = if (szOtherStuff != 0) window.wideToUtf8(szOtherStuff) else "";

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
            "Powered by zine — Win2K emulation layer\n" ++
            "github.com/maci0/zine",
        .{
            app_name,
            extra,
            if (extra.len > 0) "\n" else "",
        },
    ) catch app_name;

    var title_buf: [128]u8 = undefined;
    const title = std.mem.print(&title_buf, "About {s}", .{app_name}) catch "About";

    renderer.showMessageBox(title, text);
    return 1;
}

test "SHGetFileInfoA writes only the bytes the caller's structure holds" {
    const everything = 0x100 | 0x200 | 0x400 | 0x4000;
    const path = "C:\\dir\\game.exe";
    var small: [32]u8 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 1), SHGetFileInfoA(@intFromPtr(path.ptr), 0, @intFromPtr(&small), 16, everything));
    try std.testing.expectEqualStrings("game", small[12..16]);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xAA)), small[16..]);

    var info: ShFileInfoA = undefined;
    try std.testing.expectEqual(@as(usize, 1), SHGetFileInfoA(@intFromPtr(path.ptr), 0, @intFromPtr(&info), @sizeOf(ShFileInfoA), everything));
    try std.testing.expectEqualStrings("game.exe", std.mem.sliceTo(&info.szDisplayName, 0));
    try std.testing.expectEqualStrings("Application", std.mem.sliceTo(&info.szTypeName, 0));
}
