//! Fuzz harness for the desktop-listing PE icon extractor.
//!
//! One input is one raw PE image, the same bytes the Desktop scan hands to
//! `extractIconBase64` for every `.exe` it lists. Unlike the loader icon
//! parser (already fuzzed), this is a second hand-rolled PE + resource walk:
//! `e_lfanew`, COFF/section fields, the `.rsrc` data directory, and three
//! levels of resource-directory offsets all come from the file.

const std = @import("std");
const pe_icon = @import("../gui/pe_icon.zig");

const pe_off: usize = 64;
const coff_off = pe_off + 4;
const opt_off = coff_off + 20;
const opt_size: usize = 224; // PE32 optional header incl. data directories
const rsrc_dir_off = opt_off + 96 + 2 * 8;
const section_off = opt_off + opt_size;
const rsrc_rva: u32 = 0x1000;
const image_len = 4096;

/// Build a minimal PE whose `.rsrc` section holds one RT_ICON (id 1) and
/// one RT_GROUP_ICON (id 1, entry nId 1) resolving to a 4-byte payload, so
/// the extractor succeeds on the seed. Returned by value so the seed corpus
/// is a compile-time constant. Resource offsets are relative to the `.rsrc`
/// file offset (`0x400`), its RVA is `rsrc_rva`.
fn buildImage() [image_len]u8 {
    var buf = @as([image_len]u8, @splat(0));
    buf[0] = 'M';
    buf[1] = 'Z';
    std.mem.writeInt(u32, buf[0x3C..0x40], pe_off, .little);
    @memcpy(buf[pe_off..][0..4], "PE\x00\x00");
    std.mem.writeInt(u16, buf[coff_off + 2 ..][0..2], 1, .little); // sections
    std.mem.writeInt(u16, buf[coff_off + 16 ..][0..2], opt_size, .little);
    std.mem.writeInt(u32, buf[rsrc_dir_off..][0..4], rsrc_rva, .little);
    std.mem.writeInt(u32, buf[rsrc_dir_off + 4 ..][0..4], 0x400, .little);

    // One section covering the resource RVA, raw data at file offset 0x400.
    std.mem.writeInt(u32, buf[section_off + 8 ..][0..4], 0x400, .little); // VirtualSize
    std.mem.writeInt(u32, buf[section_off + 12 ..][0..4], rsrc_rva, .little); // VirtualAddress
    std.mem.writeInt(u32, buf[section_off + 16 ..][0..4], 0x400, .little); // SizeOfRawData
    std.mem.writeInt(u32, buf[section_off + 20 ..][0..4], 0x400, .little); // PointerToRawData

    const rsrc: usize = 0x400;
    const dir = struct {
        /// Directory with id entries `(id, target, is_dir)` at `off`.
        fn write(image: []u8, off: usize, entries: []const struct { u32, u32, bool }) void {
            std.mem.writeInt(u16, image[off + 14 ..][0..2], @intCast(entries.len), .little);
            for (entries, 0..) |e, i| {
                const at = off + 16 + i * 8;
                std.mem.writeInt(u32, image[at..][0..4], e[0], .little);
                std.mem.writeInt(u32, image[at + 4 ..][0..4], e[1] | @as(u32, @intFromBool(e[2])) << 31, .little);
            }
        }
    };

    // Root(0x00): RT_ICON(3)->id dir 0x40, RT_GROUP_ICON(14)->id dir 0x80.
    dir.write(&buf, rsrc, &.{ .{ 3, 0x40, true }, .{ 14, 0x80, true } });
    // Icon id dir(0x40): id 1 -> lang dir 0xC0. Group id dir(0x80): id 1 -> 0xE0.
    dir.write(&buf, rsrc + 0x40, &.{.{ 1, 0xC0, true }});
    dir.write(&buf, rsrc + 0x80, &.{.{ 1, 0xE0, true }});
    // Language dirs point at data entries 0x100 (icon) and 0x110 (group).
    dir.write(&buf, rsrc + 0xC0, &.{.{ 0x409, 0x100, false }});
    dir.write(&buf, rsrc + 0xE0, &.{.{ 0x409, 0x110, false }});
    // Data entries: RVA + size.
    std.mem.writeInt(u32, buf[rsrc + 0x100 ..][0..4], rsrc_rva + 0x120, .little);
    std.mem.writeInt(u32, buf[rsrc + 0x104 ..][0..4], 4, .little);
    std.mem.writeInt(u32, buf[rsrc + 0x110 ..][0..4], rsrc_rva + 0x130, .little);
    std.mem.writeInt(u32, buf[rsrc + 0x114 ..][0..4], 20, .little);
    // Icon payload, then GROUP_ICON: type 1, one 32x32 32bpp entry, nId 1.
    @memcpy(buf[rsrc + 0x120 ..][0..4], &[4]u8{ 0xDE, 0xAD, 0xBE, 0xEF });
    const grp = rsrc + 0x130;
    std.mem.writeInt(u16, buf[grp + 2 ..][0..2], 1, .little);
    std.mem.writeInt(u16, buf[grp + 4 ..][0..2], 1, .little);
    buf[grp + 6] = 32;
    buf[grp + 7] = 32;
    std.mem.writeInt(u16, buf[grp + 10 ..][0..2], 1, .little);
    std.mem.writeInt(u16, buf[grp + 12 ..][0..2], 32, .little);
    std.mem.writeInt(u32, buf[grp + 14 ..][0..4], 4, .little);
    std.mem.writeInt(u16, buf[grp + 18 ..][0..2], 1, .little);
    return buf;
}

