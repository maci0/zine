//! std::basic_string<char>, as MSVCP60.dll exports it.
//!
//! Code compiled with the MSVC 6 headers inlines most of the class, so the objects
//! keep its layout (VC98/Include/xstring): the allocator at +0, then `_Ptr`, `_Len`
//! and `_Res`. The byte before the text counts the other strings that share it, or
//! is `frozen` while a reference into it may be out. Strings built here share
//! nothing; text shared by inlined code is left to its other owners. The blocks
//! come from malloc, because inlined destructors free them.
//!
//! No exception is thrown: a position past the end counts as the end, and a string
//! that cannot grow stays as it is.

const std = @import("std");
const trace = @import("../../trace.zig");
const platform = @import("../../platform.zig");
const x86_memory = @import("../../x86/memory.zig");
const w32cc = @import("../../calling_convention.zig");
const mem = @import("../msvcrt/mem.zig");

const off_ptr = 4;
const off_len = 8;
const off_res = 12;
const frozen = 0xFF;
/// `basic_string::npos`.
pub var npos: u32 = 0xFFFFFFFF;
/// What `c_str` of a string without text points to.
pub var empty: u8 = 0;
pub const empty_name = "?_C@?1??_Nullstr@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@CAPBDXZ@4DB";

fn host(va: u32) [*]u8 {
    return @ptrFromInt(trace.addr(va));
}

fn rd(va: u32) u32 {
    return std.mem.readInt(u32, host(va)[0..4], .little);
}

fn wr(va: u32, v: u32) void {
    std.mem.writeInt(u32, host(va)[0..4], v, .little);
}

fn textOf(this: u32) []const u8 {
    const ptr = rd(this + off_ptr);
    return if (ptr == 0) "" else host(ptr)[0..rd(this + off_len)];
}

fn cString(va: u32) []const u8 {
    return if (va == 0) "" else std.mem.span(@as([*:0]const u8, @ptrCast(host(va))));
}

/// Characters a block for `size` of them has room for, as `_Grow` rounds it.
fn roomFor(size: usize) usize {
    return size | 31;
}

/// The address of unshared, terminated text of `size` characters.
fn newText(size: usize) ?u32 {
    if (size > 0x0FFF_FFFF) return null;
    const block: u32 = @intCast(x86_memory.hostToGuest(@intFromPtr(mem.malloc(roomFor(size) + 2) orelse return null)));
    host(block)[0] = 0;
    host(block)[1 + size] = 0;
    return block + 1;
}

/// Leaves the string without text.
fn drop(this: u32) void {
    const ptr = rd(this + off_ptr);
    if (ptr != 0) {
        const sharers = &host(ptr - 1)[0];
        if (sharers.* == 0 or sharers.* == frozen) mem.free(host(ptr - 1)) else sharers.* -= 1;
    }
    clear(this);
}

fn clear(this: u32) void {
    for ([_]u32{ off_ptr, off_len, off_res }) |field| wr(this + field, 0);
}

fn adopt(this: u32, ptr: u32, size: usize) void {
    drop(this);
    wr(this + off_ptr, ptr);
    wr(this + off_len, @intCast(size));
    wr(this + off_res, @intCast(roomFor(size)));
}

/// Puts `added`, which may be part of the string itself, in place of `count`
/// characters from `at`.
fn splice(this: u32, at: u32, count: u32, added: []const u8) void {
    const old = textOf(this);
    const start = @min(at, old.len);
    const tail = old[start + @min(count, old.len - start) ..];
    const size = start + added.len + tail.len;
    if (size == 0) return drop(this);
    const ptr = newText(size) orelse return;
    const fresh = host(ptr);
    @memcpy(fresh[0..start], old[0..start]);
    @memcpy(fresh[start..][0..added.len], added);
    @memcpy(fresh[start + added.len ..][0..tail.len], tail);
    adopt(this, ptr, size);
}

fn build(this: u32, text: []const u8) u32 {
    clear(this);
    splice(this, 0, 0, text);
    return this;
}

/// `basic_string(const allocator&)`
pub fn construct(this: u32, _: u32) callconv(w32cc.WINAPI) u32 {
    return build(this, "");
}

/// `basic_string(const basic_string&)`
pub fn constructCopy(this: u32, other: u32) callconv(w32cc.WINAPI) u32 {
    return build(this, textOf(other));
}

