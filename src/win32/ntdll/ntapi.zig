const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const shared = @import("../shared.zig");
const security = @import("../advapi32/security.zig");
const ansi = @import("../../ansi.zig");
const runtime = @import("../../runtime.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");

/// NTDLL stub implementations — NT Native API and CRT intrinsics.
/// Contains: NtQuerySystemInformation, RtlInitUnicodeString, SID functions,
/// _chkstk/_allmul/_alldiv (x86 inline asm), string helpers, RtlUnwind.
/// ANSI_STRING and UNICODE_STRING share one layout; lengths are in bytes.
fn countedString(ptr: usize) *align(1) w32.UNICODE_STRING {
    return @ptrFromInt(trace.addr(ptr));
}

/// Implementation status: Fully implemented
pub fn stub_RtlFreeAnsiString(ansiString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlFreeAnsiString({x})\n", .{ansiString});
    if (ansiString == 0) return;
    const string = countedString(ansiString);
    if (string.Buffer != 0) shared.raw_free(@ptrFromInt(trace.addr(string.Buffer)));
    string.* = .{};
}

const STATUS_BUFFER_OVERFLOW: u32 = 0x80000005;
const STATUS_INVALID_PARAMETER_2: u32 = 0xC00000F0;
const STATUS_NO_MEMORY: u32 = 0xC0000017;

/// Points `destination` at room for `length` bytes plus a `nul_len`-byte
/// terminator: a new guest heap block when `allocate`, else its own buffer.
fn reserveString(destination: *align(1) w32.UNICODE_STRING, length: usize, nul_len: usize, allocate: bool) union(enum) { buffer: [*]u8, status: u32 } {
    const needed = length + nul_len;
    if (needed > std.math.maxInt(u16)) return .{ .status = STATUS_INVALID_PARAMETER_2 };
    if (allocate) {
        const memory = shared.raw_alloc(needed) orelse return .{ .status = STATUS_NO_MEMORY };
        destination.Buffer = @truncate(shared.hostToGuest(@intFromPtr(memory)));
        destination.MaximumLength = @intCast(needed);
    } else if (needed > destination.MaximumLength) return .{ .status = STATUS_BUFFER_OVERFLOW };
    destination.Length = @intCast(length);
    return .{ .buffer = @ptrFromInt(trace.addr(destination.Buffer)) };
}

/// Implementation status: Fully implemented
pub fn stub_RtlUnicodeStringToAnsiString(destinationString: usize, sourceString: usize, allocateDestinationString: u8) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlUnicodeStringToAnsiString({x}, {x}, {d})\n", .{ destinationString, sourceString, allocateDestinationString });
    const source = countedString(sourceString).*;
    const units = @as([*]const u16, @ptrFromInt(trace.addr(source.Buffer)))[0 .. source.Length / 2];
    // One byte per character, so never more than one per unit.
    var bytes: [std.math.maxInt(u16) / 2]u8 = undefined;
    const converted = ansi.wideToAnsi(units, &bytes);
    switch (reserveString(countedString(destinationString), converted.len, 1, allocateDestinationString != 0)) {
        .status => |status| return status,
        .buffer => |buffer| {
            @memcpy(buffer, converted);
            buffer[converted.len] = 0;
            return 0;
        },
    }
}

/// Implementation status: Fully implemented
pub fn stub_RtlAnsiStringToUnicodeString(destinationString: usize, sourceString: usize, allocateDestinationString: u8) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlAnsiStringToUnicodeString({x}, {x}, {d})\n", .{ destinationString, sourceString, allocateDestinationString });
    const source = countedString(sourceString).*;
    const bytes = @as([*]const u8, @ptrFromInt(trace.addr(source.Buffer)))[0..source.Length];
    switch (reserveString(countedString(destinationString), bytes.len * 2, 2, allocateDestinationString != 0)) {
        .status => |status| return status,
        .buffer => |buffer| {
            const units = @as([*]align(1) u16, @ptrCast(buffer));
            // Every CP1252 character is one UTF-16 unit.
            for (bytes, units) |byte, *unit| unit.* = @intCast(ansi.byteToCodepoint(byte));
            units[bytes.len] = 0;
            return 0;
        },
    }
}

