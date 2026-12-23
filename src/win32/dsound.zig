//! DirectSound implementation.
const std = @import("std");
const runtime = @import("../runtime.zig");
const env = @import("../loader/env.zig");
const ordinals = @import("ordinals.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const renderer = @import("../gui/renderer.zig");
const w32 = @import("constants.zig");
const w32cc = @import("../calling_convention.zig");
const platform = @import("../platform.zig");

// --- COM VTables ---
//
// COM vtable structs MUST use u32 fields to match the 32-bit COM ABI.
// On x86_64, usize and function pointers are 8 bytes, which breaks the
// 4-byte-per-slot layout that 32-bit guest code expects when it does
// e.g. CALL [vtable + 0x10].

const IDirectSoundBufferVtbl = extern struct {
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    GetCaps: u32, // 3
    GetCurrentPosition: u32, // 4
    GetFormat: u32, // 5
    GetVolume: u32, // 6
    GetPan: u32, // 7
    GetFrequency: u32, // 8
    GetStatus: u32, // 9
    Initialize: u32, // 10
    Lock: u32, // 11
    Play: u32, // 12
    SetCurrentPosition: u32, // 13
    SetFormat: u32, // 14
    SetVolume: u32, // 15
    SetPan: u32, // 16
    SetFrequency: u32, // 17
    Stop: u32, // 18
    Unlock: u32, // 19
    Restore: u32, // 20
};

const IDirectSoundBuffer = extern struct {
    lpVtbl: u32, // guest pointer to vtable (u32 for 32-bit COM)
};

const IDirectSoundVtbl = extern struct {
    QueryInterface: u32, // 0
    AddRef: u32, // 1
    Release: u32, // 2
    CreateSoundBuffer: u32, // 3
    GetCaps: u32, // 4
    DuplicateSoundBuffer: u32, // 5
    SetCooperativeLevel: u32, // 6
    Compact: u32, // 7
    GetSpeakerConfig: u32, // 8
    SetSpeakerConfig: u32, // 9
    Initialize: u32, // 10
};

const IDirectSound = extern struct {
    lpVtbl: u32, // guest pointer to vtable (u32 for 32-bit COM)
};

// --- Audio Buffer Pool ---

const MAX_SOUND_BUFFERS = 128;

/// Per-buffer state for secondary DirectSound buffers.
const SoundBufferState = struct {
    com_obj: IDirectSoundBuffer = .{ .lpVtbl = 0 },
    /// Shared with the duplicates of the buffer.
    data: [*]u8 = undefined,
    has_data: bool = false,
    size: u32 = 0,
    volume: i32 = 0, // hundredths of dB, -10000..0
    pan: i32 = 0, // -10000 (left) to 10000 (right)
    playing: bool = false,
    looping: bool = false,
    // Playback anchor: monoNanoTimestamp() reading when `play_cursor` was
    // last banked, plus the sub-byte remainder of the most recent advance
    // (elapsed_ns * bytes_per_sec mod 1e9). Keeping the remainder is what
    // stops a sub-byte-per-poll rate (80 B/s polled every 1 ms is 0.08 B per
    // poll) from always flooring to a frozen cursor.
    play_start_ns: i128 = 0,
    play_remainder: u64 = 0,
    play_cursor: u32 = 0,
    sample_rate: u32 = 44100,
    channels: u16 = 2,
    bits_per_sample: u16 = 16,
    block_align: u16 = 4,
    bytes_per_sec: u32 = 176400,
    allocated: bool = false,
};

var buffer_pool: [MAX_SOUND_BUFFERS]SoundBufferState = @as([MAX_SOUND_BUFFERS]SoundBufferState, @splat(.{}));
var buffer_pool_count: u32 = 0;

/// The primary buffer every guest shares. It has a format, a volume and a play
/// state of its own, but no samples: nothing mixes from it.
var primary_buffer: SoundBufferState = .{};

/// Look up buffer state by `this` COM pointer. Caller must hold
/// `dsound_mutex` (the pool swap/claim races otherwise).
inline fn findBufferLocked(this: usize) ?*SoundBufferState {
    for (&buffer_pool, 0..) |*buf, i| {
        if (i >= buffer_pool_count) break;
        if (@intFromPtr(&buf.com_obj) == this) return buf;
    }
    return if (@intFromPtr(&primary_buffer.com_obj) == this) &primary_buffer else null;
}

/// Takes a slot that no buffer uses, or null. Caller holds `dsound_mutex`.
fn claimBufferLocked() ?*SoundBufferState {
    const buf = for (buffer_pool[0..buffer_pool_count]) |*slot| {
        if (!slot.allocated) break slot;
    } else blk: {
        if (buffer_pool_count == MAX_SOUND_BUFFERS) return null;
        buffer_pool_count += 1;
        break :blk &buffer_pool[buffer_pool_count - 1];
    };
    buf.* = .{ .allocated = true };
    return buf;
}

/// The buffer of a method's `this`, up to date with the clock. The caller unlocks
/// `dsound_mutex`, unless this returns null.
fn acquire(this: usize) ?*SoundBufferState {
    dsound_mutex.lock();
    if (findBufferLocked(this)) |buf| {
        _ = advancePlayCursor(buf, clock());
        return buf;
    }
    dsound_mutex.unlock();
    return null;
}

// --- Mixer ---
//
// The output is one stream, which a thread sends while any buffer plays. Every
// method first mixes the samples whose time has passed, so the guest can change
// them, and what it changes in how they play is heard from now on.

const output_rate = 44100;
/// Frames the web UI takes from its queue at a time: it leaves a shorter rest there.
const output_block = 4096;
/// How long the thread sleeps, so how late a sound is at most.
const mix_period_ms = 25;

/// Whether the thread runs. The rest is only of use then.
var mixing: bool = false;
/// Time of the last frame mixed.
var mixed_until: i128 = 0;
/// Frames the thread has not sent yet, before saturation. The samples of a longer
/// delay than fits are left out.
var mixed: [2 * output_block][2]i32 = undefined;
var mixed_len: usize = 0;
/// Frames sent, modulo `output_block`.
var sent: usize = 0;

/// The time up to which all buffers are played. Caller holds `dsound_mutex`.
fn clock() i128 {
    const now = runtime.monoNanoTimestamp();
    if (!mixing) return now;
    mixUntil(now);
    return mixed_until;
}

/// Mixes the whole frames that have passed. Caller holds `dsound_mutex`.
fn mixUntil(now: i128) void {
    const frames = @divFloor((now - mixed_until) * output_rate, std.time.ns_per_s);
    if (frames <= 0) return;
    const out = mixed[mixed_len..][0..@intCast(@min(frames, mixed.len - mixed_len))];
    @memset(out, .{ 0, 0 });
    mixed_len += out.len;
    // Rounded up, so that the positions never fall just short of a sample.
    mixed_until += @divFloor(frames * std.time.ns_per_s + output_rate - 1, output_rate);
    for (buffer_pool[0..buffer_pool_count]) |*buf| {
        if (!buf.playing) continue;
        mixBuffer(buf, out);
        _ = advancePlayCursor(buf, mixed_until);
    }
}

/// Adds what `buf` plays from its position on.
fn mixBuffer(buf: *const SoundBufferState, out: [][2]i32) void {
    const frame_size: u32 = buf.block_align;
    const frames: usize = buf.size / frame_size;
    if (frames == 0) return;
    const gains: volumePanGains = .fromState(buf.volume +| primary_buffer.volume, buf.pan);
    const gain = [2]i32{ @intFromFloat(@round(gains.left_mul * 32768)), @intFromFloat(@round(gains.right_mul * 32768)) };
    // Positions are 32.32 fixed point.
    const step = (@as(u64, buf.bytes_per_sec / frame_size) << 32) / output_rate;
    const ns_position = @as(u128, buf.play_cursor) * std.time.ns_per_s + buf.play_remainder;
    var position: u64 = @intCast((ns_position << 32) / (@as(u64, frame_size) * std.time.ns_per_s));
    const second = @intFromBool(buf.channels > 1);
    switch (buf.bits_per_sample) {
        inline 8, 16, 24, 32 => |bits| for (out) |*frame| {
            if (position >> 32 >= frames) {
                if (!buf.looping) return;
                position %= @as(u64, frames) << 32;
            }
            const at: usize = @intCast(position >> 32);
            const next = if (at + 1 < frames) at + 1 else if (buf.looping) 0 else at;
            const fraction: i32 = @intCast(position >> 17 & 0x7FFF);
            const bytes = [2][*]const u8{ buf.data + at * frame_size, buf.data + next * frame_size };
            for (frame, gain, [2]usize{ 0, second }) |*sum, g, channel| {
                const a = sampleAt(bits, bytes[0], channel);
                const b = sampleAt(bits, bytes[1], channel);
                sum.* += ((a + ((b - a) * fraction >> 15)) * g + 0x4000) >> 15;
            }
            position += step;
        },
        else => {},
    }
}

/// A sample in 16 bits. One of 8 bits is unsigned.
inline fn sampleAt(comptime bits: u16, frame: [*]const u8, channel: usize) i32 {
    if (bits == 8) return (@as(i32, frame[channel]) - 128) << 8;
    const high = frame + channel * (bits / 8) + (bits / 8 - 2);
    return std.mem.readInt(i16, high[0..2], .little);
}

/// Starts the thread for a buffer that begins to play, if anything is there to
/// hear it. Without it the clock alone moves the positions.
/// Caller holds `dsound_mutex`.
fn startMixer(now: i128) void {
    if (comptime !platform.is_native) return;
    if (mixing or renderer.active_backend != .web_ui) return;
    mixed_until = now;
    mixed_len = 0;
    const thread = std.Thread.spawn(.{}, runMixer, .{}) catch |err| {
        log.err("DSOUND: Play: cannot spawn the mixer thread: {t}", .{err});
        return;
    };
    thread.detach();
    mixing = true;
}

fn runMixer() void {
    var samples: Output = undefined;
    while (true) {
        runtime.hostSleep(mix_period_ms * std.time.ns_per_ms);
        dsound_mutex.lock();
        const len = takeMixed(&samples, runtime.monoNanoTimestamp());
        const done = !mixing;
        dsound_mutex.unlock();
        // Outside the lock, as a slow client can block it.
        pushSamples(.{ .rate = output_rate, .channels = 2 }, std.mem.sliceAsBytes(samples[0..len]));
        if (done) return;
    }
}

const Output = [mixed.len + output_block][2]i16;

/// Mixes until `now` and moves the result to `out`. Returns its length, and clears
/// `mixing` when no buffer plays on. Caller holds `dsound_mutex`.
fn takeMixed(out: *Output, now: i128) usize {
    mixUntil(now);
    var len = mixed_len;
    for (out[0..len], mixed[0..len]) |*to, from| {
        for (to, from) |*sample, sum| sample.* = std.math.lossyCast(i16, sum);
    }
    mixed_len = 0;
    sent = (sent + len) % output_block;
    mixing = for (buffer_pool[0..buffer_pool_count]) |*buf| {
        if (buf.playing) break true;
    } else false;
    if (!mixing and sent != 0) {
        const silence = out[len..][0 .. output_block - sent];
        @memset(silence, .{ 0, 0 });
        len += silence.len;
        sent = 0;
    }
    return len;
}

// --- COM Instances ---

var global_dsound: IDirectSound = undefined;
var dsound_vtbl: IDirectSoundVtbl = undefined;
var dsbuffer_vtbl: IDirectSoundBufferVtbl = undefined;

/// Truncate a host pointer to a 32-bit address for COM vtable entries
/// and register it as a native import with correct param count.
const noop = @import("com.zig").noop;
const method = @import("com.zig").method;
const callGuest = @import("com.zig").callGuest;

// --- IDirectSound Implementation ---

fn dsound_QueryInterface(this: *anyopaque, riid: usize, ppvObj: *?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = riid;
    ppvObj.* = @ptrCast(&global_dsound);
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSound::QueryInterface\n", .{});
    return 0; // S_OK
}

fn dsound_GetCaps(this: usize, pDSCaps: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSound::GetCaps(pDSCaps={x})\n", .{pDSCaps});
    if (pDSCaps != 0) {
        // DSCAPS structure (96 bytes)
        const caps = @as([*]u8, @ptrFromInt(pDSCaps));
        const declared_size = @as(*align(1) u32, @ptrFromInt(pDSCaps)).*;
        @memset(caps[0..@min(declared_size, 96)], 0);

        // dwSize
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 0)).* = @min(declared_size, 96);
        // dwFlags: DSCAPS_PRIMARYMONO | DSCAPS_PRIMARYSTEREO | DSCAPS_PRIMARY8BIT | DSCAPS_PRIMARY16BIT |
        //          DSCAPS_SECONDARYMONO | DSCAPS_SECONDARYSTEREO | DSCAPS_SECONDARY8BIT | DSCAPS_SECONDARY16BIT
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 4)).* = 0x00000FF0;
        // dwMinSecondarySampleRate
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 8)).* = 100;
        // dwMaxSecondarySampleRate
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 12)).* = 200000;
        // dwPrimaryBuffers
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 16)).* = 1;
        // dwMaxHwMixingAllBuffers
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 20)).* = 32;
        // dwMaxHwMixingStaticBuffers
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 24)).* = 32;
        // dwMaxHwMixingStreamingBuffers
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 28)).* = 32;
        // dwFreeHwMixingAllBuffers = same as max
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 32)).* = 32;
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 36)).* = 32;
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 40)).* = 32;
        // dwTotalHwMemBytes
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 56)).* = 16 * 1024 * 1024;
        // dwFreeHwMemBytes
        @as(*align(1) u32, @ptrFromInt(pDSCaps + 60)).* = 16 * 1024 * 1024;
    }
    return 0;
}

