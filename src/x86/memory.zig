//! x86 guest memory abstraction.
//!
//! This module provides the `GuestMemory` struct, which maps 32-bit virtual
//! guest addresses to the host's address space (WASM linear memory or native
//! buffer). It handles bounds-checked reading, writing, and guest heap
//! allocation.

const builtin = @import("builtin");
const std = @import("std");
const platform = @import("../platform.zig");

/// On WASM and macOS (`uses_guest_memory`), production code never sets
/// `native_linear = true`; comptime-gating it compiles out the branch on every
/// guest read/write while keeping unit tests on all hosts enabled.
const can_use_native_linear = !platform.uses_guest_memory or builtin.is_test;

/// Process-wide guest memory instance. Set at startup by wasm_main; null on
/// native builds (guest addresses are then host addresses). Lives here with
/// the GuestMemory type it points to, so low-level utilities such as trace
/// can translate addresses without reaching up into the win32 layer.
pub var guest_memory: ?*GuestMemory = null;

/// Capacity of the PE section write-protection table. A Win98-era PE has
/// at most a handful of sections, so 96 covers every section a conforming
/// linker emits (the COFF header allows 65,535, but bounding the table
/// keeps GuestMemory a fixed-size value on the stack) with headroom;
/// `addWritableSection` reports overflow instead of dropping a section.
pub const MAX_WRITABLE_SECTIONS = 96;

/// Translate a guest virtual address to a host pointer through the
/// process-wide instance. Identity when no instance is registered or the
/// address falls outside the mapping.
pub fn guestToHost(guest_addr: usize) usize {
    if (guest_addr == 0) return 0;
    const gmem = guest_memory orelse return guest_addr;
    const base_addr: usize = gmem.base_addr;
    // 64-bit window: on wasm32 the sum of an ImageBase near the top of the
    // address space and a half-gigabyte mapping would wrap a 32-bit usize.
    const base_end = @as(u64, base_addr) + gmem.base.len;
    if (@as(u64, guest_addr) >= base_addr and @as(u64, guest_addr) < base_end) {
        return @intFromPtr(gmem.base.ptr) + (guest_addr - base_addr);
    }
    return guest_addr;
}

/// Convert a host address back to the guest address space.
pub fn hostToGuest(host_addr: usize) usize {
    if (guest_memory) |gmem| {
        const base_ptr = @intFromPtr(gmem.base.ptr);
        const base_end = base_ptr + gmem.base.len;
        if (host_addr >= base_ptr and host_addr < base_end) {
            return gmem.base_addr +% @as(u32, @intCast(host_addr - base_ptr));
        }
    }
    return host_addr;
}

