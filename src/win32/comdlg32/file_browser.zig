//! The folders and files of the Open and Save As dialogs, by their Win32 paths. The empty
//! path is My Computer. Runs on the UI thread.

const std = @import("std");
const runtime = @import("../../runtime.zig");
const log = @import("../../log.zig");
const path_utils = @import("../../path_utils.zig");
const renderer = @import("../../gui/renderer.zig");
const file = @import("../kernel32/file.zig");
const icons = @import("../shell32/icons.zig");

const Entry = renderer.FileEntry;
const max_path = 1024;
/// Entries shown of one folder.
const max_entries = 16384;

pub const browser: renderer.FileBrowser = .{ .list = list, .find = find, .put = put, .icons = icons.pixelsOf };

const drives = [_]struct { path: [:0]const u8, name: [:0]const u8, icon: icons.Icon }{
    .{ .path = "C:\\", .name = "Local Disk (C:)", .icon = .drive },
    .{ .path = "Z:\\", .name = "Host (Z:)", .icon = .drive_network },
};

fn isFolder(status: std.Io.File.Stat) bool {
    return status.kind == .directory;
}

fn statPath(host: []const u8) ?std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(runtime.io(), host, .{}) catch null;
}

/// The host's spelling of a Win32 path, or null when nothing is there.
fn existing(path: []const u8, buf: *[max_path]u8) ?[]const u8 {
    var plain: [max_path]u8 = undefined;
    const host = plain[0..path_utils.toHostPath(path, &plain)];
    if (host.len == 0) return null;
    if (statPath(host) != null) {
        @memcpy(buf[0..host.len], host);
        return buf[0..host.len];
    }
    return path_utils.tryCaseInsensitiveResolve(host, buf);
}

fn matchesAny(name: []const u8, patterns: []const u8) bool {
    var each = std.mem.tokenizeAny(u8, patterns, "; ");
    var any = false;
    while (each.next()) |pattern| {
        any = true;
        var key: [file.FIND_KEY_LEN]u8 = undefined;
        if (file.matchWildcard(name, file.prepWildcard(pattern, &key))) return true;
    }
    return !any;
}

/// Calls `add` for the folders and then the files of a folder that match one of the
/// patterns, "*.c;*.h". A name with a leading dot is hidden. False when the folder cannot
/// be read.
fn list(path: []const u8, patterns: []const u8, add: *const fn (*const Entry) void) bool {
    if (path.len == 0) {
        for (drives) |drive| {
            var buf: [max_path]u8 = undefined;
            if (existing(drive.path, &buf) == null) continue;
            add(&.{ .name = drive.name, .path = drive.path, .type_name = "", .icon = @backingInt(drive.icon), .is_folder = true, .size = 0, .modified = 0 });
        }
        return true;
    }
    var arena_state: std.heap.ArenaAllocator = .init(runtime.gpa());
    defer arena_state.deinit();
    listFolder(arena_state.allocator(), path, patterns, add) catch |e| {
        log.warn("file dialog: '{s}' cannot be listed: {t}", .{ path, e });
        return false;
    };
    return true;
}

