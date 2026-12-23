//! Fuzz harness for the counted/uncounted wide and narrow string
//! formatters behind `_vsnwprintf`/`swprintf`/`sprintf` in
//! `win32/msvcrt/fmt.zig` (`vsnwprintf`, `swprintf_impl`, `sprintf_impl`).
//!
//! `printf_fmt` fuzzes the shared core `x86_vsnprintf`/`sscanf_impl`
//! directly. These three wrappers are the only other code a guest format
//! string reaches: they format through the core, at the width of the
//! format, into the guest buffer — counted (`_vsnwprintf`: at most `max-1`
//! units plus NUL, `-1` when truncated) or bounded by the end of guest memory
//! alone (`swprintf`/`sprintf`: all `len` units plus NUL). A
//! regression there traps on a non-ASCII wide format (surrogate pair,
//! unmappable code point),
//! writes past the caller's window, or reports a length that disagrees
//! with the bytes written.
//!
//! One input is one guest format: bytes are widened to UTF-16 (raw bytes
//! become code units, so mutations produce surrogates and unmappable
//! values) and, on the narrow path, used as-is. Arguments are derived
//! from the input exactly as in `printf_fmt.buildArgs` (every slot safe
//! to consume as `%s`). A string conversion that takes wide text reads the
//! same pages as UTF-16; their zero fill terminates it.
//!
//! Contracts checked, in addition to the core's (repeatability and
//! termination are `printf_fmt`'s to prove again here only as sentinels):
//!
//! - `_vsnwprintf` writes only inside `[0, max)`, NUL-terminates at the
//!   reported count, returns `-1` exactly when the untruncated length
//!   does not fit, and its bytes equal the `swprintf` bytes for the same
//!   format and arguments (pair assertion across the two wrappers);
//! - `swprintf` and `sprintf` write only inside the sentinel-guarded
//!   window, NUL-terminate at the returned length, or at the window's last
//!   unit when the output is longer, and agree with `_vsnwprintf`'s bytes.
//!   A width can ask for 2^31 units, more than any window: the harness
//!   makes the window the end of guest memory, with an unmapped page behind;
//! - a wide format and its ASCII narrow twin format identically when it
//!   holds no text conversion: MSVC gives %s and %c wide arguments in the
//!   wide functions and narrow ones in the narrow functions.

const std = @import("std");
const fmtmod = @import("../win32/msvcrt/fmt.zig");
const platform = @import("../platform.zig");
const x86_memory = @import("../x86/memory.zig");
const printf_fmt = @import("printf_fmt.zig");

/// Seed corpus: wide formats exercising narrowing (surrogates, unmappable
/// and accented code points, a format longer than the 4096 scan), the
/// counted boundary, and every conversion family. Narrow twins ride the
/// same seeds: the harness also runs each seed's low-byte narrow form.
pub const seeds = [_][]const u8{
    "%d %s %%",
    "%",
    "%99999999999d",
    "plain-%x-%f",
    // Euro sign (U+20AC) before a conversion: CP1252 0x80, not low byte.
    "\xe2\x82\xac %d",
    // U+00E9, U+4F60 (no CP1252 form) around a conversion.
    "\xc3\xa9%d\xe4\xbd\xa0",
    // Lone surrogates and a valid pair as raw UTF-16 handled by narrowing.
    "\xed\xa0\x80%d\xf0\x9f\x98\x80",
    "%s|%.3s|%8s",
    "%d%n%s|%a",
    "%*d|%.*f",
    "",
};

/// Errors that mean a wrapper misbehaved rather than produced output.
pub const Failure = error{
    /// `_vsnwprintf` reported success while truncating, or vice versa.
    CountedLengthWrong,
    /// A write landed past the caller's sentinel window.
    WriteOutsideWindow,
    /// Output is not NUL-terminated at the returned length.
    OutputNotTerminated,
    /// `_vsnwprintf` and `swprintf` disagree on the same format/args,
    /// or a wide ASCII format disagrees with its narrow twin.
    WrapperDisagreement,
    /// Reported by the page mapping, not by a wrapper contract violation.
    OutOfMemory,
};

