//! Fuzz harness for reverse base relocations in `loader.zig`.
//!
//! One input is one mapped PE image plus two header words pinned to the
//! front of it: the import-directory RVA and the reloc-directory RVA
//! the harness hands `applyReverseRelocations` through a parsed
//! `PEParser`. Every offset the walk dereferences comes from the file:
//! the import descriptor table and its ILT/IAT thunk counts (which build
//! the IAT skip ranges), then each relocation block's page VA, block
//! size, and entry type/offset. The patch target of every HIGHLOW entry
//! is computed from those words and written in place, so a wrapping VA,
//! an oversized block, or a thunk table that runs off the image must
//! reject or skip rather than write outside the buffer.
//!
//! The first eight bytes of the input are the import and reloc directory
//! RVAs. The function also pokes the same RVAs into the NT headers it
//! parses, because `applyReverseRelocations` reads the directories from
//! the optional header, not from its arguments — the two must agree.
//!
//! Contract: the walk may only add `reverse_delta` to u32s already
//! inside the image, by the wrapping add the real code performs, and
//! only at HIGHLOW patch addresses outside every collected IAT range.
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
const dir_header_len = @sizeOf(pe.IMAGE_IMPORT_DESCRIPTOR);
const reloc_block_header_len = 2 * @sizeOf(u32);

/// Bases for `actual_base`/`preferred_base`. `reverse_delta` is
/// `preferred -% actual`; picking bases far apart puts the IAT range
/// adjustment (`first_thunk_rva +% reverse_delta` in u64) on its
/// wrapping path. Equal bases would make the function return at once,
/// so the pair is never equal.
const actual_base: u32 = 0x7000_0000;
const preferred_base: u32 = 0x0040_0000;

/// RVAs the seed image places its directories at, matching the words
/// `buildImage` writes at the front of the input.
const seed_import_rva: u32 = 0x100;
const seed_reloc_rva: u32 = 0x200;
/// ILT at 0x180 holds two thunks then 0; IAT at 0x1A0 mirrors them.
const seed_ilt_rva: u32 = 0x180;
const seed_iat_rva: u32 = 0x1A0;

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
    std.mem.writeInt(u32, buf[0..4], seed_import_rva, .little);
    std.mem.writeInt(u32, buf[4..8], seed_reloc_rva, .little);

    const dos: *pe.IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = pe.IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt: *pe.IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = pe.IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x014C; // i386
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(pe.IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.Magic = 0x010B;
    nt.OptionalHeader.ImageBase = 0x0040_0000;
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT] = .{
        .VirtualAddress = seed_import_rva,
        .Size = dir_header_len,
    };
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{
        .VirtualAddress = seed_reloc_rva,
        .Size = 0x100,
    };

    // One import descriptor: ILT at seed_ilt_rva, IAT at seed_iat_rva,
    // name RVA 0x1C0 (nonzero so the descriptor scan continues past it;
    // the walk only reads Name==0 as the terminator).
    const desc: *pe.IMAGE_IMPORT_DESCRIPTOR = @ptrCast(@alignCast(buf[seed_import_rva..].ptr));
    desc.OriginalFirstThunk = seed_ilt_rva;
    desc.Name = 0x1C0;
    desc.FirstThunk = seed_iat_rva;
    // ILT: two thunk RVAs, then the zero terminator the count loop stops on.
    std.mem.writeInt(u32, buf[seed_ilt_rva..][0..4], 0x1111_0000, .little);
    std.mem.writeInt(u32, buf[seed_ilt_rva + 4 ..][0..4], 0x2222_0000, .little);

    // Reloc block at seed_reloc_rva: page VA 0x300, two entries, then the
    // zero descriptor that terminates the descriptor scan.
    const blk_va: u32 = seed_patch_rva;
    std.mem.writeInt(u32, buf[seed_reloc_rva..][0..4], blk_va, .little);
    std.mem.writeInt(u32, buf[seed_reloc_rva + 4 ..][0..4], 8 + 2 * 2, .little);
    // Entry 0: HIGHLOW (type 3) at offset 0 -> patches buf[0x300].
    std.mem.writeInt(u16, buf[seed_reloc_rva + 8 ..][0..2], (3 << 12) | 0x000, .little);
    // Entry 1: HIGHLOW at offset 0x1F8 -> 0x300+0x1F8 = 0x4F8, still in image.
    std.mem.writeInt(u16, buf[seed_reloc_rva + 10 ..][0..2], (3 << 12) | 0x1F8, .little);
    // Entry 2 below at VA 0: HIGHLOW offset 0x1A0 -> patches the IAT slot,
    // which the collected IAT range must skip.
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

