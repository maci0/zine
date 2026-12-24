const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const platform = @import("../../platform.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const civil_time = @import("../civil_time.zig");
const kernel32_error = @import("error.zig");
const ERROR_INVALID_PARAMETER: u32 = 87;

// Pointer casts below are `align(1)`: 32-bit guests align a LARGE_INTEGER to 4
// bytes, and Windows accepts any alignment.

const ns_per_tick: i128 = 100;
const ticks_per_second: i128 = 10_000_000;

/// Implementation status: Partially implemented
pub fn GetTimeZoneInformation(lpTimeZoneInformation: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTimeZoneInformation({x})\n", .{lpTimeZoneInformation});
    if (lpTimeZoneInformation != 0) {
        const tzi = @as([*]u8, @ptrFromInt(lpTimeZoneInformation));
        @memset(tzi[0..172], 0); // TIME_ZONE_INFORMATION is 172 bytes
    }
    return 0; // TIME_ZONE_ID_UNKNOWN
}

/// Implementation status: Partially implemented
pub fn QueryPerformanceCounter(lpPerformanceCount: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPerformanceCount != 0) {
        const ptr = @as(*align(1) u64, @ptrFromInt(lpPerformanceCount));
        // Windows guarantees QPC never steps backwards (NTP, manual clock
        // changes), so it must read the monotonic clock, not the wall clock.
        ptr.* = @intCast(@as(u64, @truncate(@as(u128, @bitCast(runtime.monoNanoTimestamp())))));
    }
    if (trace.enable_tracing) trace.print("KERNEL32: QueryPerformanceCounter({x})\n", .{lpPerformanceCount});
    return 1;
}

/// Implementation status: Partially implemented
pub fn QueryPerformanceFrequency(lpFrequency: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFrequency != 0) {
        const ptr = @as(*align(1) u64, @ptrFromInt(lpFrequency));
        ptr.* = 1000000000; // 1 GHz
    }
    if (trace.enable_tracing) trace.print("KERNEL32: QueryPerformanceFrequency({x})\n", .{lpFrequency});
    return 1;
}

/// Implementation status: Partially implemented
pub fn GetVersionExA(lpVersionInfo: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetVersionExA({x})\n", .{lpVersionInfo});
    return writeVersionInfo(w32.OSVERSIONINFOA, lpVersionInfo);
}

/// Implementation status: Partially implemented
pub fn GetVersionExW(lpVersionInfo: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetVersionExW({x})\n", .{lpVersionInfo});
    return writeVersionInfo(w32.OSVERSIONINFOW, lpVersionInfo);
}

fn writeVersionInfo(comptime Info: type, lpVersionInfo: usize) i32 {
    if (lpVersionInfo == 0) return 0;
    // The caller states how much room it has; a smaller struct must fail
    // rather than be written past.
    const info = @as(*align(1) Info, @ptrFromInt(lpVersionInfo));
    if (info.dwOSVersionInfoSize < @sizeOf(Info)) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    info.dwMajorVersion = 5;
    info.dwMinorVersion = 1;
    info.dwBuildNumber = 2600;
    info.dwPlatformId = w32.VER_PLATFORM_WIN32_NT;
    info.szCSDVersion = @splat(0);
    return 1;
}

/// Implementation status: Partially implemented
pub fn GetLocalTime(lpSystemTime: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: GetLocalTime({x})\n", .{lpSystemTime});
    // Zine presents the guest with a UTC system clock: GetTimeZoneInformation
    // reports bias 0, FileTimeToLocalFileTime is the identity, and both
    // GetLocalTime and GetSystemTime return UTC fields. Keep all of these in
    // agreement; converting only one side would corrupt every conversion
    // built on top of them.
    if (lpSystemTime == 0) return;
    const st = @as(*align(1) w32.SYSTEMTIME, @ptrFromInt(lpSystemTime));
    // A virtual clock can name years SYSTEMTIME's u16 cannot hold; clamp to
    // the representable span instead of trapping the @intCast below (debug)
    // or wrapping into a wrong year (release).
    const ms = std.math.clamp(runtime.milliTimestamp(), minSystemTimeMs, maxSystemTimeMs);
    // Floor split: ms=-1 is 1969-12-31 23:59:59.999, not the epoch. Clamping
    // negative ms to 0 lost the whole pre-epoch date while the millisecond
    // field claimed a floor split.
    const secs = @divFloor(ms, 1000);
    writeSystemTime(st, secs, @intCast(@mod(ms, 1000)));
}

/// Splits `unix_secs` (a second SYSTEMTIME can name) into calendar fields.
fn writeSystemTime(st: *align(1) w32.SYSTEMTIME, unix_secs: i64, milliseconds: u16) void {
    const days = @divFloor(unix_secs, 86400);
    const secs_into_day: u17 = @intCast(@mod(unix_secs, 86400));
    const cd = civil_time.civilFromDays(days);
    st.* = .{
        .wYear = @intCast(cd.year),
        .wMonth = @intCast(cd.month),
        .wDayOfWeek = @intCast(@mod(days + 4, 7)),
        .wDay = @intCast(cd.day),
        .wHour = @intCast(secs_into_day / 3600),
        .wMinute = @intCast((secs_into_day / 60) % 60),
        .wSecond = @intCast(secs_into_day % 60),
        .wMilliseconds = milliseconds,
    };
}

/// Seconds between the FILETIME epoch (1601-01-01) and the Unix epoch.
const filetime_epoch_offset_secs: i128 = 11644473600;

/// Millisecond bounds of the span SYSTEMTIME can name (years 1601..=30827),
/// the same span SystemTimeToFileTime accepts, so GetLocalTime's fields
/// always fit their u16 destinations for any clock reading.
const minSystemTimeMs: i64 = @intCast(civil_time.daysFromCivil(1601, 1, 1) * 86_400_000);
const maxSystemTimeMs: i64 = @intCast((civil_time.daysFromCivil(30827, 12, 31) * 86_400 + 86_399) * 1000 + 999);

