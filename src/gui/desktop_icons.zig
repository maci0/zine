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
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // readdir order is host filesystem order, not run order: buffering the
    // entries and sorting by name makes the listing replay byte-for-byte.
    const DesktopEntry = struct { name: []const u8, kind: std.Io.File.Kind };
    var entries: std.ArrayList(DesktopEntry) = .empty;
    // A missing Desktop is an empty listing, not a failed one: the browser
    // is told there is nothing to show, instead of waiting for a listing
    // that never comes (its Start menu sat on "Reading the Desktop…" until reopened).
    if (std.Io.Dir.cwd().openDir(runtime.io(), "drive_c/Desktop", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(runtime.io());
        var scan = dir.iterate();
        while (try scan.next(runtime.io())) |entry| {
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            try entries.append(arena, .{ .name = try arena.dupe(u8, entry.name), .kind = entry.kind });
        }
    } else |err| if (err != error.FileNotFound) return err;
    std.mem.sort(DesktopEntry, entries.items, {}, struct {
        fn lessThan(_: void, lhs: DesktopEntry, rhs: DesktopEntry) bool {
            return std.mem.order(u8, lhs.name, rhs.name) == .lt;
        }
    }.lessThan);

    var json: std.ArrayList(u8) = .empty;
    errdefer json.deinit(allocator);
    try json.appendSlice(allocator, "{\"type\":\"desktop_icons\",\"items\":[");
    for (entries.items, 0..) |entry, idx| {
        const ext = if (std.mem.findScalarLast(u8, entry.name, '.')) |dot| entry.name[dot + 1 ..] else "";
        try json.print(allocator, "{s}{{\"name\":\"{f}\",\"is_dir\":{},\"ext\":\"{f}\"", .{
            if (idx > 0) "," else "", json_escape.escaped(entry.name), entry.kind == .directory, json_escape.escaped(ext),
        });
        if (entry.kind == .file and std.ascii.startsWithIgnoreCase(ext, "exe")) {
            if (extractExeIconBase64(allocator, entry.name)) |icon| {
                defer allocator.free(icon);
                try json.print(allocator, ",\"icon\":\"{s}\"", .{icon});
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

/// The icon of a .exe file in drive_c/Desktop/ as a base64-encoded ICO, or null.
fn extractExeIconBase64(allocator: std.mem.Allocator, filename: []const u8) ?[]const u8 {
    var path_buf: [512]u8 = undefined;
    const path = std.mem.print(&path_buf, "drive_c/Desktop/{s}", .{filename}) catch return null;
    const image = std.Io.Dir.cwd().readFileAlloc(runtime.io(), path, allocator, .limited(50 * 1024 * 1024)) catch |err| {
        log.warn("desktop_icons: reading '{s}' for its icon failed: {t} (no icon shown)", .{ filename, err });
        return null;
    };
    defer allocator.free(image);
    return pe_icon.extractIconBase64(allocator, image);
}
