//! The system image list: the icons of files, folders and drives, and what the shell
//! calls each type. The pixels are from win2kcss, see scripts/shell-icons.ts.

const std = @import("std");
const runtime = @import("../../runtime.zig");
const controls = @import("../comctl32/controls.zig");
const icon = @import("../user32/icon.zig");
const text_utils = @import("../../text_utils.zig");

/// The index in the system image list.
pub const Icon = enum(u8) {
    file,
    program,
    folder,
    folder_open,
    drive,
    drive_floppy,
    drive_cd,
    drive_removable,
    drive_network,
    text,
    config,
    batch,
    archive,
    image,
    audio,
    video,
    web,
    help,
    font,
    system,
    rich,
    desktop,
    documents,
    computer,
    // Of the toolbar in a file dialog.
    back,
    up,
    new_folder,
    view,
    // Of a message box.
    @"error",
    question,
    warning,
    info,
    // Of the toolbars that come with COMCTL32.
    cut,
    copy,
    paste,
    undo,
    redo,
    delete,
    open,
    save,
    print_preview,
    properties,
    find,
    replace,
    printer,
    sort,
    map_drive,
    disconnect_drive,
    forward,
    favorites,
    add_favorite,
    tree,
    // Of folders that are not on a disk.
    network,
    trash,
    settings,
    printers,
    fonts,
};

const count = @typeInfo(Icon).@"enum".field_names.len;
const sides = [2]usize{ 16, 32 };
/// Where the icons of each size start in the pixels, and where the last ones end.
const starts = [3]usize{ 0, count * 16 * 16 * 4, count * (16 * 16 + 32 * 32) * 4 };

var mutex: runtime.Mutex = .{};
/// RGBA. Made once and never freed, so not the allocator's that a test checks.
var pixels: ?[]u8 = null;
var lists: [2]usize = .{ 0, 0 };

fn pixelsLocked() ?[]u8 {
    if (pixels) |made| return made;
    const allocator = std.heap.page_allocator;
    const all = allocator.alloc(u8, starts[2]) catch return null;
    var packed_icons: std.Io.Reader = .fixed(@embedFile("icons.bin"));
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var unpacked: std.compress.flate.Decompress = .init(&packed_icons, .raw, &window);
    unpacked.reader.readSliceAll(all) catch {
        allocator.free(all);
        return null;
    };
    pixels = all;
    return all;
}

/// The RGBA pixels of every icon in turn, which stay; null without memory.
pub fn pixelsOf(small: bool) ?[]const u8 {
    mutex.lock();
    defer mutex.unlock();
    const all = pixelsLocked() orelse return null;
    const size: usize = @intFromBool(!small);
    return all[starts[size]..starts[size + 1]];
}

/// The HIMAGELIST with 32 pixel icons or, `small`, 16 pixel ones; 0 without memory.
pub fn imageList(small: bool) usize {
    mutex.lock();
    defer mutex.unlock();
    const size: usize = @intFromBool(!small);
    // A program may destroy it like its own.
    if (controls.imageSize(lists[size]) != null) return lists[size];
    const all = pixelsLocked() orelse return 0;
    lists[size] = controls.fromPixels(@intCast(sides[size]), all[starts[size]..starts[size + 1]]);
    return lists[size];
}

/// The HICON; 0 without memory.
pub fn handleOf(which: Icon, small: bool) usize {
    mutex.lock();
    defer mutex.unlock();
    const all = pixelsLocked() orelse return 0;
    const size: usize = @intFromBool(!small);
    const each = sides[size] * sides[size] * 4;
    const rgba = all[starts[size] + @backingInt(which) * each ..][0..each];
    return icon.ofPixels(@intCast(sides[size]), rgba) orelse 0;
}

pub const Kind = struct { icon: Icon, name: []const u8 };