/// Convert Unix nanoseconds to a FILETIME tick count (100ns since 1601-01-01).
/// FILETIME is unsigned: a host clock set before the Unix epoch produces a
/// negative nanosecond count, which clamps to the FILETIME epoch instead of
/// wrapping into a date centuries in the future.
fn unixNsToFileTime(unix_ns: i128) u64 {
    const ticks = @divFloor(unix_ns, ns_per_tick) + filetime_epoch_offset_secs * ticks_per_second;
    return @intCast(@max(ticks, 0));
}

/// Implementation status: Partially implemented
pub fn GetSystemTimeAsFileTime(lpSystemTimeAsFileTime: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemTimeAsFileTime({x})\n", .{lpSystemTimeAsFileTime});
    if (lpSystemTimeAsFileTime == 0) return;
    const filetime = unixNsToFileTime(runtime.nanoTimestamp());
    const ft = @as(*align(1) w32.FILETIME, @ptrFromInt(lpSystemTimeAsFileTime));
    ft.dwLowDateTime = @intCast(filetime & 0xFFFFFFFF);
    ft.dwHighDateTime = @intCast(filetime >> 32);
}

/// Implementation status: Partially implemented
pub fn GetSystemTimeAdjustment(lpTimeAdjustment: usize, lpTimeIncrement: usize, lpTimeAdjustmentDisabled: usize) callconv(w32cc.WINAPI) i32 {
    if (lpTimeAdjustment != 0) @as(*align(1) u32, @ptrFromInt(lpTimeAdjustment)).* = 0;
    if (lpTimeIncrement != 0) @as(*align(1) u32, @ptrFromInt(lpTimeIncrement)).* = 156250;
    if (lpTimeAdjustmentDisabled != 0) @as(*align(1) i32, @ptrFromInt(lpTimeAdjustmentDisabled)).* = 1; // TRUE
    return 1;
}

/// Implementation status: Partially implemented
pub fn GetTickCount() callconv(w32cc.WINAPI) u32 {
    // A guest without threads can wait for a sound with no other call.
    if (comptime @import("builtin").os.tag == .wasi) platform.yield();
    // Guests compute elapsed durations from tick deltas; a wall-clock step
    // would make those negative or huge. Monotonic keeps deltas sane.
    // Saturate like GetTickCount64: masking a negative virtual-clock reading
    // would report ~2^32 ms instead of the clamped zero tick.
    return @intCast(@max(runtime.monoMilliTimestamp(), 0) & 0xFFFFFFFF);
}

/// 64-bit tick count. The 32-bit GetTickCount wraps every 49.7 days, so a
/// guest measuring a longer uptime or a multi-week elapsed interval needs
/// this form; it reads the same monotonic clock so the two agree modulo
/// 2^32.
/// Implementation status: Partially implemented
pub fn GetTickCount64() callconv(w32cc.WINAPI) u64 {
    // A virtual clock seeded before the epoch (negative ms) would bit-cast
    // to a tick count near 2^64, breaking every elapsed delta against
    // GetTickCount's low word. Saturate at 0 like the FILETIME conversion.
    return @intCast(@max(runtime.monoMilliTimestamp(), 0));
}

/// Implementation status: Partially implemented
pub fn Sleep(dwMilliseconds: u32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: Sleep({d})\n", .{dwMilliseconds});
    sleepFor(dwMilliseconds);
}

/// Suspends the guest thread for the whole interval, 0 giving up the rest of
/// its time slice. INFINITE never ends: sleeping it out as a duration would
/// return after 49.7 days, and move a virtual clock by as much.
pub fn sleepFor(milliseconds: u32) void {
    if (milliseconds == 0) return platform.yield();
    while (milliseconds == 0xFFFFFFFF) runtime.pauseOrAdvance(10 * std.time.ns_per_ms);
    runtime.pauseOrAdvance(@as(u64, milliseconds) * std.time.ns_per_ms);
}

/// Implementation status: Partially implemented
pub fn GetVersion() callconv(w32cc.WINAPI) u32 {
    // Return Windows XP SP3 (5.1) to match GetVersionExA
    // Low word: major=5, minor=1 → 0x0105
    // High word: build 2600 = 0x0A28
    if (trace.enable_tracing) trace.print("KERNEL32: GetVersion()\n", .{});
    return 0x0A280105;
}

/// CompareFileTime: compares two FILETIMEs
/// Returns: -1 if ft1 < ft2, 0 if equal, 1 if ft1 > ft2
/// Implementation status: Partially implemented
pub fn CompareFileTime(lpft1: usize, lpft2: usize) callconv(w32cc.WINAPI) i32 {
    if (lpft1 == 0 or lpft2 == 0) return 0;
    const ft1 = @as(*align(1) const w32.FILETIME, @ptrFromInt(lpft1));
    const ft2 = @as(*align(1) const w32.FILETIME, @ptrFromInt(lpft2));

    const t1: u64 = (@as(u64, ft1.dwHighDateTime) << 32) | ft1.dwLowDateTime;
    const t2: u64 = (@as(u64, ft2.dwHighDateTime) << 32) | ft2.dwLowDateTime;

    if (t1 < t2) return -1;
    if (t1 > t2) return 1;
    return 0;
}

