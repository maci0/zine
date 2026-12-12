const std = @import("std");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const runtime_mod = @import("../../runtime.zig");
const log = @import("../../log.zig");

const DIALOG_HWND: usize = 0x00000456;

// --- Modal dialog state ---
// Written by the guest thread (DialogBoxParamA loop, EndDialog) and read by
// the web-UI thread's cancel handler, so flags/results are atomic and the
// result is stored before the dismissed flag that publishes it.
pub var modal_dialog_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var modal_dialog_result: std.atomic.Value(isize) = std.atomic.Value(isize).init(0);
var modal_dialog_dismissed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var modal_dlgproc: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

pub fn MessageBoxA(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    // The guest hands over CP1252 bytes; the renderer and the web UI take UTF-8.
    var caption_buf: [256]u8 = undefined;
    var text_buf: [2048]u8 = undefined;
    const caption = if (lpCaption != 0) ansi.toUtf8(trace.c_span(lpCaption), &caption_buf) else "(null)";
    const text = if (lpText != 0) ansi.toUtf8(trace.c_span(lpText), &text_buf) else "(null)";

    if (trace.enable_tracing) trace.print("USER32: MessageBoxA(caption='{s}', text='{s}')\n", .{ caption, text });

    return renderer.showMessageBoxTyped(caption, text, uType);
}

pub fn DialogBoxParamA(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    _ = hWndParent;
    if (trace.enable_tracing) trace.print("USER32: DialogBoxParamA(template={x}, dlgproc={x})\n", .{ lpTemplateName, lpDialogFunc });

    var hInst = hInstance;
    if (hInst == 0) hInst = @import("../kernel32/state.zig").main_module_handle;

    const mod = @import("../kernel32.zig").moduleForInstance(hInst);

    if (lpTemplateName < 0x10000) {
        var pushed = false;

        if (mod) |m| {
            const dialog_parser = @import("../../loader/dialog_parser.zig");
            if (dialog_parser.parseDialogResource(m.allocator, m, @as(u32, @intCast(lpTemplateName))) catch |err| blk: {
                log.warn("DialogBoxParamA: parsing dialog resource {d} failed: {t} (showing stub message)", .{ lpTemplateName, err });
                break :blk null;
            }) |json_str| {
                renderer.showDialog(json_str);
                m.allocator.free(json_str);
                pushed = true;
            }
        }

        if (!pushed) {
            renderer.showMessageBox("About", "Windows application running via Zine\n\n(DialogBoxParamA stub)");
        }

        // Set up modal state BEFORE calling DlgProc (EndDialog may be called from within)
        modal_dialog_result.store(0, .release);
        modal_dialog_dismissed.store(false, .release);
        modal_dialog_active.store(true, .release);
        modal_dlgproc.store(lpDialogFunc, .release);

        // Install cancel_dialog handler for browser close button
        const prev_cancel = renderer.on_cancel_dialog;
        renderer.on_cancel_dialog = &handleModalCancel;
        defer renderer.on_cancel_dialog = prev_cancel;

        if (lpDialogFunc != 0) {
            if (trace.enable_tracing) trace.print("USER32: Calling DlgProc with WM_INITDIALOG\n", .{});
            var err_flag: u32 = 0;
            _ = user32.callWndProcSafe(lpDialogFunc, DIALOG_HWND, 0x0110, DIALOG_HWND, dwInitParam, &err_flag);
            if (err_flag != 0 and trace.enable_tracing) {
                trace.print("USER32: DlgProc WM_INITDIALOG threw exception\n", .{});
            }
        }

        // Modal message loop — block until EndDialog is called
        modalMessageLoop(lpDialogFunc);

        const result = modal_dialog_result.load(.acquire);
        modal_dialog_active.store(false, .release);
        modal_dlgproc.store(0, .release);

        // Close the dialog on the frontend
        renderer.closeDialog();

        if (trace.enable_tracing) trace.print("USER32: DialogBoxParamA returning {d}\n", .{result});
        return result;
    }

    return 1; // IDOK
}

