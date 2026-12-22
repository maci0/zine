const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const nfd = @import("../../nfd.zig");
const user32 = @import("state.zig");
const w32 = @import("../constants.zig");
const civil_time = @import("../civil_time.zig");
const w32cc = @import("../../calling_convention.zig");
const kernel32_time = @import("../kernel32/time.zig");

pub fn PeekMessageA(lpMsg: *user32.MSG, hWnd: usize, wMsgFilterMin: u32, wMsgFilterMax: u32, wRemoveMsg: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = wMsgFilterMin;
    _ = wMsgFilterMax;

    {
        const rend_poll = @import("../../gui/renderer.zig");
        rend_poll.pollHostEvents();
    }

    // Scope the mutex to just the message queue checks. The WM_PAINT branch
    // below collects its dispatch targets under the lock and runs them after
    // releasing it (see paint_infos): a child WndProc runs guest code that
    // may PostMessage/PeekMessage, and the spinlock is not reentrant, so
    // dispatching under it self-deadlocked the pumping thread.
    var paint_infos: ?@TypeOf(user32.snapshotAllWindowInfo()) = null;
    var paint_proc: usize = 0;
    {
        user32.pending_command_mutex.lock();
        defer user32.pending_command_mutex.unlock();

        if (!user32.getHasActivated()) {
            {
                const msg = lpMsg;
                msg.hwnd = @intCast(user32.getGlobalHwnd());
                msg.message = w32.WM_ACTIVATE;
                msg.wParam = w32.WA_ACTIVE;
                msg.lParam = 0;
                msg.time = user32.msgTime();
                msg.pt_x = 0;
                msg.pt_y = 0;
            }

            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Returning WM_ACTIVATE\n", .{});
                user32.setHasActivated(true);
            }
            return 1;
        }

        // WM_ACTIVATEAPP tells the app it's now the foreground application.
        // Many fullscreen games (esp. DirectX) skip rendering without this.
        const AA = struct {
            var sent: bool = false;
        };
        if (!AA.sent) {
            {
                const msg = lpMsg;
                msg.hwnd = @intCast(user32.getGlobalHwnd());
                msg.message = w32.WM_ACTIVATEAPP;
                msg.wParam = 1; // TRUE = app is being activated
                msg.lParam = 0;
                msg.time = user32.msgTime();
                msg.pt_x = 0;
                msg.pt_y = 0;
            }
            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Returning WM_ACTIVATEAPP\n", .{});
                AA.sent = true;
            }
            return 1;
        }

        if (user32.pending_command) |cmd_id| {
            {
                const msg = lpMsg;
                msg.hwnd = @intCast(user32.getGlobalHwnd());
                msg.message = w32.WM_COMMAND;
                msg.wParam = cmd_id;
                msg.lParam = 0;
                msg.time = user32.msgTime();
                msg.pt_x = 0;
                msg.pt_y = 0;
            }

            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Returning WM_COMMAND({d})\n", .{cmd_id});
                user32.pending_command = null;
            }
            return 1;
        }

        if (user32.pending_messages_tail != user32.pending_messages_head) {
            {
                const msg = lpMsg;
                msg.* = user32.pending_messages[user32.pending_messages_tail];
            }
            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                user32.pending_messages_tail = (user32.pending_messages_tail + 1) % user32.pending_messages.len;
            }
            return 1;
        }

        if (user32.getNeedsPaint()) {
            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Dispatching WM_PAINT to all windows\n", .{});
                user32.setNeedsPaint(false);

                // Collect the child-paint targets now, dispatch after the
                // lock drops below: callWndProcSafe runs guest code whose
                // PostMessage/PeekMessage would re-take this non-reentrant
                // spinlock and spin forever on the same thread.
                if (user32.getGlobalWndproc()) |wndproc| {
                    paint_infos = user32.snapshotAllWindowInfo();
                    paint_proc = @intFromPtr(wndproc);
                }
            }
            // Return WM_PAINT for the main form
            {
                const msg = lpMsg;
                msg.hwnd = @intCast(user32.getGlobalHwnd());
                msg.message = w32.WM_PAINT;
                msg.wParam = 0;
                msg.lParam = 0;
                msg.time = user32.msgTime();
                msg.pt_x = 0;
                msg.pt_y = 0;
            }
            return 1;
        }
    } // mutex released here

    // Dispatch the collected child WM_PAINTs with no message-queue lock held,
    // so a WndProc that posts or peeks re-enters freely (mirrors the modal
    // dialog loop in dialog.zig, which dispatches outside the lock).
    if (paint_infos) |*targets| {
        for (targets.entries[0..targets.count]) |*info| {
            if (info.hwnd != 0 and info.hwnd != user32.getGlobalHwnd()) {
                // Use per-window WndProc if set, else class WndProc
                const wp = if (info.proc != 0) info.proc else paint_proc;
                if (trace.enable_tracing) trace.print("USER32: WM_PAINT dispatch child hwnd={x} proc={x}\n", .{ info.hwnd, wp });
                var err: u32 = 0;
                _ = user32.callWndProcSafe(wp, info.hwnd, w32.WM_PAINT, 0, 0, &err);
                if (trace.enable_tracing and err != 0) trace.print("USER32: WM_PAINT dispatch child hwnd={x} FAILED (err={d})\n", .{ info.hwnd, err });
            }
        }
    }

    // Check for expired SetTimer-based timers — WM_TIMER has lowest priority (after WM_PAINT)
    const input = @import("../user32/input.zig");
    // Must pair with input.safeMilliTs(): same (monotonic) clock on both
    // sides of the elapsed-time comparison, or a wall-clock step would make
    // timers fire never or continuously. Claim under timers_mutex, the
    // same lock the dispatcher thread claims with: one elapsed period is
    // one WM_TIMER, whichever producer wins it (PM_NOREMOVE only peeks).
    const now = runtime.monoMilliTimestamp();
    const due = if ((wRemoveMsg & w32.PM_REMOVE) != 0)
        input.claimDueTimer(now)
    else
        input.peekDueTimer(now);
    if (due) |timer| {
        const msg = lpMsg;
        msg.hwnd = @intCast(timer.hwnd);
        msg.message = w32.WM_TIMER;
        msg.wParam = @intCast(timer.id);
        msg.lParam = 0;
        msg.time = user32.msgTime();
        msg.pt_x = 0;
        msg.pt_y = 0;
        return 1;
    }

    // Multimedia timer callbacks fire directly from the timer thread
    // (with FS base save/restore for TEB access), so no dispatch here.

    // No messages — flush any pending screen updates
    const rend = @import("../../gui/renderer.zig");
    rend.flushScreenIfDirty();

    // Disable AV suppression once the message loop is idle (init complete)
    const k32_err = @import("../kernel32/error.zig");
    if (k32_err.clearAccessViolationSuppression()) {
        // Trigger a repaint now that initialization is complete
        user32.setNeedsPaint(true);
    }

    return 0; // No messages
}

/// Posts a message to the queue targeting a specific hwnd.
pub fn postMessageTo(hwnd: usize, msg_id: u32, wParam: usize, lParam: isize) void {
    user32.pending_command_mutex.lock();
    defer user32.pending_command_mutex.unlock();
    _ = user32.enqueuePendingMessage(.{
        .hwnd = @intCast(hwnd),
        .message = msg_id,
        .wParam = @intCast(wParam),
        .lParam = @truncate(@as(u64, @bitCast(@as(i64, @intCast(lParam))))),
        .time = user32.msgTime(),
        .pt_x = 0,
        .pt_y = 0,
    });
}

/// TranslateMessage: converts WM_KEYDOWN/WM_SYSKEYDOWN into WM_CHAR/
/// WM_SYSCHAR using the current keyboard state (US layout).
pub fn TranslateMessage(lpMsg: ?*user32.MSG) callconv(w32cc.WINAPI) i32 {
    const msg = lpMsg orelse return 0;
    if (msg.message == w32.WM_KEYDOWN or msg.message == w32.WM_SYSKEYDOWN) {
        if (charFromVk(@intCast(msg.wParam & 0xFF))) |ch| {
            const char_msg = if (msg.message == w32.WM_SYSKEYDOWN) w32.WM_SYSCHAR else w32.WM_CHAR;
            postMessageTo(@as(usize, msg.hwnd), char_msg, ch, @as(isize, @intCast(@as(i32, @bitCast(msg.lParam)))));
            return 1;
        }
    }
    return 0;
}

/// Map a virtual key code to the character it produces (US layout), honoring
/// the Shift state tracked in renderer.keyboard_state.
fn charFromVk(vk: u8) ?usize {
    const renderer = @import("../../gui/renderer.zig");
    // The FLTK thread updates the shift byte from its own event callback, so
    // the read takes the lock the table's contract names.
    renderer.input_mutex.lock();
    const shift = (renderer.keyboard_state[0x10] & 0x80) != 0; // VK_SHIFT
    renderer.input_mutex.unlock();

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
            const renderer = @import("../../gui/renderer.zig");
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
                var cls_buf: [max_control_class_len]u8 = undefined;
                if (copyControlClass(hwnd, &cls_buf)) |cls| {
                    if (std.ascii.eqlIgnoreCase(cls, "Button")) {
                        if (user32.snapshotWindowInfo(hwnd)) |info| {
                            const parent = info.parent;
                            const ctrl_id: u32 = @intCast(info.id);
                            const parent_proc = user32.getWndProc(parent) orelse
                                (if (user32.getGlobalWndproc()) |p| @intFromPtr(p) else 0);
                            if (trace.enable_tracing) trace.print("USER32: Button hwnd={x} activated via key {x} -> WM_COMMAND({d}) to parent {x}\n", .{ hwnd, vk, ctrl_id, parent });
                            if (parent_proc != 0) {
                                var err_flag: u32 = 0;
                                _ = user32.callWndProcSafe(parent_proc, parent, w32.WM_COMMAND, ctrl_id, @as(isize, @bitCast(hwnd)), &err_flag);
                            }
                            return 1;
                        }
                    }
                }
            }
        }

        // Look up per-hwnd WndProc first (for dialogs), then fall back to global
        const wndproc_addr: usize = if (user32.getWndProc(msg.hwnd)) |proc_addr|
            proc_addr
        else if (user32.getGlobalWndproc()) |proc|
            @intFromPtr(proc)
        else
            0;

        if (wndproc_addr != 0) {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(wndproc_addr, @as(usize, msg.hwnd), msg.message, msg.wParam, @as(isize, @intCast(@as(i32, @bitCast(msg.lParam)))), &err_flag);
        }
    }
    return 0;
}

/// How long GetMessageA waits between empty queue polls. Charged to the
/// virtual clock under simulation, so the loop's cost is simulated time.
const idle_poll_ns: u64 = std.time.ns_per_ms;
/// Idle time after which an empty GetMessageA returns a synthetic WM_PAINT.
const paint_interval_ns: u64 = 16 * idle_poll_ns;

pub fn GetMessageA(lpMsg: *user32.MSG, hWnd: usize, wMsgFilterMin: u32, wMsgFilterMax: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: GetMessageA called\n", .{});
    var waited_ns: u64 = 0;
    while (true) {
        const result = PeekMessageA(lpMsg, hWnd, wMsgFilterMin, wMsgFilterMax, w32.PM_REMOVE);
        if (result != 0) {
            // GetMessage returns 0 when it retrieves WM_QUIT — this is how the
            // app's `while (GetMessage(...) > 0)` loop terminates. Without it,
            // WM_QUIT was dispatched like any other message and the loop spun
            // forever on synthesized WM_PAINT messages.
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
            {
                const msg = lpMsg;
                msg.hwnd = @intCast(user32.getGlobalHwnd());
                msg.message = w32.WM_PAINT;
                msg.wParam = 0;
                msg.lParam = 0;
                msg.time = user32.msgTime();
                msg.pt_x = 0;
                msg.pt_y = 0;
            }
            return 1;
        }

        // Flush any pending screen updates while idle
        const rend = @import("../../gui/renderer.zig");
        rend.flushScreenIfDirty();
        runtime.pauseOrAdvance(idle_poll_ns);
        waited_ns += idle_poll_ns;
    }
}

pub fn PostMessageA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: PostMessageA(hwnd={x}, Msg={x})\n", .{ hWnd, Msg });

    // Queue the message in the pending messages ring buffer
    user32.pending_command_mutex.lock();
    defer user32.pending_command_mutex.unlock();
    _ = user32.enqueuePendingMessage(.{
        .hwnd = @intCast(if (hWnd == 0) user32.getGlobalHwnd() else hWnd),
        .message = Msg,
        .wParam = @intCast(wParam),
        .lParam = @truncate(@as(u64, @bitCast(@as(i64, @intCast(lParam))))),
        .time = user32.msgTime(),
        .pt_x = 0,
        .pt_y = 0,
    });
    return 1;
}

pub fn PostQuitMessage(nExitCode: i32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("USER32: PostQuitMessage({d})\n", .{nExitCode});
    // Queue WM_QUIT in the message queue to allow cleanup
    user32.pending_command_mutex.lock();
    defer user32.pending_command_mutex.unlock();
    _ = user32.enqueuePendingMessage(.{
        .hwnd = @intCast(user32.getGlobalHwnd()),
        .message = w32.WM_QUIT,
        .wParam = @intCast(@as(u32, @bitCast(nExitCode))),
        .lParam = 0,
        .time = user32.msgTime(),
        .pt_x = 0,
        .pt_y = 0,
    });
}