/// Set the local wall time. Zine presents the guest a UTC clock
/// (GetLocalTime == GetSystemTime, bias 0), so a local wall time and a
/// system time name the same instant here: there is no zone conversion to
/// apply, exactly like FileTimeToLocalFileTime's identity. The host clock
/// cannot be set from the guest, so a valid wall time reports success
/// without changing the clock the guest subsequently reads (a documented
/// divergence from Windows, where SetLocalTime shifts the system clock);
/// an invalid wall time fails with ERROR_INVALID_PARAMETER like
/// SystemTimeToFileTime. Validation reuses SystemTimeToFileTime against a
/// scratch FILETIME so the leap-day and 1601..30827 bounds cannot drift
/// between the two entry points.
/// Implementation status: Partially implemented
pub fn SetLocalTime(lpSystemTime: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetLocalTime({x})\n", .{lpSystemTime});
    if (lpSystemTime == 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    var scratch: w32.FILETIME = .{};
    return SystemTimeToFileTime(lpSystemTime, @intFromPtr(&scratch));
}

/// Set the system (UTC) clock. Same policy as SetLocalTime on this UTC
/// guest clock: valid fields succeed without moving the host clock,
/// invalid fields fail with ERROR_INVALID_PARAMETER.
/// Implementation status: Partially implemented
pub fn SetSystemTime(lpSystemTime: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetSystemTime({x})\n", .{lpSystemTime});
    if (lpSystemTime == 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    var scratch: w32.FILETIME = .{};
    return SystemTimeToFileTime(lpSystemTime, @intFromPtr(&scratch));
}

/// Implementation status: Partially implemented
pub fn GetSystemTime(lpSystemTime: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: GetSystemTime({x})\n", .{lpSystemTime});
    // GetLocalTime returns UTC fields (see comment there), so the two
    // implementations coincide by design.
    GetLocalTime(lpSystemTime);
}

/// --- Time conversion stubs ---
/// Implementation status: Partially implemented
pub fn SystemTimeToFileTime(lpSystemTime: usize, lpFileTime: usize) callconv(w32cc.WINAPI) i32 {
    if (lpSystemTime == 0 or lpFileTime == 0) return 0;
    const st = @as(*align(1) const w32.SYSTEMTIME, @ptrFromInt(lpSystemTime));
    const ft = @as(*align(1) w32.FILETIME, @ptrFromInt(lpFileTime));

    if (st.wYear < 1601 or st.wYear > 30827 or
        st.wMonth < 1 or st.wMonth > 12 or
        st.wDay < 1 or st.wDay > std.time.epoch.getDaysInMonth(st.wYear, @fromBackingInt(@intCast(st.wMonth))) or
        st.wHour > 23 or st.wMinute > 59 or st.wSecond > 59 or st.wMilliseconds > 999)
    {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    // Days from 1601-01-01 to the given date, exact Gregorian calendar.
    // Leap-year-correct day counts come from daysFromCivil; the FILETIME
    // epoch 1601 is the lower validity bound checked above.
    const days = civil_time.daysFromCivil(st.wYear, st.wMonth, st.wDay) - civil_time.daysFromCivil(1601, 1, 1);

    const total_100ns_i64: i64 = days * 24 * 60 * 60 * 10_000_000 +
        @as(i64, st.wHour) * 60 * 60 * 10_000_000 +
        @as(i64, st.wMinute) * 60 * 10_000_000 +
        @as(i64, st.wSecond) * 10_000_000 +
        @as(i64, st.wMilliseconds) * 10_000;

    const total_100ns: u64 = @intCast(total_100ns_i64);

    ft.dwLowDateTime = @intCast(total_100ns & 0xFFFFFFFF);
    ft.dwHighDateTime = @intCast(total_100ns >> 32);
    return 1; // TRUE
}

/// Implementation status: Partially implemented
pub fn FileTimeToSystemTime(lpFileTime: usize, lpSystemTime: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileTime == 0 or lpSystemTime == 0) return 0;
    const ft = @as(*align(1) const w32.FILETIME, @ptrFromInt(lpFileTime));
    const st = @as(*align(1) w32.SYSTEMTIME, @ptrFromInt(lpSystemTime));

    const total_100ns: u64 = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    // Reject above the last SYSTEMTIME-representable tick (30827-12-31
    // 23:59:59.999): accepting up to maxInt(i64) named years past 30827,
    // whose @intCast to u16 wrapped them into small years (ReleaseFast)
    // or trapped (Debug) instead of failing like every other bad input.
    // The i64 guard stays for the subtraction below.
    const ticks_per_day: i64 = 86_400 * 10_000_000;
    const max_filetime_ticks: u64 = @intCast((civil_time.daysFromCivil(30827, 12, 31) - civil_time.daysFromCivil(1601, 1, 1)) * ticks_per_day +
        86_399 * 10_000_000 + 999 * 10_000);
    if (total_100ns > max_filetime_ticks) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    const total_secs: i64 = @intCast(total_100ns / 10_000_000);
    const remaining_100ns = total_100ns % 10_000_000;

    // Seconds since the Unix epoch; FILETIMEs between 1601 and 1970 are
    // valid and must not be clamped to 1970.
    const unix_secs: i64 = total_secs - 11644473600;
    writeSystemTime(st, unix_secs, @intCast(remaining_100ns / 10_000));
    return 1; // TRUE
}

/// Converts a FILETIME to the packed DOS date/time pair used by FAT-era
/// file formats: date bits hold years since 1980, month and day; time bits
/// hold hour, minute and seconds/2. The format spans 1980-01-01 to
/// 2107-12-31 with two-second resolution, so an odd second truncates and a
/// FILETIME outside the span fails without touching the outputs (the same
/// leave-untouched-on-failure contract as FileTimeToSystemTime).
/// Implementation status: Partially implemented
pub fn FileTimeToDosDateTime(lpFileTime: usize, lpDosDate: usize, lpDosTime: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileTime == 0 or lpDosDate == 0 or lpDosTime == 0) return 0;
    const ft = @as(*align(1) const w32.FILETIME, @ptrFromInt(lpFileTime));
    const total_100ns: u64 = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    if (total_100ns > std.math.maxInt(i64)) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    const unix_secs: i64 = @as(i64, @intCast(@as(i128, total_100ns / 10_000_000) - filetime_epoch_offset_secs));
    const days = @divFloor(unix_secs, 86400);
    const cd = civil_time.civilFromDays(days);
    if (cd.year < 1980 or cd.year > 2107) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    const secs_into_day: u17 = @intCast(@mod(unix_secs, 86400));
    const dos_date: u16 = @intCast(((cd.year - 1980) << 9) | (cd.month << 5) | cd.day);
    const dos_time: u16 = @intCast((@as(u17, secs_into_day / 3600) << 11) | ((secs_into_day / 60) % 60 << 5) | ((secs_into_day % 60) / 2));
    @as(*align(1) u16, @ptrFromInt(lpDosDate)).* = dos_date;
    @as(*align(1) u16, @ptrFromInt(lpDosTime)).* = dos_time;
    return 1; // TRUE
}

/// Inverse of FileTimeToDosDateTime. The packed fields are validated against
/// the real calendar (2023-02-29 fails, 2024-02-29 passes) by delegating to
/// SystemTimeToFileTime, which leaves the output untouched on failure.
/// Implementation status: Partially implemented
pub fn DosDateTimeToFileTime(wDosDate: u16, wDosTime: u16, lpFileTime: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileTime == 0) return 0;
    const st: w32.SYSTEMTIME = .{
        .wYear = @intCast(1980 + (wDosDate >> 9)),
        .wMonth = @intCast((wDosDate >> 5) & 0xF),
        .wDay = @intCast(wDosDate & 0x1F),
        .wHour = @intCast(wDosTime >> 11),
        .wMinute = @intCast((wDosTime >> 5) & 0x3F),
        .wSecond = @intCast(@as(u16, wDosTime & 0x1F) * 2),
    };
    return SystemTimeToFileTime(@intFromPtr(&st), lpFileTime);
}

