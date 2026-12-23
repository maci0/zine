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
    com_obj: IDirectSoundBuffer = undefined,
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

/// Value copy of a buffer's fields. SoundBufferState holds a guest-
/// visible `data` pointer handed out by Lock; the copy is for the
/// scalar fields (format/volume/cursors) that COM methods read/write.
fn snapshotBuffer(this: usize) ?SoundBufferState {
    dsound_mutex.lock();
    defer dsound_mutex.unlock();
    const buf = findBufferLocked(this) orelse return null;
    return buf.*;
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

        // Secondary buffer: reuse a slot a released buffer freed, else take
        // the next one. Reusing keeps create/release cycles from exhausting
        // the pool. Claim the slot under `dsound_mutex` (two guest threads
        // racing here previously double-claimed one slot), allocate outside
        // it, then publish under it.
        dsound_mutex.lock();
        const free_slot = blk: {
            for (0..buffer_pool_count) |i| {
                if (!buffer_pool[i].allocated) break :blk i;
            }
            if (buffer_pool_count >= MAX_SOUND_BUFFERS) break :blk null;
            break :blk @as(usize, buffer_pool_count);
        };
        if (free_slot) |idx| {
            const is_fresh_slot = idx == buffer_pool_count;
            buffer_pool[idx].allocated = true;
            if (is_fresh_slot) buffer_pool_count += 1;
        }
        dsound_mutex.unlock();
        if (free_slot) |idx| {
            // Set buffer size
            const buf_size = desc.dwBufferBytes;
            var data_ptr: ?[*]u8 = null;
            if (@import("kernel32/state.zig").global_env != null) {
                const data = @import("com.zig").allocLockable(buf_size) orelse {
                    dsound_mutex.lock();
                    buffer_pool[idx].allocated = false;
                    dsound_mutex.unlock();
                    if (ppDSBuffer != 0) @as(*align(1) u32, @ptrFromInt(ppDSBuffer)).* = 0;
                    log.err("DSOUND: CreateSoundBuffer: cannot allocate {d} bytes for a secondary buffer", .{buf_size});
                    return @bitCast(@as(u32, 0x8007000E)); // E_OUTOFMEMORY
                };
                @memset(data, 0);
                data_ptr = data.ptr;
            }
            dsound_mutex.lock();
            var buf = &buffer_pool[idx];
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
            if (trace.enable_tracing) trace.print("DSOUND:   -> secondary buffer #{d}, size={d}\n", .{ idx, buf_size });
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

/// Implementation status: Stub (fails, so that the guest creates a buffer of its own)
fn dsound_DuplicateSoundBuffer(_: usize, _: usize, ppDuplicate: usize) callconv(w32cc.WINAPI) i32 {
    if (ppDuplicate != 0) @as(*align(1) u32, @ptrFromInt(ppDuplicate)).* = 0;
    return @bitCast(@as(u32, 0x8007000E)); // DSERR_OUTOFMEMORY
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

/// Legacy wrapper for primary buffer format parsing.
var format_sent: bool = false;

/// Serializes `buffer_pool`/`buffer_pool_count`, `scratch_buf`, and
/// `format_sent`: guest threads create/release/play buffers concurrently
/// while another guest thread pushes audio. Without it the pool count
/// check-then-increment double-claims a slot and two Unlocks interleave
/// in the shared scratch buffer. Held only for field reads/writes (and
/// the scratch copy+transform); never across `pushAudio`, allocation, or
/// guest callbacks, so it cannot invert order with any other lock.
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
        dsound_mutex.lock();
        if (findBufferLocked(this)) |buf| parseWaveFormatInto(buf, @intCast(pcfxFormat));
        format_sent = false;
        dsound_mutex.unlock();
    }
    return 0;
}

fn dsbuffer_GetFormat(this: usize, pwfxFormat: usize, dwSizeAllocated: u32, pdwSizeWritten: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSoundBuffer::GetFormat\n", .{});
    const wfx_size: u32 = 18;
    if (pdwSizeWritten != 0) @as(*align(1) u32, @ptrFromInt(pdwSizeWritten)).* = wfx_size;

    if (pwfxFormat != 0 and dwSizeAllocated >= wfx_size) {
        const buf = snapshotBuffer(this) orelse return 0;
        const fmt = @as(*align(1) w32.WAVEFORMATEX, @ptrFromInt(pwfxFormat));
        fmt.wFormatTag = 1;
        fmt.nChannels = buf.channels;
        fmt.nSamplesPerSec = buf.sample_rate;
        fmt.nAvgBytesPerSec = buf.bytes_per_sec;
        fmt.nBlockAlign = buf.block_align;
        fmt.wBitsPerSample = buf.bits_per_sample;
        fmt.cbSize = 0;
    }
    return 0;
}

fn dsbuffer_GetCaps(this: usize, pDSBCaps: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: IDirectSoundBuffer::GetCaps\n", .{});
    if (pDSBCaps != 0) {
        const buf = snapshotBuffer(this) orelse return 0;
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
    // Snapshot scalars under the mutex; `data`/`size` are publish-once at
    // create (before the COM pointer is handed out), so the snapshot's
    // copy stays valid for the pointer arithmetic below.
    var buf_copy = snapshotBuffer(this) orelse return 0;
    const buf = &buf_copy;
    if (trace.enable_tracing) trace.print("DSOUND: Lock(off={d}, bytes={d}, size={d})\n", .{ dwOffset, dwBytes, buf.size });

    var offset = dwOffset;
    var bytes = dwBytes;
    // Only the primary has no samples; writing to it takes DSSCL_WRITEPRIMARY.
    if (buf.size == 0) return @bitCast(@as(u32, 0x88780046)); // DSERR_PRIOLEVEL

    if (dwFlags & w32.DSBLOCK_FROMWRITECURSOR != 0) {
        // Advance the live buffer (not this snapshot) so the write cursor
        // is current and the advance is banked, then mirror the result
        // into the snapshot the pointer math below reads.
        dsound_mutex.lock();
        if (findBufferLocked(this)) |live| {
            const play = advancePlayCursor(live, runtime.monoNanoTimestamp());
            offset = writeCursorForPlay(play, live);
            buf_copy.play_cursor = live.play_cursor;
            buf_copy.playing = live.playing;
        } else {
            offset = writeCursorForPlay(buf.play_cursor, buf);
        }
        dsound_mutex.unlock();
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

/// Scratch buffer for applying volume/pan without modifying the original buffer data.
var scratch_buf: [65536]u8 align(2) = undefined;

/// Linear volume/pan gains for one buffer, clamped once from the guest
/// hundredths-of-dB state. `applyVolumeAndPan` used to rebuild these with
/// `pow` on every call; `pushAudioWithEffects` calls it once per 64 KiB
/// chunk of one unlock, so the gains are now computed once and passed in.
/// Each gain keeps its original expression verbatim (same operands, same
/// float-cast order), so every scaled sample is bit-identical.
const volumePanGains = struct {
    vol_linear: f32,
    left_mul: f32,
    right_mul: f32,

    fn fromState(volume_in: i32, pan_in: i32) volumePanGains {
        // Clamp at the use site as well as in SetVolume/SetPan: state
        // written through any other path must not turn 10^(vol/2000) into
        // amplification (vol=+10000 would multiply samples by 100000 and
        // square-wave them).
        const volume = std.math.clamp(volume_in, w32.DSBVOLUME_MIN, w32.DSBVOLUME_MAX);
        const pan = std.math.clamp(pan_in, -10000, 10000);
        if (volume == 0 and pan == 0) return .{ .vol_linear = 1.0, .left_mul = 1.0, .right_mul = 1.0 };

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
        return .{ .vol_linear = v, .left_mul = left_mul, .right_mul = right_mul };
    }
};

/// Apply per-buffer volume and pan to 16-bit PCM data into a scratch buffer.
/// Volume: hundredths of dB (-10000..0), Pan: hundredths of dB (-10000..10000)
fn applyVolumeAndPan(dst: []u8, src: []const u8, volume_in: i32, pan_in: i32, channels: u16, bits: u16) void {
    @memcpy(dst[0..src.len], src);
    const gains = volumePanGains.fromState(volume_in, pan_in);
    applyVolumePanGains(dst[0..src.len], gains, channels, bits);
}

/// `applyVolumeAndPan` with precomputed gains: the per-sample loop over
/// already-copied `dst`. Callers processing several chunks of one buffer
/// pass gains computed once so the `pow` cost is paid once per unlock.
fn applyVolumePanGains(dst: []u8, gains: volumePanGains, channels: u16, bits: u16) void {
    // Round to nearest before the truncating cast: sample 3 at half gain
    // is 1.5 and must become 2 (not 1), and -3 must become -2 (not -1);
    // bare truncation drops every fractional sample toward zero, audibly
    // biasing quiet passages down by up to a full LSB.
    if (bits == 16 and channels == 2) {
        const aligned: []align(2) u8 = @alignCast(dst);
        const samples = std.mem.bytesAsSlice(i16, aligned);
        var i: usize = 0;
        while (i + 1 < samples.len) : (i += 2) {
            samples[i] = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(samples[i])) * gains.left_mul), -32768.0, 32767.0));
            samples[i + 1] = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(samples[i + 1])) * gains.right_mul), -32768.0, 32767.0));
        }
    } else if (bits == 16 and channels == 1) {
        const aligned: []align(2) u8 = @alignCast(dst);
        const samples = std.mem.bytesAsSlice(i16, aligned);
        for (samples) |*s| {
            s.* = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(s.*)) * gains.vol_linear), -32768.0, 32767.0));
        }
    }
}