fn dsound_CreateSoundBuffer(this: usize, pcDSBufferDesc: usize, ppDSBuffer: usize, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = this;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSound::CreateSoundBuffer\n", .{});

    if (pcDSBufferDesc != 0) {
        const desc = @as(*align(1) const w32.DSBUFFERDESC, @ptrFromInt(pcDSBufferDesc));
        if (trace.enable_tracing) trace.print("DSOUND:   desc: size={d} flags={x} bytes={d} lpwfxFormat={x}\n", .{ desc.dwSize, desc.dwFlags, desc.dwBufferBytes, desc.lpwfxFormat });

        // DSBCAPS_PRIMARYBUFFER
        if (desc.dwFlags & w32.DSBCAPS_PRIMARYBUFFER != 0) {
            if (trace.enable_tracing) trace.print("DSOUND:   -> primary buffer\n", .{});
            if (ppDSBuffer != 0) {
                @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = @truncate(@intFromPtr(&primary_buffer.com_obj));
            }
            return 0;
        }

        // DSBSIZE_MIN and DSBSIZE_MAX. A shorter buffer than the guest asked
        // for would be written past its end.
        if (desc.dwBufferBytes < 4 or desc.dwBufferBytes > 0x0FFFFFFF) {
            if (ppDSBuffer != 0) @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = 0;
            return @bitCast(@as(u32, 0x80070057)); // DSERR_INVALIDPARAM
        }

        // Secondary buffer: claimed under the lock, as guest threads race here.
        dsound_mutex.lock();
        const claimed = claimBufferLocked();
        dsound_mutex.unlock();
        if (claimed) |buf| {
            // Set buffer size
            const buf_size = desc.dwBufferBytes;
            var data_ptr: ?[*]u8 = null;
            if (@import("kernel32/state.zig").global_env != null) {
                const data = @import("com.zig").allocLockable(buf_size) orelse {
                    dsound_mutex.lock();
                    buf.allocated = false;
                    dsound_mutex.unlock();
                    if (ppDSBuffer != 0) @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = 0;
                    log.err("DSOUND: CreateSoundBuffer: cannot allocate {d} bytes for a secondary buffer", .{buf_size});
                    return @bitCast(@as(u32, 0x8007000E)); // E_OUTOFMEMORY
                };
                @memset(data, 0);
                data_ptr = data.ptr;
            }
            dsound_mutex.lock();
            buf.com_obj.lpVtbl = @truncate(@intFromPtr(&dsbuffer_vtbl));
            buf.size = buf_size;
            if (data_ptr) |dp| {
                buf.data = dp;
                buf.has_data = true;
            }
            if (desc.lpwfxFormat != 0) {
                parseWaveFormatInto(buf, desc.lpwfxFormat);
            }
            const com_addr = @intFromPtr(&buf.com_obj);
            dsound_mutex.unlock();
            if (trace.enable_tracing) trace.print("DSOUND:   -> secondary buffer #{d}, size={d}\n", .{ buf - &buffer_pool[0], buf_size });
            if (ppDSBuffer != 0) {
                @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = @truncate(com_addr);
            }
            return 0;
        }
    }

    // No descriptor, or every slot is taken. Another caller's buffer is no
    // substitute: its first Release would free it under that caller.
    if (ppDSBuffer != 0) @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = 0;
    return @bitCast(@as(u32, if (pcDSBufferDesc == 0) 0x80070057 else 0x8007000E)); // DSERR_INVALIDPARAM, DSERR_OUTOFMEMORY
}