/// TIME_FIELDS (ntddk.h): a broken-down interval. `RtlTimeToElapsedTimeFields`
/// and `RtlElapsedTimeToTimeFields` convert a LARGE_INTEGER duration in
/// 100 ns units to/from this shape. The day unit is a fixed 24 h here: an
/// elapsed interval is an absolute duration, not a calendar span, so no
/// DST transition can add or drop an hour (unlike a wall-clock date pair,
/// where a spring-forward day holds 23 h). Milliseconds is the sub-second
/// remainder, so a 1.5 s interval reads Seconds=1, Milliseconds=500.
const TimeFields = extern struct {
    Year: i16,
    Month: i16,
    Day: i16,
    Hour: i16,
    Minute: i16,
    Second: i16,
    Milliseconds: i16,
    Weekday: i16,
};

fn readLargeInteger(ptr: usize) i64 {
    const lo = @as(*align(1) const u32, @ptrFromInt(trace.addr(ptr))).*;
    const hi = @as(*align(1) const u32, @ptrFromInt(trace.addr(ptr + 4))).*;
    const bits: u64 = (@as(u64, hi) << 32) | lo;
    return @bitCast(bits);
}

fn writeLargeInteger(ptr: usize, value: i64) void {
    const bits: u64 = @bitCast(value);
    @as(*align(1) u32, @ptrFromInt(trace.addr(ptr))).* = @intCast(bits & 0xFFFFFFFF);
    @as(*align(1) u32, @ptrFromInt(trace.addr(ptr + 4))).* = @intCast(bits >> 32);
}

/// Splits an elapsed LARGE_INTEGER (100 ns units) into TIME_FIELDS
/// (Days/Hours/Minutes/Seconds/Milliseconds). Negative intervals keep
/// their sign on every field, matching Windows; the sub-second remainder
/// is truncated toward zero so Milliseconds stays in [0, 999] in magnitude.
/// Days saturates at the i16 range rather than wrapping (a >90-year
/// interval cannot be named, and wrapping would read as a short interval).
/// Implementation status: Fully implemented
pub fn stub_RtlTimeToElapsedTimeFields(time: usize, timeFields: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlTimeToElapsedTimeFields({x}, {x})\n", .{ time, timeFields });
    if (time == 0 or timeFields == 0) return;
    const ticks: i64 = readLargeInteger(time);
    const ticks_per_second = 10_000_000;
    const total_secs = @divTrunc(ticks, ticks_per_second);
    const days = @divTrunc(total_secs, 86_400);
    const secs_of_day = @rem(total_secs, 86_400);
    @as(*align(1) TimeFields, @ptrFromInt(trace.addr(timeFields))).* = .{
        .Year = 0,
        .Month = 0,
        .Day = @intCast(std.math.clamp(days, -std.math.maxInt(i16), std.math.maxInt(i16))),
        .Hour = @intCast(@divTrunc(secs_of_day, 3600)),
        .Minute = @intCast(@rem(@divTrunc(secs_of_day, 60), 60)),
        .Second = @intCast(@rem(secs_of_day, 60)),
        .Milliseconds = @intCast(@divTrunc(@rem(ticks, ticks_per_second), 10_000)),
        .Weekday = 0,
    };
}

/// Inverse of RtlTimeToElapsedTimeFields: assembles a LARGE_INTEGER
/// duration (100 ns units) from TIME_FIELDS. Year/Month/Weekday are
/// ignored (an elapsed interval has no calendar anchor); the sign follows
/// Day, with the smaller fields taken at the same sign so a mixed-sign
/// struct still sums to the signed total Windows computes. The total
/// saturates at the i64 extremes instead of wrapping.
/// Implementation status: Fully implemented
pub fn stub_RtlElapsedTimeToTimeFields(timeFields: usize, time: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlElapsedTimeToTimeFields({x}, {x})\n", .{ timeFields, time });
    if (timeFields == 0 or time == 0) return;
    const f = @as(*align(1) const TimeFields, @ptrFromInt(trace.addr(timeFields))).*;
    const total_secs: i128 = @as(i128, f.Day) * 86_400 + @as(i128, f.Hour) * 3600 + @as(i128, f.Minute) * 60 + @as(i128, f.Second);
    var ticks: i128 = total_secs * 10_000_000 + @as(i128, f.Milliseconds) * 10_000;
    ticks = std.math.clamp(ticks, std.math.minInt(i64), std.math.maxInt(i64));
    writeLargeInteger(time, @intCast(ticks));
}

