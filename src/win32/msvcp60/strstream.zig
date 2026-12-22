//! std::ostrstream and the basic_ostream<char> inserters MSVCP60.dll exports.
//!
//! Guest code compiled against the MSVC 6 headers inlines most of iostreams:
//! it finds basic_ios through the vbtable, tests _State, edits _Fmtfl, _Wide
//! and _Fillch, and computes pcount() from the put pointers. The objects here
//! therefore keep MSVC 6's layout (VC98/Include/xiosbase, ios, streambuf,
//! strstream), with every pointer a 32-bit guest address.
//!
//! An ostrstream (0x88 bytes):
//!   +0x00 vbptr -> {0, 0x54}
//!   +0x04 strstreambuf (0x50 bytes)
//!   +0x54 basic_ios<char>, the virtual base (0x34 bytes)
//!
//! Virtual calls are not served: the vftables hold zeros, so a guest that
//! calls through one faults at address 0 instead of running stray code.

const std = @import("std");
const trace = @import("../../trace.zig");
const platform = @import("../../platform.zig");
const x86_memory = @import("../../x86/memory.zig");
const w32cc = @import("../../calling_convention.zig");

// ios_base / basic_ios<char>, offsets from the basic_ios subobject.
const ios_state = 0x04;
const ios_fmtfl = 0x0c;
const ios_prec = 0x10;
const ios_wide = 0x14;
const ios_sb = 0x28;
const ios_fillch = 0x30;
const ios_size = 0x34;

// basic_streambuf<char>: each pointer field has an indirect twin
// (_IPnext -> _Pnext) that the inline accessors go through.
const sb_gbeg = 0x04;
const sb_pbeg = 0x08;
const sb_igbeg = 0x0c;
const sb_ipbeg = 0x10;
const sb_gnext = 0x14;
const sb_pnext = 0x18;
const sb_ignext = 0x1c;
const sb_ipnext = 0x20;
const sb_gcnt = 0x24;
const sb_pcnt = 0x28;
const sb_igcnt = 0x2c;
const sb_ipcnt = 0x30;
const strstreambuf_size = 0x50;

// ostrstream.
const os_sb = 0x04;
const os_ios = os_sb + strstreambuf_size;
pub const ostrstream_size = os_ios + ios_size;

// ios_base::iostate and fmtflags (xiosbase).
const badbit = 0x4;
const uppercase = 0x0004;
const showbase = 0x0008;
const showpos = 0x0020;
const left = 0x0040;
const internal = 0x0100;
const dec = 0x0200;
const oct = 0x0400;
const hex = 0x0800;
const skipws = 0x0001;
const basefield = dec | oct | hex;
// ios_base::openmode
const app = 0x08;
/// ios_base's default precision (`_Init`).
const default_precision = 6;

/// Tables guest code reads: the ostrstream vbtable and the vftables it
/// stores into objects. On WASM they are copied into guest memory once.
const Tables = struct {
    vbtable: [2]u32 = .{ 0, os_ios },
    vftable: [4]u32 = @splat(0),
};
var tables: Tables = .{};
var tables_va: u32 = 0;

fn tablesVa() u32 {
    if (comptime platform.is_wasm) {
        if (tables_va == 0) {
            const gmem = x86_memory.guest_memory orelse return 0;
            const va = gmem.guestAlloc(@sizeOf(Tables));
            if (va == 0) return 0;
            for (tables.vbtable, 0..) |v, i| gmem.write32(va + @as(u32, @intCast(i * 4)), v);
            tables_va = va;
        }
        return tables_va;
    }
    // The native image is based at 0x70000000, so its statics are 32-bit
    // addressable.
    return @intCast(@intFromPtr(&tables));
}

fn vbtableVa() u32 {
    return tablesVa() + @offsetOf(Tables, "vbtable");
}

/// The zero-filled vftable exported as basic_ios<char>'s (`??_7...6B@`).
pub fn vftableAddr() usize {
    return @intFromPtr(&tables.vftable);
}

/// `std::_Fpz`, the zero stream position.
pub var fpz: i64 = 0;

fn host(va: u32) [*]u8 {
    return @ptrFromInt(trace.addr(va));
}

fn rd(va: u32) u32 {
    return std.mem.readInt(u32, host(va)[0..4], .little);
}

fn wr(va: u32, v: u32) void {
    std.mem.writeInt(u32, host(va)[0..4], v, .little);
}

/// The basic_ios subobject of a basic_ostream: vbptr[1] is its offset.
fn iosOf(os: u32) u32 {
    return os +% rd(rd(os) +% 4);
}

