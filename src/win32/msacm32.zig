//! MSACM32.dll: the audio compression manager of a system without codecs. It describes
//! PCM, and converts nothing.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const stub_common = @import("shared.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "acmMetrics", &acmMetrics },
    .{ "acmFormatTagDetailsW", &acmFormatTagDetailsW },
    .{ "acmFormatDetailsW", &acmFormatDetailsW },
    .{ "acmFormatSuggest", &acmFormatSuggest },
    .{ "acmFormatChooseW", stub_common.failing(1, canceled) },
    .{ "acmStreamOpen", stub_common.failing(8, not_possible) },
    .{ "acmStreamClose", stub_common.failing(2, invalid_handle) },
    .{ "acmStreamSize", stub_common.failing(4, invalid_handle) },
    .{ "acmStreamPrepareHeader", stub_common.failing(3, invalid_handle) },
    .{ "acmStreamUnprepareHeader", stub_common.failing(3, invalid_handle) },
    .{ "acmStreamConvert", stub_common.failing(3, invalid_handle) },
};

const invalid_handle = 5; // MMSYSERR_INVALHANDLE
const not_supported = 8; // MMSYSERR_NOTSUPPORTED
const invalid_parameter = 11; // MMSYSERR_INVALPARAM
const not_possible = 512; // ACMERR_NOTPOSSIBLE
const canceled = 513; // ACMERR_CANCELED

const wave_format_pcm = 1;
const wave_format_size = 18;

/// PCMWAVEFORMAT.
const Format = extern struct { tag: u16, channels: u16, rate: u32, bytes_per_second: u32, align_bytes: u16, bits: u16 };
const TagDetails = extern struct { size: u32, index: u32, tag: u32, format_size: u32, support: u32, count: u32, name: [48]u16 };
const FormatDetails = extern struct { size: u32, index: u32, tag: u32, support: u32, format: u32, format_size: u32, name: [128]u16 };

const rates = [_]u32{ 8000, 11025, 22050, 44100 };
/// Each rate with 8 and 16 bits, each in mono and stereo.
const format_count = rates.len * 4;

fn standard(index: usize) Format {
    return pcm(rates[index / 4], if (index % 4 < 2) 8 else 16, if (index % 2 == 0) 1 else 2);
}

fn pcm(rate: u32, bits: u16, channels: u16) Format {
    const frame = bits / 8 *| channels;
    return .{ .tag = wave_format_pcm, .channels = channels, .rate = rate, .bytes_per_second = rate *| frame, .align_bytes = frame, .bits = bits };
}

/// Implementation status: Partially implemented (the sizes of formats and filters, and
/// counts of drivers, which are 0)
pub fn acmMetrics(hao: usize, uMetric: u32, pMetric: usize) callconv(w32cc.WINAPI) u32 {
    _ = hao;
    if (pMetric == 0) return invalid_parameter;
    const value: u32 = switch (uMetric) {
        1...7, 51 => 0, // ACM_METRIC_COUNT_*, MAX_SIZE_FILTER
        50 => wave_format_size, // MAX_SIZE_FORMAT
        else => return not_supported,
    };
    trace.writeGuestPtr(pMetric, value);
    return 0;
}

/// Implementation status: Fully implemented for a system with PCM alone
pub fn acmFormatTagDetailsW(had: usize, paftd: usize, fdwDetails: u32) callconv(w32cc.WINAPI) u32 {
    _ = had;
    if (paftd == 0) return invalid_parameter;
    const details: *align(1) TagDetails = @ptrFromInt(trace.addr(paftd));
    const known = switch (fdwDetails & 0xF) {
        0 => details.index == 0, // ACM_FORMATTAGDETAILSF_INDEX
        1 => details.tag == wave_format_pcm, // FORMATTAG
        2 => details.tag == 0 or details.tag == wave_format_pcm, // LARGESTSIZE
        else => return invalid_parameter,
    };
    if (!known) return not_possible;
    details.* = .{ .size = details.size, .index = 0, .tag = wave_format_pcm, .format_size = @sizeOf(Format), .support = 0, .count = format_count, .name = @splat(0) };
    writeName(&details.name, "PCM", .{});
    return 0;
}

