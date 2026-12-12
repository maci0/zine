const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const mem_alloc = @import("../kernel32/mem.zig");
const runtime = @import("../../runtime.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");

/// NTDLL stub implementations — NT Native API and CRT intrinsics.
/// Contains: NtQuerySystemInformation, RtlInitUnicodeString, SID functions,
/// _chkstk/_allmul/_alldiv (x86 inline asm), string helpers, RtlUnwind.
/// Implementation status: Stub
pub fn stub_RtlFreeAnsiString(ansiString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlFreeAnsiString({x})\n", .{ansiString});
}

/// Implementation status: Stub
pub fn stub_RtlUnicodeStringToAnsiString(destinationString: usize, sourceString: usize, allocateDestinationString: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlUnicodeStringToAnsiString({x}, {x}, {d})\n", .{ destinationString, sourceString, allocateDestinationString });
    return 0;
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
    const neg = ticks < 0;
    const mag: u64 = if (neg) @intCast(-@as(i128, ticks)) else @as(u64, @intCast(ticks));
    const ticks_per_second: u64 = 10_000_000;
    const total_secs = mag / ticks_per_second;
    const days_u = total_secs / 86_400;
    const secs_of_day = total_secs % 86_400;
    const days: i64 = @min(@as(i64, @intCast(@min(days_u, @as(u64, @intCast(@as(u64, @intCast(std.math.maxInt(i16)))))))), std.math.maxInt(i16));
    const out = @as(*align(1) TimeFields, @ptrFromInt(trace.addr(timeFields)));
    const sgn: i64 = if (neg) -1 else 1;
    out.* = .{
        .Year = 0,
        .Month = 0,
        .Day = @intCast(@as(i64, sgn) * days),
        .Hour = @intCast(sgn * @as(i64, @intCast(secs_of_day / 3600))),
        .Minute = @intCast(sgn * @as(i64, @intCast((secs_of_day / 60) % 60))),
        .Second = @intCast(sgn * @as(i64, @intCast(secs_of_day % 60))),
        .Milliseconds = @intCast(sgn * @as(i64, @intCast((mag % ticks_per_second) / 10_000))),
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

/// Implementation status: Stub
pub fn stub_RtlFreeSid(sid: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("NTDLL: RtlFreeSid({x})\n", .{sid});
    return 0;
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
    if (systemInformationClass == 0) { // SystemBasicInformation
        if (systemInformationLength >= 44) {
            const info = @as(*w32.SYSTEM_BASIC_INFORMATION, @ptrFromInt(systemInformation));
            info.* = .{
                .PageSize = 4096,
                .NumberOfPhysicalPages = 1024 * 1024,
                .AllocationGranularity = 65536,
                .MinimumUserModeAddress = 0x10000,
                .MaximumUserModeAddress = 0x7FFEFFFF,
                .ActiveProcessorsAffinityMask = 1,
                .NumberOfProcessors = 1,
            };
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 44;
            }
            return 0;
        }
    } else if (systemInformationClass == 2) { // SystemPerformanceInformation
        if (systemInformationLength >= 312) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..312], 0);
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 312;
            }
            return 0;
        }
    } else if (systemInformationClass == 3) { // SystemTimeOfDayInformation
        if (systemInformationLength >= 32) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..32], 0);
            // SYSTEMTIMEOFDAY_INFORMATION: BootTime (FILETIME), CurrentTime
            // (FILETIME), TimeZoneBias, Unknown[3]. Populating CurrentTime
            // from the guest clock keeps a guest reading the system time
            // via NTDLL in agreement with GetSystemTime/nanoTimestamp; a
            // zeroed struct silently reported 1601 in every mode.
            const ticks: i128 = @divFloor(runtime.nanoTimestamp(), 100) + 11644473600 * 10_000_000;
            const filetime: u64 = @intCast(@max(ticks, 0));
            @as(*align(1) u64, @ptrCast(info + 8)).* = filetime;
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 32;
            }
            return 0;
        }
    } else if (systemInformationClass == 5) { // SystemProcessInformation
        if (systemInformationLength >= 136) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..136], 0);
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 136;
            }
            return 0;
        }
    } else if (systemInformationClass == 8) { // SystemProcessorPerformanceInformation
        const total: u32 = 48;
        if (systemInformationLength >= total) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..total], 0);
            const qwords = @as([*]align(1) u64, @ptrCast(info));
            qwords[0] = 100000000; // IdleTime
            qwords[1] = 200000000; // KernelTime
            qwords[2] = 150000000; // UserTime
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = total;
            }
            return 0;
        }
    } else if (systemInformationClass == 11) { // SystemModuleInformation
        if (systemInformationLength >= 4) {
            const info = @as([*]u32, @ptrFromInt(systemInformation));
            info[0] = 0;
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 4;
            }
            return 0;
        }
    } else if (systemInformationClass == 18) { // SystemPageFileInformation
        if (systemInformationLength >= 32) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..32], 0);
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 32;
            }
            return 0;
        }
    } else if (systemInformationClass == 21) { // SystemFileCacheInformation
        if (systemInformationLength >= 36) {
            const info = @as([*]u8, @ptrFromInt(systemInformation));
            @memset(info[0..36], 0);
            if (returnLength != 0) {
                @as(*u32, @ptrFromInt(returnLength)).* = 36;
            }
            return 0;
        }
    }
    return 0xC0000002; // STATUS_NOT_IMPLEMENTED
}