/// Modal message loop: processes messages and routes WM_COMMAND to the DlgProc.
/// Blocks until EndDialog sets modal_dialog_dismissed.
fn modalMessageLoop(dlgproc: usize) void {
    while (!modal_dialog_dismissed.load(.acquire)) {
        var got_message = false;

        // Check for pending command (WM_COMMAND from WebSocket/menu)
        var cmd_to_dispatch: ?u32 = null;
        {
            user32.pending_command_mutex.lock();
            defer user32.pending_command_mutex.unlock();

            if (user32.pending_command) |cmd_id| {
                user32.pending_command = null;
                cmd_to_dispatch = cmd_id;
                got_message = true;
            }
        }

        // Dispatch WM_COMMAND outside the mutex (DlgProc may re-enter message APIs)
        if (cmd_to_dispatch) |cmd_id| {
            if (trace.enable_tracing) trace.print("USER32: Modal dialog dispatching WM_COMMAND({d}) to DlgProc\n", .{cmd_id});
            if (dlgproc != 0) {
                var err_flag: u32 = 0;
                _ = user32.callWndProcSafe(dlgproc, DIALOG_HWND, w32.WM_COMMAND, cmd_id, 0, &err_flag);
            }
        }

        // Check for queued messages (keyboard, WM_CLOSE, etc.)
        var queued_msg: ?user32.MSG = null;
        {
            user32.pending_command_mutex.lock();
            defer user32.pending_command_mutex.unlock();

            if (user32.pending_messages_tail != user32.pending_messages_head) {
                queued_msg = user32.pending_messages[user32.pending_messages_tail];
                user32.pending_messages_tail = (user32.pending_messages_tail + 1) % user32.pending_messages.len;
                got_message = true;
            }
        }

        // Dispatch queued message outside the mutex
        if (queued_msg) |msg| {
            // WM_QUIT should break the modal loop
            if (msg.message == w32.WM_QUIT) {
                modal_dialog_result.store(0, .release);
                modal_dialog_dismissed.store(true, .release);
                break;
            }

            // Dialog-manager keyboard: Tab/Enter/Escape handled like
            // IsDialogMessage does for modeless dialogs.
            if (msg.message == 0x0100 or msg.message == 0x0104) { // WM_KEYDOWN / WM_SYSKEYDOWN
                const vk = msg.wParam & 0xFF;
                const handled = switch (vk) {
                    0x09 => blk: { // VK_TAB
                        const shift_val = blk2: {
                            renderer.input_mutex.lock();
                            defer renderer.input_mutex.unlock();
                            break :blk2 (renderer.keyboard_state[0x10] & 0x80) != 0;
                        };
                        const shift = shift_val;
                        const next = nextTabStop(DIALOG_HWND, user32.getFocusedHwnd(), shift);
                        if (next != user32.getFocusedHwnd()) {
                            _ = @import("window.zig").stub_SetFocus(next);
                        }
                        break :blk true;
                    },
                    0x0D => blk: { // VK_RETURN
                        const def_btn = findDefaultButton(DIALOG_HWND);
                        if (def_btn != 0) {
                            const id = if (user32.snapshotWindowInfo(def_btn)) |info| @as(u32, @intCast(info.id)) else 1;
                            sendDialogCommand(DIALOG_HWND, id);
                        }
                        break :blk true;
                    },
                    0x1B => blk: { // VK_ESCAPE
                        sendDialogCommand(DIALOG_HWND, DLGKB_IDCANCEL);
                        break :blk true;
                    },
                    else => false,
                };
                if (handled) continue;
            }

            if (dlgproc != 0) {
                var err_flag: u32 = 0;
                _ = user32.callWndProcSafe(dlgproc, DIALOG_HWND, msg.message, msg.wParam, @as(isize, @intCast(msg.lParam)), &err_flag);
            }
        }

        if (!got_message) {
            // Avoid busy-waiting; the wait is simulated time under a virtual
            // clock, so a modal dialog advances the guest's timeline the same
            // way on every replay.
            @import("../../runtime.zig").pauseOrAdvance(1 * std.time.ns_per_ms);
        }
    }
}

/// Handler for browser dialog close button during modal dialog
fn handleModalCancel() void {
    if (modal_dialog_active.load(.acquire)) {
        modal_dialog_result.store(0, .release);
        modal_dialog_dismissed.store(true, .release); // IDCANCEL equivalent
    }
}

pub fn EndDialog(hDlg: usize, nResult: isize) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (trace.enable_tracing) trace.print("USER32: EndDialog(result={d})\n", .{nResult});

    if (modal_dialog_active.load(.acquire)) {
        modal_dialog_result.store(nResult, .release);
        modal_dialog_dismissed.store(true, .release);
    }
    return 1;
}

pub fn GetDlgItem(hDlg: usize, nIDDlgItem: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: GetDlgItem(id={d})\n", .{nIDDlgItem});
    // Return a deterministic HWND for the child control based on the parent dialog and child ID
    // This allows subclassing child controls without subclassing the main dialog!
    return (hDlg << 8) ^ @as(usize, @bitCast(@as(isize, nIDDlgItem)));
}

// --- Dialog control text store (guest-visible state) ---
// SetDlgItemTextA/W and SetDlgItemInt write here; GetDlgItemTextA/W and
// GetDlgItemInt read it back, matching real Win32 where the control owns its
// text. Keyed by control id (the same id renderer.updateControlText uses).
const CtrlText = struct { id: i32, text: [512]u8, len: u16 };
var ctrl_texts: [64]CtrlText = undefined;
var ctrl_text_count: usize = 0;
/// Serializes the dialog control text store: guest threads write it via
/// SetDlgItemText while the web/FLTK thread reads it back via
/// GetWindowText/GetDlgItemText, and an unlocked insert/overwrite tears
/// the 512-byte entry or publishes its count before writing the slot.
/// Held only across the scan/copy; `copyCtrlText` copies out under it.
var ctrl_text_mutex: runtime_mod.Mutex = .{};