/// IDirectSound::DuplicateSoundBuffer — a buffer with a position of its own and the
/// samples of another.
/// Implementation status: Fully implemented
fn dsound_DuplicateSoundBuffer(_: usize, original: usize, ppDuplicate: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSound::DuplicateSoundBuffer\n", .{});
    const invalid: i32 = @bitCast(@as(u32, 0x80070057)); // DSERR_INVALIDPARAM
    if (ppDuplicate == 0) return invalid;
    const out: *align(1) u32 = @ptrFromInt(ppDuplicate);
    out.* = 0;
    const source = acquire(original) orelse return invalid;
    defer dsound_mutex.unlock();
    if (source == &primary_buffer) return invalid;
    const copy = claimBufferLocked() orelse return @bitCast(@as(u32, 0x8007000E)); // DSERR_OUTOFMEMORY
    copy.* = source.*;
    copy.playing = false;
    copy.play_cursor = 0;
    copy.play_remainder = 0;
    out.* = @truncate(@intFromPtr(&copy.com_obj));
    return 0;
}

fn parseWaveFormatInto(buf: *SoundBufferState, fmt_addr: u32) void {
    if (fmt_addr == 0) return;
    const fmt = @as(*align(1) const w32.WAVEFORMATEX, @ptrFromInt(fmt_addr));

    if (fmt.nChannels == 0 or fmt.nChannels > 8 or
        fmt.nSamplesPerSec == 0 or fmt.nSamplesPerSec > 200000 or
        (fmt.wBitsPerSample != 8 and fmt.wBitsPerSample != 16 and
            fmt.wBitsPerSample != 24 and fmt.wBitsPerSample != 32))
    {
        if (trace.enable_tracing) trace.print("DSOUND:   format INVALID: {d}Hz {d}ch {d}bit — skipping\n", .{ fmt.nSamplesPerSec, fmt.nChannels, fmt.wBitsPerSample });
        return;
    }

    buf.channels = fmt.nChannels;
    buf.sample_rate = fmt.nSamplesPerSec;
    buf.bits_per_sample = fmt.wBitsPerSample;
    // nBlockAlign and nAvgBytesPerSec are not validated above and a guest may
    // pass 0 for either. A zero block align makes every buffer-length
    // calculation collapse to zero, and a zero byte rate freezes the play
    // cursor for the life of the buffer, so derive what the format implies.
    buf.block_align = buf.channels * (buf.bits_per_sample / 8);
    buf.bytes_per_sec = buf.sample_rate * buf.block_align;

    if (trace.enable_tracing) trace.print("DSOUND:   format: {d}Hz {d}ch {d}bit\n", .{ buf.sample_rate, buf.channels, buf.bits_per_sample });
}

/// Format of the samples that go to the backend.
pub const OutputFormat = struct { rate: u32 = 22050, channels: u16 = 1, bits: u16 = 16 };

/// The one the backend knows.
var sent_format: ?OutputFormat = null;
var sent_format_mutex: runtime.Mutex = .{};

/// Sends samples. waveOut has a stream of its own, so the format can change.
pub fn pushSamples(format: OutputFormat, samples: []const u8) void {
    {
        sent_format_mutex.lock();
        defer sent_format_mutex.unlock();
        if (!std.meta.eql(sent_format, format)) renderer.setAudioFormat(format.rate, format.channels, format.bits);
        sent_format = format;
    }
    if (samples.len != 0) renderer.pushAudio(samples);
}

/// Guards the buffers and the mixer. Guest threads create, release and play
/// buffers concurrently. Never held across `pushAudio`, an allocation or a call of
/// the guest, so it cannot invert order with another lock.
var dsound_mutex: runtime.Mutex = .{};

// --- IDirectSoundBuffer Implementation ---

/// DirectSound volume: highest (most recent) per-buffer volume for external
/// access. Bitmap-array atomic: written by guest threads (SetVolume) and
/// the UI thread (winmm.zig handleVolumeFromUI) concurrently.
pub var dsound_volume: i32 = 0;

pub fn dsoundVolume() i32 {
    return @atomicLoad(i32, &dsound_volume, .acquire);
}

pub fn setDsoundVolume(v: i32) void {
    @atomicStore(i32, &dsound_volume, v, .release);
}

/// Sets the DirectSound volume from a linear 0..1 gain.
pub fn setDsoundVolumeLinear(linear: f32) void {
    if (linear <= 0.0001) return setDsoundVolume(-10000);
    const db100: i32 = @intFromFloat(@round(@log10(@as(f64, linear)) * 2000.0));
    setDsoundVolume(std.math.clamp(db100, -10000, 0));
}

fn dsbuffer_SetFormat(this: usize, pcfxFormat: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSoundBuffer::SetFormat\n", .{});
    if (pcfxFormat != 0) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        parseWaveFormatInto(buf, @intCast(pcfxFormat));
    }
    return 0;
}

fn dsbuffer_GetFormat(this: usize, pwfxFormat: usize, dwSizeAllocated: u32, pdwSizeWritten: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSoundBuffer::GetFormat\n", .{});
    const wfx_size: u32 = 18;
    if (pdwSizeWritten != 0) @as(*align(1) u32, @ptrFromInt(pdwSizeWritten)).* = wfx_size;

    if (pwfxFormat != 0 and dwSizeAllocated >= wfx_size) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        const fmt = @as(*align(1) w32.WAVEFORMATEX, @ptrFromInt(pwfxFormat));
        fmt.wFormatTag = 1;
        fmt.nChannels = buf.channels;
        fmt.nSamplesPerSec = buf.sample_rate;
        fmt.nAvgBytesPerSec = buf.sample_rate * buf.block_align;
        fmt.nBlockAlign = buf.block_align;
        fmt.wBitsPerSample = buf.bits_per_sample;
        fmt.cbSize = 0;
    }
    return 0;
}

