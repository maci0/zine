//! Instruction decode cache for the x86 interpreter.
//!
//! Inspired by Blink's OpCache: a hash-indexed cache that maps guest EIP
//! addresses to previously decoded instructions. This eliminates redundant
//! decoding in loops, where the same instructions execute thousands of times.
//!
//! Entries validate the EIP and the complete decode input, including its
//! length, so guest code writes and changed fetch bounds cannot reuse a
//! stale decode.

const decoder = @import("decoder.zig");
const std = @import("std");
const Instruction = decoder.Instruction;

const CACHE_SIZE = 1024;
const MAX_CODE_BYTES = 16;
const CACHE_MASK = CACHE_SIZE - 1;

/// Hash-indexed instruction decode cache. Each entry also holds the `Handler`
/// that `select` picks for its instruction, so the choice is made per decode
/// instead of per execution.
pub fn DecodeCache(comptime Handler: type, comptime select: fn (*const Instruction) Handler) type {
    return struct {
        const Self = @This();

        /// A single cache entry keyed by EIP with the exact decoded bytes.
        pub const Entry = struct {
            eip: u32 = 0,
            code: [MAX_CODE_BYTES]u8 = @splat(0),
            code_len: u8 = 0,
            insn: Instruction = .{},
            handler: Handler = undefined,
        };

        entries: [CACHE_SIZE]Entry = @as([CACHE_SIZE]Entry, @splat(.{})),

        /// Fast hot-path lookup for full 16-byte instruction fetches in `execute.step`.
        /// Validates only the stored instruction bytes (`entry.code_len`, typically 1..6 B)
        /// via unaligned little-endian u64 word compare instead of a 16-byte `mem.eqlBytes`
        /// call, and returns a pointer to avoid copying the 32-byte Instruction.
        pub inline fn lookupEntry(self: *const Self, eip: u32, code: *const [MAX_CODE_BYTES]u8) ?*const Entry {
            const entry = &self.entries[index(eip)];
            const len = entry.code_len;
            if (len == 0 or entry.eip != eip) return null;
            // The first `len` bytes must match; a shift drops the others.
            const low = word(&entry.code, 0) ^ word(code, 0);
            if (len <= 8) return if (low << @intCast((8 - len) * 8) == 0) entry else null;
            const high = word(&entry.code, 8) ^ word(code, 8);
            return if (low == 0 and high << @intCast((16 - len) * 8) == 0) entry else null;
        }

        inline fn word(code: *const [MAX_CODE_BYTES]u8, comptime offset: usize) u64 {
            return std.mem.readInt(u64, code[offset..][0..8], .little);
        }

        /// `lookupEntry` for callers that need only the decoded instruction.
        pub inline fn lookupInsn(self: *const Self, eip: u32, code: *const [MAX_CODE_BYTES]u8) ?*const Instruction {
            return if (self.lookupEntry(eip, code)) |entry| &entry.insn else null;
        }

        /// Fast hot-path store paired with `lookupInsn` for full 16-byte fetches.
        /// Stores `insn.length` bytes (or all 16 bytes for rare >=12-byte decodes
        /// that could approach the fetch boundary) and returns a pointer to the slot.
        pub inline fn storeInsn(self: *Self, eip: u32, code: *const [MAX_CODE_BYTES]u8, insn: Instruction) *const Entry {
            const entry = &self.entries[index(eip)];
            entry.eip = eip;
            entry.code_len = if (insn.length >= 12) MAX_CODE_BYTES else insn.length;
            entry.code = code.*;
            entry.insn = insn;
            entry.handler = select(&entry.insn);
            return entry;
        }

        /// Initialize or clear all cache entries by resetting `code_len = 0`
        /// without copying 52 KiB of default Instruction templates.
        pub fn reset(self: *Self) void {
            for (&self.entries) |*entry| entry.code_len = 0;
        }

        /// Hash function: multiplicative hash with Knuth's golden ratio constant
        /// for better distribution of sequential addresses across buckets.
        inline fn index(eip: u32) usize {
            const h = eip *% 2654435761;
            return @as(usize, (h >> 22)) & CACHE_MASK;
        }
    };
}