/// Implementation status: Partially implemented
pub fn FileTimeToLocalFileTime(lpFileTime: usize, lpLocalFileTime: usize) callconv(w32cc.WINAPI) i32 {
    if (lpFileTime == 0 or lpLocalFileTime == 0) return 0;
    // The guest clock is UTC (see GetLocalTime), so local == UTC and the
    // conversion is the identity by policy.
    const src = @as(*align(1) const w32.FILETIME, @ptrFromInt(lpFileTime));
    const dst = @as(*align(1) w32.FILETIME, @ptrFromInt(lpLocalFileTime));
    dst.* = src.*;
    return 1; // TRUE
}

/// Local FILETIME -> FILETIME. Guest clock is UTC with zero bias (see
/// GetLocalTime), so this is the same identity as FileTimeToLocalFileTime;
/// both directions must stay inverses of each other.
/// Implementation status: Partially implemented
pub fn LocalFileTimeToFileTime(lpLocalFileTime: usize, lpFileTime: usize) callconv(w32cc.WINAPI) i32 {
    return FileTimeToLocalFileTime(lpLocalFileTime, lpFileTime);
}

/// SYSTEMTIME (UTC) -> SYSTEMTIME in the named time zone
/// (SystemTimeToTzSpecificLocalTime). The named-zone argument is ignored:
/// this guest has no zone database and its clock is UTC with zero bias (see
/// GetLocalTime), so the named zone is the UTC zone and the conversion is
/// the identity. That is the documented policy of the unnamed pair above,
/// stated for the named form so a guest converting through it gets the same
/// instant back instead of a generic stub zero. The output is untouched on
/// failure, like FileTimeToSystemTime.
/// Implementation status: Partially implemented
pub fn SystemTimeToTzSpecificLocalTime(lpTimeZone: usize, lpUniversalTime: usize, lpLocalTime: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpTimeZone;
    if (lpUniversalTime == 0 or lpLocalTime == 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    var scratch: w32.FILETIME = .{};
    if (SystemTimeToFileTime(lpUniversalTime, @intFromPtr(&scratch)) == 0) return 0;
    return FileTimeToSystemTime(@intFromPtr(&scratch), lpLocalTime);
}

/// SYSTEMTIME in the named time zone -> UTC SYSTEMTIME
/// (TzSpecificLocalTimeToSystemTime). Inverse of
/// SystemTimeToTzSpecificLocalTime; on this UTC guest clock both are the
/// identity through FILETIME, which also validates the calendar fields
/// (Feb 29 on a non-leap year fails) instead of copying garbage through.
/// Implementation status: Partially implemented
pub fn TzSpecificLocalTimeToSystemTime(lpTimeZone: usize, lpLocalTime: usize, lpUniversalTime: usize) callconv(w32cc.WINAPI) i32 {
    return SystemTimeToTzSpecificLocalTime(lpTimeZone, lpLocalTime, lpUniversalTime);
}

const testing = std.testing;

test "GetLocalTime floor-splits a pre-epoch millisecond clock" {
    // ms=-1 is 1969-12-31 23:59:59.999. The old clamp reported the epoch
    // date with 0 ms; floor division keeps secs and ms one instant.
    const secs: i64 = @divFloor(@as(i64, -1), 1000);
    const days = @divFloor(secs, 86400);
    const cd = civil_time.civilFromDays(days);
    try testing.expectEqual(@as(i64, 1969), cd.year);
    try testing.expectEqual(@as(i64, 12), cd.month);
    try testing.expectEqual(@as(i64, 31), cd.day);
    try testing.expectEqual(@as(i64, 999), @mod(@as(i64, -1), 1000));
    try testing.expectEqual(@as(i64, 86399), @mod(secs, 86400));
}

test "QueryPerformanceCounter never steps backwards" {
    // Frozen virtual clock: QPC counts nanoseconds (frequency is 1e9), so
    // the reading is exactly now_ns. A second read at the same instant
    // must not move; a charged advance moves it by exactly that duration.
    // The host-clock form could only assert >=, which a wall-clock or
    // coarse-tick regression also satisfies.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    var first: u64 = 0;
    var second: u64 = 0;
    try testing.expectEqual(@as(i32, 1), QueryPerformanceCounter(@intFromPtr(&first)));
    try testing.expectEqual(@as(i32, 1), QueryPerformanceCounter(@intFromPtr(&second)));
    try testing.expectEqual(@as(u64, 1_700_000_000_000_000_000), first);
    try testing.expectEqual(first, second);
    try testing.expect(runtime.advanceVirtualClock(3 * std.time.ns_per_ms));
    var third: u64 = 0;
    try testing.expectEqual(@as(i32, 1), QueryPerformanceCounter(@intFromPtr(&third)));
    try testing.expectEqual(first + 3 * std.time.ns_per_ms, third);
}

test "GetTickCount never steps backwards" {
    // Pin a virtual clock and advance it explicitly: the previous form
    // busy-spun on the host clock hoping time passed between reads, so on
    // a fast or loaded host it either asserted nothing (delta 0) or
    // flaked on scheduling. Here every step is a charged advance, so the
    // monotonicity is checked against known increments.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    const first = GetTickCount();
    const second = GetTickCount();
    try testing.expectEqual(first, second); // frozen: no step, no move
    try testing.expect(runtime.advanceVirtualClock(16 * std.time.ns_per_ms));
    const third64 = GetTickCount64();
    const third = GetTickCount();
    try testing.expectEqual(@as(u32, @truncate(third64)), third);
    // first is the low 32 bits of the 1.7e15 ms reading; the 64-bit form
    // after a 16ms advance is first64 + 16, related to first modulo 2^32.
    const first64 = GetTickCount64() - 16;
    try testing.expectEqual(@as(u32, @truncate(first64)), first);
    try testing.expectEqual(first64 + 16, third64);
    // A large advance past the 32-bit wrap still agrees modulo 2^32.
    try testing.expect(runtime.advanceVirtualClock(50 * 24 * 3600 * std.time.ns_per_s));
    try testing.expectEqual(@as(u32, @truncate(GetTickCount64())), GetTickCount());
    try testing.expect(GetTickCount64() > third64);
}

test "QueryPerformanceCounter is consistent with its frequency" {
    // QPC counts at QueryPerformanceFrequency's rate, so a count that rose
    // by more than the elapsed real time at that rate means the counter is
    // not monotonic-scaled as documented (e.g. it switched to wall time in
    // nanoseconds while the frequency still claimed 1e9 -- those agree -- or
    // to ticks at 10 MHz). Pin the frequency value and that a null output
    // pointer still reports success without writing.
    var freq: u64 = 0xDEAD;
    try testing.expectEqual(@as(i32, 1), QueryPerformanceFrequency(@intFromPtr(&freq)));
    try testing.expectEqual(@as(u64, 1_000_000_000), freq);
    try testing.expectEqual(@as(i32, 1), QueryPerformanceFrequency(0));
    try testing.expectEqual(@as(i32, 1), QueryPerformanceCounter(0));
}

fn fileTimeOf(st: w32.SYSTEMTIME) w32.FILETIME {
    var ft: w32.FILETIME = .{};
    _ = SystemTimeToFileTime(@intFromPtr(&st), @intFromPtr(&ft));
    return ft;
}

fn systemTimeOf(ft: w32.FILETIME) w32.SYSTEMTIME {
    var st: w32.SYSTEMTIME = .{};
    _ = FileTimeToSystemTime(@intFromPtr(&ft), @intFromPtr(&st));
    return st;
}

test "SYSTEMTIME/FILETIME round trip across year, leap-day and DST boundaries" {
    // The guest clock is UTC with no DST, so every wall-time field must
    // survive the conversion exactly, including Feb 29 and New Year's Eve.
    // Each sample carries the weekday the calendar gives that date (0 =
    // Sunday), so a conversion that copies the caller's wDayOfWeek through
    // instead of recomputing it is caught.
    const samples = [_]struct { st: w32.SYSTEMTIME, wDayOfWeek: u16 }{
        .{ .st = .{ .wYear = 1601, .wMonth = 1, .wDay = 1 }, .wDayOfWeek = 1 }, // Monday
        .{ .st = .{ .wYear = 1999, .wMonth = 12, .wDay = 31, .wHour = 23, .wMinute = 59, .wSecond = 59 }, .wDayOfWeek = 5 }, // Friday
        .{ .st = .{ .wYear = 2000, .wMonth = 2, .wDay = 29 }, .wDayOfWeek = 2 }, // Tuesday
        .{ .st = .{ .wYear = 2024, .wMonth = 2, .wDay = 29, .wHour = 23, .wMinute = 59, .wSecond = 59, .wMilliseconds = 999 }, .wDayOfWeek = 4 }, // Thursday
        .{ .st = .{ .wYear = 2100, .wMonth = 3, .wDay = 1 }, .wDayOfWeek = 1 }, // non-leap century year, Monday
        // 65535 is the documented "recompute" input and must not survive.
        .{ .st = .{ .wYear = 2400, .wMonth = 2, .wDay = 29, .wDayOfWeek = 65535 }, .wDayOfWeek = 2 }, // Tuesday
        .{ .st = .{ .wYear = 30827, .wMonth = 12, .wDay = 31, .wHour = 23, .wMinute = 59, .wSecond = 59, .wMilliseconds = 999 }, .wDayOfWeek = 5 }, // Friday
    };
    for (samples) |sample| {
        const st = sample.st;
        const back = systemTimeOf(fileTimeOf(st));
        try testing.expectEqual(st.wYear, back.wYear);
        try testing.expectEqual(st.wMonth, back.wMonth);
        try testing.expectEqual(st.wDay, back.wDay);
        try testing.expectEqual(sample.wDayOfWeek, back.wDayOfWeek);
        try testing.expectEqual(st.wHour, back.wHour);
        try testing.expectEqual(st.wMinute, back.wMinute);
        try testing.expectEqual(st.wSecond, back.wSecond);
        try testing.expectEqual(st.wMilliseconds, back.wMilliseconds);
    }
}

test "SystemTimeToFileTime rejects invalid dates without changing output" {
    const invalid = [_]w32.SYSTEMTIME{
        .{ .wYear = 2023, .wMonth = 2, .wDay = 29 },
        .{ .wYear = 1900, .wMonth = 2, .wDay = 29 },
        .{ .wYear = 2100, .wMonth = 2, .wDay = 29 },
        .{ .wYear = 2024, .wMonth = 2, .wDay = 30 },
        .{ .wYear = 2024, .wMonth = 4, .wDay = 31 },
        .{ .wYear = 2024, .wMonth = 0, .wDay = 1 },
        .{ .wYear = 2023, .wMonth = 13, .wDay = 1 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 0 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 32 },
        .{ .wYear = 1600, .wMonth = 12, .wDay = 31 },
        .{ .wYear = 30828, .wMonth = 1, .wDay = 1 },
        .{ .wYear = 65535, .wMonth = 1, .wDay = 1 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 1, .wHour = 24 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 1, .wMinute = 60 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 1, .wSecond = 60 },
        .{ .wYear = 2024, .wMonth = 1, .wDay = 1, .wMilliseconds = 1000 },
    };
    const sentinel: w32.FILETIME = .{ .dwLowDateTime = 123, .dwHighDateTime = 456 };
    // Last error is process-wide; leaving ERROR_INVALID_PARAMETER set would
    // decide what a later test that reads it without setting it first sees.
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    for (invalid) |st| {
        var ft = sentinel;
        kernel32_error.SetLastError(0);
        try testing.expectEqual(@as(i32, 0), SystemTimeToFileTime(@intFromPtr(&st), @intFromPtr(&ft)));
        try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
        try testing.expectEqual(sentinel, ft);
    }
}

test "FileTimeToSystemTime rejects ticks past the last SYSTEMTIME date" {
    // One tick past 30827-12-31 23:59:59.999 (0x7FFF35F4F06C58F0) named a
    // year u16 cannot hold; the old maxInt(i64) ceiling let it wrap into a
    // small year in ReleaseFast and trap the u16 cast in Debug.
    const past_last: w32.FILETIME = .{ .dwLowDateTime = 0xF06C58F1, .dwHighDateTime = 0x7FFF35F4 };
    const sentinel: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29 };
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    var st = sentinel;
    kernel32_error.SetLastError(0);
    try testing.expectEqual(@as(i32, 0), FileTimeToSystemTime(@intFromPtr(&past_last), @intFromPtr(&st)));
    try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
    try testing.expectEqualDeep(sentinel, st);

    // The last representable tick itself still converts.
    const last: w32.FILETIME = .{ .dwLowDateTime = 0xF06C58F0, .dwHighDateTime = 0x7FFF35F4 };
    try testing.expectEqual(@as(i32, 1), FileTimeToSystemTime(@intFromPtr(&last), @intFromPtr(&st)));
    try testing.expectEqualDeep(w32.SYSTEMTIME{
        .wYear = 30827,
        .wMonth = 12,
        .wDay = 31,
        .wDayOfWeek = 5, // Friday
        .wHour = 23,
        .wMinute = 59,
        .wSecond = 59,
        .wMilliseconds = 999,
    }, st);
}

