//! Build-time Mach-O patcher for x86_64-macos native 32-bit compat binaries.
//!
//! `build.zig` links with `pagezero_size = 0x70000000` (placing `__TEXT` and
//! `__DATA` at `0x70000000`, matching Linux x86/x86_64 so host globals fit in
//! 32-bit pointers) and header padding (`headerpad_size`), then patches the
//! linked Mach-O header here:
//!   1. Clear `MH_PIE` so XNU does not slide `vm_map_min` past `0x1000`.
//!   2. Shrink `__PAGEZERO.vmsize` from `0x70000000` to `0x1000`.
//!   3. Append a 72-byte zero-fill `LC_SEGMENT_64` (`__ZINE_LOW`, `0x1000`..
//!      `0x70000000`, `initprot=NONE`, `maxprot=RWX`) so dyld leaves the low
//!      space free until startup releases it via `mach_vm_deallocate`.

const std = @import("std");

const mh_magic_64: u32 = 0xFEEDFACF;
const cpu_type_x86_64: u32 = 0x01000007;
const mh_pie: u32 = 0x00200000;
const lc_segment_64: u32 = 0x19;
const lc_code_signature: u32 = 0x1D;
const mach_header_64_size: usize = 32;
const segment_command_64_size: usize = 72;

pub const low_reserve_addr: u64 = 0x1000;
pub const low_reserve_size: u64 = 0x6FFF_F000; // 0x1000 .. 0x70000000 (right below __TEXT)

pub const PatchError = error{
    TooSmall,
    NotMachO64X86_64,
    MalformedCommands,
    MissingPageZero,
    InsufficientHeaderPad,
    HasCodeSignature,
};

/// Patches a 64-bit x86_64 Mach-O image in-place.
pub fn patchBytes(bytes: []u8) PatchError!void {
    if (bytes.len < mach_header_64_size) return error.TooSmall;
    const magic = std.mem.readInt(u32, bytes[0..4], .little);
    const cputype = std.mem.readInt(u32, bytes[4..8], .little);
    if (magic != mh_magic_64 or cputype != cpu_type_x86_64) return error.NotMachO64X86_64;

    const ncmds = std.mem.readInt(u32, bytes[16..20], .little);
    const sizeofcmds = std.mem.readInt(u32, bytes[20..24], .little);
    const cmds_end = mach_header_64_size + @as(usize, sizeofcmds);
    if (cmds_end + segment_command_64_size > bytes.len) return error.InsufficientHeaderPad;

    var off: usize = mach_header_64_size;
    var found_pagezero = false;
    var has_zine_low = false;
    var min_data_off: usize = bytes.len;

    for (0..ncmds) |_| {
        if (off + 8 > cmds_end) return error.MalformedCommands;
        const cmd = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const cmdsize = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (cmdsize < 8 or off + cmdsize > cmds_end) return error.MalformedCommands;
        if (cmd == lc_code_signature) return error.HasCodeSignature;

        if (cmd == lc_segment_64) {
            if (cmdsize < segment_command_64_size) return error.MalformedCommands;
            const segname = std.mem.sliceTo(bytes[off + 8 .. off + 24], 0);
            if (std.mem.eql(u8, segname, "__PAGEZERO")) {
                std.mem.writeInt(u64, bytes[off + 32 ..][0..8], low_reserve_addr, .little);
                found_pagezero = true;
            } else if (std.mem.eql(u8, segname, "__ZINE_LOW")) {
                has_zine_low = true;
            } else {
                const nsects = std.mem.readInt(u32, bytes[off + 64 ..][0..4], .little);
                var sect_off = off + segment_command_64_size;
                for (0..nsects) |_| {
                    if (sect_off + 80 > off + cmdsize) return error.MalformedCommands;
                    const sec_fileoff = std.mem.readInt(u32, bytes[sect_off + 48 ..][0..4], .little);
                    const sec_size = std.mem.readInt(u64, bytes[sect_off + 40 ..][0..8], .little);
                    if (sec_fileoff != 0 and sec_size != 0) {
                        min_data_off = @min(min_data_off, @as(usize, sec_fileoff));
                    }
                    sect_off += 80;
                }
            }
        }
        off += cmdsize;
    }

    if (!found_pagezero) return error.MissingPageZero;

    // Clear MH_PIE so XNU keeps vm_map_min at 0x1000 with zero ASLR slide.
    const flags = std.mem.readInt(u32, bytes[24..28], .little);
    std.mem.writeInt(u32, bytes[24..28], flags & ~mh_pie, .little);

    if (has_zine_low) return;

    if (cmds_end + segment_command_64_size > min_data_off) return error.InsufficientHeaderPad;
    const slot = bytes[cmds_end..][0..segment_command_64_size];
    for (slot) |b| if (b != 0) return error.InsufficientHeaderPad;

    std.mem.writeInt(u32, slot[0..4], lc_segment_64, .little);
    std.mem.writeInt(u32, slot[4..8], segment_command_64_size, .little);
    @memcpy(slot[8..18], "__ZINE_LOW");
    std.mem.writeInt(u64, slot[24..32], low_reserve_addr, .little);
    std.mem.writeInt(u64, slot[32..40], low_reserve_size, .little);
    std.mem.writeInt(u64, slot[40..48], 0, .little); // fileoff
    std.mem.writeInt(u64, slot[48..56], 0, .little); // filesize
    std.mem.writeInt(u32, slot[56..60], 7, .little); // maxprot = RWX
    std.mem.writeInt(u32, slot[60..64], 0, .little); // initprot = NONE
    std.mem.writeInt(u32, slot[64..68], 0, .little); // nsects
    std.mem.writeInt(u32, slot[68..72], 0, .little); // flags

    std.mem.writeInt(u32, bytes[16..20], ncmds + 1, .little);
    std.mem.writeInt(u32, bytes[20..24], sizeofcmds + @as(u32, segment_command_64_size), .little);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.next();
    const in_path = args.next() orelse return error.MissingInputPath;
    const out_path = args.next() orelse return error.MissingOutputPath;

    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, in_path, arena, .limited(256 << 20));
    try patchBytes(bytes);

    const out_file = try std.Io.Dir.cwd().createFile(io, out_path, .{
        .truncate = true,
        .permissions = @fromBackingInt(0o755),
    });
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, bytes);
}