/// Appends one character to the stream buffer's put area. A full fixed
/// buffer cannot grow (strstreambuf::overflow fails), so the stream goes bad.
fn put(ios: u32, c: u8) void {
    const sb = rd(ios + ios_sb);
    if (sb == 0) {
        wr(ios + ios_state, rd(ios + ios_state) | badbit);
        return;
    }
    const next_slot = rd(sb + sb_ipnext);
    const cnt_slot = rd(sb + sb_ipcnt);
    const next = rd(next_slot);
    const avail: i32 = @bitCast(rd(cnt_slot));
    if (next == 0 or avail <= 0) {
        wr(ios + ios_state, rd(ios + ios_state) | badbit);
        return;
    }
    host(next)[0] = c;
    wr(next_slot, next + 1);
    wr(cnt_slot, @bitCast(avail - 1));
}

/// Writes `text` padded to the stream's width with its fill character, then
/// resets the width, as the formatted inserters do. `prefix` leading bytes
/// (a sign or base prefix) stay ahead of the fill under `internal`.
fn putPadded(os: u32, text: []const u8, prefix: usize) u32 {
    const ios = iosOf(os);
    if (rd(ios + ios_state) != 0) return os; // the sentry fails
    const width: i32 = @bitCast(rd(ios + ios_wide));
    const pad: usize = if (width > 0 and @as(usize, @intCast(width)) > text.len) @as(usize, @intCast(width)) - text.len else 0;
    const fill = host(ios + ios_fillch)[0];
    const flags = rd(ios + ios_fmtfl);
    if (flags & left != 0) {
        for (text) |c| put(ios, c);
        for (0..pad) |_| put(ios, fill);
    } else if (flags & internal != 0) {
        for (text[0..prefix]) |c| put(ios, c);
        for (0..pad) |_| put(ios, fill);
        for (text[prefix..]) |c| put(ios, c);
    } else {
        for (0..pad) |_| put(ios, fill);
        for (text) |c| put(ios, c);
    }
    wr(ios + ios_wide, 0);
    return os;
}

/// Formats an integer the way num_put does, through printf's rules: `d`
/// for a signed value and `u` for an unsigned one in decimal, `o`/`x`/`X`
/// with the `#` prefix under showbase, and `+` under showpos for `d`.
fn putInteger(os: u32, value: i64, signed: bool) u32 {
    const flags = rd(iosOf(os) + ios_fmtfl);
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var prefix: usize = 0;
    switch (flags & basefield) {
        hex, oct => {
            const bits: u32 = @truncate(@as(u64, @bitCast(value)));
            const is_hex = flags & basefield == hex;
            if (flags & showbase != 0 and bits != 0) {
                const p = if (!is_hex) "0" else if (flags & uppercase != 0) "0X" else "0x";
                w.writeAll(p) catch unreachable;
                prefix = p.len;
            }
            const case: std.fmt.Case = if (flags & uppercase != 0) .upper else .lower;
            w.printIntAny(bits, if (is_hex) 16 else 8, case, .{}) catch unreachable;
        },
        else => {
            if (signed and value < 0) {
                w.writeByte('-') catch unreachable;
                prefix = 1;
            } else if (signed and flags & showpos != 0) {
                w.writeByte('+') catch unreachable;
                prefix = 1;
            }
            w.printIntAny(@abs(value), 10, .lower, .{}) catch unreachable;
        },
    }
    return putPadded(os, w.buffered(), prefix);
}