fn setCtrlText(id: i32, text: []const u8) void {
    ctrl_text_mutex.lock();
    defer ctrl_text_mutex.unlock();
    for (ctrl_texts[0..ctrl_text_count]) |*e| {
        if (e.id == id) {
            const n = text_utils.truncateUtf8(text, e.text.len);
            @memcpy(e.text[0..n.len], n);
            e.len = @intCast(n.len);
            return;
        }
    }
    if (ctrl_text_count < ctrl_texts.len) {
        const e = &ctrl_texts[ctrl_text_count];
        e.id = id;
        const n = text_utils.truncateUtf8(text, e.text.len);
        @memcpy(e.text[0..n.len], n);
        e.len = @intCast(n.len);
        ctrl_text_count += 1;
    }
}

/// Copies the entry out under `ctrl_text_mutex` into `buf`; no live slice
/// escapes the lock (a concurrent `setCtrlText` overwrites in place).
pub fn copyCtrlText(id: i32, buf: []u8) []const u8 {
    ctrl_text_mutex.lock();
    defer ctrl_text_mutex.unlock();
    var i: usize = ctrl_text_count;
    while (i > 0) {
        i -= 1;
        const e = &ctrl_texts[i];
        if (e.id == id) {
            // The store holds UTF-8; a byte cut could split a sequence and
            // hand the half-character to the ANSI/Wide conversions below.
            const n = text_utils.truncateUtf8(e.text[0..e.len], @min(@as(usize, e.len), buf.len)).len;
            @memcpy(buf[0..n], e.text[0..n]);
            return buf[0..n];
        }
    }
    return "";
}

pub fn SetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    var buf: [512]u8 = undefined;
    const text = if (lpString != 0) ansi.toUtf8(trace.c_span(lpString), &buf) else "";
    if (trace.enable_tracing) {
        trace.print("USER32: SetDlgItemTextA(id={d}, text='{s}')\n", .{ nIDDlgItem, text });
    }
    setCtrlText(nIDDlgItem, text);
    renderer.updateControlText(nIDDlgItem, text);
    return 1;
}

pub fn SetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    const text = if (lpString != 0) trace.c_span_w(lpString) else &[_]u16{};
    var buf: [512]u8 = undefined;
    const converted = text_utils.wideToUtf8(text, &buf);
    if (trace.enable_tracing) {
        trace.print("USER32: SetDlgItemTextW(id={d}, text='{s}')\n", .{ nIDDlgItem, converted });
    }
    setCtrlText(nIDDlgItem, converted);
    renderer.updateControlText(nIDDlgItem, converted);
    return 1;
}

pub fn GetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    // The store holds UTF-8 (either the CP1252 text SetDlgItemTextA decoded, or
    // the UTF-16 of SetDlgItemTextW); the caller asked for ANSI bytes.
    var text_buf: [512]u8 = undefined;
    const text = copyCtrlText(nIDDlgItem, &text_buf);
    var buf: [512]u8 = undefined;
    const converted = ansi.fromUtf8(text, &buf);
    if (lpString != 0 and cchMax > 0) {
        const dst: [*]u8 = @ptrFromInt(trace.addr(lpString));
        const n = @min(converted.len, @as(usize, @intCast(cchMax)) - 1);
        @memcpy(dst[0..n], converted[0..n]);
        dst[n] = 0;
        return @intCast(n);
    }
    return 0;
}

pub fn GetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    var text_buf: [512]u8 = undefined;
    const text = copyCtrlText(nIDDlgItem, &text_buf);
    if (lpString != 0 and cchMax > 0) {
        const dst: [*]u16 = @ptrFromInt(trace.addr(lpString));
        // One code unit is reserved for the terminator.
        const pos = text_utils.utf8ToWide(text, dst[0 .. @as(usize, @intCast(cchMax)) - 1]);
        dst[pos] = 0;
        return @intCast(pos);
    }
    return 0;
}

pub fn stub_SendDlgItemMessageA(hDlg: usize, nIDDlgItem: i32, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    _ = hDlg;
    _ = wParam;
    _ = lParam;
    if (trace.enable_tracing) trace.print("USER32: SendDlgItemMessageA(id={d}, msg={x})\n", .{ nIDDlgItem, Msg });
    if (Msg == 0x0172) {
        if (trace.enable_tracing) trace.print("  -> STM_SETIMAGE (bitmap handle)\n", .{});
    }
    return 0;
}