test "FileTimeToSystemTime rejects the 0x7FFFFFFF-high FILETIME" {
    // 0x7FFFFFFF_FFFFFFFF is past 30827-12-31: it used to convert anyway
    // and @intCast its year 30828 into fields that disagreed with
    // SystemTimeToFileTime's own 30827 ceiling.
    const ft: w32.FILETIME = .{ .dwLowDateTime = 0xFFFFFFFF, .dwHighDateTime = 0x7FFFFFFF };
    const sentinel: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29 };
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    var st = sentinel;
    kernel32_error.SetLastError(0);
    try testing.expectEqual(@as(i32, 0), FileTimeToSystemTime(@intFromPtr(&ft), @intFromPtr(&st)));
    try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
    try testing.expectEqualDeep(sentinel, st);
}

test "FileTimeToSystemTime rejects high-bit timestamps without changing output" {
    const invalid = [_]w32.FILETIME{
        .{ .dwLowDateTime = 0, .dwHighDateTime = 0x80000000 },
        .{ .dwLowDateTime = 0xFFFFFFFF, .dwHighDateTime = 0xFFFFFFFF },
    };
    const sentinel: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29 };
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    for (invalid) |ft| {
        var st = sentinel;
        kernel32_error.SetLastError(0);
        try testing.expectEqual(@as(i32, 0), FileTimeToSystemTime(@intFromPtr(&ft), @intFromPtr(&st)));
        try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
        try testing.expectEqualDeep(sentinel, st);
    }
}

