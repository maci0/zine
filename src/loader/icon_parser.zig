//! PE icon resource parser.
//!
//! This module provides functions to extract icon resources from PE files
//! and convert them to ICO format or base64-encoded strings for the UI.

const std = @import("std");
const Module = @import("module.zig").Module;
const ResourceKey = @import("module.zig").ResourceKey;
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const res = @import("../pe_resources.zig");

/// Extracts an icon resource from a PE module and returns it as a base64-encoded JSON message.
/// Without a group, the first one is used.
pub fn parseIconResource(allocator: std.mem.Allocator, module: *Module, icon_group: ?ResourceKey) !?[]const u8 {
    const group_data = if (icon_group) |key|
        module.getResourceByKeys(.{ .id = res.RT_GROUP_ICON }, key)
    else
        module.getFirstResource(res.RT_GROUP_ICON);

    if (group_data) |data| {
        const entry = groupImage(data, 32) orelse return null;
        const icon_data = module.getResource(res.RT_ICON, std.mem.readInt(u16, entry[12..14], .little)) orelse return null;
        return parseIconData(allocator, data, icon_data);
    }

    if (trace.enable_tracing) trace.print("ICON PARSER: Failed to extract icon\n", .{});
    return null;
}

/// The entry of the image to show from a raw RT_GROUP_ICON or RT_GROUP_CURSOR blob: `width` pixels
/// wide if there is one, else a wider one, and of those the first with the most
/// colors. Null when the header is malformed or no entry is whole.
pub fn groupImage(data: []const u8, width: u16) ?*const [14]u8 {
    if (data.len < entry_offset) return null;
    const id_reserved = std.mem.readInt(u16, data[0..2], .little);
    const id_type = std.mem.readInt(u16, data[2..4], .little);
    const id_count = std.mem.readInt(u16, data[4..6], .little);
    if (id_reserved != 0 or (id_type != 1 and id_type != 2)) return null;
    var best: ?*const [14]u8 = null;
    var best_score: u32 = 0;
    for (0..@min(id_count, (data.len - entry_offset) / 14)) |i| {
        const entry = data[entry_offset + i * 14 ..][0..14];
        const entry_width: u16 = if (entry[0] == 0) 256 else entry[0];
        const size_score: u32 = if (entry_width == width) 3 else if (entry_width > width) 2 else 1;
        const score = size_score << 16 | std.mem.readInt(u16, entry[6..8], .little);
        if (score <= best_score) continue;
        best = entry;
        best_score = score;
    }
    return best;
}

/// Cap on the decoded ICO handed to the UI. The FLTK backend already
/// refuses a base64 payload decoding past 64 KiB (`processIconJson`);
/// refusing here too, on the source length, avoids allocating the RT_ICON blob
/// and its base64 form first, and gives both backends one limit.
pub const max_icon_bytes: usize = 64 * 1024;
const entry_offset = 6;

/// Parses a raw RT_GROUP_ICON directory together with the RT_ICON blob it
/// points at, and returns the ICO payload as a base64 JSON message. Both
/// slices come from the PE resource directory and are untrusted.
pub fn parseIconData(allocator: std.mem.Allocator, data: []const u8, icon_data: []const u8) !?[]const u8 {
    const entry = groupImage(data, 32) orelse return null;
    const dwBytesInRes = std.mem.readInt(u32, entry[8..12], .little);

    if (icon_data.len != dwBytesInRes) {
        log.warn("Icon data length mismatch: expected {}, got {}", .{ dwBytesInRes, icon_data.len });
        // Size mismatch is common with compressed icons; proceed with actual data length
    }
    if (icon_data.len > max_icon_bytes - 22) {
        log.warn("Icon payload {d} bytes past the {d}-byte cap; refusing", .{ icon_data.len, max_icon_bytes });
        return null;
    }

    // Build 22-byte ICO header on the stack and base64-encode straight into
    // the final JSON buffer (1 allocation instead of 3 full payload copies).
    var hdr: [22]u8 = undefined;
    hdr[0..6].* = .{ 0, 0, 1, 0, 1, 0 }; // reserved, type = icon, one image
    // Width, height, colour count, reserved, planes and bit count carry over.
    hdr[6..14].* = entry[0..8].*;
    std.mem.writeInt(u32, hdr[14..18], @intCast(icon_data.len), .little);
    std.mem.writeInt(u32, hdr[18..22], 22, .little);

    const prefix = "{\"type\":\"set_icon\",\"base64\":\"";
    const suffix = "\"}";
    const b64_encoder = std.base64.standard.Encoder;
    const ico_len = hdr.len + icon_data.len;
    const b64_len = b64_encoder.calcSize(ico_len);

    const json_str = try allocator.alloc(u8, prefix.len + b64_len + suffix.len);
    @memcpy(json_str[0..prefix.len], prefix);
    const b64_dst = json_str[prefix.len .. prefix.len + b64_len];
    // The header and the first 2 payload bytes are 24 bytes, a multiple of 3,
    // so they encode without padding and the rest encodes on its own.
    const head_payload: usize = @min(icon_data.len, 2);
    var head: [24]u8 = undefined;
    head[0..22].* = hdr;
    @memcpy(head[22..][0..head_payload], icon_data[0..head_payload]);
    const head_b64_len = b64_encoder.calcSize(22 + head_payload);
    _ = b64_encoder.encode(b64_dst[0..head_b64_len], head[0 .. 22 + head_payload]);
    _ = b64_encoder.encode(b64_dst[head_b64_len..], icon_data[head_payload..]);
    @memcpy(json_str[prefix.len + b64_len ..], suffix);

    if (trace.enable_tracing) trace.print("ICON PARSER: Successfully extracted icon and encoded to base64\n", .{});
    return json_str;
}