pub fn SendMessageA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    if (trace.enable_tracing) trace.print("USER32: SendMessageA(hwnd={x}, Msg={x}, wParam={x})\n", .{ hWnd, Msg, wParam });

    const renderer = @import("../../gui/renderer.zig");

    // WM_SETTEXT = 0x000C — update the text of a control
    if (Msg == 0x000C and lParam != 0) {
        // EDIT/RichEdit controls take the text into their buffer.
        if (hWnd == user32.getEditHwnd() or hWnd == user32.getRichEditHwnd()) {
            if (handleEditMsg(Msg, wParam, lParam)) |r| return r;
        }
        // WM_SETTEXT hands over CP1252 ANSI bytes; the stores and the renderer
        // take UTF-8.
        var text_buf: [1024]u8 = undefined;
        const text = ansi.toUtf8(trace.c_span(@as(usize, @bitCast(lParam))), &text_buf);
        // Try to extract control ID from the synthetic child hwnd
        // GetDlgItem returns (hDlg << 8) ^ nIDDlgItem, so reverse it
        const DIALOG_HWND: usize = 0x00000456;
        const dialog_base = DIALOG_HWND << 8;
        if (hWnd >= dialog_base and hWnd < dialog_base + 0x10000) {
            const ctrl_id: i32 = @intCast(hWnd ^ dialog_base);
            renderer.updateControlText(ctrl_id, text);
        } else if (hWnd == user32.getGlobalHwnd() or hWnd == DIALOG_HWND) {
            // Main window title update
            renderer.setTitle(text);
        } else {
            // Other child controls: store per-hwnd so WM_GETTEXT /
            // GetWindowText read it back.
            user32.setHwndText(hWnd, text);
        }
        return 1;
    }

    // WM_GETTEXT = 0x000D for non-edit controls: uniform control text
    // read-back (dialog children, ListBox/ComboBox selection, per-hwnd text).
    if (Msg == 0x000D and lParam != 0 and wParam > 0) {
        if (hWnd != user32.getEditHwnd() and hWnd != user32.getRichEditHwnd()) {
            var text_buf: [512]u8 = undefined;
            const text = getControlTextInto(hWnd, &text_buf);
            if (text.len > 0) {
                return user32.copyAnsiToGuest(text, @as(usize, @bitCast(lParam)), @intCast(wParam));
            }
            return 0;
        }
    }

    // EDIT / RichEdit control class behavior (built-in, like the real edit
    // wndproc). RichEdit is an EDIT superset — same text machinery, plus the
    // RichEdit 2.0 EM_* messages (WM_USER + n, per the MSVC6 richedit.h).
    if (hWnd == user32.getEditHwnd() or hWnd == user32.getRichEditHwnd()) {
        if (handleEditMsg(Msg, wParam, lParam)) |r| return r;
    }

    // BUTTON class: checkbox/radio state (BM_*) and simulated clicks.
    var btn_cls_buf: [max_control_class_len]u8 = undefined;
    if (copyControlClass(hWnd, &btn_cls_buf)) |cls| {
        if (std.ascii.eqlIgnoreCase(cls, "Button")) {
            const bs = buttonStateOf(hWnd) orelse (buttonStateAlloc(hWnd) orelse return 0);
            switch (Msg) {
                0x00F0 => return @intCast(bs.checked), // BM_GETCHECK
                0x00F1 => { // BM_SETCHECK
                    const want: u32 = if (wParam != 0) 1 else 0;
                    control_state_mutex.lock();
                    for (&button_states) |*live| {
                        if (live.hwnd != hWnd) continue;
                        live.checked = want;
                        live.state = (live.state & ~@as(u32, 3)) | (live.checked & 3);
                        break;
                    }
                    control_state_mutex.unlock();
                    const id = controlIdOf(hWnd);
                    renderer.updateControlChecked(id, want != 0);
                    return 1;
                },
                0x00F2 => return @intCast(bs.state), // BM_GETSTATE
                0x00F3 => { // BM_SETSTATE (BST_PUSHED = 4)
                    control_state_mutex.lock();
                    for (&button_states) |*live| {
                        if (live.hwnd != hWnd) continue;
                        live.state = (live.state & ~@as(u32, 4)) | (if (wParam != 0) @as(u32, 4) else 0);
                        break;
                    }
                    control_state_mutex.unlock();
                    return 1;
                },
                0x00F5 => { // BM_CLICK: toggle auto checkboxes/radios, notify parent
                    const after = applyAutoButtonClickLocked(hWnd);
                    const bs_type = if (user32.snapshotWindowInfo(hWnd)) |info|
                        @as(u32, @bitCast(info.style)) & 0xF
                    else
                        0;
                    if (after) |a| {
                        if (bs_type == 9) uncheckRadioGroup(hWnd);
                        if (bs_type == 3 or bs_type == 9)
                            renderer.updateControlChecked(controlIdOf(hWnd), a.checked != 0);
                    }
                    notifyButtonParent(hWnd, controlIdOf(hWnd));
                    return 1;
                },
                else => {},
            }
        }
    }

    // Try per-hwnd WndProc first (for dialogs, child controls)
    if (user32.getWndProc(hWnd)) |proc_addr| {
        var err_flag: u32 = 0;
        return user32.callWndProcSafe(proc_addr, hWnd, Msg, wParam, lParam, &err_flag);
    }

    // Fall back to global WndProc only for the main window / dialog hwnd
    if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
        if (user32.getGlobalWndproc()) |wndproc| {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(@intFromPtr(wndproc), hWnd, Msg, wParam, lParam, &err_flag);
        }
    }

    // ListBox messages (LB_*)
    if (handleListBoxMsg(hWnd, Msg, wParam, lParam)) |lb_result| {
        return lb_result;
    }

    // Common control messages — return sensible defaults
    return handleCommonControlMsg(hWnd, Msg, wParam, lParam);
}

/// Shared EDIT / RichEdit wndproc. RichEdit is an EDIT superset: the classic
/// EM_* (0x00B0+) work identically, plus the RichEdit 2.0 messages at
/// WM_USER + n (per the MSVC6 richedit.h). The text itself lives in the
/// renderer's shared edit buffer, synced to the frontend textarea.
fn handleEditMsg(Msg: u32, wParam: usize, lParam: isize) ?isize {
    const renderer = @import("../../gui/renderer.zig");
    // EM_* selection/length indexes are in code points (the CP1252 byte
    // count of a guest string, and the code-point count of the UTF-8 edit
    // buffer, agree one-to-one); byte offsets are used only inside the
    // buffer itself. See text_utils.byteOffsetOfCodepoint.
    const text_len: i32 = blk: {
        const owned = renderer.copyEditText(runtime.gpa());
        defer if (owned.len > 0) runtime.gpa().free(owned);
        break :blk @intCast(text_utils.utf8CodepointCount(owned));
    };
    const WM_USER: u32 = 0x0400;

    switch (Msg) {
        0x0102 => { // WM_CHAR: insert character at the caret
            renderer.editInsertChar(ansi.byteToCodepoint(@intCast(wParam & 0xFF)));
            const new_len: i32 = blk: {
                const owned = renderer.copyEditText(runtime.gpa());
                defer if (owned.len > 0) runtime.gpa().free(owned);
                break :blk @intCast(text_utils.utf8CodepointCount(owned));
            };
            user32.setEditSelStart(new_len);
            user32.setEditSelEnd(new_len);
            return 1;
        },
        0x000C => { // WM_SETTEXT
            var buf: [1024]u8 = undefined;
            const str = if (lParam != 0) ansi.toUtf8(trace.c_span(@as(usize, @bitCast(lParam))), &buf) else "";
            renderer.setEditTextFromSlice(str);
            renderer.setEditText(str);
            return 1;
        },
        0x000D => { // WM_GETTEXT
            const text = renderer.copyEditText(runtime.gpa());
            defer if (text.len > 0) runtime.gpa().free(text);
            return user32.copyAnsiToGuest(text, @as(usize, @bitCast(lParam)), @intCast(wParam));
        },
        0x000E => {
            const text = renderer.copyEditText(runtime.gpa());
            defer if (text.len > 0) runtime.gpa().free(text);
            return user32.ansiLen(text);
        },
        0x00B0 => { // EM_GETSEL: write (start, end) — wParam=start*, lParam=end*
            if (wParam != 0) {
                @as(*align(1) u32, @ptrFromInt(trace.addr(wParam))).* =
                    @bitCast(@as(u32, @intCast(user32.getEditSelStart())));
            }
            if (lParam != 0) {
                @as(*align(1) u32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* =
                    @bitCast(@as(u32, @intCast(user32.getEditSelEnd())));
            }
            return 0;
        },
        0x00B1 => { // EM_SETSEL: wParam=start, lParam=end (-1 = end of text)
            editSetSel(editClampSel(@as(i32, @bitCast(@as(u32, @intCast(wParam)))), text_len), editClampSel(@as(i32, @bitCast(@as(u32, @intCast(lParam)))), text_len));
            return 1;
        },
        0x00C2 => { // EM_REPLACESEL: replace [sel_start, sel_end) (code points) with lParam string
            // The guest string is CP1252; the edit buffer is UTF-8, so the
            // replacement is converted (WM_SETTEXT does the same), and the
            // selection indexes are code points converted to byte offsets
            // here, never sliced as bytes.
            var conv_buf: [16384]u8 = undefined;
            const raw_str = if (lParam != 0) trace.c_span(@as(usize, @bitCast(lParam))) else "";
            const str = ansi.toUtf8(raw_str, &conv_buf);
            const s_cp = @max(user32.getEditSelStart(), 0);
            const e_cp = @min(@max(user32.getEditSelEnd(), s_cp), text_len);
            const text = renderer.copyEditText(runtime.gpa());
            defer if (text.len > 0) runtime.gpa().free(text);
            const head_len = text_utils.byteOffsetOfCodepoint(text, @intCast(s_cp));
            const tail_start = text_utils.byteOffsetOfCodepoint(text, @intCast(e_cp));
            var buf: [16384]u8 = undefined;
            const total = head_len + str.len + (text.len - tail_start);
            if (total < buf.len) {
                @memcpy(buf[0..head_len], text[0..head_len]);
                @memcpy(buf[head_len .. head_len + str.len], str);
                @memcpy(buf[head_len + str.len .. total], text[tail_start..]);
                renderer.setEditTextFromSlice(buf[0..total]);
            }
            renderer.replaceEditSelection(str);
            const new_sel: i32 = @intCast(s_cp + @as(i32, @intCast(text_utils.utf8CodepointCount(str))));
            user32.setEditSelStart(new_sel);
            user32.setEditSelEnd(new_sel);
            return 1;
        },
        0x00C5 => return 1, // EM_LIMITTEXT: accepted (limit not enforced)
        0x00C6 => return 0, // EM_CANUNDO
        0x00CF => return 1, // EM_SETREADONLY: accepted
        0x00D5 => return 0x7FFFFFFE, // EM_GETLIMITTEXT
        0x0301 => { // WM_COPY: selection → clipboard (CF_TEXT)
            const s = @max(user32.getEditSelStart(), 0);
            const e = @min(@max(user32.getEditSelEnd(), s), text_len);
            if (e > s) {
                const text = renderer.copyEditText(runtime.gpa());
                defer if (text.len > 0) runtime.gpa().free(text);
                const bs = text_utils.byteOffsetOfCodepoint(text, @intCast(s));
                const be = text_utils.byteOffsetOfCodepoint(text, @intCast(e));
                renderer.setClipboard(text[bs..be]);
            }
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
        WM_USER + 62 => { // EM_GETSELTEXT: copy selected text to lParam
            const s = @max(user32.getEditSelStart(), 0);
            const e = @min(@max(user32.getEditSelEnd(), s), text_len);
            if (lParam != 0 and e > s) {
                const text = renderer.copyEditText(runtime.gpa());
                defer if (text.len > 0) runtime.gpa().free(text);
                const dst: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const bs = text_utils.byteOffsetOfCodepoint(text, @intCast(s));
                const sel = text[bs..text_utils.byteOffsetOfCodepoint(text, @intCast(e))];
                // The guest buffer holds CP1252 (one byte per code point);
                // unmappable code points take '?' in ansi.fromUtf8, as in
                // copyAnsiToGuest, so the byte count equals the code-point
                // count EM_GETSELTEXT reports.
                var cp_buf: [16384]u8 = undefined;
                const ansi_sel = ansi.fromUtf8(sel, &cp_buf);
                const cn = ansi_sel.len;
                @memcpy(dst[0..cn], ansi_sel);
                dst[cn] = 0;
                return @intCast(cn);
            }
            return 0;
        },
        WM_USER + 67 => return 1, // EM_SETBKGNDCOLOR: accepted
        WM_USER + 68 => return 1, // EM_SETCHARFORMAT: accepted
        WM_USER + 75 => { // EM_GETTEXTRANGE: lParam = TEXTRANGEA* {CHARRANGE chrg; LPSTR lpstrText}
            if (lParam != 0) {
                const tr: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                const cp_min = @as(*align(1) const i32, @ptrCast(tr + 0)).*;
                const cp_max = @as(*align(1) const i32, @ptrCast(tr + 4)).*;
                const dst_ptr = @as(*align(1) const u32, @ptrCast(tr + 8)).*;
                const s = @max(cp_min, 0);
                const e = @min(@max(cp_max, s), text_len);
                if (dst_ptr != 0 and e > s) {
                    const text = renderer.copyEditText(runtime.gpa());
                    defer if (text.len > 0) runtime.gpa().free(text);
                    const dst: [*]u8 = @ptrFromInt(trace.addr(dst_ptr));
                    const bs = text_utils.byteOffsetOfCodepoint(text, @intCast(s));
                    const range = text[bs..text_utils.byteOffsetOfCodepoint(text, @intCast(e))];
                    var cp_buf: [16384]u8 = undefined;
                    const ansi_range = ansi.fromUtf8(range, &cp_buf);
                    const n = ansi_range.len;
                    @memcpy(dst[0..n], ansi_range);
                    dst[n] = 0;
                    return @intCast(n);
                }
                return 0;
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
                const text = renderer.copyEditText(runtime.gpa());
                defer if (text.len > 0) runtime.gpa().free(text);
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
                if ((flags & 8) != 0) {
                    const text = renderer.copyEditText(runtime.gpa());
                    defer if (text.len > 0) runtime.gpa().free(text);
                    return @intCast(text_utils.utf8CodepointCount(text));
                }
                if ((flags & 16) != 0) return @intCast(renderer.editTextLen());
            }
            {
                const text = renderer.copyEditText(runtime.gpa());
                defer if (text.len > 0) runtime.gpa().free(text);
                return @intCast(text_utils.utf8CodepointCount(text) + 1);
            }
        },
        else => return null,
    }
}

/// Clamp an EM_SETSEL position: -1 (or huge) means end of text.
fn editClampSel(pos: i32, text_len: i32) i32 {
    if (pos < 0) return text_len;
    return @min(pos, text_len);
}

/// Apply a guest-side selection change: update state + sync to the frontend.
fn editSetSel(start: i32, end: i32) void {
    const renderer = @import("../../gui/renderer.zig");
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

/// Length of a recorded control class name, terminator included.
const control_class_name_max: usize = 32;
const ControlClass = struct { hwnd: usize, class: [control_class_name_max]u8, len: u8 };
/// Width of a recorded class name, terminator included.
const max_control_class_len = @sizeOf(@FieldType(ControlClass, "class"));
var control_classes: [64]ControlClass = undefined;
var control_class_count: usize = 0;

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
    var entry = ControlClass{ .hwnd = hwnd, .class = undefined, .len = 0 };
    entry.len = @intCast(text_utils.copyCString(&entry.class, class));
    // Lock order everywhere: control_state_mutex, then the per-table lock.
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    control_class_mutex.lock();
    defer control_class_mutex.unlock();
    // Upsert in place: recording the same hwnd twice (window creation
    // re-run, or class refresh) must converge on one entry, not stack
    // duplicates that exhaust the 64 slots and resurrect after destroy
    // (release removes only the first match).
    for (control_classes[0..control_class_count]) |*e| {
        if (e.hwnd == hwnd) {
            e.* = entry;
            return;
        }
    }
    if (control_class_count >= control_classes.len) return;
    control_classes[control_class_count] = entry;
    control_class_count += 1;
}

/// Copies the class name out under `control_class_mutex` into `buf`:
/// no live slice escapes the lock (entries swap-remove on destroy).
pub fn copyControlClass(hwnd: usize, buf: []u8) ?[]const u8 {
    control_class_mutex.lock();
    defer control_class_mutex.unlock();
    var i: usize = control_class_count;
    while (i > 0) {
        i -= 1;
        const e = &control_classes[i];
        if (e.hwnd == hwnd) {
            const n = @min(@as(usize, e.len), buf.len);
            @memcpy(buf[0..n], e.class[0..n]);
            return buf[0..n];
        }
    }
    return null;
}

// --- Button state (checkboxes / radio buttons) ---

/// Value copy of a button entry. The pointer form escapes
/// `control_state_mutex` (callers mutated `checked`/`state` unlocked
/// while a concurrent `releaseControlState` zeroed the slot), so every
/// access now goes through locked helpers that copy out / write back
/// under the mutex, mirroring `snapshotWindowInfo`'s copy-out rule.
const ButtonState = struct { hwnd: usize, checked: u32, state: u32 };
var button_states: [64]ButtonState = @as([64]ButtonState, @splat(.{ .hwnd = 0, .checked = 0, .state = 0 }));

fn buttonStateOfLocked(hwnd: usize) ?ButtonState {
    for (&button_states) |*bs| {
        if (bs.hwnd == hwnd) return bs.*;
    }
    return null;
}

fn buttonStateOf(hwnd: usize) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return buttonStateOfLocked(hwnd);
}

/// Allocating lookup returning a value copy. Caller must still write back
/// via `mutateButtonState` (or a locked setter) rather than mutating a copy.
fn buttonStateAllocLocked(hwnd: usize) ?ButtonState {
    if (buttonStateOfLocked(hwnd)) |bs| return bs;
    for (&button_states) |*bs| {
        if (bs.hwnd == 0) {
            bs.hwnd = hwnd;
            bs.checked = 0;
            bs.state = 0;
            return bs.*;
        }
    }
    return null;
}

fn buttonStateAlloc(hwnd: usize) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return buttonStateAllocLocked(hwnd);
}

