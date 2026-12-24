const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const nfd = @import("../../nfd.zig");
const user32 = @import("state.zig");
const hook = @import("hook.zig");
const window = @import("window.zig");
const dialog = @import("dialog.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const civil_time = @import("../civil_time.zig");
const w32cc = @import("../../calling_convention.zig");
const kernel32_time = @import("../kernel32/time.zig");
const kernel32_error = @import("../kernel32/error.zig");
const kernel32_sync = @import("../kernel32/sync.zig");

pub fn PeekMessageA(lpMsg: *user32.MSG, hWnd: usize, wMsgFilterMin: u32, wMsgFilterMax: u32, wRemoveMsg: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = wMsgFilterMin;
    _ = wMsgFilterMax;
    const removed = (wRemoveMsg & w32.PM_REMOVE) != 0;
    while (true) {
        const found = peekMessage(lpMsg, wRemoveMsg);
        if (found == 0 or hook.filterMessage(lpMsg, removed)) return found;
        // A keystroke the hook discards leaves the queue even after a peek.
        if (!removed) _ = peekMessage(lpMsg, w32.PM_REMOVE);
    }
}

fn peekMessage(lpMsg: *user32.MSG, wRemoveMsg: u32) i32 {
    {
        renderer.pollHostEvents();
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
            lpMsg.* = user32.makeMsg(user32.getGlobalHwnd(), w32.WM_ACTIVATE, w32.WA_ACTIVE, 0);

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
            lpMsg.* = user32.makeMsg(user32.getGlobalHwnd(), w32.WM_ACTIVATEAPP, 1, 0); // TRUE = app is being activated
            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Returning WM_ACTIVATEAPP\n", .{});
                AA.sent = true;
            }
            return 1;
        }

        if (user32.pending_command) |cmd_id| {
            lpMsg.* = user32.commandMsg(cmd_id);

            if ((wRemoveMsg & w32.PM_REMOVE) != 0) {
                if (trace.enable_tracing) trace.print("USER32: PeekMessageA -> Returning WM_COMMAND({d})\n", .{cmd_id});
                user32.pending_command = null;
            }
            return 1;
        }

        if (user32.pending_messages_tail != user32.pending_messages_head) {
            lpMsg.* = user32.pending_messages[user32.pending_messages_tail];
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
                paint_proc = user32.getGlobalWndproc();
                if (paint_proc != 0) paint_infos = user32.snapshotAllWindowInfo();
            }
            // Return WM_PAINT for the main form
            lpMsg.* = user32.makeMsg(user32.getGlobalHwnd(), w32.WM_PAINT, 0, 0);
            return 1;
        }
    } // mutex released here

    // Dispatch the collected child WM_PAINTs with no message-queue lock held,
    // so a WndProc that posts or peeks re-enters freely (mirrors the modal
    // dialog loop in dialog.zig, which dispatches outside the lock).
    if (paint_infos) |*targets| {
        for (targets.entries[0..targets.count]) |*info| {
            if (info.hwnd != 0 and info.hwnd != user32.getGlobalHwnd() and !(info.template and info.proc == 0)) {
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
        lpMsg.* = timer.message();
        return 1;
    }

    // Multimedia timer callbacks fire directly from the timer thread
    // (with FS base save/restore for TEB access), so no dispatch here.

    // No messages — flush any pending screen updates
    renderer.flushScreenIfDirty();

    // Disable AV suppression once the message loop is idle (init complete)
    const k32_err = @import("../kernel32/error.zig");
    if (k32_err.clearAccessViolationSuppression()) {
        // Trigger a repaint now that initialization is complete
        user32.setNeedsPaint(true);
    }

    return 0; // No messages
}

/// TranslateMessage: converts WM_KEYDOWN/WM_SYSKEYDOWN into WM_CHAR/
/// WM_SYSCHAR using the current keyboard state (US layout).
pub fn TranslateMessage(lpMsg: ?*user32.MSG) callconv(w32cc.WINAPI) i32 {
    const msg = lpMsg orelse return 0;
    if (msg.message == w32.WM_KEYDOWN or msg.message == w32.WM_SYSKEYDOWN) {
        if (charFromVk(@intCast(msg.wParam & 0xFF))) |ch| {
            const char_msg = if (msg.message == w32.WM_SYSKEYDOWN) w32.WM_SYSCHAR else w32.WM_CHAR;
            user32.postMessageTo(@as(usize, msg.hwnd), char_msg, ch, @as(isize, @intCast(@as(i32, @bitCast(msg.lParam)))));
            return 1;
        }
    }
    return 0;
}

/// Map a virtual key code to the character it produces (US layout), honoring
/// the Shift state tracked in renderer.keyboard_state.
fn charFromVk(vk: u8) ?usize {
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
                            if (trace.enable_tracing) trace.print("USER32: Button hwnd={x} activated via key {x} -> WM_COMMAND({d}) to parent {x}\n", .{ hwnd, vk, @as(u32, @intCast(info.id)), info.parent });
                            notifyButtonParent(hwnd, info.id);
                            return 1;
                        }
                    }
                }
            }
        }

        if (user32.callTimerProc(msg.*)) return 0;

        // Look up per-hwnd WndProc first (for dialogs), then fall back to global
        const wndproc_addr = user32.windowProcOf(msg.hwnd);

        if (wndproc_addr != 0) {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(wndproc_addr, @as(usize, msg.hwnd), msg.message, msg.wParam, @as(isize, @intCast(@as(i32, @bitCast(msg.lParam)))), &err_flag);
        }
    }
    return 0;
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
        const epoch = user32.queue_event.epoch();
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
            lpMsg.* = user32.makeMsg(user32.getGlobalHwnd(), w32.WM_PAINT, 0, 0);
            return 1;
        }

        // Flush any pending screen updates while idle
        renderer.flushScreenIfDirty();
        // Due timers wake this through the dispatcher thread's post.
        waited_ns += user32.queue_event.wait(epoch, paint_interval_ns - waited_ns, idle_poll_ns);
    }
}

