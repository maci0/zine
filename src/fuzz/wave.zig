//! Fuzz harness for the WAV files and resources of PlaySound
//! (`WaveFile.parse` in `win32/winmm/multimedia.zig`).
//!
//! Contract: what a parsed file has lies inside the input, a format has the 16
//! bytes of a PCMWAVEFORMAT, and the samples are the whole "data" chunk or the rest
//! of a file that was cut off.

const std = @import("std");
const WaveFile = @import("../win32/winmm/multimedia.zig").WaveFile;

const riff = "RIFF\x24\x00\x00\x00WAVE";
const fmt = "fmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1F\x00\x00\x40\x1F\x00\x00\x01\x00\x08\x00";

pub const seeds = [_][]const u8{
    riff ++ fmt ++ "data\x04\x00\x00\x00\x80\xFF\x80\x00",
    // A chunk of odd size, which is padded.
    riff ++ "LIST\x01\x00\x00\x00x\x00" ++ fmt ++ "data\x04\x00\x00\x00\x80",
    // Sizes past the end and near 2^32.
    riff ++ fmt ++ "junk\xFF\xFF\xFF\xFFdata",
    riff ++ fmt ++ "data\xFF\xFF\xFF\xFF\x01\x02",
    // No format, a short one, and none of the parts.
    riff ++ "data\x02\x00\x00\x00\x01\x02",
    riff ++ "fmt \x02\x00\x00\x00\x01\x00data\x00\x00\x00\x00",
    riff,
};

pub const Failure = error{ FormatTooShort, OutsideTheInput, NotTheDataChunk };

pub fn harness(_: std.mem.Allocator, data: []const u8) Failure!void {
    const wave = WaveFile.parse(data) orelse return;
    if (wave.format.len < 16) return error.FormatTooShort;
    const format_at = @intFromPtr(wave.format.ptr) -% @intFromPtr(data.ptr);
    const at = @intFromPtr(wave.samples.ptr) -% @intFromPtr(data.ptr);
    if (at < 8 or at > data.len or wave.samples.len > data.len - at or format_at > at or wave.format.len > at - format_at) return error.OutsideTheInput;
    const size = std.mem.readInt(u32, data[at - 4 ..][0..4], .little);
    if (!std.mem.eql(u8, data[at - 8 ..][0..4], "data") or wave.samples.len != @min(size, data.len - at)) return error.NotTheDataChunk;
}