fn dsbuffer_GetCaps(this: usize, pDSBCaps: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSoundBuffer::GetCaps\n", .{});
    if (pDSBCaps != 0) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        const caps = @as([*]u8, @ptrFromInt(pDSBCaps));
        const size = @as(*align(1) u32, @ptrFromInt(pDSBCaps));
        @memset(caps[0..@min(size.*, 20)], 0);
        size.* = 20;
        @as(*align(1) u32, @ptrFromInt(pDSBCaps + 4)).* = 0x000180E0;
        @as(*align(1) u32, @ptrFromInt(pDSBCaps + 8)).* = buf.size;
    }
    return 0;
}

fn dsbuffer_Lock(this: usize, dwOffset: u32, dwBytes: u32, ppvAudioPtr1: usize, pdwAudioBytes1: usize, ppvAudioPtr2: usize, pdwAudioBytes2: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    // The mixer is done with the samples that have played, so the guest can
    // replace them.
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    if (trace.enable_tracing) trace.print("DSOUND: Lock(off={d}, bytes={d}, size={d})\n", .{ dwOffset, dwBytes, buf.size });

    var offset = dwOffset;
    var bytes = dwBytes;
    // Only the primary has no samples; writing to it takes DSSCL_WRITEPRIMARY.
    if (buf.size == 0) return @bitCast(@as(u32, 0x88780046)); // DSERR_PRIOLEVEL

    if (dwFlags & w32.DSBLOCK_FROMWRITECURSOR != 0) {
        offset = writeCursorForPlay(buf.play_cursor - buf.play_cursor % buf.block_align, buf);
    }
    if (dwFlags & w32.DSBLOCK_ENTIREBUFFER != 0) {
        offset = 0;
        bytes = buf.size;
    }
    if (offset >= buf.size) offset = 0;
    if (bytes > buf.size) bytes = buf.size;

    const ptr1 = @as(*align(1) u32, @ptrFromInt(ppvAudioPtr1));
    const bytes1 = @as(*align(1) u32, @ptrFromInt(pdwAudioBytes1));

    if (offset + bytes <= buf.size) {
        ptr1.* = @truncate(@intFromPtr(buf.data) + offset);
        bytes1.* = bytes;
        if (ppvAudioPtr2 != 0) @as(*align(1) u32, @ptrFromInt(ppvAudioPtr2)).* = 0;
        if (pdwAudioBytes2 != 0) @as(*align(1) u32, @ptrFromInt(pdwAudioBytes2)).* = 0;
    } else {
        const first_part = buf.size - offset;
        ptr1.* = @truncate(@intFromPtr(buf.data) + offset);
        bytes1.* = first_part;
        if (ppvAudioPtr2 != 0) @as(*align(1) u32, @ptrFromInt(ppvAudioPtr2)).* = @truncate(@intFromPtr(buf.data));
        if (pdwAudioBytes2 != 0) @as(*align(1) u32, @ptrFromInt(pdwAudioBytes2)).* = bytes - first_part;
    }
    return 0;
}

/// Linear gains of the two output channels.
const volumePanGains = struct {
    left_mul: f32,
    right_mul: f32,

    fn fromState(volume_in: i32, pan_in: i32) volumePanGains {
        // Clamp at the use site as well as in SetVolume/SetPan: state
        // written through any other path must not turn 10^(vol/2000) into
        // amplification (vol=+10000 would multiply samples by 100000 and
        // square-wave them).
        const volume = std.math.clamp(volume_in, w32.DSBVOLUME_MIN, w32.DSBVOLUME_MAX);
        const pan = std.math.clamp(pan_in, -10000, 10000);
        if (volume == 0 and pan == 0) return .{ .left_mul = 1.0, .right_mul = 1.0 };

        // Convert volume from hundredths of dB to linear: 10^(vol/2000)
        const vol_f: f64 = @floatFromInt(volume);
        const v: f32 = @floatCast(std.math.pow(f64, 10.0, vol_f / 2000.0));

        // Convert pan to L/R multipliers
        var left_mul: f32 = v;
        var right_mul: f32 = v;
        if (pan < 0) {
            const pan_f: f64 = @floatFromInt(pan);
            right_mul *= @floatCast(std.math.pow(f64, 10.0, pan_f / 2000.0));
        } else if (pan > 0) {
            const pan_f: f64 = @floatFromInt(-pan);
            left_mul *= @floatCast(std.math.pow(f64, 10.0, pan_f / 2000.0));
        }
        return .{ .left_mul = left_mul, .right_mul = right_mul };
    }
};

/// Starts a buffer, or changes the looping of one that plays.
/// Caller holds `dsound_mutex`.
fn startPlaying(buf: *SoundBufferState, looping: bool, now: i128) void {
    // Banks the position, and finds out whether the buffer ran to its end.
    if (buf.playing) _ = advancePlayCursor(buf, now);
    // A Play resumes where Stop left the buffer, but from the end it starts over.
    if (!buf.playing and buf.play_cursor >= buf.size) {
        buf.play_cursor = 0;
        buf.play_remainder = 0;
    }
    buf.playing = true;
    buf.looping = looping;
    buf.play_start_ns = now;
}

fn dsbuffer_Play(this: usize, dwReserved1: u32, dwPriority: u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwReserved1;
    _ = dwPriority;
    if (trace.enable_tracing) trace.print("DSOUND: Play\n", .{});
    const looping = (dwFlags & 1) != 0; // DSBPLAY_LOOPING
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    const now = clock();
    // The primary has no samples.
    if (buf.size != 0) startMixer(now);
    startPlaying(buf, looping, now);
    return 0;
}

fn dsbuffer_Stop(this: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: Stop\n", .{});
    // Stops where `acquire` brought it, so that a later Play resumes there.
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    buf.playing = false;
    return 0;
}

/// Advance `buf`'s banked cursor to `now`, returning the new cursor.
/// Caller holds `dsound_mutex`. The sub-byte remainder of
/// elapsed*rate is kept in `play_remainder` and re-anchored in
/// `play_start_ns`, so repeated polls accumulate fractions instead of
/// discarding them. A looping buffer wraps modulo `size`; a non-looping
/// buffer clamps at the end (cursor == size) and stops, where the old
/// unconditional % size wrapped it to 0 and reported it still playing —
/// a guest polling GetCurrentPosition to detect the end of a one-shot
/// sound waited forever.
fn advancePlayCursor(buf: *SoundBufferState, now: i128) u32 {
    if (!buf.playing or buf.bytes_per_sec == 0 or buf.size == 0) return buf.play_cursor;
    if (buf.play_cursor >= buf.size and !buf.looping) {
        buf.playing = false;
        return buf.play_cursor;
    }
    const elapsed = now - buf.play_start_ns;
    if (elapsed <= 0) return buf.play_cursor;
    const total_ns_bytes: u128 = @as(u128, @intCast(elapsed)) * buf.bytes_per_sec + buf.play_remainder;
    const bytes: u128 = total_ns_bytes / std.time.ns_per_s;
    buf.play_remainder = @intCast(total_ns_bytes % std.time.ns_per_s);
    buf.play_start_ns = now;
    // Reduce in u128 before narrowing: a long poll gap (guest asleep or
    // stalled for hours at 176400 B/s, ~37 min at 192 kHz 5.1-channel) makes
    // `bytes` exceed u32, and `@intCast(cursor + bytes)` trapped in safe
    // builds (wrapped in ReleaseFast) before the modulo below could run.
    // Only the position inside the buffer is observable, so a looping
    // buffer reduces modulo `size` and a one-shot saturates at `size`.
    const advanced: u128 = @as(u128, buf.play_cursor) + bytes;
    if (buf.looping) {
        buf.play_cursor = @intCast(advanced % buf.size);
    } else if (advanced >= buf.size) {
        buf.play_cursor = buf.size;
        buf.playing = false;
    } else {
        buf.play_cursor = @intCast(advanced);
    }
    return buf.play_cursor;
}