/// Pixels from the top row down: red, green, blue, and how opaque.
pub const Image = struct { width: u16, height: u16, rgba: []u8 };

/// Decodes a raw RT_ICON blob: a DIB whose height counts its colors and, after
/// them, a mask of a bit per pixel. Null for one that is cut short, is larger than
/// 256 pixels, or is RLE, 16bpp or PNG. The blob is untrusted.
pub fn decodeImage(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?Image {
    const header_len = 40;
    if (data.len < header_len) return null;
    const width = std.mem.readInt(u32, data[4..8], .little);
    const height = std.mem.readInt(u32, data[8..12], .little) / 2;
    const bits: usize = std.mem.readInt(u16, data[14..16], .little);
    const colors_used = std.mem.readInt(u32, data[32..36], .little);
    if (std.mem.readInt(u32, data[0..4], .little) != header_len or std.mem.readInt(u32, data[16..20], .little) != 0) return null;
    if (width == 0 or width > 256 or height == 0 or height > 256) return null;
    const colors: usize = switch (bits) {
        1, 4, 8 => if (colors_used > 0 and colors_used <= 256) colors_used else @as(usize, 1) << @intCast(bits),
        24, 32 => if (colors_used <= 256) colors_used else return null,
        else => return null,
    };
    const row = (width * bits + 31) / 32 * 4;
    const mask_row = (width + 31) / 32 * 4;
    const pixels_at = header_len + colors * 4;
    const mask_at = pixels_at + row * height;
    if (data.len < mask_at) return null;
    const mask: ?[]const u8 = if (data.len - mask_at >= mask_row * height) data[mask_at..] else null;

    const rgba = try allocator.alloc(u8, width * height * 4);
    var translucent = false;
    for (0..height) |y| {
        const from = data[pixels_at + row * (height - 1 - y) ..][0..row];
        for (0..width) |x| {
            const pixel: [4]u8 = switch (bits) {
                24 => .{ from[x * 3], from[x * 3 + 1], from[x * 3 + 2], 0 },
                32 => from[x * 4 ..][0..4].*,
                else => indexed: {
                    const shift: u3 = @intCast(8 - bits - x * bits % 8);
                    const index = @as(usize, from[x * bits / 8] >> shift) & ((@as(usize, 1) << @intCast(bits)) - 1);
                    break :indexed if (index < colors) data[header_len + index * 4 ..][0..4].* else .{ 0, 0, 0, 0 };
                },
            };
            translucent = translucent or (bits == 32 and pixel[3] != 0);
            rgba[(y * width + x) * 4 ..][0..4].* = .{ pixel[2], pixel[1], pixel[0], pixel[3] };
        }
    }
    // Without an alpha channel in use, the mask has a 1 where nothing is drawn.
    if (!translucent) for (0..height) |y| for (0..width) |x| {
        const clear = if (mask) |m| m[mask_row * (height - 1 - y) + x / 8] >> @intCast(7 - x % 8) & 1 != 0 else false;
        rgba[(y * width + x) * 4 + 3] = if (clear) 0 else 255;
    };
    return .{ .width = @intCast(width), .height = @intCast(height), .rgba = rgba };
}

/// `hot` is the pixel that points, which may be outside of the image.
pub const Cursor = struct { image: Image, hot: [2]u16 };

/// Decodes a raw RT_CURSOR blob: the point and what `decodeImage` reads. A pixel that
/// would invert the screen is black. The blob is untrusted.
pub fn decodeCursor(allocator: std.mem.Allocator, data: []const u8) error{OutOfMemory}!?Cursor {
    if (data.len < 4) return null;
    const image = try decodeImage(allocator, data[4..]) orelse return null;
    // Those with an alpha channel have no such pixels.
    if (std.mem.readInt(u16, data[18..20], .little) != 32) for (0..image.rgba.len / 4) |i| {
        const pixel = image.rgba[i * 4 ..][0..4];
        if (pixel[3] == 0 and (pixel[0] | pixel[1] | pixel[2]) != 0) pixel.* = .{ 0, 0, 0, 255 };
    };
    return .{ .image = image, .hot = .{ std.mem.readInt(u16, data[0..2], .little), std.mem.readInt(u16, data[2..4], .little) } };
}

test "decodeCursor reads the point, and inverted pixels as black" {
    const alloc = std.testing.allocator;
    var data: [4 + 40 + 8 + 4 + 4]u8 = @splat(0);
    data[0] = 3;
    data[2] = 5;
    data[4] = 40;
    data[8] = 3; // three pixels wide
    data[12] = 2;
    data[18] = 1;
    data[48..51].* = .{ 255, 255, 255 };
    data[52] = 0b1010_0000;
    data[56] = 0b0110_0000;
    const cursor = (try decodeCursor(alloc, &data)).?;
    defer alloc.free(cursor.image.rgba);
    try std.testing.expectEqual([2]u16{ 3, 5 }, cursor.hot);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 255 }, cursor.image.rgba);
    try std.testing.expectEqual(null, try decodeCursor(alloc, data[0..3]));
}

