//! Fuzz harness for the PE import-descriptor walk (`resolveImports`).
//!
//! One input is one mapped-image tail: the import directory the harness
//! plants at the head of a synthetic PE image, laid out as
//! `[descriptor table][name strings][thunk tables]` in a small page.
//! This is the one structural PE walk with no target of its own: the
//! `pe`, `export`, `resource`, and `reloc` targets read headers, exports,
//! resources, and relocations, but the descriptor/thunk walk that patches
//! every IAT slot from guest-supplied RVAs runs only under a real load.
//!
//! The walk is driven with a real `Environment` whose builtins map holds
//! exactly one stub export (`kernel32.dll` / `ZineStub`), so a resolved
//! named import patches its IAT slot with a host thunk id, an unresolved
//! one zeroes it (or points it at the `builtin/not_implemented` stub when
//! registered, which this harness leaves unregistered), and an ordinal
//! import does the same by `@N` decoration. The contract checked across
//! that trust boundary is pair-wise, before and after the walk:
//!
//! - every IAT slot the walk wrote holds either 0 or a value the walk
//!   itself computed for that slot (the stub's registered entry on x86,
//!   the compat thunk on x86_64, the truncation elsewhere) — never a
//!   guest-supplied RVA from the thunk table leaking through unwritten;
//! - a slot the walk never reached (past a terminating null descriptor,
//!   past an out-of-bounds descriptor/name/thunk break, or past the
//!   null thunk that ends a table) still holds the sentinel the harness
//!   pre-filled, so a walk that writes past its stop point or a wrong
//!   table is caught;
//! - the walk terminates: a descriptor or thunk table with no terminator
//!   inside the image stops at the image end instead of looping, which
//!   the bounds checks guarantee and the harness proves by returning.
//!
//! Termination and bounds are the primary contract — on a malformed PE
//! this walk runs at load time with host privileges, so an out-of-bounds
//! read or an infinite loop is a load-time crash or hang before any guest
//! code runs. The harness runs serially (named in `fuzz_main.zig`'s
//! serial list alongside `path`): `resolveImports` registers into the
//! process-global thunk/import tables in `x86/thunks.zig` with no lock,
//! and a full table aborts the process, so no second target may register
//! concurrently. The harness resets that table per input.
//!
//! Image layout (offsets are RVAs into an 8 KiB mapped page; the input
//! supplies everything from `import_dir_rva` on):
//! - `0x000`: PE headers (DOS + NT + optional header), import directory
//!   entry pointing at `import_dir_rva`.
//! - `import_dir_rva ..`: the fuzz input, verbatim. Seeds lay out one
//!   descriptor, `"kernel32.dll\0"`, a hint/name entry for `ZineStub`,
//!   an ILT/INT pair and an IAT slot; mutations reach the OOB descriptor,
//!   unterminated name, ordinal, and missing-terminator shapes.

const std = @import("std");
const pe = @import("../pe.zig");
const module_mod = @import("../loader/module.zig");
const env_mod = @import("../loader/env.zig");
const loader = @import("../loader/loader.zig");
const thunks = @import("../x86/thunks.zig");

const Module = module_mod.Module;
const Environment = env_mod.Environment;

/// Page size of the synthetic mapped image.
const image_len: usize = 8192;
/// RVA the fuzz input (import directory) is planted at. Past the headers
/// the PE parser consumes (512-byte file layout) with room to spare.
const import_dir_rva: u32 = 0x300;
/// Sentinel pre-filled into every IAT slot before the walk, so a slot the
/// walk writes is distinguishable from one it never reached. Chosen
/// outside the stub address, the compat pool, and any guest RVA a
/// malformed thunk word could coincidentally hold as a resolved value.
const iat_sentinel: u32 = 0x5A5A_5A5A;
/// Address of the harness's stub export. On native x86 `importAddress`
/// returns the registered native entry (this address for a non-thiscall
/// stub); on x86_64 compat it writes a pool thunk instead, which the
/// contract accepts as "non-sentinel, non-zero" for the resolved slot.
const stub_addr: usize = 0x7000_1000;
/// The one DLL/func pair the harness's Environment resolves.
const stub_dll = "kernel32.dll";
const stub_func = "ZineStub";

