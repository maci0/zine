//! Fuzz harness for reverse base relocations in `loader.zig`.
//!
//! One input is one mapped PE image plus two header words pinned to the
//! front of it: the IAT RVA and the reloc-directory RVA the harness hands
//! `applyReverseRelocations` through a parsed `PEParser`. Every offset the
//! walk dereferences comes from the file: each relocation block's page VA,
//! block size, and entry type/offset. The patch target of every HIGHLOW entry
//! is computed from those words and written in place, so a wrapping VA or an
//! oversized block must reject or skip rather than write outside the buffer.
//!
//! The harness pokes the two RVAs into the NT headers it parses, because
//! `applyReverseRelocations` reads the directories from the optional header.
//!
//! Contract: the walk may only add `reverse_delta` to u32s already
//! inside the image, by the wrapping add the real code performs, and
//! only at HIGHLOW patch addresses outside the IAT.
//! Bytes at ABSOLUTE/padding entries, non-HIGHLOW entries, patch
//! addresses outside the image, and IAT-covered addresses stay put.
//! Re-running on the patched image with the same delta adds again, so
//! the harness runs on a fresh copy each time and checks the result
//! against a reference walk computed from the input bytes.

const std = @import("std");
const pe = @import("../pe.zig");
const loader = @import("../loader/loader.zig");

const header_len = 2 * @sizeOf(u32);
const image_len = 4096;
const reloc_block_header_len = 2 * @sizeOf(u32);

/// Bases for `actual_base`/`preferred_base`. Equal bases would make the
/// function return at once, so the pair is never equal.
const actual_base: u32 = 0x7000_0000;
const preferred_base: u32 = 0x0040_0000;

/// RVAs the seed image places its directories at, matching the words
/// `buildImage` writes at the front of the input.
const seed_reloc_rva: u32 = 0x200;
const seed_iat_rva: u32 = 0x1A0;
const iat_size: u32 = 12;

/// Flags a signature written at a patch target in the seed image, so the
/// replay test can pin exactly which words moved.
pub const seed_patch_rva: u32 = 0x300;
pub const seed_patch_value: u32 = 0x1122_3344;