/// Locked read-modify-write on one button entry. `f` runs under
/// `control_state_mutex` and must not block, call out to guest code, or
/// take another table lock that could invert order with
/// `releaseControlState` (which takes control_state -> per-table locks).
/// Returns the post-write copy, or null when the slot freed concurrently
/// or the table is full (alloc=false).
fn mutateButtonState(hwnd: usize, alloc: bool, comptime f: anytype) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    const bs = (if (alloc) buttonStateAllocLocked(hwnd) else buttonStateOfLocked(hwnd)) orelse return null;
    _ = bs;
    // Re-find the live slot: alloc may have just claimed it.
    for (&button_states) |*live| {
        if (live.hwnd != hwnd) continue;
        f(live);
        return live.*;
    }
    return null;
}

/// Control id of a child window (window_info.id, stored at creation).
fn controlIdOf(hwnd: usize) i32 {
    if (user32.snapshotWindowInfo(hwnd)) |info| return info.id;
    return @intCast(hwnd);
}

/// Locked auto-button click: toggle/set under `control_state_mutex`, then
/// (for radios) sweep the group after releasing it — `uncheckRadioGroup`
/// takes window_info + control_state locks and notifies the renderer, so
/// it must never run under the button lock. Returns post-click copy.
fn applyAutoButtonClickLocked(hwnd: usize) ?ButtonState {
    const bs_type = if (user32.snapshotWindowInfo(hwnd)) |info|
        @as(u32, @bitCast(info.style)) & 0xF
    else
        0;
    if (bs_type != 3 and bs_type != 9) return buttonStateAlloc(hwnd);
    // Inline RMW here so the radio sweep can run after unlock without
    // holding control_state_mutex across it.
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    const cur = buttonStateAllocLocked(hwnd) orelse return null;
    var next = cur;
    if (bs_type == 3) {
        next.checked ^= 1;
    } else {
        next.checked = 1;
    }
    next.state = (next.state & ~@as(u32, 3)) | (next.checked & 3);
    for (&button_states) |*live| {
        if (live.hwnd == hwnd) {
            live.* = next;
            break;
        }
    }
    return next;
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

    // Group range: [start, end] of creation-order indices bounded by WS_GROUP.
    // The control carrying WS_GROUP starts its own group.
    var start: usize = 0;
    var i: usize = self_i;
    while (true) {
        if ((styles[i] & DLG_WS_GROUP) != 0) {
            start = i;
            break;
        }
        if (i == 0) break;
        i -= 1;
    }
    var end: usize = n - 1;
    i = self_i;
    while (i + 1 < n) {
        i += 1;
        if ((styles[i] & DLG_WS_GROUP) != 0) {
            end = i - 1;
            break;
        }
    }

    const renderer = @import("../../gui/renderer.zig");
    for (start..end + 1) |idx| {
        if (idx == self_i) continue;
        // Locked RMW per sibling (value copy in/out): allocating here
        // preserves the prior alloc-on-demand behavior, and the renderer
        // notify runs after the lock drops.
        const after = mutateButtonState(radios[idx], true, struct {
            fn f(bs: *ButtonState) void {
                if (bs.checked != 0) {
                    bs.checked = 0;
                    bs.state = (bs.state & ~@as(u32, 3));
                }
            }
        }.f) orelse continue;
        _ = after;
        renderer.updateControlChecked(controlIdOf(radios[idx]), false);
    }
}

/// Sends WM_COMMAND(BN_CLICKED) to a button's parent (per-hwnd WndProc, else
/// the global WndProc) — used by BM_CLICK and the renderer click path.
fn notifyButtonParent(hwnd: usize, ctrl_id: i32) void {
    const parent = if (user32.snapshotWindowInfo(hwnd)) |info| info.parent else 0;
    const parent_proc = user32.getWndProc(parent) orelse
        (if (user32.getGlobalWndproc()) |p| @intFromPtr(p) else 0);
    if (parent_proc != 0) {
        var err_flag: u32 = 0;
        _ = user32.callWndProcSafe(parent_proc, parent, w32.WM_COMMAND, @as(usize, @intCast(ctrl_id)), @as(isize, @bitCast(hwnd)), &err_flag);
    }
}

/// Toggle the checked state of an auto checkbox/radio with the given control
/// id and notify the renderer. Called from the renderer click path before the
/// WM_COMMAND is delivered, so the app sees the updated BM_GETCHECK state.
pub fn toggleAutoButton(ctrl_id: u32) void {
    const all_infos = user32.snapshotAllWindowInfo();
    for (all_infos.entries[0..all_infos.count]) |*entry| {
        if (entry.id != @as(i32, @intCast(ctrl_id))) continue;
        const hwnd = entry.hwnd;
        var cls_buf: [max_control_class_len]u8 = undefined;
        const cls = copyControlClass(hwnd, &cls_buf) orelse continue;
        if (!std.ascii.eqlIgnoreCase(cls, "Button")) continue;
        const before = buttonStateOf(hwnd) orelse (buttonStateAlloc(hwnd) orelse return);
        _ = before;
        const bs = applyAutoButtonClickLocked(hwnd) orelse return;
        const bs_type = if (user32.snapshotWindowInfo(hwnd)) |info|
            @as(u32, @bitCast(info.style)) & 0xF
        else
            0;
        if (bs_type == 9) uncheckRadioGroup(hwnd);
        const renderer = @import("../../gui/renderer.zig");
        renderer.updateControlChecked(@intCast(ctrl_id), bs.checked != 0);
        return;
    }
}

/// Checked state of the button with control id `ctrl_id`, or null when no
/// such button was created. Dialog half of BM_GETCHECK: CheckDlgButton
/// writes here, IsDlgButtonChecked reads back, so the pair round-trips
/// like the BM_SETCHECK/BM_GETCHECK message pair.
pub fn getButtonCheckedById(ctrl_id: i32) ?u32 {
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*entry| {
        if (entry.id != ctrl_id) continue;
        const bs = buttonStateOf(entry.hwnd) orelse return 0;
        return bs.checked;
    }
    return null;
}

/// Set the checked state of the button with control id `ctrl_id` (BST
/// values: 0 unchecked, 1 checked, 2 indeterminate). Returns false when
/// no such button was created, so callers report failure, not success.
pub fn setButtonCheckedById(ctrl_id: i32, checked: u32) bool {
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*entry| {
        if (entry.id != ctrl_id) continue;
        const hwnd = entry.hwnd;
        const style = @as(u32, @bitCast(entry.style)) & 0xF;
        const want = checked & 3;
        control_state_mutex.lock();
        const cur = buttonStateAllocLocked(hwnd);
        if (cur == null) {
            control_state_mutex.unlock();
            return false;
        }
        for (&button_states) |*live| {
            if (live.hwnd != hwnd) continue;
            live.checked = want;
            live.state = (live.state & ~@as(u32, 3)) | (live.checked & 3);
            break;
        }
        control_state_mutex.unlock();
        if (want != 0 and style == 9) uncheckRadioGroup(hwnd);
        return true;
    }
    return false;
}

// ListBox state per hwnd (items + cursor) so LB_* messages round-trip.
const MAX_LB_ITEMS = 128;
const MAX_LB_ITEM_LEN = 64;
const ListBoxState = struct {
    hwnd: usize,
    items: [MAX_LB_ITEMS][MAX_LB_ITEM_LEN]u8 = undefined,
    item_lens: [MAX_LB_ITEMS]u8 = undefined,
    count: u16 = 0,
    /// ListView column tallies by index, kept apart from item `count`.
    col_counts: [MAX_LB_ITEMS]u16 = @splat(0),
    cursor: i32 = -1,
    used: bool = false,
};
var listbox_states: [16]ListBoxState = undefined;
var listbox_state_count: usize = 0;

/// Serializes `listbox_states`: web/FLTK click handlers mutate it while
/// guest threads read/write items, and an unlocked insert/swap-remove
/// tears or double-claims a slot. No guest callback runs under it.
var listbox_mutex: runtime.Mutex = .{};

