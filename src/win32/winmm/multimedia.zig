const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const renderer = if (builtin.target.os.tag != .windows) @import("../../gui/renderer.zig") else struct {
    pub fn setVolume(_: anytype) void {}
    pub fn setAudioFormat(_: u32, _: u16, _: u16) void {}
    pub fn pushAudio(_: []const u8) void {}
};
const dsound_stubs = @import("../dsound.zig");
const platform = @import("../../platform.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const callGuest = @import("../com.zig").callGuest;

/// waveOut volume: low word = left (0-0xFFFF), high word = right (0-0xFFFF).
/// Owned here rather than in the winmm.zig registration barrel so the volume
/// stubs below do not have to import their own registrar.
/// Bitmap-array atomic: guest threads (waveOutSetVolume) and the UI
/// thread (winmm.zig handleVolumeFromUI) write it concurrently.
pub var waveout_volume: u32 = 0xFFFFFFFF; // max volume

pub fn waveoutVolume() u32 {
    return @atomicLoad(u32, &waveout_volume, .acquire);
}

pub fn setWaveoutVolume(v: u32) void {
    @atomicStore(u32, &waveout_volume, v, .release);
}

/// Implementation status: Partially implemented
pub fn timeGetTime() callconv(w32cc.WINAPI) u32 {
    // Called in tight timing loops; yield to avoid 100% CPU usage.
    platform.yield();

    // Milliseconds since system start: monotonic so guest frame/animation
    // deltas survive wall-clock steps.
    return @intCast(runtime.monoMilliTimestamp() & 0xFFFFFFFF);
}

/// Implementation status: Partially implemented
pub fn waveOutSetVolume(_: u32, dwVolume: u32) callconv(w32cc.WINAPI) u32 {
    setWaveoutVolume(dwVolume);

    // Average left and right channels, convert 0-0xFFFF to 0.0-1.0.
    // Sum in u32 (max 131070, no wrap) and average in f64: (0x8000+0)/2 in
    // f32 was exact, but the division by 131070 in f32 rounds half-LSB
    // channel pairs (e.g. 0x0001_8000) down a step; f64 keeps the mean exact
    // to well under one 16-bit LSB before the dB/trace conversions.
    const left: u32 = dwVolume & 0xFFFF;
    const right: u32 = (dwVolume >> 16) & 0xFFFF;
    const avg: f32 = @floatCast((@as(f64, @floatFromInt(left)) + @as(f64, @floatFromInt(right))) / (2.0 * 65535.0));

    if (trace.enable_tracing) trace.print("WINMM: waveOutSetVolume(0x{x:0>8}) -> linear={d:.3}\n", .{ dwVolume, avg });

    // Also sync DirectSound volume state (convert linear to hundredths-of-dB)
    dsound_stubs.setDsoundVolumeLinear(avg);

    renderer.setVolume(avg);
    return 0; // MMSYSERR_NOERROR
}

/// Implementation status: Partially implemented
pub fn waveOutGetVolume(_: u32, pdwVolume: usize) callconv(w32cc.WINAPI) u32 {
    const vol = waveoutVolume();
    if (pdwVolume != 0) {
        @as(*align(1) u32, @ptrFromInt(trace.addr(pdwVolume))).* = vol;
    }
    if (trace.enable_tracing) trace.print("WINMM: waveOutGetVolume() -> 0x{x:0>8}\n", .{vol});
    return 0; // MMSYSERR_NOERROR
}

/// Implementation status: No-op fallback
pub fn stub_PlaySoundA(_: usize, _: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("WINMM: PlaySoundA\n", .{});
    return 1;
}

/// --- Timer functions for Europa 1400 ---
/// Implementation status: Stub
pub fn stub_timeGetDevCaps(ptc: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (ptc != 0) {
        const tc = @as(*align(1) w32.TIMECAPS, @ptrFromInt(trace.addr(ptc)));
        tc.wPeriodMin = 1; // 1ms
        tc.wPeriodMax = 1000000;
    }
    return 0; // TIMERR_NOERROR
}

/// Implementation status: Stub
pub fn stub_timeBeginPeriod(_: u32) callconv(w32cc.WINAPI) u32 {
    return 0; // TIMERR_NOERROR
}

/// Implementation status: Stub
pub fn stub_timeEndPeriod(_: u32) callconv(w32cc.WINAPI) u32 {
    return 0; // TIMERR_NOERROR
}

var timer_id_counter: u32 = 1;

const MAX_MM_TIMERS = 8;

pub const MmTimer = struct {
    /// Cleared by the guest thread (timeKillEvent / one-shot expiry) while
    /// the timer thread polls it, so it must be atomic.
    active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    id: u32 = 0,
    delay_ms: u32 = 0,
    /// What to do with `callback`, a TimeProc or an event handle.
    callback: usize = 0,
    action: enum { call, set, pulse } = .call,
    user_data: usize = 0,
    periodic: bool = false,
    /// Bumped every time the slot is killed or reissued, and the futex word the
    /// timer thread waits on. A thread that outlives its timer compares this
    /// against the generation it was spawned with and exits, so the stale
    /// thread never fires the new timer's callback.
    generation: u32 = 0,
    thread: if (platform.is_native) ?std.Thread else void = if (platform.is_native) null else {},
};

pub var mm_timers: [MAX_MM_TIMERS]MmTimer = @as([MAX_MM_TIMERS]MmTimer, @splat(.{}));

/// Serializes the slot scan, the entry store, and the thread handle in
/// timeSetEvent/timeKillEvent against each other and against the snapshot the
/// timer thread takes each round. Two guest threads calling timeSetEvent
/// concurrently would otherwise both claim the same free slot (one entry store
/// landing inside the other's) and spawn two threads for it, and a thread
/// could read a callback paired with another timer's id and user data.
var mm_timers_mutex: runtime.Mutex = .{};

/// Copies the entry in one critical section, or returns null once the timer
/// `generation` names is over. The timer thread runs the callback outside the
/// lock, so a concurrent reissue of the slot cannot tear the identity fields
/// the callback is invoked with.
fn liveTimer(idx: usize, generation: u32) ?MmTimer {
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();
    const timer = mm_timers[idx];
    return if (timer.active.load(.acquire) and timer.generation == generation) timer else null;
}

/// Waits out one timer period, or until timeKillEvent ends the timer: a killed
/// timer's thread must exit promptly instead of pinning its stack for the full
/// delay. A virtual clock is charged the period instead, which fixes the
/// number of callbacks a replay produces.
fn waitPeriod(idx: usize, generation: u32, ns: u64) void {
    if (comptime builtin.target.os.tag == .linux) {
        if (runtime.advanceVirtualClock(ns)) return;
        // Raw futex on the generation word: std.Io waits need TLS (see
        // runtime.pauseOrAdvance). An absolute deadline survives EINTR.
        const linux = std.os.linux;
        const deadline = runtime.monoNanoTimestamp() + ns;
        const until: linux.timespec = .{
            .sec = @intCast(@divFloor(deadline, std.time.ns_per_s)),
            .nsec = @intCast(@mod(deadline, std.time.ns_per_s)),
        };
        const word = &mm_timers[idx].generation;
        while (linux.errno(linux.futex(word, .{ .cmd = .WAIT_BITSET, .private = true }, generation, .{ .timeout = &until }, null, 0xFFFFFFFF)) == .INTR) {}
        return;
    }
    // No timed wait elsewhere: sleep in chunks, re-checking between them.
    var remaining_ns = ns;
    while (remaining_ns > 0 and liveTimer(idx, generation) != null) {
        const chunk_ns = @min(remaining_ns, 10 * std.time.ns_per_ms);
        runtime.pauseOrAdvance(chunk_ns);
        remaining_ns -= chunk_ns;
    }
}

/// Runs the guest callback, which reads its TEB through FS: point FS at the
/// TEB for the call and restore it after.
fn fireTimer(timer: MmTimer) void {
    const sync = @import("../kernel32/sync.zig");
    switch (timer.action) {
        .call => {},
        .set => {
            _ = sync.SetEvent(timer.callback);
            return;
        },
        .pulse => {
            _ = sync.PulseEvent(timer.callback);
            return;
        },
    }
    const args = .{ timer.id, 0, timer.user_data, 0, 0 };
    const teb = @import("../../teb_layout.zig");
    if (comptime builtin.target.cpu.arch == .x86_64) {
        if (teb.tebAddress() == 0) return;
        const arch_set_fs = 0x1002;
        const arch_get_fs = 0x1003;
        var saved_fs: usize = 0;
        _ = std.os.linux.syscall2(.arch_prctl, arch_get_fs, @intFromPtr(&saved_fs));
        _ = std.os.linux.syscall2(.arch_prctl, arch_set_fs, teb.tebAddress());
        _ = callGuest(timer.callback, args);
        if (trace.enable_tracing) trace.print("WINMM: TimeProc cb (timer {d})\n", .{timer.id});
        _ = std.os.linux.syscall2(.arch_prctl, arch_set_fs, saved_fs);
    } else if (comptime builtin.target.cpu.arch == .x86) {
        if (teb.tebFsSelector() == 0) return;
        var saved_fs: u16 = undefined;
        asm volatile ("mov %%fs, %[out]"
            : [out] "=r" (saved_fs),
        );
        asm volatile ("mov %[sel], %%fs"
            :
            : [sel] "r" (teb.tebFsSelector()),
        );
        if (trace.enable_tracing) trace.print("WINMM: TimeProc (timer {d}) callback=0x{x}\n", .{ timer.id, timer.callback });
        _ = callGuest(timer.callback, args);
        if (trace.enable_tracing) trace.print("WINMM: TimeProc returned (timer {d})\n", .{timer.id});
        asm volatile ("mov %[sel], %%fs"
            :
            : [sel] "r" (saved_fs),
        );
    } else {
        // Other architectures: call without FS setup.
        if (trace.enable_tracing) trace.print("WINMM: firing TimeProc callback 0x{x} (timer {d})\n", .{ timer.callback, timer.id });
        _ = callGuest(timer.callback, args);
        if (trace.enable_tracing) trace.print("WINMM: TimeProc callback returned (timer {d})\n", .{timer.id});
    }
}

fn mmTimerThread(idx: usize, generation: u32) void {
    while (liveTimer(idx, generation)) |armed| {
        waitPeriod(idx, generation, @as(u64, armed.delay_ms) * std.time.ns_per_ms);
        // Re-read after the wait: the timer may have been killed, or the slot
        // reissued to a new timer, meanwhile.
        const timer = liveTimer(idx, generation) orelse break;
        if (timer.callback != 0) fireTimer(timer);
        if (!timer.periodic) break;
    }
    // Free the slot, unless it was killed (and perhaps reissued) while the
    // callback ran: then it is not this thread's any more. This thread's own
    // handle is taken out and detached on the spot: nobody can join it (the
    // slot handle must go null before it can be reissued), and dropping
    // joinable handles outright pins every exited thread's stack for process
    // life, one per one-shot arm/kill cycle.
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();
    const slot = &mm_timers[idx];
    if (slot.generation != generation) return;
    slot.active.store(false, .release);
    if (slot.thread) |own| own.detach();
    slot.thread = null;
}

/// Implementation status: Partially implemented
pub fn timeSetEvent(uDelay: u32, _: u32, fptc: usize, dwUser: usize, fuEvent: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: timeSetEvent(delay={d}, callback=0x{x}, flags=0x{x})\n", .{ uDelay, fptc, fuEvent });

    const TIME_PERIODIC = 1;
    // fptc is an event handle to set or to pulse.
    const TIME_CALLBACK_EVENT_SET = 0x10;
    const TIME_CALLBACK_EVENT_PULSE = 0x20;

    // The slot scan, the entry store, and the spawn are one critical section:
    // two guest threads arming timers at once would otherwise both pick the
    // same free slot and each spawn a thread for it.
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();

    // Find a free timer slot
    const idx = for (&mm_timers, 0..) |*t, i| {
        if (!t.active.load(.acquire)) break i;
    } else return 0;

    const id = timer_id_counter;
    timer_id_counter += 1;

    // A thread from a previous timer may still be winding down on this slot;
    // the new generation tells it to stop instead of firing this timer's
    // callback. Its handle is overwritten below, so detach it first: an
    // exited joinable thread's stack stays allocated until joined or
    // detached, and overwriting the handle pins it for the life of the
    // process, one per arm/kill cycle on this slot.
    const generation = mm_timers[idx].generation +% 1;
    if (platform.is_native) {
        if (mm_timers[idx].thread) |prev| prev.detach();
    }

    mm_timers[idx] = .{
        .active = std.atomic.Value(bool).init(true),
        .id = id,
        .delay_ms = if (uDelay < 1) 1 else uDelay,
        .callback = fptc,
        .action = if (fuEvent & TIME_CALLBACK_EVENT_PULSE != 0) .pulse else if (fuEvent & TIME_CALLBACK_EVENT_SET != 0) .set else .call,
        .user_data = dwUser,
        .periodic = (fuEvent & TIME_PERIODIC) != 0,
        .generation = generation,
        .thread = if (platform.is_native) null else {},
    };

    // Spawn timer thread (only on native — WASM is single-threaded)
    if (comptime platform.is_native) {
        mm_timers[idx].thread = std.Thread.spawn(.{}, mmTimerThread, .{ idx, generation }) catch |err| {
            @import("../../log.zig").err("WINMM: timeSetEvent: cannot spawn timer thread: {t}", .{err});
            mm_timers[idx].active.store(false, .release);
            return 0;
        };
    }
    // On WASM there is no thread to spawn, so the timer never fires; the
    // slot stays active until killed, matching timeKillEvent's scan.

    return id;
}

/// Implementation status: Partially implemented
pub fn timeKillEvent(uTimerID: u32) callconv(w32cc.WINAPI) u32 {
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();
    for (&mm_timers) |*t| {
        if (t.active.load(.acquire) and t.id == uTimerID) {
            t.active.store(false, .release);
            t.generation +%= 1;
            if (comptime builtin.target.os.tag == .linux)
                _ = std.os.linux.futex_3arg(&t.generation, .{ .cmd = .WAKE, .private = true }, 1);
            if (comptime platform.is_native) {
                if (t.thread) |thread| thread.detach();
                t.thread = null;
            }
            break;
        }
    }
    return 0; // TIMERR_NOERROR
}

/// --- waveOut stubs for MSS32.DLL ---
/// Implementation status: No-op fallback
pub fn stub_waveOutGetNumDevs() callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutGetNumDevs -> 1\n", .{});
    return 1; // One audio device available
}