/// Bounds-checked guest memory accessor.
pub const GuestMemory = struct {
    /// The backing memory buffer.  On WASM this is a slice of the linear
    /// memory starting at GUEST_BASE; on native (for testing) it can be
    /// any allocated buffer.
    base: []u8,

    /// The virtual address that maps to base[0].
    /// For WASM: the PE's preferred ImageBase (e.g. 0x00400000).
    /// For native --interpret: the mmap'd address (image_base).
    /// For unit tests: 0 (addresses are buffer indices directly).
    base_addr: u32 = 0,
    native_linear: bool = false,

    /// PE section write protection (offsets 0 = start VA, 1 = end VA).
    pe_image_end: u32 = 0,
    writable_sections: [MAX_WRITABLE_SECTIONS][2]u32 = @splat(.{ 0, 0 }),
    writable_section_count: u8 = 0,

    /// Guest heap bump allocator (used in WASM mode).
    /// heap_start is the buffer offset where the heap area begins.
    /// heap_cursor is the current allocation offset (grows upward).
    heap_start: u32 = 0,
    heap_cursor: u32 = 0,

    /// Freed guest-heap blocks: one singly-linked list per size class (see
    /// `sizeClass`), each block holding the offset of the next (0 = none,
    /// since offsets grow from heap_start) and its own size.
    ///
    /// A block in classes 0..12 is carved and freed at exactly the class size,
    /// so any of them serves any request of the class and reuse never aliases
    /// a neighbour; the slack is at most one class step. The overflow list is
    /// searched for the exact size.
    heap_free_lists: [14]u32 = @splat(0),

    /// Translate a virtual address to a buffer index. Return null below the
    /// mapping to prevent subtraction wrap from aliasing low addresses,
    /// including null dereferences, onto an image with a high ImageBase.
    inline fn translate(self: *const GuestMemory, addr: u32) ?usize {
        if (addr < self.base_addr) return null;
        return addr - self.base_addr;
    }

    /// Size-class index for a 16-byte-aligned request: classes 0..12 are
    /// 16 B, 32 B, 64 B, ... 64 KiB (16 << class); class 13 is the
    /// overflow list for anything larger. Kept small:
    /// `guestAlloc`/`guestFreeSized` run on every guest heap operation.
    inline fn sizeClass(aligned: u32) u4 {
        return @min(28 - @as(u6, @clz(@max(aligned, 16) - 1)), 13);
    }

    /// The bytes a block for `aligned` takes: its class size, or for the
    /// overflow list its own.
    inline fn blockSize(aligned: u32, class: u4) u64 {
        return if (class < 13) @as(u64, 16) << class else aligned;
    }

    /// Allocate memory from the guest heap. Returns a guest virtual address
    /// or 0 on failure. The allocated region is zeroed.
    pub fn guestAlloc(self: *GuestMemory, size: u32) u32 {
        if (self.heap_start == 0) return 0; // heap not configured

        const aligned = std.math.cast(u32, std.mem.alignForward(u64, size, 16)) orelse return 0;
        if (aligned == 0) return if (self.heap_cursor > self.base.len) 0 else self.base_addr +% self.heap_cursor;

        const class = sizeClass(aligned);
        const need = blockSize(aligned, class);
        // Reuse a freed block before advancing the cursor. The guest can
        // still write to it, so nothing in it is trusted to be in bounds.
        var link: *align(1) u32 = &self.heap_free_lists[class];
        while (link.* != 0 and link.* + need <= self.base.len) {
            const block = self.base[link.*..][0..@intCast(need)];
            const next: *align(1) u32 = @ptrCast(block[0..4]);
            if (class < 13 or std.mem.readInt(u32, block[4..8], .little) == need) {
                const addr = self.base_addr +% link.*;
                link.* = next.*;
                @memset(block, 0);
                return addr;
            }
            link = next;
        }

        const start = self.heap_cursor;
        const end = start + need;
        if (end > self.base.len) return 0; // out of memory
        @memset(self.base[start..@intCast(end)], 0);
        self.heap_cursor = @intCast(end);
        return self.base_addr +% start;
    }

    /// Sized form: first 4 bytes = next offset, next 4 = aligned size.
    /// Offsets outside [heap_start, heap_cursor) or non-16-aligned are
    /// ignored. Double-free is guest UB as in C.
    pub fn guestFreeSized(self: *GuestMemory, guest_va: u32, size: u32) void {
        if (self.heap_start == 0) return;
        if (guest_va < self.base_addr) return;
        const off = guest_va - self.base_addr;
        if (off < self.heap_start or off >= self.heap_cursor) return;
        if (off & 15 != 0) return;
        const aligned = std.math.cast(u32, std.mem.alignForward(u64, size, 16)) orelse return;
        if (aligned == 0 or @as(u64, off) + aligned > self.base.len) return;
        const class = sizeClass(aligned);
        std.mem.writeInt(u32, self.base[off..][0..4], self.heap_free_lists[class], .little);
        std.mem.writeInt(u32, self.base[off + 4 ..][0..4], @intCast(blockSize(aligned, class)), .little);
        self.heap_free_lists[class] = off;
    }

    // --- Read and write operations ---

    /// The host bytes behind a `len`-byte access at `addr`, or null when any
    /// of them is out of bounds: one translate and one check for the whole
    /// access, so a range half in bounds never assembles a torn value.
    inline fn hostBytes(self: *const GuestMemory, addr: u32, comptime len: comptime_int) ?*[len]u8 {
        if (can_use_native_linear and self.native_linear) {
            if (addr < 4096) return null;
            // The wide forms also refuse a range that wraps the address space.
            if (len > 4 and addr > 0x1_0000_0000 - len) return null;
            return @ptrFromInt(addr);
        }
        const limit: u64 = @min(@as(u64, self.base.len), @as(u64, 0x1_0000_0000) - @as(u64, self.base_addr));
        if (limit < len) return null;
        const off: u32 = addr -% self.base_addr;
        if (off > @as(u32, @intCast(limit - len))) return null;
        return @ptrCast(self.base.ptr + off);
    }

    /// Reads a little-endian `T` at `addr`, zero when out of bounds.
    pub inline fn load(self: *const GuestMemory, comptime T: type, addr: u32) T {
        const bytes = self.hostBytes(addr, @sizeOf(T)) orelse return 0;
        return std.mem.readInt(T, bytes, .little);
    }

    /// Writes a little-endian `T` at `addr`; dropped when out of bounds or
    /// write-protected.
    pub inline fn store(self: *GuestMemory, comptime T: type, addr: u32, val: T) void {
        const len = @sizeOf(T);
        if (!(can_use_native_linear and self.native_linear)) {
            // The scalar forms test the first byte only. The wide forms refuse
            // a range reaching past a writable section into protected image
            // whole, where a per-dword store would drop just the high part.
            if (if (len <= 4) self.isWriteProtected(addr) else !self.writeRangeAllowed(addr, len)) return;
        }
        const bytes = self.hostBytes(addr, len) orelse return;
        std.mem.writeInt(T, bytes, val, .little);
    }

    pub inline fn read8(self: *const GuestMemory, addr: u32) u8 {
        return self.load(u8, addr);
    }

    pub inline fn read16(self: *const GuestMemory, addr: u32) u16 {
        return self.load(u16, addr);
    }

    pub inline fn read32(self: *const GuestMemory, addr: u32) u32 {
        return self.load(u32, addr);
    }

    pub inline fn write8(self: *GuestMemory, addr: u32, val: u8) void {
        self.store(u8, addr, val);
    }

    pub inline fn write16(self: *GuestMemory, addr: u32, val: u16) void {
        self.store(u16, addr, val);
    }

    pub inline fn write32(self: *GuestMemory, addr: u32, val: u32) void {
        self.store(u32, addr, val);
    }

    /// Fills `out` with the consecutive dwords at `addr`, `addr+4`, … and
    /// returns how many landed in bounds; the rest read as zero, as from
    /// repeated `read32`. One check for the whole span when it fits, because
    /// native-call dispatch reads the argument block on every API call.
    pub fn readDwords(self: *const GuestMemory, addr: u32, out: []u32) usize {
        const len = out.len * @sizeOf(u32);
        if (self.readRangeInBounds(addr, len)) {
            @memcpy(std.mem.sliceAsBytes(out), self.range(addr, len));
            return out.len;
        }
        for (out, 0..) |*dword, i| {
            const bytes = self.hostBytes(addr +% @as(u32, @intCast(i * 4)), 4) orelse {
                @memset(out[i..], 0);
                return i;
            };
            dword.* = std.mem.readInt(u32, bytes, .little);
        }
        return out.len;
    }

    /// Get a read-only slice of guest memory.
    ///
    /// All-or-nothing: returns null unless the whole `[addr, addr+len)` range
    /// is in bounds, so a caller that indexes `len` bytes can never read past
    /// the returned slice. A short read would be mistaken for guest data. Use
    /// readRangeInBounds for the cheaper predicate.
    pub inline fn readSlice(self: *const GuestMemory, addr: u32, len: u32) ?[]const u8 {
        return if (self.readRangeInBounds(addr, len)) self.range(addr, len) else null;
    }

    /// `readSlice` for a length known at compile time.
    pub inline fn readArray(self: *const GuestMemory, comptime len: comptime_int, addr: u32) ?*const [len]u8 {
        return self.hostBytes(addr, len);
    }

    /// Get a mutable slice of guest memory. All-or-nothing, as readSlice, and
    /// additionally refused when any byte of the range falls in a
    /// write-protected PE section, matching the write8/write16/write32 paths.
    pub fn writeSlice(self: *GuestMemory, addr: u32, len: u32) ?[]u8 {
        return if (self.writeRangeAllowed(addr, len)) self.mutRange(addr, len) else null;
    }

    /// Register a writable address range (PE section with IMAGE_SCN_MEM_WRITE).
    /// Returns false when the range was dropped for lack of capacity; the
    /// caller must treat that as fatal, because a dropped section stays
    /// write-protected and the guest's writes to it are discarded.
    pub fn addWritableSection(self: *GuestMemory, start: u32, end: u32) bool {
        if (self.writable_section_count >= self.writable_sections.len) return false;
        self.writable_sections[self.writable_section_count] = .{ start, end };
        self.writable_section_count += 1;
        return true;
    }

    /// Check if a guest address is write-protected. Addresses outside the PE
    /// image (stack, heap, thunks) are always writable.
    pub inline fn isWriteProtected(self: *const GuestMemory, addr: u32) bool {
        if (self.pe_image_end == 0) return false;
        if (addr < self.base_addr or addr >= self.pe_image_end) return false;
        for (self.writable_sections[0..self.writable_section_count]) |r| {
            if (addr >= r[0] and addr < r[1]) return false;
        }
        return true;
    }

    /// Lowest address at or above which every in-bounds address is writable.
    /// Extends downward from `pe_image_end` across contiguous trailing writable
    /// sections (`.data`/`.bss`), covering data, stack, and heap with one compare.
    pub fn writableTailStart(self: *const GuestMemory) u32 {
        if (self.pe_image_end == 0) return 0;
        var tail = self.pe_image_end;
        var progress = true;
        while (progress) {
            progress = false;
            for (self.writable_sections[0..self.writable_section_count]) |r| {
                if (r[0] < tail and r[1] >= tail) {
                    tail = r[0];
                    progress = true;
                }
            }
        }
        return tail;
    }

    /// Largest registered writable PE section `[start, start+len)` (typically
    /// `.data`/`.bss`), enabling an O(1) range check ahead of `isWriteProtected`.
    pub fn primaryWritableRange(self: *const GuestMemory) struct { start: u32, len: u32 } {
        var best_start: u32 = 0;
        var best_len: u32 = 0;
        for (self.writable_sections[0..self.writable_section_count]) |r| {
            const len = r[1] -| r[0];
            if (len > best_len) {
                best_start = r[0];
                best_len = len;
            }
        }
        return .{ .start = best_start, .len = best_len };
    }

    /// True when `[start, start+len)` lies entirely in a non-writable PE image
    /// region that guest stores cannot modify.
    pub fn isReadOnlyRange(self: *const GuestMemory, start: u32, len: u32) bool {
        if (self.native_linear or self.pe_image_end == 0 or len == 0) return false;
        const end = @as(u64, start) + len;
        if (start < self.base_addr or end > self.pe_image_end) return false;
        for (self.writable_sections[0..self.writable_section_count]) |r| {
            if (@as(u64, r[0]) < end and @as(u64, r[1]) > start) return false;
        }
        return true;
    }

    /// True when every byte in [addr, addr+len) reads as in-bounds guest
    /// memory. Used to gate bulk copies; a false result means element-wise
    /// handling is required (partial ranges no-op per byte).
    pub fn readRangeInBounds(self: *const GuestMemory, addr: u32, len: u64) bool {
        if (len == 0) return true;
        // Reject ranges that wrap the 32-bit address space.
        if (@as(u64, addr) + len > 0x100000000) return false;
        if (self.native_linear) return addr >= 4096;
        const a = self.translate(addr) orelse return false;
        return a + len <= self.base.len;
    }

    /// True when every byte in [addr, addr+len) can be written: in bounds and
    /// not inside a write-protected PE region. Walks the writable-section
    /// intervals to cover the range exactly.
    pub fn writeRangeAllowed(self: *const GuestMemory, addr: u32, len: u64) bool {
        if (!self.readRangeInBounds(addr, len)) return false;
        // Outside the protected image everything is writable.
        if (len == 0 or self.native_linear or addr >= self.pe_image_end) return true;
        // Greedy walk over at most MAX_WRITABLE_SECTIONS sections.
        var at: u64 = addr;
        const end = @min(@as(u64, addr) + len, self.pe_image_end);
        while (at < end) {
            for (self.writable_sections[0..self.writable_section_count]) |r| {
                if (r[0] <= at and at < r[1]) {
                    at = r[1];
                    break;
                }
            } else return false;
        }
        return true;
    }

    /// Mutable slice over an already-validated in-bounds guest range
    /// (see readRangeInBounds/writeRangeAllowed). Both checks accept an empty
    /// range at any address, so an empty one is answered without forming a
    /// pointer from `addr`.
    pub fn mutRange(self: *const GuestMemory, addr: u32, len: usize) []u8 {
        if (len == 0) return &.{};
        if (self.native_linear) return @as([*]u8, @ptrFromInt(addr))[0..len];
        const a = addr -% self.base_addr;
        return self.base[a..][0..len];
    }

    /// Read-only slice over an already-validated in-bounds guest range; empty
    /// for `len == 0` at any address, as `mutRange`.
    pub fn range(self: *const GuestMemory, addr: u32, len: usize) []const u8 {
        return self.mutRange(addr, len);
    }
};