/// Null when the table is full: a listbox with no entry has no items and no
/// cursor. Handing back another listbox's entry would report its items as this
/// one's.
fn listBoxStateOfLocked(hwnd: usize) ?*ListBoxState {
    for (listbox_states[0..listbox_state_count]) |*st| {
        if (st.hwnd == hwnd) return st;
    }
    if (listbox_state_count >= listbox_states.len) return null;
    const st = &listbox_states[listbox_state_count];
    st.* = .{ .hwnd = hwnd, .used = true };
    listbox_state_count += 1;
    return st;
}

fn listBoxStateOf(hwnd: usize) ?*ListBoxState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    return listBoxStateOfLocked(hwnd);
}

/// Find an existing listbox state without allocating (for read-only queries).
fn listBoxStateFindLocked(hwnd: usize) ?*ListBoxState {
    for (listbox_states[0..listbox_state_count]) |*st| {
        if (st.hwnd == hwnd) return st;
    }
    return null;
}

fn listBoxStateFind(hwnd: usize) ?*ListBoxState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    return listBoxStateFindLocked(hwnd);
}

/// Copies the selected item text out under `listbox_mutex` into `buf`:
/// the live item slice cannot escape the lock (items are rewritten in
/// place and the entry swap-removes on destroy).
pub fn copyListBoxSelectedText(hwnd: usize, buf: []u8) []const u8 {
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    const st = blk: {
        for (listbox_states[0..listbox_state_count]) |*s| {
            if (s.hwnd == hwnd) break :blk s;
        }
        break :blk null;
    } orelse return "";
    if (st.cursor < 0 or st.cursor >= @as(i32, @intCast(st.count))) return "";
    const idx: usize = @intCast(st.cursor);
    const item = st.items[idx][0..st.item_lens[idx]];
    // The store holds UTF-8; a byte cut could split a sequence.
    const n = text_utils.truncateUtf8(item, @min(item.len, buf.len)).len;
    @memcpy(buf[0..n], item[0..n]);
    return buf[0..n];
}

/// Copy-out variant of `getControlText`: every branch fills `buf`, so the
/// caller never borrows a live store slice past its lock.
pub fn getControlTextInto(hWnd: usize, buf: []u8) []const u8 {
    const DIALOG_HWND: usize = 0x00000456;
    const dialog_base = DIALOG_HWND << 8;
    if (hWnd >= dialog_base and hWnd < dialog_base + 0x10000) {
        const ctrl_id: i32 = @intCast(hWnd ^ dialog_base);
        const dialog = @import("dialog.zig");
        return dialog.copyCtrlText(ctrl_id, buf);
    }
    var cls_buf: [64]u8 = undefined;
    if (copyControlClass(hWnd, &cls_buf)) |cls| {
        if (std.ascii.eqlIgnoreCase(cls, "ListBox") or std.ascii.eqlIgnoreCase(cls, "ComboBox")) {
            return copyListBoxSelectedText(hWnd, buf);
        }
    }
    return user32.copyHwndText(hWnd, buf);
}

/// Push the current items of a listbox to the renderer (web/FLTK display).
fn notifyListboxItems(st: *const ListBoxState) void {
    const renderer = @import("../../gui/renderer.zig");
    const id = controlIdOf(st.hwnd);
    var joined: [MAX_LB_ITEMS * MAX_LB_ITEM_LEN]u8 = undefined;
    var pos: usize = 0;
    for (0..st.count) |i| {
        if (i > 0 and pos < joined.len) {
            joined[pos] = '\n';
            pos += 1;
        }
        const n = @min(@as(usize, st.item_lens[i]), joined.len - pos);
        @memcpy(joined[pos .. pos + n], st.items[i][0..n]);
        pos += n;
    }
    renderer.setControlItems(id, joined[0..pos]);
}

/// LB_ADDSTRING/INSERTSTRING core: adds `text` at `idx` (-1 = append).
/// Indexed inserts (LB_INSERTSTRING, CB_INSERTSTRING, LVM_INSERTITEMA,
/// TCM_INSERTITEMA, HDM_INSERTITEMA) are natural-key upserts: the index
/// names the slot, so
/// a guest retry or rerun of the same setup step at an existing index
/// replaces that slot's text instead of shifting a second copy in — the
/// same convergence LVM_INSERTCOLUMNA already had. Append forms
/// (LB_ADDSTRING, CB_ADDSTRING, TVM_INSERTITEMA by handle) keep
/// stacking: duplicates are legitimate there and index -1 has no slot
/// to replace. An index at or past the end appends; replacement is
/// limited to existing slots.
/// Whether `item` starts with `prefix` the way LB_FINDSTRING /
/// LB_SELECTSTRING search: case-insensitively, on the folded code-point
/// stream, so a prefix typed with a precomposed letter finds the item
/// stored decomposed (and the reverse), and "CAF" finds "cafe...". Both
/// sides are host UTF-8 (items were decoded from the guest ANSI/Wide
/// string on insert; the prefix came from the guest ANSI string too, the
/// same form listBoxAddString stores). The byte-wise startsWith this
/// replaces was case-sensitive and spelling-sensitive, so it missed both
/// cases a guest typing-ahead relies on. ASCII falls back to the byte
/// compare inside eqlIgnoreCase, so the fast path is unchanged.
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

/// Store a guest ANSI item as UTF-8 (the store's encoding, like every
/// other control-text path here): CP1252 bytes widened through
/// `ansi.toUtf8`, then the UTF-8-boundary copy into the slot. Storing the
/// raw CP1252 bytes instead left a single-byte é (0xE9) as invalid UTF-8
/// in the store: the renderer/JSON layer saw mojibake, and `LB_GETTEXT`
/// handed the lone byte back where the guest expected its own 0xE9 only
/// by accident of the same wrong encoding on both sides.
fn listBoxStoreItem(st: *ListBoxState, idx: usize, ansi_text: []const u8) void {
    var utf8_buf: [MAX_LB_ITEM_LEN * 2]u8 = undefined;
    const utf8 = ansi.toUtf8(ansi_text, &utf8_buf);
    st.item_lens[idx] = @intCast(text_utils.copyCString(&st.items[idx], utf8));
}

fn listBoxAddString(st: *ListBoxState, idx: i32, text: []const u8) i32 {
    // Append (idx < 0, or at/past the end) needs a free slot; replacing an
    // existing slot does not, so check after resolving the index.
    const insert_idx: usize = if (idx < 0 or @as(usize, @intCast(idx)) >= st.count) st.count else @intCast(idx);
    if (insert_idx < st.count) {
        // Existing slot named by the caller's index: overwrite in place,
        // no shift, no new row — a retry lands on the same bytes.
        listBoxStoreItem(st, insert_idx, text);
        notifyListboxItems(st);
        return @intCast(insert_idx);
    }
    if (st.count >= MAX_LB_ITEMS) return -1;
    // Shift existing items right.
    var i: usize = st.count;
    while (i > insert_idx) : (i -= 1) {
        st.items[i] = st.items[i - 1];
        st.item_lens[i] = st.item_lens[i - 1];
    }
    listBoxStoreItem(st, insert_idx, text);
    st.count += 1;
    notifyListboxItems(st);
    return @intCast(insert_idx);
}

