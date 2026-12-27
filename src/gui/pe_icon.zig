//! PE icon extraction for the desktop listing.
//!
//! `extractIconBase64` parses a raw PE image (untrusted `.exe` bytes from the
//! guest Desktop directory) and returns the first icon group re-encoded as a
//! base64 `.ICO`. Kept free of IO and renderer imports so the fuzz harness
//! can drive it from raw bytes, like `loader/icon_parser.zig`; the Desktop
//! scan and file read stay in `desktop_icons.zig`.

const std = @import("std");

/// Byte budget for the re-encoded `.ICO` this extractor hands the web UI.
/// It must match the loader icon cap (`loader/icon_parser.zig`
/// `max_icon_bytes`): the same icon group served through the guest loader
/// is refused past 64 KiB, so a desktop `.exe` must not re-encode a larger
/// RT_ICON past that budget before any allocation for it.
pub const max_desktop_icon_bytes: usize = 64 * 1024;

/// Maximum `.rsrc` section read when extracting a desktop icon by partial file
/// I/O. Bounds heap use on huge resource sections while covering ordinary PEs.
pub const max_rsrc_section_bytes: usize = 4 * 1024 * 1024;

/// File range of the PE section containing the `.rsrc` directory.
pub const RsrcLocation = struct {
    section_file_offset: u64,
    rsrc_offset_in_section: u32,
    read_len: u32,
    rsrc_rva: u32,
};

/// Parses PE DOS/COFF/Optional/section headers from `header_bytes` and locates
/// the section containing the resource directory without reading the full file.
pub fn locateResourceSection(header_bytes: []const u8) ?RsrcLocation {
    if (header_bytes.len < 64) return null;
    if (header_bytes[0] != 'M' or header_bytes[1] != 'Z') return null;

    const pe_offset = std.mem.readInt(u32, header_bytes[0x3C..0x40], .little);
    if (@as(u64, pe_offset) + 4 > header_bytes.len) return null;
    if (header_bytes[pe_offset] != 'P' or header_bytes[pe_offset + 1] != 'E' or
        header_bytes[pe_offset + 2] != 0 or header_bytes[pe_offset + 3] != 0) return null;

    const coff_start = std.math.add(u32, pe_offset, 4) catch return null;
    if (@as(u64, coff_start) + 20 > header_bytes.len) return null;
    const num_sections = std.mem.readInt(u16, header_bytes[coff_start + 2 ..][0..2], .little);
    const optional_header_size = std.mem.readInt(u16, header_bytes[coff_start + 16 ..][0..2], .little);

    const opt_start = std.math.add(u32, coff_start, 20) catch return null;
    if (@as(u64, opt_start) + optional_header_size > header_bytes.len) return null;

    // Data directories start at offset 96 in PE32 optional header; resource table is index 2.
    const rsrc_rva_offset = @as(u64, opt_start) + 96 + 2 * 8;
    if (rsrc_rva_offset + 8 > header_bytes.len) return null;
    const rsrc_off_usize: usize = @intCast(rsrc_rva_offset);
    const rsrc_rva = std.mem.readInt(u32, header_bytes[rsrc_off_usize..][0..4], .little);
    const rsrc_size = std.mem.readInt(u32, header_bytes[rsrc_off_usize + 4 ..][0..4], .little);
    if (rsrc_rva == 0 or rsrc_size == 0) return null;

    const section_start: u64 = @as(u64, opt_start) + optional_header_size;
    for (0..num_sections) |i| {
        const s_u64 = section_start + @as(u64, i) * 40;
        if (s_u64 + 40 > header_bytes.len) break;
        const s: usize = @intCast(s_u64);
        const s_vsize = std.mem.readInt(u32, header_bytes[s + 8 ..][0..4], .little);
        const s_rva = std.mem.readInt(u32, header_bytes[s + 12 ..][0..4], .little);
        const s_raw_size = std.mem.readInt(u32, header_bytes[s + 16 ..][0..4], .little);
        const s_raw = std.mem.readInt(u32, header_bytes[s + 20 ..][0..4], .little);
        if (rsrc_rva >= s_rva and @as(u64, rsrc_rva) - s_rva < s_vsize) {
            const delta: u32 = rsrc_rva - s_rva;
            const rsrc_file_offset = std.math.add(u32, s_raw, delta) catch return null;
            if (rsrc_file_offset == 0) return null;
            const span = @max(s_raw_size, std.math.add(u32, delta, rsrc_size) catch rsrc_size);
            if (span == 0) return null;
            return .{
                .section_file_offset = s_raw,
                .rsrc_offset_in_section = delta,
                .read_len = span,
                .rsrc_rva = rsrc_rva,
            };
        }
    }
    return null;
}