/// `ostrstream::ostrstream(char *, streamsize, openmode)`. The trailing
/// argument is MSVC's most-derived flag: zero when a derived constructor
/// has already built the virtual base.
pub fn construct(this: u32, buf: u32, size: i32, mode: u32, most_derived: u32) callconv(w32cc.WINAPI) u32 {
    const t = tablesVa();
    if (most_derived != 0) {
        wr(this, vbtableVa());
        @memset(host(this + os_ios)[0..ios_size], 0);
        const ios = this + os_ios;
        wr(ios, t + @offsetOf(Tables, "vftable"));
        wr(ios + ios_fmtfl, skipws | dec);
        wr(ios + ios_prec, default_precision);
        wr(ios + ios_sb, this + os_sb);
        host(ios + ios_fillch)[0] = ' ';
    }

    // strstreambuf(buf, size, buf + (app ? strlen(buf) : 0)): the get area
    // is [buf, put start), the put area [put start, buf + size). A size of
    // zero means strlen(buf), a negative one an unbounded buffer.
    const sb = this + os_sb;
    @memset(host(sb)[0..strstreambuf_size], 0);
    wr(sb, t + @offsetOf(Tables, "vftable"));
    var len: u32 = 0;
    if (mode & app != 0 and buf != 0) {
        while (host(buf)[len] != 0) len += 1;
    }
    const n: u32 = if (size > 0) @intCast(size) else if (size == 0) blk: {
        var l: u32 = 0;
        while (host(buf)[l] != 0) l += 1;
        break :blk l;
    } else std.math.maxInt(i32);
    const p = buf + len;
    wr(sb + sb_gbeg, buf);
    wr(sb + sb_gnext, buf);
    wr(sb + sb_gcnt, len);
    wr(sb + sb_pbeg, p);
    wr(sb + sb_pnext, p);
    wr(sb + sb_pcnt, n - len);
    wr(sb + sb_igbeg, sb + sb_gbeg);
    wr(sb + sb_ignext, sb + sb_gnext);
    wr(sb + sb_igcnt, sb + sb_gcnt);
    wr(sb + sb_ipbeg, sb + sb_pbeg);
    wr(sb + sb_ipnext, sb + sb_pnext);
    wr(sb + sb_ipcnt, sb + sb_pcnt);
    return this;
}

/// `ostrstream::~ostrstream()`, `basic_ios::~basic_ios()` and
/// `ios_base::~ios_base()`: a fixed buffer owns no storage, so there is
/// nothing to release. `this` is the basic_ios subobject.
pub fn destroy(this: u32) callconv(w32cc.WINAPI) void {
    _ = this;
}

pub fn putUnsignedLong(this: u32, v: u32) callconv(w32cc.WINAPI) u32 {
    return putInteger(this, v, false);
}

pub fn putUnsignedInt(this: u32, v: u32) callconv(w32cc.WINAPI) u32 {
    return putInteger(this, v, false);
}

pub fn putInt(this: u32, v: i32) callconv(w32cc.WINAPI) u32 {
    return putInteger(this, v, true);
}

pub fn putUnsignedShort(this: u32, v: u32) callconv(w32cc.WINAPI) u32 {
    return putInteger(this, @as(u16, @truncate(v)), false);
}

/// A short prints as its unsigned bits in octal and hex (MSVC 6 ostream).
pub fn putShort(this: u32, v: u32) callconv(w32cc.WINAPI) u32 {
    const s: i16 = @bitCast(@as(u16, @truncate(v)));
    const base = rd(iosOf(this) + ios_fmtfl) & basefield;
    if (base == oct or base == hex) return putInteger(this, @as(u16, @bitCast(s)), false);
    return putInteger(this, s, true);
}

/// `operator<<(ostream&, char)`.
pub fn putChar(os: u32, c: u32) callconv(.c) u32 {
    const ch = [1]u8{@truncate(c)};
    return putPadded(os, &ch, 0);
}

/// `operator<<(ostream&, const char *)`.
pub fn putString(os: u32, s: u32) callconv(.c) u32 {
    var len: usize = 0;
    while (host(s)[len] != 0) len += 1;
    return putPadded(os, host(s)[0..len], 0);
}

/// `std::ends`: a NUL, unpadded.
pub fn ends(os: u32) callconv(.c) u32 {
    const ios = iosOf(os);
    if (rd(ios + ios_state) == 0) put(ios, 0);
    return os;
}

/// The manipulator `setw` hands back: sets the width.
pub fn setWidth(ios: u32, n: i32) callconv(.c) void {
    wr(ios + ios_wide, @bitCast(n));
}

/// Resolves the guest-callable address of `setWidth`, registered under
/// `setw_fn_name`. Filled in by msvcp60.register's caller at first use.
pub var setw_fn_va: u32 = 0;
pub const setw_fn_name = "zine_setw_fn";

/// `setw(int)` returns `_Smanip<int>{ _Pf, _Manarg }` through the hidden
/// result pointer; the guest then calls `_Pf(ios_base&, _Manarg)` itself.
pub fn setw(result: u32, n: i32) callconv(.c) u32 {
    if (setw_fn_va == 0) setw_fn_va = resolveSetWidth();
    wr(result, setw_fn_va);
    wr(result + 4, @bitCast(n));
    return result;
}

fn resolveSetWidth() u32 {
    const state = @import("../kernel32/state.zig");
    const loader = @import("../../loader/loader.zig");
    const genv = state.global_env orelse return 0;
    const exp = genv.resolveExport("msvcp60.dll", setw_fn_name) orelse return 0;
    return @intCast(loader.allocThunkForExport(exp, "msvcp60.dll", setw_fn_name));
}