/// Check or uncheck a dialog button (BST_CHECKED = 1, BST_UNCHECKED = 0,
/// BST_INDETERMINATE = 2, as CheckDlgButton's uCheck). Returns nonzero on
/// success; real Win32 returns 0 only when the control does not exist.
pub fn stub_CheckDlgButton(hDlg: usize, nIDButton: i32, uCheck: u32) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (trace.enable_tracing) trace.print("USER32: CheckDlgButton(id={d}, check={d})\n", .{ nIDButton, uCheck });
    if (!@import("message.zig").setButtonCheckedById(nIDButton, uCheck)) return 0;
    renderer.updateControlChecked(nIDButton, uCheck != 0);
    return 1;
}

pub fn stub_CheckRadioButton(hDlg: usize, nIDFirstButton: i32, nIDLastButton: i32, nIDCheckButton: i32) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (trace.enable_tracing) trace.print("USER32: CheckRadioButton(first={d}, last={d}, check={d})\n", .{ nIDFirstButton, nIDLastButton, nIDCheckButton });
    var any = false;
    var id = nIDFirstButton;
    while (id <= nIDLastButton) : (id += 1) {
        const is_check = id == nIDCheckButton;
        if (@import("message.zig").setButtonCheckedById(id, if (is_check) 1 else 0)) {
            any = true;
            renderer.updateControlChecked(id, is_check);
        }
    }
    return if (any) 1 else 0;
}

/// BST_CHECKED (1) / BST_UNCHECKED (0) / BST_INDETERMINATE (2) for a dialog
/// button; 0 when the control does not exist.
pub fn stub_IsDlgButtonChecked(hDlg: usize, nIDButton: i32) callconv(w32cc.WINAPI) u32 {
    _ = hDlg;
    return @import("message.zig").getButtonCheckedById(nIDButton) orelse 0;
}

pub fn GetDlgItemInt(hDlg: usize, nIDDlgItem: i32, lpTranslated: usize, bSigned: i32) callconv(w32cc.WINAPI) u32 {
    _ = hDlg;
    var text_buf: [512]u8 = undefined;
    const text = copyCtrlText(nIDDlgItem, &text_buf);
    var i: usize = 0;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    var neg = false;
    if (i < text.len and (text[i] == '-' or text[i] == '+')) {
        neg = (text[i] == '-');
        i += 1;
    }
    var value: u32 = 0;
    var overflow = false;
    const start = i;
    while (i < text.len and text[i] >= '0' and text[i] <= '9') {
        const digit: u32 = text[i] - '0';
        // Saturate like the CRT parsers: wrapping "4294967296" to 0 while
        // reporting translated=1 hands the guest a successful parse of a
        // value nobody typed.
        if (!overflow) {
            if (value > (std.math.maxInt(u32) - digit) / 10) {
                overflow = true;
                value = std.math.maxInt(u32);
            } else {
                value = value * 10 + digit;
            }
        }
        i += 1;
    }
    const ok = i > start and !overflow;
    if (lpTranslated != 0) {
        @as(*i32, @ptrFromInt(trace.addr(lpTranslated))).* = if (ok) 1 else 0;
    }
    if (!ok) return 0;
    if (bSigned != 0 and neg) return 0 -% value;
    return value;
}

var next_dialog_hwnd: usize = DIALOG_HWND;