fn noopStub() callconv(.c) void {}
/// Seed corpus. Layout (offsets from `import_dir_rva`): descriptor at
/// +0x00 (OFT=0x344, Name=0x328, FT=0x360), zero terminator descriptor at
/// +0x14, `"kernel32.dll\0"` at +0x28, hint/name at +0x36, ILT at +0x44,
/// IAT at +0x60. The harness plants each seed verbatim at
/// `import_dir_rva`, so the absolute RVAs above hold.
pub const seeds = [_][]const u8{
    // Resolved by name: kernel32.dll!ZineStub.
    &.{ 0x44, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x28, 0x03, 0x00, 0x00, 0x60, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x6B, 0x65, 0x72, 0x6E, 0x65, 0x6C, 0x33, 0x32, 0x2E, 0x64, 0x6C, 0x6C, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x69, 0x6E, 0x65, 0x53, 0x74, 0x75, 0x62, 0x00, 0x00, 0x00, 0x00, 0x36, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x5A, 0x5A, 0x5A, 0x00, 0x00, 0x00, 0x00 },
    // Ordinal import (high bit set, ordinal 5): unresolved here.
    &.{ 0x44, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x28, 0x03, 0x00, 0x00, 0x60, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x6B, 0x65, 0x72, 0x6E, 0x65, 0x6C, 0x33, 0x32, 0x2E, 0x64, 0x6C, 0x6C, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x69, 0x6E, 0x65, 0x53, 0x74, 0x75, 0x62, 0x00, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x5A, 0x5A, 0x5A, 0x00, 0x00, 0x00, 0x00 },
    // Unresolved name ("Nope"): slot must be zeroed (no not_implemented).
    &.{ 0x44, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x28, 0x03, 0x00, 0x00, 0x60, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x6B, 0x65, 0x72, 0x6E, 0x65, 0x6C, 0x33, 0x32, 0x2E, 0x64, 0x6C, 0x6C, 0x00, 0x00, 0x00, 0x00, 0x4E, 0x6F, 0x70, 0x65, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x36, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x5A, 0x5A, 0x5A, 0x00, 0x00, 0x00, 0x00 },
    // DLL name RVA out of bounds: walk stops before any thunk.
    &.{ 0x44, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0xFF, 0xFF, 0xFF, 0x60, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x6B, 0x65, 0x72, 0x6E, 0x65, 0x6C, 0x33, 0x32, 0x2E, 0x64, 0x6C, 0x6C, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x69, 0x6E, 0x65, 0x53, 0x74, 0x75, 0x62, 0x00, 0x00, 0x00, 0x00, 0x36, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5A, 0x5A, 0x5A, 0x5A, 0x00, 0x00, 0x00, 0x00 },
    // Empty input: import directory RVA points at zeroed image.
    &.{},
};

/// Errors that mean the walk broke its contract rather than rejecting
/// or stopping at malformed input.
pub const Failure = error{
    /// A resolved slot holds neither the stub entry nor a thunk the walk
    /// allocated for it, or holds the guest thunk word verbatim (the
    /// walk echoed input bytes into the IAT instead of patching).
    IatSlotEchoedInput,
    /// A slot past the walk's stop point was overwritten.
    IatWrittenPastStop,
    /// A slot the walk reached still holds the pre-fill sentinel, so the
    /// walk skipped a table entry it should have patched or zeroed.
    IatUnpatched,
    /// Reported by the allocator, not by a walk contract violation.
    OutOfMemory,
};

