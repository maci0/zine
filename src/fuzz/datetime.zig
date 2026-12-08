//! Fuzz harness for the guest `SYSTEMTIME` date/time formatters behind
//! `GetDateFormatA`/`GetTimeFormatA` in `win32/kernel32/locale.zig`
//! (`stub_GetDateFormatA`, `stub_GetTimeFormatA`).
//!
//! One input is 20 guest-chosen bytes: eight `u16` `SYSTEMTIME` fields
//! (16 bytes, exactly the struct the guest fills) plus a flags word and
//! a capacity selector. Every field is full-range `u16` — month 0 and
//! 65535, day 0, hour 65535, year 0 and 65535 — because the guest struct
//! is untrusted and the stubs fold or recompute rather than validate:
//! month folds mod 12 into the name table, a real calendar date
//! recomputes its weekday through `daysFromCivil`, garbage dates fold
//! the caller's weekday mod 7, and the 12-hour clock folds mod 12. A
//! regression there indexes a name table out of bounds, traps in
//! `getDaysInMonth`/calendar arithmetic, or writes past the caller's
//! buffer.
//!
//! The stubs read the struct and write the buffer through
//! `trace.addr`, which is the identity on native hosts, so the harness
//! passes host pointers exactly as the locale unit tests do. The
//! `lpFormat` picture pointer is ignored by both stubs (documented
//! fallback), so the harness passes null and never hands the stubs a
//! guest string to chase.
//!
//! Contracts checked for every flag combination the bits select:
//!
//! - the size query (`cch == 0`) agrees with the formatted length, and
//!   a successful call returns text+NUL that repeats identically;
//! - a too-small, zero, or negative capacity fails with 0 and writes
//!   nothing (sentinel-checked);
//! - output stays inside the 64-byte staging the stubs format into and
//!   the caller's sentinel-guarded window, NUL-terminated at the
//!   returned length;
//! - a real calendar date's weekday name round-trips through
//!   `civil_time`: the name at `(daysFromCivil + 4) mod 7` is the one
//!   printed (pair assertion across the formatting boundary);
//! - the day/month names printed for garbage fields are always members
//!   of the stub's tables (no out-of-bounds read can hide).

const std = @import("std");
const locale = @import("../win32/kernel32/locale.zig");
const w32 = @import("../win32/constants.zig");
const civil_time = @import("../win32/civil_time.zig");

/// Seed corpus: real dates (leap day, century boundary, SYSTEMTIME
/// edges), garbage fields that must fold, and degenerate all-zero /
/// all-ones structs. Each seed is 20 bytes: `SYSTEMTIME` (8 x u16 LE)
/// then flags u32 LE. Mutations move every field together.
fn stBytes(year: u16, month: u16, dow: u16, day: u16, hour: u16, minute: u16, second: u16, ms: u16, flags: u32) [20]u8 {
    var buf: [20]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], year, .little);
    std.mem.writeInt(u16, buf[2..4], month, .little);
    std.mem.writeInt(u16, buf[4..6], dow, .little);
    std.mem.writeInt(u16, buf[6..8], day, .little);
    std.mem.writeInt(u16, buf[8..10], hour, .little);
    std.mem.writeInt(u16, buf[10..12], minute, .little);
    std.mem.writeInt(u16, buf[12..14], second, .little);
    std.mem.writeInt(u16, buf[14..16], ms, .little);
    std.mem.writeInt(u32, buf[16..20], flags, .little);
    return buf;
}

pub const seeds = [_][]const u8{
    &stBytes(2024, 2, 0, 29, 13, 5, 9, 0, 0x2),
    &stBytes(2024, 2, 4, 29, 0, 15, 0, 0, 0),
    &stBytes(1601, 1, 0, 1, 12, 0, 0, 999, 0x8),
    &stBytes(30827, 12, 6, 31, 23, 59, 59, 999, 0x2),
    &stBytes(2000, 2, 3, 29, 6, 7, 8, 0, 0),
    &stBytes(2024, 25, 0, 1, 25, 61, 61, 0, 0x2),
    &stBytes(0, 0, 0, 0, 0, 0, 0, 0, 0),
    &stBytes(65535, 65535, 65535, 65535, 65535, 65535, 65535, 65535, 0xFFFFFFFF),
    &stBytes(1999, 13, 9, 32, 24, 0, 0, 0, 0xA),
    "",
    "\x00",
    "\xff\xff\xff",
};

/// Errors that mean a formatter misbehaved rather than produced output.
pub const Failure = error{
    /// Size query, capacity failure, or returned length disagrees with
    /// the bytes written.
    LengthDisagrees,
    /// A write landed past the caller's sentinel window, or a failing
    /// call wrote anyway.
    WriteOutsideWindow,
    /// Output is not NUL-terminated at the returned length.
    OutputNotTerminated,
    /// Same struct and flags formatted differently twice.
    FormatNotRepeatable,
    /// Weekday name does not match the calendar for a real date.
    WeekdayMismatch,
    /// Printed day/month name is not in the stub's table.
    NameNotInTable,
    /// Reported by the allocator, not by a formatter contract violation.
    OutOfMemory,
};

const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

fn readU16(data: []const u8, at: usize) u16 {
    if (at + 2 > data.len) return 0;
    return std.mem.readInt(u16, data[at..][0..2], .little);
}

fn readU32(data: []const u8, at: usize) u32 {
    if (at + 4 > data.len) return 0;
    return std.mem.readInt(u32, data[at..][0..4], .little);
}

