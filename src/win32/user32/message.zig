const std = @import("std");
const toolbar = @import("toolbar.zig");
const gdi_object = @import("../gdi32/object.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const nfd = @import("../../nfd.zig");
const user32 = @import("state.zig");
const hook = @import("hook.zig");
const window = @import("window.zig");
const mdi = @import("mdi.zig");
const dialog = @import("dialog.zig");
const icon = @import("icon.zig");
const rows = @import("rows.zig");
const scroll = @import("scroll.zig");
const spin = @import("spin.zig");
const cursor = @import("cursor.zig");
const clipboard = @import("clipboard.zig");
const tabs = @import("tabs.zig");
const combo_ex = @import("combo_ex.zig");
const date = @import("date.zig");
const hotkey = @import("hotkey.zig");
const edit_control = @import("edit.zig");
const Row = rows.Row;
const controls = @import("../comctl32/controls.zig");
const propsheet = @import("../comctl32/propsheet.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const w32cc = @import("../../calling_convention.zig");
const process = @import("../kernel32/process.zig");
const kernel32_error = @import("../kernel32/error.zig");
const kernel32_sync = @import("../kernel32/sync.zig");

/// The messages a GetMessage or PeekMessage call asks for.
const Filter = struct {
    hwnd: usize = 0,
    min: u32 = 0,
    max: u32 = 0,
    /// For a thread without windows; see `user32.isWindowlessThread`.
    windowless: bool = false,

    fn of(hwnd: usize, min: u32, max: u32) Filter {
        return .{ .hwnd = hwnd, .min = min, .max = max, .windowless = user32.isWindowlessThread(process.GetCurrentThreadId()) };
    }

    fn inRange(filter: Filter, message: u32) bool {
        return (filter.min == 0 and filter.max == 0) or (message >= filter.min and message <= filter.max);
    }

    /// WM_QUIT gets through every filter, a child's message through that of its
    /// parent.
    fn takes(filter: Filter, message: u32, hwnd: usize) bool {
        if (filter.windowless and hwnd != 0) return false;
        if (message == w32.WM_QUIT) return true;
        return filter.inRange(message) and (filter.hwnd == 0 or filter.hwnd == hwnd or window.IsChild(filter.hwnd, hwnd) != 0);
    }
};

pub fn PeekMessageA(lpMsg: *user32.MSG, hWnd: usize, wMsgFilterMin: u32, wMsgFilterMax: u32, wRemoveMsg: u32) callconv(w32cc.WINAPI) i32 {
    const filter: Filter = .of(hWnd, wMsgFilterMin, wMsgFilterMax);
    const removed = (wRemoveMsg & w32.PM_REMOVE) != 0;
    while (true) {
        const found = peekMessage(lpMsg, filter, removed);
        if (found == 0) return 0;
        if (hook.filterMessage(lpMsg, removed)) {
            if (removed) cursor.follow(lpMsg);
            return found;
        }
        // A keystroke the hook discards leaves the queue even after a peek.
        if (!removed) _ = peekMessage(lpMsg, filter, true);
    }
}

fn peekMessage(lpMsg: *user32.MSG, filter: Filter, remove: bool) i32 {
    renderer.pollHostEvents();
    const main_hwnd = user32.activeTargetHwnd();
    {
        user32.pending_command_mutex.lock();
        defer user32.pending_command_mutex.unlock();

        if (!user32.getHasActivated() and filter.takes(w32.WM_ACTIVATE, main_hwnd)) {
            lpMsg.* = user32.makeMsg(main_hwnd, w32.WM_ACTIVATE, w32.WA_ACTIVE, 0);
            if (remove) user32.setHasActivated(true);
            return 1;
        }

        // WM_ACTIVATEAPP tells the app it's now the foreground application.
        // Many fullscreen games (esp. DirectX) skip rendering without this.
        const AA = struct {
            var sent: bool = false;
        };
        if (!AA.sent and filter.takes(w32.WM_ACTIVATEAPP, main_hwnd)) {
            lpMsg.* = user32.makeMsg(main_hwnd, w32.WM_ACTIVATEAPP, 1, 0); // TRUE = app is being activated
            if (remove) AA.sent = true;
            return 1;
        }

        if (user32.pending_command) |cmd_id| {
            const msg = user32.commandMsg(cmd_id);
            if (filter.takes(msg.message, msg.hwnd)) {
                lpMsg.* = msg;
                if (remove) user32.pending_command = null;
                return 1;
            }
        }

        const queue = &user32.pending_messages;
        var at = user32.pending_messages_tail;
        while (at != user32.pending_messages_head) : (at = (at + 1) % queue.len) {
            if (!filter.takes(queue[at].message, queue[at].hwnd)) continue;
            lpMsg.* = queue[at];
            if (!remove) return 1;
            // The ones before it move up into its slot.
            while (at != user32.pending_messages_tail) {
                const before = (at + queue.len - 1) % queue.len;
                queue[at] = queue[before];
                at = before;
            }
            user32.pending_messages_tail = (at + 1) % queue.len;
            noteModifier(lpMsg);
            return 1;
        }

        if (user32.getNeedsPaint() and filter.takes(w32.WM_PAINT, main_hwnd)) {
            lpMsg.* = user32.makeMsg(main_hwnd, w32.WM_PAINT, 0, 0);
            if (!remove) return 1;
            user32.idle_paint.store(false, .release);
            user32.setNeedsPaint(false);
            return 1;
        }
    }

    // Check for expired SetTimer-based timers: WM_TIMER has lowest priority (after WM_PAINT)
    const input = @import("../user32/input.zig");
    // Must pair with input.safeMilliTs(): same (monotonic) clock on both
    // sides of the elapsed-time comparison, or a wall-clock step would make
    // timers fire never or continuously. Claim under timers_mutex, the
    // same lock the dispatcher thread claims with: one elapsed period is
    // one WM_TIMER, whichever producer wins it (PM_NOREMOVE only peeks).
    // Only the message range is looked at: a timer of another window counts.
    if (filter.inRange(w32.WM_TIMER)) {
        const now = runtime.monoMilliTimestamp();
        if (if (remove) input.claimDueTimer(now, filter.windowless) else input.peekDueTimer(now, filter.windowless)) |timer| {
            lpMsg.* = timer.message();
            return 1;
        }
    }

    // Multimedia timer callbacks fire directly from the timer thread
    // (with FS base save/restore for TEB access), so no dispatch here. Without
    // threads they fire now.
    if (comptime @import("builtin").os.tag == .wasi) @import("../../platform.zig").yield();

    // No messages: flush any pending screen updates
    renderer.flushScreenIfDirty();

    // Disable AV suppression once the message loop is idle (init complete)
    const k32_err = @import("../kernel32/error.zig");
    if (k32_err.clearAccessViolationSuppression()) {
        // Trigger a repaint now that initialization is complete
        user32.repaint();
    }

    return 0; // No messages
}

/// The keys Shift, Control and Alt, each held when the guest took its last message. The
/// user can have let go of them since.
pub const Modifiers = packed struct(u8) { shift: bool = false, control: bool = false, alt: bool = false, _: u5 = 0 };
var held_modifiers: std.atomic.Value(u8) = .init(0);

fn noteModifier(msg: *const user32.MSG) void {
    const VK_SHIFT = 0x10;
    if (msg.message < w32.WM_KEYDOWN or msg.message > w32.WM_SYSKEYUP or msg.wParam < VK_SHIFT or msg.wParam > VK_SHIFT + 2) return;
    const bit = @as(u8, 1) << @intCast(msg.wParam - VK_SHIFT);
    if (msg.message == w32.WM_KEYDOWN or msg.message == w32.WM_SYSKEYDOWN) _ = held_modifiers.fetchOr(bit, .monotonic) else _ = held_modifiers.fetchAnd(~bit, .monotonic);
}

pub fn heldModifiers() Modifiers {
    return @bitCast(held_modifiers.load(.monotonic));
}

/// TranslateMessage: converts WM_KEYDOWN/WM_SYSKEYDOWN into WM_CHAR/
/// WM_SYSCHAR using the current keyboard state (US layout).
pub fn TranslateMessage(lpMsg: ?*user32.MSG) callconv(w32cc.WINAPI) i32 {
    const msg = lpMsg orelse return 0;
    if (msg.message == w32.WM_KEYDOWN or msg.message == w32.WM_SYSKEYDOWN) {
        const held = heldModifiers();
        const vk: u8 = @intCast(msg.wParam & 0xFF);
        if (if (held.control and !held.alt) controlChar(vk) else charFromVk(vk, held.shift)) |ch| {
            const char_msg = if (msg.message == w32.WM_SYSKEYDOWN) w32.WM_SYSCHAR else w32.WM_CHAR;
            user32.postMessageNext(@as(usize, msg.hwnd), char_msg, ch, @as(isize, @intCast(@as(i32, @bitCast(msg.lParam)))));
            return 1;
        }
    }
    return 0;
}

/// The control character of a key held with Control.
fn controlChar(vk: u8) ?u8 {
    return switch (vk) {
        'A'...'Z' => vk - '@',
        0x08 => 0x7F, // Backspace
        0x0D => '\n',
        ' ' => ' ',
        0xDB => 0x1B, // [
        0xDC => 0x1C, // \
        0xDD => 0x1D, // ]
        else => null,
    };
}

/// Map a virtual key code to the character it produces (US layout).
pub fn charFromVk(vk: u8, shift: bool) ?u8 {
    switch (vk) {
        0x08, 0x09, 0x0D, 0x1B => return vk, // Backspace, Tab, Enter, Escape
        0x60...0x6B, 0x6D...0x6F => return "0123456789*+ -./"[vk - 0x60], // number pad
        else => {},
    }
    if (vk >= 0x30 and vk <= 0x39) {
        // Digits: unshifted '0'-'9', shifted ")!@#$%^&*("
        const shifted = ")!@#$%^&*(";
        return if (shift) shifted[vk - 0x30] else vk;
    }
    if (vk >= 0x41 and vk <= 0x5A) {
        // A-Z: unshifted lowercase, shifted uppercase
        return if (shift) vk else vk + 32;
    }
    if (vk == 0x20) return ' ';
    const oem_pairs = [_]struct { vk: u8, plain: u8, shifted: u8 }{
        .{ .vk = 0xBA, .plain = ';', .shifted = ':' },
        .{ .vk = 0xBB, .plain = '=', .shifted = '+' },
        .{ .vk = 0xBC, .plain = ',', .shifted = '<' },
        .{ .vk = 0xBD, .plain = '-', .shifted = '_' },
        .{ .vk = 0xBE, .plain = '.', .shifted = '>' },
        .{ .vk = 0xBF, .plain = '/', .shifted = '?' },
        .{ .vk = 0xC0, .plain = '`', .shifted = '~' },
        .{ .vk = 0xDB, .plain = '[', .shifted = '{' },
        .{ .vk = 0xDC, .plain = '\\', .shifted = '|' },
        .{ .vk = 0xDD, .plain = ']', .shifted = '}' },
        .{ .vk = 0xDE, .plain = '\'', .shifted = '"' },
    };
    for (oem_pairs) |p| {
        if (p.vk == vk) return if (shift) p.shifted else p.plain;
    }
    return null;
}

pub fn DispatchMessageA(lpMsg: *user32.MSG) callconv(w32cc.WINAPI) isize {
    {
        const msg = lpMsg;
        if (trace.enable_tracing) trace.print("USER32: DispatchMessageA(hwnd={x} Msg={x}, wParam={x}) edit_hwnd={x}\n", .{ msg.hwnd, msg.message, msg.wParam, user32.getEditHwnd() });

        // Delphi CM_ACTIVATE (0xB000): skip if the main form doesn't exist yet.
        // Dispatching CM_ACTIVATE before Application.CreateForm completes
        // causes a nil reference crash in the WndProc that prevents form creation.
        if (msg.message == 0xB000 and !user32.getMainFormCreated()) {
            return 0;
        }

        // EDIT/RichEdit class: WM_CHAR posted directly to the control hwnd
        // (e.g. PostMessageA(edit, WM_CHAR, ...)). Handled before any
        // WndProc dispatch, mirroring the real edit class wndproc.
        if ((@as(usize, msg.hwnd) == user32.getEditHwnd() or @as(usize, msg.hwnd) == user32.getRichEditHwnd()) and msg.message == 0x0102) {
            renderer.editInsertChar(ansi.byteToCodepoint(@intCast(msg.wParam & 0xFF)));
            return 1;
        }

        // BUTTON class: VK_SPACE / VK_RETURN on a focused button activates it
        // (sends WM_COMMAND(BN_CLICKED) to the parent), like the real button
        // class wndproc.
        if (msg.message == 0x0100 or msg.message == 0x0104) { // WM_KEYDOWN / WM_SYSKEYDOWN
            const hwnd = @as(usize, msg.hwnd);
            const vk = msg.wParam & 0xFF;
            if ((vk == 0x20 or vk == 0x0D) and hwnd != user32.getEditHwnd()) {
                if (isButton(hwnd)) if (user32.snapshotWindowInfo(hwnd)) |info| {
                    notifyButtonParent(hwnd, info.ctrl_id);
                    return 1;
                };
            }
        }

        if (user32.callTimerProc(msg.*) or takeNotice(msg)) return 0;
        mdi.clicked(msg);

        const target = inputTarget(msg) orelse
            return controlProc(msg.hwnd, msg.message, msg.wParam, @as(i32, @bitCast(msg.lParam)), false);

        // Look up per-hwnd WndProc first (for dialogs), then fall back to global
        const wndproc_addr = user32.windowProcOf(target.hwnd);

        if (wndproc_addr != 0) {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(wndproc_addr, target.hwnd, msg.message, msg.wParam, target.lParam, &err_flag);
        }
        return propsheet.handle(target.hwnd, msg.message, msg.wParam, target.lParam) orelse 0;
    }
    return 0;
}

const InputTarget = struct { hwnd: usize, lParam: i32 };

/// The window whose procedure gets a message; null when a system control handles it
/// itself. The frontend's widget has had the input of such a control, which goes on to
/// the main window for programs that never ask which of their windows has the focus.
fn inputTarget(msg: *const user32.MSG) ?InputTarget {
    const param: i32 = @bitCast(msg.lParam);
    const is_input = switch (msg.message) {
        0x0100...0x0109, 0x0200...0x020A => true,
        else => false,
    };
    if (user32.getWndProc(msg.hwnd) != null) return .{ .hwnd = msg.hwnd, .lParam = param };
    // The text editor has no control class; its input goes on with its own handle.
    if (!hasControlClass(msg.hwnd)) return if (!is_input and window.isEditHwnd(msg.hwnd)) null else .{ .hwnd = msg.hwnd, .lParam = param };
    if (isStatic(msg.hwnd)) return null; // It asked for the mouse.
    const main_hwnd = user32.activeTargetHwnd();
    return switch (msg.message) {
        // Keys; WM_MOUSEWHEEL in screen coordinates.
        0x0100...0x0109, 0x020A => if (msg.message != 0x020A and renderer.placesControls() and hasKeyNotice(msg.hwnd)) null else .{ .hwnd = main_hwnd, .lParam = param },
        w32.WM_RBUTTONDOWN, w32.WM_RBUTTONUP => null, // see `asksContextMenu`
        0x0200...0x0203, 0x0206...0x0209 => {
            const by = window.MapWindowPoints(msg.hwnd, main_hwnd, 0, 0);
            const x, const y = .{ @as(i16, @truncate(param)) +% @as(i16, @truncate(by)), @as(i16, @truncate(param >> 16)) +% @as(i16, @truncate(by >> 16)) };
            return .{ .hwnd = main_hwnd, .lParam = @as(i32, y) << 16 | @as(u16, @bitCast(x)) };
        },
        else => null,
    };
}

test "the input of a system control goes on to the main window, in its coordinates" {
    const saved = .{ user32.window_info_table, user32.window_info_count, user32.getGlobalHwnd() };
    defer {
        user32.window_info_table, user32.window_info_count, _ = saved;
        user32.setGlobalHwnd(saved[2]);
    }
    const main_hwnd, const control = .{ 0xB310, 0xB311 };
    user32.setGlobalHwnd(main_hwnd);
    user32.window_info_table[0] = .{ .hwnd = main_hwnd, .parent = 0, .style = @bitCast(user32.WS_VISIBLE) };
    user32.window_info_table[1] = .{ .hwnd = control, .parent = main_hwnd, .style = @bitCast(w32.WS_CHILD), .rect = .{ .left = 10, .top = 20, .right = 60, .bottom = 40 } };
    user32.window_info_count = 2;
    setControlClass(control, "msctls_trackbar32");
    defer releaseControlState(control);
    const at = struct {
        fn at(x: i16, y: i16) i32 {
            return @as(i32, y) << 16 | @as(u16, @bitCast(x));
        }
    }.at;
    const cases = [_]struct { u32, i32, ?i32 }{
        .{ w32.WM_KEYDOWN, 0x1480001, 0x1480001 },
        .{ 0x0201, at(3, 4), at(13, 24) },
        .{ 0x0200, at(-12, -4), at(-2, 16) },
        .{ 0x020A, at(3, 4), at(3, 4) },
        .{ w32.WM_SIZE, 0, null },
    };
    for (cases) |case| {
        const msg = user32.makeMsg(control, case[0], 0, case[1]);
        const target = inputTarget(&msg);
        try testing.expectEqual(case[2], if (target) |to| to.lParam else null);
        if (target) |to| try testing.expectEqual(main_hwnd, to.hwnd);
    }
    const own = user32.makeMsg(main_hwnd, 0x0201, 0, at(3, 4));
    try testing.expectEqual(InputTarget{ .hwnd = main_hwnd, .lParam = at(3, 4) }, inputTarget(&own).?);
}

test "a key held with Control gives its control character, ahead of what waits" {
    const saved = held_modifiers.load(.monotonic);
    defer held_modifiers.store(saved, .monotonic);
    const hwnd = 0xB312;
    held_modifiers.store(@bitCast(Modifiers{ .control = true }), .monotonic);
    user32.postMessageTo(hwnd, w32.WM_KEYUP, 'A', 0);
    var key = user32.makeMsg(hwnd, w32.WM_KEYDOWN, 'A', 0x1E0001);
    try testing.expectEqual(1, TranslateMessage(&key));
    key.wParam = '1';
    try testing.expectEqual(0, TranslateMessage(&key));
    var next: user32.MSG = undefined;
    for ([_][2]usize{ .{ w32.WM_CHAR, 1 }, .{ w32.WM_KEYUP, 'A' } }) |want| {
        try testing.expectEqual(1, PeekMessageA(&next, hwnd, 0, 0, w32.PM_REMOVE));
        try testing.expectEqual(want, [2]usize{ next.message, next.wParam });
    }
}

test "a control keeps the font it is given, and one of a template has the dialog's" {
    const hwnd = 0xB313;
    setControlClass(hwnd, "Button");
    defer {
        releaseControlState(hwnd);
        user32.removeWindowInfo(hwnd);
    }
    user32.getWindowInfo(hwnd).?.* = .{ .hwnd = hwnd, .parent = 0, .style = @bitCast(w32.WS_CHILD) };
    try testing.expectEqual(0, controlProc(hwnd, WM_GETFONT, 0, 0, false));
    user32.updateWindowInfo(hwnd, .template, true);
    try testing.expectEqual(@as(isize, @bitCast(gdi_object.GetStockObject(DEFAULT_GUI_FONT))), controlProc(hwnd, WM_GETFONT, 0, 0, false));
    try testing.expectEqual(0, controlProc(hwnd, WM_SETFONT, 0x1234, 0, false));
    try testing.expectEqual(0x1234, controlProc(hwnd, WM_GETFONT, 0, 0, false));
}

/// What an empty GetMessageA pass charges the virtual clock under simulation,
/// and how long it sleeps on hosts whose queue wait cannot block.
const idle_poll_ns: u64 = std.time.ns_per_ms;
/// Idle time after which an empty GetMessageA returns a synthetic WM_PAINT.
const paint_interval_ns: u64 = 16 * idle_poll_ns;

pub fn GetMessageA(lpMsg: *user32.MSG, hWnd: usize, wMsgFilterMin: u32, wMsgFilterMax: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: GetMessageA called\n", .{});
    var waited_ns: u64 = 0;
    while (true) {
        const epoch = user32.queue_event.current();
        const result = PeekMessageA(lpMsg, hWnd, wMsgFilterMin, wMsgFilterMax, w32.PM_REMOVE);
        if (result != 0) {
            // GetMessage returns 0 when it retrieves WM_QUIT, which ends the
            // app's `while (GetMessage(...) > 0)` loop.
            if (lpMsg.message == w32.WM_QUIT) {
                if (trace.enable_tracing) trace.print("USER32: GetMessageA -> WM_QUIT, returning 0\n", .{});
                return 0;
            }
            if (trace.enable_tracing) {
                const msg = lpMsg;
                trace.print("USER32: GetMessageA returning msg={x}\n", .{msg.message});
            }
            return result;
        }

        // After an idle period of paint_interval_ns, generate a synthetic
        // WM_PAINT to keep the game's main message loop alive. Many games
        // expect GetMessage to return periodically even when no real messages
        // are pending. The wait is charged to the virtual clock when one is
        // installed, so a replay reaches the synthetic paint after the same
        // guest time and not after the same number of host iterations.
        if (waited_ns >= paint_interval_ns) {
            waited_ns = 0;
            // The games that need it draw into one window. Where child windows
            // paint, each of these would paint them all again.
            if (window.hasPaintingChild()) continue;
            const filter: Filter = .of(hWnd, wMsgFilterMin, wMsgFilterMax);
            const paint_hwnd = user32.activeTargetHwnd();
            if (!filter.takes(w32.WM_PAINT, paint_hwnd)) continue;
            user32.idle_paint.store(true, .release);
            lpMsg.* = user32.makeMsg(paint_hwnd, w32.WM_PAINT, 0, 0);
            return 1;
        }

        cursor.settle();
        // Flush any pending screen updates while idle
        renderer.flushScreenIfDirty();
        // Due timers wake this through the dispatcher thread's post.
        waited_ns += user32.queue_event.idle(epoch, paint_interval_ns - waited_ns, idle_poll_ns);
    }
}

pub fn PostMessageA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: PostMessageA(hwnd={x}, Msg={x})\n", .{ hWnd, Msg });

    if (user32.tryPostMessage(if (hWnd == 0) user32.getGlobalHwnd() else hWnd, Msg, wParam, lParam)) return 1;
    kernel32_error.SetLastError(1816); // ERROR_NOT_ENOUGH_QUOTA
    return 0;
}

pub fn PostQuitMessage(nExitCode: i32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("USER32: PostQuitMessage({d})\n", .{nExitCode});
    // Queue WM_QUIT in the message queue to allow cleanup
    user32.postMessageTo(user32.getGlobalHwnd(), w32.WM_QUIT, @as(u32, @bitCast(nExitCode)), 0);
}

pub fn SendMessageA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return sendMessage("SendMessageA", hWnd, Msg, wParam, lParam, false);
}

pub fn SendMessageW(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return sendMessage("SendMessageW", hWnd, Msg, wParam, lParam, true);
}

/// `wide` is the caller's character set. It decides how the built-in controls
/// read and write the strings a message points at; a guest WndProc gets the
/// parameters unchanged.
fn sendMessage(comptime api: []const u8, hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) isize {
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "(hwnd={x}, Msg={x}, wParam={x})\n", .{ hWnd, Msg, wParam });

    const browse = @import("../shell32/browse.zig");
    if (hWnd == browse.dialog_hwnd) return browse.dialogMessage(Msg, wParam, lParam);
    const is_edit = window.isEditHwnd(hWnd);
    // Window text goes through the SetWindowText/GetWindowText stores: main
    // window title, dialog children, edit buffer, ListBox/ComboBox selection
    // and per-hwnd text.
    switch (Msg) {
        0x000C => if (lParam != 0) return window.setGuestWindowText("WM_SETTEXT", hWnd, @bitCast(lParam), wide), // WM_SETTEXT
        0x000D => return if (lParam == 0 or wParam == 0) 0 else getWindowText(hWnd, @bitCast(lParam), std.math.lossyCast(i32, wParam), wide), // WM_GETTEXT
        0x000E => if (is_edit) return getWindowText(hWnd, 0, 0, wide), // WM_GETTEXTLENGTH
        else => {},
    }

    // EDIT / RichEdit control class behavior (built-in, like the real edit
    // wndproc). RichEdit is an EDIT superset: same text machinery, plus the
    // RichEdit 2.0 EM_* messages (WM_USER + n, per the MSVC6 richedit.h).
    if (is_edit) {
        if (handleEditMsg(Msg, wParam, lParam, wide)) |r| return r;
    }

    // BUTTON class: checkbox/radio state (BM_*) and simulated clicks.
    if (isButton(hWnd)) {
        {
            const bs = buttonStateAlloc(hWnd) orelse return 0;
            switch (Msg) {
                0x00F0 => return @intCast(bs.checked), // BM_GETCHECK
                0x00F1 => { // BM_SETCHECK
                    const want: u32 = @truncate(wParam & 3); // BST_*
                    _ = setButtonChecked(hWnd, want);
                    renderer.updateControlChecked(controlIdOf(hWnd), want != 0);
                    return 1;
                },
                0x00F2 => return @intCast(bs.state), // BM_GETSTATE
                0x00F3 => { // BM_SETSTATE (BST_PUSHED = 4)
                    control_state_mutex.lock();
                    defer control_state_mutex.unlock();
                    if (button_states.find(hWnd)) |live|
                        live.state = (live.state & ~@as(u32, 4)) | (if (wParam != 0) @as(u32, 4) else 0);
                    return 1;
                },
                0x00F4 => { // BM_SETSTYLE
                    const old: u32 = @bitCast(window.stub_GetWindowLongA(hWnd, w32.GWL_STYLE));
                    const new = (old & 0xFFFF0000) | @as(u32, @truncate(wParam & 0xFFFF));
                    _ = window.stub_SetWindowLongA(hWnd, w32.GWL_STYLE, @bitCast(new));
                    return 0;
                },
                0x00F6 => return if (user32.snapshotWindowInfo(hWnd)) |info| @bitCast(info.picture) else 0, // BM_GETIMAGE
                0x00F7 => return @bitCast(icon.setPicture(hWnd, @as(u32, @truncate(@as(usize, @bitCast(lParam)))))), // BM_SETIMAGE
                0x1602 => { // BCM_SETIMAGELIST: BUTTON_IMAGELIST starts with the list
                    if (lParam == 0) return 0;
                    const list: *align(1) const u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    _ = icon.setPicture(hWnd, list.*);
                    return 1;
                },
                0x00F5 => { // BM_CLICK: toggle auto checkboxes/radios, notify parent
                    const after = applyAutoButtonClickLocked(hWnd);
                    const bs_type = buttonTypeOf(hWnd);
                    if (after) |a| {
                        if (bs_type == 9) uncheckRadioGroup(hWnd);
                        if (bs_type == 3 or bs_type == 9)
                            renderer.updateControlChecked(controlIdOf(hWnd), a.checked != 0);
                    }
                    notifyButtonParent(hWnd, if (user32.snapshotWindowInfo(hWnd)) |info| info.ctrl_id else 0);
                    return 1;
                },
                else => {},
            }
        }
    }

    // Try per-hwnd WndProc first (for dialogs, child controls)
    if (user32.getWndProc(hWnd)) |proc_addr| {
        var err_flag: u32 = 0;
        const answer = user32.callWndProcSafe(proc_addr, hWnd, Msg, wParam, lParam, &err_flag);
        if (answer != 0 or !dialog.wasDialog(hWnd)) return answer;
        if (Msg == WM_GETFONT) return @bitCast(gdi_object.GetStockObject(DEFAULT_GUI_FONT));
        return dialog.defaultButton(hWnd, Msg, wParam) orelse answer;
    }

    if (propsheet.handle(hWnd, Msg, wParam, lParam)) |answer| return answer;

    // Fall back to global WndProc only for the main window / dialog hwnd
    if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
        const wndproc = user32.getGlobalWndproc();
        if (wndproc != 0) {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(wndproc, hWnd, Msg, wParam, lParam, &err_flag);
        }
    }

    return controlProc(hWnd, Msg, wParam, lParam, wide);
}

const WM_SETFONT = 0x0030;
const WM_GETFONT = 0x0031;
const DEFAULT_GUI_FONT = 17;

/// The font a control was given. Those of a dialog template have that of the dialog.
fn fontOf(hwnd: usize) usize {
    const info = user32.snapshotWindowInfo(hwnd) orelse return 0;
    return if (info.font == 0 and info.template) gdi_object.GetStockObject(DEFAULT_GUI_FONT) else info.font;
}

/// What a system control does with a message.
pub fn controlProc(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) isize {
    if (mdi.handle(hWnd, Msg, wParam, lParam, wide)) |answer| return answer;
    switch (Msg) {
        // WM_SETTEXT, WM_GETTEXT, WM_GETTEXTLENGTH, WM_PAINT, WM_CLOSE, WM_SETCURSOR, WM_NCHITTEST, WM_SYSCOMMAND
        0x000C, 0x000D, 0x000E, 0x000F, 0x0010, 0x0020, 0x0084, 0x0112 => return if (wide) window.DefWindowProcW(hWnd, Msg, wParam, lParam) else window.stub_DefWindowProcA(hWnd, Msg, wParam, lParam),
        else => {},
    }
    // A typed character is already in the text of the editor.
    if (Msg != 0x0102 and window.isEditHwnd(hWnd)) if (handleEditMsg(Msg, wParam, lParam, wide)) |answer| return answer;
    if (Msg == WM_SETFONT) {
        user32.updateWindowInfo(hWnd, .font, wParam);
        window.applyFont(hWnd);
        return 0;
    }
    if (Msg == WM_GETFONT) return @bitCast(fontOf(hWnd));
    if (Msg == 0x0087) return dialogCode(hWnd); // WM_GETDLGCODE
    if (Msg == w32.WM_SIZE and isStatusBar(hWnd)) window.dockStatusBar(hWnd);
    if (toolbar.handle(hWnd, Msg, wParam, lParam)) |result| return result;
    if (asksContextMenu(hWnd, Msg, wParam, lParam)) return 0;
    if (Msg == w32.WM_KEYDOWN and hasKeyNotice(hWnd)) return keyNotice(hWnd, wParam);

    var name_buf: [max_control_class_len]u8 = undefined;
    if (Msg >= 0x0170 and Msg <= 0x0173 and std.ascii.eqlIgnoreCase(copyControlClass(hWnd, &name_buf) orelse "", "Static")) {
        const handle = switch (Msg) {
            0x0170 => icon.setPicture(hWnd, wParam), // STM_SETICON
            0x0172 => icon.setPicture(hWnd, @as(u32, @truncate(@as(usize, @bitCast(lParam))))), // STM_SETIMAGE
            else => if (user32.snapshotWindowInfo(hWnd)) |info| info.picture else 0, // STM_GETICON, STM_GETIMAGE
        };
        return @as(i32, @bitCast(@as(u32, @truncate(handle))));
    }

    // WM_LBUTTONDOWN, WM_LBUTTONDBLCLK: STN_CLICKED and STN_DBLCLK of one with SS_NOTIFY
    if ((Msg == 0x0201 or Msg == 0x0203) and isStatic(hWnd)) if (user32.snapshotWindowInfo(hWnd)) |info| {
        const code: u32 = if (Msg == 0x0203) 1 else 0;
        if (@as(u32, @bitCast(info.style)) & 0x100 != 0) _ = SendMessageA(info.parent, w32.WM_COMMAND, code << 16 | (@as(u32, @bitCast(info.ctrl_id)) & 0xFFFF), @as(i32, @bitCast(@as(u32, @truncate(hWnd)))));
        return 0;
    };

    if (edit_control.handle(combo_ex.textHolder(hWnd), Msg, wParam, lParam, wide)) |result| return result;

    // ListBox messages (LB_*)
    if (handleListBoxMsg(hWnd, Msg, wParam, lParam, wide)) |lb_result| {
        return lb_result;
    }

    // Common control messages: return sensible defaults
    return handleCommonControlMsg(hWnd, Msg, wParam, lParam);
}