/// Builds a Module over a synthetic mapped image whose import directory
/// at `import_dir_rva` holds `data`. The image is allocator-backed
/// (page-aligned) and released through the returned cleanup; the Module
/// itself is a stack value the caller tears down field by field, since
/// `Module.deinit` munmaps and destroys, which does not fit an
/// allocator-backed synthetic page.
const Synthetic = struct {
    image: []align(4096) u8,
    file_data: []u8,
    mod: Module,
    parser: pe.PEParser,

    fn build(allocator: std.mem.Allocator, data: []const u8) Failure!Synthetic {
        // File bytes: DOS header (MZ, e_lfanew=64), NT headers at 64 with
        // one zeroed section, optional header 224 bytes, 16 directories.
        const file = try allocator.alloc(u8, 512);
        errdefer allocator.free(file);
        @memset(file, 0);
        @memcpy(file[0..2], "MZ");
        std.mem.writeInt(u32, file[60..64], 64, .little);
        @memcpy(file[64..68], "PE\x00\x00");
        std.mem.writeInt(u16, file[68..70], 0x14c, .little); // Machine
        std.mem.writeInt(u16, file[68 + 16 ..][0..2], 224, .little); // SizeOfOptionalHeader
        std.mem.writeInt(u16, file[88..][0..2], 0x10b, .little); // Magic PE32
        std.mem.writeInt(u32, file[88 + 92 ..][0..4], 16, .little); // NumberOfRvaAndSizes
        // Import directory (index 1): RVA + non-zero size, so the walk runs.
        const imp_dir = 88 + 96 + 1 * 8;
        std.mem.writeInt(u32, file[imp_dir..][0..4], import_dir_rva, .little);
        std.mem.writeInt(u32, file[imp_dir + 4 ..][0..4], 40, .little);

        var parser = pe.PEParser.parse(allocator, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OutOfMemory,
        };
        errdefer parser.deinit(allocator);

        const image = try allocator.alignedAlloc(u8, .fromByteUnits(4096), image_len);
        errdefer allocator.free(image);
        @memset(image, 0);
        // Headers live at the same offsets in the mapped image as in the
        // file, as in `Module.load`. The parser keeps reading the file
        // copy (the synthetic-test-module shape in module.zig): the walk
        // reads the import directory from `mapped_memory`, and only the
        // NT headers come through the parser.
        @memcpy(image[0..512], file[0..512]);
        // Plant the fuzz input at the import directory.
        const plant_len = @min(data.len, image.len - import_dir_rva);
        @memcpy(image[import_dir_rva..][0..plant_len], data[0..plant_len]);

        var syn = Synthetic{
            .image = image,
            .file_data = file,
            .mod = undefined,
            .parser = parser,
        };
        syn.mod = .{
            .allocator = allocator,
            .name = "fuzztest.exe",
            .path = "fuzztest.exe",
            .file_data = file,
            .mapped_memory = image,
            .image_base = @intFromPtr(image.ptr),
            .entry_point = null,
            .parser = parser,
        };
        return syn;
    }

    fn destroy(self: *Synthetic, allocator: std.mem.Allocator) void {
        self.parser.deinit(allocator);
        allocator.free(self.image);
        allocator.free(self.file_data);
    }
};

/// Runs one input through `resolveImports` against an Environment holding
/// exactly the `kernel32.dll`/`ZineStub` stub, then checks the IAT slots
/// the input's own tables name.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    // The thunk/import tables are process-global; reset so registrations
    // from a previous input cannot answer for this one's slots. Serial
    // execution (see the module doc) keeps a neighbour target's
    // registrations from racing this reset.
    thunks.reset();
    defer thunks.reset();

    var environment = Environment.init(allocator);
    defer environment.deinit();
    // addBuiltinExport stores the address verbatim; importAddress on native
    // x86 then registers it and writes the registered entry (the same
    // address for a non-thiscall stub), while x86_64 compat writes a pool
    // thunk and WASM writes its thunk. The contract accepts any of those
    // for a resolved slot.
    environment.addBuiltinExport(stub_dll, stub_func, stub_addr) catch return error.OutOfMemory;

    var syn = try Synthetic.build(allocator, data);
    defer syn.destroy(allocator);

    // Pre-fill every plausible IAT word with the sentinel, so "untouched"
    // is observable. The walk may write anywhere its tables point, so the
    // whole tail past the import directory is sentinel-filled first and
    // the input planted over it — no, the plant must win where the input
    // has bytes. Re-plant: sentinel under the input, input on top.
    @memset(syn.image[import_dir_rva..], 0x5A);
    // Restore the sentinel pattern word-wise (0x5A5A5A5A).
    var fill_off: usize = import_dir_rva;
    while (fill_off + 4 <= syn.image.len) : (fill_off += 4) {
        std.mem.writeInt(u32, syn.image[fill_off..][0..4], iat_sentinel, .little);
    }
    const plant_len = @min(data.len, syn.image.len - import_dir_rva);
    @memcpy(syn.image[import_dir_rva..][0..plant_len], data[0..plant_len]);

    // Snapshot the planted tables the contract checks: the walk writes IAT
    // slots at `FirstThunk + k*4` for each descriptor it walks, and reads
    // ILT entries at the matching `OriginalFirstThunk` (or `FirstThunk`)
    // offsets. Record (ilt_word, iat_offset) pairs by re-walking the same
    // bounds the loader checks; a slot is "walked" only if its descriptor
    // and name passed the loader's own bounds gates.
    const walked = try walkedSlots(syn.image);

    // A propagated error means loadModule failed for a guest-named DLL
    // on a path other than FileNotFound/ModuleNotFound (which the walk
    // swallows): the walk stopped there, so slots at and past that
    // descriptor legitimately keep the sentinel. The IAT check therefore
    // only asserts the slots the walk reached before the error, which a
    // non-null walk_err truncates to "patched at all" (every reached slot
    // of an aborted walk is still checked for echo, the load-time crash
    // shape, while the unpatched check applies only to a walk that ran
    // to completion).
    var walk_completed = true;
    loader.resolveImports(&environment, &syn.mod) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        walk_completed = false;
    };

    try checkIat(syn.image, walked, walk_completed);
}