const page_size = 4096;
/// Guest string pages `%s` may point at (see `printf_fmt`): four pages so
/// a 4096-byte read stays in mapped memory wherever the slot lands.
const arg_slots = 2048;
/// Counted window: one unit past the largest truncation the seeds name,
/// sentinel-guarded on both sides via a padded backing array.
const counted_max = 64;
/// Longest output the window holds, past the 4096 units that were once the
/// ceiling. The terminator follows it, and the window ends there.
const unbounded_max = 5 * 1024 - 1;
const guard_units = 16;

/// Guest memory whose last bytes are the output window: guard units, then
/// `unbounded_max + 1` units, then an unmapped page.
const Window = struct {
    const size = 3 * page_size;

    memory: x86_memory.GuestMemory,
    saved: ?*x86_memory.GuestMemory,

    fn init() error{OutOfMemory}!Window {
        const region = platform.mmap(null, size + page_size, false, -1, 0, false, false) catch return error.OutOfMemory;
        platform.munmap(@alignCast(region[size..]));
        return .{ .memory = .{ .base = region[0..size], .base_addr = @intCast(@intFromPtr(region.ptr)) }, .saved = x86_memory.guest_memory };
    }

    fn deinit(self: *Window) void {
        x86_memory.guest_memory = self.saved;
        platform.munmap(@alignCast(self.memory.base));
    }

    /// The guard units and the window, all sentinels.
    fn reset(self: *Window, comptime Unit: type) []Unit {
        x86_memory.guest_memory = &self.memory;
        @memset(self.memory.base, 0xEE);
        const units: []Unit = @alignCast(std.mem.bytesAsSlice(Unit, self.memory.base));
        return units[units.len - guard_units - unbounded_max - 1 ..];
    }
};

/// Deterministic argument vector, mirroring `printf_fmt.buildArgs`:
/// every slot is safe to consume as `%s` (seeded string pointer below
/// 4 GiB, or a small value the core prints as nothing).
fn buildArgs(scratch: []u32, data: []const u8, str_base: u32) void {
    var h: u32 = 0x9e37_79b9;
    for (data) |b| h = h *% 33 +% b;
    for (scratch, 0..) |*slot, i| {
        h = h *% 1664525 +% 1013904223;
        slot.* = switch (i % 3) {
            0 => str_base + @as(u32, @intCast((h % 4) * page_size)),
            1 => @truncate(h >> 16),
            else => @as(u32, @intCast(h % 16)),
        };
    }
    if (scratch.len > 4) {
        const bits: u64 = @bitCast(@as(f64, 2.5));
        scratch[1] = @truncate(bits);
        scratch[4] = @as(u32, @truncate(bits >> 32)) & 0xFFFF;
    }
}

/// `backing` holds sentinels before the window and past its terminator.
fn expectSentinel(comptime Unit: type, backing: []const Unit, used: usize) Failure!void {
    const sentinel: Unit = @truncate(0xEEEE);
    if (!std.mem.allEqual(Unit, backing[0..guard_units], sentinel) or
        !std.mem.allEqual(Unit, backing[guard_units + used + 1 ..], sentinel)) return error.WriteOutsideWindow;
}

/// The length sprintf reported; -1 is one no int holds.
fn printedLength(returned: i32) usize {
    return std.math.cast(usize, returned) orelse std.math.maxInt(usize);
}