/// Implementation status: Partially implemented
pub fn VerSetConditionMask(mask_lo: u32, mask_hi: u32, typeMask: u32, condition: u8) callconv(w32cc.WINAPI) u64 {
    _ = mask_hi;
    if (trace.enable_tracing) trace.print("NTDLL: VerSetConditionMask(mask=0x{x}, type=0x{x}, cond={d})\n", .{ mask_lo, typeMask, condition });
    if (typeMask == 0 or condition == 0) return mask_lo;

    var mask: u64 = mask_lo;
    const cond3: u64 = @as(u64, condition & 0x07);

    if (typeMask & 0x0000002 != 0) mask |= cond3 << 0; // VER_MINORVERSION
    if (typeMask & 0x0000001 != 0) mask |= cond3 << 3; // VER_MAJORVERSION
    if (typeMask & 0x0000004 != 0) mask |= cond3 << 6; // VER_BUILDNUMBER
    if (typeMask & 0x0000008 != 0) mask |= cond3 << 9; // VER_PLATFORMID
    if (typeMask & 0x0000010 != 0) mask |= cond3 << 12; // VER_SERVICEPACKMINOR
    if (typeMask & 0x0000020 != 0) mask |= cond3 << 15; // VER_SERVICEPACKMAJOR
    if (typeMask & 0x0000040 != 0) mask |= cond3 << 18; // VER_SUITENAME
    if (typeMask & 0x0000080 != 0) mask |= cond3 << 21; // VER_PRODUCT_TYPE

    return mask;
}

/// Unicode strings
/// Implementation status: Partially implemented
pub fn RtlInitUnicodeString(dest: usize, source: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("NTDLL: RtlInitUnicodeString(dest={x}, source={x})\n", .{ dest, source });
    if (dest == 0) return;

    const us = @as(*w32.UNICODE_STRING, @ptrFromInt(dest));

    if (source == 0) {
        us.* = .{};
        return;
    }

    const wstr = @as([*]const u16, @ptrFromInt(source));
    var len: u16 = 0;
    // Bound first: `wstr[len] != 0 and len < 32767` reads element 32767
    // before testing the bound, one past the scanned window.
    while (len < 32767 and wstr[len] != 0) : (len += 1) {}

    const byte_len = len * 2;
    us.Length = byte_len;
    us.MaximumLength = byte_len + 2;
    // Buffer is a 32-bit guest VA. A checked @intCast panics in safe builds
    // when a 64-bit host address reaches this stub, aborting the guest;
    // truncation matches the guest-visible field width.
    us.Buffer = @truncate(source);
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
) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("NTDLL: RtlAllocateAndInitializeSid(count={d})\n", .{subAuthCount});

    const count = @min(subAuthCount, 8);
    const sid_size: usize = 8 + @as(usize, count) * 4;
    const sid_ptr = mem_alloc.raw_alloc(sid_size) orelse return 0;

    const sid = @as([*]u8, @ptrCast(sid_ptr));
    sid[0] = 1; // Revision
    sid[1] = count;

    if (identAuth != 0) {
        const auth = @as([*]const u8, @ptrFromInt(identAuth));
        @memcpy(sid[2..8], auth[0..6]);
    } else {
        @memset(sid[2..8], 0);
    }

    const sub_auths = @as([*]align(1) u32, @ptrCast(@alignCast(sid + 8)));
    const subs = [_]u32{ sa0, sa1, sa2, sa3, sa4, sa5, sa6, sa7 };
    for (subs[0..count], 0..) |v, i| sub_auths[i] = v;

    return @intFromPtr(sid_ptr);
}

