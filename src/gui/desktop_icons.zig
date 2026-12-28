//! Desktop icon listing for the web backend.
//!
//! Scans the guest's `drive_c/Desktop` directory and builds the JSON message
//! that describes it: entry names, kinds, extensions, and the icon group
//! lifted out of a PE image for an `.exe` entry. The caller caches the message
//! and hands it to the backend.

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

    // readdir order depends on the host filesystem; sorting the buffered
    // entries by name makes the listing replay byte-for-byte.
    const DesktopEntry = struct { name: []const u8, kind: std.Io.File.Kind };
    var entries: std.ArrayList(DesktopEntry) = .empty;
    // A missing Desktop is an empty listing, not a failed one: without a message the
    // browser's Start menu stays on "Reading the Desktop…" until reopened.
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

/// Maximum PE header span read when `e_lfanew` + section table exceed the fast
/// 8 KiB stack buffer.
const max_pe_header_bytes: usize = 64 * 1024;

/// Extracts the icon from an open `.exe` file using positional reads of the PE
/// headers and `.rsrc` section only (avoids reading multi-MiB `.text`/data).
fn extractExeIconBase64FromFile(allocator: std.mem.Allocator, file: std.Io.File) ?[]const u8 {
    const io = runtime.io();
    var stack_hdr: [8192]u8 = undefined;
    const hdr_len = file.readPositionalAll(io, &stack_hdr, 0) catch return null;
    if (hdr_len < 64) return null;

    var loc = pe_icon.locateResourceSection(stack_hdr[0..hdr_len]);
    if (loc == null and hdr_len == stack_hdr.len and stack_hdr[0] == 'M' and stack_hdr[1] == 'Z') {
        // Rare PE with large DOS stub or many sections past 8 KiB: retry up to 64 KiB.
        const pe_off = std.mem.readInt(u32, stack_hdr[0x3C..0x40], .little);
        if (pe_off < max_pe_header_bytes) {
            const big_hdr = allocator.alloc(u8, max_pe_header_bytes) catch return null;
            defer allocator.free(big_hdr);
            const big_len = file.readPositionalAll(io, big_hdr, 0) catch return null;
            loc = pe_icon.locateResourceSection(big_hdr[0..big_len]);
        }
    }
    const rsrc = loc orelse return null;
    const read_len: usize = @min(@as(usize, rsrc.read_len), pe_icon.max_rsrc_section_bytes);
    if (read_len == 0) return null;

    const rsrc_buf = allocator.alloc(u8, read_len) catch return null;
    defer allocator.free(rsrc_buf);
    const got = file.readPositionalAll(io, rsrc_buf, rsrc.section_file_offset) catch return null;
    return pe_icon.extractIconBase64FromRsrc(allocator, rsrc_buf[0..got], rsrc.rsrc_offset_in_section, rsrc.rsrc_rva);
}

/// The icon of a .exe file in drive_c/Desktop/ as a base64-encoded ICO, or null.
fn extractExeIconBase64(allocator: std.mem.Allocator, filename: []const u8) ?[]const u8 {
    var path_buf: [512]u8 = undefined;
    const path = std.mem.print(&path_buf, "drive_c/Desktop/{s}", .{filename}) catch return null;
    const file = std.Io.Dir.cwd().openFile(runtime.io(), path, .{}) catch |err| {
        log.warn("desktop_icons: opening '{s}' for its icon failed: {t} (no icon shown)", .{ filename, err });
        return null;
    };
    defer file.close(runtime.io());
    return extractExeIconBase64FromFile(allocator, file);
}

test "encodeIcoBase64 matches full-buffer base64 across payload remainders" {
    const group_entry = [8]u8{ 32, 32, 0, 0, 1, 0, 32, 0 };
    const lengths = [_]usize{ 0, 1, 2, 3, 4, 5, 17, 100 };
    var payload: [100]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 37 + 11);

    for (lengths) |n| {
        const streamed = pe_icon.encodeIcoBase64(std.testing.allocator, &group_entry, payload[0..n]).?;
        defer std.testing.allocator.free(streamed);

        // Reference: concatenate header + payload then encode in one call.
        var ico: [22 + 100]u8 = undefined;
        ico[0..6].* = .{ 0, 0, 1, 0, 1, 0 };
        ico[6..14].* = group_entry;
        std.mem.writeInt(u32, ico[14..18], @intCast(n), .little);
        std.mem.writeInt(u32, ico[18..22], 22, .little);
        @memcpy(ico[22 .. 22 + n], payload[0..n]);
        const enc = std.base64.standard.Encoder;
        const ref = try std.testing.allocator.alloc(u8, enc.calcSize(22 + n));
        defer std.testing.allocator.free(ref);
        _ = enc.encode(ref, ico[0 .. 22 + n]);

        try std.testing.expectEqualStrings(ref, streamed);
    }
}