fn writeCursorForPlay(play: u32, buf: *const SoundBufferState) u32 {
    const lead = @as(u32, buf.block_align) * 256;
    // A non-looping buffer parked at the end has no past-the-end write
    // cursor inside the buffer; report the last byte.
    if (buf.size == 0) return 0;
    if (!buf.looping and play >= buf.size) return buf.size - 1;
    return (play + lead) % buf.size;
}

fn dsbuffer_GetCurrentPosition(this: usize, pdwCurrentPlayCursor: usize, pdwCurrentWriteCursor: usize) callconv(w32cc.WINAPI) i32 {
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    // The guest copies whole frames from here.
    const play = buf.play_cursor - buf.play_cursor % buf.block_align;
    const write = writeCursorForPlay(play, buf);
    if (pdwCurrentPlayCursor != 0) @as(*align(1) u32, @ptrFromInt(pdwCurrentPlayCursor)).* = play;
    if (pdwCurrentWriteCursor != 0) @as(*align(1) u32, @ptrFromInt(pdwCurrentWriteCursor)).* = write;
    return 0;
}

fn dsbuffer_GetStatus(this: usize, pdwStatus: usize) callconv(w32cc.WINAPI) i32 {
    if (pdwStatus != 0) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        const looping: u32 = if (buf.looping) w32.DSBSTATUS_LOOPING else 0;
        const status = if (buf.playing) w32.DSBSTATUS_PLAYING | looping else 0;
        @as(*align(1) u32, @ptrFromInt(pdwStatus)).* = status;
    }
    return 0;
}

fn dsbuffer_SetCurrentPosition(this: usize, dwNewPosition: u32) callconv(w32cc.WINAPI) i32 {
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    // A position inside a frame would swap its bytes and channels.
    const position = if (buf.size > 0) dwNewPosition % buf.size else 0;
    buf.play_cursor = position - position % buf.block_align;
    // The fraction belongs to the old position.
    buf.play_remainder = 0;
    return 0;
}

fn dsbuffer_SetVolume(this: usize, lVolume: i32) callconv(w32cc.WINAPI) i32 {
    const vol = std.math.clamp(lVolume, w32.DSBVOLUME_MIN, w32.DSBVOLUME_MAX);
    if (acquire(this)) |buf| {
        defer dsound_mutex.unlock();
        buf.volume = vol;
    }
    setDsoundVolume(vol);
    if (trace.enable_tracing) trace.print("DSOUND: SetVolume({d})\n", .{vol});
    return 0;
}

fn dsbuffer_SetPan(this: usize, lPan: i32) callconv(w32cc.WINAPI) i32 {
    const pan = std.math.clamp(lPan, -10000, 10000);
    if (acquire(this)) |buf| {
        defer dsound_mutex.unlock();
        buf.pan = pan;
    }
    if (trace.enable_tracing) trace.print("DSOUND: SetPan({d})\n", .{pan});
    return 0;
}

fn dsbuffer_GetPan(this: usize, plPan: usize) callconv(w32cc.WINAPI) i32 {
    if (plPan != 0) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        @as(*align(1) i32, @ptrFromInt(plPan)).* = buf.pan;
    }
    return 0;
}

fn dsbuffer_GetVolume(this: usize, plVolume: usize) callconv(w32cc.WINAPI) i32 {
    if (plVolume != 0) {
        const buf = acquire(this) orelse return 0;
        defer dsound_mutex.unlock();
        @as(*align(1) i32, @ptrFromInt(plVolume)).* = buf.volume;
    }
    return 0;
}

/// IDirectSoundBuffer::SetFrequency — how fast the samples play; 0 as recorded.
/// Implementation status: Fully implemented
fn dsbuffer_SetFrequency(this: usize, frequency: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: SetFrequency({d})\n", .{frequency});
    // DSBFREQUENCY_MIN and DSBFREQUENCY_MAX.
    if (frequency != 0 and (frequency < 100 or frequency > 200000)) return @bitCast(@as(u32, 0x80070057)); // DSERR_INVALIDPARAM
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    buf.bytes_per_sec = (if (frequency != 0) frequency else buf.sample_rate) * buf.block_align;
    return 0;
}

fn dsbuffer_GetFrequency(this: usize, out: usize) callconv(w32cc.WINAPI) i32 {
    if (out == 0) return @bitCast(@as(u32, 0x80070057)); // DSERR_INVALIDPARAM
    const buf = acquire(this) orelse return 0;
    defer dsound_mutex.unlock();
    @as(*align(1) u32, @ptrFromInt(out)).* = buf.bytes_per_sec / buf.block_align;
    return 0;
}

/// IDirectSoundBuffer::Release — frees the buffer's slot, and its samples with the
/// last buffer that shares them.
/// Implementation status: Partially implemented (AddRef does not count)
fn dsbuffer_Release(this: *anyopaque) callconv(w32cc.WINAPI) u32 {
    const buf = acquire(@intFromPtr(this)) orelse return 0;
    const last = buf.*;
    if (buf == &primary_buffer) buf.playing = false else buf.* = .{};
    const shared = for (buffer_pool[0..buffer_pool_count]) |*other| {
        if (other.has_data and other.data == last.data) break true;
    } else false;
    dsound_mutex.unlock();
    // Outside the lock, as the allocator may contend.
    if (last.has_data and !shared) @import("shared.zig").raw_free(last.data);
    return 0;
}

/// Registers DSOUND.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const d1 = noop(1, "DSOUND: DummyStub1");
    const d2 = noop(2, "DSOUND: DummyStub2");
    const d3 = noop(3, "DSOUND: DummyStub3");

    dsound_vtbl = .{
        .QueryInterface = method(dsound_QueryInterface),
        .AddRef = d1,
        .Release = d1,
        .CreateSoundBuffer = method(dsound_CreateSoundBuffer),
        .GetCaps = method(dsound_GetCaps),
        .DuplicateSoundBuffer = method(dsound_DuplicateSoundBuffer),
        .SetCooperativeLevel = noop(3, "DSOUND: IDirectSound::SetCooperativeLevel"),
        .Compact = d1,
        .GetSpeakerConfig = d2,
        .SetSpeakerConfig = d2,
        .Initialize = d2,
    };

    dsbuffer_vtbl = .{
        .QueryInterface = method(@import("com.zig").noInterface),
        .AddRef = d1,
        .Release = method(dsbuffer_Release),
        .GetCaps = method(dsbuffer_GetCaps),
        .GetCurrentPosition = method(dsbuffer_GetCurrentPosition),
        .GetFormat = method(dsbuffer_GetFormat),
        .GetVolume = method(dsbuffer_GetVolume),
        .GetPan = method(dsbuffer_GetPan),
        .GetFrequency = method(dsbuffer_GetFrequency),
        .GetStatus = method(dsbuffer_GetStatus),
        .Initialize = d3,
        .Lock = method(dsbuffer_Lock),
        .Play = method(dsbuffer_Play),
        .SetCurrentPosition = method(dsbuffer_SetCurrentPosition),
        .SetFormat = method(dsbuffer_SetFormat),
        .SetVolume = method(dsbuffer_SetVolume),
        .SetPan = method(dsbuffer_SetPan),
        .SetFrequency = method(dsbuffer_SetFrequency),
        .Stop = method(dsbuffer_Stop),
        .Unlock = noop(5, "DSOUND: Unlock"),
        .Restore = d1,
    };

    global_dsound.lpVtbl = @truncate(@intFromPtr(&dsound_vtbl));
    primary_buffer.com_obj.lpVtbl = @truncate(@intFromPtr(&dsbuffer_vtbl));

    const builtin_module = "DSOUND.dll";
    try environment.addBuiltinExportComptime(builtin_module, ordinals.DSOUND.DirectSoundCreate, stub_DirectSoundCreate);
    try environment.addBuiltinExportComptime(builtin_module, "DirectSoundCreate", stub_DirectSoundCreate);
    try environment.addBuiltinExportComptime(builtin_module, "DirectSoundEnumerateA", stub_DirectSoundEnumerateA);
}