fn pushAudioWithEffects(snap: SoundBufferState, raw: []const u8) void {
    if (raw.len == 0) return;
    if (snap.volume == 0 and snap.pan == 0) {
        renderer.pushAudio(raw);
        return;
    }
    // Gains are fixed for this buffer during one unlock: compute them once
    // instead of one `pow` per 64 KiB chunk. Volume/pan cannot change
    // mid-unlock on this thread (SetVolume/SetPan are guest calls that
    // cannot interleave a single Unlock), so every chunk sees the gains
    // the old per-chunk computation produced, bit for bit.
    const gains = volumePanGains.fromState(snap.volume, snap.pan);
    // Process in chunks that fit the scratch buffer. The shared
    // `scratch_buf` copy + transform + `pushAudio` run under
    // `dsound_mutex`; holding the lock across pushAudio (only in the
    // effects path) serializes the whole push. Overlapping would need a
    // thread-local chunk copy. The no-effects fast path above takes no
    // lock at all.
    var offset: usize = 0;
    while (offset < raw.len) {
        const chunk = @min(raw.len - offset, scratch_buf.len);
        dsound_mutex.lock();
        @memcpy(scratch_buf[0..chunk], raw[offset..][0..chunk]);
        applyVolumePanGains(scratch_buf[0..chunk], gains, snap.channels, snap.bits_per_sample);
        renderer.pushAudio(scratch_buf[0..chunk]);
        dsound_mutex.unlock();
        offset += chunk;
    }
}