/// Handle ListBox (LB_*) messages. Returns null if the message isn't LB_*.
fn handleListBoxMsg(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) ?isize {
    var class_buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &class_buf) orelse return null;
    const is_lb = std.ascii.eqlIgnoreCase(class, "ListBox");
    const is_cb = std.ascii.eqlIgnoreCase(class, "ComboBox");
    const is_tab = std.ascii.eqlIgnoreCase(class, "SysTabControl32");
    const is_lv = std.ascii.eqlIgnoreCase(class, "SysListView32") or std.ascii.eqlIgnoreCase(class, "SysListView");
    const is_tv = std.ascii.eqlIgnoreCase(class, "SysTreeView32");
    const is_hdr = std.ascii.eqlIgnoreCase(class, "SysHeader32");
    if (!is_lb and !is_cb and !is_tab and !is_lv and !is_tv and !is_hdr) return null;
    const st = listBoxStateOf(hWnd) orelse return null;

    // Normalize ComboBox (CB_*) / TabControl (TCM_*) / ListView (LVM_*) /
    // TreeView (TVM_*) / Header (HDM_*) message numbers onto the shared
    // item-list ops.
    var op: u32 = Msg;
    if (is_hdr) {
        op = switch (Msg) {
            0x1200 => 0x018B, // HDM_GETITEMCOUNT
            0x1201 => 0x01A5, // HDM_INSERTITEMA (HDITEM* in lParam)
            0x1202 => 0x0182, // HDM_DELETEITEM (returns TRUE)
            0x1203 => 0x0189, // HDM_GETITEMA (HDITEM* in lParam)
            0x1204 => return 1, // HDM_SETITEMA
            0x120F => return 0, // HDM_ORDERTOINDEX
            else => return 0,
        };
    } else if (is_tv) {
        op = switch (Msg) {
            0x1100 => 0x01A4, // TVM_INSERTITEMA (TVINSERTSTRUCT* in lParam)
            0x1101 => 0x0182, // TVM_DELETEITEM (returns TRUE)
            0x1102 => return 1, // TVM_EXPAND
            0x1104 => return 0, // TVM_GETITEMRECT
            0x1105 => 0x018B, // TVM_GETCOUNT
            0x110A => return 0, // TVM_GETNEXTITEM
            0x110B => return 1, // TVM_SELECTITEM
            0x110C => 0x0189, // TVM_GETITEMA (TVITEM* in lParam)
            else => return null,
        };
    } else if (is_lv) {
        op = switch (Msg) {
            0x1004 => 0x018B, // LVM_GETITEMCOUNT
            0x1005 => 0x0189, // LVM_GETITEMA (LVITEM* in lParam)
            0x1007 => 0x01A1, // LVM_INSERTITEMA (special: LVITEM* in lParam)
            0x1008 => 0x0182, // LVM_DELETEITEM (returns TRUE)
            0x1009 => 0x0184, // LVM_DELETEALLITEMS
            0x101B => 0x01A2, // LVM_INSERTCOLUMNA (count columns)
            0x102B => { // LVM_SETITEMSTATE: select item (wParam = index)
                const idx: usize = @intCast(wParam);
                if (idx < st.count) st.cursor = @intCast(idx);
                return 1;
            },
            0x102C => return if (st.cursor >= 0) @as(isize, 1) else 0, // LVM_GETITEMSTATE (selected)
            0x102D => 0x0189, // LVM_GETITEMTEXTA (LVITEM* in lParam)
            0x102E => 0x01A3, // LVM_SETITEMTEXTA (LVITEM* in lParam)
            0x1032 => return if (st.cursor >= 0) @as(isize, 1) else 0, // LVM_GETSELECTEDCOUNT
            else => return null,
        };
    } else if (is_tab) {
        op = switch (Msg) {
            0x130C => 0x0186, // TCM_SETCURSEL (MSVC6: FIRST+12)
            0x130B => 0x0188, // TCM_GETCURSEL
            0x1304 => 0x018B, // TCM_GETITEMCOUNT
            0x1308 => 0x0182, // TCM_DELETEITEM
            0x1309 => 0x0184, // TCM_DELETEALLITEMS
            0x1305 => 0x0189, // TCM_GETITEMA (text out via TCITEM*)
            0x1307 => 0x01A0, // TCM_INSERTITEMA (special: TCITEM* in lParam)
            0x1301, 0x1302, 0x1303, 0x1306, 0x130A, 0x130D, 0x130E, 0x130F, 0x1310, 0x1311, 0x1312, 0x1313 => return 0,
            else => return null,
        };
    } else if (is_cb) {
        op = switch (Msg) {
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
            0x0157 => return 0, // CB_GETDROPPEDSTATE
            0x0159, 0x015A => return 0, // CB_GETITEMDATA / CB_SETITEMDATA
            else => return null,
        };
    }
    switch (op) {
        0x0180 => return listBoxAddString(st, -1, trace.c_span(@as(usize, @bitCast(lParam)))), // LB_ADDSTRING
        0x0181 => return listBoxAddString(st, @intCast(@as(i32, @bitCast(@as(u32, @truncate(wParam))))), trace.c_span(@as(usize, @bitCast(lParam)))), // LB_INSERTSTRING
        0x01A5 => { // HDM_INSERTITEMA: lParam = HDITEM* (pszText at +8)
            if (lParam == 0) return 0;
            const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
            const mask = std.mem.readInt(u32, item[0..4], .little);
            const psz = @as(*align(1) const u32, @ptrCast(item + 8)).*;
            const text = if ((mask & 0x2) != 0 and psz != 0) trace.c_span(psz) else "";
            // wParam is the insertion index (a natural key like the other
            // indexed inserts): a retry/rerun at an existing index replaces
            // that column instead of stacking a duplicate, and returns that
            // index. An index at/past the end appends, as before.
            const hdr_idx: i32 = @bitCast(@as(u32, @truncate(wParam)));
            return listBoxAddString(st, hdr_idx, text);
        },
        0x01A4 => { // TVM_INSERTITEMA: lParam = TVINSERTSTRUCT* (item.pszText at +24)
            if (lParam == 0) return 0;
            const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
            const mask = std.mem.readInt(u32, item[8..12], .little);
            const psz = @as(*align(1) const u32, @ptrCast(item + 24)).*;
            const text = if ((mask & 0x1) != 0 and psz != 0) trace.c_span(psz) else "";
            return @intCast(listBoxAddString(st, -1, text));
        },
        0x01A1 => { // LVM_INSERTITEMA: lParam = LVITEM* (pszText at +20)
            if (lParam == 0) return -1;
            const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
            const mask = std.mem.readInt(u32, item[0..4], .little);
            const psz = std.mem.readInt(u32, item[20..24], .little);
            const text = if ((mask & 0x1) != 0 and psz != 0) trace.c_span(psz) else "";
            return listBoxAddString(st, @intCast(@as(i32, @bitCast(@as(u32, @truncate(wParam))))), text);
        },
        0x01A2 => { // LVM_INSERTCOLUMNA: index is the natural key, per control.
            // A retry/rerun at an existing index replaces that column (same
            // index back, no new column); an index past the end appends.
            // Was a process-global increment, so a second list view (or a
            // rerun) inherited indices it never created.
            const idx = w32val(@intCast(wParam));
            if (idx < 0) return -1;
            var cols: usize = 0;
            for (st.col_counts) |c| cols += c;
            const at = @min(@as(usize, @intCast(idx)), cols);
            if (at < cols) return @intCast(at);
            if (cols >= MAX_LB_ITEMS) return -1;
            st.col_counts[cols] = 1;
            return @intCast(cols);
        },
        0x01A3 => { // LVM_SETITEMTEXTA: replace item text (LVITEM* pszText at +20)
            const idx: usize = @intCast(wParam);
            if (idx >= st.count or lParam == 0) return 1;
            const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
            const psz = std.mem.readInt(u32, item[20..24], .little);
            if (psz != 0) {
                listBoxStoreItem(st, idx, trace.c_span(psz));
                notifyListboxItems(st);
            }
            return 1;
        },
        0x01A0 => { // TCM_INSERTITEM: lParam = TCITEM* (pszText at +12)
            if (lParam == 0) return -1;
            const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
            const mask = std.mem.readInt(u32, item[0..4], .little);
            const psz = std.mem.readInt(u32, item[12..16], .little);
            const text = if ((mask & 0x1) != 0 and psz != 0) trace.c_span(psz) else "";
            return listBoxAddString(st, @intCast(@as(i32, @bitCast(@as(u32, @truncate(wParam))))), text);
        },
        0x0182 => { // LB_DELETESTRING
            const idx: usize = @intCast(wParam);
            if (idx >= st.count) return @intCast(st.count -| 1);
            var i = idx;
            while (i + 1 < st.count) : (i += 1) {
                st.items[i] = st.items[i + 1];
                st.item_lens[i] = st.item_lens[i + 1];
            }
            st.count -= 1;
            if (st.cursor >= @as(i32, @intCast(st.count))) st.cursor = @intCast(st.count -| 1);
            notifyListboxItems(st);
            // TCM_DELETEITEM / LVM_DELETEITEM return TRUE (LB_DELETESTRING
            // returns the count).
            return if (is_tab or is_lv or is_tv or is_hdr) @as(isize, 1) else @as(isize, st.count);
        },
        0x0184 => { // LB_RESETCONTENT
            st.count = 0;
            st.cursor = -1;
            notifyListboxItems(st);
            return 1;
        },
        0x0186 => { // LB_SETCURSEL
            const prev = st.cursor;
            st.cursor = if (wParam == 0xFFFFFFFF) -1 else @intCast(@as(i32, @bitCast(@as(u32, @truncate(wParam)))));
            return prev;
        },
        0x0188 => return st.cursor, // LB_GETCURSEL
        0x0189 => { // LB_GETTEXT / TCM_GETITEM / LVM_GETITEMTEXTA / TVM_GETITEMA
            var idx: usize = @intCast(wParam);
            var dst_addr: usize = @as(usize, @bitCast(lParam));
            if (is_tab or is_lv or is_tv or is_hdr) {
                // TCITEM*: pszText at +12; LVITEM*: +20; TVITEM*: +16; HDITEM*: +8.
                // the output buffer (32-bit guest ptr). TVM_GETITEMA's index is
                // in the struct's hItem field (+4), not wParam.
                const psz_off: usize = if (is_tab) 12 else if (is_lv) 20 else if (is_tv) 16 else 8;
                const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
                if (is_tv) {
                    const hitem = @as(*align(1) const u32, @ptrCast(item + 4)).*;
                    idx = @intCast(hitem);
                }
                const psz = @as(*align(1) const u32, @ptrCast(item + psz_off)).*;
                if (psz == 0) return 0;
                dst_addr = @as(usize, psz);
            }
            if (idx >= st.count or lParam == 0) return @intCast(st.count -| 1);
            // The store is UTF-8; this A-API reply is CP1252 bytes, whose
            // length (one byte per code point) differs from the stored
            // byte length for every non-ASCII item. Copying the stored
            // bytes raw wrote UTF-8 into a buffer the guest sized for
            // CP1252 (LB_GETTEXTLEN) and read as ANSI: "café" came back
            // as a mojibake 5-byte string. Convert at this boundary,
            // like copyAnsiToGuest does for WM_GETTEXT.
            const item = st.items[idx][0..st.item_lens[idx]];
            const n = user32.copyAnsiToGuest(item, dst_addr, @intCast(MAX_LB_ITEM_LEN * 4));
            // TCM_GETITEM / LVM_GETITEMTEXT return 1 on success (LB_GETTEXT
            // returns the length).
            return if (is_tab or is_lv or is_tv or is_hdr) @as(isize, 1) else @as(isize, n);
        },
        0x018A => { // LB_GETTEXTLEN
            const idx: usize = @intCast(wParam);
            if (idx >= st.count) return @intCast(st.count -| 1);
            // CP1252 byte count, the unit LB_GETTEXT copies and the unit
            // a guest sizes its buffer by: stored UTF-8 length overcounts
            // every accented letter (é is 2 UTF-8 bytes, 1 CP1252 byte).
            return user32.ansiLen(st.items[idx][0..st.item_lens[idx]]);
        },
        0x018B => return @intCast(st.count), // LB_GETCOUNT
        0x018C => { // LB_SELECTSTRING: find item starting with lParam, select it
            // The prefix crosses the same ANSI boundary as the stored
            // items: CP1252 guest bytes widened to UTF-8 before the
            // folded compare, so an accented prefix meets its item.
            var prefix_buf: [128]u8 = undefined;
            const prefix = ansi.toUtf8(trace.c_span(@as(usize, @bitCast(lParam))), &prefix_buf);
            var start: usize = if (wParam == 0xFFFFFFFF) 0 else @intCast(wParam);
            while (start < st.count) : (start += 1) {
                if (listBoxStartsWith(st.items[start][0..st.item_lens[start]], prefix)) {
                    st.cursor = @intCast(start);
                    return @intCast(start);
                }
            }
            return st.count -| 1;
        },
        0x018F => { // LB_FINDSTRING: like SELECTSTRING but no selection
            var prefix_buf: [128]u8 = undefined;
            const prefix = ansi.toUtf8(trace.c_span(@as(usize, @bitCast(lParam))), &prefix_buf);
            var start: usize = if (wParam == 0xFFFFFFFF) 0 else @intCast(wParam);
            while (start < st.count) : (start += 1) {
                if (listBoxStartsWith(st.items[start][0..st.item_lens[start]], prefix)) {
                    return @intCast(start);
                }
            }
            return st.count -| 1;
        },
        0x0199, 0x019A => return 0, // LB_GETITEMDATA / LB_SETITEMDATA
        else => return null,
    }
}

/// System-color lookup for WM_CTLCOLOR brushes (handle N = COLOR_xxx + 1).
fn systemColor(index: usize) u32 {
    const colors = [_]u32{
        0x00C0C0C0, // 0  COLOR_SCROLLBAR
        0x00808080, // 1  COLOR_BACKGROUND
        0x00000080, // 2  COLOR_ACTIVECAPTION
        0x00808080, // 3  COLOR_INACTIVECAPTION
        0x00C0C0C0, // 4  COLOR_MENU
        0x00FFFFFF, // 5  COLOR_WINDOW
        0x00C0C0C0, // 6  COLOR_WINDOWFRAME
        0x00000000, // 7  COLOR_MENUTEXT
        0x00000000, // 8  COLOR_WINDOWTEXT
        0x00FFFFFF, // 9  COLOR_CAPTIONTEXT
        0x00C0C0C0, // 10 COLOR_ACTIVEBORDER
        0x00C0C0C0, // 11 COLOR_INACTIVEBORDER
        0x00808080, // 12 COLOR_APPWORKSPACE
        0x00000080, // 13 COLOR_HIGHLIGHT
        0x00FFFFFF, // 14 COLOR_HIGHLIGHTTEXT
        0x00C0C0C0, // 15 COLOR_BTNFACE
        0x00808080, // 16 COLOR_BTNSHADOW
        0x00808080, // 17 COLOR_GRAYTEXT
        0x00000000, // 18 COLOR_BTNTEXT
        0x00C0C0C0, // 19 COLOR_INACTIVECAPTIONTEXT
        0x00FFFFFF, // 20 COLOR_BTNHIGHLIGHT
        0x00000000, // 21 COLOR_3DDKSHADOW
    };
    if (index < colors.len) return colors[index];
    return 0x00C0C0C0;
}

/// Sends the WM_CTLCOLOR* message for a standard control to its parent,
/// maps the returned brush to an RGB color, caches it per control id, and
/// pushes it to the renderer so the web/FLTK widget uses the background.
/// Returns the color, or 0xFFFFFFFF if the parent returned 0 (default).
pub fn applyCtlColor(control_hwnd: usize, class_name: []const u8) u32 {
    const parent = if (user32.snapshotWindowInfo(control_hwnd)) |info| info.parent else 0;
    const parent_proc = user32.getWndProc(parent) orelse
        (if (user32.getGlobalWndproc()) |p| @intFromPtr(p) else 0);
    if (parent_proc == 0) return 0xFFFFFFFF;

    // Pick the WM_CTLCOLOR* message for this class.
    const msg_id: u32 = if (std.ascii.eqlIgnoreCase(class_name, "Button"))
        0x0135 // WM_CTLCOLORBTN
    else if (std.ascii.eqlIgnoreCase(class_name, "Edit"))
        0x0133 // WM_CTLCOLOREDIT
    else if (std.ascii.eqlIgnoreCase(class_name, "ListBox") or std.ascii.eqlIgnoreCase(class_name, "ComboBox"))
        0x0134 // WM_CTLCOLORLISTBOX
    else if (std.ascii.eqlIgnoreCase(class_name, "Static"))
        0x0138 // WM_CTLCOLORSTATIC
    else
        0xFFFFFFFF;
    if (msg_id == 0xFFFFFFFF) return 0xFFFFFFFF;

    var err_flag: u32 = 0;
    const brush = user32.callWndProcSafe(parent_proc, parent, msg_id, 0, @as(isize, @bitCast(control_hwnd)), &err_flag);
    // GDI handles start at 0xA0000001 (high bit set), which is NEGATIVE as a
    // 32-bit isize — reinterpret as unsigned for the system-color / handle
    // ranges.
    const brush_u: u32 = @truncate(@as(usize, @bitCast(brush)));
    const color: u32 = if (brush_u == 0)
        0xFFFFFFFF // default
    else if (brush_u >= 1 and brush_u <= 21)
        systemColor(brush_u - 1)
    else blk: {
        const gdi32 = @import("../gdi32.zig");
        if (gdi32.copyObject(@as(usize, brush_u))) |obj| {
            if (obj.obj_type == .Brush) break :blk obj.data.brush.color;
        }
        break :blk 0xFFFFFFFF;
    };

    if (color != 0xFFFFFFFF) {
        const id = controlIdOf(control_hwnd);
        const renderer = @import("../../gui/renderer.zig");
        renderer.updateControlColor(id, color);
    }
    return color;
}

/// Set the listbox cursor for a control id (used by the web/FLTK click path).
pub fn setListboxCursor(ctrl_id: u32, index: i32) void {
    const all_infos = user32.snapshotAllWindowInfo();
    for (all_infos.entries[0..all_infos.count]) |*entry| {
        if (entry.id != @as(i32, @intCast(ctrl_id))) continue;
        var cls_buf: [max_control_class_len]u8 = undefined;
        const class = copyControlClass(entry.hwnd, &cls_buf) orelse continue;
        if (!std.ascii.eqlIgnoreCase(class, "ListBox")) continue;
        const st = listBoxStateOf(entry.hwnd) orelse return;
        if (index >= 0 and @as(usize, @intCast(index)) < st.count) {
            st.cursor = index;
        }
        return;
    }
}

const ProgressState = struct { hwnd: usize, min: i32, max: i32, pos: i32 };
var progress_states: [32]ProgressState = @as([32]ProgressState, @splat(.{ .hwnd = 0, .min = 0, .max = 100, .pos = 0 }));
var progress_state_count: usize = 0;

/// Serializes the slot claim in `progressStateOf`/`releaseControlState`:
/// two threads claiming the next slot unlocked hand the same slot to two
/// progress bars. Field writes after the claim stay per-call.
var progress_mutex: runtime.Mutex = .{};