/// WM_GETDLGCODE: what a control wants from the dialog manager, and which kind of
/// button it is. MFC finds the radio buttons of a group by it.
fn dialogCode(hWnd: usize) isize {
    var buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &buf) orelse return 0;
    const style: u32 = if (user32.snapshotWindowInfo(hWnd)) |info| @bitCast(info.style) else 0;
    const codes = [_]struct { []const u8, u16 }{
        .{ "Static", 0x100 }, // DLGC_STATIC
        .{ "Edit", 0x89 }, // DLGC_HASSETSEL, WANTCHARS, WANTARROWS
        .{ "RichEdit20A", 0x8D },
        .{ "RichEdit20W", 0x8D },
        .{ "ListBox", 0x81 },
        .{ "ComboBox", 0x81 },
        .{ "SysListView32", 0x81 },
        .{ "SysTreeView32", 0x81 },
        .{ "SysTabControl32", 0x01 },
        .{ "msctls_trackbar32", 0x01 },
    };
    if (std.ascii.eqlIgnoreCase(class, "Button")) return switch (style & 0xF) {
        1 => 0x2010, // BS_DEFPUSHBUTTON: DLGC_BUTTON, DEFPUSHBUTTON
        2, 3, 5, 6 => 0x2000, // check boxes
        4, 9 => 0x2040, // DLGC_RADIOBUTTON
        7 => 0x100, // BS_GROUPBOX
        else => 0x2020, // DLGC_UNDEFPUSHBUTTON
    };
    for (codes) |entry| if (std.ascii.eqlIgnoreCase(class, entry[0])) {
        return entry[1] | @as(isize, if (entry[1] == 0x89 and style & 4 != 0) 4 else 0); // ES_MULTILINE: DLGC_WANTALLKEYS
    };
    return 0;
}

pub fn getWindowText(hWnd: usize, dst: usize, max: i32, wide: bool) i32 {
    return if (wide) window.getWindowText(hWnd, dst, max, window.copyTextW) else window.getWindowText(hWnd, dst, max, window.copyTextA);
}

/// Shared EDIT / RichEdit wndproc. RichEdit is an EDIT superset: the classic
/// EM_* (0x00B0+) work identically, plus the RichEdit 2.0 messages at
/// WM_USER + n (per the MSVC6 richedit.h). The text itself lives in the
/// renderer's shared edit buffer, synced to the frontend textarea.
fn handleEditMsg(Msg: u32, wParam: usize, lParam: isize, wide: bool) ?isize {
    // EM_* selection/length indexes are in code points (the CP1252 byte
    // count of a guest string, and the code-point count of the UTF-8 edit
    // buffer, agree one-to-one); byte offsets are used only inside the
    // buffer itself. See text_utils.byteOffsetOfCodepoint.
    const text = renderer.copyEditText(runtime.gpa());
    defer if (text.len > 0) runtime.gpa().free(text);
    const text_len: i32 = @intCast(text_utils.utf8CodepointCount(text));
    const WM_USER: u32 = 0x0400;

    switch (Msg) {
        0x0102 => { // WM_CHAR: insert character at the caret
            renderer.editInsertChar(if (wide) @as(u16, @truncate(wParam)) else ansi.byteToCodepoint(@truncate(wParam)));
            const new_len: i32 = blk: {
                const owned = renderer.copyEditText(runtime.gpa());
                defer if (owned.len > 0) runtime.gpa().free(owned);
                break :blk @intCast(text_utils.utf8CodepointCount(owned));
            };
            user32.setEditSelStart(new_len);
            user32.setEditSelEnd(new_len);
            return 1;
        },
        0x000C => { // WM_SETTEXT with no string: empties the control
            renderer.setEditTextFromSlice("");
            renderer.setEditText("");
            return 1;
        },
        0x00B0 => { // EM_GETSEL: write (start, end), wParam=start*, lParam=end*
            if (wParam != 0) {
                @as(*align(1) u32, @ptrFromInt(trace.addr(wParam))).* =
                    @bitCast(@as(u32, @intCast(user32.getEditSelStart())));
            }
            if (lParam != 0) {
                @as(*align(1) u32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* =
                    @bitCast(@as(u32, @intCast(user32.getEditSelEnd())));
            }
            // Both ends again as 16-bit halves, or -1 when they do not fit.
            const start: u32 = @intCast(user32.getEditSelStart());
            const end: u32 = @intCast(user32.getEditSelEnd());
            return if (start | end > 0xFFFF) -1 else @as(i32, @bitCast(end << 16 | start));
        },
        0x00B1 => { // EM_SETSEL: wParam=start, lParam=end (-1 = end of text)
            editSetSel(editClampSel(@as(i32, @bitCast(@as(u32, @intCast(wParam)))), text_len), editClampSel(@as(i32, @bitCast(@as(u32, @intCast(lParam)))), text_len));
            return 1;
        },
        0x00B8 => return @intFromBool(renderer.edit_modified.load(.acquire)), // EM_GETMODIFY
        0x00B9 => { // EM_SETMODIFY
            renderer.edit_modified.store(wParam != 0, .release);
            return 0;
        },
        0x00BC => { // EM_SETHANDLE: a LocalAlloc block with the text, or none
            user32.edit_text_handle.store(wParam, .release);
            const given = if (wParam == 0) null else user32.dupGuestText(runtime.gpa(), wParam, wide);
            defer if (given) |str| runtime.gpa().free(str);
            renderer.setEditTextFromSlice(given orelse "");
            renderer.setEditText(given orelse "");
            editSetSel(0, 0);
            return 0;
        },
        0x00BD => return @bitCast(editTextHandle(text, wide)), // EM_GETHANDLE
        0x00C2 => { // EM_REPLACESEL: replace [sel_start, sel_end) (code points) with lParam string
            // Converted to the buffer's UTF-8 like WM_SETTEXT.
            const str = user32.dupGuestText(runtime.gpa(), @bitCast(lParam), wide) orelse return 1;
            defer runtime.gpa().free(str);
            replaceEditSelection(text, str);
            if (wParam != 0) renderer.edit_undoable.store(true, .release);
            return 1;
        },
        0x00C5 => return 1, // EM_LIMITTEXT: accepted (limit not enforced)
        0x00C6 => return @intFromBool(renderer.edit_undoable.load(.acquire)), // EM_CANUNDO
        0x00C7, 0x0304 => { // EM_UNDO, WM_UNDO
            renderer.editCommand(0, .undo);
            return 1;
        },
        0x00CD => { // EM_EMPTYUNDOBUFFER
            renderer.edit_undoable.store(false, .release);
            return 0;
        },
        0x0302 => { // WM_PASTE
            renderer.editCommand(0, .paste);
            return 0;
        },
        0x0300, 0x0303 => { // WM_CUT, WM_CLEAR
            const selection = editRange(text, text_len, user32.getEditSelStart(), user32.getEditSelEnd());
            if (selection.len == 0) return 0;
            if (Msg == 0x0300) clipboard.setText(selection);
            replaceEditSelection(text, "");
            return 0;
        },
        0x00CF => return 1, // EM_SETREADONLY: accepted
        0x00D5 => return 0x7FFFFFFE, // EM_GETLIMITTEXT
        0x0301 => { // WM_COPY: selection → clipboard (CF_TEXT)
            const selection = editRange(text, text_len, user32.getEditSelStart(), user32.getEditSelEnd());
            if (selection.len > 0) clipboard.setText(selection);
            return 1;
        },
        WM_USER + 52 => { // EM_EXGETSEL: lParam = CHARRANGE* {cpMin, cpMax}
            if (lParam != 0) {
                const cr: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                @as(*align(1) i32, @ptrCast(cr + 0)).* = user32.getEditSelStart();
                @as(*align(1) i32, @ptrCast(cr + 4)).* = user32.getEditSelEnd();
            }
            return 0;
        },
        WM_USER + 55 => { // EM_EXSETSEL: lParam = CHARRANGE*
            if (lParam != 0) {
                const cr: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const cp_min = @as(*align(1) const i32, @ptrCast(cr + 0)).*;
                const cp_max = @as(*align(1) const i32, @ptrCast(cr + 4)).*;
                const start = editClampSel(cp_min, text_len);
                const end = editClampSel(cp_max, text_len);
                editSetSel(start, end);
                return start;
            }
            return 0;
        },
        WM_USER + 58 => { // EM_GETCHARFORMAT: fill CHARFORMAT at lParam
            if (lParam != 0) {
                const cf: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                @as(*align(1) u32, @ptrCast(cf + 0)).* = 58; // cbSize
                // dwMask: CFM_FACE|CFM_SIZE|CFM_COLOR|CFM_BOLD|CFM_ITALIC
                @as(*align(1) u32, @ptrCast(cf + 4)).* = 0xE0000003;
                @as(*align(1) u32, @ptrCast(cf + 8)).* = 0; // dwEffects
                @as(*align(1) i32, @ptrCast(cf + 12)).* = 200; // yHeight (10pt * 20)
                @as(*align(1) i32, @ptrCast(cf + 16)).* = 0; // yOffset
                @as(*align(1) u32, @ptrCast(cf + 20)).* = 0; // crTextColor (black)
                @as(*align(1) u8, @ptrCast(cf + 24)).* = 0; // bCharSet (ANSI)
                @as(*align(1) u8, @ptrCast(cf + 25)).* = 0x31; // bPitchAndFamily (FF_SWISS | VARIABLE_PITCH)
                const face = cf + 26;
                @memcpy(face[0.."MS Sans Serif".len], "MS Sans Serif");
                face["MS Sans Serif".len] = 0;
            }
            return 1;
        },
        // EM_GETSELTEXT: copy selected text to lParam
        WM_USER + 62 => return copyRangeToGuest(editRange(text, text_len, user32.getEditSelStart(), user32.getEditSelEnd()), @bitCast(lParam), wide),
        WM_USER + 67 => return 1, // EM_SETBKGNDCOLOR: accepted
        WM_USER + 68 => return 1, // EM_SETCHARFORMAT: accepted
        WM_USER + 75 => { // EM_GETTEXTRANGE: lParam = TEXTRANGEA* {CHARRANGE chrg; LPSTR lpstrText}
            if (lParam != 0) {
                const tr: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const cp_min = @as(*align(1) const i32, @ptrCast(tr + 0)).*;
                const cp_max = @as(*align(1) const i32, @ptrCast(tr + 4)).*;
                const dst_ptr = @as(*align(1) const u32, @ptrCast(tr + 8)).*;
                return copyRangeToGuest(editRange(text, text_len, cp_min, cp_max), dst_ptr, wide);
            }
            return 0;
        },
        WM_USER + 89 => return 1, // EM_SETTEXTMODE: accepted
        WM_USER + 90 => return 1, // EM_GETTEXTMODE: TM_PLAINTEXT
        WM_USER + 94 => { // EM_GETTEXTEX: wParam=buffer, lParam=GETTEXTEX* {cb, flags, codepage, ...}
            if (wParam != 0 and lParam != 0) {
                const gt: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const cb = @as(*align(1) const u32, @ptrCast(gt + 0)).*;
                if (cb == 0) return 0;
                var cp_buf: [16384]u8 = undefined;
                const ansi_text = ansi.fromUtf8(text, &cp_buf);
                // The codepage field is not honored yet; this always hands
                // back CP1252 bytes (one per code point), so a plain byte
                // cut at cb-1 cannot split a character. The bound stays a
                // character bound if a multibyte codepage is honored later.
                const want: usize = @min(ansi_text.len, @as(usize, cb) - 1);
                const n = text_utils.truncateUtf8(ansi_text, want).len;
                const dst: [*]u8 = @ptrFromInt(trace.addr(wParam));
                @memcpy(dst[0..n], ansi_text[0..n]);
                dst[n] = 0;
                return @intCast(n);
            }
            return 0;
        },
        WM_USER + 95 => { // EM_GETTEXTLENGTHEX: lParam = GETTEXTLENGTHEX* {flags, codepage}
            // GTL_NUMCHARS (8) / GTL_NUMBYTES (16): plain count; otherwise
            // includes the NUL terminator (like WM_GETTEXTLENGTH). A null
            // lParam has no flags to read, so it takes the plain-count arm.
            if (lParam != 0) {
                const gl: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const flags = @as(*align(1) const u32, @ptrCast(gl + 0)).*;
                // GTL_NUMCHARS (8) counts code points; GTL_NUMBYTES (16)
                // counts bytes. "cafe" with an accented e is 4 chars and
                // 5 bytes in UTF-8.
                if ((flags & 8) != 0) return text_len;
                if ((flags & 16) != 0) return @intCast(renderer.editTextLen());
            }
            return text_len + 1;
        },
        else => return null,
    }
}

/// The block of the edit control with `text` in it, or 0. A longer text moves the
/// block, as in Windows, where the control resizes it.
/// Puts `str` in the place of what is selected of `text`, that of the editor, with the
/// caret behind it. The selection counts code points, turned into byte offsets here and
/// never sliced as bytes.
fn replaceEditSelection(text: []const u8, str: []const u8) void {
    const s_cp: usize = @intCast(@max(user32.getEditSelStart(), 0));
    const e_cp: usize = @max(@as(usize, @intCast(@max(user32.getEditSelEnd(), 0))), s_cp);
    const head_len = text_utils.byteOffsetOfCodepoint(text, s_cp);
    const tail_start = text_utils.byteOffsetOfCodepoint(text, @min(e_cp, text_utils.utf8CodepointCount(text)));
    const joined = std.mem.concat(runtime.gpa(), u8, &.{ text[0..head_len], str, text[@max(tail_start, head_len)..] }) catch return;
    defer runtime.gpa().free(joined);
    renderer.setEditTextFromSlice(joined);
    renderer.edit_modified.store(true, .release);
    renderer.replaceEditSelection(str);
    const caret: i32 = @intCast(s_cp + text_utils.utf8CodepointCount(str));
    user32.setEditSelStart(caret);
    user32.setEditSelEnd(caret);
}

fn editTextHandle(text: []const u8, wide: bool) usize {
    const mem = @import("../kernel32/mem.zig");
    const LMEM_MOVEABLE = 2;
    const units = 1 + if (wide) text_utils.utf16Len(text) else text_utils.utf8CodepointCount(text);
    const bytes = if (wide) units * 2 else units;
    var block = user32.edit_text_handle.load(.acquire);
    if (mem.LocalSize(block) < bytes) block = mem.LocalReAlloc(block, bytes, LMEM_MOVEABLE);
    if (block == 0) return 0;
    user32.edit_text_handle.store(block, .release);
    _ = copyTextToGuest(text, block, std.math.lossyCast(i32, units), wide);
    return block;
}

/// The user moved the caret of the text editor or selected text.
pub fn editSelected(start: i32, end: i32) void {
    user32.setEditSelStart(start);
    user32.setEditSelEnd(end);
}

/// The code points [start, end) of `text`, clamped to it; empty when reversed.
fn editRange(text: []const u8, text_len: i32, start: i32, end: i32) []const u8 {
    const s = @max(start, 0);
    const e = @min(end, text_len);
    if (e <= s) return "";
    return text[text_utils.byteOffsetOfCodepoint(text, @intCast(s))..text_utils.byteOffsetOfCodepoint(text, @intCast(e))];
}

/// Copies `range` to the guest NUL-terminated and returns its length; an empty
/// range or a null pointer writes nothing. The caller sized the buffer from
/// the selection, so no count bounds the copy.
fn copyRangeToGuest(range: []const u8, dst_addr: usize, wide: bool) isize {
    if (range.len == 0) return 0;
    return copyTextToGuest(range, dst_addr, @intCast(range.len + 1), wide);
}

fn copyTextToGuest(text: []const u8, dst_addr: usize, max: i32, wide: bool) i32 {
    return if (wide) user32.copyWideToGuest(text, dst_addr, max) else user32.copyAnsiToGuest(text, dst_addr, max);
}

/// Clamp an EM_SETSEL position: -1 (or huge) means end of text.
fn editClampSel(pos: i32, text_len: i32) i32 {
    if (pos < 0) return text_len;
    return @min(pos, text_len);
}

/// Apply a guest-side selection change: update state + sync to the frontend.
fn editSetSel(start: i32, end: i32) void {
    user32.setEditSelStart(start);
    user32.setEditSelEnd(end);
    const text = renderer.copyEditText(runtime.gpa());
    defer if (text.len > 0) runtime.gpa().free(text);
    renderer.setEditSelectionUtf16(start, end, text);
}

// --- Common control class registry (hwnd -> class) ---
// SB_* (status bar) and PBM_* (progress bar) share the same WM_USER message
// numbers, so dispatch must know the control's class. Recorded at creation
// time by CreateWindowExA / CreateStatusWindowA.
/// Guards every per-hwnd control-state table in this module (control
/// classes, button/listbox/progress/up-down/dtp/tooltip states): guest
/// threads allocate entries via SendMessage dispatch while the
/// FLTK/web renderer callbacks (button toggles, listbox clicks) read the
/// same tables, and `releaseControlState` swap-removes from all of them.
/// Each allocator is check-then-insert on its count (`count += 1` before
/// the slot is written), so two concurrent allocations claim one slot and
/// one control's state overwrites the other's. The lock is taken inside
/// each allocator/find/release, never across a guest call or renderer
/// notification, so no new lock order is created against
/// `window_table_mutex` or `pending_command_mutex`.
var control_state_mutex: runtime.Mutex = .{};

/// A bounded table of per-hwnd records; the caller holds the table's lock. An
/// entry pointer is only good until that lock drops, since `remove` moves the
/// last entry into the freed slot. Null from `findOrAdd` means every slot is
/// taken: handing back another window's record instead would make two controls
/// share one state.
pub fn HwndTable(comptime T: type, comptime capacity: usize) type {
    return struct {
        entries: [capacity]T = undefined,
        count: usize = 0,

        pub fn find(self: *@This(), hwnd: usize) ?*T {
            for (self.entries[0..self.count]) |*entry| {
                if (entry.hwnd == hwnd) return entry;
            }
            return null;
        }

        /// A new entry starts from `T`'s field defaults.
        pub fn findOrAdd(self: *@This(), hwnd: usize) ?*T {
            if (self.find(hwnd)) |entry| return entry;
            if (self.count == capacity) return null;
            const entry = &self.entries[self.count];
            entry.* = .{ .hwnd = hwnd };
            self.count += 1;
            return entry;
        }

        pub fn remove(self: *@This(), hwnd: usize) void {
            const entry = self.find(hwnd) orelse return;
            self.count -= 1;
            entry.* = self.entries[self.count];
        }
    };
}

/// Length of a recorded control class name, terminator included.
const control_class_name_max: usize = 32;
const ControlClass = struct { hwnd: usize, class: [control_class_name_max]u8 = undefined, len: u8 = 0 };
/// Width of a recorded class name, terminator included.
const max_control_class_len = @sizeOf(@FieldType(ControlClass, "class"));
var control_classes: HwndTable(ControlClass, user32.MAX_WINDOWS) = .{};

/// Serializes `control_classes` and borrows of its class-name slices: a
/// concurrent append or swap-remove could hand back a torn name or a name
/// belonging to another hwnd. `copyControlClass` copies out under it.
var control_class_mutex: runtime.Mutex = .{};

pub fn setControlClass(hwnd: usize, class: []const u8) void {
    if (hwnd == 0) return;
    // A name that does not fit is dropped, not cut: a cut name is a different
    // name, and dispatch would then answer for whichever control shares the
    // truncated prefix.
    if (class.len + 1 > max_control_class_len) return;
    // Lock order everywhere: control_state_mutex, then the per-table lock.
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    control_class_mutex.lock();
    defer control_class_mutex.unlock();
    // Upsert in place: recording the same hwnd twice (window creation
    // re-run, or class refresh) must converge on one entry, not stack
    // duplicates that exhaust the 64 slots and resurrect after destroy
    // (release removes only the first match).
    const entry = control_classes.findOrAdd(hwnd) orelse return;
    entry.len = @intCast(text_utils.copyCString(&entry.class, class));
}

/// Whether CreateWindowEx made this window from a system control class.
pub fn hasControlClass(hwnd: usize) bool {
    control_class_mutex.lock();
    defer control_class_mutex.unlock();
    return control_classes.find(hwnd) != null;
}

/// Copies the class name out under `control_class_mutex` into `buf`:
/// no live slice escapes the lock (entries swap-remove on destroy).
pub fn copyControlClass(hwnd: usize, buf: []u8) ?[]const u8 {
    control_class_mutex.lock();
    defer control_class_mutex.unlock();
    const e = control_classes.find(hwnd) orelse return null;
    const n = @min(@as(usize, e.len), buf.len);
    @memcpy(buf[0..n], e.class[0..n]);
    return buf[0..n];
}

// --- Button state (checkboxes / radio buttons) ---

/// Handed out as value copies only: a pointer that escapes
/// `control_state_mutex` could be written after a concurrent
/// `releaseControlState` gave its slot to another control, so every write
/// goes through the locked helpers below.
const ButtonState = struct {
    hwnd: usize,
    checked: u32 = 0,
    state: u32 = 0,

    fn setChecked(self: *ButtonState, checked: u32) void {
        self.checked = checked;
        self.state = (self.state & ~@as(u32, 3)) | (checked & 3);
    }
};
var button_states: HwndTable(ButtonState, 64) = .{};

fn buttonStateAlloc(hwnd: usize) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return (button_states.findOrAdd(hwnd) orelse return null).*;
}

/// Stores a BST_* check value, recording the button if it is new. Returns the
/// entry as written, or null when the table is full.
fn setButtonChecked(hwnd: usize, checked: u32) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    const bs = button_states.findOrAdd(hwnd) orelse return null;
    bs.setChecked(checked);
    return bs.*;
}

/// BS_* type bits of a button's style; 0 for an unknown window.
fn buttonTypeOf(hwnd: usize) u32 {
    return if (user32.snapshotWindowInfo(hwnd)) |info| @as(u32, @bitCast(info.style)) & 0xF else 0;
}

/// Control id of a child window (window_info.id, stored at creation).
pub fn controlIdOf(hwnd: usize) i32 {
    if (user32.snapshotWindowInfo(hwnd)) |info| return info.id;
    return @intCast(hwnd);
}

/// Locked auto-button click: toggle/set under `control_state_mutex`, then
/// (for radios) sweep the group after releasing it: `uncheckRadioGroup`
/// takes window_info + control_state locks and notifies the renderer, so
/// it must never run under the button lock. Returns post-click copy.
fn applyAutoButtonClickLocked(hwnd: usize) ?ButtonState {
    const bs_type = buttonTypeOf(hwnd);
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    const bs = button_states.findOrAdd(hwnd) orelse return null;
    if (bs_type == 3) bs.setChecked(bs.checked ^ 1);
    if (bs_type == 9) bs.setChecked(1);
    return bs.*;
}

const DLG_WS_GROUP: u32 = 0x00020000;

/// Uncheck every BS_AUTORADIOBUTTON in the same radio group as `hwnd` (except
/// `hwnd` itself). The group spans the parent's children from just after the
/// previous WS_GROUP control to just before the next one.
fn uncheckRadioGroup(hwnd: usize) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const parent = info.parent;

    // Collect sibling auto-radio hwnds + their styles in creation order.
    var radios: [64]usize = undefined;
    var styles: [64]u32 = undefined;
    var n: usize = 0;
    var self_idx: ?usize = null;
    const all_infos = user32.snapshotAllWindowInfo();
    for (all_infos.entries[0..all_infos.count]) |*entry| {
        if (entry.parent != parent) continue;
        const st: u32 = @bitCast(entry.style);
        if ((st & 0xF) != 9) continue; // not an auto radio
        if (n < radios.len) {
            radios[n] = entry.hwnd;
            styles[n] = st;
            if (entry.hwnd == hwnd) self_idx = n;
            n += 1;
        }
    }
    if (n == 0 or self_idx == null) return;
    const self_i = self_idx.?;

    // Group range: [start, end) of creation-order indices bounded by WS_GROUP.
    // The control carrying WS_GROUP starts its own group.
    var start = self_i;
    while (start > 0 and (styles[start] & DLG_WS_GROUP) == 0) start -= 1;
    var end = self_i + 1;
    while (end < n and (styles[end] & DLG_WS_GROUP) == 0) end += 1;

    for (start..end) |idx| {
        if (idx == self_i) continue;
        // The renderer notify runs after the lock drops.
        _ = setButtonChecked(radios[idx], 0) orelse continue;
        renderer.updateControlChecked(controlIdOf(radios[idx]), false);
    }
}

/// Sends WM_COMMAND(BN_CLICKED) to a button's parent (per-hwnd WndProc, else
/// the global WndProc). Used by BM_CLICK and the renderer click path.
fn notifyButtonParent(hwnd: usize, ctrl_id: i32) void {
    const parent = if (user32.snapshotWindowInfo(hwnd)) |info| info.parent else 0;
    const parent_proc = user32.windowProcOf(parent);
    if (parent_proc != 0) {
        var err_flag: u32 = 0;
        _ = user32.callWndProcSafe(parent_proc, parent, w32.WM_COMMAND, @as(u16, @truncate(@as(u32, @bitCast(ctrl_id)))), @as(isize, @bitCast(hwnd)), &err_flag);
    }
}

/// See `renderer.on_click`.
pub fn clicked(ctrl_id: u32) void {
    toggleAutoButton(ctrl_id);
    const control = frontendControl(ctrl_id, null) orelse return user32.postCommand(ctrl_id);
    if (hasKeyNotice(control.hwnd)) return user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), click_notice);
    // BN_CLICKED or STN_CLICKED
    user32.postMessageTo(control.parent, w32.WM_COMMAND, @as(u16, @truncate(@as(u32, @bitCast(control.ctrl_id)))), @bitCast(control.hwnd));
}

/// Toggle the checked state of an auto checkbox/radio with the given control
/// id and notify the renderer. Called from the renderer click path before the
/// WM_COMMAND is delivered, so the app sees the updated BM_GETCHECK state.
pub fn toggleAutoButton(ctrl_id: u32) void {
    const hwnd = (frontendControl(ctrl_id, &.{"Button"}) orelse return).hwnd;
    const bs = applyAutoButtonClickLocked(hwnd) orelse return;
    if (buttonTypeOf(hwnd) == 9) uncheckRadioGroup(hwnd);
    renderer.updateControlChecked(@bitCast(ctrl_id), bs.checked != 0);
}

/// The control of one of the `classes` that the frontend calls `id`: in the
/// popup in front when there is one.
pub fn frontendControl(id: u32, classes: ?[]const []const u8) ?user32.WindowInfo {
    const all = user32.snapshotAllWindowInfo();
    const popup = user32.command_target.load(.acquire);
    for (all.entries[0..all.count]) |*entry| {
        if (@as(u32, @bitCast(entry.id)) != id or (popup != 0 and dialog.surfaceOf(entry.hwnd).root != popup)) continue;
        var buf: [max_control_class_len]u8 = undefined;
        const class = copyControlClass(entry.hwnd, &buf) orelse continue;
        for (classes orelse return entry.*) |known| if (std.ascii.eqlIgnoreCase(class, known)) return entry.*;
    }
    return null;
}

/// See `renderer.on_right_click`.
pub fn rightClicked(ctrl_id: u32, x: i32, y: i32) void {
    const control = frontendControl(ctrl_id, null) orelse return;
    if (x < 0) return user32.postMessageTo(control.hwnd, w32.WM_CONTEXTMENU, control.hwnd, -1);
    const front = window.clientArea(window.frontWindow());
    const at = pointParam(window.clientArea(control.hwnd), front.left +% x, front.top +% y);
    user32.postMessageTo(control.hwnd, w32.WM_RBUTTONDOWN, w32.MK_RBUTTON, at);
    user32.postMessageTo(control.hwnd, w32.WM_RBUTTONUP, 0, at);
}

/// A point of the screen as the lParam of a mouse message to a window at `area`.
fn pointParam(area: user32.RECT, x: i32, y: i32) i32 {
    return (y -% area.top) << 16 | ((x -% area.left) & 0xFFFF);
}

/// What DefWindowProc and the controls make of a right click and of the menu key: a
/// WM_CONTEXTMENU, which goes up from a child to its parent. Whether `Msg` was for this.
pub fn asksContextMenu(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) bool {
    const VK_APPS, const VK_F10 = .{ 0x5D, 0x79 };
    switch (Msg) {
        w32.WM_RBUTTONUP => {
            const x: i32, const y: i32 = .{ @as(i16, @truncate(lParam)), @as(i16, @truncate(lParam >> 16)) };
            if (rowsRightClicked(hWnd, x, y)) return true;
            const area = window.clientArea(hWnd);
            _ = SendMessageA(hWnd, w32.WM_CONTEXTMENU, hWnd, pointParam(.{ .left = 0, .top = 0, .right = 0, .bottom = 0 }, area.left +% x, area.top +% y));
        },
        w32.WM_KEYUP => {
            if (wParam != VK_APPS) return false;
            _ = SendMessageA(hWnd, w32.WM_CONTEXTMENU, hWnd, -1);
        },
        w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN => {
            if (wParam != VK_F10 or @import("input.zig").GetKeyState(0x10) >= 0) return false; // VK_SHIFT
            _ = SendMessageA(hWnd, w32.WM_CONTEXTMENU, hWnd, -1);
        },
        w32.WM_CONTEXTMENU => if (user32.snapshotWindowInfo(hWnd)) |info| {
            if (@as(u32, @bitCast(info.style)) & w32.WS_CHILD != 0 and info.parent != 0) _ = SendMessageA(info.parent, Msg, wParam, lParam);
        },
        else => return false,
    }
    return true;
}

fn hasKeyNotice(hwnd: usize) bool {
    return isTree(hwnd) or isOfClass(hwnd, "SysListView32");
}

/// Tells the parent of a list view or a tree of a key that did not move the selection.
fn keyNotice(hwnd: usize, key: usize) isize {
    const info = user32.snapshotWindowInfo(hwnd) orelse return 0;
    // NMLVKEYDOWN and NMTVKEYDOWN: a WORD with the key, then the flags.
    _ = sendNotice(info.parent, hwnd, info.ctrl_id, if (isTree(hwnd)) -412 else -155, &.{ @as(u16, @truncate(key)), 0 });
    if (key != 0x0D) return 0; // VK_RETURN
    _ = sendNotice(info.parent, hwnd, info.ctrl_id, -4, &.{}); // NM_RETURN
    const st = listbox_states.find(hwnd) orelse return 0;
    if (!isTree(hwnd) and struckRow(st) >= 0) _ = sendNotice(info.parent, hwnd, info.ctrl_id, -114, &listNotice(st, struckRow(st))); // LVN_ITEMACTIVATE
    return 0;
}

/// Tells the parent of a common control of a right click on it. Whether that wants no menu.
fn rowsRightClicked(hWnd: usize, x: i32, y: i32) bool {
    var buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &buf) orelse return false;
    for ([_][]const u8{ "SysListView32", "SysTreeView32", "SysTabControl32", "SysHeader32", "ToolbarWindow32", "msctls_statusbar32" }) |known| {
        if (std.ascii.eqlIgnoreCase(class, known)) break;
    } else return false;
    const info = user32.snapshotWindowInfo(hWnd) orelse return false;
    var after = if (listbox_states.find(hWnd)) |st| listNotice(st, struckRow(st)) else @as([8]u32, @splat(0));
    after[5], after[6] = .{ @bitCast(x), @bitCast(y) }; // NMITEMACTIVATE.ptAction
    return askNotice(info.parent, hWnd, info.ctrl_id, -5, &after); // NM_RCLICK
}