/// Tells the backend the buffer's format, once per SetFormat.
fn sendFormatOnce(buf: SoundBufferState) void {
    if (buf.size == 0) return; // the primary: the secondary buffers carry the samples
    dsound_mutex.lock();
    const need_fmt = !format_sent;
    if (need_fmt) format_sent = true;
    dsound_mutex.unlock();
    if (need_fmt) renderer.setAudioFormat(buf.sample_rate, buf.channels, buf.bits_per_sample);
}

fn dsbuffer_Unlock(this: usize, pvAudioPtr1: usize, dwAudioBytes1: u32, pvAudioPtr2: usize, dwAudioBytes2: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: Unlock(bytes1={d}, bytes2={d})\n", .{ dwAudioBytes1, dwAudioBytes2 });

    dsound_mutex.lock();
    const live = findBufferLocked(this) orelse {
        dsound_mutex.unlock();
        return 0;
    };
    if (live.playing) _ = advancePlayCursor(live, runtime.monoNanoTimestamp());
    const buf = live.*;
    dsound_mutex.unlock();
    // Play sends what a stopped buffer has.
    if (!buf.playing) return 0;
    sendFormatOnce(buf);

    if (dwAudioBytes1 > 0 and pvAudioPtr1 != 0) {
        const data = @as([*]const u8, @ptrFromInt(pvAudioPtr1))[0..dwAudioBytes1];
        pushAudioWithEffects(buf, data);
    }
    if (dwAudioBytes2 > 0 and pvAudioPtr2 != 0) {
        const data = @as([*]const u8, @ptrFromInt(pvAudioPtr2))[0..dwAudioBytes2];
        pushAudioWithEffects(buf, data);
    }
    return 0;
}