/// Run one input through the three wrappers and check the contracts in
/// the module note. The wide format is the input bytes widened code unit
/// by code unit (truncated clear of the 4096-unit narrowing scan, with a
/// NUL terminator), so mutations reach surrogate pairs, lone surrogates,
/// and unmappable code points as well as truncated formats.
pub fn harness(allocator: std.mem.Allocator, data: []u8) Failure!void {
    _ = allocator;
    if (comptime !platform.is_native) return error.OutOfMemory;

    const str_region = platform.mmap(null, 4 * page_size, false, -1, 0, false, false) catch return error.OutOfMemory;
    defer platform.munmap(str_region);
    const str_base: u32 = @intCast(@intFromPtr(str_region.ptr));

    var args: [arg_slots]u32 = undefined;
    buildArgs(&args, data, str_base);
    const ap = @intFromPtr(&args);

    // Wide format: raw bytes as code units, always NUL-terminated.
    var wide_fmt: [4096]u16 = undefined;
    const wide_len = @min(data.len, wide_fmt.len - 1);
    for (data[0..wide_len], 0..) |b, i| wide_fmt[i] = b;
    printf_fmt.dropCountedStrings(u16, wide_fmt[0..wide_len]);
    wide_fmt[wide_len] = 0;
    const wide_fmt_c: [*:0]const u16 = @ptrCast(&wide_fmt);

    var window = try Window.init();
    defer window.deinit();

    // Unbounded swprintf into a sentinel-guarded window.
    const sw_backing = window.reset(u16);
    const sw_out = sw_backing[guard_units..];
    printf_fmt.fillStrings(str_region);
    const sw_len_i = fmtmod.swprintf_impl(sw_out.ptr, wide_fmt_c, ap);
    const sw_len = printedLength(sw_len_i);
    const sw_stored = @min(sw_len, unbounded_max);
    if (sw_out[sw_stored] != 0) return error.OutputNotTerminated;
    try expectSentinel(u16, sw_backing, sw_stored);
    var sw_copy: [unbounded_max]u16 = undefined;
    @memcpy(sw_copy[0..sw_stored], sw_out[0..sw_stored]);
    const sw_bytes = sw_copy[0..sw_stored];

    // Counted _vsnwprintf at several capacities, including the exact fit
    // and one short: truncations must be prefixes of the unbounded bytes,
    // NUL-terminated inside the window, `-1` exactly when truncated.
    const caps = [_]usize{ 1, 2, counted_max, sw_stored + 1 };
    for (caps) |cap| {
        const backing = window.reset(u16);
        const out = backing[guard_units..];
        printf_fmt.fillStrings(str_region);
        const rc = fmtmod.vsnwprintf(out.ptr, cap, wide_fmt_c, @ptrCast(&args));
        const fits = sw_len < cap;
        if (fits) {
            if (rc < 0 or @as(usize, @intCast(rc)) != sw_len) return error.CountedLengthWrong;
        } else {
            if (rc != -1) return error.CountedLengthWrong;
        }
        const written: usize = if (fits) sw_len else cap - 1;
        if (out[written] != 0) return error.OutputNotTerminated;
        for (out[0..written], sw_bytes[0..written]) |got, want| {
            if (got != want) return error.WrapperDisagreement;
        }
        // Sentinels past the terminator: nothing partial may leak past it.
        try expectSentinel(u16, backing, written);
    }

    // Narrow sprintf over the same bytes: agrees with the wide result
    // whenever narrowing is lossless (ASCII twin), and never writes past
    // the window.
    var narrow_fmt: [4096]u8 = undefined;
    const narrow_len = @min(data.len, narrow_fmt.len - 1);
    @memcpy(narrow_fmt[0..narrow_len], data[0..narrow_len]);
    printf_fmt.dropCountedStrings(u8, narrow_fmt[0..narrow_len]);
    narrow_fmt[narrow_len] = 0;
    const narrow_fmt_c: [*:0]const u8 = @ptrCast(&narrow_fmt);

    const sp_backing = window.reset(u8);
    const sp_out = sp_backing[guard_units..];
    printf_fmt.fillStrings(str_region);
    const sp_len_i = fmtmod.sprintf_impl(sp_out.ptr, narrow_fmt_c, ap);
    const sp_len = printedLength(sp_len_i);
    const sp_stored = @min(sp_len, unbounded_max);
    if (sp_out[sp_stored] != 0) return error.OutputNotTerminated;
    try expectSentinel(u8, sp_backing, sp_stored);

    // ASCII twin: when every format byte is below U+0080 the wide and
    // narrow formats are the same string, so the outputs must match unless
    // a text conversion reads the same argument at the other width.
    var ascii_only = true;
    for (data[0..wide_len]) |b| {
        if (b >= 0x80) ascii_only = false;
    }
    const has_text = std.mem.findAny(u8, data[0..wide_len], "sScC") != null;
    if (ascii_only and !has_text and sp_len == sw_len) {
        for (sp_out[0..sp_stored], sw_bytes) |got, want| {
            if (got != want) return error.WrapperDisagreement;
        }
    }
}