pub fn CreateDialogParamA(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: usize) callconv(w32cc.WINAPI) usize {
    _ = hWndParent;

    const dialog_hwnd = @atomicRmw(usize, &next_dialog_hwnd, .Add, 1, .monotonic);

    if (trace.enable_tracing) trace.print("USER32: CreateDialogParamA(dlgproc={x}, template={x}) -> hwnd={x}\n", .{ lpDialogFunc, lpTemplateName, dialog_hwnd });

    // Store the DlgProc for this dialog hwnd so DispatchMessage can find it
    user32.setWndProc(dialog_hwnd, lpDialogFunc);

    // Set as the global hwnd only for the first (main) dialog
    if (dialog_hwnd == DIALOG_HWND) {
        user32.setGlobalHwnd(DIALOG_HWND);
    }

    // Try to parse the dialog template and render controls in-place
    if (lpTemplateName < 0x10000) {
        var hInst = hInstance;
        if (hInst == 0) hInst = @import("../kernel32/state.zig").main_module_handle;

        if (trace.enable_tracing) trace.print("  dialog: hInst={x}, looking for module...\n", .{hInst});

        const mod = @import("../kernel32.zig").moduleForInstance(hInst);

        if (mod) |m| {
            if (trace.enable_tracing) trace.print("  dialog: found module, parsing resource {d}...\n", .{@as(u32, @intCast(lpTemplateName))});
            const dialog_parser = @import("../../loader/dialog_parser.zig");
            if (dialog_parser.parseDialogResource(m.allocator, m, @as(u32, @intCast(lpTemplateName))) catch |err| blk: {
                log.warn("CreateDialogParamA: parsing dialog resource {d} failed: {t} (no controls shown)", .{ lpTemplateName, err });
                break :blk null;
            }) |json_str| {
                if (trace.enable_tracing) trace.print("  dialog: parsed {d} bytes JSON\n", .{json_str.len});
                // Every dialog renders its controls; a second dialog's
                // controls replace the cache like the main dialog's do.
                renderer.showControls(json_str);
                m.allocator.free(json_str);
            } else {
                if (trace.enable_tracing) trace.print("  dialog: parseDialogResource returned null\n", .{});
            }
        } else {
            if (trace.enable_tracing) trace.print("  dialog: module NOT found for hInst={x}\n", .{hInst});
        }
    }

    // Call WM_INITDIALOG
    if (lpDialogFunc != 0) {
        var err_flag: u32 = 0;
        _ = user32.callWndProcSafe(lpDialogFunc, dialog_hwnd, 0x0110, 0, @bitCast(dwInitParam), &err_flag);
    }

    // Real dialogs focus the first WS_TABSTOP control. This gives
    // IsDialogMessage a starting point for Tab navigation.
    {
        const first = nextTabStop(dialog_hwnd, 0, false);
        if (first != 0) {
            user32.setFocusedHwnd(first);
            if (trace.enable_tracing) trace.print("USER32: CreateDialogParamA initial focus={x}\n", .{first});
        }
    }

    return dialog_hwnd;
}

pub fn SetDlgItemInt(hDlg: usize, nIDDlgItem: i32, uValue: u32, bSigned: i32) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (trace.enable_tracing) trace.print("USER32: SetDlgItemInt(id={d}, val={d})\n", .{ nIDDlgItem, uValue });
    // Format as a decimal string (signed when bSigned, else unsigned) and push
    // it through the same text path so GetDlgItemInt round-trips and the UI
    // shows the value.
    var buf: [16]u8 = undefined;
    var text: []const u8 = undefined;
    if (bSigned != 0 and (@as(i32, @bitCast(uValue)) < 0)) {
        text = std.mem.print(&buf, "{d}", .{@as(i32, @bitCast(uValue))}) catch buf[0..0];
    } else {
        text = std.mem.print(&buf, "{d}", .{uValue}) catch buf[0..0];
    }
    setCtrlText(nIDDlgItem, text);
    renderer.updateControlText(nIDDlgItem, text);
    return 1;
}

pub fn MessageBoxW(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: MessageBoxW\n", .{});
    // Convert wide (UTF-16LE) strings to UTF-8 for the renderer. The old
    // @truncate-per-wchar approach garbled any non-ASCII text.
    if (lpCaption != 0 and lpText != 0) {
        const caption_w = trace.c_span_w(lpCaption);
        const text_w = trace.c_span_w(lpText);
        var caption_buf: [256]u8 = undefined;
        var text_buf: [2048]u8 = undefined;
        const caption = text_utils.wideToUtf8(caption_w, &caption_buf);
        const body = text_utils.wideToUtf8(text_w, &text_buf);
        return renderer.showMessageBoxTyped(caption, body, uType);
    }
    return renderer.messageBoxDefault(uType);
}

// Dialog utility

/// Sends WM_COMMAND to a dialog's DlgProc (the per-hwnd WndProc registered by
/// CreateDialogParamA/DialogBoxParamA). wParam = control id (low word), like
/// the existing modal-command dispatch path. Falls back to the modal DlgProc
/// (DialogBoxParamA doesn't register a per-hwnd WndProc).
fn sendDialogCommand(hDlg: usize, ctrl_id: u32) void {
    const proc_addr = user32.getWndProc(hDlg) orelse modal_dlgproc.load(.acquire);
    if (proc_addr == 0) return;
    var err_flag: u32 = 0;
    if (trace.enable_tracing) trace.print("USER32: IsDialogMessage -> WM_COMMAND({d}) to dialog {x}\n", .{ ctrl_id, hDlg });
    _ = user32.callWndProcSafe(proc_addr, hDlg, w32.WM_COMMAND, ctrl_id, 0, &err_flag);
}

const DLGKB_WS_TABSTOP: u32 = 0x00010000;
const DLGKB_WS_VISIBLE: u32 = 0x10000000;
const DLGKB_BS_DEFPUSHBUTTON: u32 = 0x00000001;
const DLGKB_IDCANCEL: u32 = 2;
const DLGKB_VK_TAB: u32 = 0x09;
const DLGKB_VK_RETURN: u32 = 0x0D;
const DLGKB_VK_ESCAPE: u32 = 0x1B;
const DLGKB_WM_KEYDOWN: u32 = 0x0100;
const DLGKB_WM_SYSKEYDOWN: u32 = 0x0104;