/// Starts a buffer, or changes the looping of one that plays. Returns the
/// samples to send now: those of a stopped buffer from its position on. The ones
/// a playing buffer gets later go out as Unlock hands them over.
/// Caller holds `dsound_mutex`.
fn startPlaying(buf: *SoundBufferState, looping: bool, now: i128) []const u8 {
    // Banks the position, and finds out whether the buffer ran to its end.
    if (buf.playing) _ = advancePlayCursor(buf, now);
    const was_playing = buf.playing;
    // A Play resumes where Stop left the buffer, but from the end it starts over.
    if (!was_playing and buf.play_cursor >= buf.size) {
        buf.play_cursor = 0;
        buf.play_remainder = 0;
    }
    buf.playing = true;
    buf.looping = looping;
    buf.play_start_ns = now;
    // Only the primary has no samples.
    return if (was_playing or buf.size == 0) &.{} else buf.data[buf.play_cursor..buf.size];
}

fn dsbuffer_Play(this: usize, dwReserved1: u32, dwPriority: u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwReserved1;
    _ = dwPriority;
    if (trace.enable_tracing) trace.print("DSOUND: Play\n", .{});
    const looping = (dwFlags & 1) != 0; // DSBPLAY_LOOPING
    dsound_mutex.lock();
    const buf = findBufferLocked(this) orelse {
        dsound_mutex.unlock();
        return 0;
    };
    const samples = startPlaying(buf, looping, runtime.monoNanoTimestamp());
    const snapshot = buf.*;
    dsound_mutex.unlock();
    sendFormatOnce(snapshot);
    pushAudioWithEffects(snapshot, samples);
    return 0;
}

fn dsbuffer_Stop(this: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("DSOUND: Stop\n", .{});
    dsound_mutex.lock();
    if (findBufferLocked(this)) |buf| {
        // Bank the position so a later Play resumes where playback stopped
        // instead of restarting from the position at the last poll, and so
        // a non-looping buffer that ran out stays stopped at the end.
        _ = advancePlayCursor(buf, runtime.monoNanoTimestamp());
        buf.playing = false;
    }
    dsound_mutex.unlock();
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
    // One lock, one advance: advancing a snapshot and persisting only its
    // cursor (the old form) re-anchored nothing, so the next poll recomputed
    // the same elapsed from the original start and dropped every fraction.
    dsound_mutex.lock();
    const live = findBufferLocked(this) orelse {
        dsound_mutex.unlock();
        return 0;
    };
    const play = advancePlayCursor(live, runtime.monoNanoTimestamp());
    const write = writeCursorForPlay(play, live);
    dsound_mutex.unlock();
    if (pdwCurrentPlayCursor != 0) @as(*align(1) u32, @ptrFromInt(pdwCurrentPlayCursor)).* = play;
    if (pdwCurrentWriteCursor != 0) @as(*align(1) u32, @ptrFromInt(pdwCurrentWriteCursor)).* = write;
    return 0;
}

fn dsbuffer_GetStatus(this: usize, pdwStatus: usize) callconv(w32cc.WINAPI) i32 {
    if (pdwStatus != 0) {
        dsound_mutex.lock();
        const live = findBufferLocked(this) orelse {
            dsound_mutex.unlock();
            return 0;
        };
        // Bank first: a non-looping buffer whose time ran out reads stopped
        // (and without the LOOPING bit it never carried), not playing.
        _ = advancePlayCursor(live, runtime.monoNanoTimestamp());
        const status: u32 = blk: {
            if (!live.playing) break :blk 0;
            break :blk w32.DSBSTATUS_PLAYING | (if (live.looping) @as(u32, w32.DSBSTATUS_LOOPING) else 0);
        };
        dsound_mutex.unlock();
        @as(*align(1) u32, @ptrFromInt(pdwStatus)).* = status;
    }
    return 0;
}

