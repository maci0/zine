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

/// Parse PE data in memory and extract the first icon group as a base64-encoded .ICO file.
/// Returns null for any malformed or icon-less image; callers ignore null.
pub fn extractIconBase64(allocator: std.mem.Allocator, data: []const u8) ?[]const u8 {
    if (data.len < 64) return null;
    if (data[0] != 'M' or data[1] != 'Z') return null;

    const pe_offset = std.mem.readInt(u32, data[0x3C..0x40], .little);
    if (@as(u64, pe_offset) + 4 > data.len) return null;
    if (data[pe_offset] != 'P' or data[pe_offset + 1] != 'E' or data[pe_offset + 2] != 0 or data[pe_offset + 3] != 0) return null;

    const coff_start = std.math.add(u32, pe_offset, 4) catch return null;
    if (@as(u64, coff_start) + 20 > data.len) return null;
    const num_sections = std.mem.readInt(u16, data[coff_start + 2 ..][0..2], .little);
    const optional_header_size = std.mem.readInt(u16, data[coff_start + 16 ..][0..2], .little);

    const opt_start = coff_start + 20;
    if (opt_start + optional_header_size > data.len) return null;

    // Data directories start at offset 96 in PE32 optional header; resource table is index 2.
    const rsrc_rva_offset = opt_start + 96 + 2 * 8;
    if (rsrc_rva_offset + 8 > data.len) return null;
    const rsrc_rva = std.mem.readInt(u32, data[rsrc_rva_offset..][0..4], .little);
    const rsrc_size = std.mem.readInt(u32, data[rsrc_rva_offset + 4 ..][0..4], .little);
    if (rsrc_rva == 0 or rsrc_size == 0) return null;

    const section_start = opt_start + optional_header_size;
    var rsrc_file_offset: u32 = 0;

    for (0..num_sections) |i| {
        const s = section_start + i * 40;
        if (@as(u64, s) + 40 > data.len) break;
        const s_rva = std.mem.readInt(u32, data[s + 12 ..][0..4], .little);
        const s_size = std.mem.readInt(u32, data[s + 8 ..][0..4], .little);
        const s_raw = std.mem.readInt(u32, data[s + 20 ..][0..4], .little);
        if (rsrc_rva >= s_rva and @as(u64, rsrc_rva) - s_rva < s_size) {
            rsrc_file_offset = std.math.add(u32, s_raw, rsrc_rva - s_rva) catch return null;
            break;
        }
    }
    if (rsrc_file_offset == 0) return null;

    // Now parse the resource directory tree to find RT_GROUP_ICON (type 14)
    return parseResourceDirForIcon(allocator, data, rsrc_file_offset, rsrc_rva);
}

