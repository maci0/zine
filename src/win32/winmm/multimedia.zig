const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const renderer = @import("../../gui/renderer.zig");
const dsound = @import("../dsound.zig");
const platform = @import("../../platform.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const callGuest = @import("../com.zig").callGuest;
const shared = @import("../shared.zig");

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

/// Stub: handles MCI open/status/play/stop/close silently so Delphi TMediaPlayer
/// does not raise modal "No MCI device open" errors when playing intro/music.
/// Implementation status: Stub
pub fn mciSendCommandA(wDeviceID: u32, uMessage: u32, fdwCommand: u32, dwParam: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: mciSendCommandA(dev={d}, msg=0x{x}, flags=0x{x})\n", .{ wDeviceID, uMessage, fdwCommand });
    if (dwParam != 0) {
        const ptr: [*]align(1) u32 = @ptrFromInt(trace.addr(dwParam));
        switch (uMessage) {
            0x0803 => ptr[1] = 1, // MCI_OPEN -> wDeviceID = 1
            0x0814 => { // MCI_STATUS
                const item = ptr[2];
                ptr[1] = switch (item) {
                    4 => 525, // MCI_STATUS_MODE -> MCI_MODE_STOP
                    7 => 1, // MCI_STATUS_READY -> TRUE
                    else => 0,
                };
            },
            0x080B => ptr[1] = 1, // MCI_GETDEVCAPS -> TRUE
            else => {},
        }
    }
    return 0; // MMSYSERR_NOERROR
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
    // Sum in u32 (max 131070, no wrap) and average in f64: the division by
    // 131070 in f32 would round half-LSB channel pairs (e.g. 0x0001_8000) down
    // a step.
    const left: u32 = dwVolume & 0xFFFF;
    const right: u32 = (dwVolume >> 16) & 0xFFFF;
    const avg: f32 = @floatCast((@as(f64, @floatFromInt(left)) + @as(f64, @floatFromInt(right))) / (2.0 * 65535.0));

    if (trace.enable_tracing) trace.print("WINMM: waveOutSetVolume(0x{x:0>8}) -> linear={d:.3}\n", .{ dwVolume, avg });

    // Also sync DirectSound volume state (convert linear to hundredths-of-dB)
    dsound.setDsoundVolumeLinear(avg);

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
    /// When it fires next, without a thread.
    due_ns: i128 = 0,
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
/// timer's thread must exit promptly, not hold its stack for the full delay. A
/// virtual clock is charged the period instead, which fixes the
/// number of callbacks a replay produces.
fn waitPeriod(idx: usize, generation: u32, ns: u64) void {
    if (comptime builtin.target.os.tag == .linux) {
        if (runtime.advanceVirtualClock(ns)) return;
        // Raw futex on the generation word. An absolute deadline survives EINTR.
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
    if (trace.enable_tracing) trace.print("WINMM: TimeProc (timer {d}) callback=0x{x}\n", .{ timer.id, timer.callback });
    _ = callGuest(timer.callback, .{ timer.id, 0, timer.user_data, 0, 0 });
    if (trace.enable_tracing) trace.print("WINMM: TimeProc returned (timer {d})\n", .{timer.id});
}

/// A host thread that calls the guest. A callback reads a TEB through FS, which
/// the thread owns. Windows gives the thread of a stub DLL its own.
pub const CallbackThread = struct {
    teb_mem: ?[]align(4096) u8 = null,

    /// Before each call. False when there is no memory for the TEB.
    fn ready(self: *CallbackThread, id: u32) bool {
        if (comptime platform.uses_guest_memory or builtin.target.os.tag == .windows) return true;
        if (self.teb_mem != null or @import("../../teb_layout.zig").tebBaseAddr() == 0) return true;
        const teb = @import("../teb.zig");
        const mem = teb.allocNativeTeb() catch |err| {
            log.err("WINMM: no TEB for a callback thread: {t}", .{err});
            return false;
        };
        self.teb_mem = mem;
        teb.startThread(mem, id, @frameAddress()) catch return false;
        return true;
    }

    pub fn end(self: *const CallbackThread) void {
        if (comptime builtin.target.os.tag == .windows) return;
        const mem = self.teb_mem orelse return;
        platform.releaseFs();
        platform.munmap(mem);
    }
};

fn mmTimerThread(idx: usize, generation: u32) void {
    // A killed timer's thread can still be inside its callback when the slot is
    // reissued, so it shares nothing with the next one.
    var caller: CallbackThread = .{};
    defer caller.end();
    if (!caller.ready(generation)) return;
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
    // handle is taken out and detached here: nobody can join it (the slot
    // handle must go null before it can be reissued), and a dropped joinable
    // handle would keep the exited thread's stack for process life.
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
    // callback. Its handle is overwritten below, so detach it first: an exited
    // joinable thread's stack stays allocated until joined or detached.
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
        .due_ns = runtime.monoNanoTimestamp() + @as(i128, @max(uDelay, 1)) * std.time.ns_per_ms,
        .thread = if (platform.is_native) null else {},
    };

    if (comptime platform.is_native) {
        @import("../thread_limits.zig").markMultithreaded();
        mm_timers[idx].thread = std.Thread.spawn(.{}, mmTimerThread, .{ idx, generation }) catch |err| {
            log.err("WINMM: timeSetEvent: cannot spawn timer thread: {t}", .{err});
            mm_timers[idx].active.store(false, .release);
            return 0;
        };
    } else armRunDue();

    return id;
}

// --- Without threads ---
//
// What a thread does elsewhere happens on wasm while the guest waits, pumps
// messages or reads the time.

var running_due = false;

/// Has `runDue` called from now on.
pub fn armRunDue() void {
    // One that runs decides for itself when it is done.
    if (!running_due) runtime.run_due = runDue;
}

/// Waits for `ns` and meanwhile calls the timers that expire and mixes the sound.
/// A callback that waits in turn does not come back here.
fn runDue(ns: u64) void {
    const static = struct {
        var samples: dsound.Output = undefined;
    };
    runtime.run_due = null;
    running_due = true;
    const deadline = runtime.hostMonoNanoTimestamp() + ns;
    var caller: CallbackThread = .{};
    const armed = while (true) {
        for (&mm_timers) |*slot| {
            const timer = slot.*;
            const now = runtime.monoNanoTimestamp();
            if (!timer.active.load(.monotonic) or now < timer.due_ns) continue;
            const period = @as(i128, timer.delay_ms) * std.time.ns_per_ms;
            // The callbacks it is late for are left out.
            slot.due_ns += @divFloor(now - timer.due_ns, period) * period + period;
            if (!timer.periodic) slot.active.store(false, .monotonic);
            if (timer.callback != 0) fireTimer(timer);
        }
        if (dsound.mixing) _ = dsound.mix(&static.samples, &caller);
        var wait: ?u64 = if (dsound.mixing) dsound.untilMix() else null;
        for (&mm_timers) |*timer| {
            if (timer.active.load(.monotonic)) wait = @min(wait orelse std.math.maxInt(u64), std.math.lossyCast(u64, timer.due_ns - runtime.monoNanoTimestamp()));
        }
        const left = deadline - runtime.hostMonoNanoTimestamp();
        if (left <= 0) break wait != null;
        runtime.hostSleep(@min(std.math.lossyCast(u64, left), wait orelse std.math.maxInt(u64)));
    };
    running_due = false;
    if (armed) runtime.run_due = runDue;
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

/// Implementation status: No-op fallback
pub fn stub_waveOutGetNumDevs() callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutGetNumDevs -> 1\n", .{});
    return 1; // One audio device available
}

const MMSYSERR_NOERROR = 0;
const MMSYSERR_BADDEVICEID = 2;
const MMSYSERR_ALLOCATED = 4;
const MMSYSERR_INVALHANDLE = 5;
const MMSYSERR_NOMEM = 7;
const MMSYSERR_INVALPARAM = 11;
const WAVERR_BADFORMAT = 32;
const WAVERR_STILLPLAYING = 33;
const WAVERR_UNPREPARED = 34;

/// A block of samples in guest memory. From waveOutWrite until WHDR_DONE it belongs
/// to the device, which links its queue through `lpNext`.
const WAVEHDR = extern struct {
    lpData: u32 = 0,
    dwBufferLength: u32 = 0,
    dwBytesRecorded: u32 = 0,
    dwUser: u32 = 0,
    dwFlags: u32 = 0,
    dwLoops: u32 = 0,
    lpNext: u32 = 0,
    reserved: u32 = 0,

    const DONE = 1;
    const PREPARED = 2;
    const BEGINLOOP = 4;
    const ENDLOOP = 8;
    const INQUEUE = 0x10;

    fn at(address: usize) *align(1) WAVEHDR {
        return @ptrFromInt(trace.addr(address));
    }
};

/// A waveOut device that is open. Guarded by `dsound.mutex`.
const Wave = struct {
    /// Null for a free slot. It plays one block at a time.
    voice: ?*dsound.SoundBufferState = null,
    callback: usize = 0,
    instance: usize = 0,
    notify_by: Callback = .none,
    /// The queue: blocks that ended but still have to go back to the guest, then
    /// from `keep()` on the ones to play. Guest addresses, 0 for none.
    head: u32 = 0,
    tail: u32 = 0,
    current: u32 = 0,
    /// First block of the loop that plays, and how often it is still to play.
    loop: u32 = 0,
    loops: u32 = 0,
    paused: bool = false,
    /// Bytes of the blocks before `current`.
    played: u64 = 0,
    /// Calls of the guest that have not returned, and the thread of the last one.
    calls: u32 = 0,
    caller: std.Thread.Id = 0,

    const Callback = enum(u32) { none = 0, window = 1, thread = 2, function = 3, event = 5, _ };
    const Message = enum(u32) { open = 0x3BB, close = 0x3BC, done = 0x3BD };

    fn handle(self: *const Wave) u32 {
        return first_handle + @as(u32, @intCast(self - &waves[0]));
    }

    /// First block that is not finished.
    fn keep(self: *const Wave) u32 {
        return if (self.loop != 0) self.loop else self.current;
    }

    /// Makes the first block from `block` on that has samples the one to play.
    fn load(self: *Wave, block: u32) bool {
        const voice = self.voice.?;
        voice.play_cursor = 0;
        voice.play_remainder = 0;
        self.current = block;
        while (self.current != 0) {
            const header = WAVEHDR.at(self.current);
            if (header.dwFlags & WAVEHDR.BEGINLOOP != 0 and self.loop != self.current) {
                self.loop = self.current;
                self.loops = header.dwLoops;
            }
            voice.size = header.dwBufferLength - header.dwBufferLength % voice.block_align;
            if (voice.size != 0 and header.lpData != 0) {
                voice.data = @ptrFromInt(trace.addr(header.lpData));
                return true;
            }
            self.current = header.lpNext;
        }
        self.loop = 0;
        return false;
    }

    fn start(self: *Wave, now: i128) void {
        if (self.current != 0) dsound.startPlaying(self.voice.?, false, now);
        dsound.startMixer(now, true);
    }

    /// Tells the guest, without a lock held.
    fn notify(self: Wave, handle_: u32, message: Message, header: u32) void {
        const user32 = @import("../user32/state.zig");
        switch (self.notify_by) {
            .window => user32.postMessageTo(self.callback, @backingInt(message), handle_, @bitCast(@as(usize, header))),
            .thread => user32.postMessageTo(0, @backingInt(message), handle_, @bitCast(@as(usize, header))),
            .function => _ = callGuest(self.callback, .{ handle_, @backingInt(message), self.instance, header, 0 }),
            .event => _ = @import("../kernel32/sync.zig").SetEvent(self.callback),
            .none, _ => {},
        }
    }
};

const first_handle = 0xBEEF0040;
var waves: [8]Wave = @splat(.{});
/// Signalled when a callback of a device returns.
var call_returned: runtime.Condition = .{};

/// The device of a handle, up to date with the clock. The caller unlocks
/// `dsound.mutex`, unless this returns null.
fn lockWave(handle: usize) ?*Wave {
    dsound.mutex.lock();
    if (handle >= first_handle and handle < first_handle + waves.len and waves[handle - first_handle].voice != null) {
        _ = dsound.clock();
        return &waves[handle - first_handle];
    }
    dsound.mutex.unlock();
    return null;
}

/// The mixer calls this when a block has played.
fn nextBlock(voice: *dsound.SoundBufferState) bool {
    const wave = for (&waves) |*w| {
        if (w.voice == voice) break w;
    } else return false;
    const header = WAVEHDR.at(wave.current);
    wave.played += voice.size;
    if (header.dwFlags & WAVEHDR.ENDLOOP != 0) {
        if (wave.loop != 0 and wave.loops > 1) {
            wave.loops -= 1;
            return wave.load(wave.loop);
        }
        wave.loop = 0;
    }
    return wave.load(header.lpNext);
}

/// Whether `returnBlocks` has something to do. Caller holds `dsound.mutex`.
pub fn hasEndedBlocks() bool {
    for (&waves) |*wave| {
        if (wave.voice != null and wave.head != wave.keep()) return true;
    }
    return false;
}

/// Gives the guest the blocks that ended, of one device or of all. A block is the
/// device's until then, so that the guest cannot free it while it is linked.
/// `caller` is null on a thread of the guest.
pub fn returnBlocks(only: ?*Wave, caller: ?*CallbackThread) void {
    for (&waves) |*wave| {
        if (only != null and wave != only) continue;
        while (true) {
            dsound.mutex.lock();
            if (wave.voice == null or wave.head == wave.keep()) break dsound.mutex.unlock();
            const block = wave.head;
            const header = WAVEHDR.at(block);
            wave.head = header.lpNext;
            if (wave.head == 0) wave.tail = 0;
            header.lpNext = 0;
            header.dwFlags = (header.dwFlags & ~@as(u32, WAVEHDR.INQUEUE)) | WAVEHDR.DONE;
            wave.calls += 1;
            wave.caller = runtime.currentThreadId();
            const told = wave.*;
            dsound.mutex.unlock();
            if (told.notify_by != .function or caller == null or caller.?.ready(first_handle)) told.notify(wave.handle(), .done, block);
            dsound.mutex.lock();
            wave.calls -= 1;
            dsound.mutex.unlock();
            call_returned.broadcast();
        }
    }
}

/// MMRESULT waveOutOpen(LPHWAVEOUT phwo, UINT uDeviceID, LPCWAVEFORMATEX pwfx, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen)
/// Implementation status: Fully implemented
pub fn waveOutOpen(phwo: usize, device: u32, pwfx: usize, dwCallback: usize, dwInstance: usize, fdwOpen: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutOpen\n", .{});
    const WAVE_MAPPER = 0xFFFFFFFF;
    const WAVE_FORMAT_QUERY = 1;
    if (device != 0 and device != WAVE_MAPPER) return MMSYSERR_BADDEVICEID;
    const query = fdwOpen & WAVE_FORMAT_QUERY != 0;
    if (pwfx == 0 or (phwo == 0 and !query)) return MMSYSERR_INVALPARAM;
    var made: dsound.SoundBufferState = .{ .refs = 1, .next = nextBlock };
    // The formats waveOutGetDevCaps lists, at any rate.
    if (!dsound.parseWaveFormatInto(&made, trace.addr(pwfx)) or made.channels > 2 or made.bits_per_sample > 16) return WAVERR_BADFORMAT;
    if (query) return MMSYSERR_NOERROR;
    dsound.mutex.lock();
    const wave = for (&waves) |*w| {
        if (w.voice == null) break w;
    } else {
        dsound.mutex.unlock();
        return MMSYSERR_ALLOCATED;
    };
    const voice = dsound.claimBufferLocked() orelse {
        dsound.mutex.unlock();
        return MMSYSERR_NOMEM;
    };
    voice.* = made;
    wave.* = .{ .voice = voice, .callback = dwCallback, .instance = dwInstance, .notify_by = @fromBackingInt(fdwOpen >> 16 & 7), .calls = wave.calls, .caller = wave.caller };
    const opened = wave.*;
    dsound.mutex.unlock();
    @as(*align(1) u32, @ptrFromInt(trace.addr(phwo))).* = wave.handle();
    opened.notify(wave.handle(), .open, 0);
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutClose(HWAVEOUT hwo)
/// Implementation status: Fully implemented
pub fn waveOutClose(hwo: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutClose\n", .{});
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    if (wave.keep() != 0) {
        dsound.mutex.unlock();
        return WAVERR_STILLPLAYING;
    }
    dsound.mutex.unlock();
    returnBlocks(wave, null);
    dsound.mutex.lock();
    // The guest may free what the callback uses after this. A callback that closes
    // its own device does not wait for itself.
    while (wave.calls != 0 and wave.caller != runtime.currentThreadId()) call_returned.wait(&dsound.mutex, null);
    const closed = wave.*;
    if (closed.voice) |voice| voice.* = .{};
    wave.voice = null;
    dsound.mutex.unlock();
    closed.notify(wave.handle(), .close, 0);
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutReset(HWAVEOUT hwo)
/// Implementation status: Fully implemented
pub fn waveOutReset(hwo: usize) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutReset\n", .{});
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    wave.voice.?.playing = false;
    wave.current = 0;
    wave.loop = 0;
    wave.paused = false;
    wave.played = 0;
    dsound.mutex.unlock();
    returnBlocks(wave, null);
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutPause(HWAVEOUT hwo)
/// Implementation status: Fully implemented
pub fn waveOutPause(hwo: usize) callconv(w32cc.WINAPI) u32 {
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    wave.voice.?.playing = false;
    wave.paused = true;
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutRestart(HWAVEOUT hwo)
/// Implementation status: Fully implemented
pub fn waveOutRestart(hwo: usize) callconv(w32cc.WINAPI) u32 {
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    if (wave.paused) wave.start(dsound.clock());
    wave.paused = false;
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutBreakLoop(HWAVEOUT hwo)
/// Implementation status: Fully implemented
pub fn waveOutBreakLoop(hwo: usize) callconv(w32cc.WINAPI) u32 {
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    wave.loops = 1;
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutGetPosition(HWAVEOUT hwo, LPMMTIME pmmt, UINT cbmmt)
/// Implementation status: Fully implemented (a format it has not becomes TIME_BYTES)
pub fn waveOutGetPosition(hwo: usize, pmmt: usize, cbmmt: u32) callconv(w32cc.WINAPI) u32 {
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    if (pmmt == 0 or cbmmt < 8) return MMSYSERR_INVALPARAM;
    const voice = wave.voice.?;
    const frames = (wave.played + voice.play_cursor) / voice.block_align;
    // wType, and the value in its unit.
    const time: *align(1) [2]u32 = @ptrFromInt(trace.addr(pmmt));
    const TIME_MS = 1;
    const TIME_SAMPLES = 2;
    const TIME_BYTES = 4;
    if (time[0] != TIME_MS and time[0] != TIME_SAMPLES) time[0] = TIME_BYTES;
    time[1] = @truncate(switch (time[0]) {
        TIME_MS => frames * 1000 / voice.sample_rate,
        TIME_SAMPLES => frames,
        else => frames * voice.block_align,
    });
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutWrite(HWAVEOUT hwo, LPWAVEHDR pwh, UINT cbwh)
/// Implementation status: Fully implemented
pub fn waveOutWrite(hwo: usize, pwh: usize, cbwh: u32) callconv(w32cc.WINAPI) u32 {
    const wave = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    if (pwh == 0 or cbwh < @sizeOf(WAVEHDR)) return MMSYSERR_INVALPARAM;
    const header = WAVEHDR.at(pwh);
    if (header.dwFlags & WAVEHDR.PREPARED == 0) return WAVERR_UNPREPARED;
    if (header.dwFlags & WAVEHDR.INQUEUE != 0) return WAVERR_STILLPLAYING;
    header.dwFlags = (header.dwFlags & ~@as(u32, WAVEHDR.DONE)) | WAVEHDR.INQUEUE;
    header.lpNext = 0;
    const block: u32 = @intCast(pwh);
    if (wave.tail != 0) WAVEHDR.at(wave.tail).lpNext = block else wave.head = block;
    wave.tail = block;
    if (wave.current != 0) return MMSYSERR_NOERROR;
    _ = wave.load(block);
    // The mixer also gives back a block without samples.
    if (!wave.paused or wave.current == 0) wave.start(dsound.clock());
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutPrepareHeader(HWAVEOUT hwo, LPWAVEHDR pwh, UINT cbwh)
/// Implementation status: Fully implemented
pub fn waveOutPrepareHeader(hwo: usize, pwh: usize, cbwh: u32) callconv(w32cc.WINAPI) u32 {
    return prepareHeader(hwo, pwh, cbwh, true);
}

/// Implementation status: Fully implemented
pub fn waveOutUnprepareHeader(hwo: usize, pwh: usize, cbwh: u32) callconv(w32cc.WINAPI) u32 {
    return prepareHeader(hwo, pwh, cbwh, false);
}

fn prepareHeader(hwo: usize, pwh: usize, cbwh: u32, prepared: bool) u32 {
    // A guest without another wait can loop on WAVERR_STILLPLAYING.
    platform.yield();
    _ = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    if (pwh == 0 or cbwh < @sizeOf(WAVEHDR)) return MMSYSERR_INVALPARAM;
    const header = WAVEHDR.at(pwh);
    if (header.dwFlags & WAVEHDR.INQUEUE != 0) return WAVERR_STILLPLAYING;
    if (prepared) header.dwFlags |= WAVEHDR.PREPARED else header.dwFlags &= ~@as(u32, WAVEHDR.PREPARED);
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutGetID(HWAVEOUT hwo, LPUINT puDeviceID)
/// Implementation status: Fully implemented
pub fn waveOutGetID(hwo: usize, puDeviceID: usize) callconv(w32cc.WINAPI) u32 {
    _ = lockWave(hwo) orelse return MMSYSERR_INVALHANDLE;
    defer dsound.mutex.unlock();
    if (puDeviceID == 0) return MMSYSERR_INVALPARAM;
    @as(*align(1) u32, @ptrFromInt(trace.addr(puDeviceID))).* = 0;
    return MMSYSERR_NOERROR;
}

/// MMRESULT waveOutGetDevCaps(UINT uDeviceID, LPWAVEOUTCAPS pwoc, UINT cbwoc), with
/// the name in `Unit`s.
fn waveOutCaps(comptime Unit: type, pwoc: usize, cbwoc: u32) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutGetDevCaps" ++ (if (Unit == u8) "A" else "W") ++ "\n", .{});
    if (pwoc == 0) return 11; // MMSYSERR_INVALPARAM
    var caps: extern struct {
        wMid: u16 = 1,
        wPid: u16 = 1,
        vDriverVersion: u32 = 0,
        szPname: [32]Unit = @splat(0),
        dwFormats: u32 = 0xFFF, // All standard formats
        wChannels: u16 = 2,
        wReserved1: u16 = 0,
        dwSupport: u32 = 0x0C, // WAVECAPS_VOLUME | WAVECAPS_LRVOLUME
    } = .{};
    for ("Zine Audio", caps.szPname[0..10]) |letter, *unit| unit.* = letter;
    const bytes = std.mem.asBytes(&caps);
    const len = @min(cbwoc, bytes.len);
    @memcpy(@as([*]u8, @ptrFromInt(trace.addr(pwoc)))[0..len], bytes[0..len]);
    return 0;
}

/// Implementation status: Partially implemented
pub fn waveOutGetDevCapsA(_: u32, pwoc: usize, cbwoc: u32) callconv(w32cc.WINAPI) u32 {
    return waveOutCaps(u8, pwoc, cbwoc);
}

/// Implementation status: Partially implemented
pub fn waveOutGetDevCapsW(_: u32, pwoc: usize, cbwoc: u32) callconv(w32cc.WINAPI) u32 {
    return waveOutCaps(u16, pwoc, cbwoc);
}

// --- PlaySound ---

/// The one sound of PlaySound, or the last one. Guarded by `dsound.mutex`.
var sound: ?*dsound.SoundBufferState = null;
/// Moves when another sound replaces it.
var sound_changed: runtime.Condition = .{};

/// The parts of a WAV file. The bytes come from a file or the guest.
pub const WaveFile = struct {
    /// At least the 16 bytes of a PCMWAVEFORMAT.
    format: []const u8,
    samples: []const u8,

    /// Null without a format before the samples. A file that was cut off has the
    /// samples that are there.
    pub fn parse(bytes: []const u8) ?WaveFile {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return null;
        var format: ?[]const u8 = null;
        var rest = bytes[12..];
        while (rest.len >= 8) {
            const size = std.mem.readInt(u32, rest[4..8], .little);
            const chunk = rest[8..][0..@min(size, rest.len - 8)];
            if (std.mem.eql(u8, rest[0..4], "data")) return .{ .format = format orelse return null, .samples = chunk };
            if (std.mem.eql(u8, rest[0..4], "fmt ") and chunk.len >= 16) format = chunk;
            // Chunks are padded to 2 bytes.
            rest = rest[8..][@min(@as(u64, size) + size % 2, rest.len - 8)..];
        }
        return null;
    }
};

/// Implementation status: Partially implemented (no system sounds, only PCM)
pub fn PlaySoundA(pszSound: usize, hmod: usize, fdwSound: u32) callconv(w32cc.WINAPI) i32 {
    return playSound(u8, pszSound, hmod, fdwSound);
}

/// Implementation status: Partially implemented (no system sounds, only PCM)
pub fn PlaySoundW(pszSound: usize, hmod: usize, fdwSound: u32) callconv(w32cc.WINAPI) i32 {
    return playSound(u16, pszSound, hmod, fdwSound);
}

/// PlaySound without its resources and aliases.
/// Implementation status: Partially implemented (no system sounds, only PCM)
pub fn sndPlaySoundA(pszSound: usize, fuSound: u32) callconv(w32cc.WINAPI) i32 {
    return playSound(u8, pszSound, 0, fuSound & 0xFFFF);
}

/// Implementation status: Partially implemented (no system sounds, only PCM)
pub fn sndPlaySoundW(pszSound: usize, fuSound: u32) callconv(w32cc.WINAPI) i32 {
    return playSound(u16, pszSound, 0, fuSound & 0xFFFF);
}

const SND_ASYNC = 1;
const SND_MEMORY = 4;
const SND_LOOP = 8;
const SND_NOSTOP = 0x10;
const SND_PURGE = 0x40;
const SND_ALIAS = 0x10000;
/// Without the bit of SND_MEMORY that the SDK's constant has too.
const SND_RESOURCE = 0x40000;

/// TRUE for a sound that plays, or played, and for one that was to stop. There are
/// no system sounds, so none stands in for a sound that is not found.
fn playSound(comptime Char: type, name: usize, module: usize, flags: u32) i32 {
    if (trace.enable_tracing) trace.print("WINMM: PlaySound" ++ (if (Char == u8) "A" else "W") ++ "(0x{x}, flags=0x{x})\n", .{ name, flags });
    if (flags & SND_NOSTOP != 0) {
        dsound.mutex.lock();
        defer dsound.mutex.unlock();
        if (sound) |playing| {
            // Without the mixer only this brings it up to date with the clock.
            _ = dsound.advancePlayCursor(playing, dsound.clock());
            if (playing.playing) return 0;
        }
    }
    if (name == 0 or flags & SND_PURGE != 0) {
        _ = replaceSound(null, false);
        return 1;
    }
    const made = loadSound(Char, name, module, flags) orelse {
        _ = replaceSound(null, false);
        return 0;
    };
    const async = flags & SND_ASYNC != 0;
    const serial = replaceSound(made, async and flags & SND_LOOP != 0) orelse return 0;
    if (!async) while (sound_changed.current() == serial) {
        dsound.mutex.lock();
        const now = dsound.clock();
        const left = if (sound) |playing| if (playing.playing) playing.end() - now else 0 else 0;
        dsound.mutex.unlock();
        if (left <= 0) break;
        // The clock can count whole frames, so it gets there up to a frame late.
        const wait: u64 = @intCast(left + std.time.ns_per_ms);
        _ = sound_changed.idle(serial, wait, wait);
    };
    return 1;
}

/// Ends the sound that plays and starts `new`. Returns the new value of
/// `sound_changed`, or null when there is no buffer for the sound.
fn replaceSound(new: ?dsound.SoundBufferState, looping: bool) ?u32 {
    dsound.mutex.lock();
    const now = dsound.clock();
    const old = if (sound) |playing| playing.* else null;
    if (sound) |playing| playing.* = .{};
    sound = if (new != null) dsound.claimBufferLocked() else null;
    if (sound) |playing| {
        playing.* = new.?;
        dsound.startMixer(now, false);
        dsound.startPlaying(playing, looping, dsound.clock());
    }
    const failed = new != null and sound == null;
    sound_changed.broadcast();
    const serial = sound_changed.current();
    dsound.mutex.unlock();
    // Outside the lock, as the allocator may contend.
    if (old) |ended| shared.raw_free(ended.data);
    if (failed) shared.raw_free(new.?.data);
    return if (failed) null else serial;
}

/// A buffer with a copy of the samples, so that the guest can free its own.
fn loadSound(comptime Char: type, name: usize, module: usize, flags: u32) ?dsound.SoundBufferState {
    var file: ?[]u8 = null;
    defer if (file) |bytes| shared.raw_free(bytes.ptr);
    const bytes: []const u8 = if (flags & SND_RESOURCE != 0) blk: {
        const state = @import("../kernel32/state.zig");
        const owner = state.moduleForInstance(if (module == 0) state.main_module_handle else module) orelse return null;
        break :blk owner.getResourceByKeys(.{ .name = "WAVE" }, @import("../kernel32/resource.zig").resourceKey(Char, name)) orelse return null;
    } else if (flags & SND_MEMORY != 0) blk: {
        const image: [*]const u8 = @ptrFromInt(trace.addr(name));
        if (!std.mem.eql(u8, image[0..4], "RIFF")) return null;
        break :blk image[0..@as(usize, std.mem.readInt(u32, image[4..8], .little)) +| 8];
    } else if (flags & SND_ALIAS != 0) return null else blk: {
        file = readFile(Char, name);
        break :blk file orelse return null;
    };
    const wave = WaveFile.parse(bytes) orelse return null;
    var made: dsound.SoundBufferState = .{ .refs = 1 };
    if (!dsound.parseWaveFormatInto(&made, @intFromPtr(wave.format.ptr))) return null;
    made.size = std.math.lossyCast(u32, wave.samples.len - wave.samples.len % made.block_align);
    if (made.size == 0) return null;
    made.data = @ptrCast(shared.raw_alloc(made.size) orelse return null);
    @memcpy(made.data, wave.samples[0..made.size]);
    return made;
}

/// A file of the guest in memory for `shared.raw_free`. A stub DLL on Windows has no
/// files of its own to read.
fn readFile(comptime Char: type, name: usize) ?[]u8 {
    if (comptime builtin.target.os.tag == .windows) return null;
    const file = @import("../kernel32/file.zig");
    const create = if (Char == u8) file.CreateFileA else file.CreateFileW;
    const handle = create(name, 0x80000000, 1, 0, w32.OPEN_EXISTING, 0, 0); // GENERIC_READ, FILE_SHARE_READ
    if (@as(u32, @truncate(handle)) == 0xFFFFFFFF) return null;
    defer _ = file.CloseHandle(handle);
    const size = file.GetFileSize(handle, 0);
    if (size == 0xFFFFFFFF) return null;
    const bytes: [*]u8 = @ptrCast(shared.raw_alloc(size) orelse return null);
    var read: u32 = 0;
    _ = file.ReadFile(handle, bytes, size, &read, 0);
    return bytes[0..read];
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
    // pinned for the life of the process. Reuse must keep working (fresh id,
    // live handle published).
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
    try testing.expectEqual(@as(i32, -1204), dsound.dsoundVolume());
    _ = waveOutSetVolume(0, 0x0001_8000);
    try testing.expectEqual(@as(i32, -1204), dsound.dsoundVolume());
    _ = waveOutSetVolume(0, 0xFFFF_FFFF);
    try testing.expectEqual(@as(i32, 0), dsound.dsoundVolume());
    _ = waveOutSetVolume(0, 0);
    try testing.expectEqual(@as(i32, -10000), dsound.dsoundVolume());
}

test "waveOutOpen takes the PCM formats, and a query opens nothing" {
    var handle: u32 = 0;
    const cases = [_]struct { u32, u32, u16, u16, u32, u16 }{
        // result, flags, tag, channels, rate, bits
        .{ 0, 1, 1, 2, 44100, 16 },
        .{ 32, 1, 2, 2, 44100, 4 }, // WAVE_FORMAT_ADPCM
        .{ 32, 0, 1, 2, 44100, 24 },
        .{ 32, 0, 1, 6, 48000, 16 },
        .{ 0, 0, 1, 2, 11025, 8 },
    };
    for (cases) |case| {
        const want, const flags, const tag, const channels, const rate, const bits = case;
        const format: w32.WAVEFORMATEX = .{ .wFormatTag = tag, .nChannels = channels, .nSamplesPerSec = rate, .wBitsPerSample = bits };
        try std.testing.expectEqual(@as(u32, 0), handle);
        try std.testing.expectEqual(want, waveOutOpen(@intFromPtr(&handle), 0, @intFromPtr(&format), 0, 0, flags));
    }
    try std.testing.expect(handle != 0);
    const voice = waves[handle - first_handle].voice.?;
    try std.testing.expectEqual([3]u32{ 11025, 2, 8 }, [3]u32{ voice.sample_rate, voice.channels, voice.bits_per_sample });
    try std.testing.expectEqual(MMSYSERR_INVALPARAM, waveOutOpen(@intFromPtr(&handle), 0, 0, 0, 0, 0));
    try std.testing.expectEqual(0, waveOutClose(handle));
    try std.testing.expectEqual(MMSYSERR_INVALHANDLE, waveOutClose(handle));
    // Every device, and then none.
    const format: w32.WAVEFORMATEX = .{ .wFormatTag = 1, .nChannels = 1, .nSamplesPerSec = 8000, .wBitsPerSample = 8 };
    for (0..waves.len) |_| try std.testing.expectEqual(0, waveOutOpen(@intFromPtr(&handle), 0xFFFFFFFF, @intFromPtr(&format), 0, 0, 0));
    try std.testing.expectEqual(MMSYSERR_ALLOCATED, waveOutOpen(@intFromPtr(&handle), 0, @intFromPtr(&format), 0, 0, 0));
    for (first_handle..first_handle + waves.len) |open| try std.testing.expectEqual(0, waveOutClose(open));
}

/// A waveOut device of 8000 bytes per second, and blocks in guest memory.
const TestWave = struct {
    handle: u32,
    guest: *Guest,

    const Guest = extern struct { headers: [3]WAVEHDR, samples: [800]u8 };

    fn init(callback: usize, flags: u32) !TestWave {
        const guest: *Guest = @ptrCast(@alignCast(shared.raw_alloc(@sizeOf(Guest)) orelse return error.OutOfMemory));
        guest.* = .{ .headers = @splat(.{}), .samples = @splat(128) };
        var wave: TestWave = .{ .handle = 0, .guest = guest };
        const format: w32.WAVEFORMATEX = .{ .wFormatTag = 1, .nChannels = 1, .nSamplesPerSec = 8000, .wBitsPerSample = 8 };
        try std.testing.expectEqual(0, waveOutOpen(@intFromPtr(&wave.handle), 0, @intFromPtr(&format), callback, 0, flags));
        for (0..3) |i| {
            guest.headers[i].lpData = @intCast(@intFromPtr(&guest.samples));
            guest.headers[i].dwBufferLength = 400;
            try std.testing.expectEqual(0, waveOutPrepareHeader(wave.handle, wave.header(i), 32));
        }
        return wave;
    }

    fn header(self: *const TestWave, i: usize) usize {
        return @intFromPtr(&self.guest.headers[i]);
    }

    fn write(self: *const TestWave, i: usize) u32 {
        return waveOutWrite(self.handle, self.header(i), 32);
    }

    fn done(self: *const TestWave, i: usize) bool {
        return @atomicLoad(u32, &self.guest.headers[i].dwFlags, .acquire) & (WAVEHDR.DONE | WAVEHDR.INQUEUE) == WAVEHDR.DONE;
    }

    /// Position in samples.
    fn position(self: *const TestWave) !u32 {
        var time: [3]u32 = .{ 2, 0, 0 };
        try std.testing.expectEqual(0, waveOutGetPosition(self.handle, @intFromPtr(&time), 12));
        return time[1];
    }

    fn deinit(self: *const TestWave) void {
        _ = waveOutReset(self.handle);
        _ = waveOutClose(self.handle);
        shared.raw_free(self.guest);
    }
};

test "a block of waveOut goes back when it has played, and the guest is told" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const sync = @import("../kernel32/sync.zig");
    const event = sync.CreateEventA(0, 0, 0, 0);
    defer _ = @import("../kernel32/file.zig").CloseHandle(event);
    const wave: TestWave = try .init(event, 0x50000);
    defer wave.deinit();
    try std.testing.expectEqual(0, sync.WaitForSingleObject(event, 0)); // WOM_OPEN
    const start = runtime.hostMonoNanoTimestamp();
    try std.testing.expectEqual(0, wave.write(0));
    try std.testing.expectEqual(0, wave.write(1));
    try std.testing.expect(!wave.done(0));
    try std.testing.expectEqual(WAVERR_STILLPLAYING, wave.write(1));
    try std.testing.expectEqual(WAVERR_STILLPLAYING, waveOutUnprepareHeader(wave.handle, wave.header(1), 32));
    try std.testing.expectEqual(WAVERR_STILLPLAYING, waveOutClose(wave.handle));
    // Each lasts 50 ms.
    try std.testing.expectEqual(0, sync.WaitForSingleObject(event, 5000));
    try std.testing.expect(wave.done(0));
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start >= 50 * std.time.ns_per_ms);
    while (!wave.done(1)) try std.testing.expectEqual(0, sync.WaitForSingleObject(event, 5000));
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start >= 100 * std.time.ns_per_ms);
    try std.testing.expectEqual(800, try wave.position());
    try std.testing.expectEqual(0, waveOutUnprepareHeader(wave.handle, wave.header(1), 32));
    try std.testing.expectEqual(WAVERR_UNPREPARED, wave.write(1));
}

test "waveOut posts to a window or a thread, and Reset gives every block back" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    const user32 = @import("../user32/state.zig");
    for ([_]u32{ 0x10000, 0x20000 }) |flags| {
        const first = user32.pending_messages_head;
        const wave: TestWave = try .init(0x4321, flags);
        // Paused, so that none of them plays.
        _ = waveOutPause(wave.handle);
        for (0..3) |i| try std.testing.expectEqual(0, wave.write(i));
        try std.testing.expectEqual(0, waveOutReset(wave.handle));
        for (0..3) |i| try std.testing.expect(wave.done(i));
        const headers = [5]usize{ 0, wave.header(0), wave.header(1), wave.header(2), 0 };
        wave.deinit();
        for ([5]u32{ 0x3BB, 0x3BD, 0x3BD, 0x3BD, 0x3BC }, headers, 0..) |message, header, i| {
            const got = user32.pending_messages[(first + i) % user32.pending_messages.len];
            try std.testing.expectEqual(.{ message, wave.handle, header }, .{ got.message, got.wParam, @as(usize, @intCast(got.lParam)) });
            try std.testing.expectEqual(@as(usize, if (flags == 0x10000) 0x4321 else 0), got.hwnd);
        }
        user32.pending_messages_head = first;
    }
}

test "a loop of waveOut plays its blocks as often as asked" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    if (comptime !platform.is_native) return error.SkipZigTest;
    var clock: runtime.VirtualClock = .{ .now_ns = std.time.ns_per_s, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    // On this clock only the test moves the time: the mixer is as if its thread ran.
    dsound.mixByHand(runtime.monoNanoTimestamp());
    defer dsound.mixing = false;
    const wave: TestWave = try .init(0, 0);
    defer wave.deinit();
    // Twice blocks 0 and 1, then block 2.
    wave.guest.headers[0].dwFlags |= WAVEHDR.BEGINLOOP;
    wave.guest.headers[0].dwLoops = 2;
    wave.guest.headers[1].dwFlags |= WAVEHDR.ENDLOOP;
    _ = try wave.position();
    for (0..3) |i| try std.testing.expectEqual(0, wave.write(i));
    const device = &waves[wave.handle - first_handle];
    // Block and position at 25 ms in each of the five blocks.
    for ([5]usize{ 0, 1, 0, 1, 2 }, 0..) |block, i| {
        _ = runtime.advanceVirtualClock(25 * std.time.ns_per_ms);
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(200 + 400 * i)), @as(f32, @floatFromInt(try wave.position())), 1);
        try std.testing.expectEqual(wave.header(block), device.current);
        // The blocks of the loop go back when it is over.
        try std.testing.expectEqual(i == 4, hasEndedBlocks());
        _ = runtime.advanceVirtualClock(25 * std.time.ns_per_ms + std.time.ns_per_us);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 2000), @as(f32, @floatFromInt(try wave.position())), 1);
    returnBlocks(null, null);
    for (0..3) |i| try std.testing.expect(wave.done(i));
    // While it is paused the time stands still.
    try std.testing.expectEqual(0, wave.write(2));
    try std.testing.expectEqual(0, waveOutPause(wave.handle));
    const paused = try wave.position();
    _ = runtime.advanceVirtualClock(std.time.ns_per_s);
    try std.testing.expectEqual(paused, try wave.position());
    try std.testing.expectEqual(0, waveOutRestart(wave.handle));
    _ = runtime.advanceVirtualClock(std.time.ns_per_s);
    try std.testing.expectEqual(2400, try wave.position());
}

/// A WAV file of 50 ms with a chunk of odd size before the samples.
const test_wav = "RIFF" ++ .{ 0xBE, 1, 0, 0 } ++ "WAVE" ++
    "fmt " ++ .{ 16, 0, 0, 0 } ++ .{ 1, 0, 1, 0, 0x40, 0x1F, 0, 0, 0x40, 0x1F, 0, 0, 1, 0, 8, 0 } ++
    "LIST" ++ .{ 1, 0, 0, 0, 'x', 0 } ++ "data" ++ .{ 0x90, 1, 0, 0 } ++ @as([400]u8, @splat(200));

test "PlaySound plays a WAV image to its end, or in the background" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const image: [*]u8 = @ptrCast(shared.raw_alloc(test_wav.len) orelse return error.OutOfMemory);
    defer shared.raw_free(image);
    @memcpy(image, test_wav);
    const wav = @intFromPtr(image);
    const start = runtime.hostMonoNanoTimestamp();
    try std.testing.expectEqual(1, PlaySoundA(wav, 0, SND_MEMORY));
    try std.testing.expect(runtime.hostMonoNanoTimestamp() - start >= 50 * std.time.ns_per_ms);
    // The next one may start now, and only the one after that finds one that plays.
    try std.testing.expectEqual(1, sndPlaySoundW(wav, SND_MEMORY | SND_ASYNC | SND_LOOP | SND_NOSTOP));
    try std.testing.expect(sound.?.looping);
    try std.testing.expectEqual(0, sndPlaySoundA(wav, SND_MEMORY | SND_ASYNC | SND_NOSTOP));
    try std.testing.expect(sound.?.looping);
    try std.testing.expectEqual(1, PlaySoundW(0, 0, 0));
    try std.testing.expectEqual(null, sound);
    // There is none of these.
    try std.testing.expectEqual(0, PlaySoundA(@intFromPtr("no such.wav"), 0, SND_ASYNC));
    try std.testing.expectEqual(0, PlaySoundA(@intFromPtr("SystemExit"), 0, SND_ALIAS | SND_ASYNC));
    try std.testing.expectEqual(0, PlaySoundA(1, 0, SND_RESOURCE | SND_MEMORY));
    image[8] = 'X';
    try std.testing.expectEqual(0, PlaySoundA(wav, 0, SND_MEMORY));
}

test "a WAV file is read up to its samples, however it is cut off" {
    const wave = WaveFile.parse(test_wav).?;
    try std.testing.expectEqual(16, wave.format.len);
    try std.testing.expectEqual(400, wave.samples.len);
    const start = test_wav.len - 400;
    for (0..test_wav.len) |len| {
        const cut = WaveFile.parse(test_wav[0..len]);
        try std.testing.expectEqual(if (len < start) null else len - start, if (cut) |c| c.samples.len else null);
    }
}

test "waveOutGetDevCaps fills the structure of either width" {
    const testing = std.testing;
    var narrow: [14]u32 = @splat(0xAAAAAAAA);
    try testing.expectEqual(@as(u32, 0), waveOutGetDevCapsA(0, @intFromPtr(&narrow), 52));
    try testing.expectEqualStrings("Zine Audio\x00", std.mem.asBytes(&narrow)[8..19]);
    try testing.expectEqual([4]u32{ 0xFFF, 2, 0x0C, 0xAAAAAAAA }, narrow[10..14].*);
    var wide: [22]u32 = @splat(0xAAAAAAAA);
    try testing.expectEqual(@as(u32, 0), waveOutGetDevCapsW(0, @intFromPtr(&wide), 84));
    try testing.expectEqual([2]u32{ 'Z' | 'i' << 16, 'n' | 'e' << 16 }, wide[2..4].*);
    try testing.expectEqual([4]u32{ 0xFFF, 2, 0x0C, 0xAAAAAAAA }, wide[18..22].*);
}