const testing = std.testing;

test "RtlTimeToElapsedTimeFields splits a duration on absolute time" {
    // 1 day + 1 h + 1 min + 1 s + 500 ms in 100 ns ticks.
    const ticks: i64 = @intCast((86_400 + 3600 + 60 + 1) * 10_000_000 + 500 * 10_000);
    var in: [2]u32 = undefined;
    const bits: u64 = @bitCast(ticks);
    in[0] = @intCast(bits & 0xFFFFFFFF);
    in[1] = @intCast(bits >> 32);
    var out: TimeFields = undefined;
    stub_RtlTimeToElapsedTimeFields(@intFromPtr(&in), @intFromPtr(&out));
    try testing.expectEqual(@as(i16, 1), out.Day);
    try testing.expectEqual(@as(i16, 1), out.Hour);
    try testing.expectEqual(@as(i16, 1), out.Minute);
    try testing.expectEqual(@as(i16, 1), out.Second);
    try testing.expectEqual(@as(i16, 500), out.Milliseconds);
    // A full 24 h reads as one day, never 24 hours: the elapsed pair must
    // not drift across a DST transition the way wall-clock date math does.
    const day_ticks: i64 = 86_400 * 10_000_000;
    var din: [2]u32 = undefined;
    const dbits: u64 = @bitCast(day_ticks);
    din[0] = @intCast(dbits & 0xFFFFFFFF);
    din[1] = @intCast(dbits >> 32);
    var dout: TimeFields = undefined;
    stub_RtlTimeToElapsedTimeFields(@intFromPtr(&din), @intFromPtr(&dout));
    try testing.expectEqual(@as(i16, 1), dout.Day);
    try testing.expectEqual(@as(i16, 0), dout.Hour);
    // Negative intervals keep their sign on every field.
    const neg: i64 = -3_600 * 10_000_000;
    var nin: [2]u32 = undefined;
    const nbits: u64 = @bitCast(neg);
    nin[0] = @intCast(nbits & 0xFFFFFFFF);
    nin[1] = @intCast(nbits >> 32);
    var nout: TimeFields = undefined;
    stub_RtlTimeToElapsedTimeFields(@intFromPtr(&nin), @intFromPtr(&nout));
    try testing.expectEqual(@as(i16, 0), nout.Day);
    try testing.expectEqual(@as(i16, -1), nout.Hour);
    // Null pointers are a no-op (output untouched), never a crash.
    var guard: TimeFields = .{ .Year = 7, .Month = 8, .Day = 9, .Hour = 10, .Minute = 11, .Second = 12, .Milliseconds = 13, .Weekday = 14 };
    stub_RtlTimeToElapsedTimeFields(0, @intFromPtr(&guard));
    try testing.expectEqual(@as(i16, 9), guard.Day);
}

test "RtlElapsedTimeToTimeFields round-trips RtlTimeToElapsedTimeFields" {
    const fields: TimeFields = .{ .Year = 0, .Month = 0, .Day = 2, .Hour = 3, .Minute = 4, .Second = 5, .Milliseconds = 6, .Weekday = 0 };
    var ticks_lo: u32 = 0;
    var ticks_hi: u32 = 0;
    var storage: [2]u32 = .{ 0, 0 };
    stub_RtlElapsedTimeToTimeFields(@intFromPtr(&fields), @intFromPtr(&storage));
    ticks_lo = storage[0];
    ticks_hi = storage[1];
    const expected: i128 = (@as(i128, 2) * 86_400 + 3 * 3600 + 4 * 60 + 5) * 10_000_000 + 6 * 10_000;
    const got: i128 = (@as(i128, ticks_hi) << 32) | ticks_lo;
    try testing.expectEqual(expected, got);
    var back: TimeFields = undefined;
    stub_RtlTimeToElapsedTimeFields(@intFromPtr(&storage), @intFromPtr(&back));
    try testing.expectEqual(@as(i16, 2), back.Day);
    try testing.expectEqual(@as(i16, 3), back.Hour);
    try testing.expectEqual(@as(i16, 4), back.Minute);
    try testing.expectEqual(@as(i16, 5), back.Second);
    try testing.expectEqual(@as(i16, 6), back.Milliseconds);
}