fn stub_DirectSoundCreate(pcGuidDevice: usize, ppDS: usize, pUnkOuter: usize) callconv(w32cc.WINAPI) i32 {
    _ = pcGuidDevice;
    _ = pUnkOuter;
    if (trace.enable_tracing) trace.print("DSOUND: DirectSoundCreate(ppDS={x})\n", .{ppDS});
    if (ppDS != 0) {
        @as(*align(1) u32, @ptrFromInt(ppDS)).* = @truncate(@intFromPtr(&global_dsound));
    }
    return 0;
}

fn stub_DirectSoundEnumerateA(lpDSEnumCallback: usize, lpContext: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: DirectSoundEnumerateA()\n", .{});
    if (lpDSEnumCallback != 0) {
        // Call the callback with NULL GUID (default device)
        _ = callGuest(lpDSEnumCallback, .{ 0, "Primary Sound Driver", "", lpContext });
    }
    return 0;
}

/// What a buffer of 16-bit samples at the output rate adds to one frame.
fn mixForTest(sample: i16, channels: u16, volume: i32) [2]i32 {
    var samples = [2]i16{ sample, sample };
    const buf: SoundBufferState = .{ .data = @ptrCast(&samples), .size = 4, .volume = volume, .channels = channels, .block_align = 2 * channels, .bytes_per_sec = @as(u32, output_rate * 2) * channels };
    var out = [1][2]i32{.{ 0, 0 }};
    mixBuffer(&buf, &out);
    return out[0];
}

test "out-of-range volume never amplifies" {
    // +10000 hundredths of a dB unclamped would gain 10^5.
    try std.testing.expectEqual([2]i32{ 10000, 10000 }, mixForTest(10000, 1, 10000));
    // -20000 clamps to -10000 (0.00001 gain): 10000 * 1e-5 truncates to 0.
    try std.testing.expectEqual([2]i32{ 0, 0 }, mixForTest(10000, 1, -20000));
}

test "scaled samples are rounded instead of truncated toward zero" {
    for ([_]u16{ 1, 2 }) |channels| {
        try std.testing.expectEqual([2]i32{ 2, 2 }, mixForTest(3, channels, -602));
        try std.testing.expectEqual([2]i32{ -2, -2 }, mixForTest(-3, channels, -602));
    }
}

test "play cursor: non-looping stops at the end, looping wraps, fractions accumulate" {
    const testing = std.testing;
    const base: i128 = 1_000_000_000;
    // One-shot 1000-byte buffer at 1000 B/s: 1.5 s in, the old `% size`
    // reported cursor 500 and still playing; the end must read 1000/stopped.
    var one_shot = SoundBufferState{ .playing = true, .play_start_ns = base, .size = 1000, .bytes_per_sec = 1000 };
    try testing.expectEqual(@as(u32, 1000), advancePlayCursor(&one_shot, base + 1_500_000_000));
    try testing.expectEqual(@as(u32, 1000), one_shot.play_cursor);
    try testing.expect(!one_shot.playing);
    // Same instant looping wraps to 500 and keeps playing.
    var looping_buf = SoundBufferState{ .playing = true, .looping = true, .play_start_ns = base, .size = 1000, .bytes_per_sec = 1000 };
    try testing.expectEqual(@as(u32, 500), advancePlayCursor(&looping_buf, base + 1_500_000_000));
    try testing.expect(looping_buf.playing);
    // Sub-byte rate: 80 B/s polled every 1 ms is 0.08 B/poll. Banking the
    // remainder makes 13 polls of 1 ms land the exact byte (1.04 B), where
    // discarding the fraction each poll froze the cursor at 0 forever.
    var slow = SoundBufferState{ .playing = true, .looping = true, .play_start_ns = base, .size = 1 << 20, .bytes_per_sec = 80 };
    var now = base;
    for (0..13) |_| {
        now += std.time.ns_per_ms;
        _ = advancePlayCursor(&slow, now);
    }
    try testing.expectEqual(@as(u32, 1), slow.play_cursor);
    try testing.expect(slow.play_remainder > 0);
}

test "play cursor: a poll gap past u32 bytes wraps looping and stops one-shot" {
    const testing = std.testing;
    const base: i128 = 1_000_000_000;
    // 30_000 s at 176400 B/s is 5_292_000_000 bytes, past u32 max. Narrowing
    // cursor+bytes before the modulo trapped (safe) / wrapped
    // (ReleaseFast); looping must reduce modulo size ((900 +
    // 5292000000) % 1000 = 900) and one-shot must saturate at size.
    const gap: i128 = 30_000 * std.time.ns_per_s;
    var looping_buf = SoundBufferState{ .playing = true, .looping = true, .play_start_ns = base, .size = 1000, .bytes_per_sec = 176400, .play_cursor = 900 };
    try testing.expectEqual(@as(u32, 900), advancePlayCursor(&looping_buf, base + gap));
    try testing.expect(looping_buf.playing);
    var one_shot = SoundBufferState{ .playing = true, .play_start_ns = base, .size = 1000, .bytes_per_sec = 176400, .play_cursor = 900 };
    try testing.expectEqual(@as(u32, 1000), advancePlayCursor(&one_shot, base + gap));
    try testing.expect(!one_shot.playing);
}

test "DirectSound vtables match the SDK's slot count and argument counts" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const expectArity = @import("com.zig").expectArity;
    try expectArity("31142331222", &dsound_vtbl);
    try expectArity("311234222238422222151", &dsbuffer_vtbl);
}

test "buffers handed out by Lock lie below 4 GiB" {
    const state = @import("kernel32/state.zig");
    var environment = env.Environment.init(std.heap.page_allocator);
    defer environment.deinit();
    const saved_env = state.global_env;
    state.global_env = &environment;
    defer state.global_env = saved_env;
    try register(&environment);

    const desc = w32.DSBUFFERDESC{ .dwSize = 20, .dwFlags = 0, .dwBufferBytes = 4096, .dwReserved = 0, .lpwfxFormat = 0 };
    var buffer: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&buffer), 0));
    defer _ = dsbuffer_Release(@ptrFromInt(buffer));
    const data = findBufferLocked(buffer).?.data;
    var locked: [4]u32 = @splat(0);
    try std.testing.expectEqual(@as(i32, 0), dsbuffer_Lock(buffer, 0, 4096, @intFromPtr(&locked[0]), @intFromPtr(&locked[1]), @intFromPtr(&locked[2]), @intFromPtr(&locked[3]), 0));
    try std.testing.expectEqual(@intFromPtr(data), locked[0]);
}

test "the primary buffer does not stand in for the first secondary buffer" {
    const state = @import("kernel32/state.zig");
    var environment = env.Environment.init(std.heap.page_allocator);
    defer environment.deinit();
    const saved_env = state.global_env;
    state.global_env = &environment;
    defer state.global_env = saved_env;
    try register(&environment);

    var desc = w32.DSBUFFERDESC{ .dwSize = 20, .dwFlags = 0, .dwBufferBytes = 4096, .dwReserved = 0, .lpwfxFormat = 0 };
    var secondary: u32 = 0;
    _ = dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&secondary), 0);
    defer _ = dsbuffer_Release(@ptrFromInt(secondary));
    desc.dwFlags = w32.DSBCAPS_PRIMARYBUFFER;
    desc.dwBufferBytes = 0;
    var primary: u32 = 0;
    _ = dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&primary), 0);
    defer primary_buffer.volume = 0;
    _ = dsbuffer_SetVolume(primary, -1000);
    _ = dsbuffer_Play(primary, 0, 0, 1);
    _ = dsbuffer_Release(@ptrFromInt(primary));

    var volume: i32 = 1;
    var status: u32 = 99;
    _ = dsbuffer_GetVolume(secondary, @intFromPtr(&volume));
    _ = dsbuffer_GetStatus(secondary, @intFromPtr(&status));
    try std.testing.expectEqual(@as(i32, 0), volume);
    try std.testing.expectEqual(@as(u32, 0), status);
    try std.testing.expectEqual(@as(u32, 4096), findBufferLocked(secondary).?.size);
}