// Tests

const testing = std.testing;

fn testSelect(_: *const Instruction) void {}
const TestCache = DecodeCache(void, testSelect);

/// `bytes` as a 16-byte fetch, zero-filled.
fn fetch(bytes: []const u8) [MAX_CODE_BYTES]u8 {
    var code: [MAX_CODE_BYTES]u8 = @splat(0);
    @memcpy(code[0..bytes.len], bytes);
    return code;
}

test "decode_cache: miss on empty cache" {
    var cache = TestCache{};
    try testing.expect(cache.lookupEntry(0x401000, &fetch(&.{0x90})) == null);
    // The highest EIP and address zero with zero bytes are not taken for an
    // empty entry.
    try testing.expect(cache.lookupEntry(0xFFFFFFFF, &fetch(&.{})) == null);
    try testing.expect(cache.lookupEntry(0, &fetch(&.{})) == null);
}

test "decode_cache: hit after store" {
    var cache = TestCache{};
    const code = fetch(&.{ 0xB8, 0x78, 0x56, 0x34, 0x12 });
    for ([_]u32{ 0x401000, 0xFFFFFFFF }) |eip| {
        _ = cache.storeInsn(eip, &code, decoder.decode(&code));
        const result = cache.lookupInsn(eip, &code).?;
        // The decoded MOV EAX immediate, pinned so the entry cannot pass by
        // echoing back whatever store was handed.
        try testing.expectEqual(@as(u16, 0xB8), result.opcode);
        try testing.expectEqual(@as(u32, 0x1234_5678), result.imm);
        try testing.expectEqual(@as(u8, 5), result.length);
    }
}

test "decode_cache: a replaced instruction at the same EIP answers with the new one" {
    var cache = TestCache{};
    const nop = fetch(&.{0x90});
    const int3 = fetch(&.{0xCC});
    _ = cache.storeInsn(0x500000, &nop, decoder.decode(&nop));
    try testing.expect(cache.lookupEntry(0x500000, &int3) == null);
    _ = cache.storeInsn(0x500000, &int3, decoder.decode(&int3));
    try testing.expectEqual(@as(u16, 0xCC), cache.lookupInsn(0x500000, &int3).?.opcode);
    try testing.expect(cache.lookupEntry(0x500000, &nop) == null);
}

test "decode_cache: reset clears every entry" {
    var cache = TestCache{};
    const eips = [_]u32{ 0x401000, 0x402000, 0xFFFFFFFF };
    const code = fetch(&.{0x90});
    for (eips) |eip| _ = cache.storeInsn(eip, &code, decoder.decode(&code));
    for (eips) |eip| try testing.expect(cache.lookupEntry(eip, &code) != null);
    cache.reset();
    for (eips) |eip| try testing.expect(cache.lookupEntry(eip, &code) == null);
}

test "decode_cache: validates every byte of the instruction and none after it" {
    const encodings = [_][]const u8{
        &.{0x90},
        &.{ 0xB8, 1, 0, 0, 0 },
        &.{ 0x81, 0x05, 1, 2, 3, 4, 5, 6, 7, 8 }, // ADD [disp32], imm32
        &.{ 0x26, 0x26, 0x26, 0x26, 0x81, 0x05, 1, 2, 3, 4, 5, 6, 7, 8 },
    };
    for (encodings) |bytes| {
        var cache = TestCache{};
        var code = fetch(bytes);
        const insn = decoder.decode(&code);
        try testing.expectEqual(bytes.len, insn.length);
        _ = cache.storeInsn(0x401000, &code, insn);
        for (&code, 0..) |*byte, i| {
            byte.* ^= 0xFF;
            // 12 bytes and up compare the whole fetch.
            const checked = i < bytes.len or bytes.len >= 12;
            try testing.expectEqual(!checked, cache.lookupEntry(0x401000, &code) != null);
            byte.* ^= 0xFF;
        }
        try testing.expectEqualDeep(insn, cache.lookupInsn(0x401000, &code).?.*);
    }
}