fn dsbuffer_SetCurrentPosition(this: usize, dwNewPosition: u32) callconv(w32cc.WINAPI) i32 {
    dsound_mutex.lock();
    if (findBufferLocked(this)) |buf| {
        buf.play_cursor = if (buf.size > 0) dwNewPosition % buf.size else 0;
        // Re-anchor: a stale start from the old position would jump the
        // cursor by the elapsed time since the previous Play on the next
        // poll; the fraction belongs to the old position too.
        buf.play_remainder = 0;
        buf.play_start_ns = runtime.monoNanoTimestamp();
    }
    dsound_mutex.unlock();
    return 0;
}

fn dsbuffer_SetVolume(this: usize, lVolume: i32) callconv(w32cc.WINAPI) i32 {
    const vol = std.math.clamp(lVolume, w32.DSBVOLUME_MIN, w32.DSBVOLUME_MAX);
    dsound_mutex.lock();
    if (findBufferLocked(this)) |buf| buf.volume = vol;
    dsound_mutex.unlock();
    setDsoundVolume(vol);
    if (trace.enable_tracing) trace.print("DSOUND: SetVolume({d})\n", .{vol});
    return 0;
}

fn dsbuffer_SetPan(this: usize, lPan: i32) callconv(w32cc.WINAPI) i32 {
    const pan = std.math.clamp(lPan, -10000, 10000);
    dsound_mutex.lock();
    if (findBufferLocked(this)) |buf| buf.pan = pan;
    dsound_mutex.unlock();
    if (trace.enable_tracing) trace.print("DSOUND: SetPan({d})\n", .{pan});
    return 0;
}

fn dsbuffer_GetPan(this: usize, plPan: usize) callconv(w32cc.WINAPI) i32 {
    if (plPan != 0) {
        const buf = snapshotBuffer(this) orelse return 0;
        @as(*align(1) i32, @ptrFromInt(plPan)).* = buf.pan;
    }
    return 0;
}

fn dsbuffer_GetVolume(this: usize, plVolume: usize) callconv(w32cc.WINAPI) i32 {
    if (plVolume != 0) {
        const buf = snapshotBuffer(this) orelse return 0;
        @as(*align(1) i32, @ptrFromInt(plVolume)).* = buf.volume;
    }
    return 0;
}

