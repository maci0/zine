//! Desktop icon listing for the web backend.
//!
//! Scans the guest's `drive_c/Desktop` directory and builds the JSON message
//! that describes it: entry names, kinds, extensions, and the icon group
//! lifted out of a PE image for an `.exe` entry. The message is returned to
//! the caller, which owns caching it and handing it to the backend.

const std = @import("std");
const runtime = @import("../runtime.zig");
const json_escape = @import("../json_escape.zig");
const pe_icon = @import("pe_icon.zig");
const log = @import("../log.zig");

/// Builds the `desktop_icons` message for the current Desktop directory.
/// The caller owns the returned bytes and frees them with `allocator`.
pub fn build(allocator: std.mem.Allocator) ![]const u8 {
    var json: std.ArrayList(u8) = .empty;
    json.appendSlice(allocator, "{\"type\":\"desktop_icons\",\"items\":[") catch return error.OutOfMemory;
    errdefer json.deinit(allocator);

    // A missing Desktop is an empty listing, not a failed one: the browser
    // is told there is nothing to show, instead of waiting for a listing
    // that never comes (its Start menu sat on "Reading the Desktop…" until reopened).
    var dir_opt = std.Io.Dir.cwd().openDir(runtime.io(), "drive_c/Desktop", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (dir_opt) |*dir| {
        defer dir.close(runtime.io());
    }

    // readdir order is host filesystem order, not run order: buffering the
    // entries and sorting by name makes the listing replay byte-for-byte.
    const DesktopEntry = struct { name: []u8, kind: std.Io.File.Kind };
    var entries: std.ArrayList(DesktopEntry) = .empty;
    defer {
        for (entries.items) |e| allocator.free(e.name);
        entries.deinit(allocator);
    }
    var scan_it = if (dir_opt) |*dir| dir.iterate() else null;
    while (if (scan_it) |*it| it.next(runtime.io()) catch |e| return e else null) |entry| {
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        try entries.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .kind = entry.kind,
        });
    }
    std.mem.sort(DesktopEntry, entries.items, {}, struct {
        fn lessThan(_: void, lhs: DesktopEntry, rhs: DesktopEntry) bool {
            return std.mem.order(u8, lhs.name, rhs.name) == .lt;
        }
    }.lessThan);

    for (entries.items, 0..) |entry, idx| {
        if (idx > 0) try json.appendSlice(allocator, ",");

        try json.appendSlice(allocator, "{\"name\":\"");
        try json_escape.jsonEscapeAppend(allocator, &json, entry.name);
        try json.appendSlice(allocator, "\",\"is_dir\":");
        try json.appendSlice(allocator, if (entry.kind == .directory) "true" else "false");

        // Extract extension
        const ext = blk: {
            var i = entry.name.len;
            while (i > 0) {
                i -= 1;
                if (entry.name[i] == '.') break :blk entry.name[i + 1 ..];
            }
            break :blk "";
        };
        try json.appendSlice(allocator, ",\"ext\":\"");
        try json_escape.jsonEscapeAppend(allocator, &json, ext);
        try json.appendSlice(allocator, "\"");

        // For .exe files, try to extract icon from PE resources
        if (entry.kind == .file and ext.len >= 3 and
            (ext[0] == 'e' or ext[0] == 'E') and
            (ext[1] == 'x' or ext[1] == 'X') and
            (ext[2] == 'e' or ext[2] == 'E'))
        {
            if (extractExeIconBase64(allocator, entry.name)) |icon_b64| {
                try json.appendSlice(allocator, ",\"icon\":\"");
                try json.appendSlice(allocator, icon_b64);
                try json.appendSlice(allocator, "\"");
                allocator.free(icon_b64);
            }
        }

        try json.appendSlice(allocator, "}");
    }

    try json.appendSlice(allocator, "]}");

    // Exact-fit: the caller frees the returned bytes with its own allocator.
    return json.toOwnedSlice(allocator);
}

test "a missing Desktop directory still sends an empty listing" {
    // The browser must be told there is nothing to list: sending nothing
    // leaves the Start menu on its waiting text until it is reopened.
    var probe = std.Io.Dir.cwd().openDir(runtime.io(), "drive_c/Desktop", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return error.SkipZigTest,
    };
    if (probe) |*dir| {
        dir.close(runtime.io());
        // A checkout with a Desktop directory lists it like any other run;
        // only the listing's shape is pinned here.
        const listing = try build(std.testing.allocator);
        defer std.testing.allocator.free(listing);
        try std.testing.expect(std.mem.startsWith(u8, listing, "{\"type\":\"desktop_icons\",\"items\":["));
        return;
    }
    const listing = try build(std.testing.allocator);
    defer std.testing.allocator.free(listing);
    try std.testing.expectEqualStrings("{\"type\":\"desktop_icons\",\"items\":[]}", listing);
}

/// Extract icon from a .exe file in drive_c/Desktop/ and return base64-encoded ICO data.
fn extractExeIconBase64(allocator: std.mem.Allocator, filename: []const u8) ?[]const u8 {
    // Build path to the exe
    var path_buf: [512]u8 = undefined;
    const path = std.mem.print(&path_buf, "drive_c/Desktop/{s}", .{filename}) catch return null;

    // Read the file into memory
    const file = std.Io.Dir.cwd().openFile(runtime.io(), path, .{}) catch return null;
    defer file.close(runtime.io());

    const file_size = file.length(runtime.io()) catch return null;
    if (file_size < 64 or file_size > 50 * 1024 * 1024) return null; // sanity check

    const file_data = allocator.alloc(u8, @intCast(file_size)) catch return null;
    defer allocator.free(file_data);
    const bytes_read = file.readPositionalAll(runtime.io(), file_data, 0) catch |err| {
        log.warn("desktop_icons: reading '{s}' for its icon failed: {t} (no icon shown)", .{ filename, err });
        return null;
    };
    if (bytes_read < file_data.len) {
        log.warn("desktop_icons: short read of '{s}' for its icon: {d} of {d} bytes (no icon shown)", .{ filename, bytes_read, file_data.len });
        return null;
    }
    if (bytes_read < 64) return null;

    // Parse PE to find icon resources
    return pe_icon.extractIconBase64(allocator, file_data[0..bytes_read]);
}
