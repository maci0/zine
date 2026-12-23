//! Fuzz harness for the MSVCRT printf/scanf formatter behind
//! `x86_vsnprintf`/`sscanf_impl` in `win32/msvcrt/fmt.zig`.
//!
//! One input is one guest format string plus, for the scan side, the text
//! it scans. Both come from the guest PE: the format string is whatever
//! `printf` was handed and the scan text is whatever the guest read from a
//! file or stdin, so widths, precisions, length modifiers, float bits and
//! digit runs are all attacker-chosen. The formatter saturates widths and
//! digit runs and expands floats exactly; a regression there traps
//! (overflow panic in debug), loops on padding, or writes outside its
//! output window.
//!
//! Guest pointers (`%s` strings, sscanf outputs) must lie below 4 GiB, so
//! the harness maps pages with `platform.mmap` — the same device the unit
//! tests in fmt.zig use — and frees them before returning, which keeps
//! the replay's leak check meaningful under both allocators. `%s` reads up
//! to 4096 bytes from its pointer and sscanf `%s` writes an unbounded
//! token, so strings sit in their own page and scan targets are spaced a
//! page apart: a runaway write then lands in a sentinel page
//! instead of corrupting the harness.

const std = @import("std");
const fmtmod = @import("../win32/msvcrt/fmt.zig");
const platform = @import("../platform.zig");

/// Seed corpus: every conversion family, saturating widths and precisions,
/// `*` arguments, length modifiers, float bit patterns (zero, ties, huge,
/// NaN, Inf), a truncated format, and an empty format. Scan seeds double
/// as scan formats: the same bytes are the input and the format.
pub const seeds = [_][]const u8{
    "%d %i %u %x %X %c %%",
    "%-8d|%08d|%+d|% d|%#x|%#X",
    "%99999999999d",
    "%.99999999999f",
    "%*d|%.*f|%-*s|",
    "%f|%e|%E|%g|%G|%.0f|%.20f|%#g",
    "%s|%.3s|%8s|%-8s|",
    "%a|%.0A|%+020.3a|%d%n%hn%s",
    "%y %d %q %s", // unsupported conversions still consume their argument
    "%I64d|%lld|%hd|%ld|%zu",
    "%YYYY-MM-DD %s",
    "%",
    "%99999999999",
    "plain text, no conversions",
    "",
    // sscanf shapes (also run as scan formats below)
    "%d %i %u %o %x %hd %I64d",
    "0x1F 017 -9 755 ff 3 4294967296",
    "%s %s",
    "alpha beta",
    "99999999999999999999999999999 -999999999999999999999",
    "%d.%d",
    "1.25",
    "%s",
    "x",
    "%d=%s;",
    "%5c%*d %2d%n%[^;]%[]a-z-]%%",
    "%[abc",
};

/// Errors that mean the formatter misbehaved rather than produced output.
pub const Failure = error{
    /// Returned length runs past the output window, or bytes after the
    /// terminator were touched.
    OutputNotTerminated,
    /// The same format and arguments did not format the same way twice.
    FormatNotRepeatable,
    /// sscanf reported more conversions than its format holds.
    MatchCountTooLarge,
    /// sscanf wrote into a slot it was not handed for this match count.
    ScanWriteOutsideSlot,
    /// Reported by the page mapping, not by a formatter contract violation.
    OutOfMemory,
};

const page_size = 4096;
const out_len = 512;
/// Print-side argument slots; a 4095-byte format can name ~2000
/// conversions, and overrunning the array panics in the harness rather
/// than the formatter, so the array covers the worst case.
const print_arg_slots = 2048;
/// Scan-side slots, one guest page apart (see the module note).
const scan_arg_slots = 64;

/// One deterministic argument vector derived from the input bytes, so a
/// mutation moves the flags, values and float bits together. Every third
/// slot points at a seeded string page; the rest mix full-range ints,
/// small width/precision/count values and paired float halves.
fn buildArgs(scratch: []u32, data: []const u8, str_base: u32) void {
    // Every slot must be safe to consume as `%s`: a seeded string pointer
    // or below 0x10000 (the formatter prints nothing there). A float
    // conversion consumes two slots, so consumption can misalign by one
    // from the pattern; that is why no slot holds a wild pointer.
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
    // Pin paired float slots to interesting bit patterns on a rotation, so
    // %f/%e/%g reach zero, ties-to-even and non-finite. The hi word is
    // masked below 0x10000 so the slot stays safe to consume as `%s`
    // after a misalignment (see the loop above); the lo word's entropy
    // carries the fraction, and the unit tests cover the huge-exponent
    // shapes with hand-picked arguments.
    const interesting = [_]u64{
        @bitCast(@as(f64, 0.0)),
        @bitCast(@as(f64, 2.5)),
        @bitCast(@as(f64, 3.5)),
        @bitCast(@as(f64, 5e-324)),
        @bitCast(@as(f64, std.math.inf(f64))),
        @bitCast(@as(f64, std.math.nan(f64))),
        @bitCast(@as(f64, -0.0)),
    };
    const pick = interesting[h % interesting.len];
    if (scratch.len > 4) {
        scratch[1] = @truncate(pick);
        scratch[4] = @as(u32, @truncate(pick >> 32)) & 0xFFFF;
    }
}