/// Extracts the first icon group from an already-read `.rsrc` section slice.
pub fn extractIconBase64FromRsrc(
    allocator: std.mem.Allocator,
    rsrc_section: []const u8,
    rsrc_offset_in_section: u32,
    rsrc_rva: u32,
) ?[]const u8 {
    return parseResourceDirForIcon(allocator, rsrc_section, rsrc_offset_in_section, rsrc_rva);
}

/// Parse PE data in memory and extract the first icon group as a base64-encoded .ICO file.
/// Returns null for any malformed or icon-less image; callers ignore null.
pub fn extractIconBase64(allocator: std.mem.Allocator, data: []const u8) ?[]const u8 {
    const loc = locateResourceSection(data) orelse return null;
    const rsrc_file_offset = std.math.add(u32, @intCast(loc.section_file_offset), loc.rsrc_offset_in_section) catch return null;
    // Parse the resource directory tree to find RT_GROUP_ICON (type 14)
    return parseResourceDirForIcon(allocator, data, rsrc_file_offset, loc.rsrc_rva);
}

fn parseResourceDirForIcon(allocator: std.mem.Allocator, data: []const u8, rsrc_offset: u32, rsrc_rva: u32) ?[]const u8 {
    if (@as(u64, rsrc_offset) + 16 > data.len) return null;

    const num_named = std.mem.readInt(u16, data[rsrc_offset + 12 ..][0..2], .little);
    const num_id = std.mem.readInt(u16, data[rsrc_offset + 14 ..][0..2], .little);

    var entry_offset = rsrc_offset + 16;

    // Skip named entries, then look for RT_GROUP_ICON (14) and RT_ICON (3)
    entry_offset += @as(u32, num_named) * 8;

    var group_dir: ?u32 = null;
    var icon_dir: ?u32 = null;

    for (0..num_id) |_| {
        if (entry_offset + 8 > data.len) break;
        const id = std.mem.readInt(u32, data[entry_offset..][0..4], .little);
        const offset_or_dir = std.mem.readInt(u32, data[entry_offset + 4 ..][0..4], .little);

        if (id == 14) group_dir = offset_or_dir; // RT_GROUP_ICON
        if (id == 3) icon_dir = offset_or_dir; // RT_ICON
        entry_offset += 8;
    }

    // Navigate: type dir → first name/id → first language → data entry
    const group_data = firstResourceData(data, (group_dir orelse return null) | subdirectory, rsrc_offset, rsrc_rva) orelse return null;

    if (group_data.len < 20) return null;
    const id_type = std.mem.readInt(u16, group_data[2..4], .little);
    if (id_type != 1) return null;

    const nId = std.mem.readInt(u16, group_data[18..20], .little);

    const icon_data = getResourceDataById(data, icon_dir orelse return null, rsrc_offset, rsrc_rva, nId) orelse return null;

    // Refuse before any re-encode allocation: a desktop `.exe` is outside
    // the build, and its RT_ICON size is a file field. The re-encoded
    // .ICO is 22 header bytes plus this payload, so charge both here.
    if (@as(u64, icon_data.len) + 22 > max_desktop_icon_bytes) return null;

    // One-image .ICO: ICONDIR (6B) + ICONDIRENTRY (16B) + payload, streamed
    // directly into base64 without allocating an intermediate ICO copy.
    return encodeIcoBase64(allocator, group_data[6..14], icon_data);
}