// Tests

const testing = @import("std").testing;

test "guest memory: read/write 8-bit" {
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    mem.write8(0, 0xAB);
    try testing.expectEqual(@as(u8, 0xAB), mem.read8(0));
}

test "guest memory: read/write 16-bit little-endian" {
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    mem.write16(2, 0xBEEF);
    try testing.expectEqual(@as(u16, 0xBEEF), mem.read16(2));
    try testing.expectEqual(@as(u8, 0xEF), buf[2]);
    try testing.expectEqual(@as(u8, 0xBE), buf[3]);
}

test "guest memory: read/write 32-bit little-endian" {
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    mem.write32(4, 0xDEADBEEF);
    try testing.expectEqual(@as(u32, 0xDEADBEEF), mem.read32(4));
    try testing.expectEqual(@as(u8, 0xEF), buf[4]);
    try testing.expectEqual(@as(u8, 0xBE), buf[5]);
    try testing.expectEqual(@as(u8, 0xAD), buf[6]);
    try testing.expectEqual(@as(u8, 0xDE), buf[7]);
}

test "guest memory: out of bounds returns zero/no-ops" {
    var buf: [4]u8 = @splat(0xA5);
    var mem = GuestMemory{ .base = &buf };
    try testing.expectEqual(@as(u8, 0), mem.read8(100));
    try testing.expectEqual(@as(u32, 0), mem.read32(100));
    // The write must not land anywhere, not even clamped into the buffer.
    mem.write32(100, 0xDEAD);
    for (buf) |byte| try testing.expectEqual(@as(u8, 0xA5), byte);
}