/// MMRESULT waveOutOpen(LPHWAVEOUT phwo, UINT uDeviceID, LPCWAVEFORMATEX pwfx, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen)
/// Implementation status: Partially implemented
/// Format from the last waveOutOpen WAVEFORMATEX, pushed to the backend
/// on the first waveOutWrite (mirrors dsound's format_sent). Guarded by
/// `waveout_format_mutex`: two guest threads opening/writing concurrently
/// otherwise torn the rate/channels/bits triple (and double-sent) mid-push.
var waveout_format: struct { rate: u32 = 22050, channels: u16 = 1, bits: u16 = 16 } = .{};
var waveout_format_sent: bool = false;
var waveout_format_mutex: runtime.Mutex = .{};

pub fn waveOutOpen(phwo: usize, _: u32, pwfx: usize, _: usize, _: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutOpen\n", .{});
    // WAVEFORMATEX: nChannels +2, nSamplesPerSec +4, wBitsPerSample +14.
    if (pwfx != 0) {
        const fx = @as([*]u8, @ptrFromInt(trace.addr(pwfx)));
        waveout_format_mutex.lock();
        defer waveout_format_mutex.unlock();
        waveout_format.channels = @as(*align(1) u16, @ptrCast(fx + 2)).*;
        waveout_format.rate = @as(*align(1) u32, @ptrCast(fx + 4)).*;
        waveout_format.bits = @as(*align(1) u16, @ptrCast(fx + 14)).*;
        waveout_format_sent = false;
    }
    // Write a fake handle to *phwo
    if (phwo != 0) {
        @as(*align(1) u32, @ptrFromInt(trace.addr(phwo))).* = 0xBEEF0040;
    }
    return 0; // MMSYSERR_NOERROR
}