test "partial PE resource read extracts the same icon as full-image parsing" {
    // Build a PE whose .rsrc sits past a 128 KiB gap (simulating a large .text).
    const rsrc_file_off: usize = 128 * 1024;
    const rsrc_rva: u32 = 0x40000;
    const rsrc_len: usize = 0x200;
    var image = try std.testing.allocator.alloc(u8, rsrc_file_off + rsrc_len);
    defer std.testing.allocator.free(image);
    @memset(image, 0);

    image[0] = 'M';
    image[1] = 'Z';
    std.mem.writeInt(u32, image[0x3C..0x40], 64, .little);
    image[64..68].* = .{ 'P', 'E', 0, 0 };
    std.mem.writeInt(u16, image[68 + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, image[68 + 16 ..][0..2], 224, .little);
    std.mem.writeInt(u32, image[200..204], rsrc_rva, .little);
    std.mem.writeInt(u32, image[204..208], rsrc_len, .little);
    // Section 0 (.rsrc) at offset 312
    std.mem.writeInt(u32, image[312 + 8 ..][0..4], rsrc_len, .little);
    std.mem.writeInt(u32, image[312 + 12 ..][0..4], rsrc_rva, .little);
    std.mem.writeInt(u32, image[312 + 16 ..][0..4], rsrc_len, .little);
    std.mem.writeInt(u32, image[312 + 20 ..][0..4], rsrc_file_off, .little);

    const sub: u32 = 0x80000000;
    const r = image[rsrc_file_off..];
    std.mem.writeInt(u16, r[14..16], 2, .little);
    std.mem.writeInt(u32, r[16..20], 3, .little);
    std.mem.writeInt(u32, r[20..24], sub | 32, .little);
    std.mem.writeInt(u32, r[24..28], 14, .little);
    std.mem.writeInt(u32, r[28..32], sub | 80, .little);
    std.mem.writeInt(u16, r[32 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[48..52], 1, .little);
    std.mem.writeInt(u32, r[52..56], sub | 56, .little);
    std.mem.writeInt(u16, r[56 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[72..76], 0x409, .little);
    std.mem.writeInt(u32, r[76..80], 128, .little);
    std.mem.writeInt(u16, r[80 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[96..100], 1, .little);
    std.mem.writeInt(u32, r[100..104], sub | 104, .little);
    std.mem.writeInt(u16, r[104 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, r[120..124], 0x409, .little);
    std.mem.writeInt(u32, r[124..128], 144, .little);
    std.mem.writeInt(u32, r[128..132], rsrc_rva + 180, .little);
    std.mem.writeInt(u32, r[132..136], 8, .little);
    std.mem.writeInt(u32, r[144..148], rsrc_rva + 160, .little);
    std.mem.writeInt(u32, r[148..152], 20, .little);
    std.mem.writeInt(u16, r[160 + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, r[160 + 4 ..][0..2], 1, .little);
    r[160 + 6] = 16;
    r[160 + 7] = 16;
    std.mem.writeInt(u16, r[160 + 18 ..][0..2], 1, .little);
    r[180..188].* = .{ 0xDE, 0xAD, 0xBE, 0xEF, 1, 2, 3, 4 };

    const full_b64 = pe_icon.extractIconBase64(std.testing.allocator, image).?;
    defer std.testing.allocator.free(full_b64);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = runtime.io();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.exe", .data = image });
    const ro = try tmp.dir.openFile(io, "big.exe", .{});
    defer ro.close(io);
    const partial_b64 = extractExeIconBase64FromFile(std.testing.allocator, ro).?;
    defer std.testing.allocator.free(partial_b64);

    try std.testing.expectEqualStrings(full_b64, partial_b64);
}