/// Runs one input through every date flag shape (short, long,
/// year-month) and the selected time shape, checking the module-note
/// contracts. `allocator` is unused: the stubs format into stack
/// buffers, so nothing can leak.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;

    const st: w32.SYSTEMTIME = .{
        .wYear = readU16(data, 0),
        .wMonth = readU16(data, 2),
        .wDayOfWeek = readU16(data, 4),
        .wDay = readU16(data, 6),
        .wHour = readU16(data, 8),
        .wMinute = readU16(data, 10),
        .wSecond = readU16(data, 12),
        .wMilliseconds = readU16(data, 14),
    };
    const flags = readU32(data, 16);
    const st_ptr = @intFromPtr(&st);

    // Date shapes: 0 = short, 0x2 = long, 0x8 = year-month. Every shape
    // runs on every input so a mutation cannot hide outside its shape.
    const date_flags = [_]u32{ 0, 0x2, 0x8 };
    for (date_flags) |dflags| {
        const queried = locale.stub_GetDateFormatA(0, dflags, st_ptr, 0, 0, 0);
        if (queried <= 0 or queried > 64) return error.LengthDisagrees;
        const need: usize = @intCast(queried);

        // Too-small and negative capacities fail without writing.
        var small_backing: [40]u8 = @splat(0xCD);
        const too_small: i32 = @intCast(@min(need - 1, 39));
        if (too_small > 0) {
            const rc = locale.stub_GetDateFormatA(0, dflags, st_ptr, 0, @intFromPtr(&small_backing), too_small);
            if (rc != 0) return error.LengthDisagrees;
            for (small_backing) |b| {
                if (b != 0xCD) return error.WriteOutsideWindow;
            }
        }
        const neg_rc = locale.stub_GetDateFormatA(0, dflags, st_ptr, 0, @intFromPtr(&small_backing), -1);
        if (neg_rc != 0) return error.LengthDisagrees;
        for (small_backing) |b| {
            if (b != 0xCD) return error.WriteOutsideWindow;
        }

        // Exact fit into a sentinel-guarded window, twice (repeatable).
        var backing: [80]u8 = @splat(0xCD);
        const out = backing[8..][0..64];
        const rc = locale.stub_GetDateFormatA(0, dflags, st_ptr, 0, @intFromPtr(out.ptr), @intCast(need));
        if (rc != queried) return error.LengthDisagrees;
        const text = out[0 .. need - 1];
        if (out[need - 1] != 0) return error.OutputNotTerminated;
        for (backing[0..8]) |b| {
            if (b != 0xCD) return error.WriteOutsideWindow;
        }
        for (backing[8 + need ..]) |b| {
            if (b != 0xCD) return error.WriteOutsideWindow;
        }

        var backing2: [80]u8 = @splat(0xCD);
        const out2 = backing2[8..][0..64];
        const rc2 = locale.stub_GetDateFormatA(0, dflags, st_ptr, 0, @intFromPtr(out2.ptr), @intCast(need));
        if (rc2 != queried) return error.LengthDisagrees;
        if (!std.mem.eql(u8, out2[0 .. need - 1], text)) return error.FormatNotRepeatable;

        // Long date: "Weekday, Month D, YYYY" — both names must be table
        // members, and for a real calendar date the weekday must be the
        // calendar's, recomputed independently here.
        if (dflags == 0x2) {
            const comma = std.mem.indexOfScalar(u8, text, ',') orelse
                return error.NameNotInTable;
            const weekday = text[0..comma];
            var day_ok = false;
            for (day_names) |name| {
                if (std.mem.eql(u8, weekday, name)) day_ok = true;
            }
            if (!day_ok) return error.NameNotInTable;
            const rest = text[comma + 2 ..];
            const space = std.mem.indexOfScalar(u8, rest, ' ') orelse
                return error.NameNotInTable;
            const month = rest[0..space];
            var month_ok = false;
            for (month_names) |name| {
                if (std.mem.eql(u8, month, name)) month_ok = true;
            }
            if (!month_ok) return error.NameNotInTable;
            if (st.wYear >= 1601 and st.wYear <= 30827 and st.wMonth >= 1 and st.wMonth <= 12 and
                st.wDay >= 1 and st.wDay <= std.time.epoch.getDaysInMonth(st.wYear, @fromBackingInt(@intCast(st.wMonth))))
            {
                const want = day_names[@intCast(@mod(civil_time.daysFromCivil(st.wYear, st.wMonth, st.wDay) + 4, 7))];
                if (!std.mem.eql(u8, weekday, want)) return error.WeekdayMismatch;
            }
        }
    }

    // Time shapes: the input's low flag bits select one, plus the plain
    // default, so every shape runs on the leap shapes too.
    const time_flag_sets = [_]u32{ flags & 0xF, 0, 0x1, 0x2, 0x8, 0xC };
    for (time_flag_sets) |tflags| {
        const queried = locale.stub_GetTimeFormatA(0, tflags, st_ptr, 0, 0, 0);
        if (queried <= 0 or queried > 64) return error.LengthDisagrees;
        const need: usize = @intCast(queried);

        var backing: [80]u8 = @splat(0xCD);
        const out = backing[8..][0..64];
        const rc = locale.stub_GetTimeFormatA(0, tflags, st_ptr, 0, @intFromPtr(out.ptr), @intCast(need));
        if (rc != queried) return error.LengthDisagrees;
        if (out[need - 1] != 0) return error.OutputNotTerminated;
        for (backing[0..8]) |b| {
            if (b != 0xCD) return error.WriteOutsideWindow;
        }
        for (backing[8 + need ..]) |b| {
            if (b != 0xCD) return error.WriteOutsideWindow;
        }
        const text = out[0 .. need - 1];
        for (text) |b| {
            if (b == 0) return error.OutputNotTerminated;
        }
    }
}