fn parseResourceDirForIcon(allocator: std.mem.Allocator, data: []const u8, rsrc_offset: u32, rsrc_rva: u32) ?[]const u8 {
    if (@as(u64, rsrc_offset) + 16 > data.len) return null;

    const num_named = std.mem.readInt(u16, data[rsrc_offset + 12 ..][0..2], .little);
    const num_id = std.mem.readInt(u16, data[rsrc_offset + 14 ..][0..2], .little);

    var entry_offset = rsrc_offset + 16;

    // Skip named entries, then look for RT_GROUP_ICON (14) and RT_ICON (3)
    entry_offset += @as(u32, num_named) * 8;

    var group_icon_offset: u32 = 0;
    var icon_dir_offset: u32 = 0;

    for (0..num_id) |_| {
        if (entry_offset + 8 > data.len) break;
        const id = std.mem.readInt(u32, data[entry_offset..][0..4], .little);
        const offset_or_dir = std.mem.readInt(u32, data[entry_offset + 4 ..][0..4], .little);

        if (id == 14) { // RT_GROUP_ICON
            group_icon_offset = std.math.add(u32, rsrc_offset, offset_or_dir & 0x7FFFFFFF) catch return null;
        } else if (id == 3) { // RT_ICON
            icon_dir_offset = std.math.add(u32, rsrc_offset, offset_or_dir & 0x7FFFFFFF) catch return null;
        }
        entry_offset += 8;
    }

    if (group_icon_offset == 0) return null;

    // Navigate: type dir → first name/id → first language → data entry
    const group_data = getFirstResourceData(data, group_icon_offset, rsrc_offset, rsrc_rva) orelse return null;

    if (group_data.len < 20) return null;
    const id_type = std.mem.readInt(u16, group_data[2..4], .little);
    if (id_type != 1) return null;

    const bWidth = group_data[6];
    const bHeight = group_data[7];
    const bColorCount = group_data[8];
    const bReserved = group_data[9];
    const wPlanes = std.mem.readInt(u16, group_data[10..12], .little);
    const wBitCount = std.mem.readInt(u16, group_data[12..14], .little);
    const dwBytesInRes = std.mem.readInt(u32, group_data[14..18], .little);
    const nId = std.mem.readInt(u16, group_data[18..20], .little);

    if (icon_dir_offset == 0) return null;
    const icon_data = getResourceDataById(data, icon_dir_offset, rsrc_offset, rsrc_rva, nId) orelse return null;
    _ = dwBytesInRes;

    // Refuse before any re-encode allocation: a desktop `.exe` is outside
    // the build, and its RT_ICON size is a file field. The re-encoded
    // .ICO is 22 header bytes plus this payload, so charge both here.
    if (@as(u64, icon_data.len) + 22 > max_desktop_icon_bytes) return null;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const writer = &aw.writer;
    writer.writeInt(u16, 0, .little) catch return null;
    writer.writeInt(u16, 1, .little) catch return null;
    writer.writeInt(u16, 1, .little) catch return null;
    writer.writeByte(bWidth) catch return null;
    writer.writeByte(bHeight) catch return null;
    writer.writeByte(bColorCount) catch return null;
    writer.writeByte(bReserved) catch return null;
    writer.writeInt(u16, wPlanes, .little) catch return null;
    writer.writeInt(u16, wBitCount, .little) catch return null;
    writer.writeInt(u32, @intCast(icon_data.len), .little) catch return null;
    writer.writeInt(u32, 22, .little) catch return null; // data offset
    writer.writeAll(icon_data) catch return null;

    const ico_bytes = writer.buffer[0..writer.end];

    const b64_encoder = std.base64.standard.Encoder;
    const b64_len = b64_encoder.calcSize(ico_bytes.len);
    const b64_buf = allocator.alloc(u8, b64_len) catch return null;
    _ = b64_encoder.encode(b64_buf, ico_bytes);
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

/// Navigate a resource directory (type → first ID → first language) to get data.
/// A resource directory nests three levels (type, name, language); a
/// sub_offset that points back at an ancestor directory would otherwise
/// recurse without consuming input, so the walk is a loop bounded by a
/// depth that exceeds any well-formed nesting.
fn getFirstResourceData(data: []const u8, dir_offset: u32, rsrc_base: u32, rsrc_rva: u32) ?[]const u8 {
    var offset = dir_offset;
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        if (@as(u64, offset) + 16 > data.len) return null;
        const num_named = std.mem.readInt(u16, data[offset + 12 ..][0..2], .little);
        const num_id = std.mem.readInt(u16, data[offset + 14 ..][0..2], .little);
        const total = @as(u32, num_named) + @as(u32, num_id);
        if (total == 0) return null;

        const first_entry = offset + 16;
        if (@as(u64, first_entry) + 8 > data.len) return null;
        const sub_offset = std.mem.readInt(u32, data[first_entry + 4 ..][0..4], .little);

        if ((sub_offset & 0x80000000) != 0) {
            offset = std.math.add(u32, rsrc_base, sub_offset & 0x7FFFFFFF) catch return null;
        } else {
            const entry = std.math.add(u32, rsrc_base, sub_offset) catch return null;
            return resourceDataAt(data, entry, rsrc_base, rsrc_rva);
        }
    }
    return null;
}

/// Find a specific resource ID in a resource directory and return its data
fn getResourceDataById(data: []const u8, dir_offset: u32, rsrc_base: u32, rsrc_rva: u32, target_id: u16) ?[]const u8 {
    if (@as(u64, dir_offset) + 16 > data.len) return null;
    const num_named = std.mem.readInt(u16, data[dir_offset + 12 ..][0..2], .little);
    const num_id = std.mem.readInt(u16, data[dir_offset + 14 ..][0..2], .little);

    var entry = dir_offset + 16 + @as(u32, num_named) * 8;
    for (0..num_id) |_| {
        if (@as(u64, entry) + 8 > data.len) break;
        const id = std.mem.readInt(u32, data[entry..][0..4], .little);
        const sub_offset = std.mem.readInt(u32, data[entry + 4 ..][0..4], .little);

        if (id == target_id) {
            if ((sub_offset & 0x80000000) != 0) {
                const sub_dir = std.math.add(u32, rsrc_base, sub_offset & 0x7FFFFFFF) catch return null;
                return getFirstResourceData(data, sub_dir, rsrc_base, rsrc_rva);
            } else {
                const at = std.math.add(u32, rsrc_base, sub_offset) catch return null;
                return resourceDataAt(data, at, rsrc_base, rsrc_rva);
            }
        }
        entry += 8;
    }
    return null;
}