/// Implementation status: Stub
pub fn stub_waveOutClose_(_: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutClose\n", .{});
    return 0; // MMSYSERR_NOERROR
}

/// Implementation status: Stub
pub fn stub_waveOutReset(_: u32) callconv(w32cc.WINAPI) u32 {
    return 0;
}

/// MMRESULT waveOutWrite(HWAVEOUT hwo, LPWAVEHDR pwh, UINT cbwh)
/// Implementation status: Partially implemented
pub fn waveOutWrite(_: u32, pwh: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (pwh != 0) {
        // WAVEHDR: lpData +0, dwBufferLength +4, dwFlags +16.
        const lp_data = @as(*align(1) u32, @ptrFromInt(trace.addr(pwh))).*;
        const buf_len = @as(*align(1) u32, @ptrFromInt(trace.addr(pwh + 4))).*;
        {
            waveout_format_mutex.lock();
            defer waveout_format_mutex.unlock();
            if (!waveout_format_sent) {
                waveout_format_sent = true;
                renderer.setAudioFormat(waveout_format.rate, waveout_format.channels, waveout_format.bits);
            }
        }
        if (lp_data != 0 and buf_len > 0) {
            const data = @as([*]const u8, @ptrFromInt(trace.addr(lp_data)))[0..buf_len];
            renderer.pushAudio(data);
        }
        // Mark the buffer as done immediately (set WHDR_DONE flag = 0x1)
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(trace.addr(pwh + 16))); // dwFlags offset in WAVEHDR
        flags_ptr.* |= 0x1; // WHDR_DONE
    }
    return 0;
}