fn listFolder(arena: std.mem.Allocator, path: []const u8, patterns: []const u8, add: *const fn (*const Entry) void) !void {
    var host_buf: [max_path]u8 = undefined;
    const host = existing(path, &host_buf) orelse return error.FileNotFound;
    const dir = try std.Io.Dir.cwd().openDir(runtime.io(), host, .{ .iterate = true });
    defer dir.close(runtime.io());

    const Found = struct {
        name: [:0]const u8,
        status: std.Io.File.Stat,
        fn before(_: void, a: @This(), b: @This()) bool {
            if (isFolder(a.status) != isFolder(b.status)) return isFolder(a.status);
            return switch (std.ascii.orderIgnoreCase(a.name, b.name)) {
                .lt => true,
                .gt => false,
                .eq => std.mem.lessThan(u8, a.name, b.name),
            };
        }
    };
    var found: std.ArrayList(Found) = .empty;
    var each = dir.iterate();
    while (try each.next(runtime.io())) |entry| {
        if (entry.name[0] == '.') continue;
        // Follows a link; one that leads nowhere is left out.
        const status = dir.statFile(runtime.io(), entry.name, .{}) catch continue;
        if (!isFolder(status) and (status.kind != .file or !matchesAny(entry.name, patterns))) continue;
        if (found.items.len == max_entries) {
            log.warn("file dialog: '{s}' has more than {d} entries", .{ path, max_entries });
            break;
        }
        try found.append(arena, .{ .name = try arena.dupeSentinel(u8, entry.name, 0), .status = status });
    }
    std.mem.sort(Found, found.items, {}, Found.before);
    for (found.items) |*item| {
        var type_buf: [64]u8 = undefined;
        const kind: icons.Kind = if (isFolder(item.status)) .{ .icon = .folder, .name = "File Folder" } else icons.kindOf(item.name, &type_buf);
        add(&.{
            .name = item.name,
            .path = "",
            .type_name = try arena.dupeSentinel(u8, kind.name, 0),
            .icon = @backingInt(kind.icon),
            .is_folder = isFolder(item.status),
            .size = item.status.size,
            .modified = @divFloor(item.status.mtime.nanoseconds, std.time.ns_per_s),
        });
    }
}

/// Writes the full path of what the user typed while `folder` was open, and says what is
/// there. Empty when it is too long.
fn find(folder: []const u8, typed: []const u8, out: *[max_path]u8) renderer.FoundFile {
    const len = joined(folder, typed, out) orelse {
        out[0] = 0;
        return .no_folder;
    };
    var buf: [max_path]u8 = undefined;
    if (existing(out[0..len], &buf)) |host| if (statPath(host)) |status| return if (isFolder(status)) .folder else .file;
    const parent = std.mem.findScalarLast(u8, out[0..len], '\\') orelse return .no_folder;
    const host = existing(out[0 .. parent + 1], &buf) orelse return .no_folder;
    return if (statPath(host)) |status| (if (isFolder(status)) .missing else .no_folder) else .no_folder;
}

/// `typed` as a full path without "." and "..", with a NUL.
fn joined(folder: []const u8, typed: []const u8, out: *[max_path]u8) ?usize {
    const text = std.mem.trim(u8, typed, " \"");
    const has_drive = path_utils.hasDriveLetter(text);
    const drive = if (has_drive) text[0..2] else if (folder.len >= 2) folder[0..2] else "C:";
    const rest = if (has_drive) text[2..] else text;
    const from_root = has_drive or rest.len > 0 and (rest[0] == '\\' or rest[0] == '/');
    @memcpy(out[0..2], drive);
    out[0] = std.ascii.toUpper(out[0]);
    var len: usize = 2;
    for ([_][]const u8{ if (from_root) "" else folder[@min(folder.len, 2)..], rest }) |part| {
        var names = std.mem.tokenizeAny(u8, part, "\\/");
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) {
                len = std.mem.findScalarLast(u8, out[0..len], '\\') orelse 2;
                continue;
            }
            if (len + 1 + name.len + 2 > out.len) return null;
            out[len] = '\\';
            @memcpy(out[len + 1 ..][0..name.len], name);
            len += 1 + name.len;
        }
    }
    if (len == 2) {
        out[2] = '\\';
        len = 3;
    }
    out[len] = 0;
    return len;
}