/// Implementation status: Stub
pub fn stub_NtClose(handle: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: NtClose({x})\n", .{handle});
    return 0;
}

/// Implementation status: Fully implemented
pub fn stub_RtlFreeSid(sid: usize) callconv(w32cc.WINAPI) usize {
    return security.FreeSid(sid);
}

/// Implementation status: No-op fallback
pub fn stub_RtlUnwind(targetFrame: usize, targetIp: usize, exceptionRecord: usize, returnValue: usize) callconv(w32cc.WINAPI) void {
    _ = targetFrame;
    _ = targetIp;
    _ = exceptionRecord;
    _ = returnValue;
    if (trace.enable_tracing) trace.print("NTDLL: RtlUnwind (no-op)\n", .{});
}

/// Implementation status: Partially implemented
pub fn NtQuerySystemInformation(systemInformationClass: u32, systemInformation: usize, systemInformationLength: u32, returnLength: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: NtQuerySystemInformation(class={d}, info={x}, len={d}, ret_len={x})\n", .{ systemInformationClass, systemInformation, systemInformationLength, returnLength });
    const size: u32 = switch (systemInformationClass) {
        0 => 44, // SystemBasicInformation
        2 => 312, // SystemPerformanceInformation
        3 => 32, // SystemTimeOfDayInformation
        5 => 136, // SystemProcessInformation
        8 => 48, // SystemProcessorPerformanceInformation
        11 => 4, // SystemModuleInformation: a zero module count
        18 => 32, // SystemPageFileInformation
        21 => 36, // SystemFileCacheInformation
        else => return 0xC0000002, // STATUS_NOT_IMPLEMENTED
    };
    if (returnLength != 0) trace.writeGuestPtr(returnLength, size);
    if (systemInformationLength < size) return 0xC0000004; // STATUS_INFO_LENGTH_MISMATCH
    const info = @as([*]u8, @ptrFromInt(trace.addr(systemInformation)));
    @memset(info[0..size], 0);
    switch (systemInformationClass) {
        0 => @as(*align(1) w32.SYSTEM_BASIC_INFORMATION, @ptrCast(info)).* = .{
            .PageSize = 4096,
            .NumberOfPhysicalPages = 1024 * 1024,
            .AllocationGranularity = 65536,
            .MinimumUserModeAddress = 0x10000,
            .MaximumUserModeAddress = 0x7FFEFFFF,
            .ActiveProcessorsAffinityMask = 1,
            .NumberOfProcessors = 1,
        },
        3 => {
            // SYSTEMTIMEOFDAY_INFORMATION: BootTime (FILETIME), CurrentTime
            // (FILETIME), TimeZoneBias, Unknown[3]. Populating CurrentTime
            // from the guest clock keeps a guest reading the system time
            // via NTDLL in agreement with GetSystemTime/nanoTimestamp; a
            // zeroed struct silently reported 1601 in every mode.
            const ticks: i128 = @divFloor(runtime.nanoTimestamp(), 100) + 11644473600 * 10_000_000;
            const filetime: u64 = @intCast(@max(ticks, 0));
            @as(*align(1) u64, @ptrCast(info + 8)).* = filetime;
        },
        8 => {
            const qwords = @as([*]align(1) u64, @ptrCast(info));
            qwords[0] = 100000000; // IdleTime
            qwords[1] = 200000000; // KernelTime
            qwords[2] = 150000000; // UserTime
        },
        else => {},
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn VerSetConditionMask(mask_lo: u32, mask_hi: u32, typeMask: u32, condition: u8) callconv(w32cc.WINAPI) u64 {
    if (trace.enable_tracing) trace.print("NTDLL: VerSetConditionMask(mask=0x{x}, type=0x{x}, cond={d})\n", .{ mask_lo, typeMask, condition });
    var mask = @as(u64, mask_hi) << 32 | mask_lo;
    // Three condition bits per VER_* type bit, VER_MINORVERSION (1) lowest.
    for (0..8) |i| {
        if (typeMask >> @intCast(i) & 1 != 0) mask |= @as(u64, condition & 7) << @intCast(i * 3);
    }
    return mask;
}

/// Unicode strings
/// Implementation status: Partially implemented
pub fn RtlInitUnicodeString(dest: usize, source: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlInitUnicodeString(dest={x}, source={x})\n", .{ dest, source });
    if (dest == 0) return;

    const us = countedString(dest);

    if (source == 0) {
        us.* = .{};
        return;
    }

    const wstr = @as([*]const u16, @ptrFromInt(trace.addr(source)));
    // Length and MaximumLength are u16 byte counts, NUL included in the latter.
    const max_units = std.math.maxInt(u16) / 2 - 1;
    var len: u16 = 0;
    while (len < max_units and wstr[len] != 0) : (len += 1) {}

    us.* = .{
        .Length = len * 2,
        .MaximumLength = len * 2 + 2,
        // Buffer is a 32-bit guest VA. A checked @intCast panics in safe builds
        // when a 64-bit host address reaches this stub, aborting the guest;
        // truncation matches the guest-visible field width.
        .Buffer = @truncate(source),
    };
}

/// SID functions
/// Implementation status: Partially implemented
pub fn RtlAllocateAndInitializeSid(
    identAuth: usize,
    subAuthCount: u8,
    sa0: u32,
    sa1: u32,
    sa2: u32,
    sa3: u32,
    sa4: u32,
    sa5: u32,
    sa6: u32,
    sa7: u32,
    pSid: usize,
) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlAllocateAndInitializeSid(count={d})\n", .{subAuthCount});

    if (subAuthCount > 8) return 0xC0000078; // STATUS_INVALID_SID
    if (identAuth == 0 or pSid == 0) return 0xC000000D; // STATUS_INVALID_PARAMETER
    const sid = security.allocateSid(identAuth, subAuthCount, &.{ sa0, sa1, sa2, sa3, sa4, sa5, sa6, sa7 }) orelse return STATUS_NO_MEMORY;
    trace.writeGuestPtr(pSid, shared.hostToGuest(@intFromPtr(sid)));
    return 0;
}

/// Implementation status: Partially implemented
pub fn RtlEqualSid(sid1: usize, sid2: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlEqualSid({x}, {x})\n", .{ sid1, sid2 });
    if (sid1 == 0 or sid2 == 0) return 0;

    return security.EqualSid(@ptrFromInt(trace.addr(sid1)), @ptrFromInt(trace.addr(sid2)));
}

// x86 CRT intrinsics (_chkstk, _allmul, _alldiv)

pub const stub_chkstk = if (platform.is_x86)
    &chkstk_x86
else
    &chkstk_generic;

/// Probes and allocates EAX bytes of stack: the caller continues with ESP
/// lowered by EAX, every page in between touched in order.
fn chkstk_x86() callconv(.naked) void {
    asm volatile (
        \\  push %%ecx
        \\  lea 8(%%esp), %%ecx
        \\1:
        \\  cmp $0x1000, %%eax
        \\  jb 2f
        \\  sub $0x1000, %%ecx
        \\  testl %%ecx, (%%ecx)
        \\  sub $0x1000, %%eax
        \\  jmp 1b
        \\2:
        \\  sub %%eax, %%ecx
        \\  testl %%ecx, (%%ecx)
        \\  mov %%esp, %%eax
        \\  mov %%ecx, %%esp
        \\  mov (%%eax), %%ecx
        \\  push 4(%%eax)
        \\  ret
    );
}

fn chkstk_generic() callconv(w32cc.WINAPI) void {}

/// LONGLONG arguments take two stack slots each, low half first; the product
/// comes back in EDX:EAX.
/// Implementation status: Fully implemented on x86 (EAX only elsewhere)
pub fn allmul(a_lo: u32, a_hi: u32, b_lo: u32, b_hi: u32) callconv(w32cc.WINAPI) u64 {
    return wide64(a_lo, a_hi) *% wide64(b_lo, b_hi);
}

/// Implementation status: Fully implemented on x86 (EAX only elsewhere)
pub fn alldiv(a_lo: u32, a_hi: u32, b_lo: u32, b_hi: u32) callconv(w32cc.WINAPI) i64 {
    const dividend: i64 = @bitCast(wide64(a_lo, a_hi));
    const divisor: i64 = @bitCast(wide64(b_lo, b_hi));
    if (divisor == -1) return 0 -% dividend; // also the one quotient that overflows
    if (divisor == 0) {
        // The guest gets the processor's divide error, as from _alldiv.
        if (comptime platform.is_x86) asm volatile ("divl %[zero]"
            :
            : [zero] "r" (@as(u32, 0)),
            : .{ .eax = true, .edx = true });
        return 0;
    }
    return @divTrunc(dividend, divisor);
}

fn wide64(lo: u32, hi: u32) u64 {
    return @as(u64, hi) << 32 | lo;
}

/// CRT helpers exported from NTDLL, cdecl like their MSVCRT twins.
/// Implementation status: Partially implemented
pub fn strrchr(str_ptr: usize, c: i32) callconv(.c) usize {
    if (str_ptr == 0) return 0;
    const s = std.mem.span(@as([*:0]const u8, @ptrFromInt(trace.addr(str_ptr))));
    const ch: u8 = @truncate(@as(u32, @bitCast(c)));
    if (ch == 0) return str_ptr + s.len;
    return if (std.mem.findScalarLast(u8, s, ch)) |i| str_ptr + i else 0;
}

/// Implementation status: Partially implemented
pub fn wcsicmp(s1_ptr: usize, s2_ptr: usize) callconv(.c) i32 {
    if (s1_ptr == 0 or s2_ptr == 0) return 0;
    // Code-point fold (astral-aware, NFC/NFD-insensitive) so a Deseret
    // capital equals its small letter instead of differing by low surrogate.
    const s1 = trace.c_span_w(s1_ptr);
    const s2 = trace.c_span_w(s2_ptr);
    return text_utils.eqlWideIgnoreCase(s1, s2);
}

/// Implementation status: Partially implemented
pub fn memmove(dest_ptr: usize, src_ptr: usize, count: usize) callconv(.c) usize {
    if (dest_ptr == 0 or src_ptr == 0 or count == 0) return dest_ptr;
    const dst = @as([*]u8, @ptrFromInt(trace.addr(dest_ptr)));
    const src = @as([*]const u8, @ptrFromInt(trace.addr(src_ptr)));
    @memmove(dst[0..count], src[0..count]);
    return dest_ptr;
}

// Tests

test "VerSetConditionMask builds correct mask" {
    // winnt.h: VER_MINORVERSION 1, VER_MAJORVERSION 2; each type's condition
    // takes three bits in that order, and earlier conditions accumulate.
    const minor = VerSetConditionMask(0, 0, 0x01, 3);
    try std.testing.expectEqual(@as(u64, 3), minor);
    const both = VerSetConditionMask(@truncate(minor), 0, 0x02, 1);
    try std.testing.expectEqual(@as(u64, 3 | 1 << 3), both);
    try std.testing.expectEqual(@as(u64, 7 << 21), VerSetConditionMask(0, 0, 0x80, 7)); // VER_PRODUCT_TYPE
    try std.testing.expectEqual(@as(u64, 1 << 63 | 3), VerSetConditionMask(0, 1 << 31, 0x01, 3));
}

test "64-bit CRT helpers cover both halves and signs" {
    const cases = [_]struct { i64, i64 }{ .{ -1, 2 }, .{ 1 << 40, 10 }, .{ 0x1_0000_0001, 0x1_0000_0001 }, .{ -7_000_000_000, 3 }, .{ 7, -2 }, .{ std.math.minInt(i64), -1 }, .{ 5, 0x7_0000_0000 } };
    for (cases) |case| {
        const a: u64 = @bitCast(case[0]);
        const b: u64 = @bitCast(case[1]);
        try std.testing.expectEqual(a *% b, allmul(@truncate(a), @truncate(a >> 32), @truncate(b), @truncate(b >> 32)));
        const quotient: i64 = if (case[1] == -1) 0 -% case[0] else @divTrunc(case[0], case[1]);
        try std.testing.expectEqual(quotient, alldiv(@truncate(a), @truncate(a >> 32), @truncate(b), @truncate(b >> 32)));
    }
}

test "ANSI and UNICODE strings convert both ways" {
    if (std.math.maxInt(usize) > std.math.maxInt(u32)) if (@intFromPtr(shared.raw_alloc(8) orelse return error.OutOfMemory) >> 32 != 0) return error.SkipZigTest; // Buffer holds a guest VA
    const wide = std.unicode.utf8ToUtf16LeStringLiteral("5\u{20AC}");
    const source_units: [*]u16 = @ptrCast(@alignCast(shared.raw_alloc(8).?));
    @memcpy(source_units[0..2], wide);
    var source: w32.UNICODE_STRING = .{ .Length = 4, .MaximumLength = 4, .Buffer = @intCast(@intFromPtr(source_units)) };
    var narrow: w32.UNICODE_STRING = .{};
    try std.testing.expectEqual(STATUS_BUFFER_OVERFLOW, stub_RtlUnicodeStringToAnsiString(@intFromPtr(&narrow), @intFromPtr(&source), 0));
    try std.testing.expectEqual(@as(u32, 0), stub_RtlUnicodeStringToAnsiString(@intFromPtr(&narrow), @intFromPtr(&source), 1));
    try std.testing.expectEqual(@as(u16, 2), narrow.Length);
    try std.testing.expectEqual(@as(u16, 3), narrow.MaximumLength);
    try std.testing.expectEqualStrings("5\x80\x00", @as([*]const u8, @ptrFromInt(narrow.Buffer))[0..3]);

    var widened: w32.UNICODE_STRING = .{};
    try std.testing.expectEqual(@as(u32, 0), stub_RtlAnsiStringToUnicodeString(@intFromPtr(&widened), @intFromPtr(&narrow), 1));
    try std.testing.expectEqual(@as(u16, 4), widened.Length);
    try std.testing.expectEqualSlices(u16, wide ++ .{0}, @as([*]const u16, @ptrFromInt(widened.Buffer))[0..3]);
    stub_RtlFreeAnsiString(@intFromPtr(&narrow));
    try std.testing.expectEqual(@as(u32, 0), narrow.Buffer);
}

// UNICODE_STRING is 8 bytes with a 32-bit Buffer on every host, so the
// destination is decoded by offset rather than through the struct type.
fn usLength(buf: *const [8]u8) u16 {
    return @as(*align(1) const u16, @ptrCast(&buf[0])).*;
}
fn usMaxLength(buf: *const [8]u8) u16 {
    return @as(*align(1) const u16, @ptrCast(&buf[2])).*;
}
fn usBuffer(buf: *const [8]u8) u32 {
    return @as(*align(1) const u32, @ptrCast(&buf[4])).*;
}

test "RtlInitUnicodeString fills struct correctly" {
    var wstr = [_]u16{ 'H', 'i', 0 };
    var buf: [8]u8 align(4) = undefined;
    @memset(&buf, 0xFF);

    RtlInitUnicodeString(@intFromPtr(&buf), @intFromPtr(&wstr));

    try std.testing.expectEqual(@as(u16, 4), usLength(&buf)); // 2 chars * 2 bytes
    try std.testing.expectEqual(@as(u16, 6), usMaxLength(&buf)); // length + null terminator
    // Buffer holds the low 32 bits of the source guest VA.
    try std.testing.expectEqual(@as(u32, @truncate(@intFromPtr(&wstr))), usBuffer(&buf));
}

test "RtlInitUnicodeString with null source" {
    // A null source is the one case that never reaches the 32-bit Buffer
    // truncation, so this branch is asserted on the gate host too.
    var buf: [8]u8 align(4) = undefined;
    @memset(&buf, 0xFF);

    RtlInitUnicodeString(@intFromPtr(&buf), 0);

    try std.testing.expectEqual(@as(u16, 0), usLength(&buf));
    try std.testing.expectEqual(@as(u16, 0), usMaxLength(&buf));
    try std.testing.expectEqual(@as(u32, 0), usBuffer(&buf));
}

test "RtlInitUnicodeString with null destination writes nothing" {
    // Guest code can pass a null PUNICODE_STRING. The stub must return
    // before touching either pointer, so this holds on every host.
    var wstr = [_]u16{ 'H', 'i', 0 };

    RtlInitUnicodeString(0, @intFromPtr(&wstr));

    try std.testing.expectEqualSlices(u16, &.{ 'H', 'i', 0 }, &wstr);
}

test "RtlEqualSid compares correctly" {
    var sid1 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };
    var sid2 = [_]u8{ 1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0 };

    try std.testing.expectEqual(@as(i32, 1), RtlEqualSid(@intFromPtr(&sid1), @intFromPtr(&sid2)));

    sid2[8] = 19;
    try std.testing.expectEqual(@as(i32, 0), RtlEqualSid(@intFromPtr(&sid1), @intFromPtr(&sid2)));
}