/// Text the user typed in an edit control or combo box: the guest reads it back
/// and hears EN_CHANGE or CBN_EDITCHANGE. A text over the store's size comes back
/// to the page as kept.
pub fn setTypedText(ctrl_id: u32, text: []const u8) void {
    if (frontendControl(ctrl_id, &.{"SysIPAddress32"})) |address| return setTypedAddress(&address, text);
    if (frontendControl(ctrl_id, &.{"msctls_hotkey32"})) |field| {
        const st = hotkeyStateOf(field.hwnd) orelse return;
        st.hotkey = hotkey.parse(text);
        renderer.rememberControlText(field.id, text);
        return postNotification(&field, 0x0300); // EN_CHANGE
    }
    if (frontendControl(ctrl_id, &.{ "SysDateTimePick32", "SysMonthCal32" })) |control| return date.chosen(&control, text);
    const combo = frontendControl(ctrl_id, &combo_classes);
    const control = combo orelse frontendControl(ctrl_id, &.{"Edit"}) orelse return;
    user32.hwnd_texts.set(control.hwnd, text);
    edit_control.textReplaced(control.hwnd, true);
    const kept = user32.hwnd_texts.dupe(runtime.gpa(), control.hwnd);
    defer runtime.gpa().free(kept);
    if (kept.len < text.len) renderer.updateControlText(control.id, kept) else renderer.rememberControlText(control.id, kept);
    if (combo != null) if (listBoxStateOf(control.hwnd)) |st| {
        st.cursor = -1; // Typed text is no entry of the list.
    };
    postNotification(&control, if (combo != null) 5 else 0x0300); // CBN_EDITCHANGE, EN_CHANGE
}

fn setTypedAddress(control: *const user32.WindowInfo, text: []const u8) void {
    const st = ipStateOf(control.hwnd) orelse return;
    var fields = std.mem.splitScalar(u8, text, '.');
    st.* = .{ .hwnd = control.hwnd };
    for (0..4) |_| {
        const field: ?u8 = std.fmt.parseInt(u8, fields.next() orelse "", 10) catch null;
        st.addr = st.addr << 8 | (field orelse 0);
        st.filled += @intFromBool(field != null);
    }
    renderer.rememberControlText(control.id, text);
    postNotification(control, 0x0300); // EN_CHANGE
}

/// The list of a combo box opens or closed, or Enter or Escape was pressed in the field of
/// one that reports these. Whether the guest is asked for changes before the list shows,
/// with `renderer.menu_ready` set once it has made them.
pub fn comboActed(ctrl_id: u32, act: renderer.ComboAct) bool {
    const combo = frontendControl(ctrl_id, &combo_classes) orelse return false;
    const id: usize = @as(u32, @bitCast(combo.ctrl_id));
    switch (act) {
        .opens => {
            postNotification(&combo, 7); // CBN_DROPDOWN
            user32.postMessageTo(combo.parent, WM_NOTIFY, 0, menu_notice);
            return true;
        },
        .cancelled => postNotification(&combo, 10), // CBN_SELENDCANCEL
        .chosen => {},
        .enter => user32.postMessageTo(combo.parent, WM_NOTIFY, id, end_notice),
        .escape => user32.postMessageTo(combo.parent, WM_NOTIFY, id, end_notice + 1),
    }
    if (act == .cancelled or act == .chosen) postNotification(&combo, 8); // CBN_CLOSEUP
    return false;
}

const combo_classes = [_][]const u8{ "ComboBox", "ComboBoxEx32" };

/// WM_COMMAND from a control to its parent. One that still waits is not posted
/// again: it tells the guest to look, and there is one state to see.
fn postNotification(control: *const user32.WindowInfo, code: usize) void {
    const id: usize = @as(u16, @truncate(@as(u32, @bitCast(control.ctrl_id))));
    user32.postMessageOnce(control.parent, w32.WM_COMMAND, code << 16 | id, @bitCast(control.hwnd));
}

/// EN_CHANGE of an edit control whose text the program did not set itself.
pub fn textChanged(hwnd: usize) void {
    const control = user32.snapshotWindowInfo(hwnd) orelse return;
    var buf: [max_control_class_len]u8 = undefined;
    if (std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &buf) orelse return, "Edit")) postNotification(&control, 0x300);
}

/// EN_SETFOCUS, CBN_SETFOCUS, NM_SETFOCUS and, for those with the NOTIFY style,
/// LBN_SETFOCUS and BN_SETFOCUS, or the KILLFOCUS that goes with each.
pub fn focusChanged(hwnd: usize, gained: bool) void {
    const control = user32.snapshotWindowInfo(hwnd) orelse return;
    var buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hwnd, &buf) orelse return;
    for ([_]struct { []const u8, i32, [2]usize }{
        .{ "Edit", 0, .{ 0x200, 0x100 } },
        .{ "ComboBox", 0, .{ 4, 3 } },
        .{ "ComboBoxEx32", 0, .{ 4, 3 } },
        .{ "ListBox", 0x1, .{ 5, 4 } },
        .{ "Button", 0x4000, .{ 7, 6 } },
    }) |row| {
        const name, const needs, const codes = row;
        if (std.ascii.eqlIgnoreCase(class, name) and control.style & needs == needs) postNotification(&control, codes[@intFromBool(gained)]);
    }
    if (hasKeyNotice(hwnd)) _ = sendNotice(control.parent, hwnd, control.ctrl_id, if (gained) -7 else -8, &.{});
}

/// See `renderer.on_focus`.
pub fn focusTaken(ctrl_id: u32) void {
    const control = frontendControl(ctrl_id, null) orelse return;
    if (user32.getFocusedHwnd() != control.hwnd) user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), focus_notice);
}

pub fn isButton(hwnd: usize) bool {
    var cls_buf: [max_control_class_len]u8 = undefined;
    return std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &cls_buf) orelse return false, "Button");
}

pub fn isStatic(hwnd: usize) bool {
    var buf: [max_control_class_len]u8 = undefined;
    return std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &buf) orelse return false, "Static");
}

pub fn isCombo(hwnd: usize) bool {
    var buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hwnd, &buf) orelse return false;
    for (combo_classes) |known| if (std.ascii.eqlIgnoreCase(class, known)) return true;
    return false;
}

pub fn isStatusBar(hwnd: usize) bool {
    var buf: [max_control_class_len]u8 = undefined;
    return std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &buf) orelse return false, "msctls_statusbar32");
}

/// BST_* state of a button that has one, else null.
pub fn buttonChecked(hwnd: usize) ?u32 {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return if (button_states.find(hwnd)) |bs| bs.checked else null;
}

/// CheckDlgButton for a button's own handle. False when the table is full.
pub fn setButtonCheckedOf(hwnd: usize, checked: u32) bool {
    const want = checked & 3;
    _ = setButtonChecked(hwnd, want) orelse return false;
    if (want != 0 and buttonTypeOf(hwnd) == 9) uncheckRadioGroup(hwnd);
    return true;
}

// What the LB_*, CB_*, TCM_*, LVM_*, HDM_* and TVM_* messages keep per control.
const max_columns = 32;
/// A column of a list view. `format` is its LVCFMT_*: 0 left, 1 right, 2 centered.
const Column = struct { text: [32]u8 = undefined, len: u8 = 0, width: i32 = 60, format: i32 = 0 };

pub const ListBoxState = struct {
    hwnd: usize,
    /// `count` rows, and room for more. One of a list view has a tab between the
    /// texts of its columns.
    rows: []Row = &.{},
    count: u16 = 0,
    columns: [max_columns]Column = undefined,
    column_count: u8 = 0,
    /// LVS_EX_* of a list view.
    extended: u32 = 0,
    cursor: i32 = -1,
    /// The row that WM_NOTIFY last called the selected one, by its handle.
    notified: u32 = 0,
    /// Whether its items came as UTF-16, which decides the form of a notice.
    wide: bool = false,
    /// How many rows it was ever given.
    handles: u32 = 0,
    /// Image lists: that of a tree, a tab control or LVSIL_NORMAL, then LVSIL_SMALL, and
    /// LVSIL_STATE or TVSIL_STATE.
    images: [3]usize = .{ 0, 0, 0 },
    /// The picture beside the text of a ComboBoxEx32, -1 for none.
    shown_image: i16 = -1,
    /// See `rowsChanged`. `emptied` since then, and the row to scroll to, -1 for none.
    unshown: bool = false,
    emptied: bool = false,
    reveal: i32 = -1,

    fn indexOf(st: *const ListBoxState, handle: u32) ?usize {
        if (handle == 0) return null;
        // Where it is as long as rows are only added at the end.
        if (handle <= st.count and st.rows[handle - 1].handle == handle) return handle - 1;
        return for (st.rows[0..st.count], 0..) |*row, i| {
            if (row.handle == handle) break i;
        } else null;
    }

    pub fn rowAt(st: *const ListBoxState, index: i32) ?*Row {
        return if (index >= 0 and index < st.count) &st.rows[@intCast(index)] else null;
    }

    fn handleAt(st: *const ListBoxState, index: i32) u32 {
        return if (st.rowAt(index)) |row| row.handle else 0;
    }

    /// Whether the row is below the tree item `handle`, at any depth.
    fn isBelow(st: *const ListBoxState, index: usize, handle: u32) bool {
        var above = st.rows[index].parent;
        while (above > handle) above = if (st.indexOf(above)) |i| st.rows[i].parent else 0;
        return above == handle and handle != 0;
    }

    /// Whether new rows have a check box: LVS_EX_CHECKBOXES, TVS_CHECKBOXES.
    fn hasChecks(st: *const ListBoxState) bool {
        if (st.extended & LVS_EX_CHECKBOXES != 0) return true;
        const info = user32.snapshotWindowInfo(st.hwnd) orelse return false;
        return info.style & 0x100 != 0 and isTree(st.hwnd);
    }

    fn hasChildren(st: *const ListBoxState, handle: u32) bool {
        return for (st.rows[0..st.count]) |*row| {
            if (row.parent == handle) break true;
        } else false;
    }

    fn removeRow(st: *ListBoxState, index: usize) void {
        std.mem.copyForwards(Row, st.rows[index .. st.count - 1], st.rows[index + 1 .. st.count]);
        st.count -= 1;
    }
};
var listbox_states: HwndTable(ListBoxState, rows.max_lists) = .{};

/// Serializes `listbox_states`: web/FLTK click handlers mutate it while
/// guest threads read/write items, and an unlocked insert/swap-remove
/// tears or double-claims a slot. No guest callback runs under it.
var listbox_mutex: runtime.Mutex = .{};

pub fn listBoxStateOf(hwnd: usize) ?*ListBoxState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    const st = listbox_states.findOrAdd(hwnd) orelse return null;
    if (st.rows.len == 0) st.rows = rows.take();
    return st;
}

/// Copies the selected item text out under `listbox_mutex` into `buf`:
/// the live item slice cannot escape the lock (items are rewritten in
/// place and the entry swap-removes on destroy).
pub fn copyListBoxSelectedText(hwnd: usize, buf: []u8) []const u8 {
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    const st = listbox_states.find(hwnd) orelse return "";
    const item = (st.rowAt(st.cursor) orelse return "").slice();
    // The store holds UTF-8; a byte cut could split a sequence.
    const n = text_utils.truncateUtf8(item, @min(item.len, buf.len)).len;
    @memcpy(buf[0..n], item[0..n]);
    return buf[0..n];
}

/// Copy-out variant of `getControlText`: every branch fills `buf`, so the
/// caller never borrows a live store slice past its lock.
pub fn getControlTextInto(hWnd: usize, buf: []u8) []const u8 {
    var cls_buf: [64]u8 = undefined;
    if (copyControlClass(hWnd, &cls_buf)) |cls| {
        if (std.ascii.eqlIgnoreCase(cls, "ListBox")) {
            return copyListBoxSelectedText(hWnd, buf);
        }
    }
    return user32.hwnd_texts.copy(hWnd, buf);
}

/// Has the frontend show the rows of a control: the FLTK UI once the guest's thread
/// takes a message, since a program adds them one at a time.
pub fn rowsChanged(st: *ListBoxState) void {
    if (renderer.placesControls()) if (user32.snapshotWindowInfo(st.hwnd)) |info| {
        st.unshown = true;
        return user32.postMessageOnce(info.parent, WM_NOTIFY, 0, rows_notice);
    };
    showRows(st);
}

/// Shows the rows that changed since the last message, of the controls in `parent` or
/// in every window. Guest threads only.
pub fn showPendingRows(parent: ?usize) void {
    var hwnds: [rows.max_lists]usize = undefined;
    var found: usize = 0;
    {
        listbox_mutex.lock();
        defer listbox_mutex.unlock();
        for (listbox_states.entries[0..listbox_states.count]) |*st| if (st.unshown) {
            hwnds[found] = st.hwnd;
            found += 1;
        };
    }
    for (hwnds[0..found]) |hwnd| {
        const info = user32.snapshotWindowInfo(hwnd) orelse continue;
        if (info.parent != parent orelse info.parent) continue;
        askForRows(&info);
        if (listbox_states.find(hwnd)) |st| showRows(st);
    }
}

/// A control whose rows the guest gives when asked is asked again. Any thread.
pub fn invalidateRows(hwnd: usize) void {
    listbox_mutex.lock();
    const st = listbox_states.find(hwnd);
    listbox_mutex.unlock();
    const known = st orelse return;
    for (known.rows[0..known.count]) |*row| if (row.asks_text != 0 or row.asks_image) return rowsChanged(known);
}

/// Fills in the texts and images that LPSTR_TEXTCALLBACK and I_IMAGECALLBACK leave
/// to LVN_GETDISPINFO or TVN_GETDISPINFO.
fn askForRows(info: *const user32.WindowInfo) void {
    const is_tree = isTree(info.hwnd);
    const text_at = 3 + 16; // after the NMHDR and an LVITEM or TVITEM, in words
    const text_units = 260;
    const memory = shared.raw_alloc(text_at * 4 + text_units * 2) orelse return;
    defer shared.raw_free(memory);
    const notice: [*]align(1) u32 = @ptrCast(memory);
    const item = notice[3..text_at];
    const text_ptr: u32 = @intCast(x86_memory.hostToGuest(@intFromPtr(memory)) + text_at * 4);
    // The words of the struct that have the text and the image.
    const text_word: usize, const image_word: usize = if (is_tree) .{ 4, 6 } else .{ 5, 7 };
    var at: usize = 0;
    while (true) : (at += 1) {
        // The guest may have changed or destroyed the control meanwhile.
        const st = listbox_states.find(info.hwnd) orelse return;
        if (at >= st.count) return;
        const row = &st.rows[at];
        const handle = row.handle;
        const asks_text = row.asks_text;
        const asks_image = row.asks_image;
        const param = row.param;
        const wide = st.wide;
        if (asks_text == 0 and !asks_image) continue;
        for (0..if (is_tree) 1 else @max(st.column_count, 1)) |column| {
            const wants_text = asks_text >> @intCast(column) & 1 != 0;
            const wants_image = asks_image and column == 0;
            if (!wants_text and !wants_image) continue;
            @memset(notice[0 .. text_at + 1], 0);
            item[0] = @as(u32, @intFromBool(wants_text)) | @as(u32, if (!wants_image) 0 else if (is_tree) 0x22 else 2);
            item[1] = if (is_tree) handle else @intCast(at);
            if (!is_tree) item[2] = @intCast(column);
            item[text_word] = text_ptr;
            item[text_word + 1] = text_units;
            item[if (is_tree) 9 else 8] = param;
            const code: i32 = if (is_tree) (if (wide) -452 else -403) else if (wide) -177 else -150;
            _ = notify(info.parent, info.hwnd, info.ctrl_id, code, notice);

            const now = listbox_states.find(info.hwnd) orelse return;
            if (now.handleAt(@intCast(at)) != handle) break;
            const live = &now.rows[at];
            if (wants_image) live.images = .{ imageNumber(item[image_word]), if (is_tree) imageNumber(item[image_word + 1]) else -1 };
            if (!wants_text or item[text_word] == 0 or item[text_word] == text_callback) continue;
            var buf: LbText = undefined;
            const text = user32.guestText(item[text_word], wide, &buf);
            if (is_tree) live.store(text) else setCell(now, at, column, text);
        }
    }
}

/// An index in an image list as a row keeps it, -1 for none.
fn imageNumber(word: u32) i16 {
    return std.math.cast(i16, @as(i32, @bitCast(word))) orelse -1;
}

fn isTree(hwnd: usize) bool {
    return isOfClass(hwnd, "SysTreeView32");
}

pub fn isOfClass(hwnd: usize, name: []const u8) bool {
    var buf: [max_control_class_len]u8 = undefined;
    return std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &buf) orelse return false, name);
}

fn showRows(st: *ListBoxState) void {
    // Rows added later start another round.
    st.unshown = false;
    const view: renderer.RowsView = .{ .selected = st.cursor, .keep = !st.emptied, .reveal = st.reveal };
    st.emptied = false;
    st.reveal = -1;
    const id = controlIdOf(st.hwnd);
    if (isOfClass(st.hwnd, "SysTabControl32") and renderer.placesControls()) return showTabs(st);
    pushRows(st, id, view) catch |err| return @import("../../log.zig").warn("USER32: rows of control {x} not shown: {t}", .{ st.hwnd, err });
    // In the page new rows show no selection.
    if (st.cursor >= 0 and !renderer.placesControls()) renderer.setControlSelection(true, id, st.cursor);
}

fn showTabs(st: *const ListBoxState) void {
    if (st.images[0] != 0) {
        var last: i32 = -1;
        for (st.rows[0..st.count]) |*row| last = @max(last, row.images[0]);
        showImages(controlIdOf(st.hwnd), false, st.images[0], 0, last) catch |err| @import("../../log.zig").warn("USER32: images of tabs not shown: {t}", .{err});
    }
    tabs.show(st.hwnd, st.rows[0..st.count], st.images[0], st.cursor);
}

/// Tabs in several rows are placed again: the control has another size, or another row is
/// next to the page.
pub fn placed(hwnd: usize) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    if (info.style & 0x200 == 0 or !isOfClass(hwnd, "SysTabControl32")) return; // TCS_MULTILINE
    if (listbox_states.find(hwnd)) |st| tabs.show(hwnd, st.rows[0..st.count], st.images[0], st.cursor);
}

fn pushRows(st: *const ListBoxState, id: i32, view: renderer.RowsView) !void {
    const allocator = runtime.gpa();
    const filled = st.rows[0..st.count];
    var length: usize = 0;
    for (filled) |*row| length += row.len + 1;
    const joined = try allocator.alloc(u8, length);
    defer allocator.free(joined);
    var end: usize = 0;
    for (filled) |*row| {
        @memcpy(joined[end..][0..row.len], row.slice());
        joined[end + row.len] = '\n';
        end += row.len + 1;
    }
    const text = joined[0..length -| 1];

    const is_tree = isTree(st.hwnd);
    const is_combo = isCombo(st.hwnd);
    const is_view = isOfClass(st.hwnd, "SysListView32");
    const small = if (is_view) window.styleOf(st.hwnd) & 3 != 0 else !is_tree and st.images[1] != 0; // LVS_ICON
    const images = st.images[@intFromBool(small)];
    const has_states = for (filled) |*row| {
        if (row.state_image != 0) break true;
    } else false;
    const several = takesSeveral(st.hwnd);
    if (!renderer.placesControls() or (!is_tree and images == 0 and !has_states and !several)) return renderer.setControlItems(id, text, &.{}, view);
    if (images != 0) {
        var last: i32 = -1;
        for (filled) |*row| last = @max(last, row.images[0], row.images[1]);
        try showImages(id, false, images, 0, @max(last, st.shown_image));
    }
    // The state image 1 is the second of a tree's list, and the first of a list view's.
    if (has_states and st.images[2] != 0) try showImages(id, true, st.images[2], @intFromBool(is_tree), 14 + @as(i32, @intFromBool(is_tree)));
    const shapes = try allocator.alloc(renderer.RowShape, filled.len);
    defer allocator.free(shapes);
    for (filled, shapes) |*row, *shape| shape.* = .{
        .parent = if (st.indexOf(row.parent)) |parent| @intCast(parent + 1) else 0,
        .open = if (is_tree) row.open else several and row.selected,
        .parental = row.parental,
        .images = row.images,
        .state = if (is_combo) row.indent else row.state_image,
    };
    renderer.setControlItems(id, text, shapes, view);
    if (is_combo and st.cursor < 0) renderer.updateControlValue(id, st.shown_image);
}

/// Hands the frontend the images of a list from one up to the `last`.
fn showImages(id: i32, states: bool, images: usize, first: i32, last: i32) !void {
    const size = controls.imageSize(images) orelse return;
    const used: usize = @intCast(@max(last - first + 1, 0));
    const each = @as(usize, size[0]) * size[1] * 4;
    const pixels = try runtime.gpa().alloc(u8, each * used);
    defer runtime.gpa().free(pixels);
    @memset(pixels, 0);
    for (0..used) |i| _ = controls.copyImage(images, first + @as(i32, @intCast(i)), pixels[i * each ..][0..each]);
    renderer.setListPictures(id, states, size, pixels);
}

/// Shows the state of a control in a frontend that builds it anew.
pub fn showControlState(info: *const user32.WindowInfo) void {
    const text = user32.hwnd_texts.dupe(runtime.gpa(), info.hwnd);
    defer runtime.gpa().free(text);
    window.placeControl(info);
    renderer.updateControlText(info.id, text);
    renderer.enableControl(info.id, @as(u32, @bitCast(info.style)) & 0x0800_0000 == 0); // WS_DISABLED
    if (buttonChecked(info.hwnd)) |checked| renderer.updateControlChecked(info.id, checked != 0);
    if (listbox_states.find(info.hwnd)) |st| {
        if (st.column_count > 0) notifyColumns(st);
        showRows(st);
    }
    @import("owner_draw.zig").invalidate(info.hwnd);
    toolbar.show(info.hwnd);
    scroll.showControl(info.hwnd);
    showValue(info.hwnd);
    date.show(info.hwnd);
}

/// The range and value of a progress bar, a trackbar or an up-down control.
fn showValue(hwnd: usize) void {
    var buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hwnd, &buf) orelse return;
    const min, const max, const pos = if (std.ascii.eqlIgnoreCase(class, "msctls_progress32")) blk: {
        const st = progressStateOf(hwnd) orelse return;
        break :blk .{ st.min, st.max, st.pos };
    } else if (isOfClass(hwnd, "msctls_trackbar32") or isOfClass(hwnd, "msctls_updown32")) blk: {
        const st = upDownStateOf(hwnd) orelse return;
        showTrackSteps(hwnd, st);
        spin.show(hwnd);
        break :blk .{ st.min, st.max, st.pos };
    } else return;
    renderer.updateControlRange(controlIdOf(hwnd), min, max);
    renderer.updateControlValue(controlIdOf(hwnd), pos);
}

fn setCursor(st: *ListBoxState, index: i32) void {
    if (!keepComboText(st, index) and st.cursor == index) return;
    st.cursor = index;
    if (st.unshown) {
        st.reveal = index;
        return;
    }
    renderer.setControlSelection(true, controlIdOf(st.hwnd), index);
    placed(st.hwnd);
}

/// Scrolls to a row, once it is there.
fn reveal(st: *ListBoxState, index: i32) void {
    if (st.rowAt(index) == null) return;
    if (st.unshown) st.reveal = index else renderer.revealRow(controlIdOf(st.hwnd), index);
}

/// The text of a combo box is its selected entry's. False for a list.
fn keepComboText(st: *const ListBoxState, index: i32) bool {
    if (!isCombo(st.hwnd)) return false;
    user32.hwnd_texts.set(st.hwnd, if (st.rowAt(index)) |row| row.slice() else "");
    if (st.rowAt(index)) |row| @constCast(st).shown_image = row.images[1];
    return true;
}

/// Whether `item` starts with `prefix` the way LB_FINDSTRING /
/// LB_SELECTSTRING search: case-insensitively, on the folded code-point
/// stream, so a prefix typed with a precomposed letter finds the item
/// stored decomposed (and the reverse), and "CAF" finds "cafe...". Both
/// sides are host UTF-8 (items were decoded from the guest ANSI/Wide
/// string on insert; the prefix came from the guest ANSI string too, the
/// same form listBoxAddString stores).
fn listBoxStartsWith(item: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (item.len < prefix.len and text_utils.isPureAscii(item) and text_utils.isPureAscii(prefix)) return false;
    var i = nfd.FoldedIter{ .text = item };
    var j = nfd.FoldedIter{ .text = prefix };
    while (true) {
        const want = j.next(text_utils.foldCodepoint) orelse return !j.invalid;
        if (i.invalid) return false;
        const got = i.next(text_utils.foldCodepoint) orelse return false;
        if (got != want) return false;
    }
}

/// Longest item text a guest string can store: a row's in UTF-8 bytes.
const LbText = [rows.max_text * 2]u8;

/// The text a list view row has in `column`.
fn cellOf(row: []const u8, column: usize) []const u8 {
    var cells = std.mem.splitScalar(u8, row, '\t');
    for (0..column) |_| _ = cells.next();
    return cells.next() orelse "";
}

/// Changes the text of a list view row in `column`, or makes or takes away that
/// column. What no longer fits the slot is cut.
fn editCells(st: *ListBoxState, row: usize, column: usize, edit: union(enum) { set: []const u8, insert, remove }) void {
    const old = st.rows[row];
    // An insertion is refused at `max_columns`, so a row never has more cells.
    var cells: [max_columns + 1][]const u8 = @splat("");
    var count: usize = 0;
    var split = std.mem.splitScalar(u8, old.slice(), '\t');
    while (split.next()) |cell| : (count += 1) cells[count] = cell;
    switch (edit) {
        .set => |text| {
            cells[column] = text;
            count = @max(count, column + 1);
        },
        .insert => if (column < count) {
            std.mem.copyBackwards([]const u8, cells[column + 1 .. count + 1], cells[column..count]);
            cells[column] = "";
            count += 1;
        },
        .remove => if (column < count) {
            std.mem.copyForwards([]const u8, cells[column .. count - 1], cells[column + 1 .. count]);
            count -= 1;
        },
    }
    var buf: LbText = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    for (cells[0..count], 0..) |cell, i| {
        if (i > 0) out.writeByte('\t') catch break;
        out.writeAll(cell) catch break;
    }
    st.rows[row].store(out.buffered());
}

/// Hands the columns of a list view to the frontend.
fn notifyColumns(st: *const ListBoxState) void {
    var names: [max_columns * @sizeOf(@FieldType(Column, "text"))]u8 = undefined;
    var shape: [max_columns][2]i32 = undefined;
    var out: std.Io.Writer = .fixed(&names);
    for (st.columns[0..st.column_count], shape[0..st.column_count], 0..) |*column, *to, i| {
        // A name is shorter than its slot, which leaves room for the line break.
        out.print("{s}{s}", .{ if (i > 0) "\n" else "", column.text[0..column.len] }) catch break;
        to.* = .{ column.width, column.format };
    }
    renderer.setListColumns(controlIdOf(st.hwnd), out.buffered(), shape[0..st.column_count], .{ .full_row = st.extended & 0x20 != 0, .ruled = st.extended & 1 != 0 });
}

/// The width a column needs for `text`, with the margins.
fn columnTextWidth(text: []const u8) i32 {
    const width = renderer.uiTextWidth(u8, text) orelse std.math.lossyCast(i32, text.len * 6);
    return width +| 12;
}

/// LVSCW_AUTOSIZE: as wide as the widest text. LVSCW_AUTOSIZE_USEHEADER counts the
/// header too, or fills the list view with the last column.
fn fittedWidth(st: *const ListBoxState, at: usize, with_header: bool) i32 {
    const column = &st.columns[at];
    // The pictures before a name, and the height of a row, as the FLTK UI places them.
    const picture = if (st.images[1] != 0) controls.imageSize(st.images[1]) orelse [2]u32{ 0, 0 } else [2]u32{ 0, 0 };
    const has_states = for (st.rows[0..st.count]) |*row| {
        if (row.state_image != 0) break true;
    } else false;
    const mark: u32 = if (has_states) 16 else 0;
    const beside = if (at != 0) 0 else std.math.lossyCast(i32, mark +| (if (picture[0] > 0) picture[0] +| 2 else 0));
    const row_height = @max(13, picture[1], mark) +| 1;
    var widest: i32 = if (with_header) columnTextWidth(column.text[0..column.len]) else 0;
    for (st.rows[0..st.count]) |*row| widest = @max(widest, columnTextWidth(cellOf(row.slice(), at)) +| beside);
    if (!with_header or at + 1 != st.column_count) return widest;
    const info = user32.snapshotWindowInfo(st.hwnd) orelse return widest;
    const rect = info.rect orelse return widest;
    // The header and the scroll bar of the FLTK UI, inside edges of 2 pixels.
    const LVS_NOCOLUMNHEADER = 0x4000;
    const header: i64 = if (@as(u32, @bitCast(info.style)) & LVS_NOCOLUMNHEADER != 0) 0 else 17;
    const scrolls = @as(i64, st.count) * row_height + header > @as(i64, rect.bottom) - rect.top - 4;
    var left = @as(i64, rect.right) - rect.left - 4 - @as(i64, if (scrolls) 16 else 0);
    for (st.columns[0..at]) |before| left -= before.width;
    return @max(widest, std.math.lossyCast(i32, left));
}

/// The LVM_* messages about columns, null for any other. Partially implemented:
/// a column has a text, a width and an alignment, no image and no own order.
fn handleColumnMsg(st: *ListBoxState, msg: u32, wParam: usize, lParam: isize) ?isize {
    const Op = enum { insert, set, get, remove, width, set_width };
    const op: Op, const wide: bool = switch (msg) {
        0x1019 => .{ .get, false }, // LVM_GETCOLUMNA
        0x105F => .{ .get, true },
        0x101A => .{ .set, false }, // LVM_SETCOLUMNA
        0x1060 => .{ .set, true },
        0x101B => .{ .insert, false }, // LVM_INSERTCOLUMNA
        0x1061 => .{ .insert, true },
        0x101C => .{ .remove, false }, // LVM_DELETECOLUMN
        0x101D => .{ .width, false }, // LVM_GETCOLUMNWIDTH
        0x101E => .{ .set_width, false }, // LVM_SETCOLUMNWIDTH
        else => return null,
    };
    const failed: isize = if (op == .insert) -1 else 0;
    const asked = w32val(wParam);
    if (asked < 0 or (op == .insert and st.column_count == max_columns)) return failed;
    // One is inserted before the column in wParam, or after the last.
    const at: usize = if (op == .insert) @min(@as(usize, @intCast(asked)), st.column_count) else @intCast(asked);
    if (op != .insert and at >= st.column_count) return failed;
    const LVCF_FMT = 1;
    const LVCF_WIDTH = 2;
    const LVCF_TEXT = 4;
    // LVCOLUMN: mask, fmt, cx, pszText, cchTextMax, iSubItem.
    const given: ?[*]align(1) u32 = if (lParam == 0) null else @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
    const column = &st.columns[at];
    switch (op) {
        .width => return column.width,
        .set_width => {
            const width: i32 = @as(i16, @truncate(l32val(lParam)));
            column.width = if (width >= 0) width else fittedWidth(st, at, width == -2);
        },
        .remove => {
            std.mem.copyForwards(Column, st.columns[at .. st.column_count - 1], st.columns[at + 1 .. st.column_count]);
            st.column_count -= 1;
            for (0..st.count) |row| editCells(st, row, at, .remove);
            if (st.count > 0) rowsChanged(st);
        },
        .get => {
            const to = given orelse return failed;
            if (to[0] & LVCF_FMT != 0) to[1] = @bitCast(column.format);
            if (to[0] & LVCF_WIDTH != 0) to[2] = @bitCast(column.width);
            if (to[0] & LVCF_TEXT != 0 and to[3] != 0) _ = copyTextToGuest(column.text[0..column.len], to[3], std.math.lossyCast(i32, to[4]), wide);
            return 1;
        },
        .insert, .set => {
            if (op == .insert) {
                std.mem.copyBackwards(Column, st.columns[at + 1 .. st.column_count + 1], st.columns[at..st.column_count]);
                column.* = .{};
                st.column_count += 1;
                // The first text of a row is the item's own and stays.
                for (0..st.count) |row| editCells(st, row, @max(at, 1), .insert);
                if (st.count > 0) rowsChanged(st);
            }
            const from = given orelse if (op == .insert) return @intCast(at) else return failed;
            if (from[0] & LVCF_FMT != 0) column.format = @intCast(from[1] & 3); // LVCFMT_JUSTIFYMASK
            if (from[0] & LVCF_WIDTH != 0) column.width = @max(@as(i32, @bitCast(from[2])), 0);
            if (from[0] & LVCF_TEXT != 0 and from[3] != 0) {
                var buf: LbText = undefined;
                column.len = @intCast(text_utils.copyCString(&column.text, user32.guestText(from[3], wide, &buf)));
                std.mem.replaceScalar(u8, column.text[0..column.len], '\n', ' ');
            }
        },
    }
    notifyColumns(st);
    return if (op == .insert) @intCast(at) else 1;
}

