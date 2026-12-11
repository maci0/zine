const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const renderer = if (@import("builtin").target.os.tag != .windows) @import("../../gui/renderer.zig") else struct {
    pub fn setVolume(_: anytype) void {}
    pub fn setAudioFormat(_: u32, _: u16, _: u16) void {}
    pub fn pushAudio(_: []const u8) void {}
};
const dsound_stubs = @import("../dsound.zig");
const platform = @import("../../platform.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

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
    if (avg <= 0.0001) {
        dsound_stubs.setDsoundVolume(-10000);
    } else {
        const db100: i32 = @intFromFloat(@round(@log10(@as(f64, avg)) * 2000.0));
        dsound_stubs.setDsoundVolume(std.math.clamp(db100, -10000, 0));
    }

    renderer.setVolume(avg);
    return 0; // MMSYSERR_NOERROR
}

/// Implementation status: Partially implemented
pub fn waveOutGetVolume(_: u32, pdwVolume: usize) callconv(w32cc.WINAPI) u32 {
    const vol = waveoutVolume();
    if (pdwVolume != 0) {
        @as(*align(1) u32, @ptrFromInt(pdwVolume)).* = vol;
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
        const tc = @as(*w32.TIMECAPS, @ptrFromInt(ptc));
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
    callback: usize = 0,
    user_data: usize = 0,
    periodic: bool = false,
    /// Bumped every time the slot is reissued. A timer thread that outlives
    /// its slot (killed, then the slot handed to a new timer) compares this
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

/// What one timer thread needs per round. Snapshotted under
/// `mm_timers_mutex` so a concurrent reissue of the slot cannot tear the
/// identity fields the callback is invoked with.
const MmTimerRound = struct {
    active: bool,
    id: u32,
    delay_ns: u64,
    callback: usize,
    user_data: usize,
    periodic: bool,
    generation_matches: bool,
};

/// Reads the entry for `generation` in one critical section. The timer thread
/// runs the callback outside the lock; only this snapshot is held.
fn mmTimerSnapshot(idx: usize, generation: u32) MmTimerRound {
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();
    const timer = &mm_timers[idx];
    return .{
        .active = timer.active.load(.acquire),
        .id = timer.id,
        .delay_ns = @as(u64, timer.delay_ms) * 1_000_000,
        .callback = timer.callback,
        .user_data = timer.user_data,
        .periodic = timer.periodic,
        .generation_matches = timer.generation == generation,
    };
}

const MmTimerCtx = struct { idx: usize, generation: u32 };

fn mmTimerThread(ctx: MmTimerCtx) void {
    const idx = ctx.idx;
    const teb = @import("../../teb_layout.zig");
    const builtin = @import("builtin");

    while (true) {
        // A virtual clock advances simulated time instead of sleeping, which
        // fixes the number of callbacks a replay produces.
        const first = mmTimerSnapshot(idx, ctx.generation);
        if (!first.active or !first.generation_matches) break;
        @import("../../runtime.zig").pauseOrAdvance(first.delay_ns);

        // Re-read after the sleep: the timer may have been killed, or the slot
        // reissued to a new timer, while this thread waited.
        const round = mmTimerSnapshot(idx, ctx.generation);
        if (!round.active or !round.generation_matches) break;

        if (round.callback != 0) {
            // Save current FS base and set TEB FS base for x86 context.
            // The game's timer callback accesses TEB via fs: segment,
            // so we must set FS to point to the TEB before calling it.
            if (comptime builtin.target.cpu.arch == .x86_64) {
                if (teb.tebAddress() != 0) {
                    // Save Zig's FS base
                    var saved_fs: usize = 0;
                    asm volatile ("syscall"
                        :
                        : [num] "{rax}" (@as(usize, @backingInt(std.os.linux.SYS.arch_prctl))), // __NR_arch_prctl
                          [arg1] "{rdi}" (@as(usize, 0x1003)), // ARCH_GET_FS
                          [arg2] "{rsi}" (@intFromPtr(&saved_fs)),
                        : .{ .rax = true, .rcx = true, .r11 = true, .memory = true });

                    // Set TEB as FS base
                    asm volatile ("syscall"
                        :
                        : [num] "{rax}" (@as(usize, @backingInt(std.os.linux.SYS.arch_prctl))), // __NR_arch_prctl
                          [arg1] "{rdi}" (@as(usize, 0x1002)), // ARCH_SET_FS
                          [arg2] "{rsi}" (teb.tebAddress()),
                        : .{ .rax = true, .rcx = true, .r11 = true, .memory = true });

                    // Call the game's timer callback
                    const cb = @as(*const fn (u32, u32, usize, usize, usize) callconv(w32cc.WINAPI) void, @ptrFromInt(round.callback));
                    cb(round.id, 0, round.user_data, 0, 0);
                    if (trace.enable_tracing) {
                        if (comptime builtin.target.cpu.arch == .x86) {
                            // Read re-entrancy flag via asm to avoid Zig optimizing away the read
                            // (game-specific absolute addresses, only valid on 32-bit)
                            var flag_val: u32 = undefined;
                            asm volatile ("movl 0x6333dc, %[out]"
                                : [out] "=r" (flag_val),
                                :
                                : .{ .memory = true });
                            var gui_gate: u32 = undefined;
                            var res_ptr: u32 = undefined;
                            var dat_6f22bc: u32 = undefined;
                            asm volatile ("movl 0x75e8c0, %[out]"
                                : [out] "=r" (gui_gate),
                                :
                                : .{ .memory = true });
                            asm volatile ("movl 0xf8f0a0, %[out]"
                                : [out] "=r" (res_ptr),
                                :
                                : .{ .memory = true });
                            asm volatile ("movl 0x6f22bc, %[out]"
                                : [out] "=r" (dat_6f22bc),
                                :
                                : .{ .memory = true });
                            var res_byte0: u8 = 0;
                            if (res_ptr != 0) {
                                res_byte0 = @as(*const u8, @ptrFromInt(res_ptr)).*;
                            }
                            trace.print("WINMM: TimeProc cb (timer {d}) flag={d} gui_gate={d} res_ptr=0x{x} res_byte0=0x{x} dat_6f22bc=0x{x}\n", .{ round.id, flag_val, gui_gate, res_ptr, res_byte0, dat_6f22bc });
                        } else {
                            trace.print("WINMM: TimeProc cb (timer {d})\n", .{round.id});
                        }
                    }

                    // Restore Zig's FS base
                    asm volatile ("syscall"
                        :
                        : [num] "{rax}" (@as(usize, @backingInt(std.os.linux.SYS.arch_prctl))), // __NR_arch_prctl
                          [arg1] "{rdi}" (@as(usize, 0x1002)), // ARCH_SET_FS
                          [arg2] "{rsi}" (saved_fs),
                        : .{ .rax = true, .rcx = true, .r11 = true, .memory = true });
                }
            } else if (comptime builtin.target.cpu.arch == .x86) {
                // x86 (32-bit): Save/restore FS selector for game's TEB
                if (teb.tebFsSelector() != 0) {
                    // Save current Zig FS selector
                    var saved_fs: u16 = undefined;
                    asm volatile ("mov %%fs, %[out]"
                        : [out] "=r" (saved_fs),
                    );

                    // Set FS to TEB selector
                    asm volatile ("mov %[sel], %%fs"
                        :
                        : [sel] "r" (teb.tebFsSelector()),
                    );

                    if (trace.enable_tracing) {
                        trace.print("WINMM: TimeProc (timer {d}) callback=0x{x}\n", .{ round.id, round.callback });
                        // One-shot dump of game function table after 500 ticks
                        const FTDump = struct {
                            var tick: u32 = 0;
                            var dumped: bool = false;
                        };
                        FTDump.tick += 1;
                        if (!FTDump.dumped and FTDump.tick >= 500) {
                            FTDump.dumped = true;
                            // Dump key game state flags
                            const pause_flag = @as(*const u32, @ptrFromInt(0x6333e0)).*;
                            const reentry_guard = @as(*const u32, @ptrFromInt(0x6333dc)).*;
                            const timer_rearm = @as(*const u32, @ptrFromInt(0x6333e4)).*;
                            const tick_counter = @as(*const u32, @ptrFromInt(0x6333cc)).*;
                            const new_game_flag = @as(*const u32, @ptrFromInt(0x6f25a4)).*;
                            const game_state = @as(*const u32, @ptrFromInt(0x6f23f8)).*;
                            const world_flag = @as(*const u32, @ptrFromInt(0x6ed9d4)).*;
                            const init_flag = @as(*const u32, @ptrFromInt(0x6f2358)).*;
                            trace.print("WINMM: Game state dump:\n", .{});
                            trace.print("  DAT_006333e0 (pause)    = {d}\n", .{pause_flag});
                            trace.print("  DAT_006333dc (reentry)  = {d}\n", .{reentry_guard});
                            trace.print("  DAT_006333e4 (rearm)    = {d}\n", .{timer_rearm});
                            trace.print("  DAT_006333cc (tick)     = {d}\n", .{tick_counter});
                            trace.print("  DAT_006f25a4 (new_game) = {d}\n", .{new_game_flag});
                            trace.print("  DAT_006f23f8 (state)    = 0x{x}\n", .{game_state});
                            trace.print("  DAT_006ed9d4 (world)    = {d}\n", .{world_flag});
                            trace.print("  DAT_006f2358 (init)     = {d}\n", .{init_flag});
                            // Resource table state
                            const res_count = @as(*const i32, @ptrFromInt(0x6f2620)).*;
                            trace.print("  DAT_006f2620 (res_cnt)  = {d}\n", .{res_count});
                            // Dump first several resource table entries
                            var ri: usize = 0;
                            while (ri < 8) : (ri += 1) {
                                const res_ptr = @as(*const u32, @ptrFromInt(0x74db40 + ri * 4)).*;
                                if (res_ptr != 0) {
                                    const res_byte0 = @as(*const u8, @ptrFromInt(res_ptr)).*;
                                    trace.print("  res[{d}] ptr=0x{x} type/flags=0x{x}\n", .{ ri, res_ptr, res_byte0 });
                                }
                            }
                            // Check the DAT_006f259c flag that gates rendering
                            const render_gate = @as(*const u32, @ptrFromInt(0x6f259c)).*;
                            trace.print("  DAT_006f259c (render_gate) = {d}\n", .{render_gate});
                            // Overlay table at 0x75f780
                            const overlay_count = @as(*const i32, @ptrFromInt(0x6f229c)).*;
                            const overlay_a0 = @as(*const i32, @ptrFromInt(0x6f22a0)).*;
                            const overlay_a4 = @as(*const i32, @ptrFromInt(0x6f22a4)).*;
                            trace.print("  DAT_006f229c (ovl_cnt)  = {d}\n", .{overlay_count});
                            trace.print("  DAT_006f22a0 (ovl_a0)   = {d}\n", .{overlay_a0});
                            trace.print("  DAT_006f22a4 (ovl_a4)   = {d}\n", .{overlay_a4});
                            {
                                var oi: usize = 0;
                                while (oi < 4) : (oi += 1) {
                                    const ovl_ptr = @as(*const u32, @ptrFromInt(0x75f780 + oi * 8)).*;
                                    const ovl_val = @as(*const u32, @ptrFromInt(0x75f780 + oi * 8 + 4)).*;
                                    if (ovl_ptr != 0) {
                                        trace.print("  ovl[{d}] ptr=0x{x} val=0x{x}\n", .{ oi, ovl_ptr, ovl_val });
                                    }
                                }
                            }
                            // Check tick counter comparison target
                            const tick_target = @as(*const u32, @ptrFromInt(0xa687e4)).*;
                            trace.print("  DAT_00a687e4 (tick_tgt) = {d}\n", .{tick_target});
                            // Key rendering flags
                            const anim_flag = @as(*const u8, @ptrFromInt(0x6f25ac)).*;
                            const render_flag = @as(*const u8, @ptrFromInt(0x633451)).*;
                            const subsys1 = @as(*const u32, @ptrFromInt(0x6f2580)).*;
                            const subsys2 = @as(*const u32, @ptrFromInt(0x6f257c)).*;
                            const subsys3 = @as(*const u32, @ptrFromInt(0x6f2578)).*;
                            trace.print("  DAT_006f25ac (anim)     = {d}\n", .{anim_flag});
                            trace.print("  DAT_00633451 (render)   = {d}\n", .{render_flag});
                            const render_counter = @as(*const i32, @ptrFromInt(0x633b04)).*;
                            const render_mode_50 = @as(*const u8, @ptrFromInt(0x633450)).*;
                            const d3d_check = @as(*const u8, @ptrFromInt(0x631222)).*;
                            trace.print("  DAT_00633b04 (rndr_cnt) = {d}\n", .{render_counter});
                            trace.print("  DAT_00633450 (rndr_mod) = {d}\n", .{render_mode_50});
                            trace.print("  DAT_00631222 (d3d_chk)  = {d}\n", .{d3d_check});
                            trace.print("  DAT_006f2580 (sub1)     = {d}\n", .{subsys1});
                            trace.print("  DAT_006f257c (sub2)     = {d}\n", .{subsys2});
                            trace.print("  DAT_006f2578 (sub3)     = {d}\n", .{subsys3});
                            const overlay_state = @as(*const u32, @ptrFromInt(0x760440)).*;
                            const d3d_extra = @as(*const u32, @ptrFromInt(0x6f0dbc)).*;
                            trace.print("  DAT_00760440 (overlay)  = 0x{x}\n", .{overlay_state});
                            trace.print("  DAT_006f0dbc (d3d_ext)  = 0x{x}\n", .{d3d_extra});
                            const game_tick = @as(*const u32, @ptrFromInt(0x6333cc)).*;
                            const timer_val = @as(*const u32, @ptrFromInt(0xa687e4)).*;
                            const ui_state = @as(*const u32, @ptrFromInt(0x6f259c)).*;
                            trace.print("  DAT_006333cc (tick)     = {d}\n", .{game_tick});
                            trace.print("  DAT_00a687e4 (timer)    = {d}\n", .{timer_val});
                            trace.print("  DAT_006f259c (ui_state) = {d}\n", .{ui_state});
                            const gui_process = @as(*const i32, @ptrFromInt(0x1460ae0)).*;
                            const gui_list1 = @as(*const u32, @ptrFromInt(0xf81160)).*;
                            const gui_list2 = @as(*const u32, @ptrFromInt(0xf81180)).*;
                            trace.print("  DAT_01460ae0 (gui_proc) = {d}\n", .{gui_process});
                            trace.print("  DAT_00f81160 (gui_lst1) = 0x{x}\n", .{gui_list1});
                            trace.print("  DAT_00f81180 (gui_lst2) = 0x{x}\n", .{gui_list2});
                            // Critical gate flags for FUN_00472a50 (sets GUI ready bit)
                            const gui_gate = @as(*const u32, @ptrFromInt(0x75e8c0)).*;
                            const earlyout = @as(*const u32, @ptrFromInt(0x6f22bc)).*;
                            trace.print("  DAT_0075e8c0 (gui_gate) = {d}\n", .{gui_gate});
                            trace.print("  DAT_006f22bc (earlyout) = {d}\n", .{earlyout});
                            const camera_state = @as(*const u32, @ptrFromInt(0x6f2584)).*;
                            const quit_flag = @as(*const u32, @ptrFromInt(0x6f25b4)).*;
                            trace.print("  DAT_006f2584 (camera)   = {d}\n", .{camera_state});
                            trace.print("  DAT_006f25b4 (quit)     = {d}\n", .{quit_flag});
                            // D3D device/scene pointers
                            const d3d_scene = @as(*const u32, @ptrFromInt(0x1467398)).*;
                            const d3d_scene2 = @as(*const u32, @ptrFromInt(0x14673a0)).*;
                            const d3d_scene3 = @as(*const u32, @ptrFromInt(0x14673a8)).*;
                            const scene_data1 = @as(*const u32, @ptrFromInt(0x6f2308)).*;
                            const scene_data2 = @as(*const u32, @ptrFromInt(0x6f230c)).*;
                            trace.print("  DAT_01467398 (d3d_scn)  = 0x{x}\n", .{d3d_scene});
                            trace.print("  DAT_014673a0 (d3d_sc2)  = 0x{x}\n", .{d3d_scene2});
                            trace.print("  DAT_014673a8 (d3d_sc3)  = 0x{x}\n", .{d3d_scene3});
                            trace.print("  DAT_006f2308 (scn_dat1) = 0x{x}\n", .{scene_data1});
                            trace.print("  DAT_006f230c (scn_dat2) = 0x{x}\n", .{scene_data2});
                            const d3d_init_state = @as(*const u8, @ptrFromInt(0x1468410)).*;
                            trace.print("  DAT_01468410 (d3d_init) = 0x{x} ({d})\n", .{ d3d_init_state, d3d_init_state });
                            // Critical rendering pipeline pointers
                            const backbuffer = @as(*const u32, @ptrFromInt(0xfc2dec)).*;
                            const d3d_device_struct = @as(*const u32, @ptrFromInt(0x633448)).*;
                            const primary_surface = @as(*const u32, @ptrFromInt(0xfc2930)).*;
                            const ddraw_obj = @as(*const u32, @ptrFromInt(0x633738)).*;
                            trace.print("  DAT_00fc2dec (backbuf)  = 0x{x}\n", .{backbuffer});
                            trace.print("  DAT_00633448 (d3d_dev)  = 0x{x}\n", .{d3d_device_struct});
                            trace.print("  DAT_00fc2930 (primary)  = 0x{x}\n", .{primary_surface});
                            trace.print("  DAT_00633738 (ddraw)    = 0x{x}\n", .{ddraw_obj});
                            // GUI resource table at 0xf8f0a0
                            trace.print("  GUI resource table (0xf8f0a0):\n", .{});
                            {
                                var gi: usize = 0;
                                while (gi < 4) : (gi += 1) {
                                    const gui_ptr = @as(*const u32, @ptrFromInt(0xf8f0a0 + gi * 4)).*;
                                    if (gui_ptr != 0) {
                                        const gui_byte0 = @as(*const u8, @ptrFromInt(gui_ptr)).*;
                                        trace.print("    gui[{d}] ptr=0x{x} byte0=0x{x} (ready={d})\n", .{ gi, gui_ptr, gui_byte0, gui_byte0 & 4 });
                                    }
                                }
                            }
                            trace.print("WINMM: Function table dump (0xfe7aa0):\n", .{});
                            var addr: usize = 0xfe7aa0;
                            var entry_idx: u32 = 0;
                            while (addr < 0xfe7c20) : (addr += 12) {
                                const func = @as(*const u32, @ptrFromInt(addr)).*;
                                const divisor = @as(*const u32, @ptrFromInt(addr + 4)).*;
                                const flag = @as(*const u32, @ptrFromInt(addr + 8)).*;
                                if (func != 0) {
                                    trace.print("  [{d}] func=0x{x} div={d} flag={d}\n", .{ entry_idx, func, divisor, flag });
                                }
                                entry_idx += 1;
                            }
                        }
                    }

                    const cb = @as(*const fn (u32, u32, usize, usize, usize) callconv(w32cc.WINAPI) void, @ptrFromInt(round.callback));
                    cb(round.id, 0, round.user_data, 0, 0);

                    if (trace.enable_tracing) {
                        trace.print("WINMM: TimeProc returned (timer {d})\n", .{round.id});
                    }

                    // Restore Zig's FS selector
                    asm volatile ("mov %[sel], %%fs"
                        :
                        : [sel] "r" (saved_fs),
                    );
                }
            } else {
                // Other architectures: call without FS setup.
                if (trace.enable_tracing) trace.print("WINMM: firing TimeProc callback 0x{x} (timer {d})\n", .{ round.callback, round.id });
                const cb = @as(*const fn (u32, u32, usize, usize, usize) callconv(w32cc.WINAPI) void, @ptrFromInt(round.callback));
                cb(round.id, 0, round.user_data, 0, 0);
                if (trace.enable_tracing) trace.print("WINMM: TimeProc callback returned (timer {d})\n", .{round.id});
            }
        }

        if (!round.periodic) {
            // Generation-checked deactivate: the slot may have been
            // killed and reissued (generation+1) while the callback ran;
            // the prior unconditional store through the stale slot
            // pointer deactivated the NEW timer this thread never owned.
            mm_timers_mutex.lock();
            if (mm_timers[idx].generation == ctx.generation)
                mm_timers[idx].active.store(false, .release);
            mm_timers_mutex.unlock();
            break;
        }
    }
    // Clear the thread handle this thread was spawned with, so a later
    // reissue of the slot does not detach an already-exited thread and
    // timeKillEvent does not detach a corpse. Only clear when the slot
    // still names this generation's thread: a reissued slot holds the new
    // timer's handle, not ours. This thread's own handle is taken out and
    // detached on the spot: nobody can join it (the slot handle must go
    // null before it can be reissued), and dropping joinable handles
    // outright pins every exited thread's stack for process life, one per
    // one-shot arm/kill cycle.
    if (comptime platform.is_native) {
        mm_timers_mutex.lock();
        if (mm_timers[idx].generation == ctx.generation) {
            if (mm_timers[idx].thread) |own| own.detach();
            mm_timers[idx].thread = null;
        }
        mm_timers_mutex.unlock();
    }
}

/// Implementation status: Partially implemented
pub fn timeSetEvent(uDelay: u32, _: u32, fptc: usize, dwUser: usize, fuEvent: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: timeSetEvent(delay={d}, callback=0x{x}, flags=0x{x})\n", .{ uDelay, fptc, fuEvent });

    const TIME_PERIODIC = 1;

    // The slot scan, the entry store, and the spawn are one critical section:
    // two guest threads arming timers at once would otherwise both pick the
    // same free slot and each spawn a thread for it.
    mm_timers_mutex.lock();
    defer mm_timers_mutex.unlock();

    // Find a free timer slot
    var slot: ?usize = null;
    for (&mm_timers, 0..) |*t, i| {
        if (!t.active.load(.acquire)) {
            slot = i;
            break;
        }
    }
    const idx = slot orelse return 0; // No free slots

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
        .user_data = dwUser,
        .periodic = (fuEvent & TIME_PERIODIC) != 0,
        .generation = generation,
        .thread = if (platform.is_native) null else {},
    };

    // Spawn timer thread (only on native — WASM is single-threaded)
    if (comptime platform.is_native) {
        mm_timers[idx].thread = std.Thread.spawn(.{}, mmTimerThread, .{MmTimerCtx{ .idx = idx, .generation = generation }}) catch |err| {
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
            if (comptime platform.is_native) {
                if (t.thread) |thread| {
                    thread.detach();
                }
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
/// on the first waveOutWrite (mirrors dsound's format_sent).
var waveout_format: struct { rate: u32 = 22050, channels: u16 = 1, bits: u16 = 16 } = .{};
var waveout_format_sent: bool = false;

pub fn waveOutOpen(phwo: usize, _: u32, pwfx: usize, _: usize, _: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("WINMM: waveOutOpen\n", .{});
    // WAVEFORMATEX: nChannels +2, nSamplesPerSec +4, wBitsPerSample +14.
    if (pwfx != 0) {
        const fx = @as([*]u8, @ptrFromInt(pwfx));
        waveout_format.channels = @as(*align(1) u16, @ptrCast(fx + 2)).*;
        waveout_format.rate = @as(*align(1) u32, @ptrCast(fx + 4)).*;
        waveout_format.bits = @as(*align(1) u16, @ptrCast(fx + 14)).*;
        waveout_format_sent = false;
    }
    // Write a fake handle to *phwo
    if (phwo != 0) {
        @as(*align(1) u32, @ptrFromInt(phwo)).* = 0xBEEF0040;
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
        const lp_data = @as(*align(1) u32, @ptrFromInt(pwh)).*;
        const buf_len = @as(*align(1) u32, @ptrFromInt(pwh + 4)).*;
        if (!waveout_format_sent) {
            waveout_format_sent = true;
            renderer.setAudioFormat(waveout_format.rate, waveout_format.channels, waveout_format.bits);
        }
        if (lp_data != 0 and buf_len > 0) {
            const data = @as([*]const u8, @ptrFromInt(trace.addr(lp_data)))[0..buf_len];
            renderer.pushAudio(data);
        }
        // Mark the buffer as done immediately (set WHDR_DONE flag = 0x1)
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(pwh + 16)); // dwFlags offset in WAVEHDR
        flags_ptr.* |= 0x1; // WHDR_DONE
    }
    return 0;
}

/// MMRESULT waveOutPrepareHeader(HWAVEOUT hwo, LPWAVEHDR pwh, UINT cbwh)
/// Implementation status: Partially implemented
pub fn waveOutPrepareHeader(_: u32, pwh: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    // Set WHDR_PREPARED flag
    if (pwh != 0) {
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(pwh + 16));
        flags_ptr.* |= 0x2; // WHDR_PREPARED
    }
    return 0;
}

/// Implementation status: Stub
pub fn stub_waveOutUnprepareHeader(_: u32, pwh: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (pwh != 0) {
        const flags_ptr = @as(*align(1) u32, @ptrFromInt(pwh + 16));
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
        @memset(@as([*]u8, @ptrFromInt(pwoc))[0..cbwoc], 0);
        // wMid = 1, wPid = 1 (generic)
        @as(*align(1) u16, @ptrFromInt(pwoc)).* = 1;
        @as(*align(1) u16, @ptrFromInt(pwoc + 2)).* = 1;
        // szPname = "Zine Audio"
        const name = "Zine Audio";
        @memcpy(@as([*]u8, @ptrFromInt(pwoc + 8))[0..name.len], name);
        // dwFormats - support common formats
        @as(*align(1) u32, @ptrFromInt(pwoc + 40)).* = 0xFFF; // All standard formats
        // wChannels = 2
        @as(*align(1) u16, @ptrFromInt(pwoc + 44)).* = 2;
        // dwSupport
        @as(*align(1) u32, @ptrFromInt(pwoc + 48)).* = 0x0C; // WAVECAPS_VOLUME | WAVECAPS_LRVOLUME
    }
    return 0;
}

/// Implementation status: Stub
pub fn stub_waveOutGetID(_: u32, puDeviceID: usize) callconv(w32cc.WINAPI) u32 {
    if (puDeviceID != 0) {
        @as(*align(1) u32, @ptrFromInt(puDeviceID)).* = 0; // Device ID 0
    }
    return 0;
}

/// MMRESULT midiOutOpen(LPHMIDIOUT phmo, UINT uDeviceID, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen)
/// Implementation status: Partially implemented
pub fn midiOutOpen(phmo: usize, _: u32, _: usize, _: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    if (phmo != 0) {
        @as(*align(1) u32, @ptrFromInt(phmo)).* = 0xBEEF0050;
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