test "guest memory: unaligned multi-byte access matches little-endian layout" {
    // Guest operands are unaligned freely; the fast path loads them natively,
    // so every offset in the range must still produce the same bytes.
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    // 0..8 so the widest access (8 bytes) stays inside the buffer at every
    // offset, aligned and unaligned alike.
    for (0..9) |i| {
        const off: u32 = @intCast(i);
        mem.write32(off, 0xDEADBEEF);
        try testing.expectEqual(@as(u8, 0xEF), buf[off]);
        try testing.expectEqual(@as(u8, 0xBE), buf[off + 1]);
        try testing.expectEqual(@as(u8, 0xAD), buf[off + 2]);
        try testing.expectEqual(@as(u8, 0xDE), buf[off + 3]);
        try testing.expectEqual(@as(u32, 0xDEADBEEF), mem.read32(off));

        mem.write16(off, 0xBEEF);
        try testing.expectEqual(@as(u8, 0xEF), buf[off]);
        try testing.expectEqual(@as(u8, 0xBE), buf[off + 1]);
        try testing.expectEqual(@as(u16, 0xBEEF), mem.read16(off));

        mem.store(u64, off, 0xDEADBEEFCAFEBABE);
        try testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), mem.load(u64, off));
        try testing.expectEqual(@as(u32, 0xCAFEBABE), mem.read32(off));
        try testing.expectEqual(@as(u32, 0xDEADBEEF), mem.read32(off + 4));
    }
}