/// Adds a row before the one at `idx`, or at the end when there is none; -1 is the
/// end. The rows from there on move down, and the selection with its row. The new
/// one's index, null for no room.
pub fn insertRow(st: *ListBoxState, idx: i32, row: *const Row) ?i32 {
    if (st.count >= st.rows.len) return null;
    const at: usize = if (idx < 0) st.count else @min(@as(usize, @intCast(idx)), st.count);
    std.mem.copyBackwards(Row, st.rows[at + 1 .. st.count + 1], st.rows[at..st.count]);
    st.rows[at] = row.*;
    st.handles +|= 1;
    st.rows[at].handle = st.handles;
    st.count += 1;
    if (st.cursor >= at) st.cursor += 1;
    rowsChanged(st);
    return @intCast(at);
}

/// Adds a tab to a tab control of our own.
pub fn addTab(hwnd: usize, text: []const u8, image: i32) void {
    const st = listBoxStateOf(hwnd) orelse return;
    var row: Row = .{};
    row.store(text);
    row.images[0] = imageNumber(@bitCast(image));
    if (insertRow(st, -1, &row) != null and st.count == 1) st.cursor = 0;
}

fn listBoxAddString(st: *ListBoxState, idx: i32, text: []const u8) ?i32 {
    var row: Row = .{};
    row.store(text);
    return insertRow(st, idx, &row);
}

/// The order of two texts without regard to case.
fn compareTexts(a: []const u8, b: []const u8) std.math.Order {
    var i: nfd.FoldedIter = .{ .text = a };
    var j: nfd.FoldedIter = .{ .text = b };
    while (true) {
        const left = i.next(text_utils.foldCodepoint) orelse return if (j.next(text_utils.foldCodepoint) == null) .eq else .lt;
        const right = j.next(text_utils.foldCodepoint) orelse return .gt;
        if (left != right) return std.math.order(left, right);
    }
}

/// Where a text belongs among the sorted rows below `parent`, -1 for the end.
fn sortedPlace(st: *const ListBoxState, parent: u32, text: []const u8, descending: bool) i32 {
    for (st.rows[0..st.count], 0..) |*row, i| {
        if (row.parent == parent and compareTexts(text, cellOf(row.slice(), 0)) == @as(std.math.Order, if (descending) .gt else .lt)) return @intCast(i);
    }
    return -1;
}

/// How the guest or the texts order two rows.
const RowOrder = union(enum) {
    texts,
    /// PFNLVCOMPARE or PFNTVCOMPARE, and the value it gets back. It compares the
    /// lParams of the rows, with `by_index` their places.
    guest: struct { proc: usize, value: u32, by_index: bool = false },

    fn after(order: RowOrder, st: *const ListBoxState, a: u16, b: u16) bool {
        const left = &st.rows[a];
        const right = &st.rows[b];
        switch (order) {
            .texts => return compareTexts(left.slice(), right.slice()) == .gt,
            .guest => |guest| {
                const pair: [2]u32 = if (guest.by_index) .{ a, b } else .{ left.param, right.param };
                return @as(i32, @bitCast(@import("../com.zig").callGuest(guest.proc, .{ pair[0], pair[1], guest.value }))) > 0;
            },
        }
    }
};

/// Sorts the rows below `parent`; each keeps its own children. False without memory,
/// or when the guest's comparison changes the rows. A merge sort ends even if that
/// comparison contradicts itself.
fn sortRows(st: *ListBoxState, parent: u32, order: RowOrder) bool {
    const allocator = runtime.gpa();
    const places = allocator.alloc(u16, @as(usize, st.count) * 3) catch return false;
    defer allocator.free(places);
    var found: usize = 0;
    for (st.rows[0..st.count], 0..) |*row, i| if (row.parent == parent) {
        places[found] = @intCast(i);
        found += 1;
    };
    var from = places[st.count..][0..found];
    var to = places[@as(usize, st.count) * 2 ..][0..found];
    @memcpy(from, places[0..found]);
    const before = .{ st.count, st.handles, st.hwnd };
    var run: usize = 1;
    while (run < found) : (run *= 2) {
        var start: usize = 0;
        while (start < found) : (start += 2 * run) {
            const middle = @min(start + run, found);
            const end = @min(start + 2 * run, found);
            var left = start;
            var right = middle;
            for (to[start..end]) |*place| {
                const take_right = left == middle or (right < end and order.after(st, from[left], from[right]));
                if (!std.meta.eql(before, .{ st.count, st.handles, st.hwnd })) return false;
                const next = if (take_right) &right else &left;
                place.* = from[next.*];
                next.* += 1;
            }
        }
        std.mem.swap([]u16, &from, &to);
    }
    const sorted = allocator.alloc(Row, found) catch return false;
    defer allocator.free(sorted);
    for (sorted, from) |*row, at| row.* = st.rows[at];
    const selected = st.handleAt(st.cursor);
    for (sorted, places[0..found]) |*row, at| st.rows[at] = row.*;
    st.cursor = if (st.indexOf(selected)) |i| @intCast(i) else -1;
    rowsChanged(st);
    return true;
}

/// LPSTR_TEXTCALLBACK: the parent has the text.
const text_callback = 0xFFFF_FFFF;

/// Where the item struct of a common control keeps its text, image and lParam, and
/// the mask bits for them.
const ItemLayout = struct { mask: u32 = 1, ptr: usize, size: usize, param_mask: u32 = 4, param: usize, image_mask: u32 = 2, image: usize };

/// The messages of a common control that carry an item struct: LVITEM, TVITEM,
/// TCITEM or HDITEM.
const ItemOp = enum { insert, set, get };

/// The wide form and the ANSI form of a message do the same but for the text.
/// `text_only` marks the LVM_*ITEMTEXT pair, which passes the item in wParam and
/// needs no mask.
fn itemMessage(msg: u32) ?struct { op: ItemOp, wide: bool, text_only: bool = false } {
    return switch (msg) {
        0x1005, 0x1305, 0x110C, 0x1203 => .{ .op = .get, .wide = false }, // LVM_, TCM_, TVM_, HDM_GETITEMA
        0x104B, 0x133C, 0x113E, 0x120B => .{ .op = .get, .wide = true },
        0x1006, 0x1306, 0x110D, 0x1204 => .{ .op = .set, .wide = false }, // SETITEMA
        0x104C, 0x133D, 0x113F, 0x120C => .{ .op = .set, .wide = true },
        0x1007, 0x1307, 0x1100, 0x1201 => .{ .op = .insert, .wide = false }, // INSERTITEMA
        0x104D, 0x133E, 0x1132, 0x120A => .{ .op = .insert, .wide = true },
        0x102D => .{ .op = .get, .wide = false, .text_only = true }, // LVM_GETITEMTEXTA
        0x1073 => .{ .op = .get, .wide = true, .text_only = true },
        0x102E => .{ .op = .set, .wide = false, .text_only = true }, // LVM_SETITEMTEXTA
        0x1074 => .{ .op = .set, .wide = true, .text_only = true },
        else => null,
    };
}

/// Partially implemented: an item has its text, that of a list view in every
/// column, its image, its lParam and its state as far as the control has one.
fn handleItemMsg(st: *ListBoxState, class: enum { tab, list, tree, header }, msg: u32, wParam: usize, lParam: isize) ?isize {
    const what = itemMessage(msg) orelse return null;
    // Only these two tell a failed insertion with -1; a tree gives NULL.
    const failed: isize = if (what.op == .insert and class != .tree) -1 else 0;
    if (lParam == 0) return failed;
    const layout: ItemLayout = switch (class) {
        .tab => .{ .ptr = 12, .size = 16, .param_mask = 8, .param = 24, .image = 20 },
        .list => .{ .ptr = 20, .size = 24, .param = 32, .image = 28 },
        .tree => .{ .ptr = 16, .size = 20, .param = 36, .image = 24 },
        .header => .{ .mask = 2, .ptr = 8, .size = 16, .param = 24, .image_mask = 0x20, .image = 28 },
    };
    // TVINSERTSTRUCT has the parent and the place before the item.
    const start: usize = if (class == .tree and what.op == .insert) 8 else 0;
    const item: [*]align(1) u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)) + start));
    // A list view and a tree name the item in the struct, not in wParam.
    const index: i32 = switch (class) {
        .tree => if (what.op == .insert) -1 else if (st.indexOf(item[1])) |i| @intCast(i) else -1,
        .list => if (what.text_only) w32val(wParam) else @bitCast(item[1]),
        else => w32val(wParam),
    };
    const column: usize = if (class == .list) item[2] else 0;
    // Only text needs the column: programs read an lParam with iSubItem unset.
    const no_column = column > 0 and column >= st.column_count;
    if (no_column and what.op != .get) return failed;
    const text_ptr = item[layout.ptr / 4];
    const asked = if (what.text_only) layout.mask else item[0];
    const asks_text = asked & layout.mask != 0 and text_ptr == text_callback;
    const has_text = asked & layout.mask != 0 and text_ptr != 0 and !asks_text;
    const has_param = asked & layout.param_mask != 0;
    const has_image = asked & layout.image_mask != 0 and column == 0;
    const TVIF_SELECTEDIMAGE = 0x20;
    const TVIF_CHILDREN = 0x40;
    const has_state = asked & 8 != 0; // LVIF_STATE, TVIF_STATE
    var buf: LbText = undefined;
    if (what.op == .get) {
        const known = st.rowAt(index);
        if (known) |row| {
            if (has_param) item[layout.param / 4] = row.param;
            if (has_image) item[layout.image / 4] = @bitCast(@as(i32, row.images[0]));
            if (class == .list and has_state) item[3] = rowState(st, index) & item[4];
            if (class == .tree) {
                if (has_state) item[2] = rowState(st, index) & item[3];
                if (asked & TVIF_SELECTEDIMAGE != 0) item[7] = @bitCast(@as(i32, row.images[1]));
                if (asked & TVIF_CHILDREN != 0) item[8] = @intFromBool(row.parental or st.hasChildren(row.handle));
            }
        }
        if (!has_text) return @intFromBool(known != null);
        const row = if (known) |row| row.slice() else "";
        const text = if (no_column) "" else if (class == .list) cellOf(row, column) else row;
        const n = copyTextToGuest(text, text_ptr, @intCast(@min(item[layout.size / 4], std.math.maxInt(i32))), what.wide);
        return if (what.text_only) n else @intFromBool(known != null);
    }
    const text = if (has_text) user32.guestText(text_ptr, what.wide, &buf) else "";
    var made: Row = .{};
    const row = if (what.op == .insert) &made else st.rowAt(index) orelse return 0;
    if (what.op == .insert and ((index < 0 and class != .tree) or column > 0)) return failed;
    if (has_param) row.param = item[layout.param / 4];
    if (has_image) {
        const I_IMAGECALLBACK = 0xFFFF_FFFF;
        row.asks_image = item[layout.image / 4] == I_IMAGECALLBACK and (class == .list or class == .tree);
        row.images[0] = imageNumber(item[layout.image / 4]);
    }
    if (class == .tree) {
        if (asked & TVIF_SELECTEDIMAGE != 0) row.images[1] = imageNumber(item[7]);
        if (asked & TVIF_CHILDREN != 0) row.parental = item[8] != 0;
        if (has_state) row.open = if (what.op == .insert or item[3] & TVIS_EXPANDED != 0) item[2] & TVIS_EXPANDED != 0 else row.open;
        if (has_state and item[3] & LVIS_STATEIMAGEMASK != 0) row.state_image = @truncate(item[2] >> 12);
    }
    // A cell the program never gives a text is one it is asked for.
    if (what.op == .insert and class == .list) row.asks_text = ~@as(u32, 1);
    if (asked & layout.mask != 0) {
        const bit = @as(u32, 1) << @intCast(column);
        row.asks_text = if (asks_text) row.asks_text | bit else row.asks_text & ~bit;
    }
    if (what.op == .insert) {
        if (class == .list and has_state and item[4] & LVIS_STATEIMAGEMASK != 0) row.state_image = @truncate(item[3] >> 12);
        if (row.state_image == 0 and (class == .list or class == .tree) and st.hasChecks()) row.state_image = 1;
        if (class == .list) storeCell(row, text) else row.store(text);
        const at = insertRow(st, placeOf(st, class == .tree, row, index, lParam), row) orelse return failed;
        if (class == .tab and st.count == 1) st.cursor = 0;
        st.wide = what.wide;
        if (class == .list and has_state) _ = setRowState(st, at, item[3], item[4]);
        return if (class == .tree) @intCast(st.handleAt(at)) else at;
    }
    if (has_text) if (class == .list) setCell(st, @intCast(index), column, text) else row.store(text);
    if (class == .list and has_state) _ = setRowState(st, index, item[3], item[4]);
    if (class == .tree and has_state and item[3] & item[2] & LVIS_SELECTED != 0) selectRow(st, index);
    if (asked & layout.mask != 0 or has_image or (class == .tree and asked & ~@as(u32, 4 | 0x10) != 0)) rowsChanged(st);
    return 1;
}

const LVS_EX_CHECKBOXES = 4;
const LVIS_SELECTED = 2; // TVIS_SELECTED too
const LVIS_STATEIMAGEMASK = 0xF000; // TVIS_STATEIMAGEMASK too
const TVIS_EXPANDED = 0x20;

/// LVIS_FOCUSED and LVIS_SELECTED, or TVIS_SELECTED and TVIS_EXPANDED, and the state
/// image.
fn rowState(st: *const ListBoxState, index: i32) u32 {
    const row = st.rowAt(index) orelse return 0;
    return marksOf(st, takesSeveral(st.hwnd), index) | @as(u32, if (row.open) TVIS_EXPANDED else 0) | @as(u32, row.state_image) << 12;
}

/// Whether a list has a selection of any number of rows, the `cursor` being the one with the
/// focus. Else the row at the cursor is the selected one.
pub fn takesSeveral(hwnd: usize) bool {
    const style = window.styleOf(hwnd);
    if (isOfClass(hwnd, "SysListView32")) return style & 4 == 0; // LVS_SINGLESEL
    return style & 0x808 != 0 and isOfClass(hwnd, "ListBox"); // LBS_MULTIPLESEL, LBS_EXTENDEDSEL
}

/// LVIS_FOCUSED and LVIS_SELECTED of a row.
fn marksOf(st: *const ListBoxState, several: bool, index: i32) u2 {
    const focused = st.cursor == index;
    const selected = if (several) (st.rowAt(index) orelse return 0).selected else focused;
    return @as(u2, @intFromBool(focused)) | @as(u2, @intFromBool(selected)) << 1;
}

/// Where a button of the mouse last went down on a list view or a tree, in its client area.
/// `listbox_mutex` guards it.
var last_hit: struct { hwnd: usize = 0, item: i32 = -1, column: i32 = 0, x: i32 = 0, y: i32 = 0 } = .{};

/// See `renderer.on_row_hit`.
pub fn rowHit(ctrl_id: u32, item: i32, column: i32) void {
    const control = frontendControl(ctrl_id, &.{ "SysListView32", "SysTreeView32" }) orelse return;
    const front, const area = .{ window.clientArea(window.frontWindow()), window.clientArea(control.hwnd) };
    renderer.input_mutex.lock();
    const x, const y = .{ renderer.last_mouse_x, renderer.last_mouse_y };
    renderer.input_mutex.unlock();
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    last_hit = .{ .hwnd = control.hwnd, .item = item, .column = column, .x = front.left +% x -% area.left, .y = front.top +% y -% area.top };
}

/// LVM_HITTEST, LVM_SUBITEMHITTEST and TVM_HITTEST. Partially implemented: the frontend
/// places the rows, so only the point last clicked has one. The index of the item.
fn hitTest(st: *const ListBoxState, lParam: isize, is_tree: bool, with_column: bool) i32 {
    if (lParam == 0) return -1;
    // The point, then flags, item and column.
    const info: [*]align(1) i32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
    listbox_mutex.lock();
    const last = last_hit;
    listbox_mutex.unlock();
    const near = last.hwnd == st.hwnd and @abs(@as(i64, info[0]) - last.x) <= 2 and @abs(@as(i64, info[1]) - last.y) <= 2;
    const item: i32 = if (near and st.rowAt(last.item) != null) last.item else -1;
    info[2] = if (item < 0) 1 else 4; // LVHT_NOWHERE, LVHT_ONITEMLABEL; TVHT_* too
    info[3] = if (is_tree) @bitCast(st.handleAt(item)) else item;
    if (with_column) info[4] = if (item < 0) 0 else last.column;
    return item;
}

/// The first row from `from` on with all of the marks, -1 for none.
fn nextMarked(st: *const ListBoxState, several: bool, from: i32, marks: u2) i32 {
    var at = @max(from, 0);
    while (at < st.count) : (at += 1) if (marksOf(st, several, at) & marks == marks) return at;
    return -1;
}

fn selectedCount(st: *const ListBoxState, several: bool) i32 {
    var count: i32 = 0;
    for (0..st.count) |i| count += marksOf(st, several, @intCast(i)) >> 1;
    return count;
}

/// The row that a click just hit, -1 for none: a click beside the rows selects nothing.
fn struckRow(st: *const ListBoxState) i32 {
    return if (marksOf(st, takesSeveral(st.hwnd), st.cursor) & LVIS_SELECTED != 0) st.cursor else -1;
}

/// Selects a row, or none, and tells the parent. In the page nobody is told.
fn selectRow(st: *ListBoxState, index: i32) void {
    if (st.cursor == index) return;
    setCursor(st, index);
    if (!renderer.placesControls()) return;
    if (user32.snapshotWindowInfo(st.hwnd)) |info| user32.postMessageOnce(info.parent, WM_NOTIFY, @as(u32, @bitCast(info.ctrl_id)), 0);
}

/// LVM_SETITEMSTATE. -1 is all items.
fn setRowState(st: *ListBoxState, at: i32, value: u32, mask: u32) isize {
    if (at < -1 or at >= st.count) return 0;
    const several = takesSeveral(st.hwnd);
    if (mask & LVIS_SELECTED != 0) {
        if (several) markRows(st, if (at < 0) 0 else at, if (at < 0) st.count - 1 else at, value & LVIS_SELECTED != 0) else if (value & LVIS_SELECTED != 0) selectRow(st, @max(at, 0)) else if (at == -1 or at == st.cursor) selectRow(st, -1);
    }
    if (several and mask & 1 != 0) { // LVIS_FOCUSED
        if (value & 1 != 0 and at >= 0) selectRow(st, at) else if (value & 1 == 0 and (at == -1 or at == st.cursor)) selectRow(st, -1);
    }
    if (mask & LVIS_STATEIMAGEMASK != 0) setStateImage(st.hwnd, at, @truncate(value >> 12));
    return 1;
}

/// Selects or deselects the rows from `first` to `last` of a list that takes several, and
/// tells the parent of a list view.
fn markRows(st: *ListBoxState, first: i32, last: i32, selected: bool) void {
    var at = @max(first, 0);
    var changed = false;
    while (at <= last and at < st.count) : (at += 1) {
        const row = &st.rows[@intCast(at)];
        changed = changed or row.selected != selected;
        row.selected = selected;
    }
    if (!changed) return;
    rowsChanged(st);
    if (!renderer.placesControls() or !isOfClass(st.hwnd, "SysListView32")) return;
    if (user32.snapshotWindowInfo(st.hwnd)) |info| user32.postMessageOnce(info.parent, WM_NOTIFY, @as(u32, @bitCast(info.ctrl_id)), 0);
}

/// See `renderer.on_row_select`.
pub fn rowSelected(ctrl_id: u32, item: i32, selected: bool) void {
    const control = frontendControl(ctrl_id, &.{ "SysListView32", "ListBox" }) orelse return;
    const st = listbox_states.find(control.hwnd) orelse return;
    if (st.rowAt(item)) |row| row.selected = selected;
}

/// A list view has another view, which may show other images.
pub fn viewChanged(hwnd: usize) void {
    if (!isOfClass(hwnd, "SysListView32")) return;
    const st = listbox_states.find(hwnd) orelse return;
    renderer.setListPictures(controlIdOf(hwnd), false, .{ 0, 0 }, "");
    notifyColumns(st);
    rowsChanged(st);
}

/// Changes the state image of a row, or of all for -1. Guest threads only: the parent of a
/// list view hears of each.
fn setStateImage(hwnd: usize, at: i32, image: u4) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    var next: usize = @intCast(@max(at, 0));
    while (listbox_states.find(hwnd)) |st| : (next += 1) {
        const row = st.rowAt(@intCast(next)) orelse return;
        const old = rowState(st, @intCast(next));
        if (row.state_image != image) {
            row.state_image = image;
            rowsChanged(st);
            const change = [_]u32{ @intCast(next), 0, rowState(st, @intCast(next)), old, 8, 0, 0, row.param }; // LVIF_STATE
            if (!isTree(hwnd)) _ = sendNotice(info.parent, hwnd, info.ctrl_id, -101, &change); // LVN_ITEMCHANGED
        }
        if (at != -1) return;
    }
}

/// See `renderer.on_row_check`.
pub fn rowChecked(ctrl_id: u32, item: i32) void {
    const control = frontendControl(ctrl_id, &.{ "SysListView32", "SysTreeView32" }) orelse return;
    if (item < 0 or item >= rows.max_rows) return;
    user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), check_notice + @as(isize, item));
}

/// On the guest's thread: the user clicked a state image, or pressed the space bar.
fn toggleCheck(hwnd: usize, item: i32) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const handle = (listbox_states.find(hwnd) orelse return).handleAt(item);
    if (isTree(hwnd)) _ = sendNotice(info.parent, hwnd, info.ctrl_id, -2, &.{}); // NM_CLICK
    const st = listbox_states.find(hwnd) orelse return;
    const row = st.rowAt(item) orelse return;
    if (row.handle != handle or !st.hasChecks()) return;
    setStateImage(hwnd, item, if (row.state_image == 2) 1 else 2);
}

/// Where a new item goes. A tree names its parent, stored in `row`, and the item it
/// follows; a sorted list view ignores the index.
fn placeOf(st: *const ListBoxState, in_tree: bool, row: *Row, index: i32, lParam: isize) i32 {
    if (!in_tree) {
        const style: u32 = if (user32.snapshotWindowInfo(st.hwnd)) |info| @bitCast(info.style) else 0;
        const order = style & 0x30; // LVS_SORTASCENDING, LVS_SORTDESCENDING
        return if (order == 0 or !isOfClass(st.hwnd, "SysListView32")) index else sortedPlace(st, 0, row.slice(), order == 0x20);
    }
    const insertion: *align(1) const [2]u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
    // TVI_ROOT is no handle; neither is one this tree never gave.
    const parent = st.indexOf(insertion[0]);
    row.parent = if (parent == null) 0 else insertion[0];
    return switch (insertion[1]) {
        0xFFFF_0001 => if (parent) |i| @intCast(i + 1) else 0, // TVI_FIRST
        0xFFFF_0003 => sortedPlace(st, row.parent, row.slice(), false), // TVI_SORT
        else => |after| if (st.indexOf(after)) |i| @intCast(i + 1) else -1, // TVI_LAST
    };
}

/// Stores the text of a list view's first column, in which a tab has no meaning.
fn storeCell(row: *Row, text: []const u8) void {
    row.store(text);
    std.mem.replaceScalar(u8, row.text[0..row.len], '\t', ' ');
}

/// Changes the text of a list view row in `column`.
fn setCell(st: *ListBoxState, at: usize, column: usize, text: []const u8) void {
    var cell: Row = .{};
    storeCell(&cell, text);
    editCells(st, at, column, .{ .set = cell.slice() });
}

/// TVM_GETNEXTITEM: the handle of the item in relation `flag` to `handle`, 0 for
/// none. Partially implemented: nothing for the visible items and the drop target.
fn nextTreeItem(st: *const ListBoxState, flag: usize, handle: u32) isize {
    const TVGN_PREVIOUS = 2;
    if (flag == 9) return @intCast(st.handleAt(st.cursor)); // TVGN_CARET
    const from = st.indexOf(handle) orelse if (flag == 0) 0 else return 0;
    const parent: u32, const first, const last = switch (flag) {
        0 => .{ 0, 0, st.count }, // TVGN_ROOT
        1 => .{ st.rows[from].parent, from + 1, st.count }, // TVGN_NEXT
        TVGN_PREVIOUS => .{ st.rows[from].parent, 0, from },
        3 => return @intCast(st.rows[from].parent), // TVGN_PARENT
        4 => .{ handle, 0, st.count }, // TVGN_CHILD
        else => return 0,
    };
    var found: u32 = 0;
    for (st.rows[first..last]) |*row| if (row.parent == parent) {
        found = row.handle;
        if (flag != TVGN_PREVIOUS) break; // The nearest one before is the last.
    };
    return @intCast(found);
}

/// TVM_DELETEITEM: the items below it go too. A selection among them moves to the
/// next item, the one before or the parent.
fn deleteTreeItem(st: *ListBoxState, handle: u32) isize {
    if (st.indexOf(handle) == null) return 0;
    const selected = st.handleAt(st.cursor);
    const lost = selected == handle or (selected != 0 and st.isBelow(@intCast(st.cursor), handle));
    const heir: isize = for ([_]usize{ 1, 2, 3 }) |flag| {
        const near = nextTreeItem(st, flag, handle);
        if (near != 0) break near;
    } else 0;
    var i: usize = st.count;
    while (i > 0) {
        i -= 1;
        if (st.isBelow(i, handle)) st.removeRow(i);
    }
    if (st.indexOf(handle)) |index| st.removeRow(index);
    const now: u32 = if (lost) @intCast(heir) else selected;
    st.cursor = if (st.indexOf(now)) |index| @intCast(index) else -1;
    if (lost) if (user32.snapshotWindowInfo(st.hwnd)) |info| if (renderer.placesControls()) user32.postMessageOnce(info.parent, WM_NOTIFY, @as(u32, @bitCast(info.ctrl_id)), 0);
    rowsChanged(st);
    return 1;
}

/// Opens or closes a tree item. With `ask` the parent hears TVN_ITEMEXPANDING, may
/// refuse or make the children, and then TVN_ITEMEXPANDED. The result is 0 for a missing
/// item and a refusal, 1 otherwise, also when nothing changes. Guest threads only.
fn expandTreeItem(hwnd: usize, handle: u32, open: bool, ask: bool) isize {
    const st = listbox_states.find(hwnd) orelse return 0;
    const row = &st.rows[st.indexOf(handle) orelse return 0];
    if (row.open == open) return 1;
    const asked: ?user32.WindowInfo = if (ask) user32.snapshotWindowInfo(hwnd) else null;
    const action: u32 = if (open) 2 else 1; // TVE_EXPAND, TVE_COLLAPSE
    if (asked) |info| {
        const answer = sendNotice(info.parent, hwnd, info.ctrl_id, if (st.wide) -454 else -405, &treeNotice(st, action, 0, handle));
        if (noticeAnswer(info.parent, answer)) {
            rowsChanged(listbox_states.find(hwnd) orelse return 0);
            return 0;
        }
    }
    const now = listbox_states.find(hwnd) orelse return 0;
    const found = now.indexOf(handle) orelse return 0;
    const parental = now.hasChildren(handle);
    if (!parental) now.rows[found].parental = false;
    now.rows[found].open = open and parental;
    rowsChanged(now);
    if (parental) if (asked) |info| {
        _ = sendNotice(info.parent, hwnd, info.ctrl_id, if (now.wide) -455 else -406, &treeNotice(now, action, 0, handle));
    };
    return 1;
}

/// NMTREEVIEW after its header: the action, the old and the new TVITEM of 10 words
/// each, and a point.
fn treeNotice(st: *const ListBoxState, action: u32, old: u32, new: u32) [23]u32 {
    var words: [23]u32 = @splat(0);
    words[0] = action;
    for ([_]usize{ 1, 11 }, [_]u32{ old, new }) |at, handle| {
        words[at] = 0x1C; // TVIF_HANDLE, TVIF_PARAM, TVIF_STATE
        words[at + 1] = handle;
        const index = st.indexOf(handle) orelse continue;
        words[at + 2] = rowState(st, @intCast(index));
        words[at + 9] = st.rows[index].param;
    }
    return words;
}

/// LVM_FINDITEM: LVFINDINFO has flags, a text and an lParam; the search starts after
/// `after`.
fn findListItem(st: *const ListBoxState, after: i32, lParam: isize, wide: bool) isize {
    if (lParam == 0) return -1;
    const info: *align(1) const [3]u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
    const LVFI_PARAM = 1;
    const LVFI_PARTIAL = 8;
    const LVFI_WRAP = 0x20;
    var buf: LbText = undefined;
    const by_param = info[0] & LVFI_PARAM != 0;
    const text = if (by_param or info[1] == 0) "" else user32.guestText(info[1], wide, &buf);
    const first: usize = if (after < 0) 0 else @min(@as(usize, @intCast(after)) + 1, st.count);
    for (0..if (info[0] & LVFI_WRAP != 0) st.count else st.count - first) |n| {
        const at = (first + n) % st.count;
        const row = &st.rows[at];
        const name = cellOf(row.slice(), 0);
        const hit = if (by_param) row.param == info[2] else if (info[0] & LVFI_PARTIAL != 0) listBoxStartsWith(name, text) else compareTexts(name, text) == .eq;
        if (hit) return @intCast(at);
    }
    return -1;
}

/// LVM_SETITEMCOUNT: how many rows a list view with LVS_OWNERDATA has. The parent is
/// asked for each. For another it is only a hint.
fn setVirtualRows(st: *ListBoxState, wanted: usize) isize {
    const style: u32 = if (user32.snapshotWindowInfo(st.hwnd)) |info| @bitCast(info.style) else 0;
    if (style & 0x1000 == 0) return 1; // LVS_OWNERDATA
    const known = st.count;
    st.count = @intCast(@min(wanted, st.rows.len));
    for (st.rows[0..st.count], 0..) |*row, i| {
        st.handles +|= 1;
        row.* = .{ .handle = st.handles, .asks_text = std.math.maxInt(u32), .asks_image = true, .selected = i < known and row.selected, .told = if (i < known) row.told else 0 };
        row.store("");
    }
    if (st.cursor >= st.count) st.cursor = -1;
    rowsChanged(st);
    return 1;
}