test "decodeImage reads indexed colors, the mask and an alpha channel" {
    const alloc = std.testing.allocator;
    const header = struct {
        fn of(bits: u8) [40]u8 {
            var h: [40]u8 = @splat(0);
            h[0] = 40;
            h[4] = 2;
            h[8] = 2; // One row of colors, one of the mask.
            h[14] = bits;
            return h;
        }
    }.of;
    var table: [64]u8 = @splat(0);
    table[4..7].* = .{ 1, 2, 3 }; // blue, green, red
    const plain = header(4) ++ table ++ [_]u8{ 0x10, 0, 0, 0 } ++ [_]u8{ 0x40, 0, 0, 0 };
    const image = (try decodeImage(alloc, &plain)).?;
    defer alloc.free(image.rgba);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 255, 0, 0, 0, 0 }, image.rgba);
    const alpha = (try decodeImage(alloc, &(header(32) ++ [_]u8{ 1, 2, 3, 128, 9, 9, 9, 0 }))).?;
    defer alloc.free(alpha.rgba);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1, 128, 9, 9, 9, 0 }, alpha.rgba);
    try std.testing.expectEqual(null, try decodeImage(alloc, plain[0..107])); // The colors are cut off.
    try std.testing.expectEqual(null, try decodeImage(alloc, &header(16)));
}

test "parseIconData refuses an RT_ICON payload past the cap before allocating" {
    const group = [_]u8{ 0, 0, 1, 0, 1, 0, 32, 32, 0, 0, 1, 0, 32, 0, 0xFF, 0xFF, 0xFF, 0xFF, 1, 0 };
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, max_icon_bytes);
    defer alloc.free(big);
    @memset(big, 0xAB);
    try std.testing.expect((try parseIconData(alloc, &group, big)) == null);
    // A small one is taken.
    const small = [_]u8{ 1, 2, 3, 4 };
    const json = (try parseIconData(alloc, &group, &small)).?;
    defer alloc.free(json);
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"type\":\"set_icon\""));
}

test "the group image is 32 pixels wide with the most colors" {
    const small = [14]u8{ 16, 16, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 1, 0 };
    const plain = [14]u8{ 32, 32, 16, 0, 1, 0, 4, 0, 0, 0, 0, 0, 2, 0 };
    const rich = [14]u8{ 32, 32, 0, 0, 1, 0, 8, 0, 0, 0, 0, 0, 3, 0 };
    const large = [14]u8{ 0, 0, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 4, 0 };
    const header = [6]u8{ 0, 0, 1, 0, 4, 0 };
    const group = header ++ small ++ plain ++ rich ++ large;
    try std.testing.expectEqual(rich, groupImage(&group, 32).?.*);
    try std.testing.expectEqual(plain, groupImage(group[0 .. 6 + 2 * 14 + 13], 32).?.*); // The rest is cut off.
    try std.testing.expectEqual(large, groupImage(&(header ++ small ++ large), 32).?.*);
    try std.testing.expectEqual(small, groupImage(&group, 16).?.*);
    try std.testing.expectEqual(null, groupImage(group[0..19], 32));
}