/// Renames an entry of a folder or, without `from`, makes a new folder. False when it
/// fails or `to` is taken.
fn put(folder: []const u8, from: []const u8, to: []const u8) bool {
    if (to.len == 0 or std.mem.findAny(u8, to, "\\/:*?\"<>|") != null) return false;
    var buf: [max_path]u8 = undefined;
    const host = existing(folder, &buf) orelse return false;
    const io = runtime.io();
    const dir = std.Io.Dir.cwd().openDir(io, host, .{}) catch return false;
    defer dir.close(io);
    if (dir.statFile(io, to, .{})) |_| return false else |_| {}
    if (from.len > 0) dir.rename(from, dir, to, io) catch |e| {
        log.warn("file dialog: '{s}' in '{s}' keeps its name: {t}", .{ from, folder, e });
        return false;
    } else dir.createDir(io, to, .default_dir) catch |e| {
        log.warn("file dialog: no new folder in '{s}': {t}", .{ folder, e });
        return false;
    };
    return true;
}

test "a typed name is resolved from the open folder" {
    var out: [max_path]u8 = undefined;
    for ([_][3][]const u8{
        .{ "C:\\Desktop", "a.txt", "C:\\Desktop\\a.txt" },
        .{ "C:\\Desktop", " \"a b.txt\" ", "C:\\Desktop\\a b.txt" },
        .{ "C:\\Desktop\\x", "..\\y/./z", "C:\\Desktop\\y\\z" },
        .{ "Z:\\home", "\\etc", "Z:\\etc" },
        .{ "Z:\\home", "c:", "C:\\" },
        .{ "Z:\\", "..\\..", "Z:\\" },
        .{ "", "a", "C:\\a" },
    }) |case| {
        const len = joined(case[0], case[1], &out).?;
        try std.testing.expectEqualStrings(case[2], out[0..len]);
        try std.testing.expectEqual(@as(u8, 0), out[len]);
    }
    try std.testing.expect(joined("C:\\", &@as([max_path]u8, @splat('a')), &out) == null);
}

test "patterns are alternatives and no pattern takes every name" {
    try std.testing.expect(matchesAny("a.TXT", "*.c; *.txt"));
    try std.testing.expect(!matchesAny("a.txt", "*.c;*.h"));
    try std.testing.expect(matchesAny("Makefile", "*.*"));
    try std.testing.expect(matchesAny("Makefile", ""));
}

test "a folder lists its folders, then its matching files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "zeta", "Alpha" }) |name| try tmp.dir.createDir(io, name, .default_dir);
    for ([_][]const u8{ "b.txt", "A.TXT", "c.dat", ".hidden.txt" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "12345" });
    var root: [max_path]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root);
    var win: [max_path]u8 = undefined;
    const folder = win[0..try path_utils.posixToWin32(root[0..root_len], &win)];

    const Seen = struct {
        var text: [256]u8 = undefined;
        var len: usize = 0;
        fn add(entry: *const Entry) void {
            const line = std.mem.print(text[len..], "{s}|{s}|{d}\n", .{ entry.name, entry.type_name, if (entry.is_folder) 0 else entry.size }) catch return;
            len += line.len;
        }
    };
    Seen.len = 0;
    try std.testing.expect(list(folder, "*.txt", Seen.add));
    try std.testing.expectEqualStrings("Alpha|File Folder|0\nzeta|File Folder|0\nA.TXT|Text Document|5\nb.txt|Text Document|5\n", Seen.text[0..Seen.len]);
    try std.testing.expect(!list("Z:\\no such folder", "", Seen.add));

    var out: [max_path]u8 = undefined;
    try std.testing.expectEqual(renderer.FoundFile.file, find(folder, "B.TXT", &out));
    try std.testing.expectEqual(renderer.FoundFile.folder, find(folder, "zeta", &out));
    try std.testing.expectEqual(renderer.FoundFile.missing, find(folder, "new.txt", &out));
    try std.testing.expectEqual(renderer.FoundFile.no_folder, find(folder, "none\\new.txt", &out));

    try std.testing.expect(put(folder, "", "New Folder"));
    try std.testing.expect(!put(folder, "", "New Folder"));
    try std.testing.expect(put(folder, "New Folder", "Plans"));
    try std.testing.expect(!put(folder, "Plans", "..\\Plans"));
    try std.testing.expectEqual(renderer.FoundFile.folder, find(folder, "Plans", &out));
}