/// Handle ListBox (LB_*) messages. Returns null if the message isn't LB_*.
fn handleListBoxMsg(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) ?isize {
    var class_buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &class_buf) orelse return null;
    const is_lb = std.ascii.eqlIgnoreCase(class, "ListBox");
    const is_ex = std.ascii.eqlIgnoreCase(class, "ComboBoxEx32");
    const is_cb = is_ex or std.ascii.eqlIgnoreCase(class, "ComboBox");
    const is_tab = std.ascii.eqlIgnoreCase(class, "SysTabControl32");
    const is_lv = std.ascii.eqlIgnoreCase(class, "SysListView32") or std.ascii.eqlIgnoreCase(class, "SysListView");
    const is_tv = std.ascii.eqlIgnoreCase(class, "SysTreeView32");
    const is_hdr = std.ascii.eqlIgnoreCase(class, "SysHeader32");
    if (!is_lb and !is_cb and !is_tab and !is_lv and !is_tv and !is_hdr) return null;
    const st = listBoxStateOf(hWnd) orelse return null;
    const is_common = is_tab or is_lv or is_tv or is_hdr;
    if (is_ex) if (combo_ex.handle(st, Msg, wParam, lParam)) |result| return result;
    if (is_lv) if (handleColumnMsg(st, Msg, wParam, lParam)) |result| return result;
    if (is_common) if (handleItemMsg(st, if (is_tab) .tab else if (is_lv) .list else if (is_tv) .tree else .header, Msg, wParam, lParam)) |result| return result;

    // Normalize ComboBox (CB_*) / TabControl (TCM_*) / ListView (LVM_*) /
    // TreeView (TVM_*) / Header (HDM_*) message numbers onto the shared
    // item-list ops.
    const low: u32 = @truncate(@as(usize, @bitCast(lParam)));
    const op: u32 = if (is_hdr) switch (Msg) {
        0x1200 => 0x018B, // HDM_GETITEMCOUNT
        0x1202 => 0x0182, // HDM_DELETEITEM (returns TRUE)
        else => return 0,
    } else if (is_tv) switch (Msg) {
        // NULL or TVI_ROOT empties the tree.
        0x1101 => if (low == 0 or low == 0xFFFF_0000) 0x0184 else return deleteTreeItem(st, low), // TVM_DELETEITEM
        0x1102 => { // TVM_EXPAND
            const at = st.indexOf(low) orelse return 0;
            const open = switch (wParam & 3) {
                1 => false, // TVE_COLLAPSE
                2 => true, // TVE_EXPAND
                else => !st.rows[at].open,
            };
            // Of the program's own wishes only the first has children to make.
            return expandTreeItem(hWnd, low, open, renderer.placesControls() and st.rows[at].parental and !st.hasChildren(low));
        },
        0x1105 => 0x018B, // TVM_GETCOUNT
        0x1108 => return if (wParam < st.images.len) @bitCast(st.images[wParam]) else 0, // TVM_GETIMAGELIST
        0x1109 => return setImages(st, wParam, @bitCast(lParam)), // TVM_SETIMAGELIST
        0x110A => return nextTreeItem(st, wParam, low), // TVM_GETNEXTITEM
        0x110B => { // TVM_SELECTITEM
            const at: i32 = if (st.indexOf(low)) |i| @intCast(i) else -1;
            if (at < 0 and low != 0) return 0;
            setCursor(st, at);
            if (user32.snapshotWindowInfo(hWnd)) |info| sendSelectionNotice(info.parent, info.ctrl_id);
            return 1;
        },
        0x1111 => return @intCast(st.handleAt(hitTest(st, lParam, true, false))), // TVM_HITTEST
        0x1113 => return @intFromBool(sortRows(st, if (low == 0xFFFF_0000) 0 else low, .texts)), // TVM_SORTCHILDREN
        0x1114 => { // TVM_ENSUREVISIBLE
            reveal(st, if (st.indexOf(low)) |i| @intCast(i) else -1);
            return 0;
        },
        0x1115 => { // TVM_SORTCHILDRENCB: TVSORTCB has the parent, the procedure and its value
            if (lParam == 0) return 0;
            const by: *align(1) const [3]u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
            return @intFromBool(by[1] != 0 and sortRows(st, if (by[0] == 0xFFFF_0000) 0 else by[0], .{ .guest = .{ .proc = by[1], .value = by[2] } }));
        },
        0x1127 => return if (st.indexOf(@truncate(wParam))) |i| @as(i32, @bitCast(rowState(st, @intCast(i)) & low)) else 0, // TVM_GETITEMSTATE
        else => return null,
    } else if (is_lv) switch (Msg) {
        0x1002 => return if (wParam < st.images.len) @bitCast(st.images[wParam]) else 0, // LVM_GETIMAGELIST
        0x1003 => return setImages(st, wParam, @bitCast(lParam)), // LVM_SETIMAGELIST
        0x1004 => 0x018B, // LVM_GETITEMCOUNT
        0x1008 => 0x0182, // LVM_DELETEITEM (returns TRUE)
        0x1009 => 0x0184, // LVM_DELETEALLITEMS
        0x100D, 0x1053 => return findListItem(st, w32val(wParam), lParam, Msg == 0x1053), // LVM_FINDITEMA, LVM_FINDITEMW
        0x1012, 0x1039 => return hitTest(st, lParam, false, Msg == 0x1039), // LVM_HITTEST, LVM_SUBITEMHITTEST
        0x1013 => { // LVM_ENSUREVISIBLE
            reveal(st, w32val(wParam));
            return @intFromBool(st.rowAt(w32val(wParam)) != null);
        },
        0x1015, 0x102A => { // LVM_REDRAWITEMS, LVM_UPDATE
            invalidateRows(hWnd);
            return 1;
        },
        0x102F => return setVirtualRows(st, wParam), // LVM_SETITEMCOUNT
        // LVM_SORTITEMS, LVM_SORTITEMSEX
        0x1030, 0x1051 => return @intFromBool(low != 0 and sortRows(st, 0, .{ .guest = .{ .proc = low, .value = @truncate(wParam), .by_index = Msg == 0x1051 } })),
        0x1036 => { // LVM_SETEXTENDEDLISTVIEWSTYLE: wParam has the bits to change, 0 for all
            const mask: u32 = if (wParam == 0) std.math.maxInt(u32) else @truncate(wParam);
            const before = st.extended;
            st.extended = (before & ~mask) | (low & mask);
            if ((before ^ st.extended) & LVS_EX_CHECKBOXES != 0) {
                for (st.rows[0..st.count]) |*row| row.state_image = @intFromBool(st.hasChecks());
                if (st.count > 0) rowsChanged(st);
            }
            notifyColumns(st);
            return @intCast(before);
        },
        0x1037 => return @intCast(st.extended), // LVM_GETEXTENDEDLISTVIEWSTYLE
        // LVM_GETNEXTITEM: after wParam, with LVNI_FOCUSED and LVNI_SELECTED
        0x100C => return nextMarked(st, takesSeveral(hWnd), w32val(wParam) +| 1, @truncate(low)),
        0x102B => { // LVM_SETITEMSTATE
            if (lParam == 0) return 0;
            const item: [*]align(1) const u32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
            return setRowState(st, w32val(wParam), item[3], item[4]);
        },
        0x102C => return @as(i32, @bitCast(rowState(st, w32val(wParam)) & low)), // LVM_GETITEMSTATE
        0x1032 => return selectedCount(st, takesSeveral(hWnd)), // LVM_GETSELECTEDCOUNT
        0x1042, 0x1043 => return st.cursor, // LVM_GETSELECTIONMARK, LVM_SETSELECTIONMARK
        else => return null,
    } else if (is_tab) switch (Msg) {
        0x130C => 0x0186, // TCM_SETCURSEL (MSVC6: FIRST+12)
        0x130B => 0x0188, // TCM_GETCURSEL
        0x1304 => 0x018B, // TCM_GETITEMCOUNT
        0x1308 => 0x0182, // TCM_DELETEITEM
        0x1309 => 0x0184, // TCM_DELETEALLITEMS
        0x1302 => return @bitCast(st.images[0]), // TCM_GETIMAGELIST
        0x1303 => return setImages(st, 0, @bitCast(lParam)), // TCM_SETIMAGELIST
        else => return tabs.handle(hWnd, Msg, wParam, lParam, st.rows[0..st.count], st.images[0], st.cursor),
    } else if (is_cb) switch (Msg) {
        0x0143 => 0x0180, // CB_ADDSTRING
        0x014A => 0x0181, // CB_INSERTSTRING
        0x0144 => 0x0182, // CB_DELETESTRING
        0x014B => 0x0184, // CB_RESETCONTENT
        0x0146 => 0x018B, // CB_GETCOUNT
        0x0147 => 0x0188, // CB_GETCURSEL
        0x014E => 0x0186, // CB_SETCURSEL
        0x0148 => 0x0189, // CB_GETLBTEXT
        0x0149 => 0x018A, // CB_GETLBTEXTLEN
        0x014D => 0x018C, // CB_SELECTSTRING
        0x014C => 0x018F, // CB_FINDSTRING
        0x014F => return 1, // CB_SHOWDROPDOWN
        0x0150 => 0x0199, // CB_GETITEMDATA
        0x0151 => 0x019A, // CB_SETITEMDATA
        0x0152 => { // CB_GETDROPPEDCONTROLRECT
            if (lParam == 0) return 0;
            const rect: *align(1) user32.RECT = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
            _ = window.stub_GetWindowRect(hWnd, rect);
            if (user32.snapshotWindowInfo(hWnd)) |info| rect.bottom = @max(rect.bottom, rect.top +| info.list_height);
            return 1;
        },
        0x0157 => return 0, // CB_GETDROPPEDSTATE
        0x0158 => 0x01A2, // CB_FINDSTRINGEXACT
        else => return null,
    } else Msg;
    // What a failed request returns: FALSE from the common controls, LB_ERR or
    // CB_ERR (-1) from a list or combo box.
    const failed: isize = if (is_common) 0 else -1;
    const style: u32 = if (is_common) 0 else if (user32.snapshotWindowInfo(hWnd)) |info| @bitCast(info.style) else 0;
    // *_OWNERDRAWFIXED or *_OWNERDRAWVARIABLE without *_HASSTRINGS: a row has a value
    // in place of a text.
    const has_values = style & 0x30 != 0 and style & @as(u32, if (is_cb) 0x200 else 0x40) == 0;
    var text_buf: LbText = undefined;
    switch (op) {
        0x0180, 0x0181 => { // LB_ADDSTRING, LB_INSERTSTRING: -1 is the end
            const at = if (op == 0x0181) w32val(wParam) else -1;
            if (at < -1 or at > st.count) return failed;
            const LB_ERRSPACE = -2;
            var row: Row = .{};
            if (has_values) row.param = low else row.store(user32.guestText(@bitCast(lParam), wide, &text_buf));
            const sorted = op == 0x0180 and !has_values and style & @as(u32, if (is_cb) 0x100 else 2) != 0; // CBS_SORT, LBS_SORT
            return insertRow(st, if (sorted) sortedPlace(st, 0, row.slice(), false) else at, &row) orelse LB_ERRSPACE;
        },
        0x0182 => { // LB_DELETESTRING
            if (wParam >= st.count) return failed;
            const idx: i32 = @intCast(wParam);
            st.removeRow(wParam);
            // The selection follows its item, and goes with it except in a tab control.
            if (!is_tab and st.cursor == idx) {
                st.cursor = -1;
            } else if (st.cursor > idx or st.cursor >= st.count) st.cursor -= 1;
            rowsChanged(st);
            // TCM_DELETEITEM / LVM_DELETEITEM return TRUE (LB_DELETESTRING
            // returns the count).
            return if (is_common) @as(isize, 1) else @as(isize, st.count);
        },
        0x0184 => { // LB_RESETCONTENT
            st.count = 0;
            st.cursor = -1;
            st.emptied = true;
            st.reveal = -1;
            if (keepComboText(st, -1)) renderer.updateControlText(controlIdOf(hWnd), "");
            rowsChanged(st);
            return 1;
        },
        0x0186 => { // LB_SETCURSEL
            if (is_lb and takesSeveral(hWnd)) return -1;
            const prev = st.cursor;
            const new = w32val(wParam);
            if (new < -1 or new >= st.count) {
                if (is_cb) setCursor(st, -1); // Only a combo box drops its selection.
                return -1;
            }
            setCursor(st, new);
            // TCM_SETCURSEL returns the previous tab, the others the new one.
            return if (is_tab) prev else new;
        },
        // LB_SETSEL, LB_SELITEMRANGE and LB_SELITEMRANGEEX
        0x0185, 0x019B, 0x0183 => {
            if (!takesSeveral(hWnd)) return failed;
            const at = l32val(lParam);
            const first, const last, const on = switch (op) {
                0x0185 => .{ @max(at, 0), if (at == -1) st.count - 1 else at, wParam != 0 },
                0x019B => .{ @as(i32, @as(u16, @truncate(low))), @as(i32, @as(u16, @truncate(low >> 16))), wParam != 0 },
                else => .{ @min(at, w32val(wParam)), @max(at, w32val(wParam)), w32val(wParam) <= at },
            };
            if (op == 0x0185 and (at < -1 or at >= st.count)) return failed;
            markRows(st, first, last, on);
            if (op == 0x0185 and on and at >= 0) st.cursor = at;
            return 0;
        },
        0x0187 => return if (wParam < st.count) marksOf(st, is_lb and takesSeveral(hWnd), w32val(wParam)) >> 1 else failed, // LB_GETSEL
        0x0188 => return st.cursor, // LB_GETCURSEL
        0x0190 => return if (is_lb and takesSeveral(hWnd)) selectedCount(st, true) else failed, // LB_GETSELCOUNT
        0x0191 => { // LB_GETSELITEMS: wParam is the room at lParam
            if (!is_lb or !takesSeveral(hWnd)) return failed;
            if (wParam == 0 or lParam == 0) return 0;
            const out: [*]align(1) i32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
            var filled: usize = 0;
            var at: i32 = -1;
            while (filled < wParam) : (filled += 1) {
                at = nextMarked(st, true, at + 1, LVIS_SELECTED);
                if (at < 0) break;
                out[filled] = at;
            }
            return @intCast(filled);
        },
        0x019E => { // LB_SETCARETINDEX
            if (wParam >= st.count) return failed;
            setCursor(st, w32val(wParam));
            return 0;
        },
        0x019F => return @max(st.cursor, 0), // LB_GETCARETINDEX
        0x0189 => { // LB_GETTEXT
            if (wParam >= st.count or lParam == 0) return failed;
            const row = &st.rows[wParam];
            if (has_values) {
                @as(*align(1) u32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = row.param;
                return 4;
            }
            // The store is UTF-8 and the guest sized its buffer from
            // LB_GETTEXTLEN, so the reply is converted to CP1252 or UTF-16
            // here, like WM_GETTEXT.
            return copyTextToGuest(row.slice(), @bitCast(lParam), @as(i32, row.len) + 1, wide);
        },
        0x018A => { // LB_GETTEXTLEN
            if (wParam >= st.count) return failed;
            if (has_values) return 4;
            // In the unit LB_GETTEXT copies: the stored UTF-8 length
            // overcounts every accented letter.
            const text = st.rows[wParam].slice();
            return if (wide) @intCast(text_utils.utf16Len(text)) else user32.ansiLen(text);
        },
        0x018B => return @intCast(st.count), // LB_GETCOUNT
        // LB_SELECTSTRING and LB_FINDSTRING: the row that starts with lParam, which only
        // the first selects. LB_FINDSTRINGEXACT: the row that reads lParam.
        0x018C, 0x018F, 0x01A2 => {
            const wanted = if (has_values) "" else user32.guestText(@bitCast(lParam), wide, &text_buf);
            // wParam is the item before the first one searched, -1 for the
            // whole list; the search wraps around to it.
            const first: usize = if (wParam < st.count) wParam + 1 else 0;
            for (0..st.count) |n| {
                const at = (first + n) % st.count;
                const row = &st.rows[at];
                const hit = if (has_values) row.param == low else if (op == 0x01A2) compareTexts(row.slice(), wanted) == .eq else listBoxStartsWith(row.slice(), wanted);
                if (!hit) continue;
                if (op == 0x018C) setCursor(st, @intCast(at));
                return @intCast(at);
            }
            return failed;
        },
        0x0197 => { // LB_SETTOPINDEX
            if (wParam >= st.count) return failed;
            reveal(st, w32val(wParam));
            return 0;
        },
        0x0199 => return if (wParam < st.count) @as(i32, @bitCast(st.rows[wParam].param)) else failed, // LB_GETITEMDATA
        0x019A => { // LB_SETITEMDATA
            if (wParam >= st.count) return failed;
            st.rows[wParam].param = low;
            return 0;
        },
        else => return null,
    }
}

/// TVM_SETIMAGELIST, LVM_SETIMAGELIST and TCM_SETIMAGELIST: the list there was.
fn setImages(st: *ListBoxState, kind: usize, images: usize) isize {
    if (kind >= st.images.len) return 0;
    const before = st.images[kind];
    st.images[kind] = images;
    if (images == 0) renderer.setListPictures(controlIdOf(st.hwnd), kind == 2, .{ 0, 0 }, "");
    if (st.count > 0 and before != images) rowsChanged(st);
    return @bitCast(before);
}

/// Tells the parent of a tab control, list view or tree that its selection is
/// another one: TCN_SELCHANGE, LVN_ITEMCHANGED or TVN_SELCHANGED. Guest threads
/// only. Nothing where the UI does not follow the controls a program then makes
/// and destroys. Partially implemented: the parent cannot refuse.
pub fn sendSelectionNotice(parent: usize, ctrl_id: i32) void {
    if (!renderer.placesControls()) return;
    const hwnd = user32.childWithId(parent, ctrl_id);
    var class_buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hwnd, &class_buf) orelse return;
    const st = listBoxStateOf(hwnd) orelse return;
    if (std.ascii.eqlIgnoreCase(class, "SysListView32")) return tellRows(parent, hwnd, ctrl_id);
    const now = st.handleAt(st.cursor);
    if (now == st.notified) return;
    const before = st.notified;
    st.notified = now;
    if (std.ascii.eqlIgnoreCase(class, "SysTabControl32")) {
        _ = sendNotice(parent, hwnd, ctrl_id, -551, &.{});
    } else if (std.ascii.eqlIgnoreCase(class, "SysTreeView32")) {
        _ = sendNotice(parent, hwnd, ctrl_id, if (st.wide) -451 else -402, &treeNotice(st, 0, before, now));
    }
}

/// LVN_ITEMCHANGED for each row that lost the focus or the selection, then for each that
/// got it.
fn tellRows(parent: usize, hwnd: usize, ctrl_id: i32) void {
    const several = takesSeveral(hwnd);
    for ([_]bool{ false, true }) |gained| {
        var at: i32 = 0;
        // The parent may change or destroy the list.
        while (listbox_states.find(hwnd)) |st| : (at += 1) {
            const row = st.rowAt(at) orelse break;
            const now, const before = .{ marksOf(st, several, at), row.told };
            if (now == before or (now > before) != gained) continue;
            row.told = now;
            _ = sendNotice(parent, hwnd, ctrl_id, -101, &.{ @bitCast(at), 0, now, before, 8, 0, 0, row.param }); // LVIF_STATE
        }
    }
}

/// NMLISTVIEW after its header: item, column, new and old state, what changed, a
/// point, lParam.
fn listNotice(st: *const ListBoxState, index: i32) [8]u32 {
    const param = if (st.rowAt(index)) |row| row.param else 0;
    return .{ @bitCast(index), 0, if (index >= 0) 3 else 0, 0, 8, 0, 0, param }; // LVIS_FOCUSED, LVIS_SELECTED; LVIF_STATE
}

/// Sends WM_NOTIFY with an NMHDR and the words `after` it. The answer of the parent.
pub fn sendNotice(parent: usize, hwnd: usize, ctrl_id: i32, code: i32, after: []const u32) isize {
    const memory = shared.raw_alloc((3 + after.len) * 4) orelse return 0;
    defer shared.raw_free(memory);
    const notice: [*]align(1) u32 = @ptrCast(memory);
    @memcpy(notice[3 .. 3 + after.len], after);
    return notify(parent, hwnd, ctrl_id, code, notice);
}

/// Sends WM_NOTIFY with a struct in guest memory, whose NMHDR this fills in.
pub fn notify(parent: usize, hwnd: usize, ctrl_id: i32, code: i32, notice: [*]align(1) u32) isize {
    const proc = user32.windowProcOf(parent);
    if (proc == 0) return 0;
    notice[0] = @truncate(hwnd);
    notice[1] = @bitCast(ctrl_id);
    notice[2] = @bitCast(code);
    var err_flag: u32 = 0;
    return user32.callWndProcSafe(proc, parent, WM_NOTIFY, @as(u32, @bitCast(ctrl_id)), @bitCast(x86_memory.hostToGuest(@intFromPtr(notice))), &err_flag);
}

/// `sendNotice` with words the parent may change. Whether it answers TRUE.
pub fn askNotice(parent: usize, hwnd: usize, ctrl_id: i32, code: i32, after: []u32) bool {
    const memory = shared.raw_alloc((3 + after.len) * 4) orelse return false;
    defer shared.raw_free(memory);
    const notice: [*]align(1) u32 = @ptrCast(memory);
    @memcpy(notice[3 .. 3 + after.len], after);
    const answer = notify(parent, hwnd, ctrl_id, code, notice);
    @memcpy(after, notice[3 .. 3 + after.len]);
    return noticeAnswer(parent, answer);
}

/// Whether the parent answered a notice with TRUE. A dialog procedure leaves its
/// answer in DWL_MSGRESULT.
fn noticeAnswer(parent: usize, returned: isize) bool {
    if (returned == 0 or !dialog.wasDialog(parent)) return returned != 0;
    const info = user32.snapshotWindowInfo(parent) orelse return false;
    return std.mem.readInt(i32, info.extra[0..4], .little) != 0;
}

pub const WM_NOTIFY = 0x004E;
/// lParam of the WM_NOTIFY zine posts for a click on a SysLink.
const link_notice = max_columns + 1;
/// lParam of the WM_NOTIFY behind the messages of `menu.barOpens`.
pub const menu_notice = link_notice + 1;
/// lParam of the WM_NOTIFY of `rowsChanged`, and of a double click on a row.
const rows_notice = menu_notice + 1;
const open_notice = rows_notice + 1;
/// lParam of the WM_NOTIFY for a branch the user opened or closed: twice the index of
/// its item is added, and 1 when it opened.
const branch_notice = open_notice + 1;
/// The user pressed the upper arrow of an up-down control, the next one the lower.
const step_notice = branch_notice + 2 * rows.max_rows;
/// The pointer rests, see `tips.show`.
pub const tip_notice = step_notice + 2;
/// A click on a button of a toolbar: twice its place is added, and 1 for its arrow.
pub const tool_notice = tip_notice + 1;
/// See `date.tell`.
pub const date_notice = tool_notice + 128;
/// The user clicked the check box of the row whose index is added.
const check_notice = date_notice + 1;
/// Enter was pressed in the field of a ComboBoxEx32; the next one is Escape.
const end_notice = check_notice + rows.max_rows;
/// The user went to the control, or clicked a list view or a tree.
const focus_notice = end_notice + 2;
const click_notice = focus_notice + 1;
const last_notice = click_notice;

/// The user opened or closed a branch of a tree.
pub fn branchToggled(ctrl_id: u32, item: i32, open: bool) void {
    const control = frontendControl(ctrl_id, &.{"SysTreeView32"}) orelse return;
    if (item < 0 or item >= rows.max_rows) return;
    user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), branch_notice + 2 * @as(isize, item) + @intFromBool(open));
}

/// The user clicked a row of a list or tree twice.
pub fn rowOpened(ctrl_id: u32) void {
    if (frontendControl(ctrl_id, &.{"ListBox"})) |control| {
        if (control.style & 1 != 0) postNotification(&control, 2); // LBS_NOTIFY, LBN_DBLCLK
        return;
    }
    const control = frontendControl(ctrl_id, &.{ "SysListView32", "SysTreeView32" }) orelse return;
    user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), open_notice);
}

/// The user clicked the header of a column, or gave it another width.
pub fn columnTouched(ctrl_id: u32, column: i32, width: ?i32) void {
    const control = frontendControl(ctrl_id, &.{"SysListView32"}) orelse return;
    const st = listBoxStateOf(control.hwnd) orelse return;
    if (column < 0 or column >= st.column_count) return;
    if (width) |cx| {
        st.columns[@intCast(column)].width = @max(cx, 0);
    } else user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), column + 1);
}

/// Whether `msg` is one that zine posts for the guest's thread to fill in: the
/// frontend's word of a new selection (lParam 0) or of a click on a column (its
/// number, counted from 1), one of the `*_notice`s, or `owner_draw.invalidate`.
pub fn takeNotice(msg: *const user32.MSG) bool {
    if (@import("owner_draw.zig").take(msg)) return true;
    // No pointer is that low.
    if (msg.message != WM_NOTIFY or msg.lParam < 0 or msg.lParam > last_notice) return false;
    const ctrl_id: i32 = @bitCast(@as(u32, @truncate(msg.wParam)));
    const sender = user32.childWithId(msg.hwnd, ctrl_id);
    switch (msg.lParam) {
        0 => if (propsheet.handle(msg.hwnd, WM_NOTIFY, msg.wParam, 0) == null) sendSelectionNotice(msg.hwnd, ctrl_id),
        1...max_columns => { // NMLISTVIEW: no item, the column.
            const after = [_]u32{ @bitCast(@as(i32, -1)), @intCast(msg.lParam - 1), 0, 0, 0, 0, 0, 0 };
            _ = sendNotice(msg.hwnd, sender, ctrl_id, -108, &after); // LVN_COLUMNCLICK
        },
        link_notice => { // NMLINK: the first link, by its number.
            var after: [16 + (48 + 2083 + 32) * 2 / 4]u32 = @splat(0);
            after[0] = 1; // LIF_ITEMINDEX
            _ = sendNotice(msg.hwnd, sender, ctrl_id, -2, &after); // NM_CLICK
        },
        menu_notice => {
            showPendingRows(null);
            renderer.menu_ready.store(true, .release);
        },
        end_notice, end_notice + 1 => combo_ex.editEnded(msg.hwnd, sender, ctrl_id, @intCast(msg.lParam - end_notice + 2)), // CBENF_RETURN, CBENF_ESCAPE
        rows_notice => showPendingRows(msg.hwnd),
        focus_notice => window.moveFocus(sender),
        click_notice => {
            listbox_mutex.lock();
            const last = last_hit;
            listbox_mutex.unlock();
            const st = listbox_states.find(sender) orelse return true;
            const param = if (st.rowAt(last.item)) |row| row.param else 0;
            _ = sendNotice(msg.hwnd, sender, ctrl_id, -2, &.{ @bitCast(last.item), @bitCast(last.column), 0, 0, 0, @bitCast(last.x), @bitCast(last.y), param, 0 }); // NM_CLICK, an NMITEMACTIVATE
        },
        open_notice => {
            const st = listbox_states.find(sender) orelse return true;
            const after = listNotice(st, struckRow(st)); // A tree has only the header.
            const is_tree = isTree(sender);
            _ = sendNotice(msg.hwnd, sender, ctrl_id, -3, &after); // NM_DBLCLK
            if (!is_tree) _ = sendNotice(msg.hwnd, sender, ctrl_id, -114, &after); // LVN_ITEMACTIVATE
        },
        tip_notice => @import("tips.zig").show(@truncate(msg.wParam)),
        date_notice => date.tell(msg.hwnd, sender, ctrl_id),
        check_notice...end_notice - 1 => toggleCheck(sender, @intCast(msg.lParam - check_notice)),
        tool_notice...date_notice - 1 => {
            const code: usize = @intCast(msg.lParam - tool_notice);
            toolbar.picked(sender, code / 2, code % 2 == 1);
        },
        step_notice, step_notice + 1 => spin.step(sender, msg.lParam == step_notice),
        else => { // branch_notice
            const code: usize = @intCast(msg.lParam - branch_notice);
            const st = listbox_states.find(sender) orelse return true;
            _ = expandTreeItem(sender, st.handleAt(@intCast(code / 2)), code % 2 == 1, true);
        },
    }
    return true;
}

/// A row, tab or entry the user chose in the page: the guest reads it back and
/// hears LBN_SELCHANGE or CBN_SELCHANGE, a list box only with LBS_NOTIFY. The
/// common controls send what `sendSelectionNotice` does, or a plain WM_COMMAND from
/// the web page.
pub fn setListboxCursor(ctrl_id: u32, index: i32) void {
    const boxes = [_][]const u8{"ListBox"} ++ combo_classes;
    const common = [_][]const u8{ "SysTabControl32", "SysListView32", "SysTreeView32" };
    const box = frontendControl(ctrl_id, &boxes);
    if (frontendControl(ctrl_id, &.{ "SysLink", "Link Window" })) |link| return user32.postMessageTo(link.parent, WM_NOTIFY, @as(u32, @bitCast(link.ctrl_id)), link_notice);
    const control = box orelse frontendControl(ctrl_id, &common) orelse return;
    const st = listBoxStateOf(control.hwnd) orelse return;
    const none = index == -1 and renderer.placesControls() and isOfClass(control.hwnd, "SysListView32");
    if (!none and (index < 0 or index >= st.count)) return;
    st.cursor = index;
    // The page selects one row.
    if (!renderer.placesControls()) for (st.rows[0..st.count], 0..) |*row, i| {
        row.selected = i == @as(usize, @intCast(index));
    };
    _ = keepComboText(st, index);
    renderer.setControlSelection(false, control.id, index);
    if (box == null) {
        // The guest's thread fills in the struct. No guest posts this message.
        if (renderer.placesControls()) user32.postMessageTo(control.parent, WM_NOTIFY, @as(u32, @bitCast(control.ctrl_id)), 0) else user32.postCommand(ctrl_id);
        return;
    }
    const LBS_NOTIFY = 1;
    const is_combo = frontendControl(ctrl_id, boxes[1..]) != null;
    if (is_combo) postNotification(&control, 9); // CBN_SELENDOK
    if (is_combo or control.style & LBS_NOTIFY != 0) postNotification(&control, 1);
}

const ProgressState = struct { hwnd: usize, min: i32 = 0, max: i32 = 100, pos: i32 = 0, step: i32 = 10 };
var progress_states: HwndTable(ProgressState, 32) = .{};

fn progressStateOf(hwnd: usize) ?*ProgressState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return progress_states.findOrAdd(hwnd);
}

/// The parts of a status bar and their right edges (-1 = the bar's own).
const StatusState = struct {
    const max_parts = 256;
    hwnd: usize,
    parts: u16 = 1,
    edges: [max_parts]i32 = @splat(-1),
    /// SBT_* style of each part, and the value of an owner-drawn one.
    styles: [max_parts]u8 = @splat(0),
    values: [max_parts]u32 = @splat(0),
};
var status_states: HwndTable(StatusState, 8) = .{};

fn statusStateOf(hwnd: usize) ?*StatusState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return status_states.findOrAdd(hwnd);
}

/// Texts of the parts after the first, whose text is the window's own. The key
/// is the window handle and the part.
var status_texts: user32.TextStore(u64) = .{};

fn statusTextKey(hwnd: usize, part: usize) u64 {
    return @as(u64, hwnd) << 8 | part;
}

fn copyStatusText(hwnd: usize, part: usize, buf: []u8) []const u8 {
    return if (part == 0) user32.hwnd_texts.copy(hwnd, buf) else status_texts.copy(statusTextKey(hwnd, part), buf);
}

fn dropStatusText(hwnd: usize, st: *StatusState, part: usize) void {
    status_texts.remove(statusTextKey(hwnd, part));
    st.styles[part] = 0;
}