/// Null once every slot is taken. Falling back to slot 0 would make the
/// 33rd progress bar and the first one the same record: a range set on one
/// would move the other's fill.
fn progressStateOf(hwnd: usize) ?*ProgressState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    progress_mutex.lock();
    defer progress_mutex.unlock();
    return progressStateOfLocked(hwnd);
}

fn progressStateOfLocked(hwnd: usize) ?*ProgressState {
    for (progress_states[0..progress_state_count]) |*st| {
        if (st.hwnd == hwnd) return st;
    }
    if (progress_state_count >= progress_states.len) return null;
    const st = &progress_states[progress_state_count];
    st.* = .{ .hwnd = hwnd, .min = 0, .max = 100, .pos = 0 };
    progress_state_count += 1;
    return st;
}

/// Handle common control messages (ListView, TabControl, StatusBar, ProgressBar, etc.)
/// Returns sensible default values so apps don't loop or crash.
pub fn handleCommonControlMsg(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) isize {
    const renderer = @import("../../gui/renderer.zig");

    var class_buf: [max_control_class_len]u8 = undefined;
    const class = copyControlClass(hWnd, &class_buf);
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_statusbar32")) {
        // Status bar: SB_* (WM_USER+0..15). Text updates are forwarded to the
        // renderer so the web/FLTK status bar actually shows the new string.
        return switch (Msg) {
            0x0401 => { // SB_SETTEXTA: lParam = LPCSTR text
                if (lParam != 0) {
                    var buf: [512]u8 = undefined;
                    renderer.updateControlText(@intCast(hWnd), ansi.toUtf8(trace.c_span(@as(usize, @bitCast(lParam))), &buf));
                }
                return 1;
            },
            0x040B => { // SB_SETTEXTW: lParam = LPCWSTR text
                if (lParam != 0) {
                    const w = trace.c_span_w(@as(usize, @bitCast(lParam)));
                    var buf: [512]u8 = undefined;
                    renderer.updateControlText(@intCast(hWnd), text_utils.wideToUtf8(w, &buf));
                }
                return 1;
            },
            0x0404 => 1, // SB_SETPARTS: TRUE
            0x0409 => 0, // SB_GETPARTS: 0 parts
            0x040D => 0, // SB_GETTEXTLENGTHW: 0
            else => 0,
        };
    }

    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_progress32")) {
        // Progress bar: PBM_* (WM_USER+1..15). Position/range updates are
        // forwarded to the renderer so the fill animates in the web/FLTK UI.
        // A full table has no record for this hwnd, so the message is ignored
        // rather than applied to another bar's state.
        const st = progressStateOf(hWnd) orelse return 0;
        return switch (Msg) {
            0x0401 => { // PBM_SETRANGE: lParam = MAKELPARAM(min, max)
                if (lParam != 0) {
                    const bits: u32 = @truncate(@as(u64, @bitCast(@as(i64, lParam))));
                    st.min = @intCast(bits & 0xFFFF);
                    st.max = @intCast((bits >> 16) & 0xFFFF);
                    renderer.updateControlRange(@intCast(hWnd), st.min, st.max);
                }
                return 1;
            },
            0x0402 => { // PBM_SETPOS: wParam = new position
                st.pos = @intCast(wParam);
                renderer.updateControlValue(@intCast(hWnd), st.pos);
                return 1;
            },
            0x0403 => { // PBM_DELTAPOS: wParam = delta
                st.pos += @intCast(wParam);
                renderer.updateControlValue(@intCast(hWnd), st.pos);
                return 1;
            },
            0x0404 => 1, // PBM_SETSTEP
            0x0405 => 1, // PBM_STEPIT
            0x0406 => { // PBM_SETRANGE32: wParam = min, lParam = max
                st.min = @intCast(wParam);
                st.max = @intCast(lParam);
                renderer.updateControlRange(@intCast(hWnd), st.min, st.max);
                return 1;
            },
            0x0408 => st.pos, // PBM_GETPOS: current position
            0x0409 => 1, // PBM_SETBARCOLOR
            0x040D => 1, // PBM_SETBKCOLOR
            else => 0,
        };
    }

    // UpDown control (msctls_updown32): UDM_* = WM_USER+101..115.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_updown32")) {
        const st = upDownStateOf(hWnd) orelse return 0;
        return switch (Msg) {
            0x0465 => { // UDM_SETRANGE: lParam = MAKELPARAM(lo, hi)
                const bits: u32 = @truncate(@as(u64, @bitCast(@as(i64, lParam))));
                st.min = @intCast(@as(i32, @bitCast(bits & 0xFFFF)));
                st.max = @intCast(@as(i32, @bitCast((bits >> 16) & 0xFFFF)));
                return 0;
            },
            0x0466 => 0, // UDM_GETRANGE (callers usually use GETRANGE32)
            0x0467 => { // UDM_SETPOS: lParam = new position
                const prev = st.pos;
                const bits: u32 = @truncate(@as(u64, @bitCast(@as(i64, lParam))));
                st.pos = @as(i32, @bitCast(bits));
                if (st.pos < st.min) st.pos = st.min;
                if (st.pos > st.max) st.pos = st.max;
                renderer.updateControlValue(@intCast(hWnd), st.pos);
                return prev;
            },
            0x0468 => st.pos, // UDM_GETPOS
            0x0469 => 0, // UDM_SETBUDDY
            0x046A => 0, // UDM_GETBUDDY
            0x046F => { // UDM_SETRANGE32: wParam = lo, lParam = hi
                st.min = w32val(wParam);
                st.max = l32val(lParam);
                return 0;
            },
            0x0470 => { // UDM_GETRANGE32: wParam = lo*, lParam = hi*
                if (wParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(wParam))).* = st.min;
                if (lParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = st.max;
                return 0;
            },
            else => 0,
        };
    }

    // Trackbar control (msctls_trackbar32): TBM_* = WM_USER+0..30.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_trackbar32")) {
        const st = upDownStateOf(hWnd) orelse return 0; // same {pos,min,max} shape
        return switch (Msg) {
            0x0400 => st.pos, // TBM_GETPOS
            0x0401 => st.min, // TBM_GETRANGEMIN
            0x0402 => st.max, // TBM_GETRANGEMAX
            0x0404 => 1, // TBM_SETTIC
            0x0405 => { // TBM_SETPOS: lParam = position
                st.pos = @intCast(lParam);
                renderer.updateControlValue(@intCast(hWnd), st.pos);
                return 1;
            },
            0x0406 => { // TBM_SETRANGE: lParam = MAKELPARAM(min, max)
                const bits: u32 = @truncate(@as(u64, @bitCast(@as(i64, lParam))));
                st.min = @intCast(bits & 0xFFFF);
                st.max = @intCast((bits >> 16) & 0xFFFF);
                renderer.updateControlRange(@intCast(hWnd), st.min, st.max);
                return 1;
            },
            0x0414 => 1, // TBM_SETTICFREQ
            else => 0,
        };
    }

    // DateTimePicker control (SysDateTimePick32): DTM_FIRST = 0x1000.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "SysDateTimePick32")) {
        return switch (Msg) {
            0x1001 => { // DTM_GETSYSTEMTIME: fill SYSTEMTIME at lParam
                if (trace.enable_tracing) trace.print("USER32: DTM_GETSYSTEMTIME hwnd={x}\n", .{hWnd});
                if (lParam != 0) {
                    const st = dtpStateOf(hWnd) orelse return 1; // GDT_NONE: no state
                    const dst: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    @memcpy(dst[0..16], @as(*const [16]u8, @ptrCast(st)));
                }
                // MSVC6 GDT_VALID = 0 (modern SDKs define it as 1).
                return 0;
            },
            0x1002 => { // DTM_SETSYSTEMTIME: lParam = SYSTEMTIME*, wParam = GDT_VALID (0)
                if (trace.enable_tracing) trace.print("USER32: DTM_SETSYSTEMTIME hwnd={x} wParam={x}\n", .{ hWnd, wParam });
                if (lParam != 0 and wParam == 0) {
                    const src: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    const st = dtpStateOf(hWnd) orelse return 0;
                    if (!dtpSetSystemTime(st, src[0..16])) return 0;
                    // render a date string for the widget
                    var buf: [64]u8 = undefined;
                    const formatted = std.mem.print(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ st.year, st.month, st.day }) catch &[_]u8{};
                    renderer.updateControlText(@intCast(hWnd), formatted);
                }
                return 1;
            },
            else => 0,
        };
    }

    // MonthCal control (SysMonthCal32): MCM_FIRST = 0x1000. Cursor/today use
    // SYSTEMTIME pointers like DTM; MSVC6 returns TRUE (1) for success.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "SysMonthCal32")) {
        return switch (Msg) {
            0x1001 => { // MCM_GETCURSEL: fill SYSTEMTIME at lParam
                if (lParam != 0) {
                    const st = dtpStateOf(hWnd) orelse return 0;
                    const dst: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    @memcpy(dst[0..16], @as(*const [16]u8, @ptrCast(st)));
                }
                return 1;
            },
            0x1002 => { // MCM_SETCURSEL: store SYSTEMTIME at lParam
                if (lParam != 0) {
                    const src: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    const st = dtpStateOf(hWnd) orelse return 0;
                    if (!dtpSetSystemTime(st, src[0..16])) return 0;
                }
                return 1;
            },
            0x100C => { // MCM_SETTODAY
                if (lParam != 0) {
                    const src: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    const st = dtpStateOf(hWnd) orelse return 0;
                    if (!dtpSetSystemTime(st, src[0..16])) return 0;
                }
                return 1;
            },
            0x100D => { // MCM_GETTODAY
                if (lParam != 0) {
                    const st = dtpStateOf(hWnd) orelse return 0;
                    const dst: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    @memcpy(dst[0..16], @as(*const [16]u8, @ptrCast(st)));
                }
                return 1;
            },
            else => 0,
        };
    }

    // Tooltip control (tooltips_class32): TTM_* = WM_USER+0..50.
    if (class != null and (std.ascii.eqlIgnoreCase(class.?, "tooltips_class32") or std.ascii.eqlIgnoreCase(class.?, "tooltips_class"))) {
        return switch (Msg) {
            0x0401 => 1, // TTM_ACTIVATE
            0x0404 => { // TTM_ADDTOOLA: lParam = TOOLINFOA* — remember the tip text
                if (lParam != 0) {
                    const ti: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    const text_ptr = @as(*align(1) const u32, @ptrCast(ti + 36)).*; // lpszText
                    const text = if (text_ptr != 0 and text_ptr != 0xFFFFFFFF) trace.c_span(@as(usize, @intCast(text_ptr))) else "";
                    setTooltipText(hWnd, text);
                }
                return 1;
            },
            0x0405 => 1, // TTM_DELTOOLA
            0x0408 => 1, // TTM_GETTOOLINFOA (text already stored)
            0x0418 => 1, // TTM_SETMAXTIPWIDTH
            else => 0,
        };
    }

    // Animation control (SysAnimate32): ACM_* = WM_USER+100..103.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "SysAnimate32")) {
        return switch (Msg) {
            0x0464 => 1, // ACM_OPENA
            0x0465 => 1, // ACM_PLAY
            0x0466 => 1, // ACM_STOP
            0x0467 => 1, // ACM_ISPLAYING
            else => 0,
        };
    }

    // ListView messages: LVM_FIRST = 0x1000
    if (Msg >= 0x1000 and Msg < 0x1100) {
        return switch (Msg) {
            0x1004 => 0, // LVM_GETITEMCOUNT: 0 items
            0x1005 => 0, // LVM_GETITEMA: FALSE (not found)
            0x1006 => 1, // LVM_SETITEMA: TRUE (success)
            0x1007 => 0, // LVM_INSERTITEMA: index 0
            0x1008 => 1, // LVM_DELETEITEM: TRUE
            0x1009 => 1, // LVM_DELETEALLITEMS: TRUE
            0x101B => 0, // LVM_INSERTCOLUMNA: column index 0
            0x101C => 0, // LVM_DELETECOLUMN: FALSE (no columns to delete)
            0x101D => 60, // LVM_GETCOLUMNWIDTH: 60 pixels
            0x102F => 1, // LVM_SETITEMCOUNT: TRUE
            0x1036 => 0, // LVM_GETSELECTEDCOUNT: 0
            0x103F => 0, // LVM_GETEXTENDEDLISTVIEWSTYLE: 0
            0x1040 => 0, // LVM_GETSUBITEMRECT: FALSE
            0x1041 => 0, // LVM_SUBITEMHITTEST: -1 miss
            0x1042 => 0, // LVM_SETCOLUMNORDERARRAY
            0x104B => 0, // LVM_GETCOLUMNORDERARRAY
            0x104D => 0, // LVM_SETEXTENDEDLISTVIEWSTYLE
            0x104E => 0, // LVM_GETEXTENDEDLISTVIEWSTYLE (alias)
            0x1061 => 0, // LVM_INSERTCOLUMNW
            0x1019 => 0, // LVM_GETCOLUMNA: FALSE (prevents infinite loop deleting columns)
            0x105F => 0, // LVM_GETCOLUMNW: FALSE
            0x1013 => 1, // LVM_ENSUREVISIBLE: TRUE
            0x1015 => 1, // LVM_REDRAWITEMS: TRUE
            else => 0,
        };
    }

    // TabControl messages: TCM_FIRST = 0x1300
    if (Msg >= 0x1300 and Msg < 0x1400) {
        return switch (Msg) {
            0x1304 => 0, // TCM_GETITEMCOUNT: 0 items
            0x1307 => 0, // TCM_INSERTITEMA: index 0
            0x133E => 0, // TCM_INSERTITEMW: index 0
            0x130B => -1, // TCM_GETCURSEL: -1 (no selection)
            0x130C => -1, // TCM_SETCURSEL: -1
            else => 0,
        };
    }

    // StatusBar messages: SB_* use WM_USER range 0x0400+
    if (Msg >= 0x0400 and Msg < 0x0500) {
        return switch (Msg) {
            0x0404 => 1, // SB_SETPARTS: TRUE
            0x0401 => 1, // SB_SETTEXTA: TRUE
            0x0409 => 0, // SB_GETPARTS: 0 parts
            0x040B => 1, // SB_SETTEXTW: TRUE
            0x040D => 0, // SB_GETTEXTLENGTHW: 0
            else => 0,
        };
    }

    // Header control: HDM_FIRST = 0x1200
    if (Msg >= 0x1200 and Msg < 0x1300) {
        return switch (Msg) {
            0x1200 => 0, // HDM_GETITEMCOUNT: 0 items
            else => 0,
        };
    }

    return 0;
}