/// Collect the dialog's child controls (hwnd + style + id) from the window
/// table. Returns the number found.
fn dialogChildren(hDlg: usize, out_hwnds: []usize, out_styles: []u32) usize {
    var n: usize = 0;
    const all_infos = user32.snapshotAllWindowInfo();
    for (all_infos.entries[0..all_infos.count]) |*entry| {
        if (entry.parent != hDlg) continue;
        if (n < out_hwnds.len) {
            out_hwnds[n] = entry.hwnd;
            out_styles[n] = @bitCast(entry.style);
            n += 1;
        }
    }
    return n;
}

/// Find the next (or previous, for Shift+Tab) control with WS_TABSTOP after
/// `from_hwnd`. If `from_hwnd` isn't a child, starts from the first tabstop
/// (forward) or the last one (backward). Returns the control hwnd, or
/// `from_hwnd` if none.
fn nextTabStop(hDlg: usize, from_hwnd: usize, backward: bool) usize {
    var hwnds: [64]usize = undefined;
    var styles: [64]u32 = undefined;
    const n = dialogChildren(hDlg, &hwnds, &styles);
    if (n == 0) return from_hwnd;

    var from_idx: ?usize = null;
    for (0..n) |i| {
        if (hwnds[i] == from_hwnd) {
            from_idx = i;
            break;
        }
    }

    var i: usize = 0;
    while (i < n) : (i += 1) {
        // Both directions wrap modulo n: the backward walk is a subtraction
        // in wrapping arithmetic, so without `% n` a step below index 0
        // (e.g. Shift+Tab from the first control when the focused one is
        // not a tab stop) indexes past the collected children.
        const idx = if (backward)
            ((from_idx orelse 0) +% n -% (i + 1)) % n
        else
            ((from_idx orelse n -% 1) +% 1 +% i) % n;
        if ((styles[idx] & DLGKB_WS_TABSTOP) != 0 and (styles[idx] & DLGKB_WS_VISIBLE) != 0) {
            return hwnds[idx];
        }
    }
    return from_hwnd;
}

/// Find the default push button (BS_DEFPUSHBUTTON) among the dialog's children.
fn findDefaultButton(hDlg: usize) usize {
    var hwnds: [64]usize = undefined;
    var styles: [64]u32 = undefined;
    const n = dialogChildren(hDlg, &hwnds, &styles);
    for (0..n) |i| {
        if ((styles[i] & DLGKB_BS_DEFPUSHBUTTON) != 0) return hwnds[i];
    }
    return 0;
}

/// IsDialogMessageA: dialog-manager keyboard handling. Returns 1 if the
/// message was consumed (Tab moves focus, Enter activates the default button,
/// Escape activates IDCANCEL), 0 otherwise.
pub fn IsDialogMessageA(hDlg: usize, lpMsg: usize) callconv(w32cc.WINAPI) i32 {
    if (lpMsg == 0) return 0;

    // Read the 32-bit guest MSG directly (message at +4, wParam at +8).
    const msg_ptr = @as([*]const u8, @ptrFromInt(trace.addr(lpMsg)));
    const message = std.mem.readInt(u32, msg_ptr[4..8], .little);
    const wparam = std.mem.readInt(u32, msg_ptr[8..12], .little);

    if (message == DLGKB_WM_KEYDOWN or message == DLGKB_WM_SYSKEYDOWN) {
        const vk = wparam & 0xFF;
        switch (vk) {
            DLGKB_VK_TAB => {
                const shift = blk: {
                    renderer.input_mutex.lock();
                    defer renderer.input_mutex.unlock();
                    break :blk (renderer.keyboard_state[0x10] & 0x80) != 0; // VK_SHIFT
                };
                const next = nextTabStop(hDlg, user32.getFocusedHwnd(), shift);
                if (next != user32.getFocusedHwnd()) {
                    _ = @import("window.zig").stub_SetFocus(next);
                }
                if (trace.enable_tracing) trace.print("USER32: IsDialogMessage Tab -> focus={x}\n", .{next});
                return 1;
            },
            DLGKB_VK_RETURN => {
                const def_btn = findDefaultButton(hDlg);
                if (def_btn != 0) {
                    const id = if (user32.snapshotWindowInfo(def_btn)) |info| @as(u32, @intCast(info.id)) else 1;
                    sendDialogCommand(hDlg, id);
                }
                return 1;
            },
            DLGKB_VK_ESCAPE => {
                sendDialogCommand(hDlg, DLGKB_IDCANCEL);
                return 1;
            },
            else => {},
        }
    }

    // WM_CHAR: if the focused control is the edit control (which wants
    // characters), let the message flow (return 0). Buttons and other
    // controls consume stray chars (real dialog manager behavior).
    if (message == 0x0102) { // WM_CHAR
        if (user32.getFocusedHwnd() == user32.getEditHwnd()) return 0;
        return 1;
    }

    return 0;
}