const known = [_]struct { []const u8, Icon, []const u8 }{
    .{ "exe com scr", .program, "Application" },
    .{ "txt log", .text, "Text Document" },
    .{ "ini inf cfg", .config, "Configuration Settings" },
    .{ "reg", .config, "Registration Entries" },
    .{ "bat cmd", .batch, "MS-DOS Batch File" },
    .{ "zip rar cab arj lzh 7z tar gz tgz", .archive, "" },
    .{ "bmp", .image, "Bitmap Image" },
    .{ "ico", .image, "Icon" },
    .{ "gif jpg jpeg png pcx tif tiff", .image, "" },
    .{ "wav", .audio, "Wave Sound" },
    .{ "mid mp3 ogg wma", .audio, "" },
    .{ "avi mpg mpeg mov wmv", .video, "" },
    .{ "htm html", .web, "HTML Document" },
    .{ "url", .web, "Internet Shortcut" },
    .{ "xml css js", .web, "" },
    .{ "hlp", .help, "Help File" },
    .{ "chm", .help, "Compiled HTML Help file" },
    .{ "ttf ttc", .font, "TrueType Font file" },
    .{ "fon", .font, "Font file" },
    .{ "dll", .system, "Application Extension" },
    .{ "sys vxd drv", .system, "System file" },
    .{ "ocx", .system, "ActiveX Control" },
    .{ "rtf", .rich, "Rich Text Format" },
    .{ "doc wri", .rich, "" },
};

fn hasWord(words: []const u8, wanted: []const u8) bool {
    var each = std.mem.tokenizeScalar(u8, words, ' ');
    while (each.next()) |word| if (std.ascii.eqlIgnoreCase(word, wanted)) return true;
    return false;
}

/// The icon and type name of a file by its extension. A name made from that goes to
/// `buf`: "PNG File".
pub fn kindOf(path: []const u8, buf: []u8) Kind {
    const name = path[if (std.mem.findLastAny(u8, path, "\\/:")) |sep| sep + 1 else 0..];
    const dot = std.mem.findScalarLast(u8, name, '.') orelse return .{ .icon = .file, .name = "File" };
    const extension = name[dot + 1 ..];
    if (extension.len == 0) return .{ .icon = .file, .name = "File" };
    const which: Icon, const title = for (known) |row| {
        if (hasWord(row[0], extension)) break .{ row[1], row[2] };
    } else .{ .file, "" };
    if (title.len > 0) return .{ .icon = which, .name = title };
    const suffix = " File";
    if (buf.len < suffix.len) return .{ .icon = which, .name = "File" };
    const stem = text_utils.truncateUtf8(extension, buf.len - suffix.len);
    _ = std.ascii.upperString(buf, stem);
    @memcpy(buf[stem.len..][0..suffix.len], suffix);
    return .{ .icon = which, .name = buf[0 .. stem.len + suffix.len] };
}

test "a file type has an icon and a name" {
    var buf: [16]u8 = undefined;
    for ([_]struct { []const u8, Icon, []const u8 }{
        .{ "C:\\dir.d\\game.EXE", .program, "Application" },
        .{ ".txt", .text, "Text Document" },
        .{ "a.b/plain", .file, "File" },
        .{ "end.", .file, "File" },
        .{ "photo.png", .image, "PNG File" },
        .{ "x.averylongextension", .file, "AVERYLONGEX File" },
    }) |case| {
        const kind = kindOf(case[0], &buf);
        try std.testing.expectEqual(case[1], kind.icon);
        try std.testing.expectEqualStrings(case[2], kind.name);
    }
}

test "the system image lists have every icon in both sizes" {
    for ([_]bool{ true, false }, [_]u32{ 16, 32 }) |small, side| {
        const list = imageList(small);
        defer _ = controls.stub_ImageList_Destroy(list);
        try std.testing.expectEqual([2]u32{ side, side }, controls.imageSize(list).?);
        try std.testing.expectEqual(list, imageList(small));
        try std.testing.expectEqual(@as(i32, count), controls.stub_ImageList_GetImageCount(list));
        const last: Icon = @fromBackingInt(count - 1);
        const handle = handleOf(last, small);
        try std.testing.expectEqual(handle, handleOf(last, small));
        const image = icon.imageOf(handle).?;
        try std.testing.expectEqual(side, image.width);
        const copy = try std.testing.allocator.alloc(u8, image.rgba.len);
        defer std.testing.allocator.free(copy);
        try std.testing.expect(controls.copyImage(list, count - 1, copy));
        try std.testing.expectEqualSlices(u8, image.rgba, copy);
        try std.testing.expect(!std.mem.allEqual(u8, copy, 0));
    }
}