test "guest memory: non-zero base_addr translation" {
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x00400000 };
    mem.write32(0x00400004, 0xCAFEBABE);
    try testing.expectEqual(@as(u32, 0xCAFEBABE), mem.read32(0x00400004));
    // Verify raw buffer position (offset 4 from base)
    try testing.expectEqual(@as(u8, 0xBE), buf[4]);
    try testing.expectEqual(@as(u8, 0xBA), buf[5]);
}

test "guest memory: read64/write64" {
    var buf: [16]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    mem.store(u64, 0, 0xDEADBEEFCAFEBABE);
    try testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), mem.load(u64, 0));
    // Low 32 bits at offset 0, high 32 bits at offset 4
    try testing.expectEqual(@as(u32, 0xCAFEBABE), mem.read32(0));
    try testing.expectEqual(@as(u32, 0xDEADBEEF), mem.read32(4));
}

test "guest memory: an empty range at an unmapped address is an empty slice" {
    // REP MOVS/STOS with ECX=0 validates and slices a zero-length range at
    // whatever ESI/EDI hold, often 0. Both checks accept any empty range, so
    // slicing must not form a pointer from the address.
    var buf: [8]u8 = @splat(0);
    var below_base = GuestMemory{ .base = &buf, .base_addr = 0x1000 };
    var linear = GuestMemory{ .base = &buf, .native_linear = true };
    for ([_]*GuestMemory{ &below_base, &linear }) |mem| {
        try testing.expect(mem.readRangeInBounds(0, 0) and mem.writeRangeAllowed(0, 0));
        try testing.expectEqual(@as(usize, 0), mem.range(0, 0).len);
        try testing.expectEqual(@as(usize, 0), mem.mutRange(0, 0).len);
    }
}