pub fn stub_DefDlgProcA(hDlg: usize, Msg: u32, wParam: usize, lParam: usize) callconv(w32cc.WINAPI) usize {
    _ = hDlg;
    _ = Msg;
    _ = wParam;
    _ = lParam;
    return 0;
}

/// MapDialogRect: convert a RECT from dialog units to pixels in place,
/// using the same base units GetDialogBaseUnits reports (one dialog unit
/// is baseX/4 by baseY/8 pixels) and the same nearest rounding the web
/// renderer applies (Math.round). Width and height scale as sizes, so
/// (right-left)*scale rather than scaling the absolute right edge: a rect
/// at left=100, right=150 is 50 units wide and must stay 50 units wide in
/// pixels (88), not grow with its offset (263-175). A null or unreadable
/// rect fails with FALSE; the dialog handle does not select different
/// units here (every dialog shares the system base units).
pub fn stub_MapDialogRect(hDlg: usize, lpRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (lpRect == 0) return 0;
    const base = @import("../user32.zig");
    const rect: *align(1) w32.RECT = @ptrFromInt(trace.addr(lpRect));
    const scale = struct {
        fn mul(v: i32, num: i64, den: i64) i32 {
            // Round half away from zero (MapDialogRect's documented
            // rounding for negative coordinates), in i64 so INT32_MAX
            // units cannot overflow the multiply before the clamp.
            const prod = @as(i64, v) * num;
            const rounded = if (prod >= 0)
                @divFloor(prod + @divTrunc(den, 2), den)
            else
                -@divFloor(-prod + @divTrunc(den, 2), den);
            return @intCast(std.math.clamp(rounded, std.math.minInt(i32), std.math.maxInt(i32)));
        }
    };
    const left = rect.left;
    const top = rect.top;
    const width = @as(i64, rect.right) - left;
    const height = @as(i64, rect.bottom) - top;
    rect.left = scale.mul(left, base.dialog_base_units_x, 4);
    rect.top = scale.mul(top, base.dialog_base_units_y, 8);
    rect.right = @intCast(std.math.clamp(@as(i64, rect.left) + scale.mul(@intCast(std.math.clamp(width, std.math.minInt(i32), std.math.maxInt(i32))), base.dialog_base_units_x, 4), std.math.minInt(i32), std.math.maxInt(i32)));
    rect.bottom = @intCast(std.math.clamp(@as(i64, rect.top) + scale.mul(@intCast(std.math.clamp(height, std.math.minInt(i32), std.math.maxInt(i32))), base.dialog_base_units_y, 8), std.math.minInt(i32), std.math.maxInt(i32)));
    return 1;
}

test "MapDialogRect scales sizes (not edges) by the reported base units" {
    // Concrete bad input for the old no-op: a guest that maps {100,100,
    // 150,120} itself gets 175x... but the no-op left dialog units in the
    // rect, so the guest used 100 as pixels. Scaling every edge instead
    // would make the width grow with the offset; sizes scale, origins scale.
    const testing = std.testing;
    var rect: w32.RECT = .{ .left = 100, .top = 100, .right = 150, .bottom = 120 };
    const addr = @intFromPtr(&rect);
    try testing.expectEqual(@as(i32, 1), stub_MapDialogRect(0, addr));
    // 100*7/4=175, 100*15/8=187.5->188; width 50*7/4=87.5->88, height 20*15/8=37.5->38.
    try testing.expectEqual(@as(i32, 175), rect.left);
    try testing.expectEqual(@as(i32, 188), rect.top);
    try testing.expectEqual(@as(i32, 263), rect.right);
    try testing.expectEqual(@as(i32, 226), rect.bottom);
    try testing.expectEqual(@as(i32, 0), stub_MapDialogRect(0, 0));
    // Negative coordinates round half away from zero, like the edge case
    // -10*15/8 = -18.75 -> -19 (not the toward-zero -18).
    var neg: w32.RECT = .{ .left = -10, .top = -10, .right = 10, .bottom = 10 };
    try testing.expectEqual(@as(i32, 1), stub_MapDialogRect(0, @intFromPtr(&neg)));
    try testing.expectEqual(@as(i32, -18), neg.left); // -17.5 -> -18 (away from zero)
    try testing.expectEqual(@as(i32, -19), neg.top);
}

pub fn stub_MessageBoxIndirectA(lpmbp: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpmbp;
    return 1; // IDOK
}

pub fn stub_WinHelpA(hWndMain: usize, lpszHelp: usize, uCommand: u32, dwData: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWndMain;
    _ = lpszHelp;
    _ = uCommand;
    _ = dwData;
    if (trace.enable_tracing) trace.print("USER32: WinHelpA\n", .{});
    return 1;
}