// --- UpDown / Trackbar shared {pos,min,max} state ---
/// Drop the per-HWND state a destroyed window owned. Without this the fixed
/// tables are append-only, so an app that creates controls in a loop
/// (listbox, progress bar, up-down, date-time picker) exhausts them.
pub fn releaseControlState(hwnd: usize) void {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    releaseControlStateLocked(hwnd);
}

fn releaseControlStateLocked(hwnd: usize) void {
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        var i: usize = 0;
        while (i < control_class_count) : (i += 1) {
            if (control_classes[i].hwnd != hwnd) continue;
            control_class_count -= 1;
            if (i != control_class_count) control_classes[i] = control_classes[control_class_count];
            break;
        }
    }
    for (&button_states) |*bs| {
        if (bs.hwnd == hwnd) {
            bs.* = .{ .hwnd = 0, .checked = 0, .state = 0 };
            break;
        }
    }
    {
        listbox_mutex.lock();
        defer listbox_mutex.unlock();
        var i: usize = 0;
        while (i < listbox_state_count) : (i += 1) {
            if (listbox_states[i].hwnd != hwnd) continue;
            listbox_state_count -= 1;
            if (i != listbox_state_count) listbox_states[i] = listbox_states[listbox_state_count];
            break;
        }
    }
    {
        progress_mutex.lock();
        defer progress_mutex.unlock();
        var i: usize = 0;
        while (i < progress_state_count) : (i += 1) {
            if (progress_states[i].hwnd != hwnd) continue;
            progress_state_count -= 1;
            if (i != progress_state_count) progress_states[i] = progress_states[progress_state_count];
            break;
        }
    }
    {
        updown_mutex.lock();
        defer updown_mutex.unlock();
        var i: usize = 0;
        while (i < updown_state_count) : (i += 1) {
            if (updown_states[i].hwnd != hwnd) continue;
            updown_state_count -= 1;
            if (i != updown_state_count) updown_states[i] = updown_states[updown_state_count];
            break;
        }
    }
    {
        dtp_mutex.lock();
        defer dtp_mutex.unlock();
        var d: usize = 0;
        while (d < dtp_state_count) : (d += 1) {
            if (dtp_hwnds[d] != hwnd) continue;
            dtp_state_count -= 1;
            if (d != dtp_state_count) {
                dtp_hwnds[d] = dtp_hwnds[dtp_state_count];
                dtp_states[d] = dtp_states[dtp_state_count];
            }
            break;
        }
    }
    {
        tooltip_mutex.lock();
        defer tooltip_mutex.unlock();
        var i: usize = 0;
        while (i < tooltip_state_count) : (i += 1) {
            if (tooltip_states[i].hwnd != hwnd) continue;
            tooltip_state_count -= 1;
            if (i != tooltip_state_count) tooltip_states[i] = tooltip_states[tooltip_state_count];
            break;
        }
    }
}

const UpDownState = struct { hwnd: usize, pos: i32, min: i32, max: i32 };
var updown_states: [32]UpDownState = @as([32]UpDownState, @splat(.{ .hwnd = 0, .pos = 0, .min = 0, .max = 100 }));
var updown_state_count: usize = 0;

/// Serializes the up-down slot claim.
var updown_mutex: runtime.Mutex = .{};
/// Serializes the date-picker slot claim.
var dtp_mutex: runtime.Mutex = .{};
/// Serializes the tooltip text store.
var tooltip_mutex: runtime.Mutex = .{};

/// Low 32 bits of a usize (wParam) reinterpreted as i32 — handles negative
/// 32-bit guest values sign-extended on the 64-bit host.
fn w32val(v: usize) i32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @intCast(v)))));
}

/// Low 32 bits of an isize (lParam) reinterpreted as i32.
fn l32val(v: isize) i32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(@as(i64, @intCast(v)))))));
}

/// Null once every slot is taken, for the same reason as progressStateOf:
/// the 33rd up-down or trackbar must not share the first one's position.
fn upDownStateOf(hwnd: usize) ?*UpDownState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    updown_mutex.lock();
    defer updown_mutex.unlock();
    return upDownStateOfLocked(hwnd);
}

fn upDownStateOfLocked(hwnd: usize) ?*UpDownState {
    for (updown_states[0..updown_state_count]) |*st| {
        if (st.hwnd == hwnd) return st;
    }
    if (updown_state_count >= updown_states.len) return null;
    const st = &updown_states[updown_state_count];
    st.* = .{ .hwnd = hwnd, .pos = 0, .min = 0, .max = 100 };
    updown_state_count += 1;
    return st;
}

// --- DateTimePicker SYSTEMTIME state (16 bytes, mirroring the Win32 struct) ---
const DtpState = extern struct {
    year: u16 = 2000,
    month: u16 = 1,
    day_of_week: u16 = 0,
    day: u16 = 1,
    hour: u16 = 0,
    minute: u16 = 0,
    second: u16 = 0,
    milliseconds: u16 = 0,
};
var dtp_states: [16]DtpState = @as([16]DtpState, @splat(.{}));
var dtp_state_count: usize = 0;

/// Weekday (0 = Sunday) that the calendar gives a date. Exact for every date
/// the FILETIME epoch covers, so 2000-02-29 is a Tuesday and not a Sunday.
fn civilDayOfWeek(year: u16, month: u16, day: u16) u16 {
    // 1970-01-01, day 0, was a Thursday, hence the +4.
    return @intCast(@mod(civil_time.daysFromCivil(year, month, day) + 4, 7));
}

/// Store the guest's 16 SYSTEMTIME bytes in a date control's state.
///
/// The weekday is derived from the date, never copied: a guest that zeroes the
/// struct before the call (the usual Delphi idiom) would otherwise store a date
/// whose wDayOfWeek is always Sunday, and the control's own day arithmetic
/// would then be wrong for every date the program shows. An impossible date
/// (2001-02-29, month 13, day 0) is rejected and leaves the state untouched, so
/// a control never displays a day its calendar does not have. Returns false
/// for a rejected date.
fn dtpSetSystemTime(st: *DtpState, src: []const u8) bool {
    var in: DtpState = undefined;
    @memcpy(std.mem.asBytes(&in), src[0..@sizeOf(DtpState)]);
    if (in.year < 1601 or in.year > 30827) return false;
    if (in.month < 1 or in.month > 12) return false;
    if (in.day < 1 or in.day > std.time.epoch.getDaysInMonth(in.year, @fromBackingInt(@intCast(in.month)))) return false;
    st.* = in;
    st.day_of_week = civilDayOfWeek(in.year, in.month, in.day);
    return true;
}

/// Null once every slot is taken. Reusing slot 0 would show one control's
/// date in another.
fn dtpStateOf(hwnd: usize) ?*DtpState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    dtp_mutex.lock();
    defer dtp_mutex.unlock();
    return dtpStateOfLocked(hwnd);
}

fn dtpStateOfLocked(hwnd: usize) ?*DtpState {
    for (0..dtp_state_count) |i| {
        if (dtp_hwnds[i] == hwnd) return &dtp_states[i];
    }
    if (dtp_state_count < dtp_states.len) {
        dtp_hwnds[dtp_state_count] = hwnd;
        const st = &dtp_states[dtp_state_count];
        // A freshly created control shows today's date on the UTC guest
        // clock, not a fixed 2000-01-01 epoch (see kernel32/time.zig).
        var now: w32.SYSTEMTIME = .{};
        kernel32_time.GetLocalTime(@intFromPtr(&now));
        st.* = .{
            .year = now.wYear,
            .month = now.wMonth,
            .day_of_week = now.wDayOfWeek,
            .day = now.wDay,
            .hour = now.wHour,
            .minute = now.wMinute,
            .second = now.wSecond,
            .milliseconds = now.wMilliseconds,
        };
        dtp_state_count += 1;
        return st;
    }
    return null;
}
var dtp_hwnds: [16]usize = @as([16]usize, @splat(0));

// --- Tooltip text store (TTM_ADDTOOL captures the tip text per hwnd) ---
const TooltipState = struct { hwnd: usize, text: [256]u8, len: u16 };
var tooltip_states: [16]TooltipState = undefined;
var tooltip_state_count: usize = 0;

fn setTooltipText(hwnd: usize, text: []const u8) void {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    tooltip_mutex.lock();
    defer tooltip_mutex.unlock();
    for (tooltip_states[0..tooltip_state_count]) |*e| {
        if (e.hwnd == hwnd) {
            e.len = @intCast(text_utils.copyCString(&e.text, text));
            return;
        }
    }
    if (tooltip_state_count < tooltip_states.len) {
        const e = &tooltip_states[tooltip_state_count];
        e.hwnd = hwnd;
        e.len = @intCast(text_utils.copyCString(&e.text, text));
        tooltip_state_count += 1;
    }
}

/// SendMessageTimeoutA — sends a message with a timeout.
/// Delegates to SendMessageA and returns its result.
pub fn SendMessageTimeoutA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, fuFlags: u32, uTimeout: u32) callconv(w32cc.WINAPI) isize {
    _ = fuFlags;
    _ = uTimeout;
    if (trace.enable_tracing) trace.print("USER32: SendMessageTimeoutA(hwnd={x}, Msg={x}, wParam={x})\n", .{ hWnd, Msg, wParam });
    return SendMessageA(hWnd, Msg, wParam, lParam);
}

/// WaitMessage — blocks until a message is available in the queue.
/// On real Windows this blocks the thread. We sleep briefly to avoid
/// burning 100% CPU in the Delphi message loop.
pub fn WaitMessage() callconv(w32cc.WINAPI) i32 {
    const ns: u64 = 10 * 1000000; // 10ms
    runtime.pauseOrAdvance(ns);
    return 1; // TRUE = success
}

// Message / hook

pub fn GetMessageTime() callconv(w32cc.WINAPI) i32 {
    // Windows defines the message time as a GetTickCount-style value. It is
    // the same helper that stamps MSG.time, so a guest mixing the two never
    // compares a real reading against a zero.
    return @bitCast(user32.msgTime());
}

pub fn stub_MsgWaitForMultipleObjects(nCount: u32, pHandles: usize, fWaitAll: i32, dwMilliseconds: u32, dwWakeMask: u32) callconv(w32cc.WINAPI) u32 {
    _ = .{ pHandles, fWaitAll, dwWakeMask };
    // Poll-signal the objects on the monotonic clock, then sleep the
    // remaining interval in bounded chunks (so a signal landing mid-wait
    // is seen promptly). Sleeping 50ms at a time under a requested 5s
    // timeout and then claiming the queue signaled returned the full
    // 5s early as "signaled" every pass, so a guest waiting on an event
    // with a long timeout would spin through thousands of wakeups
    // instead of blocking until the event or the deadline.
    if (dwMilliseconds == 0) {
        // Poll once: queue counts as signaled only when a message waits.
        // The head/tail pair is written under pending_command_mutex by
        // PostMessage; reading it unlocked could tear the comparison.
        user32.pending_command_mutex.lock();
        const queued = user32.pending_messages_head != user32.pending_messages_tail;
        user32.pending_command_mutex.unlock();
        if (!queued) return 0xFFFFFFFF; // WAIT_TIMEOUT
        return nCount;
    }
    const deadline_ms: i64 = if (dwMilliseconds == 0xFFFFFFFF)
        std.math.maxInt(i64)
    else
        runtime.monoMilliTimestamp() + @as(i64, dwMilliseconds);
    while (true) {
        user32.pending_command_mutex.lock();
        const queued = user32.pending_messages_head != user32.pending_messages_tail;
        user32.pending_command_mutex.unlock();
        if (queued) return nCount;
        if (runtime.monoMilliTimestamp() >= deadline_ms) return 0xFFFFFFFF; // WAIT_TIMEOUT
        const chunk_ms: u64 = @min(@as(u64, 10), @as(u64, @intCast(deadline_ms - runtime.monoMilliTimestamp())));
        runtime.pauseOrAdvance(chunk_ms * std.time.ns_per_ms);
    }
}