test "a WAVEFORMATEX is read and written at any address" {
    // Its SDK packing is 2, so guests place it at odd multiples of 2.
    var bytes: [2 + @sizeOf(w32.WAVEFORMATEX)]u8 align(4) = @splat(0);
    const format: *align(2) w32.WAVEFORMATEX = @ptrCast(@alignCast(bytes[2..]));
    format.* = .{ .wFormatTag = 1, .nChannels = 2, .nSamplesPerSec = 44100, .wBitsPerSample = 16 };
    const saved_pool = buffer_pool;
    const saved_pool_count = buffer_pool_count;
    defer {
        buffer_pool = saved_pool;
        buffer_pool_count = saved_pool_count;
    }
    buffer_pool_count = 1;
    buffer_pool[0].allocated = true;
    const buffer = @intFromPtr(&buffer_pool[0].com_obj);
    const guest: [*]u8 = @ptrCast(@import("shared.zig").raw_alloc(bytes.len) orelse return error.OutOfMemory);
    defer @import("shared.zig").raw_free(guest);
    @memcpy(guest[0..bytes.len], &bytes);
    _ = dsbuffer_SetFormat(buffer, @intFromPtr(guest) + 2);
    format.* = .{};
    try std.testing.expectEqual(@as(i32, 0), dsbuffer_GetFormat(buffer, @intFromPtr(format), 18, 0));
    try std.testing.expectEqual(@as(u32, 44100), format.nSamplesPerSec);
    try std.testing.expectEqual(@as(u32, 44100 * 4), format.nAvgBytesPerSec);
}

test "CreateSoundBuffer fails instead of handing out a buffer in use" {
    var buffer: u32 = 1;
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80070057))), dsound_CreateSoundBuffer(0, 0, @intFromPtr(&buffer), 0));
    try std.testing.expectEqual(@as(u32, 0), buffer);
    const saved_pool = buffer_pool;
    const saved_pool_count = buffer_pool_count;
    defer {
        buffer_pool = saved_pool;
        buffer_pool_count = saved_pool_count;
    }
    buffer_pool_count = MAX_SOUND_BUFFERS;
    for (&buffer_pool) |*slot| slot.allocated = true;
    const desc = w32.DSBUFFERDESC{ .dwSize = 20, .dwFlags = 0, .dwBufferBytes = 4096, .dwReserved = 0, .lpwfxFormat = 0 };
    buffer = 1;
    try std.testing.expect(dsound_DuplicateSoundBuffer(0, 0, @intFromPtr(&buffer)) < 0);
    try std.testing.expectEqual(@as(u32, 0), buffer);
    buffer = 1;
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x8007000E))), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&buffer), 0));
    try std.testing.expectEqual(@as(u32, 0), buffer);
}

test "QueryInterface of a buffer clears the pointer and fails" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    try register(&environment);
    const com = @import("com.zig");
    try std.testing.expectEqual(method(com.noInterface), dsbuffer_vtbl.QueryInterface);
    var object: u32 = 0x1234;
    try std.testing.expect(com.noInterface(0, 0, @intFromPtr(&object)) < 0);
    try std.testing.expectEqual(@as(u32, 0), object);
}

test "a sound buffer has the size the guest asked for, or none" {
    var environment = env.Environment.init(std.testing.allocator);
    defer environment.deinit();
    const state = @import("kernel32/state.zig");
    const saved_env = state.global_env;
    state.global_env = &environment;
    defer state.global_env = saved_env;
    try register(&environment);
    var desc = w32.DSBUFFERDESC{ .dwBufferBytes = 1_000_000 };
    var buffer: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&buffer), 0));
    defer _ = dsbuffer_Release(@ptrFromInt(buffer));
    var samples: u32 = 0;
    var bytes: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), dsbuffer_Lock(buffer, 0, 1_000_000, @intFromPtr(&samples), @intFromPtr(&bytes), 0, 0, 0));
    try std.testing.expectEqual(@as(u32, 1_000_000), bytes);
    for ([_]u32{ 0, 3, 0x10000000 }) |size| {
        desc.dwBufferBytes = size;
        var none: u32 = 1;
        try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80070057))), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&none), 0));
        try std.testing.expectEqual(@as(u32, 0), none);
    }
}

test "Play resumes where the buffer stopped, and starts over from its end" {
    var buf: SoundBufferState = .{ .size = 8, .bytes_per_sec = 8, .block_align = 1 };
    const s = std.time.ns_per_s;
    startPlaying(&buf, false, 0);
    // A Play in between changes nothing.
    startPlaying(&buf, false, s / 2);
    try std.testing.expectEqual(@as(u32, 4), buf.play_cursor);
    // It ran to its end, whether or not the guest asked for the status.
    startPlaying(&buf, false, 5 * s);
    try std.testing.expectEqual(@as(u32, 0), buf.play_cursor);
    try std.testing.expect(buf.playing);
    // Stopped in the middle, it resumes there.
    _ = advancePlayCursor(&buf, 5 * s + s / 4);
    buf.playing = false;
    startPlaying(&buf, true, 9 * s);
    try std.testing.expectEqual(@as(u32, 2), buf.play_cursor);
}

/// The buffers and the mixer as if its thread ran, for one test.
const TestMixer = struct {
    pool: @TypeOf(buffer_pool),
    pool_count: u32,

    fn init(comptime buffers: usize) TestMixer {
        const saved: TestMixer = .{ .pool = buffer_pool, .pool_count = buffer_pool_count };
        buffer_pool_count = buffers;
        for (buffer_pool[0..buffers]) |*buf| buf.* = .{ .allocated = true };
        mixing = true;
        mixed_until = 0;
        mixed_len = 0;
        sent = 0;
        return saved;
    }

    fn deinit(self: *const TestMixer) void {
        buffer_pool = self.pool;
        buffer_pool_count = self.pool_count;
        mixing = false;
        sent = 0;
    }

    /// Time shortly after `frame` output frames.
    fn at(frame: i128) i128 {
        return @divFloor(frame * std.time.ns_per_s, output_rate) + 100;
    }
};

test "the mixer loops, adds overlapping buffers and saturates" {
    const saved: TestMixer = .init(2);
    defer saved.deinit();
    var ramp: [100]i16 = undefined;
    for (&ramp, 0..) |*sample, i| sample.* = @intCast(i);
    var loud: [2][2]i16 = @splat(.{ 32767, -32768 });
    const mono: *SoundBufferState = &buffer_pool[0];
    const stereo: *SoundBufferState = &buffer_pool[1];
    mono.* = .{ .allocated = true, .data = @ptrCast(&ramp), .size = 200, .channels = 1, .block_align = 2, .bytes_per_sec = output_rate * 2 };
    stereo.* = .{ .allocated = true, .data = @ptrCast(&loud), .size = 8 };
    startPlaying(mono, true, 0);
    var out: Output = undefined;
    try std.testing.expectEqual(@as(usize, 150), takeMixed(&out, TestMixer.at(150)));
    try std.testing.expectEqual([6][2]i16{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 }, .{ 99, 99 }, .{ 0, 0 }, .{ 49, 49 } }, .{ out[0], out[1], out[2], out[99], out[100], out[149] });
    try std.testing.expectEqual(@as(u32, 100), mono.play_cursor);
    // A second buffer that starts later, for two frames.
    startPlaying(stereo, false, mixed_until);
    try std.testing.expectEqual(@as(usize, 60), takeMixed(&out, TestMixer.at(210)));
    try std.testing.expectEqual([4][2]i16{ .{ 32767, -32718 }, .{ 32767, -32717 }, .{ 52, 52 }, .{ 9, 9 } }, .{ out[0], out[1], out[2], out[59] });
    try std.testing.expect(!stereo.playing and mixing);
}