/// Implementation status: Partially implemented
pub fn RtlEqualSid(sid1: usize, sid2: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("NTDLL: RtlEqualSid({x}, {x})\n", .{ sid1, sid2 });
    if (sid1 == 0 or sid2 == 0) return 0;

    const s1 = @as([*]const u8, @ptrFromInt(sid1));
    const s2 = @as([*]const u8, @ptrFromInt(sid2));
    const count1 = s1[1];
    const count2 = s2[1];
    if (count1 != count2) return 0;

    const size: usize = 8 + @as(usize, count1) * 4;
    const equal = std.mem.eql(u8, s1[0..size], s2[0..size]);
    return if (equal) 1 else 0;
}

// x86 CRT intrinsics (_chkstk, _allmul, _alldiv)

pub const stub_chkstk = if (platform.is_x86)
    &chkstk_x86
else
    &chkstk_generic;

fn chkstk_x86() callconv(.naked) void {
    asm volatile (
        \\  push %%ecx
        \\  lea 8(%%esp), %%ecx
        \\  cmp $0x1000, %%eax
        \\  jb 2f
        \\1:
        \\  sub $0x1000, %%ecx
        \\  testl %%ecx, (%%ecx)
        \\  sub $0x1000, %%eax
        \\  cmp $0x1000, %%eax
        \\  ja 1b
        \\2:
        \\  sub %%eax, %%ecx
        \\  testl %%ecx, (%%ecx)
        \\  pop %%ecx
        \\  ret
    );
}

fn chkstk_generic() callconv(w32cc.WINAPI) void {}

pub const stub_allmul = if (platform.is_x86)
    &allmul_x86
else
    &allmul_generic;

fn allmul_x86() callconv(.naked) void {
    asm volatile (
        \\  mov 8(%%esp), %%ecx
        \\  mov 16(%%esp), %%eax
        \\  or %%ecx, %%eax
        \\  mov 12(%%esp), %%ecx
        \\  jnz 1f
        \\  mov 4(%%esp), %%eax
        \\  mull %%ecx
        \\  ret $16
        \\1:
        \\  push %%ebx
        \\  mull 4+4(%%esp)
        \\  mov %%eax, %%ebx
        \\  mov 8+4(%%esp), %%eax
        \\  mull %%ecx
        \\  add %%eax, %%ebx
        \\  mov 4+4(%%esp), %%eax
        \\  mull %%ecx
        \\  add %%ebx, %%edx
        \\  pop %%ebx
        \\  ret $16
    );
}

fn allmul_generic() callconv(w32cc.WINAPI) usize {
    return 0;
}

pub const stub_alldiv = if (platform.is_x86)
    &alldiv_x86
else
    &alldiv_generic;

fn alldiv_x86() callconv(.naked) void {
    asm volatile (
        \\  push %%esi
        \\  push %%edi
        \\  mov 12(%%esp), %%eax
        \\  mov 16(%%esp), %%edx
        \\  mov %%edx, %%esi
        \\  test %%edx, %%edx
        \\  jns 1f
        \\  neg %%edx
        \\  neg %%eax
        \\  sbb $0, %%edx
        \\1:
        \\  push %%edx
        \\  push %%eax
        \\  mov 28(%%esp), %%eax
        \\  mov 32(%%esp), %%edx
        \\  xor %%edx, %%esi
        \\  mov %%esi, %%edi
        \\  test %%edx, %%edx
        \\  jns 2f
        \\  neg %%edx
        \\  neg %%eax
        \\  sbb $0, %%edx
        \\2:
        \\  mov %%edx, %%ecx
        \\  mov %%eax, %%esi
        \\  test %%ecx, %%ecx
        \\  jnz 3f
        \\  pop %%eax
        \\  pop %%edx
        \\  divl %%esi
        \\  mov %%eax, %%esi
        \\  xor %%edx, %%edx
        \\  mov %%esi, %%eax
        \\  jmp 4f
        \\3:
        \\  pop %%eax
        \\  pop %%eax
        \\  xor %%edx, %%edx
        \\  divl %%ecx
        \\  xor %%edx, %%edx
        \\4:
        \\  test %%edi, %%edi
        \\  jns 5f
        \\  neg %%edx
        \\  neg %%eax
        \\  sbb $0, %%edx
        \\5:
        \\  pop %%edi
        \\  pop %%esi
        \\  ret $16
    );
}