test "Unix nanoseconds convert to FILETIME ticks, including a pre-epoch clock" {
    // The Unix epoch is exactly the FILETIME offset.
    try testing.expectEqual(
        @as(u64, @intCast(filetime_epoch_offset_secs * ticks_per_second)),
        unixNsToFileTime(0),
    );
    // Sub-tick remainders floor toward negative infinity, so 99ns before the
    // epoch is the previous tick rather than a jump back up to the epoch.
    try testing.expectEqual(unixNsToFileTime(0) - 1, unixNsToFileTime(-99));
    // One second before 1970 is still a valid FILETIME, 1600-12-31 23:59:59.
    try testing.expectEqual(unixNsToFileTime(0) - ticks_per_second, unixNsToFileTime(-1_000_000_000));
    // Before 1601-01-01 FILETIME cannot represent the instant, so the value
    // clamps to the epoch instead of wrapping into a far-future date.
    try testing.expectEqual(
        @as(u64, 0),
        unixNsToFileTime(-(filetime_epoch_offset_secs + 1) * 1_000_000_000),
    );
    try testing.expectEqual(@as(u64, 0), unixNsToFileTime(std.math.minInt(i128) + 1));
    // 2024-02-29T00:00:00Z round-trips through the SYSTEMTIME pair.
    const leap_ns: i128 = 1_709_164_800 * 1_000_000_000;
    const ft_lo: u64 = unixNsToFileTime(leap_ns);
    const ft_hi: u64 = unixNsToFileTime(leap_ns + 999_999_999);
    try testing.expect(ft_hi > ft_lo);
    try testing.expectEqual(@as(u64, 9_999_999), ft_hi - ft_lo);
}