/// MMRESULT waveOutPrepareHeader(HWAVEOUT hwo, LPWAVEHDR pwh, UINT cbwh)
/// Implementation status: Partially implemented
pub fn waveOutPrepareHeader(_: u32, pwh: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    // Set WHDR_PREPARED flag
    if (pwh != 0) {
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(trace.addr(pwh + 16)));
        flags_ptr.* |= 0x2; // WHDR_PREPARED
    }
    return 0;
}

/// Implementation status: Stub
pub fn stub_waveOutUnprepareHeader(_: u32, pwh: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (pwh != 0) {
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(trace.addr(pwh + 16)));
        flags_ptr.* &= ~@as(u32, 0x2); // Clear WHDR_PREPARED
    }
    return 0;
}

/// MMRESULT waveOutGetDevCapsA(UINT uDeviceID, LPWAVEOUTCAPS pwoc, UINT cbwoc)
/// Implementation status: Partially implemented
pub fn waveOutGetDevCapsA(_: u32, pwoc: usize, cbwoc: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutGetDevCapsA\n", .{});
    if (pwoc != 0 and cbwoc >= 52) {
        // Fill WAVEOUTCAPS struct
        @memset(@as([*]u8, @ptrFromInt(trace.addr(pwoc)))[0..cbwoc], 0);
        // wMid = 1, wPid = 1 (generic)
        @as(*align(1) u16, @ptrFromInt(trace.addr(pwoc))).* = 1;
        @as(*align(1) u16, @ptrFromInt(trace.addr(pwoc + 2))).* = 1;
        // szPname = "Zine Audio"
        const name = "Zine Audio";
        @memcpy(@as([*]u8, @ptrFromInt(trace.addr(pwoc + 8)))[0..name.len], name);
        // dwFormats - support common formats
        @as(*align(1) u32, @ptrFromInt(trace.addr(pwoc + 40))).* = 0xFFF; // All standard formats
        // wChannels = 2
        @as(*align(1) u16, @ptrFromInt(trace.addr(pwoc + 44))).* = 2;
        // dwSupport
        @as(*align(1) u32, @ptrFromInt(trace.addr(pwoc + 48))).* = 0x0C; // WAVECAPS_VOLUME | WAVECAPS_LRVOLUME
    }
    return 0;
}