fn alldiv_generic() callconv(w32cc.WINAPI) usize {
    return 0;
}

/// String/memory helpers (exported from NTDLL)
/// Implementation status: Partially implemented
pub fn strrchr(str_ptr: usize, c: i32) callconv(w32cc.WINAPI) usize {
    if (str_ptr == 0) return 0;
    const s = @as([*]const u8, @ptrFromInt(str_ptr));
    const ch: u8 = @truncate(@as(u32, @bitCast(c)));
    var last: usize = 0;
    var i: usize = 0;
    while (true) {
        if (s[i] == ch) last = str_ptr + i;
        if (s[i] == 0) break;
        i += 1;
    }
    return last;
}

/// Implementation status: Partially implemented
pub fn wcsicmp(s1_ptr: usize, s2_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (s1_ptr == 0 or s2_ptr == 0) return 0;
    // Code-point fold (astral-aware, NFC/NFD-insensitive) so a Deseret
    // capital equals its small letter instead of differing by low surrogate.
    const s1 = trace.c_span_w(s1_ptr);
    const s2 = trace.c_span_w(s2_ptr);
    return text_utils.eqlWideIgnoreCase(s1, s2);
}

/// Implementation status: Partially implemented
pub fn memmove(dest_ptr: usize, src_ptr: usize, count: usize) callconv(w32cc.WINAPI) usize {
    if (dest_ptr == 0 or src_ptr == 0 or count == 0) return dest_ptr;
    const dst = @as([*]u8, @ptrFromInt(dest_ptr));
    const src = @as([*]const u8, @ptrFromInt(src_ptr));
    if (dest_ptr < src_ptr or dest_ptr >= src_ptr + count) {
        for (0..count) |i| {
            dst[i] = src[i];
        }
    } else {
        var i = count;
        while (i > 0) {
            i -= 1;
            dst[i] = src[i];
        }
    }
    return dest_ptr;
}

// Tests

test "VerSetConditionMask builds correct mask" {
    const mask1 = VerSetConditionMask(0, 0, 0x01, 3);
    try std.testing.expect(mask1 == (3 << 3));

    const mask2 = VerSetConditionMask(@intCast(mask1 & 0xFFFFFFFF), 0, 0x02, 1);
    try std.testing.expect(mask2 == (3 << 3) | (1 << 0));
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
    // Regression: count=8 with sa4..sa7 set used to leave words 4..7 zero
    // (and return STATUS_SUCCESS=0 instead of the SID pointer), so a guest
    // comparing the SID against a domain SID saw S-1-5-...-0-0-0-0.
    const auth = [_]u8{ 0, 0, 0, 0, 0, 5 };
    const sid_addr = RtlAllocateAndInitializeSid(@intFromPtr(&auth), 8, 21, 1001, 7, 8, 9, 10, 11, 12);
    try std.testing.expect(sid_addr != 0);
    const sid = @as([*]const u8, @ptrFromInt(sid_addr));
    try std.testing.expectEqual(@as(u8, 1), sid[0]);
    try std.testing.expectEqual(@as(u8, 8), sid[1]);
    try std.testing.expectEqualSlices(u8, &auth, sid[2..8]);
    const subs_src = @as([*]align(1) const u32, @ptrCast(sid + 8));
    const want_subs = [_]u32{ 21, 1001, 7, 8, 9, 10, 11, 12 };
    for (want_subs, 0..) |w, i| try std.testing.expectEqual(w, subs_src[i]);
    // Truncation and null-authority boundaries: a count above 8 clamps,
    // and a null authority zeroes bytes 2..8 rather than reading address 0.
    const clamped = RtlAllocateAndInitializeSid(0, 255, 1, 2, 3, 4, 5, 6, 7, 8);
    try std.testing.expect(clamped != 0);
    const csid = @as([*]const u8, @ptrFromInt(clamped));
    try std.testing.expectEqual(@as(u8, 8), csid[1]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0 }, csid[2..8]);

    const empty = RtlAllocateAndInitializeSid(0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
    try std.testing.expect(empty != 0);
    try std.testing.expectEqual(@as(u8, 0), @as([*]const u8, @ptrFromInt(empty))[1]);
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