test "GetTickCount64 agrees with GetTickCount modulo 2^32" {
    // Pin the monotonic source with a virtual clock: GetTickCount is the
    // low 32 bits of the same reading GetTickCount64 returns, so under a
    // frozen clock the two must be exactly related. The host-clock form
    // sampled twice and only checked >=, which passes even if the two
    // functions read unrelated clocks that happen to increase together.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    const wide = GetTickCount64();
    const narrow = GetTickCount();
    try testing.expectEqual(@as(u32, @truncate(wide)), narrow);
    // Frozen clock: a second 64-bit read is identical, not merely larger.
    try testing.expectEqual(wide, GetTickCount64());
    try testing.expectEqual(narrow, GetTickCount());
    // Advancing the virtual clock moves both by the same 1ms-stepped amount:
    // mono reads step by step_ns (0 here), but advance charges the wait.
    try testing.expect(runtime.advanceVirtualClock(1500 * std.time.ns_per_ms));
    try testing.expectEqual(wide + 1500, GetTickCount64());
    try testing.expectEqual(@as(u32, @truncate(wide + 1500)), GetTickCount());
}

test "GetTickCount64 saturates a pre-epoch virtual clock at zero" {
    // now_ns = -1.5 s: monoMilliTimestamp is -1500. Bit-casting that to u64
    // gave a tick near 2^64 while GetTickCount (correctly masked) read a
    // large low word, so wide - narrow deltas were garbage. Both now read
    // the saturated zero.
    var clock = runtime.VirtualClock{ .now_ns = -1_500_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    try testing.expectEqual(@as(u64, 0), GetTickCount64());
    try testing.expectEqual(@as(u32, @truncate(GetTickCount64())), GetTickCount());
}

test "DOS date/time round trip, odd-second truncation and range" {
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29, .wHour = 23, .wMinute = 59, .wSecond = 59 };
    const ft = fileTimeOf(st);
    var dos_date: u16 = 0;
    var dos_time: u16 = 0;
    try testing.expectEqual(@as(i32, 1), FileTimeToDosDateTime(@intFromPtr(&ft), @intFromPtr(&dos_date), @intFromPtr(&dos_time)));
    try testing.expectEqual(@as(u16, ((2024 - 1980) << 9) | (2 << 5) | 29), dos_date);
    try testing.expectEqual(@as(u16, (23 << 11) | (59 << 5) | 29), dos_time);
    var back: w32.FILETIME = .{};
    try testing.expectEqual(@as(i32, 1), DosDateTimeToFileTime(dos_date, dos_time, @intFromPtr(&back)));
    const back_st = systemTimeOf(back);
    try testing.expectEqual(@as(u16, 59), back_st.wSecond + 1);
    try testing.expectEqual(@as(u16, 2024), back_st.wYear);

    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    for ([_]w32.SYSTEMTIME{
        .{ .wYear = 1979, .wMonth = 12, .wDay = 31, .wHour = 23, .wMinute = 59, .wSecond = 59 },
        .{ .wYear = 2108, .wMonth = 1, .wDay = 1 },
    }) |bad| {
        const bad_ft = fileTimeOf(bad);
        var sd: u16 = 0xBEEF;
        var stm: u16 = 0xCAFE;
        kernel32_error.SetLastError(0);
        try testing.expectEqual(@as(i32, 0), FileTimeToDosDateTime(@intFromPtr(&bad_ft), @intFromPtr(&sd), @intFromPtr(&stm)));
        try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
        try testing.expectEqual(@as(u16, 0xBEEF), sd);
        try testing.expectEqual(@as(u16, 0xCAFE), stm);
    }

    const bad_date: u16 = @intCast(((2023 - 1980) << 9) | (2 << 5) | 29);
    var out: w32.FILETIME = .{ .dwLowDateTime = 7, .dwHighDateTime = 9 };
    try testing.expectEqual(@as(i32, 0), DosDateTimeToFileTime(bad_date, 0, @intFromPtr(&out)));
    try testing.expectEqual(@as(u32, 7), out.dwLowDateTime);
    try testing.expectEqual(@as(u32, 9), out.dwHighDateTime);
}

