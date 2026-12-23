//! PE icon resource parser.
//!
//! This module provides functions to extract icon resources from PE files
//! and convert them to ICO format or base64-encoded strings for the UI.

const std = @import("std");
const Module = @import("module.zig").Module;
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const res = @import("../pe_resources.zig");

/// Extracts an icon resource from a PE module and returns it as a base64-encoded JSON message.
/// If icon_group_id is null, the first available icon group is used.
pub fn parseIconResource(allocator: std.mem.Allocator, module: *Module, icon_group_id: ?u32) !?[]const u8 {
    const group_data = if (icon_group_id) |id|
        module.getResource(res.RT_GROUP_ICON, id)
    else
        module.getFirstResource(res.RT_GROUP_ICON);

    if (group_data) |data| {
        const icon_data = module.getResource(res.RT_ICON, groupIconId(data) orelse return null) orelse return null;
        return parseIconData(allocator, data, icon_data);
    }

    if (trace.enable_tracing) trace.print("ICON PARSER: Failed to extract icon\n", .{});
    return null;
}

/// The first icon's resource ID, read from a raw RT_GROUP_ICON blob. Returns
/// null when the group header is malformed, names no images, or is too short
/// to hold the one entry the parser reads.
fn groupIconId(data: []const u8) ?u16 {
    if (data.len < group_dir_len) return null;
    const id_reserved = std.mem.readInt(u16, data[0..2], .little);
    const id_type = std.mem.readInt(u16, data[2..4], .little);
    const id_count = std.mem.readInt(u16, data[4..6], .little);
    if (id_reserved != 0 or id_type != 1 or id_count == 0) return null;
    return std.mem.readInt(u16, data[entry_offset + 12 ..][0..2], .little);
}

/// Bytes a group directory must have for the first entry to be readable:
/// 6-byte header plus one 14-byte ICONDIRENTRY.
const group_dir_len = 6 + 14;

/// Cap on the decoded ICO handed to the UI. The FLTK backend already
/// refuses a base64 payload decoding past 64 KiB (`processIconJson`);
/// without the same bound here, every icon-bearing PE made the parser
/// allocate the whole RT_ICON blob plus its base64 form before that
/// refusal, on the guest thread at startup. Refusing at the parser --
/// charged on the source length, before either allocation -- lets both
/// backends share one limit.
pub const max_icon_bytes: usize = 64 * 1024;
const entry_offset = 6;

/// Parses a raw RT_GROUP_ICON directory together with the RT_ICON blob it
/// points at, and returns the ICO payload as a base64 JSON message. Both
/// slices come from the PE resource directory and are untrusted.
pub fn parseIconData(allocator: std.mem.Allocator, data: []const u8, icon_data: []const u8) !?[]const u8 {
    _ = groupIconId(data) orelse return null;

    // The first icon entry from the group
    const entry = data[entry_offset..group_dir_len];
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

test "parseIconData refuses an RT_ICON payload past the cap before allocating" {
    const group = [_]u8{ 0, 0, 1, 0, 1, 0, 32, 32, 0, 0, 1, 0, 32, 0, 0xFF, 0xFF, 0xFF, 0xFF, 1, 0 };
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, max_icon_bytes);
    defer alloc.free(big);
    @memset(big, 0xAB);
    try std.testing.expect((try parseIconData(alloc, &group, big)) == null);
    // A well-formed small icon still round-trips.
    const small = [_]u8{ 1, 2, 3, 4 };
    const json = (try parseIconData(alloc, &group, &small)).?;
    defer alloc.free(json);
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"type\":\"set_icon\""));
}