/// Implementation status: Stub
pub fn stub_waveOutGetID(_: u32, puDeviceID: usize) callconv(w32cc.WINAPI) u32 {
    if (puDeviceID != 0) {
        @as(*align(1) u32, @ptrFromInt(trace.addr(puDeviceID))).* = 0; // Device ID 0
    }
    return 0;
}

/// MMRESULT midiOutOpen(LPHMIDIOUT phmo, UINT uDeviceID, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen)
/// Implementation status: Partially implemented
pub fn midiOutOpen(phmo: usize, _: u32, _: usize, _: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (phmo != 0) {
        @as(*align(1) u32, @ptrFromInt(trace.addr(phmo))).* = 0xBEEF0050;
    }
    return 0;
}

test "concurrent timeSetEvent arms distinct timer slots" {
    if (comptime !platform.is_native) return error.SkipZigTest;

    const saved_timers = mm_timers;
    const saved_counter = timer_id_counter;
    defer {
        for (&mm_timers) |*t| {
            t.active.store(false, .release);
            if (t.thread) |thread| thread.detach();
            t.thread = null;
        }
        mm_timers = saved_timers;
        timer_id_counter = saved_counter;
    }
    mm_timers = @as([MAX_MM_TIMERS]MmTimer, @splat(.{}));
    timer_id_counter = 1;

    const Context = struct {
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        ids: [4]u32 = @as([4]u32, @splat(0)),

        fn run(ctx: *@This(), worker: usize) void {
            while (!ctx.start.load(.acquire)) std.atomic.spinLoopHint();
            // No callback: the thread only sleeps until the timer is killed.
            ctx.ids[worker] = timeSetEvent(50, 0, 0, 0, 1);
        }
    };
    var ctx: Context = .{};
    var threads: [4]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer {
            ctx.start.store(true, .release);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, worker| {
            thread.* = try std.Thread.spawn(.{}, Context.run, .{ &ctx, worker });
            spawned += 1;
        }
    }

    // Two threads claiming one free slot would hand out the same id twice and
    // leave one timer with two dispatcher threads.
    for (ctx.ids, 0..) |id, i| {
        try std.testing.expect(id != 0);
        for (ctx.ids[0..i]) |other| try std.testing.expect(other != id);
        try std.testing.expectEqual(@as(u32, 0), timeKillEvent(id));
    }
}