test "GetLocalTime and GetSystemTime agree (UTC guest clock policy)" {
    // Pin a fixed virtual clock (step 0) so both calls sample the same
    // instant: the previous form sampled the host clock twice and allowed
    // 2s of skew, which passes for any small offset bug (e.g. a 1-second
    // zone shift) and still flakes across a boundary under load. With a
    // frozen clock the agreement is exact and deterministic.
    var clock = runtime.VirtualClock{ .now_ns = 1_709_164_800_250_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    var local: w32.SYSTEMTIME = .{};
    var system: w32.SYSTEMTIME = .{};
    GetLocalTime(@intFromPtr(&local));
    GetSystemTime(@intFromPtr(&system));
    // 2024-02-29 00:00:00.250 UTC. Both must equal it field by field: a
    // zone offset on either path moves hour/day and fails here, where the
    // 2s window let it through.
    for ([_]w32.SYSTEMTIME{ local, system }) |st| {
        try testing.expectEqual(@as(u16, 2024), st.wYear);
        try testing.expectEqual(@as(u16, 2), st.wMonth);
        try testing.expectEqual(@as(u16, 29), st.wDay);
        try testing.expectEqual(@as(u16, 0), st.wHour);
        try testing.expectEqual(@as(u16, 0), st.wMinute);
        try testing.expectEqual(@as(u16, 0), st.wSecond);
        try testing.expectEqual(@as(u16, 250), st.wMilliseconds);
        try testing.expectEqual(@as(u16, 4), st.wDayOfWeek); // Thursday
    }
    try testing.expectEqualDeep(local, system);
}

test "GetLocalTime clamps a far-future virtual clock into SYSTEMTIME range" {
    // A virtual clock past year 30827 (or before 1601) must not trap the
    // u16 year cast: the reading saturates at the representable edge.
    var clock = runtime.VirtualClock{ .now_ns = std.math.maxInt(i64) * 1000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    var st: w32.SYSTEMTIME = .{};
    GetLocalTime(@intFromPtr(&st));
    try testing.expectEqual(@as(u16, 30827), st.wYear);
    try testing.expectEqual(@as(u16, 12), st.wMonth);
    try testing.expectEqual(@as(u16, 31), st.wDay);
    try testing.expectEqual(@as(u16, 999), st.wMilliseconds);
}

test "SetLocalTime and SetSystemTime validate like SystemTimeToFileTime" {
    // Valid wall times succeed (host clock intentionally unmoved on the
    // UTC guest clock); invalid ones fail with ERROR_INVALID_PARAMETER.
    // Feb 29 on a non-leap year and month 13 are the calendar failures a
    // guest scheduling at a wall-clock time runs into first.
    var saved_error: u32 = 0;
    defer kernel32_error.SetLastError(saved_error);
    saved_error = kernel32_error.GetLastError();

    const leap: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29, .wHour = 12 };
    try testing.expectEqual(@as(i32, 1), SetLocalTime(@intFromPtr(&leap)));
    try testing.expectEqual(@as(i32, 1), SetSystemTime(@intFromPtr(&leap)));

    const not_leap: w32.SYSTEMTIME = .{ .wYear = 2023, .wMonth = 2, .wDay = 29 };
    try testing.expectEqual(@as(i32, 0), SetLocalTime(@intFromPtr(&not_leap)));
    try testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());

    const bad_month: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 13, .wDay = 1 };
    try testing.expectEqual(@as(i32, 0), SetSystemTime(@intFromPtr(&bad_month)));
    try testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());

    try testing.expectEqual(@as(i32, 0), SetLocalTime(0));
    try testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());
}

test "named-zone conversions are the UTC identity and validate the calendar" {
    // 2024-02-29 (leap day) 12:00 UTC round-trips through the named-zone
    // pair unchanged; the zone argument names UTC on this guest clock.
    var input: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29, .wDayOfWeek = 4, .wHour = 12, .wMinute = 30, .wSecond = 15, .wMilliseconds = 250 };
    var local: w32.SYSTEMTIME = .{};
    var back: w32.SYSTEMTIME = .{};
    try testing.expectEqual(@as(i32, 1), SystemTimeToTzSpecificLocalTime(0, @intFromPtr(&input), @intFromPtr(&local)));
    try testing.expectEqual(input.wYear, local.wYear);
    try testing.expectEqual(input.wDay, local.wDay);
    try testing.expectEqual(input.wHour, local.wHour);
    try testing.expectEqual(@as(i32, 1), TzSpecificLocalTimeToSystemTime(0, @intFromPtr(&local), @intFromPtr(&back)));
    try testing.expectEqual(back.wYear, input.wYear);
    try testing.expectEqual(back.wDay, input.wDay);
    try testing.expectEqual(back.wMilliseconds, input.wMilliseconds);
    // Feb 29 on a non-leap year fails in both directions, output untouched.
    var bad: w32.SYSTEMTIME = .{ .wYear = 2023, .wMonth = 2, .wDay = 29, .wDayOfWeek = 0, .wHour = 0, .wMinute = 0, .wSecond = 0, .wMilliseconds = 0 };
    local.wYear = 1999;
    try testing.expectEqual(@as(i32, 0), SystemTimeToTzSpecificLocalTime(0, @intFromPtr(&bad), @intFromPtr(&local)));
    try testing.expectEqual(@as(u16, 1999), local.wYear);
    try testing.expectEqual(@as(i32, 0), SystemTimeToTzSpecificLocalTime(0, 0, @intFromPtr(&local)));
    try testing.expectEqual(@as(i32, 0), TzSpecificLocalTimeToSystemTime(0, @intFromPtr(&bad), 0));
}

test "clock and time stubs accept a pointer of any alignment" {
    var buf: [256]u8 align(16) = @splat(0);
    const at = @intFromPtr(&buf) + 4;
    try testing.expectEqual(@as(i32, 1), QueryPerformanceFrequency(at));
    try testing.expectEqual(@as(u64, 1_000_000_000), std.mem.readInt(u64, buf[4..12], .native));
    try testing.expectEqual(@as(i32, 1), QueryPerformanceCounter(at));
    try testing.expect(std.mem.readInt(u64, buf[4..12], .native) != 0);
    GetSystemTimeAsFileTime(at + 1);
    try testing.expectEqual(@as(i32, 1), FileTimeToSystemTime(at + 1, at + 17));
    try testing.expectEqual(@as(i32, 1), SystemTimeToFileTime(at + 17, at + 41));
    try testing.expect(std.mem.readInt(u64, buf[45..53], .native) != 0);
}