test "RtlAllocateAndInitializeSid stores every subauthority, not only the first four" {
    // NTSTATUS RtlAllocateAndInitializeSid(..., PSID *Sid): the SID comes back
    // through the eleventh parameter, the return value is the status.
    const auth = [_]u8{ 0, 0, 0, 0, 0, 5 };
    var slot: u32 = 0;
    try std.testing.expectEqual(@as(u32, 0), RtlAllocateAndInitializeSid(@intFromPtr(&auth), 8, 21, 1001, 7, 8, 9, 10, 11, 12, @intFromPtr(&slot)));
    try std.testing.expect(slot != 0);
    const sid = @as([*]const u8, @ptrFromInt(slot));
    try std.testing.expectEqual(@as(u8, 1), sid[0]);
    try std.testing.expectEqual(@as(u8, 8), sid[1]);
    try std.testing.expectEqualSlices(u8, &auth, sid[2..8]);
    const subs_src = @as([*]align(1) const u32, @ptrCast(sid + 8));
    const want_subs = [_]u32{ 21, 1001, 7, 8, 9, 10, 11, 12 };
    for (want_subs, 0..) |w, i| try std.testing.expectEqual(w, subs_src[i]);
    try std.testing.expectEqual(@as(usize, 0), stub_RtlFreeSid(slot));

    // More than SID_MAX_SUB_AUTHORITIES-style counts and a null authority fail.
    try std.testing.expectEqual(@as(u32, 0xC0000078), RtlAllocateAndInitializeSid(@intFromPtr(&auth), 255, 1, 2, 3, 4, 5, 6, 7, 8, @intFromPtr(&slot)));
    try std.testing.expectEqual(@as(u32, 0xC000000D), RtlAllocateAndInitializeSid(0, 1, 1, 0, 0, 0, 0, 0, 0, 0, @intFromPtr(&slot)));

    try std.testing.expectEqual(@as(u32, 0), RtlAllocateAndInitializeSid(@intFromPtr(&auth), 0, 0, 0, 0, 0, 0, 0, 0, 0, @intFromPtr(&slot)));
    try std.testing.expectEqual(@as(u8, 0), @as([*]const u8, @ptrFromInt(slot))[1]);
}