test "patchBytes clears MH_PIE, shrinks __PAGEZERO, and appends __ZINE_LOW" {
    var image: [512]u8 = @splat(0);
    std.mem.writeInt(u32, image[0..4], mh_magic_64, .little);
    std.mem.writeInt(u32, image[4..8], cpu_type_x86_64, .little);
    std.mem.writeInt(u32, image[16..20], 1, .little); // ncmds
    std.mem.writeInt(u32, image[20..24], segment_command_64_size, .little); // sizeofcmds
    std.mem.writeInt(u32, image[24..28], 0x00200085, .little); // MH_PIE set

    // __PAGEZERO at offset 32
    const pz = image[32..][0..segment_command_64_size];
    std.mem.writeInt(u32, pz[0..4], lc_segment_64, .little);
    std.mem.writeInt(u32, pz[4..8], segment_command_64_size, .little);
    @memcpy(pz[8..18], "__PAGEZERO");
    std.mem.writeInt(u64, pz[32..40], 0x100000000, .little);

    try patchBytes(&image);

    try std.testing.expectEqual(@as(u32, 0x00000085), std.mem.readInt(u32, image[24..28], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, image[16..20], .little));
    try std.testing.expectEqual(@as(u32, 2 * segment_command_64_size), std.mem.readInt(u32, image[20..24], .little));
    try std.testing.expectEqual(low_reserve_addr, std.mem.readInt(u64, pz[32..40], .little));

    const zlow = image[32 + segment_command_64_size ..][0..segment_command_64_size];
    try std.testing.expectEqual(lc_segment_64, std.mem.readInt(u32, zlow[0..4], .little));
    try std.testing.expectEqualStrings("__ZINE_LOW", std.mem.sliceTo(zlow[8..24], 0));
    try std.testing.expectEqual(low_reserve_addr, std.mem.readInt(u64, zlow[24..32], .little));
    try std.testing.expectEqual(low_reserve_size, std.mem.readInt(u64, zlow[32..40], .little));
}