/// The same tree with an import directory RVA past the end of the image,
/// so the IAT-range collection must collect nothing.
const out_of_range_image = blk: {
    var buf = tree_image;
    std.mem.writeInt(u32, buf[0..4], 0xFFFF_0000, .little);
    break :blk buf;
};

/// Seed corpus: the resolving tree, the wrapping-VA block, the
/// unreachable import directory, and an input too short to hold the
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

/// Reference walk: recomputes, from the input bytes, the set of patch
/// addresses the real walk may write and the IAT ranges it must skip.
/// Mirrors `applyReverseRelocations` exactly (same u64 bounds, same
/// `block_size < 8` break, same `range_end <= img_end` keep rule) so a
/// disagreement is a real divergence, not a modelling drift. Returns
/// the patch addresses in `patches` (at most `max_patches`) and the
/// byte offset just past the last patch the walk can touch.
const RefResult = struct { count: usize, iat_ranges: [32][2]u32, iat_count: usize };

fn referencePatches(image: []const u8, import_rva: u32, reloc_rva: u32, patches: *[max_patches]u32) RefResult {
    var result: RefResult = .{ .count = 0, .iat_ranges = undefined, .iat_count = 0 };
    const img_end: u64 = image.len;
    const reverse_delta: u32 = preferred_base -% actual_base;

    // The harness sets both directory Sizes to 0xFFFF_FFFF, so the real
    // walk's `Size > 0` guards always pass; no RVA-zero guard here.
    {
        var imp_off: u64 = import_rva;
        while (imp_off + dir_header_len <= img_end) {
            const imp_name = std.mem.readInt(u32, image[@intCast(imp_off + 12)..][0..4], .little);
            if (imp_name == 0) break;
            const first_thunk_rva = std.mem.readInt(u32, image[@intCast(imp_off + 16)..][0..4], .little);
            const orig_raw = std.mem.readInt(u32, image[@intCast(imp_off)..][0..4], .little);
            const ilt_rva: u64 = if (orig_raw == 0) first_thunk_rva else orig_raw;
            var count: u32 = 0;
            var entry_off = ilt_rva;
            while (entry_off + 4 <= img_end) {
                if (std.mem.readInt(u32, image[@intCast(entry_off)..][0..4], .little) == 0) break;
                count += 1;
                entry_off += 4;
            }
            if (result.iat_count < result.iat_ranges.len) {
                const start: u64 = @as(u64, first_thunk_rva) +% @as(u64, reverse_delta);
                const range_end: u64 = start + @as(u64, count) * 4;
                if (range_end <= img_end) {
                    result.iat_ranges[result.iat_count] = .{ @intCast(start), @intCast(range_end) };
                    result.iat_count += 1;
                }
            }
            imp_off += dir_header_len;
        }
    }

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
                if (patch_addr >= img_end) continue;
                const patch: u32 = @intCast(patch_addr);
                var in_iat = false;
                for (result.iat_ranges[0..result.iat_count]) |range| {
                    if (patch >= range[0] and patch < range[1]) {
                        in_iat = true;
                        break;
                    }
                }
                if (in_iat) continue;
                if (patch_addr + 4 > img_end) continue;
                if (result.count < patches.len) {
                    patches[result.count] = patch;
                    result.count += 1;
                }
            }
            reloc_offset += block_size;
        }
    }
    return result;
}

const max_patches = 4096;

/// Runs one image through `applyReverseRelocations` and checks the
/// write contract byte by byte against the reference walk.
pub fn harness(allocator: std.mem.Allocator, data: []u8) Failure!void {
    if (data.len < header_len) return;

    const import_rva = std.mem.readInt(u32, data[0..4], .little);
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
    opt.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT] = .{ .VirtualAddress = import_rva, .Size = 0xFFFF_FFFF };
    opt.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{ .VirtualAddress = reloc_rva, .Size = 0xFFFF_FFFF };

    // Reference patches from the pre-patch bytes.
    var patches: [max_patches]u32 = undefined;
    const ref = referencePatches(data, import_rva, reloc_rva, &patches);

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
    ent.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT] = .{ .VirtualAddress = import_rva, .Size = 0xFFFF_FFFF };
    ent.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] = .{ .VirtualAddress = reloc_rva, .Size = 0xFFFF_FFFF };

    const reverse_delta: u32 = preferred_base -% actual_base;
    var touched: [max_patches]u32 = undefined;
    var touched_count: usize = 0;
    for (patches[0..ref.count]) |patch| {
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