/// IDirectSoundBuffer::Release — returns the buffer's audio storage and frees
/// its pool slot. Each secondary buffer holds up to 256 KB; without this the
/// pool fills up and every later CreateSoundBuffer fails.
/// Implementation status: Stub
fn dsbuffer_Release(this: *anyopaque) callconv(w32cc.WINAPI) u32 {
    // Detach the storage under the mutex, free outside it (allocator may
    // contend), so a concurrent Lock snapshot cannot observe a freed
    // `data` pointer paired with a live `size`.
    dsound_mutex.lock();
    const live = findBufferLocked(@intFromPtr(this)) orelse {
        dsound_mutex.unlock();
        return 0;
    };
    if (live == &primary_buffer) {
        live.playing = false;
        dsound_mutex.unlock();
        return 0;
    }
    const data_ptr = live.data;
    const had_data = live.has_data;
    live.has_data = false;
    live.allocated = false;
    live.playing = false;
    live.size = 0;
    live.com_obj.lpVtbl = 0;
    dsound_mutex.unlock();
    if (had_data) @import("shared.zig").raw_free(data_ptr);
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
        .GetFrequency = d2,
        .GetStatus = method(dsbuffer_GetStatus),
        .Initialize = d3,
        .Lock = method(dsbuffer_Lock),
        .Play = method(dsbuffer_Play),
        .SetCurrentPosition = method(dsbuffer_SetCurrentPosition),
        .SetFormat = method(dsbuffer_SetFormat),
        .SetVolume = method(dsbuffer_SetVolume),
        .SetPan = method(dsbuffer_SetPan),
        .SetFrequency = d2,
        .Stop = method(dsbuffer_Stop),
        .Unlock = method(dsbuffer_Unlock),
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

test "applyVolumeAndPan: out-of-range volume never amplifies" {
    const testing = std.testing;
    var dst: [4]u8 align(2) = undefined;
    // Sample 10000 (LE i16) stereo mono-duplicated; +10000 hundredths-dB
    // unclamped would gain 10^5 and saturate 15-bit samples to full scale.
    const src = [_]u8{ 0x10, 0x27, 0x10, 0x27 };
    applyVolumeAndPan(&dst, &src, 10000, 0, 1, 16);
    const samples: []align(2) i16 = std.mem.bytesAsSlice(i16, @as([*]align(2) u8, @ptrCast(&dst[0]))[0..dst.len]);
    try testing.expectEqual(@as(i16, 10000), samples[0]);
    // -20000 clamps to -10000 (0.00001 gain): 10000 * 1e-5 truncates to 0.
    applyVolumeAndPan(&dst, &src, -20000, 0, 1, 16);
    try testing.expectEqual(@as(i16, 0), samples[0]);
}

test "applyVolumeAndPan rounds scaled samples instead of truncating toward zero" {
    const testing = std.testing;
    var dst: [4]u8 align(2) = undefined;
    const src = [_]u8{ 3, 0, 0xFD, 0xFF };
    applyVolumeAndPan(&dst, &src, -602, 0, 1, 16);
    const samples: []align(2) i16 = std.mem.bytesAsSlice(i16, @as([*]align(2) u8, @ptrCast(&dst[0]))[0..dst.len]);
    try testing.expectEqual(@as(i16, 2), samples[0]);
    try testing.expectEqual(@as(i16, -2), samples[1]);
    var dst2: [4]u8 align(2) = undefined;
    applyVolumeAndPan(&dst2, &src, -602, 0, 2, 16);
    const samples2: []align(2) i16 = std.mem.bytesAsSlice(i16, @as([*]align(2) u8, @ptrCast(&dst2[0]))[0..dst2.len]);
    try testing.expectEqual(@as(i16, 2), samples2[0]);
    try testing.expectEqual(@as(i16, -2), samples2[1]);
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
    const data = snapshotBuffer(buffer).?.data;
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
    _ = dsbuffer_SetVolume(primary, -1000);
    _ = dsbuffer_Play(primary, 0, 0, 1);
    _ = dsbuffer_Release(@ptrFromInt(primary));

    var volume: i32 = 1;
    var status: u32 = 99;
    _ = dsbuffer_GetVolume(secondary, @intFromPtr(&volume));
    _ = dsbuffer_GetStatus(secondary, @intFromPtr(&status));
    try std.testing.expectEqual(@as(i32, 0), volume);
    try std.testing.expectEqual(@as(u32, 0), status);
    try std.testing.expectEqual(@as(u32, 4096), snapshotBuffer(secondary).?.size);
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

test "Play sends the samples of a stopped buffer, however often it is played" {
    var samples = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    var buf: SoundBufferState = .{ .data = &samples, .size = 8, .bytes_per_sec = 8, .block_align = 1 };
    const s = std.time.ns_per_s;
    try std.testing.expectEqualSlices(u8, &samples, startPlaying(&buf, false, 0));
    // A Play in between changes nothing.
    try std.testing.expectEqualSlices(u8, &.{}, startPlaying(&buf, false, s / 2));
    // It ran to its end, whether or not the guest asked for the status.
    try std.testing.expectEqualSlices(u8, &samples, startPlaying(&buf, false, 5 * s));
    try std.testing.expectEqual(@as(u32, 0), buf.play_cursor);
    try std.testing.expect(buf.playing);
    // Stopped in the middle, it resumes there.
    _ = advancePlayCursor(&buf, 5 * s + s / 4);
    buf.playing = false;
    try std.testing.expectEqualSlices(u8, samples[2..], startPlaying(&buf, true, 9 * s));
    var primary: SoundBufferState = .{};
    try std.testing.expectEqualSlices(u8, &.{}, startPlaying(&primary, true, 0));
}