test "GetDlgItemInt reports an overflowing decimal as untranslated" {
    const saved_count = ctrl_text_count;
    defer ctrl_text_count = saved_count;
    ctrl_text_count = 0;

    setCtrlText(9101, "4294967296"); // 2^32: wraps to 0 under `*% 10`
    var translated: i32 = -1;
    try std.testing.expectEqual(@as(u32, 0), GetDlgItemInt(0, 9101, @intFromPtr(&translated), 0));
    try std.testing.expectEqual(@as(i32, 0), translated);

    setCtrlText(9102, "4294967295"); // maxInt(u32): still a clean parse
    translated = -1;
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), GetDlgItemInt(0, 9102, @intFromPtr(&translated), 0));
    try std.testing.expectEqual(@as(i32, 1), translated);
}

test "nextTabStop backward wraps from the first control to the last tab stop" {
    const saved_count = user32.window_info_count;
    const saved_focused = user32.getFocusedHwnd();
    defer {
        user32.window_info_count = saved_count;
        user32.setFocusedHwnd(saved_focused);
    }
    const dlg: usize = 0xD1A60001;
    const style: i32 = @bitCast(@as(u32, DLGKB_WS_TABSTOP) | @as(u32, DLGKB_WS_VISIBLE));
    user32.window_info_table[0] = .{ .hwnd = 0xA001, .style = style, .parent = dlg };
    user32.window_info_table[1] = .{ .hwnd = 0xA002, .style = style, .parent = dlg };
    user32.window_info_table[2] = .{ .hwnd = 0xA003, .style = style, .parent = dlg };
    user32.window_info_count = 3;

    // Shift+Tab from the first control wraps to the last; from an unknown
    // hwnd the backward walk starts at the last control (index n-1), which
    // the missing `% n` read past the end of the collected children.
    try std.testing.expectEqual(@as(usize, 0xA003), nextTabStop(dlg, 0xA001, true));
    try std.testing.expectEqual(@as(usize, 0xA003), nextTabStop(dlg, 0, true));
    try std.testing.expectEqual(@as(usize, 0xA002), nextTabStop(dlg, 0xA001, false));
}

test "CheckDlgButton and IsDlgButtonChecked round-trip through button state" {
    const message = @import("message.zig");
    const dlg: usize = 0xD1A60002;
    const saved_count = user32.window_info_count;
    defer {
        user32.window_info_count = saved_count;
        message.releaseControlState(0xB001);
        message.releaseControlState(0xB002);
    }
    user32.window_info_count = saved_count + 2;
    user32.window_info_table[saved_count] = .{ .hwnd = 0xB001, .id = 9201, .style = @bitCast(@as(u32, 3)), .parent = dlg };
    user32.window_info_table[saved_count + 1] = .{ .hwnd = 0xB002, .id = 9202, .style = @bitCast(@as(u32, 9)), .parent = dlg };

    try std.testing.expectEqual(@as(u32, 0), stub_IsDlgButtonChecked(dlg, 9201));
    try std.testing.expectEqual(@as(i32, 1), stub_CheckDlgButton(dlg, 9201, 1));
    try std.testing.expectEqual(@as(u32, 1), stub_IsDlgButtonChecked(dlg, 9201));
    try std.testing.expectEqual(@as(i32, 1), stub_CheckDlgButton(dlg, 9201, 0));
    try std.testing.expectEqual(@as(u32, 0), stub_IsDlgButtonChecked(dlg, 9201));
    try std.testing.expectEqual(@as(i32, 0), stub_CheckDlgButton(dlg, 9299, 1));
    try std.testing.expectEqual(@as(u32, 0), stub_IsDlgButtonChecked(dlg, 9299));
    try std.testing.expectEqual(@as(i32, 1), stub_CheckRadioButton(dlg, 9201, 9202, 9202));
    try std.testing.expectEqual(@as(u32, 0), stub_IsDlgButtonChecked(dlg, 9201));
    try std.testing.expectEqual(@as(u32, 1), stub_IsDlgButtonChecked(dlg, 9202));
}

test "copyCtrlText never splits a UTF-8 sequence" {
    const testing = std.testing;
    // "caf\xC3\xA9" (cafe with e-acute): a 4-byte copy-out must not
    // deliver the lone lead byte 0xC3 to the ANSI/Wide conversions.
    defer {
        ctrl_text_mutex.lock();
        defer ctrl_text_mutex.unlock();
        for (ctrl_texts[0..ctrl_text_count]) |*e| {
            if (e.id == 9203) e.len = 0;
        }
    }
    setCtrlText(9203, "caf\xC3\xA9");
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("caf", copyCtrlText(9203, &small));
}