/// `basic_string(const char*, const allocator&)`
pub fn constructText(this: u32, text: u32, _: u32) callconv(w32cc.WINAPI) u32 {
    return build(this, cString(text));
}

/// `basic_string(const char*, size_type, const allocator&)`
pub fn constructChars(this: u32, chars: u32, count: u32, _: u32) callconv(w32cc.WINAPI) u32 {
    return build(this, if (count == 0) "" else host(chars)[0..count]);
}

/// `basic_string(size_type, char, const allocator&)`
pub fn constructFilled(this: u32, count: u32, char: u32, _: u32) callconv(w32cc.WINAPI) u32 {
    clear(this);
    if (count == 0) return this;
    const ptr = newText(count) orelse return this;
    @memset(host(ptr)[0..count], @truncate(char));
    adopt(this, ptr, count);
    return this;
}

/// `basic_string(const basic_string&, size_type, size_type, const allocator&)`
pub fn constructPart(this: u32, other: u32, at: u32, count: u32, _: u32) callconv(w32cc.WINAPI) u32 {
    const text = textOf(other);
    const start = @min(at, text.len);
    return build(this, text[start..][0..@min(count, text.len - start)]);
}

/// `~basic_string()`
pub fn destroy(this: u32) callconv(w32cc.WINAPI) void {
    drop(this);
}

/// `operator=(const basic_string&)`
pub fn assign(this: u32, other: u32) callconv(w32cc.WINAPI) u32 {
    if (this != other) splice(this, 0, npos, textOf(other));
    return this;
}

/// `operator=(const char*)`
pub fn assignText(this: u32, text: u32) callconv(w32cc.WINAPI) u32 {
    splice(this, 0, npos, cString(text));
    return this;
}

/// `operator+=(const char*)`
pub fn appendText(this: u32, text: u32) callconv(w32cc.WINAPI) u32 {
    splice(this, npos, 0, cString(text));
    return this;
}

/// `operator+=(char)`
pub fn appendChar(this: u32, char: u32) callconv(w32cc.WINAPI) u32 {
    splice(this, npos, 0, &.{@as(u8, @truncate(char))});
    return this;
}

/// `erase(size_type, size_type)`
pub fn erase(this: u32, at: u32, count: u32) callconv(w32cc.WINAPI) u32 {
    splice(this, at, count, "");
    return this;
}

/// `insert(size_type, const char*, size_type)`
pub fn insert(this: u32, at: u32, chars: u32, count: u32) callconv(w32cc.WINAPI) u32 {
    if (count != 0) splice(this, at, 0, host(chars)[0..count]);
    return this;
}

/// `find(const char*, size_type, size_type) const`
pub fn find(this: u32, chars: u32, at: u32, count: u32) callconv(w32cc.WINAPI) u32 {
    const wanted: []const u8 = if (count == 0) "" else host(chars)[0..count];
    const text = textOf(this);
    if (at > text.len) return npos;
    return @intCast(std.mem.findPos(u8, text, at, wanted) orelse return npos);
}

/// `operator[](size_type)`: the text is the string's own from here on, since the
/// reference may be written through.
pub fn index(this: u32, at: u32) callconv(w32cc.WINAPI) u32 {
    const text = textOf(this);
    if (text.len == 0 or at > text.len) return emptyVa();
    const sharers = host(rd(this + off_ptr) - 1)[0];
    if (sharers != 0 and sharers != frozen) splice(this, 0, 0, "");
    const ptr = rd(this + off_ptr);
    host(ptr - 1)[0] = frozen;
    return ptr + at;
}

fn emptyVa() u32 {
    if (comptime platform.uses_guest_memory) {
        const env = @import("../kernel32/state.zig").global_env orelse return 0;
        const exported = env.resolveExport("msvcp60.dll", empty_name) orelse return 0;
        return @intCast(exported.addr);
    }
    return @intCast(@intFromPtr(&empty));
}

/// `operator==(const basic_string&, const char*)`
pub fn equalsText(left: u32, right: u32) callconv(.c) u32 {
    return @intFromBool(std.mem.eql(u8, textOf(left), cString(right)));
}

/// `operator!=(const basic_string&, const char*)`
pub fn differsFromText(left: u32, right: u32) callconv(.c) u32 {
    return equalsText(left, right) ^ 1;
}