test "guest memory: readDwords fills the in-bounds prefix and zeroes the rest" {
    // The span runs past the buffer end: dwords inside land, the rest
    // read as zero like repeated read32, and the count says where the
    // readable prefix stopped.
    var buf: [24]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x1000 };
    mem.write32(0x1000, 0x11223344);
    mem.write32(0x1004, 0xCAFEBABE);
    mem.write32(0x1014, 0x0BADF00D);
    var out: [16]u32 = @splat(0xDEAD);
    try testing.expectEqual(@as(usize, 6), mem.readDwords(0x1000, &out));
    try testing.expectEqual(@as(u32, 0x11223344), out[0]);
    try testing.expectEqual(@as(u32, 0xCAFEBABE), out[1]);
    try testing.expectEqual(@as(u32, 0x0BADF00D), out[5]);
    // Truncated dword at the buffer end is not read (24 = 6 whole dwords),
    // and slots past the prefix are zeroed, not left holding 0xDEAD.
    try testing.expectEqual(@as(u32, 0), out[6]);
    try testing.expectEqual(@as(u32, 0), out[15]);

    // Below the mapping the whole block is zero, matching read32.
    var low: [16]u32 = @splat(0xDEAD);
    try testing.expectEqual(@as(usize, 0), mem.readDwords(0x0800, &low));
    try testing.expectEqual(@as(u32, 0), low[0]);
}

test "guest memory: readDwords on native_linear guards the null page" {
    var buf: [16]u8 = undefined;
    var mem = GuestMemory{ .base = &buf, .native_linear = true };
    var out: [16]u32 = @splat(0xDEAD);
    try testing.expectEqual(@as(usize, 0), mem.readDwords(0, &out));
    try testing.expectEqual(@as(u32, 0), out[0]);
    // A readable host address fills all sixteen slots. The guest address
    // is 32-bit, so a host pointer above 4 GiB cannot be named; on such a
    // host this leg is skipped (the null-page guard above is the point).
    if (@intFromPtr(&out) > std.math.maxInt(u32)) return;
    var words: [16]u32 = @splat(0);
    for (0..16) |i| words[i] = @intCast(0xA0000000 + i);
    const n = mem.readDwords(@intCast(@intFromPtr(&words)), &out);
    try testing.expectEqual(@as(usize, 16), n);
    try testing.expectEqualDeep(words, out);
}

test "guest memory: readSlice refuses a range that straddles the end" {
    var buf: [8]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    // A short read would hand the caller fewer bytes than it asked for and
    // every index into it would be a host out-of-bounds access.
    try testing.expect(mem.readSlice(6, 4) == null);
    try testing.expect(mem.readSlice(8, 1) == null);
    try testing.expect(mem.readSlice(4, 4) != null);
    try testing.expectEqual(@as(usize, 4), mem.readSlice(4, 4).?.len);
}

test "guest memory: writeSlice honours PE section write protection" {
    var buf: [128]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .pe_image_end = 64 };
    try testing.expect(mem.addWritableSection(16, 48));

    const ok = mem.writeSlice(16, 32).?;
    ok[0] = 0xAB;
    try testing.expectEqual(@as(u8, 0xAB), buf[16]);

    // Same ranges the element-wise writers refuse.
    try testing.expect(mem.writeSlice(0, 16) == null);
    try testing.expect(mem.writeSlice(48, 16) == null);
    try testing.expect(mem.writeSlice(60, 8) == null);
    try testing.expect(mem.writeSlice(64, 8) != null);
}

test "guest memory: readSlice returns correct view" {
    var buf = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22 };
    var mem = GuestMemory{ .base = &buf };
    const slice = mem.readSlice(2, 4).?;
    try testing.expectEqual(@as(usize, 4), slice.len);
    try testing.expectEqual(@as(u8, 0xCC), slice[0]);
    try testing.expectEqual(@as(u8, 0xDD), slice[1]);
    // Out of bounds returns null
    try testing.expect(mem.readSlice(100, 4) == null);
}

test "guest memory: guestAlloc bump allocator" {
    var buf: [256]u8 = @splat(0xAA);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x1000, .heap_start = 64, .heap_cursor = 64 };
    const addr1 = mem.guestAlloc(8);
    try testing.expect(addr1 != 0);
    try testing.expectEqual(@as(u32, 0x1000 + 64), addr1);
    // Allocated area should be zeroed
    try testing.expectEqual(@as(u8, 0), buf[64]);
    // Second allocation should be after the first (16-byte aligned)
    const addr2 = mem.guestAlloc(4);
    try testing.expectEqual(@as(u32, 0x1000 + 80), addr2); // 8 rounded up to 16
    // Allocation beyond buffer should return 0
    try testing.expectEqual(@as(u32, 0), mem.guestAlloc(1024));
}