const SBT_OWNERDRAW: u32 = 0x10; // in the high byte, 0x1000

/// SB_SETTEXT: the low byte of wParam is the part, the next one the style. An
/// owner-drawn part has no text: lParam is the application's own value.
fn setStatusText(hwnd: usize, wParam: usize, text_ptr: usize, wide: bool) isize {
    const part = wParam & 0xFF;
    const style: u8 = @truncate(wParam >> 8);
    const st = statusStateOf(hwnd) orelse return 0;
    if (part >= st.parts and part != 0xFF) return 0; // 0xFF: SB_SIMPLEID
    st.styles[part] = style;
    st.values[part] = @truncate(text_ptr);
    var buf: [512]u8 = undefined;
    const text = if (text_ptr == 0 or (style & SBT_OWNERDRAW) != 0) "" else user32.guestText(text_ptr, wide, &buf);
    if (part == 0) user32.hwnd_texts.set(hwnd, text) else status_texts.set(statusTextKey(hwnd, part), text);
    // An undivided bar shows its text as the control's own.
    if (st.parts == 1) renderer.updateControlText(controlIdOf(hwnd), text) else renderer.setStatusBarText(part, text);
    return 1;
}

/// SB_GETTEXT and, with no buffer, SB_GETTEXTLENGTH: the length in the low word
/// and the style in the high word, or the value of an owner-drawn part.
fn statusText(hwnd: usize, wParam: usize, dst: usize, wide: bool) isize {
    const part = wParam & 0xFF;
    const st = statusStateOf(hwnd) orelse return 0;
    if ((st.styles[part] & SBT_OWNERDRAW) != 0) return @as(i32, @bitCast(st.values[part]));
    var buf: [512]u8 = undefined;
    const text = copyStatusText(hwnd, part, &buf);
    const len = if (wide) window.copyTextW(text, dst, buf.len + 1) else window.copyTextA(text, dst, buf.len + 1);
    return makeLong(len, @as(i32, st.styles[part]) << 8);
}

/// Handle common control messages (ListView, TabControl, StatusBar, ProgressBar, etc.)
/// Returns sensible default values so apps don't loop or crash.
pub fn handleCommonControlMsg(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) isize {
    var class_buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &class_buf) orelse "";
    if (std.ascii.eqlIgnoreCase(class, "msctls_statusbar32")) {
        return switch (Msg) {
            0x0401, 0x040B => setStatusText(hWnd, wParam, @bitCast(lParam), Msg == 0x040B), // SB_SETTEXTA/W
            0x0402, 0x040D => statusText(hWnd, wParam, @bitCast(lParam), Msg == 0x040D), // SB_GETTEXTA/W
            0x0403, 0x040C => statusText(hWnd, wParam, 0, Msg == 0x040C), // SB_GETTEXTLENGTHA/W
            0x0404 => blk: { // SB_SETPARTS: wParam = count, lParam = right edges
                if (wParam == 0 or wParam > StatusState.max_parts or lParam == 0) break :blk 0;
                const st = statusStateOf(hWnd) orelse break :blk 0;
                const edges: [*]align(1) const i32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                @memcpy(st.edges[0..wParam], edges[0..wParam]);
                defer renderer.setStatusBarEdges(st.edges[0..wParam]);
                // Guests send this on every resize: same count, same texts.
                if (st.parts == wParam) break :blk 1;
                for (wParam..@max(st.parts, wParam)) |part| dropStatusText(hWnd, st, part);
                st.parts = @intCast(wParam);
                // The frontend empties the parts it makes.
                renderer.setStatusBarParts(wParam);
                for (0..wParam) |part| {
                    var buf: [512]u8 = undefined;
                    const text = copyStatusText(hWnd, part, &buf);
                    if (text.len > 0) renderer.setStatusBarText(part, text);
                }
                break :blk 1;
            },
            0x0406 => blk: { // SB_GETPARTS: wParam = capacity, lParam = right edges
                const st = statusStateOf(hWnd) orelse break :blk 1;
                const n = @min(wParam, st.parts);
                if (lParam != 0) {
                    const edges: [*]align(1) i32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    @memcpy(edges[0..n], st.edges[0..n]);
                }
                break :blk st.parts;
            },
            else => 0,
        };
    }

    if (std.ascii.eqlIgnoreCase(class, "msctls_progress32")) {
        // Progress bar: PBM_* (WM_USER+1..15). Position/range updates are
        // forwarded to the renderer so the fill animates in the web/FLTK UI.
        // A full table has no record for this hwnd, so the message is ignored
        // rather than applied to another bar's state.
        const st = progressStateOf(hWnd) orelse return 0;
        return switch (Msg) {
            0x0401 => { // PBM_SETRANGE: lParam = MAKELPARAM(min, max), unsigned
                if (lParam == 0) return 0;
                const bits: u32 = @bitCast(l32val(lParam));
                return setProgressRange(hWnd, st, @intCast(bits & 0xFFFF), @intCast(bits >> 16));
            },
            0x0402 => setProgress(hWnd, st, w32val(wParam)), // PBM_SETPOS: wParam = new position
            0x0403 => setProgress(hWnd, st, st.pos +| w32val(wParam)), // PBM_DELTAPOS: wParam = delta
            0x0404 => { // PBM_SETSTEP: wParam = step, returns the previous one
                defer st.step = w32val(wParam);
                return st.step;
            },
            0x0405 => { // PBM_STEPIT: starts over from the minimum past the maximum
                const next = st.pos +| st.step;
                return setProgress(hWnd, st, if (next > st.max) st.min else next);
            },
            0x0406 => setProgressRange(hWnd, st, w32val(wParam), l32val(lParam)), // PBM_SETRANGE32: wParam = min, lParam = max
            0x0408 => st.pos, // PBM_GETPOS: current position
            0x0409 => 1, // PBM_SETBARCOLOR
            0x040D => 1, // PBM_SETBKCOLOR
            else => 0,
        };
    }

    if (std.ascii.eqlIgnoreCase(class, "msctls_updown32")) return spin.controlMessage(hWnd, Msg, wParam, lParam);

    // Trackbar control (msctls_trackbar32): TBM_* = WM_USER+0..30.
    if (std.ascii.eqlIgnoreCase(class, "msctls_trackbar32")) {
        const st = upDownStateOf(hWnd) orelse return 0;
        const old = st.*;
        return switch (Msg) {
            0x0400 => st.pos, // TBM_GETPOS
            0x0401 => st.min, // TBM_GETRANGEMIN
            0x0402 => st.max, // TBM_GETRANGEMAX
            0x0404 => 1, // TBM_SETTIC
            0x0405 => { // TBM_SETPOS: lParam = position
                st.pos = l32val(lParam);
                renderer.updateControlValue(controlIdOf(hWnd), st.pos);
                return 1;
            },
            0x0406 => { // TBM_SETRANGE: lParam = MAKELPARAM(min, max), signed
                setRange(hWnd, st, lowShort(lParam), highShort(lParam));
                return 1;
            },
            0x0407 => { // TBM_SETRANGEMIN
                setRange(hWnd, st, l32val(lParam), @max(st.max, l32val(lParam)));
                return 0;
            },
            0x0408 => { // TBM_SETRANGEMAX
                setRange(hWnd, st, @min(st.min, l32val(lParam)), l32val(lParam));
                return 0;
            },
            0x0414 => { // TBM_SETTICFREQ
                st.ticks = @max(w32val(wParam), 1);
                showTrackSteps(hWnd, st);
                return 0;
            },
            0x0415 => { // TBM_SETPAGESIZE: -1 for the fifth
                st.page = @max(l32val(lParam), 0);
                showTrackSteps(hWnd, st);
                return trackPage(&old);
            },
            0x0416 => trackPage(st), // TBM_GETPAGESIZE
            0x0417 => { // TBM_SETLINESIZE
                st.line = @max(l32val(lParam), 1);
                showTrackSteps(hWnd, st);
                return old.line;
            },
            0x0418 => st.line, // TBM_GETLINESIZE
            else => 0,
        };
    }

    if (std.ascii.eqlIgnoreCase(class, "ScrollBar")) return scroll.controlMessage(hWnd, Msg, wParam, lParam);

    if (std.ascii.eqlIgnoreCase(class, "SysDateTimePick32")) return date.handlePicker(hWnd, Msg, wParam, lParam);
    if (std.ascii.eqlIgnoreCase(class, "SysMonthCal32")) return date.handleCalendar(hWnd, Msg, wParam, lParam);

    // IP Address control (SysIPAddress32): IPM_CLEARADDRESS..IPM_ISBLANK (WM_USER+100..105).
    if (std.ascii.eqlIgnoreCase(class, "SysIPAddress32")) {
        return switch (Msg) {
            0x0464 => { // IPM_CLEARADDRESS
                if (ipStateOf(hWnd)) |st| {
                    st.addr = 0;
                    st.filled = 0;
                }
                renderer.updateControlText(controlIdOf(hWnd), "");
                return 0;
            },
            0x0465 => { // IPM_SETADDRESS: lParam = MAKEIPADDRESS(a,b,c,d)
                const addr: u32 = @truncate(@as(usize, @bitCast(lParam)));
                if (ipStateOf(hWnd)) |st| {
                    st.addr = addr;
                    st.filled = 4;
                }
                var buf: [32]u8 = undefined;
                const formatted = std.mem.print(&buf, "{d}.{d}.{d}.{d}", .{
                    (addr >> 24) & 0xFF,
                    (addr >> 16) & 0xFF,
                    (addr >> 8) & 0xFF,
                    addr & 0xFF,
                }) catch &[_]u8{};
                renderer.updateControlText(controlIdOf(hWnd), formatted);
                return 0;
            },
            0x0466 => { // IPM_GETADDRESS: lParam = *u32, returns count of non-blank fields
                const st = ipStateOf(hWnd) orelse return 0;
                if (lParam != 0) {
                    @as(*align(1) u32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = st.addr;
                }
                return st.filled;
            },
            0x0467 => 1, // IPM_SETRANGE
            0x0469 => { // IPM_ISBLANK
                const st = ipStateOf(hWnd) orelse return 1;
                return @intFromBool(st.filled == 0);
            },
            else => 0,
        };
    }

    // Hot Key control (msctls_hotkey32): HKM_SETHOTKEY..HKM_SETRULES (WM_USER+1..3).
    if (std.ascii.eqlIgnoreCase(class, "msctls_hotkey32")) {
        return switch (Msg) {
            0x0401 => { // HKM_SETHOTKEY: LOWORD(wParam) = MAKEWORD(vk, mod)
                const st = hotkeyStateOf(hWnd) orelse return 0;
                st.hotkey = @truncate(wParam);
                var buf: [64]u8 = undefined;
                renderer.updateControlText(controlIdOf(hWnd), hotkey.print(st.hotkey, &buf));
                return 0;
            },
            0x0402 => { // HKM_GETHOTKEY
                const st = hotkeyStateOf(hWnd) orelse return 0;
                return st.hotkey;
            },
            0x0403 => 0, // HKM_SETRULES
            else => 0,
        };
    }

    // Tooltip control (tooltips_class32): TTM_* = WM_USER+0..50.
    if (std.ascii.startsWithIgnoreCase(class, "tooltips_class")) return @import("tips.zig").handle(hWnd, Msg, wParam, lParam);

    // Animation control (SysAnimate32): ACM_* = WM_USER+100..103.
    if (std.ascii.eqlIgnoreCase(class, "SysAnimate32")) {
        return switch (Msg) {
            0x0464 => 1, // ACM_OPENA
            0x0465 => 1, // ACM_PLAY
            0x0466 => 1, // ACM_STOP
            0x0467 => 1, // ACM_ISPLAYING
            else => 0,
        };
    }

    return switch (Msg) {
        0x1008, 0x1009, 0x1013, 0x1015, 0x102F => 1, // LVM_DELETEITEM, DELETEALLITEMS, ENSUREVISIBLE, REDRAWITEMS, SETITEMCOUNT
        0x130B, 0x130C => -1, // TCM_GETCURSEL, TCM_SETCURSEL: no selection
        else => 0,
    };
}

// --- UpDown / Trackbar shared {pos,min,max} state ---
/// Drop the per-HWND state a destroyed window owned. Without this the fixed
/// tables are append-only, so an app that creates controls in a loop
/// (listbox, progress bar, up-down, date-time picker) exhausts them.
pub fn releaseControlState(hwnd: usize) void {
    toolbar.release(hwnd);
    combo_ex.release(hwnd);
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        control_classes.remove(hwnd);
    }
    {
        listbox_mutex.lock();
        defer listbox_mutex.unlock();
        if (listbox_states.find(hwnd)) |st| rows.giveBack(st.rows);
        listbox_states.remove(hwnd);
    }
    button_states.remove(hwnd);
    progress_states.remove(hwnd);
    if (status_states.find(hwnd)) |st| {
        for (1..StatusState.max_parts) |part| if (part < st.parts or part == 0xFF) status_texts.remove(statusTextKey(hwnd, part));
        status_states.remove(hwnd);
    }
    updown_states.remove(hwnd);
    date.release(hwnd);
    tabs.release(hwnd);
    ip_states.remove(hwnd);
    hotkey_states.remove(hwnd);
    @import("tips.zig").release(hwnd);
}

const UpDownState = struct {
    hwnd: usize,
    pos: i32 = 0,
    min: i32 = 0,
    max: i32 = 100,
    buddy: spin.Buddy = .{},
    // Of a trackbar. No page is a fifth of the range.
    line: i32 = 1,
    page: i32 = 0,
    ticks: i32 = 1,
};
var updown_states: HwndTable(UpDownState, 32) = .{};

fn trackPage(st: *const UpDownState) i32 {
    return if (st.page > 0) st.page else @max(@divTrunc(st.max -| st.min, 5), 1);
}

fn showTrackSteps(hwnd: usize, st: *const UpDownState) void {
    renderer.setTrackSteps(controlIdOf(hwnd), st.line, st.page, st.ticks);
}

/// The user moved a scroll bar control or a trackbar: the parent gets WM_HSCROLL or
/// WM_VSCROLL. A trackbar moves by itself, a scroll bar when the program moves it.
pub fn controlScrolled(id: u32, code: u32, pos: i32) void {
    const vertical = .{ .bar = 1, .track = 2 }; // SBS_VERT, TBS_VERT
    if (frontendControl(id, &.{"ScrollBar"})) |bar| {
        scroll.follow(bar.hwnd, 2, code, pos); // SB_CTL
        return scroll.post(bar.parent, bar.style & vertical.bar != 0, code, pos, bar.hwnd);
    }
    if (frontendControl(id, &.{"msctls_updown32"})) |arrows| {
        // The guest's thread asks the parent before it counts.
        if (code > 1) return spin.report(&arrows, code); // SB_ENDSCROLL
        return user32.postMessageTo(arrows.parent, WM_NOTIFY, @as(u32, @bitCast(arrows.ctrl_id)), step_notice + @as(isize, @intCast(code)));
    }
    const track = frontendControl(id, &.{"msctls_trackbar32"}) orelse return;
    if (upDownStateOf(track.hwnd)) |st| st.pos = pos;
    scroll.post(track.parent, track.style & vertical.track != 0, code, pos, track.hwnd);
}

/// Low 32 bits of a usize (wParam) reinterpreted as i32: handles negative
/// 32-bit guest values sign-extended on the 64-bit host.
fn w32val(v: usize) i32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @intCast(v)))));
}

/// Low 32 bits of an isize (lParam) reinterpreted as i32.
fn l32val(v: isize) i32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(@as(i64, @intCast(v)))))));
}

fn lowShort(v: isize) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(v))))));
}

fn highShort(v: isize) i32 {
    return l32val(v) >> 16;
}

fn makeLong(low: i32, high: i32) i32 {
    return high << 16 | (low & 0xFFFF);
}

pub fn setRange(hwnd: usize, st: anytype, min: i32, max: i32) void {
    st.min = min;
    st.max = max;
    renderer.updateControlRange(controlIdOf(hwnd), min, max);
}

/// Moves a progress bar inside its range and returns the old position.
fn setProgress(hwnd: usize, st: *ProgressState, pos: i32) i32 {
    defer renderer.updateControlValue(controlIdOf(hwnd), st.pos);
    defer st.pos = @max(st.min, @min(pos, st.max));
    return st.pos;
}

/// Returns the old range as MAKELONG(min, max), like both messages.
fn setProgressRange(hwnd: usize, st: *ProgressState, min: i32, max: i32) i32 {
    defer st.pos = @max(min, @min(st.pos, max));
    const previous = makeLong(st.min, st.max);
    setRange(hwnd, st, min, max);
    return previous;
}

pub fn upDownStateOf(hwnd: usize) ?*UpDownState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return updown_states.findOrAdd(hwnd);
}

/// `filled` of the four fields are not blank; a blank one counts as 0.
const IpState = struct { hwnd: usize, addr: u32 = 0, filled: u8 = 0 };
var ip_states: HwndTable(IpState, 16) = .{};

fn ipStateOf(hwnd: usize) ?*IpState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return ip_states.findOrAdd(hwnd);
}

const HotkeyState = struct { hwnd: usize, hotkey: u16 = 0 };
var hotkey_states: HwndTable(HotkeyState, 16) = .{};

fn hotkeyStateOf(hwnd: usize) ?*HotkeyState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return hotkey_states.findOrAdd(hwnd);
}

/// SendMessageTimeoutA/W: SendMessage with a time limit. The limit never
/// applies: the call runs on the sender's thread. The message's own result goes
/// to `lpdwResult`; the return value only says that the call did not time out.
pub fn SendMessageTimeoutA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, fuFlags: u32, uTimeout: u32, lpdwResult: ?*align(1) u32) callconv(w32cc.WINAPI) isize {
    _ = .{ fuFlags, uTimeout };
    return messageDelivered(sendMessage("SendMessageTimeoutA", hWnd, Msg, wParam, lParam, false), lpdwResult);
}

pub fn SendMessageTimeoutW(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, fuFlags: u32, uTimeout: u32, lpdwResult: ?*align(1) u32) callconv(w32cc.WINAPI) isize {
    _ = .{ fuFlags, uTimeout };
    return messageDelivered(sendMessage("SendMessageTimeoutW", hWnd, Msg, wParam, lParam, true), lpdwResult);
}

fn messageDelivered(result: isize, lpdwResult: ?*align(1) u32) isize {
    if (lpdwResult) |out| out.* = @truncate(@as(usize, @bitCast(result)));
    return 1;
}

/// WaitMessage: blocks until the queue holds something or one frame passes.
/// Real Windows has no time limit. Here the guest's next PeekMessage also
/// flushes what its other threads drew, which wakes nobody.
pub fn WaitMessage() callconv(w32cc.WINAPI) i32 {
    cursor.settle();
    var seen = user32.queue_event.current();
    // A stale epoch returns at once, yet still charges a virtual clock.
    if (queuedInput() != 0) seen -%= 1;
    _ = user32.queue_event.idle(seen, paint_interval_ns, 10 * std.time.ns_per_ms);
    return 1; // TRUE = success
}

/// QS_* kinds of the input a PeekMessage would return now.
pub fn queuedInput() u32 {
    const QS_KEY: u32 = 0x0001;
    const QS_MOUSEMOVE: u32 = 0x0002;
    const QS_MOUSEBUTTON: u32 = 0x0004;
    const QS_POSTMESSAGE: u32 = 0x0008 | 0x0100; // and QS_ALLPOSTMESSAGE
    const QS_TIMER: u32 = 0x0010;
    const QS_PAINT: u32 = 0x0020;
    var kinds: u32 = 0;
    if (user32.getNeedsPaint()) kinds |= QS_PAINT;
    if (@import("input.zig").peekDueTimer(runtime.monoMilliTimestamp(), false) != null) kinds |= QS_TIMER;
    user32.pending_command_mutex.lock();
    defer user32.pending_command_mutex.unlock();
    if (user32.pending_command != null) kinds |= QS_POSTMESSAGE;
    var i = user32.pending_messages_tail;
    while (i != user32.pending_messages_head) : (i = (i + 1) % user32.pending_messages.len) {
        // The queue does not say whether the host or the guest posted a key
        // or mouse message, so those count as both.
        kinds |= switch (user32.pending_messages[i].message) {
            w32.WM_TIMER => QS_TIMER,
            w32.WM_PAINT => QS_PAINT,
            w32.WM_KEYDOWN...0x0109 => QS_KEY | QS_POSTMESSAGE,
            w32.WM_MOUSEMOVE => QS_MOUSEMOVE | QS_POSTMESSAGE,
            w32.WM_LBUTTONDOWN...0x020E => QS_MOUSEBUTTON | QS_POSTMESSAGE,
            else => QS_POSTMESSAGE,
        };
    }
    return kinds;
}

// Message / hook

pub fn GetMessageTime() callconv(w32cc.WINAPI) i32 {
    // Windows defines the message time as a GetTickCount-style value. It is
    // the same helper that stamps MSG.time, so a guest mixing the two never
    // compares a real reading against a zero.
    return @bitCast(user32.msgTime());
}

/// Waits for any of the handles (its index is returned) or for input of a kind
/// in `dwWakeMask` (`nCount`), or with `fWaitAll` for all handles and input
/// together (0). Implementation status: Partially implemented (input a
/// PeekMessage already saw still counts as new).
pub fn MsgWaitForMultipleObjects(nCount: u32, pHandles: usize, fWaitAll: i32, dwMilliseconds: u32, dwWakeMask: u32) callconv(w32cc.WINAPI) u32 {
    const INFINITE: u32 = 0xFFFFFFFF;
    const WAIT_TIMEOUT: u32 = 258;
    if (nCount > 63 or (nCount != 0 and pHandles == 0)) { // MAXIMUM_WAIT_OBJECTS - 1
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0xFFFFFFFF; // WAIT_FAILED
    }
    const deadline_ms: i64 = if (dwMilliseconds == INFINITE)
        std.math.maxInt(i64)
    else
        runtime.monoMilliTimestamp() + @as(i64, dwMilliseconds);
    // A set naming a process whose exit reaches no event is looked at again
    // every millisecond.
    const handles: [*]align(1) const u32 = @ptrFromInt(if (nCount != 0) trace.addr(pHandles) else 1);
    const poll_handles = for (handles[0..nCount]) |h| {
        if (@import("../kernel32/process.zig").exitNeedsPolling(h)) break true;
    } else false;
    while (true) {
        const seen = runtime.object_signaled.current(); // Queue wakes reach it too.
        const has_input = (queuedInput() & dwWakeMask) != 0;
        if (nCount != 0 and (fWaitAll == 0 or has_input)) {
            const signaled = kernel32_sync.WaitForMultipleObjects(nCount, pHandles, fWaitAll, 0);
            if (signaled != WAIT_TIMEOUT) return signaled;
        }
        if (has_input and (nCount == 0 or fWaitAll == 0)) return nCount;
        if (dwMilliseconds == 0) return WAIT_TIMEOUT;
        const left_ms: u64 = @intCast(@max(0, deadline_ms - runtime.monoMilliTimestamp()));
        if (left_ms == 0) return WAIT_TIMEOUT;
        const poll_ms: u64 = @min(@as(u64, if (nCount != 0) 1 else 10), left_ms);
        const limit_ms: ?u64 = if (poll_handles) poll_ms else if (dwMilliseconds == INFINITE) null else left_ms;
        const limit_ns = if (limit_ms) |ms| ms * std.time.ns_per_ms else null;
        _ = runtime.object_signaled.idle(seen, limit_ns, poll_ms * std.time.ns_per_ms);
    }
}

// Tests

const testing = std.testing;

test "a filtered PeekMessage leaves the other messages in order" {
    const saved = QueueSnapshot.take();
    defer saved.restore();
    user32.setHasActivated(true);
    var msg: user32.MSG = undefined;
    while (PeekMessageA(&msg, 0, 0, 0, w32.PM_REMOVE) != 0) {} // WM_ACTIVATEAPP
    QueueSnapshot.clear();
    for ([_]u32{ 0x0111, w32.WM_MOUSEMOVE, 0x0401, w32.WM_MOUSEMOVE, 0x0402 }) |id| _ = PostMessageA(0x5C30, id, 0, 0);
    // The usual loop that throws mouse input away.
    var mouse: u32 = 0;
    while (PeekMessageA(&msg, 0, w32.WM_MOUSEMOVE, w32.WM_MOUSEMOVE, w32.PM_REMOVE) != 0) mouse += 1;
    try testing.expectEqual(@as(u32, 2), mouse);
    try testing.expectEqual(@as(i32, 0), PeekMessageA(&msg, 0x5C31, 0, 0, w32.PM_REMOVE)); // another window
    for ([_]u32{ 0x0111, 0x0401, 0x0402 }) |id| {
        try testing.expectEqual(@as(i32, 1), PeekMessageA(&msg, 0x5C30, 0, 0, w32.PM_REMOVE));
        try testing.expectEqual(id, msg.message);
    }
    PostQuitMessage(0);
    try testing.expectEqual(@as(i32, 1), PeekMessageA(&msg, 0x5C31, 1, 2, w32.PM_REMOVE));
    try testing.expectEqual(w32.WM_QUIT, msg.message);
}

test "every dispatched MSG carries the tick count GetMessageTime reports" {
    // Freeze the monotonic clock: the stamp and GetMessageTime are then the
    // same reading.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    var msg: user32.MSG = std.mem.zeroes(user32.MSG);
    msg.hwnd = 1;
    msg.message = w32.WM_NULL;
    msg.time = user32.msgTime();
    const before = @as(u32, @bitCast(GetMessageTime()));
    try testing.expect(msg.time != 0);
    try testing.expectEqual(before, msg.time);
    try testing.expect(runtime.advanceVirtualClock(7 * std.time.ns_per_ms));
    const after = @as(u32, @bitCast(GetMessageTime()));
    try testing.expectEqual(@as(u32, @truncate(before +% 7)), after);
    try testing.expectEqual(@as(u32, @truncate(msg.time +% 7)), after);
}

test "PostMessageA and PostQuitMessage stamp the queued MSG, not just the helper" {
    // The test above stamps an MSG with msgTime() and then compares it against
    // GetMessageTime(), so it holds whatever msgTime returns. These two go
    // through the ring buffer, where a producer that left .time at its zero
    // default would pass that test and hand the guest a zero age.
    // The virtual clock is frozen so the stamp equals GetMessageTime exactly.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    const saved_head = user32.pending_messages_head;
    const saved_tail = user32.pending_messages_tail;
    defer {
        user32.pending_messages_head = saved_head;
        user32.pending_messages_tail = saved_tail;
    }
    user32.pending_messages_head = 0;
    user32.pending_messages_tail = 0;

    const posted_slot = user32.pending_messages_head;
    try testing.expectEqual(@as(i32, 1), PostMessageA(0x1234, w32.WM_USER, 0xAAAA, 0xBBBB));
    try testing.expectEqual(@as(usize, 1), user32.pending_messages_head);
    const posted = user32.pending_messages[posted_slot];
    try testing.expectEqual(w32.WM_USER, posted.message);
    try testing.expectEqual(@as(usize, 0x1234), @as(usize, posted.hwnd));
    try testing.expectEqual(@as(usize, 0xAAAA), @as(usize, posted.wParam));
    try testing.expect(posted.time != 0);
    try testing.expectEqual(@as(u32, @bitCast(GetMessageTime())), posted.time);

    const quit_slot = user32.pending_messages_head;
    PostQuitMessage(3);
    const quit = user32.pending_messages[quit_slot];
    try testing.expectEqual(w32.WM_QUIT, quit.message);
    try testing.expect(quit.time != 0);
    try testing.expectEqual(@as(u32, @bitCast(GetMessageTime())), quit.time);
    try testing.expectEqual(posted.time, quit.time);
}

test "EM_GETTEXTEX with cb 0 copies nothing" {
    // cb=0 room for the NUL only minus one underflowed to a huge copy bound.
    const saved_text = renderer.edit_text_data;
    const saved_cap = renderer.edit_text_data_cap;
    const saved_edit = user32.getEditHwnd();
    const saved_rich = user32.getRichEditHwnd();
    defer {
        renderer.edit_text_mutex.lock();
        defer renderer.edit_text_mutex.unlock();
        renderer.edit_text_data = saved_text;
        renderer.edit_text_data_cap = saved_cap;
    }
    defer user32.setEditHwnd(saved_edit);
    defer user32.setRichEditHwnd(saved_rich);
    user32.setEditHwnd(0xABCD);
    user32.setRichEditHwnd(0);
    // copyEditText on the cb>0 path reads runtime.gpa(); init it if the
    // test runner has not (cb=0 returns before touching it).
    runtime.init(std.Options.debug_io, testing.allocator, .empty);
    renderer.setEditTextFromSlice("hello");
    var gt: [16]u8 = @splat(0xEE);
    std.mem.writeInt(u32, gt[0..4], 0, .little);
    var out: [8]u8 = @splat(0xEE);
    const rc = SendMessageA(0xABCD, w32.WM_USER + 94, @intFromPtr(&out), @as(isize, @intCast(@intFromPtr(&gt))));
    try testing.expectEqual(@as(isize, 0), rc);
    try testing.expectEqual(@as(u8, 0xEE), out[0]);
    // cb=1 holds only the NUL: still zero chars copied.
    std.mem.writeInt(u32, gt[0..4], 1, .little);
    const rc1 = SendMessageA(0xABCD, w32.WM_USER + 94, @intFromPtr(&out), @as(isize, @intCast(@intFromPtr(&gt))));
    try testing.expectEqual(@as(isize, 0), rc1);
    try testing.expectEqual(@as(u8, 0), out[0]);
}

test "LVM_INSERTCOLUMN at a taken index adds a column" {
    const hwnd: usize = 0x10001;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysListView32");
    for ([_]usize{ 0, 0, 1, 9 }, [_]isize{ 0, 0, 1, 3 }) |at, want| try testing.expectEqual(want, SendMessageA(hwnd, 0x101B, at, 0));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x101B, std.math.maxInt(u32), 0));
    try testing.expectEqual(@as(u8, 4), listbox_states.find(hwnd).?.column_count);
    for (4..max_columns) |_| _ = SendMessageA(hwnd, 0x101B, 0, 0);
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x101B, 0, 0));
}

test "the texts of a list view row move with its columns" {
    const hwnd: usize = 0x10001;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysListView32");
    for (0..3) |at| _ = SendMessageA(hwnd, 0x101B, at, 0);
    const st = listbox_states.find(hwnd).?;
    _ = listBoxAddString(st, -1, "a");
    editCells(st, 0, 2, .{ .set = "c" });
    try expectItems(hwnd, &.{"a\t\tc"});
    editCells(st, 0, 1, .{ .set = "b" });
    try testing.expectEqualStrings("b", cellOf(st.rows[0].slice(), 1));
    try testing.expectEqualStrings("", cellOf(st.rows[0].slice(), 3));
    _ = SendMessageA(hwnd, 0x101B, 1, 0);
    try expectItems(hwnd, &.{"a\t\tb\tc"});
    _ = SendMessageA(hwnd, 0x101C, 2, 0); // LVM_DELETECOLUMN
    try expectItems(hwnd, &.{"a\t\tc"});
    // LVM_SETCOLUMNWIDTH: as given, or as wide as the texts are.
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x101E, 0, 90));
    try testing.expectEqual(@as(isize, 90), SendMessageA(hwnd, 0x101D, 0, 0));
    _ = SendMessageA(hwnd, 0x101E, 2, -1);
    try testing.expectEqual(@as(isize, 18), SendMessageA(hwnd, 0x101D, 2, 0));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x101D, 3, 0));
    // What does not fit the row is cut, and the columns before it stay.
    editCells(st, 0, 1, .{ .set = &@as([300]u8, @splat('x')) });
    try testing.expectEqualStrings("a", cellOf(st.rows[0].slice(), 0));
    try testing.expectEqual(@as(usize, rows.max_text - 1), st.rows[0].len);
}