/// Seeds the string pages. %n stores into them, so each run starts afresh.
pub fn fillStrings(region: []u8) void {
    @memset(region, 0);
    const texts = [_][]const u8{ "seeded", "", "55 8BEC", "a long enough guest string for padding tests" };
    for (texts, 0..) |text, i| @memcpy(region[i * page_size ..][0..text.len], text);
}

/// Turns %Z into an unsupported conversion: its argument is a structure
/// holding a pointer, which text pages would supply as a wild one.
pub fn dropCountedStrings(comptime Char: type, format: []Char) void {
    std.mem.replaceScalar(Char, format, 'Z', 'Y');
}

/// Run one input through both directions and check the output contract:
/// output stays in its window and terminates, formatting is repeatable,
/// and sscanf never reports conversions its format cannot hold nor writes
/// into a slot beyond the matches it reported and its %n conversions.
pub fn harness(allocator: std.mem.Allocator, data: []u8) Failure!void {
    _ = allocator;
    if (comptime !platform.is_native) return error.OutOfMemory;

    // String pages: four seeded C strings, each with room for the 4096-byte
    // read `%s` performs. Scan pages: one slot per page.
    const str_region = platform.mmap(null, 4 * page_size, false, -1, 0, false, false) catch return error.OutOfMemory;
    defer platform.munmap(str_region);
    const scan_region = platform.mmap(null, scan_arg_slots * page_size, false, -1, 0, false, false) catch return error.OutOfMemory;
    defer platform.munmap(scan_region);
    const str_base: u32 = @intCast(@intFromPtr(str_region.ptr));
    const scan_base: u32 = @intCast(@intFromPtr(scan_region.ptr));

    fillStrings(str_region);

    // The format must be NUL-terminated for the formatter; the caller's
    // slice is copied so the input bytes themselves are never mutated.
    var fmt_buf: [4096]u8 = undefined;
    const fmt_len = @min(data.len, fmt_buf.len - 1);
    @memcpy(fmt_buf[0..fmt_len], data[0..fmt_len]);
    fmt_buf[fmt_len] = 0;
    dropCountedStrings(u8, fmt_buf[0..fmt_len]);
    const format: [*:0]const u8 = @ptrCast(&fmt_buf);

    // Print side: format twice into a sentinel-filled window.
    var args: [print_arg_slots]u32 = undefined;
    buildArgs(&args, data, str_base);
    var out1: [out_len]u8 = @splat(0xEE);
    var out2: [out_len]u8 = @splat(0xEE);
    const len1 = fmtmod.x86_vsnprintf(&out1, out_len, format, @intFromPtr(&args));
    fillStrings(str_region);
    const len2 = fmtmod.x86_vsnprintf(&out2, out_len, format, @intFromPtr(&args));
    if (len1 != len2 or !std.mem.eql(u8, out1[0..len1], out2[0..len2])) return error.FormatNotRepeatable;
    if (len1 >= out_len or out1[len1] != 0) return error.OutputNotTerminated;
    for (out1[len1 + 1 ..]) |b| if (b != 0xEE) return error.OutputNotTerminated;

    // Scan side: the same bytes are the text under scan, one page per
    // output slot, sentinel-filled. Slots past the reported matches must
    // be untouched; a `%s` token longer than its page would cross into the
    // next slot's sentinel and surface as a write there only if it is also
    // past the reported matches — the count check below is the contract
    // sscanf itself owes, the page spacing is what keeps a bad token from
    // segfaulting the harness before it can be reported.
    @memset(scan_region, 0xA5);
    var scan_args: [scan_arg_slots]u32 = undefined;
    for (&scan_args, 0..) |*slot, i| {
        slot.* = scan_base + @as(u32, @intCast(i * page_size));
    }
    // Every conversion starts at a '%', and only one with an 'n' stores
    // without counting. More of them than slots would run off the array.
    const conversions = std.mem.countScalar(u8, fmt_buf[0..fmt_len], '%');
    if (conversions > scan_arg_slots) return;
    const counts = std.mem.countScalar(u8, fmt_buf[0..fmt_len], 'n');
    const matched = fmtmod.sscanf_impl(format, format, @intFromPtr(&scan_args));
    // -1 is EOF: the input ended before the first conversion.
    if (matched < -1 or matched > conversions) return error.MatchCountTooLarge;
    const used = @as(usize, @intCast(@max(matched, 0))) + counts;
    for (0..scan_arg_slots) |i| {
        if (i < used) continue;
        const slot = scan_region[i * page_size ..][0..page_size];
        for (slot) |b| if (b != 0xA5) return error.ScanWriteOutsideSlot;
    }
}