test "timeKillEvent ends a period wait early, and a wait runs its full period otherwise" {
    if (comptime !platform.is_native) return error.SkipZigTest;

    const saved_timers = mm_timers;
    defer mm_timers = saved_timers;
    mm_timers = @as([MAX_MM_TIMERS]MmTimer, @splat(.{}));
    const long_wait = 60 * std.time.ns_per_s;

    mm_timers[0] = .{ .active = .init(true), .id = 77, .generation = 5 };
    const start = runtime.hostMonoNanoTimestamp();
    waitPeriod(0, 5, 20 * std.time.ns_per_ms);
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start >= 20 * std.time.ns_per_ms);

    const waiter = try std.Thread.spawn(.{}, waitPeriod, .{ @as(usize, 0), @as(u32, 5), @as(u64, long_wait) });
    runtime.pauseOrAdvance(20 * std.time.ns_per_ms);
    _ = timeKillEvent(77);
    waiter.join();
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start < long_wait);
    try std.testing.expect(liveTimer(0, 5) == null);
    // The wait of a timer that is already dead returns at once.
    waitPeriod(0, 5, long_wait);
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start < long_wait);
}

test "timeSetEvent sets or pulses the event a TIME_CALLBACK_EVENT timer names" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const sync = @import("../kernel32/sync.zig");
    // Periodic, as a pulse before the wait starts is lost.
    for ([_]u32{ 0x11, 0x21 }) |flags| {
        const event = sync.CreateEventA(0, 1, 0, 0);
        const id = timeSetEvent(1, 0, event, 0, flags);
        try std.testing.expect(id != 0);
        try std.testing.expectEqual(@as(u32, 0), sync.WaitForSingleObject(event, 5000));
        // Set, a manual-reset event stays so; pulsed, it never looks signaled.
        try std.testing.expectEqual(@as(u32, if (flags == 0x11) 0 else 258), sync.WaitForSingleObject(event, 0));
        _ = timeKillEvent(id);
    }
}