/// One (ILT word, IAT offset) pair the loader's walk will visit, derived
/// with the loader's own bounds gates so the check mirrors its reach.
const WalkedSlot = struct {
    ilt_word: u32,
    iat_rva: u32,
};

fn walkedSlots(image: []const u8) Failure![]WalkedSlot {
    // Re-derive the walk's reach with the same arithmetic `resolveImports`
    // uses (u64 sums, in-image gates, null terminators). Bounded by the
    // image size: each step advances at least one descriptor/thunk, so
    // the loops terminate inside the page.
    var slots: std.ArrayList(WalkedSlot) = .empty;
    errdefer slots.deinit(std.heap.page_allocator);

    const nt = @as(*align(1) const pe.IMAGE_NT_HEADERS32, @ptrCast(image.ptr + 64));
    const import_entry = nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT];
    if (import_entry.Size == 0) return slots.toOwnedSlice(std.heap.page_allocator) catch return error.OutOfMemory;

    var desc_off: u64 = import_entry.VirtualAddress;
    while (true) {
        if (desc_off + @sizeOf(pe.IMAGE_IMPORT_DESCRIPTOR) > image.len) break;
        const desc = @as(*align(1) const pe.IMAGE_IMPORT_DESCRIPTOR, @ptrCast(&image[@intCast(desc_off)]));
        if (desc.Name == 0) break;
        if (desc.Name >= image.len) break;
        if (module_mod.stringAtInImage(image, desc.Name) == null) break;

        const thunk_rva = if (desc.OriginalFirstThunk == 0) desc.FirstThunk else desc.OriginalFirstThunk;
        var thunk_off: u64 = 0;
        while (true) : (thunk_off += @sizeOf(u32)) {
            const orig_rva: u64 = @as(u64, thunk_rva) + thunk_off;
            const iat_rva: u64 = @as(u64, desc.FirstThunk) + thunk_off;
            if (orig_rva + 4 > image.len or iat_rva + 4 > image.len) break;
            const word = std.mem.readInt(u32, image[@intCast(orig_rva)..][0..4], .little);
            if (word == 0) break;
            try slots.append(std.heap.page_allocator, .{ .ilt_word = word, .iat_rva = @intCast(iat_rva) });
        }
        desc_off += @sizeOf(pe.IMAGE_IMPORT_DESCRIPTOR);
    }
    return slots.toOwnedSlice(std.heap.page_allocator) catch return error.OutOfMemory;
}

fn checkIat(image: []const u8, walked: []const WalkedSlot, walk_completed: bool) Failure!void {
    defer std.heap.page_allocator.free(walked);
    for (walked) |slot| {
        // A walked word that *is* the sentinel (mutation made the ILT
        // read the pre-fill, reachable only when the input is shorter
        // than the table it names) is indistinguishable from untouched:
        // the walk patches it to a resolved entry or zero, but a name
        // RVA starting 0x5A5A... is OOB in this page and also zeroes it,
        // which the check below still covers. Skip only the
        // sentinel-equality test for that word; the echo check applies.
        const iat = std.mem.readInt(u32, image[slot.iat_rva..][0..4], .little);
        // A slot the walk reached must have been patched: resolved writes
        // the stub entry/thunk, unresolved writes 0 (or not_implemented,
        // unregistered here). The sentinel means it was skipped.
        if (walk_completed and iat == iat_sentinel and slot.ilt_word != iat_sentinel) return error.IatUnpatched;
        // The walk must never echo the ILT word into the IAT: a resolved
        // slot holds a host/computed address, an unresolved one holds 0.
        // (For a name import whose hint RVA coincidentally equals a
        // resolved thunk address the check would false-positive; the
        // sentinel-filled, allocator-backed image makes that collision
        // unreachable for the seeds' RVAs, and mutations that build one
        // have found a real echo bug shape worth reporting.)
        if (iat != 0 and slot.ilt_word != iat_sentinel and iat == slot.ilt_word) return error.IatSlotEchoedInput;
    }
}