pub fn PostMessageA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: PostMessageA(hwnd={x}, Msg={x})\n", .{ hWnd, Msg });

    user32.postMessageTo(if (hWnd == 0) user32.getGlobalHwnd() else hWnd, Msg, wParam, lParam);
    return 1;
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
    // wndproc). RichEdit is an EDIT superset — same text machinery, plus the
    // RichEdit 2.0 EM_* messages (WM_USER + n, per the MSVC6 richedit.h).
    if (is_edit) {
        if (handleEditMsg(Msg, wParam, lParam, wide)) |r| return r;
    }

    // BUTTON class: checkbox/radio state (BM_*) and simulated clicks.
    var btn_cls_buf: [max_control_class_len]u8 = undefined;
    if (copyControlClass(hWnd, &btn_cls_buf)) |cls| {
        if (std.ascii.eqlIgnoreCase(cls, "Button")) {
            const bs = buttonStateAlloc(hWnd) orelse return 0;
            switch (Msg) {
                0x00F0 => return @intCast(bs.checked), // BM_GETCHECK
                0x00F1 => { // BM_SETCHECK
                    const want: u32 = if (wParam != 0) 1 else 0;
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
                0x00F5 => { // BM_CLICK: toggle auto checkboxes/radios, notify parent
                    const after = applyAutoButtonClickLocked(hWnd);
                    const bs_type = buttonTypeOf(hWnd);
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
        const wndproc = user32.getGlobalWndproc();
        if (wndproc != 0) {
            var err_flag: u32 = 0;
            return user32.callWndProcSafe(wndproc, hWnd, Msg, wParam, lParam, &err_flag);
        }
    }

    if (Msg == 0x000E) return getWindowText(hWnd, 0, 0, wide); // WM_GETTEXTLENGTH

    if (Msg == 0x00C5) { // EM_LIMITTEXT: 0 is no limit, but the text store has one
        var class_buf: [max_control_class_len]u8 = undefined;
        if (std.ascii.eqlIgnoreCase(copyControlClass(hWnd, &class_buf) orelse "", "Edit")) {
            renderer.setControlLimit(controlIdOf(hWnd), if (wParam == 0) 512 else @intCast(@min(wParam, 512)));
            return 1;
        }
    }

    // ListBox messages (LB_*)
    if (handleListBoxMsg(hWnd, Msg, wParam, lParam, wide)) |lb_result| {
        return lb_result;
    }

    // Common control messages — return sensible defaults
    return handleCommonControlMsg(hWnd, Msg, wParam, lParam);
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
        0x00B0 => { // EM_GETSEL: write (start, end) — wParam=start*, lParam=end*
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
        0x00C2 => { // EM_REPLACESEL: replace [sel_start, sel_end) (code points) with lParam string
            // Converted to the buffer's UTF-8 like WM_SETTEXT. The selection
            // indexes are code points, turned into byte offsets here and
            // never sliced as bytes.
            const str = user32.dupGuestText(runtime.gpa(), @bitCast(lParam), wide) orelse return 1;
            defer runtime.gpa().free(str);
            const s_cp = @max(user32.getEditSelStart(), 0);
            const e_cp = @min(@max(user32.getEditSelEnd(), s_cp), text_len);
            const head_len = text_utils.byteOffsetOfCodepoint(text, @intCast(s_cp));
            const tail_start = text_utils.byteOffsetOfCodepoint(text, @intCast(e_cp));
            const joined = std.mem.concat(runtime.gpa(), u8, &.{ text[0..head_len], str, text[tail_start..] }) catch return 1;
            defer runtime.gpa().free(joined);
            renderer.setEditTextFromSlice(joined);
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
            const selection = editRange(text, text_len, user32.getEditSelStart(), user32.getEditSelEnd());
            if (selection.len > 0) renderer.setClipboard(selection);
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
fn HwndTable(comptime T: type, comptime capacity: usize) type {
    return struct {
        entries: [capacity]T = undefined,
        count: usize = 0,

        fn find(self: *@This(), hwnd: usize) ?*T {
            for (self.entries[0..self.count]) |*entry| {
                if (entry.hwnd == hwnd) return entry;
            }
            return null;
        }

        /// A new entry starts from `T`'s field defaults.
        fn findOrAdd(self: *@This(), hwnd: usize) ?*T {
            if (self.find(hwnd)) |entry| return entry;
            if (self.count == capacity) return null;
            const entry = &self.entries[self.count];
            entry.* = .{ .hwnd = hwnd };
            self.count += 1;
            return entry;
        }

        fn remove(self: *@This(), hwnd: usize) void {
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

fn buttonStateOf(hwnd: usize) ?ButtonState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return (button_states.find(hwnd) orelse return null).*;
}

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
/// (for radios) sweep the group after releasing it — `uncheckRadioGroup`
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
/// the global WndProc) — used by BM_CLICK and the renderer click path.
fn notifyButtonParent(hwnd: usize, ctrl_id: i32) void {
    const parent = if (user32.snapshotWindowInfo(hwnd)) |info| info.parent else 0;
    const parent_proc = user32.windowProcOf(parent);
    if (parent_proc != 0) {
        var err_flag: u32 = 0;
        _ = user32.callWndProcSafe(parent_proc, parent, w32.WM_COMMAND, @as(usize, @intCast(ctrl_id)), @as(isize, @bitCast(hwnd)), &err_flag);
    }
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
fn frontendControl(id: u32, classes: []const []const u8) ?user32.WindowInfo {
    const all = user32.snapshotAllWindowInfo();
    const popup = user32.command_target.load(.acquire);
    for (all.entries[0..all.count]) |*entry| {
        if (@as(u32, @bitCast(entry.id)) != id or (popup != 0 and entry.parent != popup)) continue;
        var buf: [max_control_class_len]u8 = undefined;
        const class = copyControlClass(entry.hwnd, &buf) orelse continue;
        for (classes) |known| if (std.ascii.eqlIgnoreCase(class, known)) return entry.*;
    }
    return null;
}

/// Text the user typed in an edit control: the guest reads it back and hears
/// EN_CHANGE. A text over the store's size comes back to the page as kept.
pub fn setTypedText(ctrl_id: u32, text: []const u8) void {
    const control = frontendControl(ctrl_id, &.{"Edit"}) orelse return;
    user32.hwnd_texts.set(control.hwnd, text);
    var buf: [512]u8 = undefined;
    const kept = user32.hwnd_texts.copy(control.hwnd, &buf);
    if (kept.len < text.len) renderer.updateControlText(control.id, kept) else renderer.rememberControlText(control.id, kept);
    postNotification(&control, 0x0300); // EN_CHANGE
}

/// WM_COMMAND from a control to its parent. One that still waits is not posted
/// again: it tells the guest to look, and there is one state to see.
fn postNotification(control: *const user32.WindowInfo, code: usize) void {
    const id: usize = @as(u16, @truncate(@as(u32, @bitCast(control.ctrl_id))));
    user32.postMessageOnce(control.parent, w32.WM_COMMAND, code << 16 | id, @bitCast(control.hwnd));
}

pub fn isButton(hwnd: usize) bool {
    var cls_buf: [max_control_class_len]u8 = undefined;
    return std.ascii.eqlIgnoreCase(copyControlClass(hwnd, &cls_buf) orelse return false, "Button");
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
        return setButtonCheckedOf(entry.hwnd, checked);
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
};
var listbox_states: HwndTable(ListBoxState, 16) = .{};

/// Serializes `listbox_states`: web/FLTK click handlers mutate it while
/// guest threads read/write items, and an unlocked insert/swap-remove
/// tears or double-claims a slot. No guest callback runs under it.
var listbox_mutex: runtime.Mutex = .{};

fn listBoxStateOf(hwnd: usize) ?*ListBoxState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    return listbox_states.findOrAdd(hwnd);
}

/// Copies the selected item text out under `listbox_mutex` into `buf`:
/// the live item slice cannot escape the lock (items are rewritten in
/// place and the entry swap-removes on destroy).
pub fn copyListBoxSelectedText(hwnd: usize, buf: []u8) []const u8 {
    listbox_mutex.lock();
    defer listbox_mutex.unlock();
    const st = listbox_states.find(hwnd) orelse return "";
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
    if (dialog.controlIdFromHwnd(hWnd)) |id| return dialog.ctrl_texts.copy(id, buf);
    var cls_buf: [64]u8 = undefined;
    if (copyControlClass(hWnd, &cls_buf)) |cls| {
        if (std.ascii.eqlIgnoreCase(cls, "ListBox") or std.ascii.eqlIgnoreCase(cls, "ComboBox")) {
            return copyListBoxSelectedText(hWnd, buf);
        }
    }
    return user32.hwnd_texts.copy(hWnd, buf);
}

/// Push the current items of a listbox to the renderer (web/FLTK display).
fn notifyListboxItems(st: *const ListBoxState) void {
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
    if (st.cursor >= 0) renderer.setControlSelection(true, id, st.cursor); // New rows show none.
}

/// Shows the state of a control in a frontend that builds it anew.
pub fn showControlState(info: *const user32.WindowInfo) void {
    var buf: [512]u8 = undefined;
    renderer.updateControlText(info.id, user32.hwnd_texts.copy(info.hwnd, &buf));
    if (buttonChecked(info.hwnd)) |checked| renderer.updateControlChecked(info.id, checked != 0);
    if (listbox_states.find(info.hwnd)) |st| notifyListboxItems(st);
}

fn setCursor(st: *ListBoxState, index: i32) void {
    if (st.cursor == index) return;
    st.cursor = index;
    renderer.setControlSelection(true, controlIdOf(st.hwnd), index);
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

/// Longest item text a guest string can store: the slot in UTF-8 bytes.
const LbText = [MAX_LB_ITEM_LEN * 2]u8;

/// Stores an item's UTF-8 text, cut on a UTF-8 boundary to the slot.
fn listBoxStoreItem(st: *ListBoxState, idx: usize, text: []const u8) void {
    st.item_lens[idx] = @intCast(text_utils.copyCString(&st.items[idx], text));
}

fn listBoxAddString(st: *ListBoxState, idx: i32, text: []const u8) i32 {
    // Append (idx < 0, or at/past the end) needs a free slot; replacing an
    // existing slot does not, so check after resolving the index. A retry at
    // an existing index lands on the same bytes: no shift, no new row.
    const at: usize = if (idx < 0 or @as(usize, @intCast(idx)) >= st.count) st.count else @intCast(idx);
    if (at >= MAX_LB_ITEMS) return -1;
    listBoxStoreItem(st, at, text);
    if (at == st.count) st.count += 1;
    notifyListboxItems(st);
    return @intCast(at);
}

/// Text of a guest item struct (HDITEM, TVINSERTSTRUCT, LVITEM, TCITEM): the
/// string its `psz_off` field points at, or "" unless `mask_bit` marks that
/// field valid. These structs come from the ANSI messages; the wide ones have
/// their own numbers.
fn guestItemText(lParam: isize, mask_off: usize, mask_bit: u32, psz_off: usize, buf: *LbText) []const u8 {
    const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
    const mask = std.mem.readInt(u32, item[mask_off..][0..4], .little);
    const psz = std.mem.readInt(u32, item[psz_off..][0..4], .little);
    return if ((mask & mask_bit) != 0 and psz != 0) user32.guestText(psz, false, buf) else "";
}

const LVIS_SELECTED = 2;

/// Handle ListBox (LB_*) messages. Returns null if the message isn't LB_*.
fn handleListBoxMsg(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) ?isize {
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
    const is_common = is_tab or is_lv or is_tv or is_hdr;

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
            0x100C => { // LVM_GETNEXTITEM: after wParam, any item or by LVNI_FOCUSED | LVNI_SELECTED
                const next = w32val(wParam) + 1;
                if (lParam & 3 != 0) return if (st.cursor >= next) st.cursor else -1;
                return if (next < st.count) next else -1;
            },
            0x102B => { // LVM_SETITEMSTATE: LVITEM* state at +12, stateMask at +16; item -1 is all
                if (lParam == 0) return 0;
                const item = @as([*]const u8, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam)))));
                const index = w32val(wParam);
                if (index < -1 or index >= st.count) return 0;
                if (std.mem.readInt(u32, item[16..20], .little) & LVIS_SELECTED == 0) return 1;
                if (std.mem.readInt(u32, item[12..16], .little) & LVIS_SELECTED != 0) {
                    if (index >= 0) setCursor(st, index);
                } else if (index == -1 or index == st.cursor) setCursor(st, -1);
                return 1;
            },
            0x102C => return if (st.cursor >= 0 and st.cursor == w32val(wParam)) lParam & LVIS_SELECTED else 0, // LVM_GETITEMSTATE: lParam is the mask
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
    // What a failed request returns: FALSE from the common controls, LB_ERR or
    // CB_ERR (-1) from a list or combo box.
    const failed: isize = if (is_common) 0 else -1;
    var text_buf: LbText = undefined;
    switch (op) {
        0x0180 => return listBoxAddString(st, -1, user32.guestText(@bitCast(lParam), wide, &text_buf)), // LB_ADDSTRING
        0x0181 => return listBoxAddString(st, w32val(wParam), user32.guestText(@bitCast(lParam), wide, &text_buf)), // LB_INSERTSTRING
        // Indexed inserts: wParam is a natural key, so a retry/rerun at an
        // existing index replaces that item instead of stacking a duplicate,
        // and returns that index. An index at/past the end appends.
        0x01A5 => return if (lParam == 0) 0 else listBoxAddString(st, w32val(wParam), guestItemText(lParam, 0, 0x2, 8, &text_buf)), // HDM_INSERTITEMA: HDITEM*
        0x01A1 => return if (lParam == 0) -1 else listBoxAddString(st, w32val(wParam), guestItemText(lParam, 0, 0x1, 20, &text_buf)), // LVM_INSERTITEMA: LVITEM*
        0x01A0 => { // TCM_INSERTITEMA: TCITEM*. The first tab is the current one.
            if (lParam == 0) return -1;
            if (st.count == 0) st.cursor = 0;
            return listBoxAddString(st, w32val(wParam), guestItemText(lParam, 0, 0x1, 12, &text_buf));
        },
        0x01A4 => return if (lParam == 0) 0 else listBoxAddString(st, -1, guestItemText(lParam, 8, 0x1, 24, &text_buf)), // TVM_INSERTITEMA: TVINSERTSTRUCT*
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
                listBoxStoreItem(st, idx, user32.guestText(psz, false, &text_buf));
                notifyListboxItems(st);
            }
            return 1;
        },
        0x0182 => { // LB_DELETESTRING
            const idx: usize = @intCast(wParam);
            if (idx >= st.count) return failed;
            var i = idx;
            while (i + 1 < st.count) : (i += 1) {
                st.items[i] = st.items[i + 1];
                st.item_lens[i] = st.item_lens[i + 1];
            }
            st.count -= 1;
            // The selection follows its item, and goes with it in a list box.
            if (!is_common and st.cursor == @as(i32, @intCast(idx))) {
                st.cursor = -1;
            } else if (st.cursor > @as(i32, @intCast(idx)) or st.cursor >= @as(i32, @intCast(st.count))) st.cursor -= 1;
            notifyListboxItems(st);
            // TCM_DELETEITEM / LVM_DELETEITEM return TRUE (LB_DELETESTRING
            // returns the count).
            return if (is_common) @as(isize, 1) else @as(isize, st.count);
        },
        0x0184 => { // LB_RESETCONTENT
            st.count = 0;
            st.cursor = -1;
            notifyListboxItems(st);
            return 1;
        },
        0x0186 => { // LB_SETCURSEL
            const prev = st.cursor;
            const index = w32val(wParam);
            if (index < -1 or index >= @as(i32, @intCast(st.count))) {
                if (is_cb) setCursor(st, -1); // Only a combo box drops its selection.
                return -1;
            }
            setCursor(st, index);
            // TCM_SETCURSEL returns the previous tab, the others the new one.
            return if (is_tab) prev else index;
        },
        0x0188 => return st.cursor, // LB_GETCURSEL
        0x0189 => { // LB_GETTEXT / TCM_GETITEM / LVM_GETITEMTEXTA / TVM_GETITEMA
            var idx: usize = @intCast(wParam);
            var dst_addr: usize = @as(usize, @bitCast(lParam));
            if (is_common) {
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
            if (idx >= st.count or lParam == 0) return failed;
            // The store is UTF-8 and the guest sized its buffer from
            // LB_GETTEXTLEN, so the reply is converted to CP1252 or UTF-16
            // here, like WM_GETTEXT.
            const item = st.items[idx][0..st.item_lens[idx]];
            const n = copyTextToGuest(item, dst_addr, @intCast(item.len + 1), wide and !is_common);
            // TCM_GETITEM / LVM_GETITEMTEXT return 1 on success (LB_GETTEXT
            // returns the length).
            return if (is_common) @as(isize, 1) else @as(isize, n);
        },
        0x018A => { // LB_GETTEXTLEN
            const idx: usize = @intCast(wParam);
            if (idx >= st.count) return failed;
            // In the unit LB_GETTEXT copies: the stored UTF-8 length
            // overcounts every accented letter.
            const item = st.items[idx][0..st.item_lens[idx]];
            return if (wide) @intCast(text_utils.utf16Len(item)) else user32.ansiLen(item);
        },
        0x018B => return @intCast(st.count), // LB_GETCOUNT
        0x018C, 0x018F => { // LB_SELECTSTRING / LB_FINDSTRING: item starting with lParam; only the first selects it
            const prefix = user32.guestText(@bitCast(lParam), wide, &text_buf);
            // wParam is the item before the first one searched, -1 for the
            // whole list; the search wraps around to it.
            const first: usize = if (wParam < st.count) wParam + 1 else 0;
            for (0..st.count) |n| {
                const at = (first + n) % st.count;
                if (!listBoxStartsWith(st.items[at][0..st.item_lens[at]], prefix)) continue;
                if (op == 0x018C) setCursor(st, @intCast(at));
                return @intCast(at);
            }
            return failed;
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
    const parent_proc = user32.windowProcOf(parent);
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
        renderer.updateControlColor(id, color);
    }
    return color;
}

/// A row, tab or entry the user chose in the page: the guest reads it back and
/// hears LBN_SELCHANGE or CBN_SELCHANGE, a list box only with LBS_NOTIFY. The
/// common controls send a plain WM_COMMAND: WM_NOTIFY is not implemented.
pub fn setListboxCursor(ctrl_id: u32, index: i32) void {
    const boxes = [_][]const u8{ "ListBox", "ComboBox" };
    const common = [_][]const u8{ "SysTabControl32", "SysListView32", "SysTreeView32" };
    const box = frontendControl(ctrl_id, &boxes);
    const control = box orelse frontendControl(ctrl_id, &common) orelse return;
    const st = listBoxStateOf(control.hwnd) orelse return;
    if (index < 0 or index >= st.count) return;
    st.cursor = index;
    renderer.setControlSelection(false, control.id, index);
    if (box == null) return user32.postCommand(ctrl_id);
    const LBS_NOTIFY = 1;
    const is_combo = frontendControl(ctrl_id, boxes[1..]) != null;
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
    if (st.parts == 1) renderer.updateControlText(@intCast(hwnd), text) else renderer.setStatusBarText(part, text);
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
    const class = copyControlClass(hWnd, &class_buf);
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_statusbar32")) {
        return switch (Msg) {
            0x0401, 0x040B => setStatusText(hWnd, wParam, @bitCast(lParam), Msg == 0x040B), // SB_SETTEXTA/W
            0x0402, 0x040D => statusText(hWnd, wParam, @bitCast(lParam), Msg == 0x040D), // SB_GETTEXTA/W
            0x0403, 0x040C => statusText(hWnd, wParam, 0, Msg == 0x040C), // SB_GETTEXTLENGTHA/W
            0x0404 => blk: { // SB_SETPARTS: wParam = count, lParam = right edges
                if (wParam == 0 or wParam > StatusState.max_parts or lParam == 0) break :blk 0;
                const st = statusStateOf(hWnd) orelse break :blk 0;
                const edges: [*]align(1) const i32 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                @memcpy(st.edges[0..wParam], edges[0..wParam]);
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

    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_progress32")) {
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

    // UpDown control (msctls_updown32): UDM_* = WM_USER+101..115.
    if (class != null and std.ascii.eqlIgnoreCase(class.?, "msctls_updown32")) {
        const st = upDownStateOf(hWnd) orelse return 0;
        return switch (Msg) {
            0x0465 => { // UDM_SETRANGE: lParam = MAKELONG(upper, lower), signed
                setRange(hWnd, st, highShort(lParam), lowShort(lParam));
                return 0;
            },
            0x0466 => makeLong(st.max, st.min), // UDM_GETRANGE
            // UDM_SETPOS: lParam = MAKELONG(position, 0). The 16-bit forms
            // return the position in the low word; a high word is an error.
            0x0467 => setUpDownPos(hWnd, st, lowShort(lParam)) & 0xFFFF,
            0x0468 => st.pos & 0xFFFF, // UDM_GETPOS
            0x0469 => 0, // UDM_SETBUDDY
            0x046A => 0, // UDM_GETBUDDY
            0x046F => { // UDM_SETRANGE32: wParam = lo, lParam = hi
                setRange(hWnd, st, w32val(wParam), l32val(lParam));
                return 0;
            },
            0x0471 => setUpDownPos(hWnd, st, l32val(lParam)), // UDM_SETPOS32
            0x0472 => { // UDM_GETPOS32: lParam = BOOL* set on error
                if (lParam != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = 0;
                return st.pos;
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
                st.pos = l32val(lParam);
                renderer.updateControlValue(@intCast(hWnd), st.pos);
                return 1;
            },
            0x0406 => { // TBM_SETRANGE: lParam = MAKELPARAM(min, max), signed
                setRange(hWnd, st, lowShort(lParam), highShort(lParam));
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
            0x1001, 0x100D => { // MCM_GETCURSEL / MCM_GETTODAY: fill SYSTEMTIME at lParam
                if (lParam != 0) {
                    const st = dtpStateOf(hWnd) orelse return 0;
                    const dst: [*]u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    @memcpy(dst[0..16], @as(*const [16]u8, @ptrCast(st)));
                }
                return 1;
            },
            0x1002, 0x100C => { // MCM_SETCURSEL / MCM_SETTODAY: store SYSTEMTIME at lParam
                if (lParam != 0) {
                    const src: [*]const u8 = @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))));
                    const st = dtpStateOf(hWnd) orelse return 0;
                    if (!dtpSetSystemTime(st, src[0..16])) return 0;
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
            0x0406 => 0, // SB_GETPARTS: 0 parts
            0x040B => 1, // SB_SETTEXTW: TRUE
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
    {
        control_class_mutex.lock();
        defer control_class_mutex.unlock();
        control_classes.remove(hwnd);
    }
    {
        listbox_mutex.lock();
        defer listbox_mutex.unlock();
        listbox_states.remove(hwnd);
    }
    button_states.remove(hwnd);
    progress_states.remove(hwnd);
    if (status_states.find(hwnd)) |st| {
        for (1..StatusState.max_parts) |part| if (part < st.parts or part == 0xFF) status_texts.remove(statusTextKey(hwnd, part));
        status_states.remove(hwnd);
    }
    updown_states.remove(hwnd);
    dtp_states.remove(hwnd);
    tooltip_states.remove(hwnd);
}

const UpDownState = struct { hwnd: usize, pos: i32 = 0, min: i32 = 0, max: i32 = 100 };
var updown_states: HwndTable(UpDownState, 32) = .{};

/// Low 32 bits of a usize (wParam) reinterpreted as i32 — handles negative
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

fn setRange(hwnd: usize, st: anytype, min: i32, max: i32) void {
    st.min = min;
    st.max = max;
    renderer.updateControlRange(@intCast(hwnd), min, max);
}

/// Moves an up-down control inside its range and returns the old position.
/// A maximum below the minimum is a valid range that counts the other way.
fn setUpDownPos(hwnd: usize, st: *UpDownState, pos: i32) i32 {
    defer renderer.updateControlValue(@intCast(hwnd), st.pos);
    defer st.pos = std.math.clamp(pos, @min(st.min, st.max), @max(st.min, st.max));
    return st.pos;
}

/// Moves a progress bar inside its range and returns the old position.
fn setProgress(hwnd: usize, st: *ProgressState, pos: i32) i32 {
    defer renderer.updateControlValue(@intCast(hwnd), st.pos);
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

fn upDownStateOf(hwnd: usize) ?*UpDownState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    return updown_states.findOrAdd(hwnd);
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
var dtp_states: HwndTable(struct { hwnd: usize, time: DtpState = .{} }, 16) = .{};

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

fn dtpStateOf(hwnd: usize) ?*DtpState {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    if (dtp_states.find(hwnd)) |entry| return &entry.time;
    const entry = dtp_states.findOrAdd(hwnd) orelse return null;
    // A freshly created control shows today's date on the UTC guest
    // clock, not a fixed 2000-01-01 epoch (see kernel32/time.zig).
    kernel32_time.GetLocalTime(@intFromPtr(&entry.time));
    return &entry.time;
}

// --- Tooltip text store (TTM_ADDTOOL captures the tip text per hwnd) ---
const TooltipState = struct { hwnd: usize, text: [256]u8 = undefined, len: u16 = 0 };
var tooltip_states: HwndTable(TooltipState, 16) = .{};

fn setTooltipText(hwnd: usize, text: []const u8) void {
    control_state_mutex.lock();
    defer control_state_mutex.unlock();
    const e = tooltip_states.findOrAdd(hwnd) orelse return;
    e.len = @intCast(text_utils.copyCString(&e.text, text));
}

/// SendMessageTimeoutA/W — SendMessage with a time limit. The limit never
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

/// WaitMessage — blocks until the queue holds something or one frame passes.
/// Real Windows has no time limit. Here the guest's next PeekMessage also
/// flushes what its other threads drew, which wakes nobody.
pub fn WaitMessage() callconv(w32cc.WINAPI) i32 {
    var seen = user32.queue_event.epoch();
    // A stale epoch returns at once, yet still charges a virtual clock.
    if (queuedInput() != 0) seen -%= 1;
    _ = user32.queue_event.wait(seen, paint_interval_ns, 10 * std.time.ns_per_ms);
    return 1; // TRUE = success
}

/// QS_* kinds of the input a PeekMessage would return now.
fn queuedInput() u32 {
    const QS_KEY: u32 = 0x0001;
    const QS_MOUSEMOVE: u32 = 0x0002;
    const QS_MOUSEBUTTON: u32 = 0x0004;
    const QS_POSTMESSAGE: u32 = 0x0008 | 0x0100; // and QS_ALLPOSTMESSAGE
    const QS_TIMER: u32 = 0x0010;
    const QS_PAINT: u32 = 0x0020;
    var kinds: u32 = 0;
    if (user32.getNeedsPaint()) kinds |= QS_PAINT;
    if (@import("input.zig").peekDueTimer(runtime.monoMilliTimestamp()) != null) kinds |= QS_TIMER;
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
    const poll_handles = !user32.WakeEvent.has_futex or for (handles[0..nCount]) |h| {
        if (@import("../kernel32/process.zig").exitNeedsPolling(h)) break true;
    } else false;
    while (true) {
        const epoch = user32.queue_event.epoch();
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
        if (nCount != 0 and !poll_handles) {
            if (!runtime.advanceVirtualClock(std.time.ns_per_ms))
                runtime.object_signaled.park(seen, if (dwMilliseconds == INFINITE) null else left_ms * std.time.ns_per_ms);
            continue;
        }
        const poll_ms: u64 = @min(@as(u64, if (nCount != 0) 1 else 10), left_ms);
        const limit_ms: ?u64 = if (nCount != 0) poll_ms else if (dwMilliseconds == INFINITE) null else left_ms;
        _ = user32.queue_event.wait(
            epoch,
            if (limit_ms) |ms| ms * std.time.ns_per_ms else null,
            poll_ms * std.time.ns_per_ms,
        );
    }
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
    const st = listbox_states.find(hwnd).?;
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
    const st = listbox_states.find(hwnd).?;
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
    const st = listbox_states.find(hwnd).?;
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
    const st = listbox_states.find(hwnd).?;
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
    // A prefix that is not a prefix still misses: LB_ERR.
    const miss = "caf\xE9z\x00";
    const lp_miss = @as(isize, @bitCast(@intFromPtr(miss.ptr)));
    const found = SendMessageA(hwnd, 0x018F, 0xFFFFFFFF, lp_miss);
    try testing.expectEqual(@as(isize, -1), found);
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
    const st = listbox_states.find(hwnd).?;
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
    const styles = [_]i32{ 3, 0x20009, 9, 0x20009, 9 };
    const first: usize = 0xB100;
    for (styles, 0..) |style, i| {
        user32.updateWindowInfo(first + i, .style, style);
        user32.updateWindowInfo(first + i, .id, @intCast(500 + i));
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
    try testing.expect(setButtonCheckedById(503, 1));
    try testing.expectEqual([5]isize{ 0, 0, 1, 1, 0 }, [5]isize{ checked(0), checked(1), checked(2), checked(3), checked(4) });
    try testing.expectEqual(@as(?u32, null), getButtonCheckedById(999));
}

test "tree items append and read back through their own struct layout" {
    const hwnd: usize = 0xB200;
    setControlClass(hwnd, "SysTreeView32");
    defer releaseControlState(hwnd);
    if (@intFromPtr("root") > 0xFFFF_FFFF) return error.SkipZigTest; // The struct holds a 32-bit pointer.
    var insert = [_]u32{ 0, 0, 1, 0, 0, 0, @truncate(@intFromPtr("root")), 0, 0, 0, 0, 0 };
    for (0..2) |i| try testing.expectEqual(@as(isize, @intCast(i)), SendMessageA(hwnd, 0x1100, 0, @bitCast(@intFromPtr(&insert))));
    try testing.expectEqual(@as(isize, 0), SendMessageA(hwnd, 0x1100, 0, 0));
    try testing.expectEqual(@as(isize, 2), SendMessageA(hwnd, 0x1105, 0, 0)); // TVM_GETCOUNT
}

test "WakeEvent: a wake after the epoch reading ends the wait" {
    var event: user32.WakeEvent = .{};
    // Woken before the sleep starts: an unbounded wait must not block.
    const seen = event.epoch();
    event.wake();
    _ = event.wait(seen, null, 1);

    // Woken from another thread while (or before) this one sleeps.
    const waker = try std.Thread.spawn(.{}, user32.WakeEvent.wake, .{&event});
    defer waker.join();
    const before = event.epoch();
    while (event.epoch() == seen +% 1) _ = event.wait(before, null, std.time.ns_per_ms);
    try testing.expectEqual(seen +% 2, event.epoch());
}

test "WakeEvent: a virtual clock is charged the poll and never the limit" {
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    var event: user32.WakeEvent = .{};
    try testing.expectEqual(@as(u64, 5), event.wait(event.epoch(), null, 5));
    try testing.expectEqual(@as(u64, 5), event.wait(event.epoch() -% 1, 99, 5));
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
    var long: [600]u8 = @splat('\n');
    setTypedText(602, &long);
    try testing.expectEqual(@as(isize, 512), SendMessageA(edit, 0x000E, 0, 0)); // WM_GETTEXTLENGTH
    try testing.expectEqual(@as(usize, 512), std.mem.count(u8, renderer.cached_control_text_updates.items[renderer.cached_control_text_updates.items.len - 1], "\\n"));

    const at = user32.pending_messages_tail;
    try testing.expectEqual((at + 2) % user32.pending_messages.len, user32.pending_messages_head);
    for ([_]usize{ 1 << 16 | 601, 0x0300 << 16 | 602 }, [_]usize{ combo, edit }, 0..) |wparam, control, i| {
        const msg = user32.pending_messages[(at + i) % user32.pending_messages.len];
        try testing.expectEqual([4]usize{ parent, w32.WM_COMMAND, wparam, control }, [4]usize{ msg.hwnd, msg.message, msg.wParam, @intCast(msg.lParam) });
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

test "list view items are selected and found by their state" {
    const hwnd: usize = 0xB280;
    setControlClass(hwnd, "SysListView32");
    defer releaseControlState(hwnd);
    const st = listBoxStateOf(hwnd).?;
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