/// `operator!=(const basic_string&, const basic_string&)`
pub fn differs(left: u32, right: u32) callconv(.c) u32 {
    return @intFromBool(!std.mem.eql(u8, textOf(left), textOf(right)));
}

/// `operator<(const basic_string&, const basic_string&)`
pub fn isLess(left: u32, right: u32) callconv(.c) u32 {
    return @intFromBool(std.mem.order(u8, textOf(left), textOf(right)) == .lt);
}

const testing = std.testing;

/// Two strings and some characters in one page a 32-bit address reaches.
const Fixture = struct {
    page: []align(4096) u8,
    a: u32,
    b: u32,

    fn init() !Fixture {
        const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
        @memset(page, 0xEE);
        const base: u32 = @intCast(@intFromPtr(page.ptr));
        return .{ .page = page, .a = base, .b = base + 16 };
    }

    fn deinit(self: Fixture) void {
        platform.munmap(self.page);
    }

    fn chars(self: Fixture, text: []const u8) u32 {
        @memcpy(self.page[64..][0..text.len], text);
        self.page[64 + text.len] = 0;
        return self.a + 64;
    }
};

test "basic_string: building, joining, cutting and searching" {
    if (comptime !platform.host_pointers_fit_u32 or !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();

    // The expansion of "$(name)" as Scintilla writes it.
    _ = constructText(f.a, f.chars("<$(name)>"), 0);
    const start = find(f.a, f.chars("$("), 0, 2);
    const end = find(f.a, f.chars(")"), start + 2, 1);
    try testing.expectEqual([2]u32{ 1, 7 }, .{ start, end });
    _ = constructPart(f.b, f.a, start + 2, end - start - 2, 0);
    try testing.expectEqualStrings("name", textOf(f.b));
    _ = erase(f.a, start, end - start + 1);
    _ = insert(f.a, start, f.chars("value"), 5);
    try testing.expectEqualStrings("<value>", textOf(f.a));
    try testing.expectEqual(npos, find(f.a, f.chars("$("), 0, 2));

    _ = appendChar(f.a, '!');
    _ = appendText(f.a, rd(f.a + off_ptr)); // its own text
    try testing.expectEqualStrings("<value>!<value>!", cString(rd(f.a + off_ptr)));
    try testing.expectEqual([4]u32{ 1, 0, 1, 1 }, .{ equalsText(f.b, f.chars("name")), differsFromText(f.b, f.chars("name")), differs(f.a, f.b), isLess(f.a, f.b) });

    _ = assign(f.b, f.a);
    _ = assignText(f.a, f.chars(""));
    try testing.expectEqualStrings("<value>!<value>!", textOf(f.b));
    try testing.expectEqual([2]u32{ 0, 0 }, .{ rd(f.a + off_ptr), rd(f.a + off_len) });
    destroy(f.b);
    _ = constructFilled(f.b, 40, '-', 0);
    try testing.expectEqual([2]u32{ 40, 63 }, .{ rd(f.b + off_len), rd(f.b + off_res) });
    destroy(f.b);
}

test "basic_string: positions past the end and text the guest shares" {
    if (comptime !platform.host_pointers_fit_u32 or !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();

    _ = constructChars(f.a, f.chars("abc"), 3, 0);
    _ = erase(f.a, 9, 1);
    _ = insert(f.a, 9, f.chars("d"), 1);
    try testing.expectEqualStrings("abcd", textOf(f.a));
    try testing.expectEqual(npos, find(f.a, f.chars("d"), 9, 1));
    try testing.expectEqual(@as(u8, 0), host(index(f.a, 9))[0]);

    // An inlined copy: the same text, counted before it.
    const text = rd(f.a + off_ptr);
    @memcpy(f.page[16..32], f.page[0..16]);
    host(text - 1)[0] = 1;
    host(index(f.b, 0))[0] = 'x';
    try testing.expectEqualStrings("abcd", textOf(f.a));
    try testing.expectEqualStrings("xbcd", textOf(f.b));
    try testing.expectEqual([2]u8{ 0, frozen }, .{ host(text - 1)[0], host(rd(f.b + off_ptr) - 1)[0] });
    destroy(f.a);
    destroy(f.b);
}
