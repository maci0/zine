const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

pub fn GetKeyboardState(lpKeyState: usize) callconv(w32cc.WINAPI) i32 {
    renderer.pollHostEvents();
    if (lpKeyState != 0) {
        renderer.input_mutex.lock();
        @memcpy(@as([*]u8, @ptrFromInt(trace.addr(lpKeyState)))[0..256], &renderer.keyboard_state);
        renderer.input_mutex.unlock();
    }
    return 1;
}

pub fn GetKeyState(nVirtKey: i32) callconv(w32cc.WINAPI) i16 {
    renderer.pollHostEvents();
    const vk: u8 = @intCast(@as(u32, @bitCast(nVirtKey)) & 0xFF);
    renderer.input_mutex.lock();
    const state: u16 = renderer.keyboard_state[vk];
    renderer.input_mutex.unlock();
    return @bitCast((state & 0x80) << 8 | (state & 1)); // down, toggled
}

pub fn stub_SetCursor(hCursor: usize) callconv(w32cc.WINAPI) usize {
    _ = hCursor;
    return 0x87654321;
}

pub fn GetCursorPos(lpPoint: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPoint != 0) {
        renderer.input_mutex.lock();
        const x, const y = .{ renderer.last_mouse_x, renderer.last_mouse_y };
        renderer.input_mutex.unlock();
        const area = @import("window.zig").clientArea(0); // The frontends report client points.
        @as(*align(1) w32.POINT, @ptrFromInt(trace.addr(lpPoint))).* = .{ .x = area.left +% x, .y = area.top +% y };
    }
    return 1;
}

/// Bitmap-array atomic like `next_dialog_hwnd` in dialog.zig: guest
/// threads set/read capture while web/FLTK handlers read it; a plain
/// usize RMW (read prev, store new) loses the previous value under race.
var capture_hwnd: usize = 0;

pub fn GetCapture() callconv(w32cc.WINAPI) usize {
    return @atomicLoad(usize, &capture_hwnd, .monotonic);
}

pub fn SetCapture(hWnd: usize) callconv(w32cc.WINAPI) usize {
    // xchg: prev-read and store must be one op or two racing SetCapture
    // calls return the same previous hwnd and lose a capture change.
    return @atomicRmw(usize, &capture_hwnd, .Xchg, hWnd, .monotonic);
}

pub fn ReleaseCapture() callconv(w32cc.WINAPI) i32 {
    @atomicStore(usize, &capture_hwnd, 0, .monotonic);
    return 1;
}

const std = @import("std");
const runtime = @import("../../runtime.zig");
const user32 = @import("state.zig");

pub const TimerEntry = struct {
    hwnd: usize,
    id: usize,
    elapse_ms: u32,
    callback: usize, // lpTimerFunc, called by DispatchMessage (0 = none)
    last_fire: i64, // millisecond timestamp of last fire
    active: bool,
};