test "timeSetEvent slot reuse detaches the previous timer thread" {
    if (comptime !platform.is_native) return error.SkipZigTest;

    const saved_timers = mm_timers;
    const saved_counter = timer_id_counter;
    defer {
        for (&mm_timers) |*t| {
            t.active.store(false, .release);
            if (t.thread) |thread| thread.detach();
            t.thread = null;
        }
        mm_timers = saved_timers;
        timer_id_counter = saved_counter;
    }
    mm_timers = @as([MAX_MM_TIMERS]MmTimer, @splat(.{}));
    timer_id_counter = 1;

    // Repeated arm/kill cycles reuse slot 0. Each reissue overwrites the
    // previous thread handle; without detach the exited thread's stack is
    // pinned for the life of the process. The observable contract here is
    // that reuse keeps working (fresh id, live handle published) instead
    // of the slot jamming or returning a corpse handle.
    var prev_id: u32 = 0;
    for (0..20) |_| {
        const id = timeSetEvent(50, 0, 0, 0, 1);
        try std.testing.expect(id != 0 and id != prev_id);
        prev_id = id;
        mm_timers_mutex.lock();
        const published = mm_timers[0].thread != null;
        mm_timers_mutex.unlock();
        try std.testing.expect(published);
        try std.testing.expectEqual(@as(u32, 0), timeKillEvent(id));
    }
}

test "waveOutSetVolume averages channels without an f32 half-LSB loss" {
    const testing = std.testing;
    // Left half-scale, right silent: mean is exactly 0.25 of full scale
    // (32768/65535/2). The mono UI percent must round to 25, and the
    // DirectSound hundredths-of-dB must match 10^(db/2000) ~= mean.
    _ = waveOutSetVolume(0, 0x0000_8000);
    try testing.expectEqual(@as(i32, -1204), dsound_stubs.dsoundVolume());
    _ = waveOutSetVolume(0, 0x0001_8000);
    try testing.expectEqual(@as(i32, -1204), dsound_stubs.dsoundVolume());
    _ = waveOutSetVolume(0, 0xFFFF_FFFF);
    try testing.expectEqual(@as(i32, 0), dsound_stubs.dsoundVolume());
    _ = waveOutSetVolume(0, 0);
    try testing.expectEqual(@as(i32, -10000), dsound_stubs.dsoundVolume());
}