fn expectItems(hwnd: usize, want: []const []const u8) !void {
    const st = listbox_states.find(hwnd).?;
    try testing.expectEqual(want.len, st.count);
    for (want, 0..) |text, i| try testing.expectEqualStrings(text, st.rows[i].slice());
}

test "an item inserted at a taken index moves the rest down" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    // The place of the mask bit and of the text differs.
    const inserts = .{ .{ "SysTabControl32", 0x1307, 1, 3 }, .{ "SysHeader32", 0x1201, 2, 2 }, .{ "SysListView32", 0x1007, 1, 5 } };
    inline for (inserts) |control| {
        const hwnd: usize = 0x10002;
        defer releaseControlState(hwnd);
        setControlClass(hwnd, control[0]);
        const texts = [_][:0]const u8{ "one", "two", "three", "last" };
        for (texts, [_]u32{ 0, 0, 1, 99 }, [_]isize{ 0, 0, 1, 3 }) |text, at, want| {
            var item: [10]u32 = @splat(0);
            item[0] = control[2];
            item[control[3]] = @intCast(@intFromPtr(text.ptr));
            // A list view has the index in LVITEM.iItem.
            const in_struct = control[3] == 5;
            if (in_struct) item[1] = at;
            try testing.expectEqual(want, SendMessageA(hwnd, control[1], if (in_struct) 0 else at, @bitCast(@intFromPtr(&item))));
        }
        try expectItems(hwnd, &.{ "two", "three", "one", "last" });
        // The first tab was the current one, and stays it.
        if (control[1] == 0x1307) try testing.expectEqual(2, SendMessageA(hwnd, 0x130B, 0, 0));
    }
}

test "LB_INSERTSTRING moves the rest down, and the selection with its item" {
    inline for (.{ .{ "ListBox", 0x0181, 0x0186, 0x0188, 0x0180 }, .{ "ComboBox", 0x014A, 0x014E, 0x0147, 0x0143 } }) |control| {
        const hwnd: usize = 0x10004;
        defer releaseControlState(hwnd);
        setControlClass(hwnd, control[0]);
        const insert = struct {
            fn insert(at: usize, text: [:0]const u8) isize {
                return SendMessageA(hwnd, control[1], at, @bitCast(@intFromPtr(text.ptr)));
            }
        }.insert;
        try testing.expectEqual(@as(isize, 0), insert(0, "b"));
        try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, control[2], 0, 0));
        try testing.expectEqual(@as(isize, 0), insert(0, "a"));
        try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, control[3], 0, 0));
        try testing.expectEqual(@as(isize, 2), insert(std.math.maxInt(u32), "d")); // -1 is the end
        try testing.expectEqual(@as(isize, 2), insert(2, "c"));
        try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, control[3], 0, 0));
        try testing.expectEqual(@as(isize, -1), insert(5, "x")); // Past the end
        try expectItems(hwnd, &.{ "a", "b", "c", "d" });
        for (4..rows.max_rows) |_| _ = insert(0, "x");
        try testing.expectEqual(@as(isize, -2), insert(0, "x"));
        try testing.expectEqual(@as(isize, -2), SendMessageA(hwnd, control[4], 0, @bitCast(@intFromPtr("x"))));
    }
}

test "LB_FINDSTRING and LB_SELECTSTRING match case- and form-insensitively" {
    // The search is documented case-insensitive and must also ignore NFC/NFD
    // spelling. Items and prefixes are guest CP1252 bytes ("CAF\xC9" = CAFÉ.TXT
    // in ANSI, one byte for É), the encoding LB_ADDSTRING/LB_FINDSTRING carry:
    // widening them at the boundary makes the accented prefix
    // find its item.
    const hwnd: usize = 0x10006;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "ListBox");
    const item = "caf\xE9.txt\x00";
    const lp_item = @as(isize, @bitCast(@intFromPtr(item.ptr)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0180, 0, lp_item));
    const other = "other\x00";
    const lp_other = @as(isize, @bitCast(@intFromPtr(other.ptr)));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0180, 0, lp_other));
    const third = "third\x00";
    const lp_third = @as(isize, @bitCast(@intFromPtr(third.ptr)));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x0180, 0, lp_third));
    // The store holds UTF-8: the one-byte ANSI é is two bytes there.
    const st = listbox_states.find(hwnd).?;
    try testing.expectEqualStrings("caf\u{00E9}.txt", st.rows[0].slice());
    // Uppercase precomposed prefix finds the lowercase item.
    const upper_nfc = "CAF\xC9\x00";
    const lp_upper = @as(isize, @bitCast(@intFromPtr(upper_nfc.ptr)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x018F, 0xFFFFFFFF, lp_upper));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x018C, 0xFFFFFFFF, lp_upper));
    // LB_GETTEXTLEN counts CP1252 bytes ("caf\xE9.txt" = 8), the unit
    // LB_GETTEXT copies back, not the stored UTF-8 length (9).
    try testing.expectEqual(@as(isize, 8), SendMessageA(hwnd, 0x018A, 0, 0));
    var out_buf: [32]u8 = @splat(0xFF);
    const n = SendMessageA(hwnd, 0x0189, 0, @as(isize, @bitCast(@intFromPtr(&out_buf))));
    try testing.expectEqual(@as(isize, 8), n);
    try testing.expectEqualStrings("caf\xE9.txt", out_buf[0..8]);
    try testing.expectEqual(@as(u8, 0), out_buf[8]);
    // A prefix that is not a prefix still misses: LB_ERR.
    const miss = "caf\xE9z\x00";
    const lp_miss = @as(isize, @bitCast(@intFromPtr(miss.ptr)));
    const found = SendMessageA(hwnd, 0x018F, 0xFFFFFFFF, lp_miss);
    try testing.expectEqual(@as(isize, -1), found);
}

test "retry: setControlClass for same hwnd twice keeps one entry" {
    const hwnd: usize = 0xD0D1;
    setControlClass(hwnd, "Button");
    setControlClass(hwnd, "Button");
    var matches: usize = 0;
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        for (control_classes.entries[0..control_classes.count]) |e| {
            if (e.hwnd == hwnd) matches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), matches);
    // Refreshing with a new class replaces in place, still one entry.
    setControlClass(hwnd, "Static");
    matches = 0;
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        for (control_classes.entries[0..control_classes.count]) |e| {
            if (e.hwnd == hwnd) matches += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), matches);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Static", copyControlClass(hwnd, &buf).?);
    releaseControlState(hwnd);
    // Destroy must leave no stacked duplicate to resurrect the entry.
    try testing.expect(copyControlClass(hwnd, &buf) == null);
}

test "EM_GETTEXTEX never splits a UTF-8 sequence at the cb limit" {
    const saved_text = renderer.edit_text_data;
    const saved_cap = renderer.edit_text_data_cap;
    const saved_edit = user32.getEditHwnd();
    const saved_rich = user32.getRichEditHwnd();
    defer {
        renderer.edit_text_mutex.lock();
        defer renderer.edit_text_mutex.unlock();
        renderer.edit_text_data = saved_text;
        renderer.edit_text_data_cap = saved_cap;
    }
    defer user32.setEditHwnd(saved_edit);
    defer user32.setRichEditHwnd(saved_rich);
    user32.setEditHwnd(0xABCD);
    user32.setRichEditHwnd(0);
    runtime.init(std.Options.debug_io, testing.allocator, .empty);
    // "caf\xC3\xA9" (cafe with e-acute): the ANSI form is "caf\xE9". A cb
    // of 4 leaves room for 3 bytes plus the NUL, so the copy-out delivers
    // exactly "caf" and the terminator, never a cut character.
    const previous_allocator = renderer.swapAllocatorForTest(testing.allocator);
    defer renderer.restoreAllocatorForTest(previous_allocator);
    defer renderer.clearEditText(testing.allocator);
    renderer.setEditTextFromSlice("caf\xC3\xA9");
    var gt: [16]u8 = @splat(0xEE);
    std.mem.writeInt(u32, gt[0..4], 4, .little);
    var out: [8]u8 = @splat(0xEE);
    const rc = SendMessageA(0xABCD, w32.WM_USER + 94, @intFromPtr(&out), @as(isize, @intCast(@intFromPtr(&gt))));
    try testing.expectEqual(@as(isize, 3), rc);
    try testing.expectEqualSlices(u8, "caf", out[0..3]);
    try testing.expectEqual(@as(u8, 0), out[3]);
}

test "PeekMessageA and the timer thread claim one WM_TIMER occurrence once" {
    // One elapsed period is one WM_TIMER. The dispatcher thread claims under
    // timers_mutex; the pump must claim under the same lock, or both producers
    // deliver the same occurrence. The thread below holds timers_mutex
    // mid-claim (the state timerThread is in for its whole collect pass) while
    // the pump peeks: a pump that ignores the lock delivers the occurrence
    // the thread is claiming here; a correct pump waits, then sees the
    // advanced last_fire and delivers nothing.
    const input = @import("input.zig");
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    const saved_timers = input.timers;
    const saved_timer_count = input.active_timer_count.load(.monotonic);
    defer {
        input.timers = saved_timers;
        input.active_timer_count.store(saved_timer_count, .monotonic);
    }
    const saved_command = user32.pending_command;
    defer user32.pending_command = saved_command;
    const saved_head = user32.pending_messages_head;
    const saved_tail = user32.pending_messages_tail;
    defer {
        user32.pending_messages_head = saved_head;
        user32.pending_messages_tail = saved_tail;
    }
    user32.pending_command = null;
    user32.pending_messages_head = 0;
    user32.pending_messages_tail = 0;
    user32.setHasActivated(true);
    user32.setNeedsPaint(false);

    const now_ms = runtime.monoMilliTimestamp();
    input.timers = @splat(.{ .hwnd = 0, .id = 0, .elapse_ms = 0, .callback = 0, .last_fire = 0, .active = false });
    input.timers[0] = .{ .hwnd = 7, .id = 42, .elapse_ms = 10_000, .callback = 0, .last_fire = now_ms - 20_000, .active = true };
    input.active_timer_count.store(1, .monotonic);

    var msg: user32.MSG = std.mem.zeroes(user32.MSG);
    // Drain the one-shot synthetic WM_ACTIVATEAPP PeekMessageA prepends.
    _ = PeekMessageA(&msg, 0, w32.WM_ACTIVATEAPP, w32.WM_ACTIVATEAPP, w32.PM_REMOVE);

    // Thread side, mid-claim: holds timers_mutex and has read the due
    // timer but not yet advanced last_fire (timerThread's collect pass).
    input.timers_mutex.lock();
    const claimed_elapsed = runtime.monoMilliTimestamp() - input.timers[0].last_fire;
    try testing.expect(claimed_elapsed >= 10_000);

    // Pump side on a second thread: must not deliver the occurrence the
    // claim above is about to take. A pump that ignores timers_mutex would read
    // the same stale last_fire and return WM_TIMER here, and the claim would
    // post a second WM_TIMER for one period.
    const PumpResult = struct { ret: i32 = -1, message: u32 = 0 };
    const pump = struct {
        fn run(result: *PumpResult) void {
            var m: user32.MSG = std.mem.zeroes(user32.MSG);
            result.ret = PeekMessageA(&m, 0, 0, 0, w32.PM_REMOVE);
            result.message = m.message;
        }
    };
    var pump_result: PumpResult = .{};
    const pump_thread = try std.Thread.spawn(.{}, pump.run, .{&pump_result});
    // Give the pump every chance to (incorrectly) deliver while the
    // claim is in flight; a correct pump is blocked on timers_mutex.
    // Real host sleep, bypassing the virtual clock (which would charge
    // the duration and return instantly): the pump needs wall time to
    // run while the claim is held.
    if (comptime @import("builtin").target.os.tag == .linux) {
        var req = std.os.linux.timespec{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
        var rem: std.os.linux.timespec = undefined;
        while (std.os.linux.nanosleep(&req, &rem) == @backingInt(std.os.linux.E.INTR)) {
            if (rem.sec == 0 and rem.nsec == 0) break;
            req = rem;
        }
    }
    const delivered_during_claim = pump_result.ret;
    // Finish the claim exactly as timerThread does.
    {
        const elapse: i64 = 10_000;
        const periods: i64 = @divFloor(claimed_elapsed, elapse);
        input.timers[0].last_fire += periods * elapse;
    }
    input.timers_mutex.unlock();
    pump_thread.join();

    // Exactly one delivery of this occurrence: the thread's post. The
    // pump delivered nothing during the claim, and after it nothing is
    // due at this frozen instant either.
    try testing.expectEqual(@as(i32, -1), delivered_during_claim);
    try testing.expectEqual(@as(i32, 0), pump_result.ret);
    var again: user32.MSG = std.mem.zeroes(user32.MSG);
    try testing.expectEqual(@as(i32, 0), PeekMessageA(&again, 0, 0, 0, w32.PM_REMOVE));

    // A later period still fires exactly once, and a PM_NOREMOVE peek
    // does not consume it: peek, then remove delivers once, then none.
    try testing.expect(runtime.advanceVirtualClock(20_000 * std.time.ns_per_ms));
    try testing.expectEqual(@as(i32, 1), PeekMessageA(&again, 0, 0, 0, 0)); // PM_NOREMOVE
    try testing.expectEqual(w32.WM_TIMER, again.message);
    try testing.expectEqual(@as(i32, 1), PeekMessageA(&again, 0, 0, 0, w32.PM_REMOVE));
    try testing.expectEqual(w32.WM_TIMER, again.message);
    try testing.expectEqual(@as(i32, 0), PeekMessageA(&again, 0, 0, 0, w32.PM_REMOVE));
}

test "postMessageTo preserves bit-31 lParam from WM_KEYUP without overflow" {
    user32.pending_command_mutex.lock();
    const saved_head = user32.pending_messages_head;
    const saved_tail = user32.pending_messages_tail;
    user32.pending_messages_head = 0;
    user32.pending_messages_tail = 0;
    user32.pending_command_mutex.unlock();
    defer {
        user32.pending_command_mutex.lock();
        user32.pending_messages_head = saved_head;
        user32.pending_messages_tail = saved_tail;
        user32.pending_command_mutex.unlock();
    }

    const keyup_lp: u32 = 1 << 31;
    user32.postMessageTo(0x1234, w32.WM_KEYUP, 0x41, @as(isize, @intCast(@as(i32, @bitCast(keyup_lp)))));

    user32.pending_command_mutex.lock();
    const tail = user32.pending_messages_tail;
    const head = user32.pending_messages_head;
    const got = user32.pending_messages[tail];
    user32.pending_command_mutex.unlock();

    try testing.expect(head != tail);
    try testing.expectEqual(@as(u32, 0x1234), got.hwnd);
    try testing.expectEqual(w32.WM_KEYUP, got.message);
    try testing.expectEqual(@as(u32, 0x41), got.wParam);
    try testing.expectEqual(keyup_lp, got.lParam);
}

test "edit range messages clamp the selection and copy CP1252" {
    const saved_text = renderer.edit_text_data;
    const saved_cap = renderer.edit_text_data_cap;
    const saved_edit = user32.getEditHwnd();
    defer {
        renderer.edit_text_mutex.lock();
        defer renderer.edit_text_mutex.unlock();
        renderer.edit_text_data = saved_text;
        renderer.edit_text_data_cap = saved_cap;
    }
    defer user32.setEditHwnd(saved_edit);
    user32.setEditHwnd(0xABCE);
    runtime.init(std.Options.debug_io, testing.allocator, .empty);
    const previous_allocator = renderer.swapAllocatorForTest(testing.allocator);
    defer renderer.restoreAllocatorForTest(previous_allocator);
    defer renderer.clearEditText(testing.allocator);
    renderer.setEditTextFromSlice("caf\u{00E9} au lait"); // 12 code points, 13 bytes
    try testing.expectEqual(@as(isize, 12), SendMessageA(0xABCE, 0x000E, 0, 0)); // WM_GETTEXTLENGTH

    var out: [32]u8 = @splat(0xCC);
    const out_lp: isize = @bitCast(@intFromPtr(&out));
    _ = SendMessageA(0xABCE, 0x00B1, 3, 6); // EM_SETSEL
    try testing.expectEqual(@as(isize, 3), SendMessageA(0xABCE, w32.WM_USER + 62, 0, out_lp)); // EM_GETSELTEXT
    try testing.expectEqualStrings("\xE9 a\x00\xCC", out[0..5]);
    // An empty or reversed selection writes nothing, not even a NUL.
    out[0] = 0xCC;
    _ = SendMessageA(0xABCE, 0x00B1, 6, 3);
    try testing.expectEqual(@as(isize, 0), SendMessageA(0xABCE, w32.WM_USER + 62, 0, out_lp));
    try testing.expectEqual(@as(u8, 0xCC), out[0]);
    try testing.expectEqual(@as(isize, 0), SendMessageA(0xABCE, w32.WM_USER + 62, 0, 0));

    var len_flags = [2]u32{ 8, 0 };
    const len_lp: isize = @bitCast(@intFromPtr(&len_flags));
    try testing.expectEqual(@as(isize, 12), SendMessageA(0xABCE, w32.WM_USER + 95, 0, len_lp));
    len_flags[0] = 16;
    try testing.expectEqual(@as(isize, 13), SendMessageA(0xABCE, w32.WM_USER + 95, 0, len_lp));
    len_flags[0] = 0;
    try testing.expectEqual(@as(isize, 13), SendMessageA(0xABCE, w32.WM_USER + 95, 0, len_lp));
    try testing.expectEqual(@as(isize, 13), SendMessageA(0xABCE, w32.WM_USER + 95, 0, 0));

    // EM_REPLACESEL replaces code points 3..4 and leaves the caret behind them.
    _ = SendMessageA(0xABCE, 0x00B1, 3, 4);
    _ = SendMessageA(0xABCE, 0x00C2, 0, @bitCast(@intFromPtr("e!")));
    try testing.expectEqual(@as(isize, 13), SendMessageA(0xABCE, 0x000D, out.len, out_lp)); // WM_GETTEXT
    try testing.expectEqualStrings("cafe! au lait", std.mem.sliceTo(&out, 0));
    try testing.expectEqual(@as(i32, 5), user32.getEditSelStart());
}

test "button messages: auto types toggle, a radio click clears only its group" {
    const saved_table = user32.window_info_table;
    const saved_count = user32.window_info_count;
    defer {
        user32.window_info_table = saved_table;
        user32.window_info_count = saved_count;
    }
    user32.window_info_count = 0;
    // One auto checkbox, then two radio groups of two.
    const styles = [_]i32{ 0x40000003, 0x40020009, 0x40000009, 0x40020009, 0x40000009 }; // WS_CHILD
    const first: usize = 0xB100;
    for (styles, 0..) |style, i| {
        user32.updateWindowInfo(first + i, .style, style);
        user32.updateWindowInfo(first + i, .id, @intCast(500 + i));
        user32.updateWindowInfo(first + i, .ctrl_id, @intCast(500 + i));
        setControlClass(first + i, "Button");
    }
    defer for (0..styles.len) |i| releaseControlState(first + i);
    const checked = struct {
        fn f(i: usize) isize {
            return SendMessageA(first + i, 0x00F0, 0, 0); // BM_GETCHECK
        }
    }.f;
    try testing.expectEqual(@as(isize, 0), checked(0));
    _ = SendMessageA(first, 0x00F5, 0, 0); // BM_CLICK
    try testing.expectEqual(@as(isize, 1), checked(0));
    _ = SendMessageA(first, 0x00F3, 1, 0); // BM_SETSTATE: pushed and checked
    try testing.expectEqual(@as(isize, 5), SendMessageA(first, 0x00F2, 0, 0));
    toggleAutoButton(500);
    try testing.expectEqual(@as(isize, 4), SendMessageA(first, 0x00F2, 0, 0));

    _ = SendMessageA(first + 1, 0x00F5, 0, 0);
    _ = SendMessageA(first + 4, 0x00F1, 1, 0); // BM_SETCHECK
    _ = SendMessageA(first + 2, 0x00F5, 0, 0);
    try testing.expectEqual([5]isize{ 0, 0, 1, 0, 1 }, [5]isize{ checked(0), checked(1), checked(2), checked(3), checked(4) });
    try testing.expectEqual(@as(i32, 1), dialog.stub_CheckDlgButton(0, 503, 1));
    try testing.expectEqual([5]isize{ 0, 0, 1, 1, 0 }, [5]isize{ checked(0), checked(1), checked(2), checked(3), checked(4) });
    try testing.expectEqual(@as(i32, 0), dialog.stub_CheckDlgButton(0, 999, 1));
}

test "tree items append and read back through their own struct layout" {
    const hwnd: usize = 0xB200;
    setControlClass(hwnd, "SysTreeView32");
    defer releaseControlState(hwnd);
    if (@intFromPtr("root") > 0xFFFF_FFFF) return error.SkipZigTest; // The struct holds a 32-bit pointer.
    var insert = [_]u32{ 0, 0, 1, 0, 0, 0, @truncate(@intFromPtr("root")), 0, 0, 0, 0, 0 };
    // "Returns the HTREEITEM handle to the new item if successful, or NULL otherwise."
    for (1..3) |i| try testing.expectEqual(@as(isize, @intCast(i)), SendMessageA(hwnd, 0x1100, 0, @bitCast(@intFromPtr(&insert))));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1100, 0, 0));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1105, 0, 0)); // TVM_GETCOUNT
    try testing.expectEqual([3]isize{ 0, 1, 2 }, [3]isize{ SendMessageA(hwnd, 0x110A, 9, 0), SendMessageA(hwnd, 0x110B, 9, 2), SendMessageA(hwnd, 0x110A, 9, 0) });
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1101, 0, 1)); // TVM_DELETEITEM
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1105, 0, 0));
}

test "list view items are named by LVITEM and read back within the buffer" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd: usize = 0xB201;
    setControlClass(hwnd, "SysListView32");
    defer releaseControlState(hwnd);
    var item: [10]u32 = @splat(0);
    item[0] = 1; // LVIF_TEXT
    const lParam: isize = @bitCast(@intFromPtr(&item));
    for ([_]usize{ @intFromPtr("zero"), @intFromPtr(L("one")), @intFromPtr("two") }, [_]u32{ 0x1007, 0x104D, 0x1007 }, [_]u32{ 0, 1, 99 }, 0..) |text, msg, at, i| {
        item[1] = at;
        item[5] = @intCast(text);
        try testing.expectEqual(@as(isize, @intCast(i)), SendMessageA(hwnd, msg, 0, lParam));
    }
    try testing.expectEqual(@as(isize, 3), SendMessageA(hwnd, 0x1004, 0, 0));
    // LVM_GETITEM takes the item from the struct, LVM_GETITEMTEXT from wParam.
    const S = struct {
        var buf: [8]u8 = undefined; // below 4 GB, as a stack is not
    };
    const buf = &S.buf;
    buf.* = @splat(0xAA);
    item[1] = 1;
    item[5] = @intCast(@intFromPtr(buf));
    item[6] = 3; // cchTextMax
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1005, 0, lParam));
    try testing.expectEqualStrings("on\x00\xAA", buf[0..4]);
    // An unset iSubItem costs the text only.
    const asked = item[0];
    item[0] = asked | 4; // LVIF_PARAM
    item[2] = 0xDEAD_BEEF;
    item[8] = 0xAAAA_AAAA;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1005, 0, lParam));
    try testing.expectEqual(@as(u32, 0), item[8]);
    try testing.expectEqual(@as(u8, 0), buf[0]);
    item[0] = asked;
    item[2] = 0;
    item[6] = 8;
    try testing.expectEqual(@as(isize, 3), SendMessageA(hwnd, 0x102D, 2, lParam));
    try testing.expectEqualStrings("two\x00", buf[0..4]);
    // Another column's text is not kept, and does not land in the first one.
    item[2] = 1;
    item[5] = @intCast(@intFromPtr("sub"));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x102E, 2, lParam));
    item[2] = 0;
    item[5] = @intCast(@intFromPtr(buf));
    _ = SendMessageA(hwnd, 0x102D, 2, lParam);
    try testing.expectEqualStrings("two\x00", buf[0..4]);
    // LVM_SETCOLUMNWIDTH reads the low word: LVSCW_AUTOSIZE, then a width.
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x101E, 0, 70));
    _ = SendMessageA(hwnd, 0x101B, 0, 0); // LVM_INSERTCOLUMN
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x101E, 0, 0xFFFF));
    try testing.expect(SendMessageA(hwnd, 0x101D, 0, 0) < 100);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x101E, 0, 70));
    try testing.expectEqual(@as(isize, 70), SendMessageA(hwnd, 0x101D, 0, 0));
    // LVM_SETITEMSTATE and the loop over the selection.
    item[3] = 2;
    item[4] = 2;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x102B, 1, lParam));
    try testing.expectEqual([2]isize{ 1, -1 }, [2]isize{ SendMessageA(hwnd, 0x100C, std.math.maxInt(u32), 2), SendMessageA(hwnd, 0x100C, 1, 2) });
    item[3] = 0;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x102B, std.math.maxInt(u32), lParam));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x100C, std.math.maxInt(u32), 2));
}

test "idle: a signal after the epoch reading ends the wait" {
    var event: runtime.Condition = .{};
    // Woken before the sleep starts: an unbounded wait must not block.
    const seen = event.current();
    event.broadcast();
    _ = event.idle(seen, null, 1);

    // Woken from another thread while (or before) this one sleeps.
    const waker = try std.Thread.spawn(.{}, runtime.Condition.broadcast, .{&event});
    defer waker.join();
    const before = event.current();
    while (event.current() == seen +% 1) _ = event.idle(before, null, std.time.ns_per_ms);
    try testing.expectEqual(seen +% 2, event.current());
}

test "idle: a virtual clock is charged the poll and never the limit" {
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    var event: runtime.Condition = .{};
    try testing.expectEqual(@as(u64, 5), event.idle(event.current(), null, 5));
    try testing.expectEqual(@as(u64, 5), event.idle(event.current() -% 1, 99, 5));
    try testing.expectEqual(@as(i128, 1_700_000_000_000_000_010), clock.now_ns);
    // WaitMessage and an expiring MsgWait charge what they always did.
    _ = WaitMessage();
    try testing.expectEqual(@as(i128, 1_700_000_000_010_000_010), clock.now_ns);
    try testing.expectEqual(@as(u32, 258), MsgWaitForMultipleObjects(0, 0, 0, 25, 0));
    try testing.expectEqual(@as(i128, 1_700_000_000_035_000_010), clock.now_ns);
}

test "a post ends an infinite MsgWaitForMultipleObjects" {
    user32.pending_command_mutex.lock();
    const saved_head = user32.pending_messages_head;
    const saved_tail = user32.pending_messages_tail;
    user32.pending_messages_head = 0;
    user32.pending_messages_tail = 0;
    user32.pending_command_mutex.unlock();
    defer {
        user32.pending_command_mutex.lock();
        user32.pending_messages_head = saved_head;
        user32.pending_messages_tail = saved_tail;
        user32.pending_command_mutex.unlock();
    }
    const poster = try std.Thread.spawn(.{}, user32.postMessageTo, .{ 0x1234, w32.WM_USER, 0, 0 });
    defer poster.join();
    try testing.expectEqual(@as(u32, 0), MsgWaitForMultipleObjects(0, 0, 0, 0xFFFFFFFF, 0x0008));
}

/// Empties the message queue for a test; `restore` puts the old bounds back.
const QueueSnapshot = struct {
    head: usize,
    tail: usize,
    command: ?u32,
    needs_paint: bool,

    fn take() QueueSnapshot {
        user32.pending_command_mutex.lock();
        defer user32.pending_command_mutex.unlock();
        const saved: QueueSnapshot = .{
            .head = user32.pending_messages_head,
            .tail = user32.pending_messages_tail,
            .command = user32.pending_command,
            .needs_paint = user32.getNeedsPaint(),
        };
        clearLocked();
        return saved;
    }

    fn clear() void {
        user32.pending_command_mutex.lock();
        defer user32.pending_command_mutex.unlock();
        clearLocked();
    }

    fn clearLocked() void {
        user32.pending_messages_head = 0;
        user32.pending_messages_tail = 0;
        user32.pending_command = null;
        user32.setNeedsPaint(false);
    }

    fn restore(saved: QueueSnapshot) void {
        user32.pending_command_mutex.lock();
        defer user32.pending_command_mutex.unlock();
        user32.pending_messages_head = saved.head;
        user32.pending_messages_tail = saved.tail;
        user32.pending_command = saved.command;
        user32.setNeedsPaint(saved.needs_paint);
    }
};

test "MsgWaitForMultipleObjects waits for its handles, then for input" {
    const saved = QueueSnapshot.take();
    defer saved.restore();
    const WAIT_TIMEOUT: u32 = 258;
    const QS_ALLINPUT: u32 = 0xFF;
    const events = [2]u32{
        @intCast(kernel32_sync.CreateEventA(0, 1, 0, 0)),
        @intCast(kernel32_sync.CreateEventA(0, 1, 0, 0)),
    };
    defer for (events) |h| {
        _ = @import("../kernel32/file.zig").CloseHandle(h);
    };
    const handles = @intFromPtr(&events);

    try testing.expectEqual(WAIT_TIMEOUT, MsgWaitForMultipleObjects(2, handles, 0, 5, QS_ALLINPUT));
    user32.postMessageTo(0x1234, w32.WM_USER, 0, 0);
    try testing.expectEqual(@as(u32, 2), MsgWaitForMultipleObjects(2, handles, 0, 0xFFFFFFFF, QS_ALLINPUT));
    // fWaitAll needs every handle and input together.
    try testing.expectEqual(WAIT_TIMEOUT, MsgWaitForMultipleObjects(2, handles, 1, 5, QS_ALLINPUT));
    _ = kernel32_sync.SetEvent(events[1]);
    try testing.expectEqual(@as(u32, 1), MsgWaitForMultipleObjects(2, handles, 0, 0xFFFFFFFF, QS_ALLINPUT));
    _ = kernel32_sync.SetEvent(events[0]);
    try testing.expectEqual(@as(u32, 0), MsgWaitForMultipleObjects(2, handles, 1, 5, QS_ALLINPUT));
    QueueSnapshot.clear();
    try testing.expectEqual(WAIT_TIMEOUT, MsgWaitForMultipleObjects(2, handles, 1, 5, QS_ALLINPUT));
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), MsgWaitForMultipleObjects(64, handles, 0, 0, QS_ALLINPUT));
    try testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
}

test "MsgWaitForMultipleObjects sees a pending command and honors the wake mask" {
    const saved = QueueSnapshot.take();
    defer saved.restore();
    user32.postCommand(7);
    try testing.expectEqual(@as(u32, 0), MsgWaitForMultipleObjects(0, 0, 0, 5, 0x0008)); // QS_POSTMESSAGE
    try testing.expectEqual(@as(u32, 258), MsgWaitForMultipleObjects(0, 0, 0, 5, 0x0001)); // QS_KEY
    QueueSnapshot.clear();
    user32.postMessageTo(0, w32.WM_KEYDOWN, 'A', 0);
    try testing.expectEqual(@as(u32, 0), MsgWaitForMultipleObjects(0, 0, 0, 5, 0x0001));
    try testing.expectEqual(@as(u32, 258), MsgWaitForMultipleObjects(0, 0, 0, 5, 0x0002)); // QS_MOUSEMOVE
}

fn sendText(send: *const @TypeOf(SendMessageA), hwnd: usize, msg: u32, wParam: usize, text: anytype) isize {
    return send(hwnd, msg, wParam, @bitCast(@intFromPtr(text)));
}