test "RtlInitUnicodeString clamps a string its length field cannot hold" {
    const units = try std.testing.allocator.alloc(u16, 40_000);
    defer std.testing.allocator.free(units);
    @memset(units, 'a');
    var buf: [8]u8 align(4) = undefined;
    RtlInitUnicodeString(@intFromPtr(&buf), @intFromPtr(units.ptr));
    try std.testing.expectEqual(@as(u16, 65532), usLength(&buf));
    try std.testing.expectEqual(@as(u16, 65534), usMaxLength(&buf));
}

test "NtClose returns STATUS_SUCCESS" {
    try std.testing.expectEqual(@as(u32, 0), stub_NtClose(0x1234));
}

test "NtQuerySystemInformation class 3 reports the guest clock" {
    var clock = runtime.VirtualClock{ .now_ns = 1700000000000000000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    var buf: [32]u8 = undefined;
    @memset(&buf, 0xFF);
    var ret: u32 = 0;
    const rc = NtQuerySystemInformation(3, @intFromPtr(&buf), 32, @intFromPtr(&ret));
    try std.testing.expectEqual(@as(u32, 0), rc);
    try std.testing.expectEqual(@as(u32, 32), ret);
    const current = std.mem.readInt(u64, buf[8..16], .little);
    const want: u64 = @intCast(@divFloor(@as(i128, 1700000000000000000), 100) + 11644473600 * 10000000);
    try std.testing.expectEqual(want, current);
    try std.testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, buf[0..8], .little));
}