/// Build a mapped image whose reloc block patches one word outside the
/// IAT and one inside it, so the skip-ranges logic is on the path the
/// seeds reach. Returned by value so the seed corpus is a comptime
/// constant.
fn buildImage() [image_len]u8 {
    var buf = @as([image_len]u8, @splat(0));
    std.mem.writeInt(u32, buf[0..4], seed_iat_rva, .little);
    std.mem.writeInt(u32, buf[4..8], seed_reloc_rva, .little);

    const dos: *align(1) pe.IMAGE_DOS_HEADER = @ptrCast(&buf);
    dos.e_magic = pe.IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt: *align(1) pe.IMAGE_NT_HEADERS32 = @ptrCast(buf[64..].ptr);
    nt.Signature = pe.IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x014C; // i386
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(pe.IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.Magic = 0x010B;
    nt.OptionalHeader.ImageBase = 0x0040_0000;
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{
        .VirtualAddress = seed_reloc_rva,
        .Size = 0x100,
    };

    // Reloc block at seed_reloc_rva: page VA 0x300, two entries.
    const blk_va: u32 = seed_patch_rva;
    std.mem.writeInt(u32, buf[seed_reloc_rva..][0..4], blk_va, .little);
    std.mem.writeInt(u32, buf[seed_reloc_rva + 4 ..][0..4], 8 + 2 * 2, .little);
    // Entry 0: HIGHLOW (type 3) at offset 0 -> patches buf[0x300].
    std.mem.writeInt(u16, buf[seed_reloc_rva + 8 ..][0..2], (3 << 12) | 0x000, .little);
    // Entry 1: HIGHLOW at offset 0x1F8 -> 0x300+0x1F8 = 0x4F8, still in image.
    std.mem.writeInt(u16, buf[seed_reloc_rva + 10 ..][0..2], (3 << 12) | 0x1F8, .little);
    // Entry 2 below at VA 0: HIGHLOW offset 0x1A0 -> patches the IAT slot,
    // which the walk must skip.
    const blk2 = seed_reloc_rva + 16;
    std.mem.writeInt(u32, buf[blk2..][0..4], 0, .little);
    std.mem.writeInt(u32, buf[blk2 + 4 ..][0..4], 8 + 2, .little);
    std.mem.writeInt(u16, buf[blk2 + 8 ..][0..2], (3 << 12) | @as(u16, @intCast(seed_iat_rva)), .little);

    std.mem.writeInt(u32, buf[seed_patch_rva..][0..4], seed_patch_value, .little);
    std.mem.writeInt(u32, buf[seed_iat_rva..][0..4], 0xAAAA_AAAA, .little);
    return buf;
}

const tree_image = buildImage();

/// The same relocation block with a page VA near the top of the address
/// space, so `block_va + (entry & 0xFFF)` wraps in u32 and only the u64
/// check keeps the write inside the image.
const wrapped_image = blk: {
    var buf = tree_image;
    std.mem.writeInt(u32, buf[seed_reloc_rva..][0..4], 0xFFFF_F000, .little);
    break :blk buf;
};

/// The same tree with an IAT RVA past the end of the image, so nothing is
/// skipped.
const out_of_range_image = blk: {
    var buf = tree_image;
    std.mem.writeInt(u32, buf[0..4], 0xFFFF_0000, .little);
    break :blk buf;
};

/// Seed corpus: the resolving tree, the wrapping-VA block, the
/// unreachable IAT, and an input too short to hold the
/// directory words.
pub const seeds = [_][]const u8{
    &tree_image,
    &wrapped_image,
    &out_of_range_image,
    &[_]u8{0xFF},
};

/// Errors that mean the walk produced something impossible: a write
/// outside the image, a patched word that is not the wrapping add, or a
/// byte the contract says must stay put changed anyway.
pub const Failure = error{
    PatchOutsideImage,
    PatchedValueMismatch,
    UntouchedByteChanged,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

/// Reference walk: collects, from the input bytes, the patch addresses the
/// real walk may write (at most `max_patches`) and returns their count.
fn referencePatches(image: []const u8, iat_rva: u32, reloc_rva: u32, patches: *[max_patches]u32) usize {
    var count: usize = 0;
    const img_end: u64 = image.len;
    {
        // The harness sets the reloc Size to 0xFFFF_FFFF, so the real
        // walk's clamp `min(reloc_rva + Size, image.len)` is `image.len`
        // and its header check is `reloc_offset + 8 <= img_end`.
        var reloc_offset: u64 = reloc_rva;
        while (reloc_offset + reloc_block_header_len <= img_end) {
            const block_va = std.mem.readInt(u32, image[@intCast(reloc_offset)..][0..4], .little);
            const block_size = std.mem.readInt(u32, image[@intCast(reloc_offset + 4)..][0..4], .little);
            if (block_size < reloc_block_header_len) break;
            if (reloc_offset + block_size > img_end) break;
            const entries_count = (block_size - reloc_block_header_len) / 2;
            for (0..entries_count) |e| {
                const entry = std.mem.readInt(u16, image[@intCast(reloc_offset + reloc_block_header_len + e * 2)..][0..2], .little);
                if (entry >> 12 != 3) continue;
                const patch_addr: u64 = @as(u64, block_va) + (entry & 0x0FFF);
                if (patch_addr + 4 > img_end) continue;
                if (patch_addr >= iat_rva and patch_addr < @as(u64, iat_rva) + iat_size) continue;
                if (count < patches.len) {
                    patches[count] = @intCast(patch_addr);
                    count += 1;
                }
            }
            reloc_offset += block_size;
        }
    }
    return count;
}

const max_patches = 4096;

/// Runs one image through `applyReverseRelocations` and checks the
/// write contract byte by byte against the reference walk.
pub fn harness(allocator: std.mem.Allocator, data: []u8) Failure!void {
    if (data.len < header_len) return;

    const iat_rva = std.mem.readInt(u32, data[0..4], .little);
    const reloc_rva = std.mem.readInt(u32, data[4..8], .little);

    // Fresh copies: the walk patches in place, and the reference reads the
    // pre-patch bytes.
    const work = allocator.alloc(u8, data.len) catch return error.OutOfMemory;
    defer allocator.free(work);
    @memcpy(work, data);

    // Keep the parsed header's directory RVAs in sync with the input
    // words. The parse needs a well-formed-enough header; a mutation
    // that breaks the MZ/PE/machine checks rejects here and the walk
    // never runs — which is correct, because `Module.load` would have
    // rejected the same image before relocation.
    if (work.len < 64 + @sizeOf(pe.IMAGE_NT_HEADERS32)) return;
    const dos: *align(1) pe.IMAGE_DOS_HEADER = @ptrCast(work);
    if (dos.e_magic != pe.IMAGE_DOS_SIGNATURE) return;
    // e_lfanew is file-supplied; only walk images whose NT headers the
    // real parser would accept.
    const nt_off = dos.e_lfanew;
    if (@as(u64, nt_off) + @sizeOf(pe.IMAGE_NT_HEADERS32) > work.len) return;
    const nt: *align(1) pe.IMAGE_NT_HEADERS32 = @ptrCast(work[@intCast(nt_off)..].ptr);
    if (nt.Signature != pe.IMAGE_NT_SIGNATURE) return;
    if (nt.FileHeader.Machine != 0x14C or nt.OptionalHeader.Magic != 0x010B) return;
    if (nt.OptionalHeader.ImageBase & 0xFFF != 0) return;
    if (@as(u64, nt_off) + @sizeOf(u32) + @sizeOf(pe.IMAGE_FILE_HEADER) +
        nt.FileHeader.SizeOfOptionalHeader +
        @as(u64, nt.FileHeader.NumberOfSections) * @sizeOf(pe.IMAGE_SECTION_HEADER) > work.len) return;

    var parser = pe.PEParser.parse(allocator, work) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parser.deinit(allocator);

    // Sync the directory RVAs the walk reads from the optional header
    // with the input words, and give the reloc directory a size that
    // covers the whole image so the clamp is not the binding check;
    // the reference walk uses the same size.
    const opt = @constCast(&parser.getNtHeaders().OptionalHeader);
    opt.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IAT] = .{ .VirtualAddress = iat_rva, .Size = iat_size };
    opt.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{ .VirtualAddress = reloc_rva, .Size = 0xFFFF_FFFF };

    // Reference patches from the pre-patch bytes.
    var patches: [max_patches]u32 = undefined;
    const patch_count = referencePatches(data, iat_rva, reloc_rva, &patches);

    loader.applyReverseRelocations(work, &parser, @intCast(work.len), actual_base, preferred_base);

    // Every reference patch must have gained exactly `reverse_delta`;
    // every other byte must be unchanged. Build the expected image by
    // applying only the reference patches to a copy, then compare —
    // a patch written twice would differ from the single-add expected
    // value when the same address appears twice in the walk, which
    // matches the real walk's behaviour of adding per entry.
    const expected = allocator.alloc(u8, data.len) catch return error.OutOfMemory;
    defer allocator.free(expected);
    @memcpy(expected, data);
    // The header sync above changed work's directory words; mirror the
    // same words into expected so the byte comparison is over the walk,
    // not the harness's own header pokes.
    const ent: *align(1) pe.IMAGE_NT_HEADERS32 = @ptrCast(expected[@intCast(nt_off)..].ptr);
    ent.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IAT] = .{ .VirtualAddress = iat_rva, .Size = iat_size };
    ent.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{ .VirtualAddress = reloc_rva, .Size = 0xFFFF_FFFF };

    const reverse_delta: u32 = preferred_base -% actual_base;
    var touched: [max_patches]u32 = undefined;
    var touched_count: usize = 0;
    for (patches[0..patch_count]) |patch| {
        const cur = std.mem.readInt(u32, expected[patch..][0..4], .little);
        std.mem.writeInt(u32, expected[patch..][0..4], cur +% reverse_delta, .little);
        var seen = false;
        for (touched[0..touched_count]) |t| if (t == patch) {
            seen = true;
            break;
        };
        if (!seen and touched_count < touched.len) {
            touched[touched_count] = patch;
            touched_count += 1;
        }
    }

    if (!std.mem.eql(u8, work, expected)) {
        // Distinguish a write outside the image (impossible to observe —
        // the buffer is the image) from a wrong value / stray write by
        // finding the first differing byte.
        for (work, expected, 0..) |w, e, i| {
            if (w == e) continue;
            var on_patch = false;
            for (touched[0..touched_count]) |t| {
                if (i >= t and i < t + 4) {
                    on_patch = true;
                    break;
                }
            }
            if (on_patch) return error.PatchedValueMismatch;
            return error.UntouchedByteChanged;
        }
        return error.UntouchedByteChanged;
    }
}