pub fn stub_CallNextHookEx(hhk: usize, nCode: i32, wParam: usize, lParam: usize) callconv(w32cc.WINAPI) usize {
    _ = hhk;
    _ = nCode;
    _ = wParam;
    _ = lParam;
    return 0;
}

pub fn stub_SetWindowsHookExA(idHook: i32, lpfn: usize, hmod: usize, dwThreadId: u32) callconv(w32cc.WINAPI) usize {
    _ = idHook;
    _ = lpfn;
    _ = hmod;
    _ = dwThreadId;
    return 0xBEEF0010; // Fake hook handle
}

pub fn stub_UnhookWindowsHookEx(hhk: usize) callconv(w32cc.WINAPI) i32 {
    _ = hhk;
    return 1;
}

// Tests

const testing = std.testing;

test "fresh DateTimePicker state shows today's date, not a fixed epoch" {
    // Freeze the guest clock at a known instant (2024-02-29 12:34:56.789 UTC,
    // a Thursday) instead of sampling the host clock: the old form allowed
    // only year equality against a separately sampled reading, so any
    // month/day/hour copied from the wrong field still passed, and the test
    // could flake if the host rolled over midnight between the two reads.
    var clock = runtime.VirtualClock{ .now_ns = 1_709_210_096_789_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    defer releaseControlState(0xd001);
    defer releaseControlState(0xd002);

    const first = dtpStateOf(0xd001).?;
    try testing.expectEqual(@as(u16, 2024), first.year);
    try testing.expectEqual(@as(u16, 2), first.month);
    try testing.expectEqual(@as(u16, 29), first.day);
    try testing.expectEqual(@as(u16, 4), first.day_of_week); // Thursday
    try testing.expectEqual(@as(u16, 12), first.hour);
    try testing.expectEqual(@as(u16, 34), first.minute);
    try testing.expectEqual(@as(u16, 56), first.second);
    try testing.expectEqual(@as(u16, 789), first.milliseconds);

    // The same hwnd maps back to the same state slot.
    const again = dtpStateOf(0xd001).?;
    try testing.expectEqual(@intFromPtr(first), @intFromPtr(again));

    // A different hwnd gets its own state.
    const other = dtpStateOf(0xd002).?;
    try testing.expect(other != first);
    try testing.expectEqual(@as(u16, 2024), other.year);
}

test "every dispatched MSG carries the tick count GetMessageTime reports" {
    // Freeze the monotonic clock: the previous form sampled the host clock
    // three times and allowed 1000ms of gap, which passes for a stamp off
    // by up to a second and can flake under load. With a virtual clock the
    // stamp and GetMessageTime are the same reading, exactly.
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
    // Frozen virtual clock so the stamp equals GetMessageTime exactly,
    // not merely within a 1000ms sampling window.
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

test "a stored date keeps the weekday its calendar gives, not the caller's" {
    var st: DtpState = .{};
    // A zeroed wDayOfWeek (0 = Sunday) is what a Delphi caller sends with a
    // real date; 2000-02-29 was a Tuesday, and 2024-12-31 a Tuesday too.
    const zeroed: [16]u8 = blk: {
        var b = @as([16]u8, @splat(0));
        std.mem.writeInt(u16, b[0..2], 2000, .little);
        std.mem.writeInt(u16, b[2..4], 2, .little);
        std.mem.writeInt(u16, b[6..8], 29, .little);
        break :blk b;
    };
    try testing.expect(dtpSetSystemTime(&st, &zeroed));
    try testing.expectEqual(@as(u16, 29), st.day);
    try testing.expectEqual(@as(u16, 2), st.day_of_week); // Tuesday

    const year_end: [16]u8 = blk: {
        var b = @as([16]u8, @splat(0));
        std.mem.writeInt(u16, b[0..2], 2024, .little);
        std.mem.writeInt(u16, b[2..4], 12, .little);
        std.mem.writeInt(u16, b[6..8], 31, .little);
        break :blk b;
    };
    try testing.expect(dtpSetSystemTime(&st, &year_end));
    try testing.expectEqual(@as(u16, 2), st.day_of_week); // Tuesday
    // 2025-01-01 is a Wednesday: the weekday follows the year boundary.
    const new_year: [16]u8 = blk: {
        var b = @as([16]u8, @splat(0));
        std.mem.writeInt(u16, b[0..2], 2025, .little);
        std.mem.writeInt(u16, b[2..4], 1, .little);
        std.mem.writeInt(u16, b[6..8], 1, .little);
        break :blk b;
    };
    try testing.expect(dtpSetSystemTime(&st, &new_year));
    try testing.expectEqual(@as(u16, 3), st.day_of_week); // Wednesday
}

test "a date the calendar does not have is rejected and leaves the state alone" {
    var st: DtpState = .{ .year = 1999, .month = 12, .day = 31, .day_of_week = 5 };
    const impossible = [_][3]u16{
        .{ 2001, 2, 29 }, // not a leap year
        .{ 1900, 2, 29 }, // century, not a leap year
        .{ 2024, 13, 1 }, // no month 13
        .{ 2024, 4, 31 }, // April has 30 days
        .{ 2024, 1, 0 },
    };
    for (impossible) |ymd| {
        var b = @as([16]u8, @splat(0));
        std.mem.writeInt(u16, b[0..2], ymd[0], .little);
        std.mem.writeInt(u16, b[2..4], ymd[1], .little);
        std.mem.writeInt(u16, b[6..8], ymd[2], .little);
        try testing.expect(!dtpSetSystemTime(&st, &b));
    }
    try testing.expectEqual(DtpState{ .year = 1999, .month = 12, .day = 31, .day_of_week = 5 }, st);
}

test "EM_GETTEXTEX with cb 0 copies nothing" {
    // cb=0 room for the NUL only minus one underflowed to a huge copy bound.
    const renderer = @import("../../gui/renderer.zig");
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

test "LVM_INSERTCOLUMN at same index twice converges on one column" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0x10001;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysListView32");
    var lvc: [32]u8 = @splat(0);
    std.mem.writeInt(u32, lvc[0..4], 0x0001, .little);
    const name = "Name\x00";
    std.mem.writeInt(u32, lvc[24..28], @intCast(@intFromPtr(name.ptr)), .little);
    const lp = @as(isize, @bitCast(@intFromPtr(&lvc)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x101B, 0, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x101B, 0, lp));
    const st = listBoxStateFind(hwnd).?;
    var cols0: u16 = 0;
    for (st.col_counts) |c| cols0 += c;
    try testing.expectEqual(@as(u16, 1), cols0);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x101B, 1, lp));
    var cols1: u16 = 0;
    for (st.col_counts) |c| cols1 += c;
    try testing.expectEqual(@as(u16, 2), cols1);
}

test "retry: TCM_INSERTITEM at same index twice keeps one tab" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0x10002;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysTabControl32");
    var tci: [32]u8 = @splat(0);
    std.mem.writeInt(u32, tci[0..4], 0x0001, .little);
    const name = "General\x00";
    std.mem.writeInt(u32, tci[12..16], @intCast(@intFromPtr(name.ptr)), .little);
    const lp = @as(isize, @bitCast(@intFromPtr(&tci)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1307, 0, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1307, 0, lp));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1304, 0, 0));
    const name2 = "Advanced\x00";
    std.mem.writeInt(u32, tci[12..16], @intCast(@intFromPtr(name2.ptr)), .little);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1307, 1, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1304, 0, 0));
    const name3 = "Prefs\x00";
    std.mem.writeInt(u32, tci[12..16], @intCast(@intFromPtr(name3.ptr)), .little);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1307, 1, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1304, 0, 0));
    const st = listBoxStateFind(hwnd).?;
    try testing.expectEqualStrings("Prefs", st.items[1][0..st.item_lens[1]]);
}

test "retry: LVM_INSERTITEMA at same index twice keeps one row" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0x10003;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysListView32");
    var lvi: [32]u8 = @splat(0);
    std.mem.writeInt(u32, lvi[0..4], 0x0001, .little);
    const name = "one\x00";
    std.mem.writeInt(u32, lvi[20..24], @intCast(@intFromPtr(name.ptr)), .little);
    const lp = @as(isize, @bitCast(@intFromPtr(&lvi)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1007, 0, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1007, 0, lp));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1004, 0, 0));
    const name2 = "two\x00";
    std.mem.writeInt(u32, lvi[20..24], @intCast(@intFromPtr(name2.ptr)), .little);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1007, 1, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1004, 0, 0));
    const st = listBoxStateFind(hwnd).?;
    try testing.expectEqualStrings("two", st.items[1][0..st.item_lens[1]]);
}

test "retry: LB_INSERTSTRING at same index twice keeps one row" {
    const hwnd: usize = 0x10004;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "ListBox");
    const lp = @as(isize, @bitCast(@intFromPtr("one".ptr)));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0181, 0, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x0181, 0, lp));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x018B, 0, 0));
    // Append still stacks legitimate duplicates.
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x0180, 0, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x018B, 0, 0));
}

test "LB_FINDSTRING and LB_SELECTSTRING match case- and form-insensitively" {
    // The search is documented case-insensitive; the byte-wise startsWith
    // it replaced missed every case difference and every NFC/NFD spelling
    // difference, so typing-ahead found nothing when the prefix case or
    // composition differed from the stored item. Items and prefixes are
    // guest CP1252 bytes ("CAF\xC9" = CAFÉ.TXT in ANSI, one byte for É),
    // the encoding LB_ADDSTRING/LB_FINDSTRING actually carry: widening
    // them at the boundary makes the accented prefix find its item.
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
    // The store holds UTF-8: the one-byte ANSI é is now two bytes there.
    const st = listBoxStateFind(hwnd).?;
    try testing.expectEqualStrings("caf\u{00E9}.txt", st.items[0][0..st.item_lens[0]]);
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
    // A prefix that is not a prefix still misses (LB returns LB_ERR = -1-ish
    // count-1 here, never the found index).
    const miss = "caf\xE9z\x00";
    const lp_miss = @as(isize, @bitCast(@intFromPtr(miss.ptr)));
    const found = SendMessageA(hwnd, 0x018F, 0xFFFFFFFF, lp_miss);
    try testing.expectEqual(@as(isize, 2), found);
}

test "retry: HDM_INSERTITEMA at same index twice keeps one column" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0x10005;
    defer releaseControlState(hwnd);
    setControlClass(hwnd, "SysHeader32");
    var hdi: [32]u8 = @splat(0);
    std.mem.writeInt(u32, hdi[0..4], 0x0002, .little);
    const name = "Name\x00";
    std.mem.writeInt(u32, hdi[8..12], @intCast(@intFromPtr(name.ptr)), .little);
    const lp = @as(isize, @bitCast(@intFromPtr(&hdi)));
    // HDM_INSERTITEMA returns the new item's index; index 0 twice must not
    // stack a second column.
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1201, 0, lp));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1201, 0, lp));
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1200, 0, 0));
    // Index 1 appends; a retry of index 1 replaces that slot's text.
    const name2 = "Value\x00";
    std.mem.writeInt(u32, hdi[8..12], @intCast(@intFromPtr(name2.ptr)), .little);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1201, 1, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1200, 0, 0));
    const name3 = "Size\x00";
    std.mem.writeInt(u32, hdi[8..12], @intCast(@intFromPtr(name3.ptr)), .little);
    try testing.expectEqual(@as(isize, 1), SendMessageA(hwnd, 0x1201, 1, lp));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1200, 0, 0));
    const st = listBoxStateFind(hwnd).?;
    try testing.expectEqualStrings("Size", st.items[1][0..st.item_lens[1]]);
}

test "retry: setControlClass for same hwnd twice keeps one entry" {
    const hwnd: usize = 0xD0D1;
    setControlClass(hwnd, "Button");
    setControlClass(hwnd, "Button");
    var matches: usize = 0;
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        for (control_classes[0..control_class_count]) |e| {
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
        for (control_classes[0..control_class_count]) |e| {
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
    const renderer = @import("../../gui/renderer.zig");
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
    // Idempotency of timer expiry: one elapsed period is one WM_TIMER.
    // The dispatcher thread claims under timers_mutex; the pump must
    // claim under the same lock, or both producers deliver the same
    // occurrence. The thread below holds timers_mutex mid-claim (the
    // state timerThread is in for its whole collect pass) while the
    // pump peeks: a pump that ignores the lock delivers the occurrence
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
    _ = PeekMessageA(&msg, 0, 0, 0, w32.PM_REMOVE);

    // Thread side, mid-claim: holds timers_mutex and has read the due
    // timer but not yet advanced last_fire (timerThread's collect pass).
    input.timers_mutex.lock();
    const claimed_elapsed = runtime.monoMilliTimestamp() - input.timers[0].last_fire;
    try testing.expect(claimed_elapsed >= 10_000);

    // Pump side on a second thread: must not deliver the occurrence the
    // claim above is about to take. Pre-fix it ignores timers_mutex,
    // reads the same stale last_fire, and returns WM_TIMER here; the
    // claim then advances and posts a second WM_TIMER for one period.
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
    postMessageTo(0x1234, w32.WM_KEYUP, 0x41, @as(isize, @intCast(@as(i32, @bitCast(keyup_lp)))));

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