test "guest memory: freed block reuses exact size without advancing cursor" {
    var buf: [256]u8 = @splat(0xAA);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x1000, .heap_start = 64, .heap_cursor = 64 };
    const a = mem.guestAlloc(32);
    try testing.expect(a != 0);
    const cursor_after_a = mem.heap_cursor;
    @memset(buf[64..96], 0xFF);
    mem.guestFreeSized(a, 32);
    const b = mem.guestAlloc(32);
    try testing.expectEqual(a, b);
    try testing.expectEqual(cursor_after_a, mem.heap_cursor);
    try testing.expectEqual(@as(u8, 0), buf[64]); // zeroed on reuse
    // A different size does not claim the block; cursor advances.
    mem.guestFreeSized(b, 32);
    const c = mem.guestAlloc(48);
    try testing.expect(c != a);
    try testing.expect(mem.heap_cursor > cursor_after_a);
    // Bad frees are ignored.
    mem.guestFreeSized(0x1000 + 8, 32);
    mem.guestFreeSized(0x1000 + 200, 32);
}

test "guest memory: guestAlloc returns 0 when heap not configured" {
    var buf: [64]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    // heap_start == 0 means heap is not configured
    try testing.expectEqual(@as(u32, 0), mem.guestAlloc(16));
}

test "guest memory: guestAlloc rejects sizes that overflow u32" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x1000, .heap_start = 64, .heap_cursor = 64 };
    // A guest-supplied size near u32 max must fail cleanly (return 0),
    // not overflow the alignment computation into a bogus allocation.
    try testing.expectEqual(@as(u32, 0), mem.guestAlloc(0xFFFFFFF0));
    try testing.expectEqual(@as(u32, 0), mem.guestAlloc(0xFFFFFFFF));
    try testing.expectEqual(@as(u32, 64), mem.heap_cursor); // state unchanged
}

test "guest memory: write protection blocks writes to PE image" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0, .pe_image_end = 128 };
    // No writable sections registered: writes inside PE image should be blocked
    mem.write8(64, 0xFF);
    try testing.expectEqual(@as(u8, 0), buf[64]); // write was blocked

    // Writes outside PE image (>= pe_image_end) should succeed
    mem.write8(128, 0xAB);
    try testing.expectEqual(@as(u8, 0xAB), buf[128]);
}

test "guest memory: writable section allows writes" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0, .pe_image_end = 128 };
    try testing.expect(mem.addWritableSection(32, 96)); // allow writes to range [32, 96)

    // Write inside writable section: should succeed
    mem.write8(64, 0xCD);
    try testing.expectEqual(@as(u8, 0xCD), buf[64]);

    // Write outside writable section but inside PE image: blocked
    mem.write8(16, 0xEF);
    try testing.expectEqual(@as(u8, 0), buf[16]);
}

test "guest memory: read/write 128-bit" {
    var buf: [32]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf };
    const val: u128 = 0xDEADBEEFCAFEBABE_1234567890ABCDEF;
    mem.store(u128, 0, val);
    try testing.expectEqual(val, mem.load(u128, 0));
}

test "guest memory: wide accesses are all-or-nothing at the buffer end" {
    // A 64/128-bit access straddling the end reads as zero and stores
    // nothing, like the narrower reads out of bounds: split into dwords it
    // would give a torn value (live low half, zero high half).
    var buf: [12]u8 = @splat(0xAA);
    var mem = GuestMemory{ .base = &buf };
    try testing.expectEqual(@as(u64, 0), mem.load(u64, 8));
    try testing.expectEqual(@as(u128, 0), mem.load(u128, 4));
    mem.store(u64, 8, 0xDEADBEEFCAFEBABE);
    mem.store(u128, 4, 0xDEADBEEFCAFEBABE_1234567890ABCDEF);
    for (buf) |byte| try testing.expectEqual(@as(u8, 0xAA), byte);

    // The last in-bounds wide accesses still land.
    mem.store(u64, 4, 0xDEADBEEFCAFEBABE);
    try testing.expectEqual(@as(u64, 0xDEADBEEFCAFEBABE), mem.load(u64, 4));
}

test "guest memory: writeSlice returns mutable view" {
    var buf = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var mem = GuestMemory{ .base = &buf };
    const slice = mem.writeSlice(2, 3).?;
    try testing.expectEqual(@as(usize, 3), slice.len);
    slice[0] = 0xAA;
    slice[1] = 0xBB;
    try testing.expectEqual(@as(u8, 0xAA), buf[2]);
    try testing.expectEqual(@as(u8, 0xBB), buf[3]);
    // Out of bounds returns null
    try testing.expect(mem.writeSlice(100, 4) == null);
}

