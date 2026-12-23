const std = @import("std");
const trace = @import("../../trace.zig");

const stub_common = @import("../shared.zig");
const unicase = @import("../../unicase.zig");

/// Implementation status: Partially implemented
pub fn malloc(size: usize) callconv(.c) ?*anyopaque {
    const alloc_size = if (size == 0) 1 else size;
    if (alloc_size > 0x0FFFFFFF) {
        if (trace.enable_tracing) trace.print("MSVCRT: malloc({x}) -> failed (too large) from {x}\n", .{ alloc_size, @returnAddress() });
        return null;
    }
    const ptr = stub_common.raw_alloc(alloc_size) orelse {
        if (trace.enable_tracing) trace.print("MSVCRT: malloc({x}) -> failed (out of memory) from {x}\n", .{ alloc_size, @returnAddress() });
        return null;
    };
    if (trace.enable_tracing) trace.print("MSVCRT: malloc({x}) -> {x} from {x}\n", .{ size, @intFromPtr(ptr), @returnAddress() });
    return ptr;
}

/// Implementation status: Partially implemented
pub fn calloc(num: usize, size: usize) callconv(.c) ?*anyopaque {
    if (@mulWithOverflow(num, size)[1] != 0) return null;
    const total = num * size;
    if (total == 0 or total > 0x0FFFFFFF) return null;
    const ptr = stub_common.raw_alloc(total) orelse return null;
    // raw_alloc zero-initializes on guest (via guestAlloc) and native (heapAlloc memsets)
    if (trace.enable_tracing) trace.print("MSVCRT: calloc({d}, {d}) -> {x}\n", .{ num, size, @intFromPtr(ptr) });
    return ptr;
}

/// Implementation status: Partially implemented (freed blocks recycle by exact size)
pub fn stub_free(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |p| stub_common.raw_free(p);
}

/// Implementation status: Partially implemented
pub fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    if (trace.enable_tracing) trace.print("MSVCRT: realloc({x}, {x})\n", .{ @intFromPtr(ptr), size });
    if (size == 0) {
        stub_free(ptr);
        return null;
    }
    return stub_common.raw_realloc(ptr, size);
}

/// --- ANSI String & Memory ---
pub fn memset(dest: [*]u8, c: i32, count: usize) callconv(.c) [*]u8 {
    if (count > 0) @memset(dest[0..count], @as(u8, @intCast(c & 0xFF)));
    return dest;
}

/// The CRT's memcpy copies overlapping blocks correctly too, and guests built
/// against it rely on that, so it is memmove.
pub const memcpy = memmove;

pub fn memmove(dest: [*]u8, src: [*]const u8, count: usize) callconv(.c) [*]u8 {
    @memmove(dest[0..count], src[0..count]);
    return dest;
}

/// memcmp — byte-wise comparison, no NUL termination semantics
pub fn memcmp(s1: [*]const u8, s2: [*]const u8, count: usize) callconv(.c) i32 {
    var i: usize = 0;
    // Skip equal words, then find the deciding byte. No read passes `count`.
    const word = @sizeOf(usize);
    while (count - i >= word) : (i += word) {
        if (std.mem.readInt(usize, s1[i..][0..word], .little) != std.mem.readInt(usize, s2[i..][0..word], .little)) break;
    }
    while (i < count) : (i += 1) {
        if (s1[i] != s2[i]) return @as(i32, s1[i]) - @as(i32, s2[i]);
    }
    return 0;
}

/// _memicmp — case-insensitive memcmp
pub fn memicmp(s1: [*]const u8, s2: [*]const u8, count: usize) callconv(.c) i32 {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const c1 = unicase.toLowerAnsiByte(s1[i]);
        const c2 = unicase.toLowerAnsiByte(s2[i]);
        if (c1 != c2) return @as(i32, c1) - @as(i32, c2);
    }
    return 0;
}

test "memcmp finds the first difference at every offset and length" {
    var a: [40]u8 = @splat(0x7F);
    var b: [40]u8 = @splat(0x7F);
    for (0..a.len) |at| {
        b[at] = 0x80;
        defer b[at] = 0x7F;
        for (0..a.len + 1) |count| {
            // Unsigned byte order decides, and only inside `count`.
            try std.testing.expectEqual(@as(i32, if (at < count) -1 else 0), memcmp(&a, &b, count));
            try std.testing.expectEqual(@as(i32, if (at < count) 1 else 0), memcmp(&b, &a, count));
        }
    }
}

test "memicmp folds CP1252 letters, not only ASCII" {
    // 0xC9/0xE9 (E-acute in CP1252) compare equal case-insensitively.
    const a = [_]u8{ 0xC9, 'A' };
    const b = [_]u8{ 0xE9, 'a' };
    try std.testing.expectEqual(@as(i32, 0), memicmp(&a, &b, 2));
    const c = [_]u8{'a'};
    const d = [_]u8{'B'};
    try std.testing.expect(memicmp(&c, &d, 1) < 0);
}

test "memcpy copies overlapping blocks as the CRT does" {
    var buf = "abcdef".*;
    _ = memcpy(buf[1..].ptr, &buf, 5);
    try std.testing.expectEqualStrings("aabcde", &buf);
    _ = memcpy(&buf, buf[1..].ptr, 5);
    try std.testing.expectEqualStrings("abcdee", &buf);
    _ = memcpy(&buf, &buf, buf.len);
    try std.testing.expectEqualStrings("abcdee", &buf);
}