const resolving = buildImage();

/// Seed corpus: the resolving image, the same image with a huge section
/// count, a `e_lfanew` pointing near `u32` overflow, images whose section
/// arithmetic wraps `u32`, and a bare MZ header.
const many_sections = blk: {
    var buf = resolving;
    std.mem.writeInt(u16, buf[coff_off + 2 ..][0..2], 0xFFFF, .little);
    break :blk buf;
};
const bad_lfanew = blk: {
    var buf = resolving;
    std.mem.writeInt(u32, buf[0x3C..0x40], 0xFFFF_FFF0, .little);
    break :blk buf;
};
/// Section raw pointer near the top of the address space: mapping the
/// resource RVA (16 bytes into the section) onto it overflows `u32`.
const raw_wraps = blk: {
    var buf = resolving;
    std.mem.writeInt(u32, buf[section_off + 20 ..][0..4], 0xFFFF_FFF0, .little);
    std.mem.writeInt(u32, buf[rsrc_dir_off..][0..4], rsrc_rva + 16, .little);
    break :blk buf;
};
/// Section VA + size wraps past `u32` max while the resource RVA is inside it.
const section_wraps = blk: {
    var buf = resolving;
    std.mem.writeInt(u32, buf[section_off + 8 ..][0..4], 0x2000, .little);
    std.mem.writeInt(u32, buf[section_off + 12 ..][0..4], 0xFFFF_F000, .little);
    std.mem.writeInt(u32, buf[rsrc_dir_off..][0..4], 0xFFFF_F800, .little);
    break :blk buf;
};
/// Resource file offset itself near `u32` max, so `offset + 16` wraps.
const offset_wraps = blk: {
    var buf = resolving;
    std.mem.writeInt(u32, buf[section_off + 20 ..][0..4], 0xFFFF_FFF8, .little);
    break :blk buf;
};

pub const seeds = [_][]const u8{
    &resolving,
    &many_sections,
    &bad_lfanew,
    &raw_wraps,
    &section_wraps,
    &offset_wraps,
    &([_]u8{ 'M', 'Z' } ++ @as([62]u8, @splat(0))),
};

/// Errors that mean the extractor produced something impossible.
pub const Failure = error{
    IconBase64Invalid,
    IconHeaderTooShort,
    IconHeaderBadCount,
    IconHeaderBadOffset,
    IconHeaderBadReserved,
    IconPayloadOutOfImage,
    IconResultNotRepeatable,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

/// Runs one image through the extractor and checks the output contract:
/// valid base64 decoding to a one-image ICO whose single entry stays inside
/// both the decoded bytes and the source image, and a repeat run answers
/// the same (the walk reads nothing but `data`).
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    const first = pe_icon.extractIconBase64(allocator, data) orelse return;
    defer allocator.free(first);
    const again = pe_icon.extractIconBase64(allocator, data) orelse
        return error.IconResultNotRepeatable;
    defer allocator.free(again);
    if (!std.mem.eql(u8, first, again)) return error.IconResultNotRepeatable;

    const decoder = std.base64.standard.Decoder;
    const ico_len = decoder.calcSizeForSlice(first) catch return error.IconBase64Invalid;
    const ico = try allocator.alloc(u8, ico_len);
    defer allocator.free(ico);
    decoder.decode(ico, first) catch return error.IconBase64Invalid;
    if (ico_len < 22) return error.IconHeaderTooShort;
    if (std.mem.readInt(u16, ico[0..2], .little) != 0 or
        std.mem.readInt(u16, ico[2..4], .little) != 1 or
        std.mem.readInt(u16, ico[4..6], .little) != 1)
        return error.IconHeaderBadCount;
    const bytes_in_res = std.mem.readInt(u32, ico[14..18], .little);
    const data_offset = std.mem.readInt(u32, ico[18..22], .little);
    if (data_offset != 22) return error.IconHeaderBadOffset;
    const end = @as(u64, data_offset) + bytes_in_res;
    if (end != ico_len or bytes_in_res > data.len) return error.IconPayloadOutOfImage;
    // The payload the extractor emitted must be bytes from the input image.
    const payload = ico[data_offset..];
    var found = false;
    if (payload.len == 0) {
        found = true;
    } else if (payload.len <= data.len) {
        var at: usize = 0;
        while (at + payload.len <= data.len) : (at += 1) {
            if (std.mem.eql(u8, data[at..][0..payload.len], payload)) {
                found = true;
                break;
            }
        }
    }
    if (!found) return error.IconPayloadOutOfImage;
}