test "guest memory: readRangeInBounds rejects OOB and wrapping ranges" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x0001_0000 };

    try testing.expect(mem.readRangeInBounds(0x0001_0000, 0)); // empty range
    try testing.expect(mem.readRangeInBounds(0x0001_0000, 256)); // exact fit
    try testing.expect(mem.readRangeInBounds(0x0001_00FF, 1)); // last byte
    try testing.expect(!mem.readRangeInBounds(0x0001_00FF, 2)); // straddles end
    try testing.expect(!mem.readRangeInBounds(0x0002_0000, 1)); // past end
    // Ranges wrapping the 32-bit address space must be rejected outright.
    try testing.expect(!mem.readRangeInBounds(0xFFFF_FFFC, 8));
}

test "guest memory: writeRangeAllowed without image protection" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x0001_0000 };

    // No PE image window configured: every in-bounds byte is writable.
    try testing.expect(mem.writeRangeAllowed(0x0001_0000, 0));
    try testing.expect(mem.writeRangeAllowed(0x0001_0000, 256));
    try testing.expect(!mem.writeRangeAllowed(0x0001_0100, 1));
    try testing.expect(!mem.writeRangeAllowed(0xFFFF_FFFC, 8));
}

test "guest memory: writeRangeAllowed requires full writable-section cover in image" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x0001_0000, .pe_image_end = 0x0001_0080 };
    // Image window is [0x10000, 0x10080); only [0x10020, 0x10060) is writable.
    try testing.expect(mem.addWritableSection(0x0001_0020, 0x0001_0060));

    try testing.expect(mem.writeRangeAllowed(0x0001_0030, 8)); // inside section
    try testing.expect(mem.writeRangeAllowed(0x0001_0020, 64)); // exact section span
    try testing.expect(mem.writeRangeAllowed(0x0001_0080, 16)); // fully past image end
    try testing.expect(!mem.writeRangeAllowed(0x0001_0010, 4)); // protected head
    try testing.expect(!mem.writeRangeAllowed(0x0001_0060, 4)); // protected tail gap
    try testing.expect(!mem.writeRangeAllowed(0x0001_0050, 32)); // straddles section edge
    try testing.expect(!mem.writeRangeAllowed(0x0001_0078, 16)); // crosses image end uncovered
}

test "guest memory: writeRangeAllowed chains adjacent writable sections" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x0001_0000, .pe_image_end = 0x0001_0080 };
    try testing.expect(mem.addWritableSection(0x0001_0020, 0x0001_0040));
    try testing.expect(mem.addWritableSection(0x0001_0040, 0x0001_0060));

    try testing.expect(mem.writeRangeAllowed(0x0001_0020, 64)); // both sections chained
    try testing.expect(!mem.writeRangeAllowed(0x0001_0020, 65)); // one byte past the chain
}

test "guest memory: writable section table reports overflow instead of dropping" {
    var buf: [256]u8 = @splat(0);
    var mem = GuestMemory{ .base = &buf, .base_addr = 0x0001_0000, .pe_image_end = 0x0001_0100 };
    for (0..MAX_WRITABLE_SECTIONS) |i| {
        const start: u32 = 0x0001_0000 + @as(u32, @intCast(i)) * 4;
        try testing.expect(mem.addWritableSection(start, start + 4));
    }
    try testing.expectEqual(@as(u8, MAX_WRITABLE_SECTIONS), mem.writable_section_count);
    try testing.expect(!mem.addWritableSection(0x0001_00F0, 0x0001_0100));
    try testing.expectEqual(@as(u8, MAX_WRITABLE_SECTIONS), mem.writable_section_count);
}

test "guest memory: an address below the base does not alias into the image" {
    // A PE whose ImageBase sits near the top of the 32-bit space would fold
    // a low guest address (a null-pointer dereference) onto a small offset
    // inside the image if the subtraction wrapped.
    var buf: [256]u8 = @splat(0xAB);
    var gmem = GuestMemory{ .base = &buf, .base_addr = 0xFFFF0000 };
    try testing.expectEqual(@as(u8, 0xAB), gmem.read8(0xFFFF0000));
    try testing.expectEqual(@as(u32, 0), gmem.read32(0x00001000));
    try testing.expectEqual(@as(u32, 0), gmem.read32(0));
    gmem.write8(0x00001000, 0x11);
    try testing.expectEqual(@as(u8, 0xAB), gmem.base[0]);
    try testing.expect(!gmem.readRangeInBounds(0x00001000, 4));
    try testing.expect(!gmem.writeRangeAllowed(0x00001000, 4));
    try testing.expect(gmem.readSlice(0x00001000, 4) == null);
    try testing.expect(gmem.writeSlice(0x00001000, 4) == null);
}
