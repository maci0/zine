const std = @import("std");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const renderer = @import("../../gui/renderer.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const log = @import("../../log.zig");
const hook = @import("hook.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const dialog_parser = @import("../../loader/dialog_parser.zig");

pub const DIALOG_HWND: usize = 0x00000456;

// --- Modal dialog state ---
// Written by the guest thread (DialogBoxParamA loop, EndDialog) and read by
// the web-UI thread's cancel handler, so flags/results are atomic and the
// result is stored before the dismissed flag that publishes it.
pub var modal_dialog_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var modal_dialog_result: std.atomic.Value(isize) = std.atomic.Value(isize).init(0);
var modal_dialog_dismissed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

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

/// Shows a modal dialog of a template resource and blocks until EndDialog.
/// Returns its result, or -1 when a hook forbids the dialog.
pub fn DialogBoxParamA(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, templateResource(hInstance, lpTemplateName, false), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

pub fn DialogBoxParamW(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, templateResource(hInstance, lpTemplateName, true), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

/// DialogBoxParam for a template in memory (A and W: a template is Unicode).
pub fn DialogBoxIndirectParam(hInstance: usize, hDialogTemplate: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, templateInMemory(hDialogTemplate), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

/// A template resource by id or by name.
fn templateResource(hInstance: usize, name: usize, wide: bool) ?[]const u8 {
    const RT_DIALOG = @import("../../pe_resources.zig").RT_DIALOG;
    const instance = if (hInstance != 0) hInstance else @import("../kernel32/state.zig").main_module_handle;
    const module = @import("../kernel32.zig").moduleForInstance(instance) orelse return null;
    if (name < 0x10000) return module.getResource(RT_DIALOG, @intCast(name));
    var buf: [256]u8 = undefined;
    return module.getResourceByName(RT_DIALOG, user32.guestText(name, wide, &buf));
}

/// A template the guest points at. It has no length of its own: the parser reads
/// as far as the control count tells it, within the guest's memory.
fn templateInMemory(ptr: usize) ?[]const u8 {
    if (ptr == 0) return null;
    const host = trace.addr(ptr);
    var len: usize = 64 * 1024;
    if (x86_memory.guest_memory) |memory| {
        const end = @intFromPtr(memory.base.ptr) + memory.base.len;
        if (host >= end) return null;
        len = @min(len, end - host);
    }
    return @as([*]const u8, @ptrFromInt(host))[0..len];
}

/// Style and extended style of a template, before anything else in it.
fn templateStyle(data: []const u8) [2]u32 {
    if (data.len < 18) return .{ 0, 0 };
    const word = struct {
        fn at(bytes: []const u8, offset: usize) u32 {
            return std.mem.readInt(u32, bytes[offset..][0..4], .little);
        }
    }.at;
    // DLGTEMPLATEEX: version 1 and signature 0xFFFF, helpID, exStyle, style.
    return if (word(data, 0) == 0xFFFF_0001) .{ word(data, 12), word(data, 8) } else .{ word(data, 0), word(data, 4) };
}

/// The template as `parseDialogData` writes it for the frontends.
const Template = struct {
    title: []const u8 = "",
    x: i32 = 0,
    y: i32 = 0,
    cx: i32 = 0,
    cy: i32 = 0,
    items: []const struct { id: u16, style: u32, class: []const u8, text: []const u8 } = &.{},
};

/// Popup dialogs on screen, the one in front last. The frontends show one at a
/// time, so closing it shows the one below again.
const Popup = struct { hwnd: usize, json: ?[]const u8 };
var popups: [8]Popup = undefined;
var popup_count: usize = 0;

/// `json` is null for a dialog whose template could not be read.
fn openPopup(hwnd: usize, json: ?[]const u8) void {
    user32.command_target.store(hwnd, .release);
    const infos = user32.snapshotAllWindowInfo();
    forgetControls(infos.entries[0..infos.count], hwnd);
    if (json) |text| {
        renderer.showDialog(text);
    } else {
        renderer.showMessageBox("About", "Windows application running via Zine\n\n(DialogBoxParamA stub)");
    }
    if (popup_count == popups.len) return;
    popups[popup_count] = .{ .hwnd = hwnd, .json = if (json) |text| runtime.gpa().dupe(u8, text) catch null else null };
    popup_count += 1;
}

/// Drops what a frontend would be told of the controls of a dialog: a dialog
/// starts from its template, and its ids can name controls of another window.
fn forgetControls(infos: []const user32.WindowInfo, hwnd: usize) void {
    for (infos) |*info| {
        if (info.parent == hwnd) renderer.forgetControlState(info.id);
    }
}

/// Takes a destroyed window's dialog off the screen; other windows have none.
pub fn closePopup(hwnd: usize) void {
    const index = for (popups[0..popup_count], 0..) |popup, i| {
        if (popup.hwnd == hwnd) break i;
    } else return;
    if (popups[index].json) |text| runtime.gpa().free(text);
    popup_count -= 1;
    std.mem.copyForwards(Popup, popups[index..popup_count], popups[index + 1 .. popup_count + 1]);
    if (index != popup_count) return;
    renderer.closeDialog();
    const infos = user32.snapshotAllWindowInfo();
    forgetControls(infos.entries[0..infos.count], hwnd);
    const below: Popup = if (popup_count > 0) popups[popup_count - 1] else .{ .hwnd = 0, .json = null };
    user32.command_target.store(below.hwnd, .release);
    if (below.json) |json| renderer.showDialog(json);
    // The template has the first texts and marks, the controls the current ones.
    // The controls of the window have lost what was dropped for their namesakes.
    for (infos.entries[0..infos.count]) |*info| {
        if (info.parent == hwnd) continue;
        if (if (below.hwnd != 0) info.parent == below.hwnd else user32.childWithId(hwnd, info.id) != 0) message.showControlState(info);
    }
}

/// Records the controls of a template as windows, so that the guest finds,
/// reads and changes them like any other child.
fn addControls(hwnd: usize, template: *const Template) void {
    for (template.items) |item| {
        const control = window.newChildHwnd();
        {
            user32.window_info_mutex.lock();
            defer user32.window_info_mutex.unlock();
            const info = user32.getWindowInfoLocked(control) orelse return;
            // IDC_STATIC is -1, kept in 16 bits.
            const id: i32 = if (item.id == 0xFFFF) -1 else item.id;
            info.* = .{ .hwnd = control, .id = item.id, .ctrl_id = id, .style = @bitCast(item.style | w32.WS_CHILD), .parent = hwnd, .template = true };
        }
        message.setControlClass(control, item.class);
        user32.hwnd_texts.set(control, item.text);
    }
}

/// Whether the main window is there: made by CreateWindowEx or as a dialog.
fn hasMainWindow() bool {
    const main_hwnd = user32.getGlobalHwnd();
    return main_hwnd == 0x123 or (main_hwnd != 0 and user32.findWindowInfo(main_hwnd) != null);
}

/// Creates a dialog with its controls, sends WM_INITDIALOG and activates it.
/// Returns 0 when a WH_CBT hook forbids it. A program whose first window is a
/// modeless dialog has it as its main window; other dialogs pop up over that,
/// apart from child dialogs, which are part of it.
fn createDialog(hInstance: usize, data: ?[]const u8, owner: usize, proc: usize, init_param: usize, modal: bool) usize {
    const allocator = runtime.gpa();
    const json: ?[]const u8 = if (data) |bytes| dialog_parser.parseDialogData(allocator, bytes) catch |err| blk: {
        log.warn("dialog: parsing the template failed: {t} (no controls shown)", .{err});
        break :blk null;
    } else null;
    defer if (json) |text| allocator.free(text);
    const parsed: ?std.json.Parsed(Template) = if (json) |text| std.json.parseFromSlice(Template, allocator, text, .{ .ignore_unknown_fields = true }) catch null else null;
    defer if (parsed) |p| p.deinit();
    const template: Template = if (parsed) |p| p.value else .{};
    const style, const exstyle = if (data) |bytes| templateStyle(bytes) else .{ 0, 0 };

    // The first modal dialog has a fixed handle, which the window text calls know.
    var hwnd = DIALOG_HWND;
    if (!modal or user32.findWindowInfo(hwnd) != null) {
        hwnd = @atomicRmw(usize, &next_dialog_hwnd, .Add, 1, .monotonic);
        while (user32.findWindowInfo(hwnd) != null) hwnd = @atomicRmw(usize, &next_dialog_hwnd, .Add, 1, .monotonic);
    }
    {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        if (user32.getWindowInfoLocked(hwnd)) |info| {
            info.* = .{ .hwnd = hwnd, .proc = proc, .style = @bitCast(style), .exstyle = @bitCast(exstyle), .parent = owner };
        }
    }
    if (trace.enable_tracing) trace.print("USER32: dialog {x} owner={x} dlgproc={x} controls={d}\n", .{ hwnd, owner, proc, template.items.len });

    if (!creationAllowed(hwnd, hInstance, owner, style, exstyle, &template)) {
        user32.removeWindowInfo(hwnd);
        return 0;
    }
    const is_main = !modal and !hasMainWindow();
    if (is_main) user32.setGlobalHwnd(hwnd);
    addControls(hwnd, &template);
    if (modal or (json != null and !is_main and (style & w32.WS_CHILD) == 0)) {
        openPopup(hwnd, json);
    } else if (json) |text| renderer.showControls(text);

    // The first control with WS_TABSTOP gets the focus, unless WM_INITDIALOG
    // moves it and returns FALSE.
    const focused = user32.getFocusedHwnd();
    const first = nextTabStop(hwnd, 0, false);
    const keep_default = sendToDialog(hwnd, 0x0110, first, @bitCast(init_param)) != 0; // WM_INITDIALOG
    if (user32.findWindowInfo(hwnd) == null) return hwnd; // The guest destroyed it.
    if (first != 0 and (keep_default or user32.getFocusedHwnd() == focused)) _ = window.stub_SetFocus(first);
    if ((style & w32.WS_CHILD) == 0) _ = hook.allowsActivate(hwnd, if (is_main) 0 else user32.getGlobalHwnd());
    return hwnd;
}

/// Whether `hwnd` is, or was, the handle of a dialog.
pub fn wasDialog(hwnd: usize) bool {
    return hwnd >= DIALOG_HWND and hwnd < @max(DIALOG_HWND + 1, @atomicLoad(usize, &next_dialog_hwnd, .monotonic));
}

/// Asks the WH_CBT hook, which may subclass the dialog.
fn creationAllowed(hwnd: usize, hInstance: usize, owner: usize, style: u32, exstyle: u32, template: *const Template) bool {
    const WC_DIALOG: usize = 0x8002; // the class atom
    const title: [*]u8 = @ptrCast(shared.raw_alloc(256) orelse return true);
    defer shared.raw_free(title);
    title[ansi.fromUtf8(template.title, title[0..255]).len] = 0;
    // Dialog units to pixels: MapDialogRect.
    const cs = window.newCreateStruct(exstyle, style, @divTrunc(template.x * 7, 4), @divTrunc(template.y * 15, 8), @divTrunc(template.cx * 7, 4), @divTrunc(template.cy * 15, 8), owner, 0, .{
        .class = WC_DIALOG,
        .name = x86_memory.hostToGuest(@intFromPtr(title)),
        .instance = hInstance,
        .param = 0,
    }) orelse return true;
    defer shared.raw_free(@ptrCast(cs));
    return hook.allowsCreate(hwnd, x86_memory.hostToGuest(@intFromPtr(cs)));
}

/// Calls the dialog's procedure, or the one a hook or the guest put before it.
fn sendToDialog(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const proc = user32.getWndProc(hwnd) orelse return 0;
    var err_flag: u32 = 0;
    return user32.callWndProcSafe(proc, hwnd, msg, wParam, lParam, &err_flag);
}

fn dialogBox(hInstance: usize, data: ?[]const u8, owner: usize, proc: usize, init_param: usize) isize {
    // A dialog can open another: its state is back when that one closes. EndDialog
    // may be called from within WM_INITDIALOG, so this is set up before it.
    const outer = .{ modal_dialog_active.load(.acquire), modal_dialog_result.load(.acquire), modal_dialog_dismissed.load(.acquire) };
    modal_dialog_result.store(0, .release);
    modal_dialog_dismissed.store(false, .release);
    modal_dialog_active.store(true, .release);
    const prev_cancel = renderer.on_cancel_dialog;
    renderer.on_cancel_dialog = &handleModalCancel;
    defer {
        renderer.on_cancel_dialog = prev_cancel;
        modal_dialog_active.store(outer[0], .release);
        modal_dialog_result.store(outer[1], .release);
        modal_dialog_dismissed.store(outer[2], .release);
    }

    const hwnd = createDialog(hInstance, data, owner, proc, init_param, true);
    if (hwnd == 0) return -1;
    modalMessageLoop(hwnd);
    const result = modal_dialog_result.load(.acquire);
    if (user32.findWindowInfo(hwnd) != null) _ = window.stub_DestroyWindow(hwnd);
    if (trace.enable_tracing) trace.print("USER32: modal dialog {x} returns {d}\n", .{ hwnd, result });
    return result;
}

/// Modal message loop, until EndDialog or until the dialog is destroyed. The
/// hooks see each message before the dialog, as they would from GetMessage.
fn modalMessageLoop(hwnd: usize) void {
    while (true) {
        const epoch = user32.queue_event.epoch();
        if (modal_dialog_dismissed.load(.acquire) or user32.findWindowInfo(hwnd) == null) return;
        var msg = takeModalMessage() orelse {
            // Avoid busy-waiting; the wait is simulated time under a virtual
            // clock, so a modal dialog advances the guest's timeline the same
            // way on every replay.
            _ = user32.queue_event.wait(epoch, null, 1 * std.time.ns_per_ms);
            continue;
        };
        if (!hook.filterMessage(&msg, true)) continue;
        // No mutex is held from here on: the guest may re-enter message APIs.
        switch (msg.message) {
            // WM_QUIT ends this loop and is left for the one around it.
            w32.WM_QUIT => {
                message.PostQuitMessage(@bitCast(msg.wParam));
                return;
            },
            // The dialog has disabled its owner, so all input is its own.
            // Dialog-manager keys (Tab, Enter, Escape) as in IsDialogMessage.
            0x0100...0x0109, 0x0200...0x020A, w32.WM_CLOSE => if (handleDialogKey(hwnd, msg.message, msg.wParam)) continue,
            else => if (msg.hwnd != 0 and msg.hwnd != hwnd and user32.findWindowInfo(msg.hwnd) != null or msg.hwnd == 0x123) {
                _ = message.DispatchMessageA(&msg);
                continue;
            },
        }
        if (!user32.callTimerProc(msg)) _ = sendToDialog(hwnd, msg.message, msg.wParam, @as(i32, @bitCast(msg.lParam)));
    }
}

/// The next click of the frontend, else the next queued message.
fn takeModalMessage() ?user32.MSG {
    user32.pending_command_mutex.lock();
    defer user32.pending_command_mutex.unlock();
    if (user32.pending_command) |id| {
        user32.pending_command = null;
        return user32.commandMsg(id);
    }
    if (user32.pending_messages_tail == user32.pending_messages_head) return null;
    defer user32.pending_messages_tail = (user32.pending_messages_tail + 1) % user32.pending_messages.len;
    return user32.pending_messages[user32.pending_messages_tail];
}

/// Handler for browser dialog close button during modal dialog
fn handleModalCancel() void {
    if (modal_dialog_active.load(.acquire)) {
        modal_dialog_result.store(0, .release);
        modal_dialog_dismissed.store(true, .release); // IDCANCEL equivalent
        user32.queue_event.wake();
    }
}

pub fn EndDialog(hDlg: usize, nResult: isize) callconv(w32cc.WINAPI) i32 {
    _ = hDlg;
    if (trace.enable_tracing) trace.print("USER32: EndDialog(result={d})\n", .{nResult});

    if (modal_dialog_active.load(.acquire)) {
        modal_dialog_result.store(nResult, .release);
        modal_dialog_dismissed.store(true, .release);
        user32.queue_event.wake();
    }
    return 1;
}

pub fn GetDlgItem(hDlg: usize, nIDDlgItem: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: GetDlgItem(id={d})\n", .{nIDDlgItem});
    const control = user32.childWithId(hDlg, nIDDlgItem);
    if (control != 0) return control;
    // For a control nobody created, return a deterministic HWND for the child control based on the parent dialog and child ID
    // This allows subclassing child controls without subclassing the main dialog!
    return (hDlg << 8) ^ @as(usize, @bitCast(@as(isize, nIDDlgItem)));
}

/// The control id inside a handle GetDlgItem made for the modal dialog, or null.
pub fn controlIdFromHwnd(hwnd: usize) ?i32 {
    const id = hwnd ^ (DIALOG_HWND << 8);
    return if (id < 0x10000) @intCast(id) else null;
}

// --- Dialog control text store (guest-visible state) ---
// SetDlgItemTextA/W and SetDlgItemInt write here; GetDlgItemTextA/W and
// GetDlgItemInt read it back, matching real Win32 where the control owns its
// text. Keyed by control id (the same id renderer.updateControlText uses).
pub var ctrl_texts: user32.TextStore(i32) = .{};

/// SetDlgItemText: a control's text is that of its window.
fn setItemText(hDlg: usize, id: i32, text: []const u8) void {
    const control = user32.childWithId(hDlg, id);
    if (control == 0) return setCtrlText(id, text);
    user32.hwnd_texts.set(control, text);
    renderer.updateControlText(message.controlIdOf(control), text);
}

fn copyItemText(hDlg: usize, id: i32, buf: []u8) []const u8 {
    const control = user32.childWithId(hDlg, id);
    return if (control == 0) ctrl_texts.copy(id, buf) else message.getControlTextInto(control, buf);
}

/// Stores a control's text and shows it.
pub fn setCtrlText(id: i32, text: []const u8) void {
    ctrl_texts.set(id, text);
    renderer.updateControlText(id, text);
}

pub fn SetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    var buf: [512]u8 = undefined;
    const text = if (lpString != 0) ansi.toUtf8(trace.c_span(lpString), &buf) else "";
    if (trace.enable_tracing) {
        trace.print("USER32: SetDlgItemTextA(id={d}, text='{s}')\n", .{ nIDDlgItem, text });
    }
    setItemText(hDlg, nIDDlgItem, text);
    return 1;
}

pub fn SetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    const text = if (lpString != 0) trace.c_span_w(lpString) else &[_]u16{};
    var buf: [512]u8 = undefined;
    const converted = text_utils.wideToUtf8(text, &buf);
    if (trace.enable_tracing) {
        trace.print("USER32: SetDlgItemTextW(id={d}, text='{s}')\n", .{ nIDDlgItem, converted });
    }
    setItemText(hDlg, nIDDlgItem, converted);
    return 1;
}

pub fn GetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    // The store holds UTF-8 (either the CP1252 text SetDlgItemTextA decoded, or
    // the UTF-16 of SetDlgItemTextW); the caller asked for ANSI bytes.
    var text_buf: [512]u8 = undefined;
    return user32.copyAnsiToGuest(copyItemText(hDlg, nIDDlgItem, &text_buf), lpString, cchMax);
}

pub fn GetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    var text_buf: [512]u8 = undefined;
    return user32.copyWideToGuest(copyItemText(hDlg, nIDDlgItem, &text_buf), lpString, cchMax);
}

pub fn SendDlgItemMessageA(hDlg: usize, nIDDlgItem: i32, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    const control = user32.childWithId(hDlg, nIDDlgItem);
    return if (control == 0) 0 else message.SendMessageA(control, Msg, wParam, lParam);
}

pub fn SendDlgItemMessageW(hDlg: usize, nIDDlgItem: i32, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    const control = user32.childWithId(hDlg, nIDDlgItem);
    return if (control == 0) 0 else message.SendMessageW(control, Msg, wParam, lParam);
}

pub fn GetDlgCtrlID(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return if (user32.snapshotWindowInfo(hWnd)) |info| info.ctrl_id else 0;
}

/// The control after (or before) `hCtl` with WS_TABSTOP, wrapping around.
pub fn GetNextDlgTabItem(hDlg: usize, hCtl: usize, bPrevious: i32) callconv(w32cc.WINAPI) usize {
    return nextTabStop(hDlg, hCtl, bPrevious != 0);
}

fn setChecked(hDlg: usize, id: i32, checked: u32) bool {
    const control = user32.childWithId(hDlg, id);
    return if (control != 0) message.setButtonCheckedOf(control, checked) else message.setButtonCheckedById(id, checked);
}

/// Check or uncheck a dialog button (BST_CHECKED = 1, BST_UNCHECKED = 0,
/// BST_INDETERMINATE = 2, as CheckDlgButton's uCheck). Returns nonzero on
/// success; real Win32 returns 0 only when the control does not exist.
pub fn stub_CheckDlgButton(hDlg: usize, nIDButton: i32, uCheck: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: CheckDlgButton(id={d}, check={d})\n", .{ nIDButton, uCheck });
    if (!setChecked(hDlg, nIDButton, uCheck)) return 0;
    renderer.updateControlChecked(nIDButton, uCheck != 0);
    return 1;
}

pub fn stub_CheckRadioButton(hDlg: usize, nIDFirstButton: i32, nIDLastButton: i32, nIDCheckButton: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: CheckRadioButton(first={d}, last={d}, check={d})\n", .{ nIDFirstButton, nIDLastButton, nIDCheckButton });
    var any = false;
    var id = nIDFirstButton;
    while (id <= nIDLastButton) : (id += 1) {
        const is_check = id == nIDCheckButton;
        if (setChecked(hDlg, id, @intFromBool(is_check))) {
            any = true;
            renderer.updateControlChecked(id, is_check);
        }
    }
    return if (any) 1 else 0;
}

/// BST_CHECKED (1) / BST_UNCHECKED (0) / BST_INDETERMINATE (2) for a dialog
/// button; 0 when the control does not exist.
pub fn stub_IsDlgButtonChecked(hDlg: usize, nIDButton: i32) callconv(w32cc.WINAPI) u32 {
    const control = user32.childWithId(hDlg, nIDButton);
    if (control != 0) return message.buttonChecked(control) orelse 0;
    return message.getButtonCheckedById(nIDButton) orelse 0;
}

pub fn GetDlgItemInt(hDlg: usize, nIDDlgItem: i32, lpTranslated: usize, bSigned: i32) callconv(w32cc.WINAPI) u32 {
    var text_buf: [512]u8 = undefined;
    const text = copyItemText(hDlg, nIDDlgItem, &text_buf);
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
    return createDialog(hInstance, templateResource(hInstance, lpTemplateName, false), hWndParent, lpDialogFunc, dwInitParam, false);
}

pub fn CreateDialogParamW(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: usize) callconv(w32cc.WINAPI) usize {
    return createDialog(hInstance, templateResource(hInstance, lpTemplateName, true), hWndParent, lpDialogFunc, dwInitParam, false);
}

/// CreateDialogParam for a template in memory (A and W: a template is Unicode).
pub fn CreateDialogIndirectParam(hInstance: usize, lpTemplate: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: usize) callconv(w32cc.WINAPI) usize {
    return createDialog(hInstance, templateInMemory(lpTemplate), hWndParent, lpDialogFunc, dwInitParam, false);
}

pub fn SetDlgItemInt(hDlg: usize, nIDDlgItem: i32, uValue: u32, bSigned: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetDlgItemInt(id={d}, val={d})\n", .{ nIDDlgItem, uValue });
    // Format as a decimal string (signed when bSigned, else unsigned) and push
    // it through the same text path so GetDlgItemInt round-trips and the UI
    // shows the value.
    var buf: [16]u8 = undefined;
    const value: i64 = if (bSigned != 0) @as(i32, @bitCast(uValue)) else uValue;
    const text = std.mem.print(&buf, "{d}", .{value}) catch buf[0..0];
    setItemText(hDlg, nIDDlgItem, text);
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

/// Sends WM_COMMAND to a dialog, as from its control `ctrl_id`.
fn sendDialogCommand(hDlg: usize, ctrl_id: u32) void {
    if (trace.enable_tracing) trace.print("USER32: IsDialogMessage -> WM_COMMAND({d}) to dialog {x}\n", .{ ctrl_id, hDlg });
    const control = if (std.math.cast(i32, ctrl_id)) |id| user32.childWithId(hDlg, id) else 0;
    _ = sendToDialog(hDlg, w32.WM_COMMAND, ctrl_id, @bitCast(control));
}

const DLGKB_WS_TABSTOP: u32 = 0x00010000;
const DLGKB_WS_VISIBLE: u32 = 0x10000000;
const DLGKB_WS_DISABLED: u32 = 0x08000000;
const DLGKB_BS_DEFPUSHBUTTON: u32 = 0x00000001;
const DLGKB_IDCANCEL: u32 = 2;
const DLGKB_VK_TAB: u32 = 0x09;
const DLGKB_VK_RETURN: u32 = 0x0D;
const DLGKB_VK_ESCAPE: u32 = 0x1B;
const DLGKB_WM_KEYDOWN: u32 = 0x0100;
const DLGKB_WM_SYSKEYDOWN: u32 = 0x0104;

/// Collect the dialog's child controls (hwnd + style) from the window table, in
/// creation order. Returns the number found.
fn dialogChildren(hDlg: usize, out_hwnds: []usize, out_styles: []u32) usize {
    var n: usize = 0;
    const all_infos = user32.snapshotAllWindowInfo();
    const infos = all_infos.entries[0..all_infos.count];
    // Handles count up; destroying a window reorders the table.
    var after: usize = 0;
    while (n < out_hwnds.len) : (n += 1) {
        var next: ?*const user32.WindowInfo = null;
        for (infos) |*entry| {
            if (entry.parent != hDlg or entry.hwnd <= after) continue;
            if (next == null or entry.hwnd < next.?.hwnd) next = entry;
        }
        const entry = next orelse break;
        out_hwnds[n] = entry.hwnd;
        out_styles[n] = @bitCast(entry.style);
        after = entry.hwnd;
    }
    return n;
}

/// Find the next (or previous, for Shift+Tab) control with WS_TABSTOP after
/// `from_hwnd`. If `from_hwnd` isn't a child, starts from the first tabstop
/// (forward) or the last one (backward). Returns the control hwnd, or
/// `from_hwnd` if none.
fn nextTabStop(hDlg: usize, from_hwnd: usize, backward: bool) usize {
    var hwnds: [user32.MAX_WINDOWS]usize = undefined;
    var styles: [user32.MAX_WINDOWS]u32 = undefined;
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
        if ((styles[idx] & (DLGKB_WS_TABSTOP | DLGKB_WS_VISIBLE | DLGKB_WS_DISABLED)) == DLGKB_WS_TABSTOP | DLGKB_WS_VISIBLE) {
            return hwnds[idx];
        }
    }
    return from_hwnd;
}

/// The button Enter presses: the push button with the focus, else the one with
/// BS_DEFPUSHBUTTON. 0 when the dialog has none.
fn findDefaultButton(hDlg: usize) usize {
    const focused = user32.getFocusedHwnd();
    if (user32.snapshotWindowInfo(focused)) |info| {
        if (info.parent == hDlg and (@as(u32, @bitCast(info.style)) & 0xF) <= DLGKB_BS_DEFPUSHBUTTON and message.isButton(focused)) return focused;
    }
    var hwnds: [user32.MAX_WINDOWS]usize = undefined;
    var styles: [user32.MAX_WINDOWS]u32 = undefined;
    const n = dialogChildren(hDlg, &hwnds, &styles);
    for (0..n) |i| {
        if ((styles[i] & 0xF) == DLGKB_BS_DEFPUSHBUTTON and message.isButton(hwnds[i])) return hwnds[i];
    }
    return 0;
}

/// Dialog-manager keyboard: Tab moves focus, Enter activates the default
/// button, Escape activates IDCANCEL. Returns whether the key was consumed.
fn handleDialogKey(hDlg: usize, msg: u32, wparam: u32) bool {
    if (msg != DLGKB_WM_KEYDOWN and msg != DLGKB_WM_SYSKEYDOWN) return false;
    switch (wparam & 0xFF) {
        DLGKB_VK_TAB => {
            const shift = blk: {
                renderer.input_mutex.lock();
                defer renderer.input_mutex.unlock();
                break :blk (renderer.keyboard_state[0x10] & 0x80) != 0; // VK_SHIFT
            };
            const next = nextTabStop(hDlg, user32.getFocusedHwnd(), shift);
            if (next != user32.getFocusedHwnd()) {
                _ = window.stub_SetFocus(next);
            }
        },
        DLGKB_VK_RETURN => {
            const def_btn = findDefaultButton(hDlg);
            if (def_btn != 0) {
                const id = if (user32.snapshotWindowInfo(def_btn)) |info| @as(u32, @intCast(info.id)) else 1;
                sendDialogCommand(hDlg, id);
            }
        },
        DLGKB_VK_ESCAPE => sendDialogCommand(hDlg, DLGKB_IDCANCEL),
        else => return false,
    }
    return true;
}

/// IsDialogMessageA: dialog-manager keyboard handling. Returns 1 if the
/// message was consumed (see `handleDialogKey`), 0 otherwise.
pub fn IsDialogMessageA(hDlg: usize, lpMsg: usize) callconv(w32cc.WINAPI) i32 {
    if (lpMsg == 0) return 0;

    // Read the 32-bit guest MSG directly (message at +4, wParam at +8).
    const msg_ptr = @as([*]const u8, @ptrFromInt(trace.addr(lpMsg)));
    const msg = std.mem.readInt(u32, msg_ptr[4..8], .little);
    const wparam = std.mem.readInt(u32, msg_ptr[8..12], .little);

    if (handleDialogKey(hDlg, msg, wparam)) {
        if (trace.enable_tracing and wparam & 0xFF == DLGKB_VK_TAB)
            trace.print("USER32: IsDialogMessage Tab -> focus={x}\n", .{user32.getFocusedHwnd()});
        return 1;
    }

    // WM_CHAR: if the focused control is the edit control (which wants
    // characters), let the message flow (return 0). Buttons and other
    // controls consume stray chars (real dialog manager behavior).
    if (msg == 0x0102) { // WM_CHAR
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

test "the controls of a dialog template are windows" {
    const testing = std.testing;
    const hwnd: usize = 0x5B00;
    const outer: usize = 0x5B01;
    const saved_focus = user32.getFocusedHwnd();
    defer _ = window.stub_SetFocus(saved_focus);
    const template: Template = .{
        .items = &.{
            .{ .id = 0xFFFF, .style = DLGKB_WS_VISIBLE | 1, .class = "Static", .text = "Name:" }, // SS_CENTER
            .{ .id = 1000, .style = DLGKB_WS_VISIBLE | DLGKB_WS_TABSTOP, .class = "Edit", .text = "a" },
            .{ .id = 1001, .style = DLGKB_WS_VISIBLE | DLGKB_WS_TABSTOP | DLGKB_WS_DISABLED, .class = "Button", .text = "Off" },
            .{ .id = 1002, .style = DLGKB_WS_VISIBLE | DLGKB_WS_TABSTOP | 3, .class = "Button", .text = "Mark" },
            .{ .id = 1, .style = DLGKB_WS_VISIBLE | DLGKB_WS_TABSTOP | 1, .class = "Button", .text = "OK" },
            .{ .id = 2, .style = DLGKB_WS_VISIBLE | DLGKB_WS_TABSTOP, .class = "Button", .text = "Cancel" },
        },
    };
    for ([_]usize{ hwnd, outer }) |dlg| {
        user32.getWindowInfo(dlg).?.* = .{ .hwnd = dlg };
        addControls(dlg, &template);
    }
    defer for ([_]usize{ hwnd, outer }) |dlg| {
        _ = window.stub_DestroyWindow(dlg);
    };

    const edit = GetDlgItem(hwnd, 1000);
    try testing.expectEqual(hwnd, window.GetParent(edit));
    try testing.expectEqual(@as(i32, 1000), GetDlgCtrlID(edit));
    try testing.expectEqual(@as(i32, -1), GetDlgCtrlID(window.GetTopWindow(hwnd)));
    // One text, by handle and by id, and none of the other dialog's.
    try testing.expectEqual(@as(i32, 1), SetDlgItemTextA(hwnd, 1000, @intFromPtr("hello")));
    var out: [16]u8 = undefined;
    try testing.expectEqual(@as(i32, 5), window.stub_GetWindowTextA(edit, @intFromPtr(&out), out.len));
    try testing.expectEqual(@as(isize, 5), SendDlgItemMessageA(hwnd, 1000, 0x000E, 0, 0)); // WM_GETTEXTLENGTH
    try testing.expectEqual(@as(i32, 1), GetDlgItemTextA(outer, 1000, @intFromPtr(&out), out.len));
    _ = stub_CheckDlgButton(hwnd, 1002, 1);
    try testing.expectEqual([2]u32{ 1, 0 }, [2]u32{ stub_IsDlgButtonChecked(hwnd, 1002), stub_IsDlgButtonChecked(outer, 1002) });

    // Tab skips the disabled button; a static's style is no button's.
    try testing.expectEqual(GetDlgItem(hwnd, 1002), GetNextDlgTabItem(hwnd, edit, 0));
    try testing.expectEqual(GetDlgItem(hwnd, 2), GetNextDlgTabItem(hwnd, edit, 1));
    _ = window.stub_SetFocus(edit);
    try testing.expectEqual(GetDlgItem(hwnd, 1), findDefaultButton(hwnd));
    _ = window.stub_SetFocus(GetDlgItem(hwnd, 2)); // Enter presses the focused button.
    try testing.expectEqual(GetDlgItem(hwnd, 2), findDefaultButton(hwnd));
}

test "closing a popup dialog brings back the one below" {
    const testing = std.testing;
    defer user32.command_target.store(0, .release);
    openPopup(0x5B10, "{}");
    openPopup(0x5B11, "{}");
    try testing.expectEqual(@as(usize, 0x5B11), user32.commandTarget());
    closePopup(0x5B12); // no dialog
    closePopup(0x5B11);
    try testing.expectEqual(@as(usize, 0x5B10), user32.commandTarget());
    closePopup(0x5B10);
    try testing.expectEqual(user32.getGlobalHwnd(), user32.commandTarget());
}

test "every 16-bit control id survives its handle" {
    // The id 0x3E8 clears a bit of the handle's base.
    for ([_]i32{ 1, 0x3E8, 0xFFFF }) |id| try std.testing.expectEqual(@as(?i32, id), controlIdFromHwnd(GetDlgItem(DIALOG_HWND, id)));
}

test "templateStyle reads both template forms" {
    var data: [26]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], 0x80C8_0000, .little);
    std.mem.writeInt(u32, data[4..8], 0x100, .little);
    try std.testing.expectEqual([2]u32{ 0x80C8_0000, 0x100 }, templateStyle(&data));
    std.mem.writeInt(u32, data[0..4], 0xFFFF_0001, .little);
    std.mem.writeInt(u32, data[8..12], 0x100, .little);
    std.mem.writeInt(u32, data[12..16], 0x9000_0000, .little);
    try std.testing.expectEqual([2]u32{ 0x9000_0000, 0x100 }, templateStyle(&data));
    try std.testing.expectEqual([2]u32{ 0, 0 }, templateStyle(data[0..10]));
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
    const saved_count = ctrl_texts.count;
    defer ctrl_texts.count = saved_count;
    ctrl_texts.count = 0;

    ctrl_texts.set(9101, "4294967296"); // 2^32: wraps to 0 under `*% 10`
    var translated: i32 = -1;
    try std.testing.expectEqual(@as(u32, 0), GetDlgItemInt(0, 9101, @intFromPtr(&translated), 0));
    try std.testing.expectEqual(@as(i32, 0), translated);

    ctrl_texts.set(9102, "4294967295"); // maxInt(u32): still a clean parse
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

test "control text copies never splits a UTF-8 sequence" {
    const testing = std.testing;
    // "caf\xC3\xA9" (cafe with e-acute): a 4-byte copy-out must not
    // deliver the lone lead byte 0xC3 to the ANSI/Wide conversions.
    defer ctrl_texts.remove(9203);
    ctrl_texts.set(9203, "caf\xC3\xA9");
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("caf", ctrl_texts.copy(9203, &small));
}