/// Implementation status: Fully implemented for a system with PCM alone
pub fn acmFormatDetailsW(had: usize, pafd: usize, fdwDetails: u32) callconv(w32cc.WINAPI) u32 {
    _ = had;
    if (pafd == 0) return invalid_parameter;
    const details: *align(1) FormatDetails = @ptrFromInt(trace.addr(pafd));
    if (details.format == 0 or details.format_size < @sizeOf(Format)) return invalid_parameter;
    const format: *align(1) Format = @ptrFromInt(trace.addr(details.format));
    switch (fdwDetails & 0xF) {
        0 => { // ACM_FORMATDETAILSF_INDEX
            if (details.tag != wave_format_pcm or details.index >= format_count) return not_possible;
            format.* = standard(details.index);
        },
        1 => if (format.tag != wave_format_pcm) return not_possible, // FORMAT
        else => return invalid_parameter,
    }
    details.tag = wave_format_pcm;
    details.support = 0;
    details.name = @splat(0);
    writeName(&details.name, "{d}.{d:0>3} kHz, {d} Bit, {s}", .{ format.rate / 1000, format.rate % 1000, format.bits, if (format.channels == 1) "Mono" else "Stereo" });
    return 0;
}

/// Suggests PCM with what the caller asks of it, or that of the source.
/// Implementation status: Fully implemented for a system with PCM alone
pub fn acmFormatSuggest(had: usize, pwfxSrc: usize, pwfxDst: usize, cbwfxDst: u32, fdwSuggest: u32) callconv(w32cc.WINAPI) u32 {
    _ = had;
    if (pwfxSrc == 0 or pwfxDst == 0 or cbwfxDst < @sizeOf(Format)) return invalid_parameter;
    const source: *align(1) const Format = @ptrFromInt(trace.addr(pwfxSrc));
    const to: *align(1) Format = @ptrFromInt(trace.addr(pwfxDst));
    const wants_tag = fdwSuggest & 0x10000 != 0;
    if (source.tag != wave_format_pcm or wants_tag and to.tag != wave_format_pcm) return not_possible;
    const channels = if (fdwSuggest & 0x20000 != 0) to.channels else source.channels;
    const rate = if (fdwSuggest & 0x40000 != 0) to.rate else source.rate;
    const bits = if (fdwSuggest & 0x80000 != 0) to.bits else source.bits;
    to.* = pcm(rate, bits, channels);
    return 0;
}

fn writeName(to: []align(1) u16, comptime fmt: []const u8, args: anytype) void {
    var buf: [128]u8 = undefined;
    const text = std.mem.print(&buf, fmt, args) catch return;
    for (to[0..@min(text.len, to.len - 1)], text[0..@min(text.len, to.len - 1)]) |*unit, byte| unit.* = byte;
}

/// Registers MSACM32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("MSACM32.dll", exports);
}

const testing = std.testing;

test "PCM is the only format, by number, tag and suggestion" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var tag: TagDetails = undefined;
        var format: Format = undefined;
        var other: Format = undefined;
        var details: FormatDetails = undefined;
        var size: u32 = 0;
    };
    try testing.expectEqual(0, acmMetrics(0, 50, @intFromPtr(&S.size)));
    try testing.expectEqual(wave_format_size, S.size);
    S.tag.index = 0;
    try testing.expectEqual(0, acmFormatTagDetailsW(0, @intFromPtr(&S.tag), 0));
    try testing.expectEqualStrings("PCM", &.{ @truncate(S.tag.name[0]), @truncate(S.tag.name[1]), @truncate(S.tag.name[2]) });
    S.tag.index = 1;
    try testing.expectEqual(not_possible, acmFormatTagDetailsW(0, @intFromPtr(&S.tag), 0));
    S.tag.tag = 2; // ADPCM
    try testing.expectEqual(not_possible, acmFormatTagDetailsW(0, @intFromPtr(&S.tag), 1));

    S.details = .{ .size = @sizeOf(FormatDetails), .index = format_count - 1, .tag = wave_format_pcm, .support = 0, .format = @intCast(@intFromPtr(&S.format)), .format_size = wave_format_size, .name = undefined };
    try testing.expectEqual(0, acmFormatDetailsW(0, @intFromPtr(&S.details), 0));
    try testing.expectEqual(pcm(44100, 16, 2), S.format);
    var name: [32]u8 = undefined;
    for (&name, S.details.name[0..32]) |*byte, unit| byte.* = @intCast(unit);
    try testing.expectEqualStrings("44.100 kHz, 16 Bit, Stereo", std.mem.sliceTo(&name, 0));
    S.details.index = format_count;
    try testing.expectEqual(not_possible, acmFormatDetailsW(0, @intFromPtr(&S.details), 0));

    // Mono is asked for, the rest is that of the source.
    S.other = pcm(8000, 8, 1);
    try testing.expectEqual(0, acmFormatSuggest(0, @intFromPtr(&S.format), @intFromPtr(&S.other), @sizeOf(Format), 0x20000));
    try testing.expectEqual(pcm(44100, 16, 1), S.other);
    S.format.tag = 2;
    try testing.expectEqual(not_possible, acmFormatSuggest(0, @intFromPtr(&S.format), @intFromPtr(&S.other), @sizeOf(Format), 0));
}