test "SendMessageW list box strings are UTF-16" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd: usize = 0x10016;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "ListBox");
    try testing.expectEqual(@as(isize, 0), sendText(SendMessageW, hwnd, 0x0180, 0, L("caf\u{00E9}")));
    try testing.expectEqual(@as(isize, 1), sendText(SendMessageW, hwnd, 0x0180, 0, L("\u{0416}uk")));
    var wide: [8]u16 = @splat(0xFFFF);
    try testing.expectEqual(@as(isize, 3), SendMessageW(hwnd, 0x018A, 1, 0));
    try testing.expectEqual(@as(isize, 3), sendText(SendMessageW, hwnd, 0x0189, 1, &wide));
    try testing.expectEqualSlices(u16, L("\u{0416}uk") ++ .{ 0, 0xFFFF }, wide[0..5]);
    try testing.expectEqual(@as(isize, 1), sendText(SendMessageW, hwnd, 0x018F, 0xFFFFFFFF, L("\u{0436}U")));
    // The same item through the ANSI message.
    var narrow: [8]u8 = @splat(0xFF);
    try testing.expectEqual(@as(isize, 4), sendText(SendMessageA, hwnd, 0x0189, 0, &narrow));
    try testing.expectEqualStrings("caf\xE9\x00\xFF", narrow[0..6]);
}

test "list box requests report LB_ERR and searches start after wParam" {
    const hwnd: usize = 0x10017;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "ListBox");
    for ([_][*:0]const u8{ "ab", "xy", "ac" }) |item| _ = sendText(SendMessageA, hwnd, 0x0180, 0, item);
    var out: [8]u8 = @splat(0xFF);
    try testing.expectEqual(@as(isize, -1), sendText(SendMessageA, hwnd, 0x0189, 3, &out)); // LB_GETTEXT
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x018A, 3, 0)); // LB_GETTEXTLEN
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x0182, 3, 0)); // LB_DELETESTRING
    // LB_FINDSTRING: the item after wParam first, then around to the top.
    try testing.expectEqual(@as(isize, 2), sendText(SendMessageA, hwnd, 0x018F, 0, "a"));
    try testing.expectEqual(@as(isize, 0), sendText(SendMessageA, hwnd, 0x018F, 2, "a"));
    try testing.expectEqual(@as(isize, 0), sendText(SendMessageA, hwnd, 0x018F, 0x7FFFFFFF, "a"));
    // LB_SETCURSEL
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x0186, 2, 0));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x0186, 3, 0));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x0188, 0, 0));
    // The selection follows its item when one above it goes away.
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x0182, 0, 0));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0188, 0, 0));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0182, 1, 0));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x0188, 0, 0));
}

test "SendMessageTimeout stores the message result and returns nonzero" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd: usize = 0x10018;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "ListBox");
    var result: u32 = 0xCCCCCCCC;
    try testing.expectEqual(@as(isize, 1), SendMessageTimeoutW(hwnd, 0x0180, 0, @bitCast(@intFromPtr(L("one"))), 0, 100, &result));
    try testing.expectEqual(@as(u32, 0), result);
    try testing.expectEqual(@as(isize, 1), SendMessageTimeoutA(hwnd, 0x018B, 0, 0, 0, 100, &result));
    try testing.expectEqual(@as(u32, 1), result);
    try testing.expectEqual(@as(isize, 1), SendMessageTimeoutA(hwnd, 0x018B, 0, 0, 0, 100, null));
}

test "up-down range takes the maximum from the low word, both signed" {
    const hwnd: usize = 0x10019;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "msctls_updown32");
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0465, 0, 100)); // MAKELONG(100, 0)
    try testing.expectEqual(@as(isize, 100), SendMessageA(hwnd, 0x0466, 0, 0));
    _ = SendMessageA(hwnd, 0x0467, 0, 5);
    try testing.expectEqual(@as(isize, 5), SendMessageA(hwnd, 0x0468, 0, 0));
    _ = SendMessageA(hwnd, 0x0467, 0, 500);
    try testing.expectEqual(@as(isize, 100), SendMessageA(hwnd, 0x0468, 0, 0));
    // MAKELONG(10, -10): both ends signed, and so is the position.
    _ = SendMessageA(hwnd, 0x0465, 0, @as(i32, @bitCast(@as(u32, 0xFFF6000A))));
    var min: i32 = 0;
    var max: i32 = 0;
    _ = SendMessageA(hwnd, 0x0470, @intFromPtr(&min), @bitCast(@intFromPtr(&max)));
    try testing.expectEqual([2]i32{ -10, 10 }, [2]i32{ min, max });
    _ = SendMessageA(hwnd, 0x0467, 0, 0xFFFB); // MAKELONG(-5, 0)
    try testing.expectEqual(@as(isize, 0xFFFB), SendMessageA(hwnd, 0x0468, 0, 0));
    try testing.expectEqual(@as(isize, -5), SendMessageA(hwnd, 0x0472, 0, 0));
    // An upper end below the lower one counts the other way.
    _ = SendMessageA(hwnd, 0x046F, 100, 0);
    _ = SendMessageA(hwnd, 0x0471, 0, 40);
    try testing.expectEqual(@as(isize, 40), SendMessageA(hwnd, 0x0472, 0, 0));
}

test "up-down range reaches the frontend" {
    const saved_updates = renderer.cached_control_text_updates;
    renderer.cached_control_text_updates = .empty;
    const previous_allocator = renderer.swapAllocatorForTest(testing.allocator);
    defer {
        for (renderer.cached_control_text_updates.items) |update| testing.allocator.free(update);
        renderer.cached_control_text_updates.deinit(testing.allocator);
        renderer.cached_control_text_updates = saved_updates;
        renderer.restoreAllocatorForTest(previous_allocator);
    }
    const hwnd: usize = 0x1001A;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "msctls_updown32");
    _ = SendMessageA(hwnd, 0x0465, 0, 0x000A0014); // MAKELONG(20, 10)
    try testing.expect(std.mem.endsWith(u8, renderer.cached_control_text_updates.getLast(), "\"min\":10,\"max\":20}"));
    _ = SendMessageA(hwnd, 0x046F, 30, 40);
    try testing.expect(std.mem.endsWith(u8, renderer.cached_control_text_updates.getLast(), "\"min\":30,\"max\":40}"));
    _ = SendMessageA(hwnd, 0x0471, 0, 37); // UDM_SETPOS32
    try testing.expect(std.mem.endsWith(u8, renderer.cached_control_text_updates.getLast(), "\"value\":37}"));
}

test "a status bar keeps its parts and text of each" {
    const saved_texts = user32.hwnd_texts;
    defer user32.hwnd_texts = saved_texts;
    const hwnd: usize = 0x1001C;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "msctls_statusbar32");
    const guest = struct {
        var edges = [_]i32{ 100, 200, -1 };
        var got = [_]i32{ 7, 7, 7, 7 };
        const text: [:0]const u8 = "Ready";
    };
    const edges_ptr: isize = @bitCast(@intFromPtr(&guest.edges));
    const got_ptr: isize = @bitCast(@intFromPtr(&guest.got));
    const text_ptr: isize = @bitCast(@intFromPtr(guest.text.ptr));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0406, 0, 0)); // SB_GETPARTS
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0401, 0, text_ptr)); // SB_SETTEXTA
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0401, 1, text_ptr)); // no such part yet
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0404, 3, edges_ptr)); // SB_SETPARTS
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0401, 0x0202, text_ptr)); // part 2, SBT_POPOUT
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0401, 0x1001, 0x1234)); // owner-drawn: not a string
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0404, 257, edges_ptr));
    try testing.expectEqual(@as(isize, 3), SendMessageA(hwnd, 0x0406, 4, got_ptr));
    try testing.expectEqual([4]i32{ 100, 200, -1, 7 }, guest.got);
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("Ready", user32.hwnd_texts.copy(hwnd, &buf));
    // SB_GETTEXTA, SB_GETTEXTLENGTHW: the style is in the high word.
    var out: [8]u8 = @splat(0xCC);
    try testing.expectEqual(@as(isize, 0x0200_0005), SendMessageA(hwnd, 0x0402, 2, @bitCast(@intFromPtr(&out))));
    try testing.expectEqualStrings("Ready", out[0..5]);
    try testing.expectEqual(@as(isize, 0x0200_0005), SendMessageA(hwnd, 0x040C, 2, 0));
    try testing.expectEqual(@as(isize, 0x1234), SendMessageA(hwnd, 0x0402, 1, @bitCast(@intFromPtr(&out)))); // the owner's value
    // Parts that still exist keep their text, a dropped one comes back empty.
    _ = SendMessageA(hwnd, 0x0401, 1, text_ptr);
    _ = SendMessageA(hwnd, 0x0404, 2, edges_ptr);
    _ = SendMessageA(hwnd, 0x0404, 3, edges_ptr);
    try testing.expectEqual(@as(isize, 5), SendMessageA(hwnd, 0x0403, 0, 0));
    try testing.expectEqual(@as(isize, 5), SendMessageA(hwnd, 0x0403, 1, 0));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0403, 2, 0));
}

test "hooks are kept by handle and refused with the documented error" {
    const first = hook.SetWindowsHookEx(3, 0x401000, 0, 7); // WH_GETMESSAGE
    const second = hook.SetWindowsHookEx(3, 0x402000, 0, 7);
    try testing.expect(first != 0 and second != 0 and first != second);
    // Neither watches this thread, so no guest code runs.
    var msg = user32.makeMsg(1, w32.WM_KEYDOWN, 'A', 0);
    try testing.expect(hook.filterMessage(&msg, true));
    try testing.expect(hook.allows(hook.HCBT_SETFOCUS, 1, 0));
    try testing.expectEqual(@as(usize, 0), hook.CallNextHookEx(second, 0, 1, 0));
    for ([_]struct { i32, usize, usize, u32, u32 }{
        .{ 15, 0x401000, 0, 7, 1426 }, // ERROR_INVALID_HOOK_FILTER
        .{ 3, 0, 0, 7, 1427 }, // ERROR_INVALID_FILTER_PROC
        .{ 3, 0x401000, 0, 0, 1428 }, // ERROR_HOOK_NEEDS_HMOD
        .{ 7, 0x401000, 0, 7, 120 }, // WH_MOUSE: ERROR_CALL_NOT_IMPLEMENTED
    }) |case| {
        try testing.expectEqual(@as(usize, 0), hook.SetWindowsHookEx(case[0], case[1], case[2], case[3]));
        try testing.expectEqual(case[4], kernel32_error.GetLastError());
    }
    try testing.expectEqual(@as(i32, 1), hook.UnhookWindowsHookEx(first));
    try testing.expectEqual(@as(i32, 0), hook.UnhookWindowsHookEx(first));
    try testing.expectEqual(@as(u32, 1404), kernel32_error.GetLastError()); // ERROR_INVALID_HOOK_HANDLE
    try testing.expectEqual(@as(i32, 1), hook.UnhookWindowsHookEx(second));
}

test "progress bar positions stay in range and step" {
    const hwnd: usize = 0x1001B;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "msctls_progress32");
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0402, 95, 0)); // PBM_SETPOS
    try testing.expectEqual(@as(isize, 95), SendMessageA(hwnd, 0x0403, 0xFFFFFFFB, 0)); // PBM_DELTAPOS, -5
    try testing.expectEqual(@as(isize, 90), SendMessageA(hwnd, 0x0405, 0, 0)); // PBM_STEPIT, step 10
    try testing.expectEqual(@as(isize, 100), SendMessageA(hwnd, 0x0405, 0, 0));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0408, 0, 0));
    try testing.expectEqual(@as(isize, 10), SendMessageA(hwnd, 0x0404, 7, 0)); // PBM_SETSTEP
    _ = SendMessageA(hwnd, 0x0402, 500, 0);
    try testing.expectEqual(@as(isize, 100), SendMessageA(hwnd, 0x0408, 0, 0));
    try testing.expectEqual(@as(isize, 100 << 16), SendMessageA(hwnd, 0x0406, 5, 50)); // PBM_SETRANGE32
    try testing.expectEqual(@as(isize, 50 << 16 | 5), SendMessageA(hwnd, 0x0401, 0, 90 << 16 | 2)); // PBM_SETRANGE
    try testing.expectEqual(@as(isize, 90 << 16 | 2), SendMessageA(hwnd, 0x0406, 0, 100));
}

test "an event ends an infinite MsgWaitForMultipleObjects without a poll" {
    const saved = QueueSnapshot.take();
    defer saved.restore();
    const event: u32 = @intCast(kernel32_sync.CreateEventA(0, 1, 0, 0));
    defer _ = @import("../kernel32/file.zig").CloseHandle(event);
    try testing.expect(!@import("../kernel32/process.zig").exitNeedsPolling(event));
    const setter = try std.Thread.spawn(.{}, struct {
        fn run(handle: usize) void {
            runtime.pauseOrAdvance(20 * std.time.ns_per_ms);
            _ = kernel32_sync.SetEvent(handle);
        }
    }.run, .{event});
    defer setter.join();
    try testing.expectEqual(@as(u32, 0), MsgWaitForMultipleObjects(1, @intFromPtr(&event), 0, 0xFFFFFFFF, 0));
}

test "an address and a hot key typed in the UI reach the guest" {
    const saved_queue = QueueSnapshot.take();
    defer saved_queue.restore();
    const hwnd: usize = 0xB3A1;
    user32.updateWindowInfo(hwnd, .id, 640);
    setControlClass(hwnd, "SysIPAddress32");
    defer {
        releaseControlState(hwnd);
        user32.removeWindowInfo(hwnd);
    }
    var address: u32 = 0;
    const out: isize = @bitCast(@intFromPtr(&address));
    setTypedText(640, "10.0..255");
    try testing.expectEqual(@as(isize, 3), SendMessageA(hwnd, 0x0466, 0, out)); // IPM_GETADDRESS
    try testing.expectEqual(@as(u32, 0x0A00_00FF), address);
    setTypedText(640, "");
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0469, 0, 0)); // IPM_ISBLANK
    // The other control whose text is its value.
    setControlClass(hwnd, "msctls_hotkey32");
    setTypedText(640, "Ctrl + F5");
    try testing.expectEqual(@as(isize, 0x0274), SendMessageA(hwnd, 0x0402, 0, 0)); // HKM_GETHOTKEY
}

test "a choice and typed text of the page reach the guest and stay for replay" {
    const saved_queue = QueueSnapshot.take();
    defer saved_queue.restore();
    const saved_count = user32.window_info_count;
    const saved_target = user32.command_target.load(.acquire);
    const saved_updates = renderer.cached_control_text_updates;
    const saved_allocator = renderer.swapAllocatorForTest(testing.allocator);
    defer {
        user32.window_info_count = saved_count;
        user32.command_target.store(saved_target, .release);
        for (renderer.cached_control_text_updates.items) |old| testing.allocator.free(old);
        renderer.cached_control_text_updates.deinit(testing.allocator);
        renderer.cached_control_text_updates = saved_updates;
        renderer.restoreAllocatorForTest(saved_allocator);
    }
    user32.window_info_count = 0;
    renderer.cached_control_text_updates = .empty;
    QueueSnapshot.clear();
    const parent: usize = 0xB2F0;
    const list: usize = 0xB200;
    const combo = list + 1;
    const edit = list + 2;
    for ([_][]const u8{ "ListBox", "COMBOBOX", "Edit" }, 0..) |class, i| {
        setControlClass(list + i, class);
        user32.updateWindowInfo(list + i, .id, @intCast(600 + i));
        user32.updateWindowInfo(list + i, .ctrl_id, @intCast(600 + i));
        user32.updateWindowInfo(list + i, .parent, @bitCast(@as(isize, @intCast(parent))));
    }
    defer for ([_]usize{ list, combo, edit }) |hwnd| {
        releaseControlState(hwnd);
        user32.hwnd_texts.remove(hwnd);
    };
    user32.command_target.store(parent, .release);
    for ([_]usize{ list, combo }) |hwnd| {
        const add: u32 = if (hwnd == list) 0x0180 else 0x0143;
        for ([_][]const u8{ "a\x00", "b\x00" }) |text| _ = sendText(&SendMessageA, hwnd, add, 0, text.ptr);
    }

    // LB_SETCURSEL and CB_SETCURSEL show, and later items do not hide it.
    _ = SendMessageA(list, 0x0186, 1, 0);
    _ = SendMessageA(combo, 0x014E, 1, 0);
    _ = sendText(&SendMessageA, list, 0x0180, 0, "c\x00");
    try expectReplay("{\"type\":\"set_control_selection\",\"id\":600,\"index\":1}", true);

    // Without LBS_NOTIFY the choice is silent; an index out of range is none.
    setListboxCursor(600, 0);
    setListboxCursor(600, 3);
    setListboxCursor(3_000_000_000, 0);
    toggleAutoButton(3_000_000_000);
    try testing.expectEqual(@as(isize, 0), SendMessageA(list, 0x0188, 0, 0));
    try testing.expectEqual(user32.pending_messages_tail, user32.pending_messages_head);
    setListboxCursor(601, 0);
    try testing.expectEqual(@as(isize, 0), SendMessageA(combo, 0x0147, 0, 0));
    try expectReplay("{\"type\":\"set_control_selection\",\"id\":601,\"index\":0}", true);

    // Two keystrokes before the guest looks are one EN_CHANGE.
    setTypedText(602, "caf");
    setTypedText(602, "caf\u{e9}\r\n\"q\"");
    var buf: [16]u8 = undefined;
    try testing.expectEqual(@as(isize, 9), SendMessageA(edit, 0x000D, buf.len, @bitCast(@intFromPtr(&buf)))); // WM_GETTEXT
    try testing.expectEqualStrings("caf\xe9\r\n\"q\"", buf[0..9]);
    try expectReplay("{\"type\":\"update_control_text\",\"id\":602,\"text\":\"caf\u{e9}\\n\\\"q\\\"\"}", false);
    const long = try testing.allocator.alloc(u8, user32.max_text + 9);
    defer testing.allocator.free(long);
    @memset(long, 'z');
    setTypedText(602, long);
    try testing.expectEqual(@as(isize, user32.max_text), SendMessageA(edit, 0x000E, 0, 0)); // WM_GETTEXTLENGTH
    try testing.expectEqual(@as(usize, user32.max_text), std.mem.countScalar(u8, renderer.cached_control_text_updates.items[renderer.cached_control_text_updates.items.len - 1], 'z'));

    const at = user32.pending_messages_tail;
    try testing.expectEqual((at + 3) % user32.pending_messages.len, user32.pending_messages_head);
    for ([_]usize{ 9 << 16 | 601, 1 << 16 | 601, 0x0300 << 16 | 602 }, [_]usize{ combo, combo, edit }, 0..) |wparam, control, i| {
        const msg = user32.pending_messages[(at + i) % user32.pending_messages.len];
        try testing.expectEqual([4]usize{ parent, w32.WM_COMMAND, wparam, control }, [4]usize{ msg.hwnd, msg.message, msg.wParam, @intCast(msg.lParam) });
    }

    // The text of a combo box is its entry's, until the user types another.
    QueueSnapshot.clear();
    const lp: isize = @bitCast(@intFromPtr(&buf));
    try testing.expectEqual(@as(isize, 1), SendMessageA(combo, 0x000D, buf.len, lp));
    try testing.expectEqualStrings("a\x00", buf[0..2]);
    setTypedText(601, "new");
    try testing.expectEqual([2]isize{ 3, -1 }, [2]isize{ SendMessageA(combo, 0x000D, buf.len, lp), SendMessageA(combo, 0x0147, 0, 0) });
    try testing.expectEqualStrings("new\x00", buf[0..4]);
    const CBN_EDITCHANGE = 5;
    try testing.expectEqual(@as(usize, CBN_EDITCHANGE << 16 | 601), user32.pending_messages[user32.pending_messages_tail].wParam);
    _ = SendMessageA(combo, 0x014E, 1, 0);
    try testing.expectEqual(@as(isize, 1), SendMessageA(combo, 0x000D, buf.len, lp));
    try testing.expectEqualStrings("b\x00", buf[0..2]);
    _ = SendMessageA(combo, 0x014B, 0, 0); // CB_RESETCONTENT
    try testing.expectEqual(@as(isize, 0), SendMessageA(combo, 0x000D, buf.len, lp));

    // The focus: of the list box once that has LBS_NOTIFY.
    QueueSnapshot.clear();
    for ([_]i32{ 0, 1 }) |style| {
        user32.updateWindowInfo(list, .style, style);
        focusChanged(list, true);
    }
    focusChanged(combo, true);
    focusChanged(edit, true);
    const first = user32.pending_messages_tail;
    for ([_]usize{ 4 << 16 | 600, 3 << 16 | 601, 0x100 << 16 | 602 }, 0..) |wparam, i| {
        try testing.expectEqual(wparam, user32.pending_messages[(first + i) % user32.pending_messages.len].wParam);
    }
}

/// The replay has `json`; `last` says after the items of its list too.
fn expectReplay(json: []const u8, last: bool) !void {
    const items = renderer.cached_control_text_updates.items;
    const at = for (items, 0..) |item, i| {
        if (std.mem.eql(u8, item, json)) break i;
    } else return error.NotReplayed;
    if (!last) return;
    const id = json[std.mem.find(u8, json, "\"id\"").?..std.mem.findLast(u8, json, ",").?];
    for (items[at + 1 ..]) |item| try testing.expect(std.mem.find(u8, item, id) == null);
}

test "a dialog's default button moves with DM_SETDEFID and BM_SETSTYLE" {
    const dlg: usize = 0xB900;
    try testing.expectEqual(@as(?isize, null), dialog.defaultButton(dlg, 0x0402, 0));
    try testing.expectEqual(@as(?isize, 0), dialog.defaultButton(dlg, 0x0400, 0));
    for ([_]usize{ 0xB901, 0xB902 }, 1..) |hwnd, id| {
        user32.getWindowInfo(hwnd).?.* = .{ .hwnd = hwnd, .parent = dlg, .ctrl_id = @intCast(id), .style = @as(i32, 0x50010000) + @intFromBool(id == 1) };
        setControlClass(hwnd, "Button");
    }
    defer for ([_]usize{ 0xB901, 0xB902 }) |hwnd| {
        releaseControlState(hwnd);
        user32.removeWindowInfo(hwnd);
    };
    const has_id = 0x534B0000;
    try testing.expectEqual(@as(?isize, has_id + 1), dialog.defaultButton(dlg, 0x0400, 0));
    try testing.expectEqual(@as(?isize, 1), dialog.defaultButton(dlg, 0x0401, 2));
    try testing.expectEqual(@as(?isize, has_id + 2), dialog.defaultButton(dlg, 0x0400, 0));
    try testing.expectEqual(@as(i32, 0x50010000), user32.snapshotWindowInfo(0xB901).?.style);
    _ = SendMessageA(0xB902, 0x00F4, 0, 1);
    try testing.expectEqual(@as(?isize, 0), dialog.defaultButton(dlg, 0x0400, 0));
}

test "list view items are selected and found by their state" {
    const hwnd: usize = 0xB280;
    setControlClass(hwnd, "SysListView32");
    defer releaseControlState(hwnd);
    const st = listBoxStateOf(hwnd).?;
    for (st.rows[0..3]) |*row| row.* = .{};
    st.count = 3;
    var item: [10]u32 = @splat(0); // LVITEM: state at 3, stateMask at 4
    const lp: isize = @bitCast(@intFromPtr(&item));
    const LVNI_SELECTED = 2;
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x100C, std.math.maxInt(usize), LVNI_SELECTED));
    item[3] = LVIS_SELECTED;
    item[4] = LVIS_SELECTED;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x102B, 2, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x102B, 3, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x100C, std.math.maxInt(usize), LVNI_SELECTED));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x100C, 2, LVNI_SELECTED));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x100C, std.math.maxInt(usize), 0));
    try testing.expectEqual(@as(isize, -1), SendMessageA(hwnd, 0x100C, 2, 0));
    try testing.expectEqual(@as(isize, LVIS_SELECTED), SendMessageA(hwnd, 0x102C, 2, LVIS_SELECTED));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x102C, 1, LVIS_SELECTED));
    // MFC clears the selection with state 0 under the mask, for one item or all.
    item[3] = 0;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x102B, 1, lp));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1032, 0, 0)); // LVM_GETSELECTEDCOUNT
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x102B, std.math.maxInt(usize), lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1032, 0, 0));
}

test "tree items know their relatives, state and value, and take their branch along" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0xB2A0;
    setControlClass(hwnd, "SysTreeView32");
    defer releaseControlState(hwnd);
    // TVINSERTSTRUCT: parent, after, then a TVITEM: mask, item, state, stateMask, text, ..., lParam.
    var insert: [12]u32 = @splat(0);
    insert[2] = 1 | 4; // TVIF_TEXT | TVIF_PARAM
    insert[6] = @intCast(@intFromPtr("item"));
    for ([_]u32{ 0, 1, 1, 0 }, 1..) |parent, item| {
        insert[0] = parent;
        insert[11] = @intCast(100 + item);
        try testing.expectEqual(@as(isize, @intCast(item)), SendMessageA(hwnd, 0x1100, 0, @bitCast(@intFromPtr(&insert))));
    }
    // TVM_GETNEXTITEM: root, next, previous, parent, child.
    for ([_][3]isize{ .{ 0, 0, 1 }, .{ 1, 1, 4 }, .{ 1, 2, 3 }, .{ 1, 3, 0 }, .{ 2, 3, 2 }, .{ 2, 4, 1 }, .{ 3, 3, 1 }, .{ 3, 1, 0 }, .{ 4, 1, 2 }, .{ 4, 4, 0 } }) |case| {
        try testing.expectEqual(case[2], SendMessageA(hwnd, 0x110A, @intCast(case[0]), case[1]));
    }
    var item: [10]u32 = @splat(0);
    item[0] = 4; // TVIF_PARAM
    item[1] = 3;
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x110C, 0, @bitCast(@intFromPtr(&item)))); // TVM_GETITEMA
    try testing.expectEqual(@as(u32, 103), item[9]);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1101, 0, 1)); // TVM_DELETEITEM
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1105, 0, 0)); // TVM_GETCOUNT
}

test "the page of a tab control is its area without the tabs, and back" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0xB2A1;
    setControlClass(hwnd, "SysTabControl32");
    defer releaseControlState(hwnd);
    var rect: w32.RECT = .{ .left = 10, .top = 20, .right = 210, .bottom = 120 };
    const whole = rect;
    const lp: isize = @bitCast(@intFromPtr(&rect));
    _ = SendMessageA(hwnd, 0x1328, 0, lp); // TCM_ADJUSTRECT
    try testing.expect(rect.left > whole.left and rect.top > whole.top + 16 and rect.right < whole.right and rect.bottom < whole.bottom);
    _ = SendMessageA(hwnd, 0x1328, 1, lp);
    try testing.expectEqual(whole, rect);
}

test "WM_GETDLGCODE tells buttons, texts and fields apart" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const cases = [_]struct { [:0]const u8, u32, isize }{
        .{ "Button", 0, 0x2020 },
        .{ "Button", 1, 0x2010 },
        .{ "Button", 3, 0x2000 },
        .{ "BUTTON", 0x50010009, 0x2040 }, // WS_CHILD, WS_VISIBLE, WS_TABSTOP
        .{ "Button", 7, 0x100 },
        .{ "Static", 0, 0x100 },
        .{ "Edit", 0, 0x89 },
        .{ "Edit", 4, 0x8D },
        .{ "ComboBox", 3, 0x81 },
        .{ "msctls_progress32", 0, 0 },
    };
    user32.window_info_count = 1;
    for (cases, 0..) |case, i| {
        const hwnd = 0x7E10 + i;
        setControlClass(hwnd, case[0]);
        defer releaseControlState(hwnd);
        user32.window_info_table[0] = .{ .hwnd = hwnd, .style = @bitCast(case[1]) };
        try testing.expectEqual(case[2], controlProc(hwnd, 0x0087, 0, 0, false));
    }
}

test "a static keeps the picture it is given" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const hwnd: usize = 0xB2A2;
    user32.window_info_table[0] = .{ .hwnd = hwnd, .style = 3 }; // SS_ICON
    user32.window_info_count = 1;
    setControlClass(hwnd, "Static");
    defer releaseControlState(hwnd);
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0170, 0x1234, 0)); // STM_SETICON returns the one before
    try testing.expectEqual(@as(isize, 0x1234), SendMessageA(hwnd, 0x0171, 0, 0)); // STM_GETICON
    try testing.expectEqual(@as(isize, 0x1234), SendMessageA(hwnd, 0x0172, 1, 0x5678)); // STM_SETIMAGE, IMAGE_ICON
    try testing.expectEqual(@as(isize, 0x5678), SendMessageA(hwnd, 0x0173, 1, 0)); // STM_GETIMAGE
}

test "an edit control is modified by the user, not by the program that fills it" {
    const saved_allocator = renderer.swapAllocatorForTest(testing.allocator);
    const saved = renderer.edit_modified.load(.acquire);
    defer {
        renderer.clearEditText(testing.allocator);
        renderer.restoreAllocatorForTest(saved_allocator);
        renderer.edit_modified.store(saved, .release);
    }
    const modified = struct {
        fn get() ?isize {
            return handleEditMsg(0x00B8, 0, 0, false); // EM_GETMODIFY
        }
    }.get;
    renderer.setEditTextFromSlice("a");
    try testing.expectEqual(@as(?isize, 0), modified());
    renderer.setEditTextFromUi("a");
    try testing.expectEqual(@as(?isize, 0), modified());
    renderer.setEditTextFromUi("ab");
    try testing.expectEqual(@as(?isize, 1), modified());
    _ = handleEditMsg(0x00B9, 0, 0, false); // EM_SETMODIFY
    try testing.expectEqual(@as(?isize, 0), modified());
    _ = handleEditMsg(0x0102, 'c', 0, false); // WM_CHAR
    try testing.expectEqual(@as(?isize, 1), modified());
}

test "the text of an edit control goes in and out through its memory handle" {
    const mem = @import("../kernel32/mem.zig");
    const saved_allocator = renderer.swapAllocatorForTest(testing.allocator);
    const saved = .{ user32.edit_text_handle.load(.acquire), user32.getEditSelStart(), user32.getEditSelEnd() };
    user32.edit_text_handle.store(0, .release);
    defer {
        renderer.clearEditText(testing.allocator);
        renderer.restoreAllocatorForTest(saved_allocator);
        user32.edit_text_handle.store(saved[0], .release);
        user32.setEditSelStart(saved[1]);
        user32.setEditSelEnd(saved[2]);
    }
    renderer.setEditTextFromSlice("one\r\nd\u{e9}j\u{e0}");
    const first: usize = @bitCast(handleEditMsg(0x00BD, 0, 0, true).?); // EM_GETHANDLE
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("one\r\nd\u{e9}j\u{e0}", user32.guestText(first, true, &buf));

    const given = mem.LocalReAlloc(0, 8, 0);
    @memcpy(@as([*]u8, @ptrFromInt(trace.addr(given)))[0..8], "second\x00\x00");
    editSelected(3, 5);
    _ = handleEditMsg(0x00BC, given, 0, false); // EM_SETHANDLE
    try testing.expectEqual(@as(isize, 0), handleEditMsg(0x00B0, 0, 0, false).?); // EM_GETSEL
    try testing.expectEqual(given, @as(usize, @bitCast(handleEditMsg(0x00BD, 0, 0, false).?)));
    renderer.setEditTextFromSlice("a text that is longer than its block is");
    const moved: usize = @bitCast(handleEditMsg(0x00BD, 0, 0, false).?);
    try testing.expectEqualStrings("a text that is longer than its block is", user32.guestText(moved, false, &buf));
    _ = mem.LocalFree(@ptrFromInt(trace.addr(first)));
    _ = mem.LocalFree(@ptrFromInt(trace.addr(moved)));
}