/// Encodes a 22-byte single-image ICO header plus `icon_data` directly into one
/// base64 allocation (21 bytes of header = 28 base64 chars, then 1 bridge byte
/// paired with up to 2 payload bytes, then the rest of `icon_data`).
pub fn encodeIcoBase64(allocator: std.mem.Allocator, group_entry_8: *const [8]u8, icon_data: []const u8) ?[]const u8 {
    if (@as(u64, icon_data.len) + 22 > max_desktop_icon_bytes) return null;
    var hdr: [22]u8 = undefined;
    hdr[0..6].* = .{ 0, 0, 1, 0, 1, 0 };
    hdr[6..14].* = group_entry_8.*;
    std.mem.writeInt(u32, hdr[14..18], @intCast(icon_data.len), .little);
    std.mem.writeInt(u32, hdr[18..22], 22, .little); // data offset

    const b64_encoder = std.base64.standard.Encoder;
    const b64_buf = allocator.alloc(u8, b64_encoder.calcSize(22 + icon_data.len)) catch return null;
    _ = b64_encoder.encode(b64_buf[0..28], hdr[0..21]);
    if (icon_data.len == 0) {
        _ = b64_encoder.encode(b64_buf[28..32], hdr[21..22]);
    } else if (icon_data.len == 1) {
        const pair = [2]u8{ hdr[21], icon_data[0] };
        _ = b64_encoder.encode(b64_buf[28..32], &pair);
    } else {
        const triple = [3]u8{ hdr[21], icon_data[0], icon_data[1] };
        _ = b64_encoder.encode(b64_buf[28..32], &triple);
        _ = b64_encoder.encode(b64_buf[32..], icon_data[2..]);
    }
    return b64_buf;
}

/// Resolve a directory entry's high-bit-cleared offset as a data entry and
/// return the bytes it points at.
fn resourceDataAt(data: []const u8, data_entry: u32, rsrc_base: u32, rsrc_rva: u32) ?[]const u8 {
    if (@as(u64, data_entry) + 16 > data.len) return null;
    const data_rva = std.mem.readInt(u32, data[data_entry..][0..4], .little);
    const data_size = std.mem.readInt(u32, data[data_entry + 4 ..][0..4], .little);
    const file_offset = @as(i64, data_rva) - @as(i64, rsrc_rva) + @as(i64, rsrc_base);
    if (file_offset < 0) return null;
    const off: usize = @intCast(file_offset);
    if (@as(u64, off) + data_size > data.len) return null;
    return data[off..][0..data_size];
}

/// Set in a directory entry's offset when it names another directory, not data.
const subdirectory: u32 = 0x80000000;

/// The data a directory entry's offset leads to, by way of the first entry of
/// each directory. A resource directory nests three levels (type, name,
/// language); an offset that points back at an ancestor directory would
/// otherwise recurse without consuming input, so the walk is a loop bounded by
/// a depth that exceeds any well-formed nesting.
fn firstResourceData(data: []const u8, entry_offset: u32, rsrc_base: u32, rsrc_rva: u32) ?[]const u8 {
    var next = entry_offset;
    for (0..5) |_| {
        const at = std.math.add(u32, rsrc_base, next & ~subdirectory) catch return null;
        if (next & subdirectory == 0) return resourceDataAt(data, at, rsrc_base, rsrc_rva);
        if (@as(u64, at) + 24 > data.len) return null;
        // No named entry and none with an id.
        if (std.mem.readInt(u32, data[at + 12 ..][0..4], .little) == 0) return null;
        next = std.mem.readInt(u32, data[at + 20 ..][0..4], .little);
    }
    return null;
}

/// Find a specific resource ID in the resource directory an entry's offset names
/// and return its data
fn getResourceDataById(data: []const u8, dir_entry: u32, rsrc_base: u32, rsrc_rva: u32, target_id: u16) ?[]const u8 {
    const dir_offset = std.math.add(u32, rsrc_base, dir_entry & ~subdirectory) catch return null;
    if (@as(u64, dir_offset) + 16 > data.len) return null;
    const num_named = std.mem.readInt(u16, data[dir_offset + 12 ..][0..2], .little);
    const num_id = std.mem.readInt(u16, data[dir_offset + 14 ..][0..2], .little);

    var entry = dir_offset + 16 + @as(u32, num_named) * 8;
    for (0..num_id) |_| {
        if (@as(u64, entry) + 8 > data.len) break;
        if (std.mem.readInt(u32, data[entry..][0..4], .little) == target_id) {
            return firstResourceData(data, std.mem.readInt(u32, data[entry + 4 ..][0..4], .little), rsrc_base, rsrc_rva);
        }
        entry += 8;
    }
    return null;
}