// Tests

const testing = std.testing;

/// An ostrstream over a 32-byte buffer, both in one low page (32-bit
/// addressable on an x86_64 host).
const Fixture = struct {
    page: []align(4096) u8,
    os: u32,
    buf: u32,

    fn init() !Fixture {
        const page = try platform.mmap(null, 4096, false, -1, 0, false, false);
        @memset(page, 0xEE);
        const base: u32 = @intCast(@intFromPtr(page.ptr));
        const f: Fixture = .{ .page = page, .os = base, .buf = base + 0x200 };
        _ = construct(f.os, f.buf, 32, 2, 1);
        return f;
    }

    fn deinit(f: Fixture) void {
        platform.munmap(f.page);
    }

    /// pcount() and the text, read the way the inlined guest code reads them.
    fn text(f: Fixture) []const u8 {
        const pptr = rd(rd(f.os + os_sb + sb_ipnext));
        const pbase = rd(rd(f.os + os_sb + sb_ipbeg));
        return host(pbase)[0 .. pptr - pbase];
    }

    fn ios(f: Fixture) u32 {
        return iosOf(f.os);
    }
};

test "ostrstream: layout matches what MSVC 6 code inlines" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    try testing.expectEqual(@as(u32, 0x88), ostrstream_size);
    // vbptr[1] locates basic_ios; its _State starts good and its streambuf
    // is the embedded one.
    try testing.expectEqual(f.os + 0x54, f.ios());
    try testing.expectEqual(@as(u32, 0), rd(f.ios() + ios_state));
    try testing.expectEqual(f.os + 4, rd(f.ios() + ios_sb));
    try testing.expectEqualStrings("", f.text());
}

test "ostrstream: strings, characters and integers honor width, fill and base" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    const ios = f.ios();

    @memcpy(host(f.buf + 0x100)[0..4], "mov\x00");
    _ = putString(f.os, f.buf + 0x100);
    _ = putChar(f.os, ' ');
    // setfill('0'), hex, setw(8), the way MSDIS110 inlines them.
    host(ios + ios_fillch)[0] = '0';
    wr(ios + ios_fmtfl, (rd(ios + ios_fmtfl) & ~@as(u32, basefield)) | hex);
    setWidth(ios, 8);
    _ = putUnsignedLong(f.os, 0x1234ab);
    try testing.expectEqualStrings("mov 001234ab", f.text());
    // The width applies to one insertion only.
    _ = putUnsignedInt(f.os, 0xff);
    try testing.expectEqualStrings("mov 001234abff", f.text());
    // dec with a negative int and a short.
    wr(ios + ios_fmtfl, (rd(ios + ios_fmtfl) & ~@as(u32, basefield)) | dec);
    _ = putInt(f.os, @bitCast(@as(i32, -5)));
    _ = putShort(f.os, 0xffff);
    try testing.expectEqualStrings("mov 001234abff-5-1", f.text());
    _ = ends(f.os);
    try testing.expectEqual(@as(u8, 0), host(f.buf)[18]);
}

test "ostrstream: a short in hex prints its unsigned bits, uppercase with showbase" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    const ios = f.ios();
    wr(ios + ios_fmtfl, hex | showbase | uppercase);
    _ = putShort(f.os, 0xfffe);
    _ = putChar(f.os, ',');
    _ = putUnsignedShort(f.os, 0);
    try testing.expectEqualStrings("0XFFFE,0", f.text());
}

test "ostrstream: a full fixed buffer sets badbit and stops writing" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    for (0..40) |_| _ = putChar(f.os, 'x');
    try testing.expectEqual(@as(usize, 32), f.text().len);
    try testing.expect(rd(f.ios() + ios_state) & badbit != 0);
    // The NUL past the end is dropped; the byte after the buffer is intact.
    _ = ends(f.os);
    try testing.expectEqual(@as(u8, 0xEE), host(f.buf)[32]);
}

test "ostrstream: setw returns the manipulator by hidden pointer" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const f = try Fixture.init();
    defer f.deinit();
    const saved = setw_fn_va;
    defer setw_fn_va = saved;
    setw_fn_va = 0x1234;
    const result = f.buf + 0x300;
    try testing.expectEqual(result, setw(result, 9));
    try testing.expectEqual(@as(u32, 0x1234), rd(result));
    try testing.expectEqual(@as(u32, 9), rd(result + 4));
}