pub var timers: [16]TimerEntry = @as([16]TimerEntry, @splat(.{ .hwnd = 0, .id = 0, .elapse_ms = 0, .callback = 0, .last_fire = 0, .active = false }));
/// Count of `active` slots, maintained under `timers_mutex` by every writer
/// of `timers`. PeekMessage polls peek/claim on every empty poll; with no
/// timer armed the count lets both return without taking the lock or
/// scanning the table. A stale zero here would silence WM_TIMER entirely,
/// so writers that replace the whole table must restore it too (tests do).
pub var active_timer_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub var timers_mutex: runtime.Mutex = .{};
/// `ensureTimerThread` is a lazy thread spawn. Only the guest thread calls
/// SetTimer today, but the flag gates a one-shot `std.Thread.spawn`, so a
/// second caller would spawn a duplicate dispatcher and both would post
/// WM_TIMER for the same slots. Claim it with a cmpxchg so the spawn happens
/// exactly once regardless of which thread gets there first.
var timer_thread_started: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Io-free millisecond timestamp (safe on the guest thread inside the signal
/// dispatch context — runtime.milliTimestamp uses std.Io which reads TLS).
/// Monotonic clock: timer bookkeeping diffs these values against readings in
/// user32/message.zig, and neither side may step with the wall clock. Both
/// sides read `runtime.monoMilliTimestamp`, whose host fallback is itself
/// Io-free, so the delta is elapsed time on one clock.
fn safeMilliTs() i64 {
    return @import("../../runtime.zig").monoMilliTimestamp();
}

/// Woken when a timer is armed, so the dispatcher re-reads its next due time.
var timer_event: user32.WakeEvent = .{};

/// Spawn the WM_TIMER dispatcher thread on first SetTimer. It sleeps until
/// the next due time, posts WM_TIMER for expired timers, and needs no guest
/// interaction.
/// No-op on WASI, which has no threads; the message pump still expires timers
/// there when the guest pumps messages, so WM_TIMER is delivered either way.
fn ensureTimerThread() void {
    if (comptime @import("builtin").target.os.tag == .wasi) return;
    if (timer_thread_started.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return;
    const thread = std.Thread.spawn(.{}, timerThread, .{}) catch |err| {
        @import("../../log.zig").err("USER32: SetTimer: cannot spawn WM_TIMER dispatcher thread: {t}", .{err});
        timer_thread_started.store(false, .release);
        return;
    };
    thread.detach();
}

/// One claimed (or peeked) timer expiry: the identity a WM_TIMER carries.
pub const DueTimer = struct {
    hwnd: usize,
    id: usize,
    callback: usize,

    fn of(t: TimerEntry) DueTimer {
        return .{ .hwnd = t.hwnd, .id = t.id, .callback = t.callback };
    }

    /// WM_TIMER with the TimerProc in lParam, where DispatchMessage finds it.
    pub fn message(t: DueTimer) user32.MSG {
        return user32.makeMsg(t.hwnd, w32.WM_TIMER, t.id, @bitCast(t.callback));
    }
};

/// Advance `t` past every whole period elapsed by `now`; true when due.
/// Caller holds timers_mutex. Advance by whole periods from the scheduled
/// fire time, not to `now`: a dispatcher delayed by host load (or a virtual
/// clock step) would otherwise permanently shift every later firing by the
/// delay -- repeating fixed 10ms-from-now blocks drift the schedule instead
/// of recomputing per occurrence.
fn advanceDue(t: *TimerEntry, now: i64) bool {
    if (!t.active) return false;
    const elapse: i64 = @intCast(t.elapse_ms);
    const elapsed = now - t.last_fire;
    if (elapsed < elapse) return false;
    const periods: i64 = @divFloor(elapsed, elapse);
    t.last_fire += periods * elapse;
    return true;
}

/// First timer due at `now`, without claiming it (PeekMessageA PM_NOREMOVE).
/// Claims under timers_mutex exactly like the dispatcher thread, so a peek
/// never reports an occurrence another producer is concurrently claiming.
pub fn peekDueTimer(now: i64) ?DueTimer {
    if (active_timer_count.load(.monotonic) == 0) return null;
    timers_mutex.lock();
    defer timers_mutex.unlock();
    for (&timers) |*t| {
        if (!t.active) continue;
        const elapsed = now - t.last_fire;
        if (elapsed >= @as(i64, t.elapse_ms)) return .of(t.*);
    }
    return null;
}

/// Claim the first timer due at `now`: advance it past the elapsed periods
/// and return its identity. One occurrence, one claim -- the dispatcher
/// thread and the message pump share this lock, so the same elapsed period
/// cannot be delivered by both (each used to read last_fire unlocked /
/// advance independently and post a second WM_TIMER for one period).
pub fn claimDueTimer(now: i64) ?DueTimer {
    if (active_timer_count.load(.monotonic) == 0) return null;
    timers_mutex.lock();
    defer timers_mutex.unlock();
    for (&timers) |*t| {
        if (advanceDue(t, now)) return .of(t.*);
    }
    return null;
}

fn timerThread() void {
    while (true) {
        const epoch = timer_event.epoch();
        const now = safeMilliTs();
        // Collect under the lock, post after releasing it. Unlocking per timer
        // and resuming the same walk let SetTimer reuse a slot the scan had
        // already passed (that timer then waits a full extra period) and post
        // a slot twice when KillTimer freed it for a new id mid-pass.
        var due: [timers.len]DueTimer = undefined;
        var due_count: usize = 0;
        // Time to the earliest next expiry; null while no timer is armed.
        var next_ns: ?u64 = null;
        timers_mutex.lock();
        for (&timers) |*t| {
            if (advanceDue(t, now)) {
                due[due_count] = .of(t.*);
                due_count += 1;
            }
            if (t.active) {
                const left_ns = @as(u64, @intCast(t.last_fire + t.elapse_ms - now)) * std.time.ns_per_ms;
                next_ns = @min(next_ns orelse left_ns, left_ns);
            }
        }
        timers_mutex.unlock();
        // Post outside the lock to avoid deadlock if the queue is full.
        for (due[0..due_count]) |t| {
            user32.postMessageTo(t.hwnd, w32.WM_TIMER, t.id, @bitCast(t.callback));
        }
        // Under a virtual clock each pass advances simulated time instead of
        // sleeping, so WM_TIMER fires after a count of passes that does not
        // depend on how fast the host is.
        _ = timer_event.wait(epoch, next_ns, 10 * std.time.ns_per_ms);
    }
}

pub fn SetTimer(hWnd: usize, nIDEvent: usize, uElapse: u32, lpTimerFunc: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: SetTimer(hwnd={x}, id={d}, elapse={d}ms)\n", .{ hWnd, nIDEvent, uElapse });
    ensureTimerThread();
    return armTimer(hWnd, nIDEvent, uElapse, lpTimerFunc);
}

/// Arm or re-arm one timer slot. Returns the timer id, or 0 when every slot is
/// taken: Win32 reports failure with 0, and an id for a timer that was never
/// stored leaves the guest waiting for WM_TIMER messages that cannot arrive.
///
/// The slot scan and the store are one critical section. timerThread walks the
/// same array under timers_mutex and rewrites last_fire, so scanning
/// unlocked both raced on the entries and let the thread observe a half-written
/// TimerEntry (new id paired with the old hwnd) and post a WM_TIMER carrying a
/// mix of two timers' identity.
fn armTimer(hWnd: usize, nIDEvent: usize, uElapse: u32, callback: usize) usize {
    defer timer_event.wake(); // After the unlock: the dispatcher takes the lock.
    timers_mutex.lock();
    defer timers_mutex.unlock();

    // The timer already armed under this id, else a free slot.
    const t = for (&timers) |*t| {
        if (t.active and t.id == nIDEvent and t.hwnd == hWnd) break t;
    } else for (&timers) |*t| {
        if (!t.active) break t;
    } else {
        if (trace.enable_tracing) {
            trace.print("USER32: SetTimer(hwnd={x}, id={d}) failed: all {d} timer slots in use\n", .{ hWnd, nIDEvent, timers.len });
        }
        return 0;
    };
    // A new timer without a window gets an id of its own; the guest's is ignored.
    const id = if (hWnd != 0 or t.active) nIDEvent else (@intFromPtr(t) - @intFromPtr(&timers)) / @sizeOf(TimerEntry) + 0x7F00;
    if (!t.active) _ = active_timer_count.fetchAdd(1, .monotonic);
    t.* = .{
        .hwnd = hWnd,
        .id = id,
        .elapse_ms = if (uElapse < 10) 10 else uElapse, // Win32 minimum is 10ms
        .callback = callback,
        .last_fire = safeMilliTs(),
        .active = true,
    };
    return @max(id, 1); // 0 would report a failure.
}

pub fn KillTimer(hWnd: usize, uIDEvent: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: KillTimer(hwnd={x}, id={d})\n", .{ hWnd, uIDEvent });
    timers_mutex.lock();
    defer timers_mutex.unlock();
    for (&timers) |*t| {
        if (t.active and t.id == uIDEvent and t.hwnd == hWnd) {
            t.active = false;
            _ = active_timer_count.fetchSub(1, .monotonic);
            return 1;
        }
    }
    return 0; // Timer not found
}

/// Deactivate every timer owned by `hWnd`. Real Windows kills a window's
/// timers in DestroyWindow; without this the 16 slots stay active for a
/// dead hwnd and a create/destroy loop exhausts them for the process.
pub fn killTimersForWindow(hWnd: usize) void {
    timers_mutex.lock();
    defer timers_mutex.unlock();
    for (&timers) |*t| {
        if (t.active and t.hwnd == hWnd) {
            t.active = false;
            _ = active_timer_count.fetchSub(1, .monotonic);
        }
    }
}

/// The kinds of input that wait, in both words: what a PeekMessage already saw
/// still counts as new.
pub fn GetQueueStatus(flags: u32) callconv(w32cc.WINAPI) u32 {
    const kinds = @import("message.zig").queuedInput() & flags & 0xFFFF;
    return kinds << 16 | kinds;
}

// Keyboard / cursor / input

pub fn stub_MessageBeep(uType: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: MessageBeep(type=0x{X})\n", .{uType});
    return 1;
}

pub fn stub_GetKeyboardLayout(idThread: u32) callconv(w32cc.WINAPI) usize {
    _ = idThread;
    return 0x04090409; // English US
}

pub fn stub_GetDoubleClickTime() callconv(w32cc.WINAPI) u32 {
    return 500;
}

pub fn stub_GetCaretBlinkTime() callconv(w32cc.WINAPI) u32 {
    return 530;
}

pub fn SetKeyboardState(lpKeyState: usize) callconv(w32cc.WINAPI) i32 {
    if (lpKeyState != 0) {
        renderer.input_mutex.lock();
        @memcpy(&renderer.keyboard_state, @as([*]const u8, @ptrFromInt(trace.addr(lpKeyState)))[0..256]);
        renderer.input_mutex.unlock();
    }
    return 1;
}

pub fn stub_ToAsciiEx(uVirtKey: u32, uScanCode: u32, lpKeyState: usize, lpChar: usize, uFlags: u32, dwhkl: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ uVirtKey, uScanCode, lpKeyState, lpChar, uFlags, dwhkl };
    return 0;
}

/// Between a virtual key, its scan code and its unshifted character; 0 for none.
pub fn MapVirtualKey(uCode: u32, uMapType: u32) callconv(w32cc.WINAPI) u32 {
    const scanOf = @import("../dinput.zig").vkToDIK;
    const vk = std.math.cast(u8, uCode) orelse return 0;
    return switch (uMapType) {
        0 => scanOf(vk) & 0x7F, // MAPVK_VK_TO_VSC
        1, 3 => for (1..256) |key| { // MAPVK_VSC_TO_VK, _EX
            if (vk != 0 and scanOf(key) == vk) break @intCast(key);
        } else 0,
        2 => std.ascii.toUpper(@import("message.zig").charFromVk(vk, false) orelse 0), // MAPVK_VK_TO_CHAR
        else => 0,
    };
}

/// The key that types a character, with 1 in the high byte for Shift; -1 for none.
pub fn VkKeyScanA(ch: u8) callconv(w32cc.WINAPI) i16 {
    for ([_]bool{ false, true }) |shift| for (0..256) |vk| {
        if (@import("message.zig").charFromVk(@intCast(vk), shift) == ch) return @intCast(vk | @as(usize, @intFromBool(shift)) << 8);
    };
    return switch (ch) {
        0x08, 0x09, 0x0D, 0x1B => ch, // Backspace, Tab, Enter, Escape
        else => -1,
    };
}

test "keys map to characters and scan codes and back" {
    try testing.expectEqual([4]i16{ 'A', 'A' | 1 << 8, 0xBF | 1 << 8, -1 }, [4]i16{ VkKeyScanA('a'), VkKeyScanA('A'), VkKeyScanA('?'), VkKeyScanA(0xE9) });
    try testing.expectEqual([4]u32{ 0x1E, 'A', 'A', 0 }, [4]u32{ MapVirtualKey('A', 0), MapVirtualKey(0x1E, 1), MapVirtualKey('A', 2), MapVirtualKey(0x100, 0) });
}

pub fn stub_SetCursorPos(x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    _ = x;
    _ = y;
    return 1;
}

const testing = std.testing;

test "SetTimer reports failure once every slot is taken" {
    timers_mutex.lock();
    const saved = timers;
    const saved_count = active_timer_count.load(.monotonic);
    timers_mutex.unlock();
    defer {
        timers_mutex.lock();
        timers = saved;
        active_timer_count.store(saved_count, .monotonic);
        timers_mutex.unlock();
    }

    for (0..timers.len) |i| {
        try testing.expectEqual(@as(usize, i + 1), armTimer(0x1000 + i, i + 1, 50, 0));
    }
    // No free slot: Win32's failure value, not an id for a timer that will
    // never fire.
    try testing.expectEqual(@as(usize, 0), armTimer(0x2000, 99, 50, 0));
    // An id already in use is re-armed in place even when the table is full.
    try testing.expectEqual(@as(usize, 3), armTimer(0x1002, 3, 50, 0));
}

test "killTimersForWindow frees only that window's slots" {
    timers_mutex.lock();
    const saved = timers;
    const saved_count = active_timer_count.load(.monotonic);
    timers_mutex.unlock();
    defer {
        timers_mutex.lock();
        timers = saved;
        active_timer_count.store(saved_count, .monotonic);
        timers_mutex.unlock();
    }
    _ = armTimer(0xCAFE, 7, 50, 0);
    _ = armTimer(0xBEEF, 8, 50, 0);
    killTimersForWindow(0xCAFE);
    try testing.expectEqual(@as(i32, 0), KillTimer(0xCAFE, 7));
    try testing.expectEqual(@as(i32, 1), KillTimer(0xBEEF, 8));
}

/// Implementation status: Fully implemented (emulates an enhanced US keyboard).
pub fn GetKeyboardType(kind: i32) callconv(w32cc.WINAPI) i32 {
    trace.print("USER32: GetKeyboardType({d})\n", .{kind});
    return switch (kind) {
        0 => 4, // Enhanced 101/102-key keyboard.
        1 => 0, // OEM-independent subtype.
        2 => 12,
        else => blk: {
            @import("../kernel32/error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
            break :blk 0;
        },
    };
}

test "GetKeyboardType reports the emulated keyboard and rejects invalid queries" {
    try testing.expectEqual(@as(i32, 4), GetKeyboardType(0));
    try testing.expectEqual(@as(i32, 0), GetKeyboardType(1));
    try testing.expectEqual(@as(i32, 12), GetKeyboardType(2));
    try testing.expectEqual(@as(i32, 0), GetKeyboardType(-1));
    try testing.expectEqual(@as(u32, 87), @import("../kernel32/error.zig").GetLastError());
}

/// Implementation status: Fully implemented (one emulated US keyboard layout).
pub fn GetKeyboardLayoutList(capacity: i32, layouts: ?[*]u32) callconv(w32cc.WINAPI) i32 {
    trace.print("USER32: GetKeyboardLayoutList({d})\n", .{capacity});
    if (capacity == 0) return 1;
    if (capacity < 0 or layouts == null) {
        @import("../kernel32/error.zig").SetLastError(87);
        return 0;
    }
    layouts.?[0] = @intCast(stub_GetKeyboardLayout(0));
    return 1;
}

test "GetKeyboardLayoutList reports one layout and respects the output capacity" {
    var layouts = [_]u32{ 0, 0xdeadbeef };
    try testing.expectEqual(@as(i32, 1), GetKeyboardLayoutList(0, null));
    try testing.expectEqual(@as(i32, 1), GetKeyboardLayoutList(2, &layouts));
    try testing.expectEqual(@as(u32, 0x04090409), layouts[0]);
    try testing.expectEqual(@as(u32, 0xdeadbeef), layouts[1]);
    try testing.expectEqual(@as(i32, 0), GetKeyboardLayoutList(-1, &layouts));
}

test "peek/claimDueTimer skip the table when no timer is armed" {
    timers_mutex.lock();
    const saved = timers;
    const saved_count = active_timer_count.load(.monotonic);
    timers = @splat(.{ .hwnd = 0, .id = 0, .elapse_ms = 0, .callback = 0, .last_fire = 0, .active = false });
    active_timer_count.store(0, .monotonic);
    timers_mutex.unlock();
    defer {
        timers_mutex.lock();
        timers = saved;
        active_timer_count.store(saved_count, .monotonic);
        timers_mutex.unlock();
    }
    try testing.expect(peekDueTimer(std.math.maxInt(i64)) == null);
    try testing.expect(claimDueTimer(std.math.maxInt(i64)) == null);
    _ = armTimer(0xBEEF, 9, 10, 0);
    try testing.expectEqual(@as(u32, 1), active_timer_count.load(.monotonic));
    try testing.expect(peekDueTimer(runtime.monoMilliTimestamp() + 10_000) != null);
    try testing.expectEqual(@as(i32, 1), KillTimer(0xBEEF, 9));
    try testing.expectEqual(@as(u32, 0), active_timer_count.load(.monotonic));
}

test "SetTimer keeps the TimerProc and names a timer without a window" {
    timers_mutex.lock();
    const saved = timers;
    const saved_count = active_timer_count.load(.monotonic);
    timers = @splat(.{ .hwnd = 0, .id = 0, .elapse_ms = 0, .callback = 0, .last_fire = 0, .active = false });
    active_timer_count.store(0, .monotonic);
    timers_mutex.unlock();
    defer {
        timers_mutex.lock();
        defer timers_mutex.unlock();
        timers = saved;
        active_timer_count.store(saved_count, .monotonic);
    }
    const first = armTimer(0, 0, 10_000, 0x401000);
    const second = armTimer(0, 0, 10_000, 0x402000);
    try testing.expect(first != 0 and second != 0 and first != second);
    try testing.expectEqual(second, armTimer(0, second, 10_000, 0x403000)); // An existing one is replaced.
    const msg = peekDueTimer(runtime.monoMilliTimestamp() + 20_000).?.message();
    try testing.expectEqual(first, @as(usize, @intCast(msg.wParam)));
    try testing.expectEqual(@as(usize, 0x401000), @as(usize, @intCast(msg.lParam)));
    try testing.expectEqual(@as(i32, 1), KillTimer(0, second));
}