test "a new position, volume, pan or frequency is heard from its time on" {
    const saved: TestMixer = .init(1);
    defer saved.deinit();
    var ramp: [1000]i16 = undefined;
    for (&ramp, 0..) |*sample, i| sample.* = @intCast(i * 10);
    const buf: *SoundBufferState = &buffer_pool[0];
    buf.* = .{ .allocated = true, .data = @ptrCast(&ramp), .size = 2000, .channels = 1, .block_align = 2, .sample_rate = output_rate, .bytes_per_sec = output_rate * 2 };
    const this = @intFromPtr(&buf.com_obj);
    // Far in the future, so that the methods' own clock adds nothing.
    const start = runtime.monoNanoTimestamp() + std.time.ns_per_hour;
    mixed_until = start;
    startPlaying(buf, false, start);
    mixUntil(start + TestMixer.at(10));
    try std.testing.expectEqual(@as(i32, 0), dsbuffer_SetCurrentPosition(this, 1001));
    mixUntil(start + TestMixer.at(20));
    _ = dsbuffer_SetVolume(this, -602);
    mixUntil(start + TestMixer.at(30));
    _ = dsbuffer_SetVolume(this, 0);
    _ = dsbuffer_SetPan(this, -10000);
    mixUntil(start + TestMixer.at(40));
    _ = dsbuffer_SetPan(this, 0);
    try std.testing.expectEqual(@as(i32, 0), dsbuffer_SetFrequency(this, output_rate / 2));
    mixUntil(start + TestMixer.at(50));
    var frequency: u32 = 0;
    _ = dsbuffer_GetFrequency(this, @intFromPtr(&frequency));
    try std.testing.expectEqual(@as(u32, output_rate / 2), frequency);
    _ = dsbuffer_SetFrequency(this, 0);
    var out: Output = undefined;
    try std.testing.expectEqual(@as(usize, 60), takeMixed(&out, start + TestMixer.at(60)));
    const wanted = [_]struct { usize, i32, i32 }{ .{ 9, 90, 90 }, .{ 10, 5000, 5000 }, .{ 19, 5090, 5090 }, .{ 20, 2550, 2550 }, .{ 30, 5200, 0 }, .{ 40, 5300, 5300 }, .{ 41, 5305, 5305 }, .{ 50, 5350, 5350 }, .{ 51, 5360, 5360 } };
    for (wanted) |want| {
        // The clock counts whole nanoseconds, so a sample can be a little off.
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want[1])), @as(f32, @floatFromInt(out[want[0]][0])), 2);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(want[2])), @as(f32, @floatFromInt(out[want[0]][1])), 2);
    }
    var position: u32 = 0;
    _ = dsbuffer_GetCurrentPosition(this, @intFromPtr(&position), 0);
    try std.testing.expectApproxEqAbs(@as(f32, 2 * 545), @as(f32, @floatFromInt(position)), 2);
}

test "the mixer converts the formats of a buffer" {
    const wanted = [2][2]i32{ .{ 0x1200, -0x1200 }, .{ 0x7F00, -0x8000 } };
    const Case = struct { u16, []const u8 };
    for ([_]Case{
        .{ 8, &.{ 0x92, 0x6E, 0xFF, 0x00 } },
        .{ 16, &.{ 0x00, 0x12, 0x00, 0xEE, 0x00, 0x7F, 0x00, 0x80 } },
        .{ 24, &.{ 9, 0x00, 0x12, 9, 0x00, 0xEE, 9, 0x00, 0x7F, 9, 0x00, 0x80 } },
        .{ 32, &.{ 9, 9, 0x00, 0x12, 9, 9, 0x00, 0xEE, 9, 9, 0x00, 0x7F, 9, 9, 0x00, 0x80 } },
    }) |case| {
        const frame_size = case[0] / 4;
        // At half the output rate, every other frame is one of the buffer.
        const buf: SoundBufferState = .{ .data = @constCast(case[1].ptr), .size = @intCast(case[1].len), .bits_per_sample = case[0], .block_align = frame_size, .bytes_per_sec = output_rate / 2 * @as(u32, frame_size) };
        var out: [4][2]i32 = @splat(.{ 0, 0 });
        mixBuffer(&buf, &out);
        try std.testing.expectEqual(wanted, [2][2]i32{ out[0], out[2] });
        try std.testing.expectEqual(@divFloor(wanted[0][0] + wanted[1][0], 2), out[1][0]);
    }
}

test "the last sound is sent in whole blocks, and a stalled client bounds the queue" {
    const saved: TestMixer = .init(1);
    defer saved.deinit();
    var samples: [4]i16 = @splat(5);
    const buf: *SoundBufferState = &buffer_pool[0];
    buf.* = .{ .allocated = true, .data = @ptrCast(&samples), .size = 8 };
    startPlaying(buf, false, 0);
    var out: Output = undefined;
    try std.testing.expectEqual(@as(usize, output_block), takeMixed(&out, TestMixer.at(100)));
    try std.testing.expectEqual([4][2]i16{ .{ 5, 5 }, .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } }, .{ out[1], out[2], out[100], out[output_block - 1] });
    try std.testing.expect(!mixing);

    mixing = true;
    startPlaying(buf, true, mixed_until);
    const len = takeMixed(&out, 1000 * std.time.ns_per_s);
    try std.testing.expectEqual(mixed.len, len);
    try std.testing.expect(mixing and buf.play_cursor < 8);
}

test "a duplicate shares the samples and plays by itself" {
    const state = @import("kernel32/state.zig");
    var environment = env.Environment.init(std.heap.page_allocator);
    defer environment.deinit();
    const saved_env = state.global_env;
    state.global_env = &environment;
    defer state.global_env = saved_env;
    try register(&environment);
    const desc = w32.DSBUFFERDESC{ .dwBufferBytes = 4096 };
    var first: u32 = 0;
    var second: u32 = 0;
    try std.testing.expectEqual(@as(i32, 0), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&first), 0));
    _ = dsbuffer_SetPan(first, -300);
    _ = dsbuffer_Play(first, 0, 0, 1);
    try std.testing.expectEqual(@as(i32, 0), dsound_DuplicateSoundBuffer(0, first, @intFromPtr(&second)));
    try std.testing.expect(second != first);
    const data = findBufferLocked(first).?.data;
    try std.testing.expectEqual(data, findBufferLocked(second).?.data);
    try std.testing.expect(!findBufferLocked(second).?.playing);
    _ = dsbuffer_Release(@ptrFromInt(first));
    data[4095] = 1; // still the second buffer's
    // The slot of a released buffer is as new.
    try std.testing.expectEqual(@as(i32, 0), dsound_CreateSoundBuffer(0, @intFromPtr(&desc), @intFromPtr(&first), 0));
    try std.testing.expectEqual(@as(i32, 0), findBufferLocked(first).?.pan);
    _ = dsbuffer_Release(@ptrFromInt(second));
    _ = dsbuffer_Release(@ptrFromInt(first));
    try std.testing.expect(dsound_DuplicateSoundBuffer(0, @intFromPtr(&primary_buffer.com_obj), @intFromPtr(&second)) < 0);
}
