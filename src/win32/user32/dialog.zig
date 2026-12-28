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
const kernel32_error = @import("../kernel32/error.zig");
const resource = @import("resource.zig");
const pe_resources = @import("../../pe_resources.zig");
const RT_DIALOG = pe_resources.RT_DIALOG;
const menu = @import("menu.zig");
const display = @import("display.zig");
const owner_draw = @import("owner_draw.zig");
const icon = @import("icon.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const spin = @import("spin.zig");
const propsheet = @import("../comctl32/propsheet.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const dialog_parser = @import("../../loader/dialog_parser.zig");

/// Bytes a dialog keeps for its procedure: DWL_MSGRESULT, DWL_DLGPROC, DWL_USER,
/// and what Windows itself uses.
pub const DLGWINDOWEXTRA = 30;
pub const DIALOG_HWND: usize = 0x00000456;

/// One running DialogBox call, on its own stack frame. A dialog can open
/// another, which waits in front of it.
const Modal = struct { command: ?*const fn (usize, usize) void = null, hwnd: usize = 0, result: isize = 0, ended: std.atomic.Value(bool) = .init(false), outer: ?*Modal };
/// The innermost one. Guest threads only.
var modal: ?*Modal = null;

pub fn MessageBoxA(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return messageBox(lpText, lpCaption, uType, false);
}

pub fn MessageBoxW(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return messageBox(lpText, lpCaption, uType, true);
}

/// The language of the buttons is not used.
pub fn MessageBoxExA(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32, _: u16) callconv(w32cc.WINAPI) i32 {
    return MessageBoxA(hWnd, lpText, lpCaption, uType);
}

/// The language of the buttons is not used.
pub fn MessageBoxExW(hWnd: usize, lpText: usize, lpCaption: usize, uType: u32, _: u16) callconv(w32cc.WINAPI) i32 {
    return MessageBoxW(hWnd, lpText, lpCaption, uType);
}

/// No caption reads "Error", as Windows has it.
fn messageBox(lpText: usize, lpCaption: usize, uType: u32, wide: bool) i32 {
    var caption_buf: [256]u8 = undefined;
    var text_buf: [2048]u8 = undefined;
    const caption = if (lpCaption != 0) user32.guestText(lpCaption, wide, &caption_buf) else "Error";
    const text = if (lpText != 0) user32.guestText(lpText, wide, &text_buf) else "";
    if (trace.enable_tracing) trace.print("USER32: MessageBox(caption='{s}', text='{s}')\n", .{ caption, text });
    window.paintPending();
    return renderer.showMessageBoxTyped(caption, text, uType);
}

pub fn MessageBoxIndirectA(lpmbp: usize) callconv(w32cc.WINAPI) i32 {
    return messageBoxIndirect(lpmbp, false);
}

pub fn MessageBoxIndirectW(lpmbp: usize) callconv(w32cc.WINAPI) i32 {
    return messageBoxIndirect(lpmbp, true);
}

/// Partially implemented: a text or caption named by a resource id fails, and
/// the custom icon, help callback and language are not used.
fn messageBoxIndirect(lpmbp: usize, wide: bool) i32 {
    if (lpmbp == 0) return 0;
    const params: *align(1) const [10]u32 = @ptrFromInt(trace.addr(lpmbp)); // MSGBOXPARAMS
    const text = params[3];
    const caption = params[4];
    for ([_]u32{ text, caption }) |string| if (string != 0 and string < 0x10000) {
        kernel32_error.SetLastError(120); // ERROR_CALL_NOT_IMPLEMENTED
        return 0;
    };
    return messageBox(text, caption, params[5], wide);
}

/// Shows a modal dialog of a template resource and blocks until EndDialog.
/// Returns its result, or -1 when a hook forbids the dialog.
pub fn DialogBoxParamA(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, resource.find(RT_DIALOG, hInstance, lpTemplateName, false), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

pub fn DialogBoxParamW(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, resource.find(RT_DIALOG, hInstance, lpTemplateName, true), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

/// DialogBoxParam for a template in memory (A and W: a template is Unicode).
pub fn DialogBoxIndirectParam(hInstance: usize, hDialogTemplate: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: isize) callconv(w32cc.WINAPI) isize {
    return dialogBox(hInstance, templateInMemory(hDialogTemplate), hWndParent, lpDialogFunc, @bitCast(dwInitParam));
}

/// A template the guest points at. It has no length of its own: the parser reads
/// as far as the control count tells it, within the guest's memory.
pub fn templateInMemory(ptr: usize) ?[]const u8 {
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
    items: []const Item = &.{},

    const Item = struct {
        /// Past 0xFFFF for a control without an id of its own.
        id: u32,
        /// The id in the template when another control has it too.
        ctrl_id: ?u16 = null,
        style: u32,
        exstyle: u32 = 0,
        class: []const u8,
        text: []const u8,
        /// The icon or bitmap a static shows, when that has a number.
        resource: u16 = 0,
        x: i32 = 0,
        y: i32 = 0,
        cx: i32 = 0,
        cy: i32 = 0,
        /// Its place in pixels: MapDialogRect.
        fn pixels(item: Item) user32.RECT {
            var rect: user32.RECT = .{ .left = item.x, .top = item.y, .right = item.x +| item.cx, .bottom = item.y +| item.cy };
            _ = stub_MapDialogRect(0, x86_memory.hostToGuest(@intFromPtr(&rect)));
            return rect;
        }
    };
};

/// Popup dialogs on screen, the one in front last. The frontends know the controls
/// of that one only, so closing it shows the one below again.
const Popup = struct {
    hwnd: usize,
    json: []const u8,
    /// The client area, once it has another size than the template's.
    size: ?[2]i32 = null,
};
var popups: [8]Popup = undefined;
var popup_count: usize = 0;

/// What a frontend shows a window in: the main window, the dialog in front, or
/// nothing for one in a dialog behind that. `root` is that window or dialog.
pub const Surface = struct { root: usize, kind: enum { window, dialog, none } };

pub fn surfaceOf(hwnd: usize) Surface {
    var root = hwnd;
    for (0..user32.MAX_WINDOWS) |_| {
        for (popups[0..popup_count], 1..) |popup, n| if (popup.hwnd == root) return .{ .root = root, .kind = if (n == popup_count) .dialog else .none };
        const info = user32.snapshotWindowInfo(root) orelse break;
        if (info.parent == 0 or root == user32.getGlobalHwnd()) break;
        root = info.parent;
    }
    return .{ .root = root, .kind = .window };
}

/// The dialog in front, 0 for none.
pub fn frontPopup() usize {
    return if (popup_count > 0) popups[popup_count - 1].hwnd else 0;
}

fn findPopup(hwnd: usize) ?*Popup {
    for (popups[0..popup_count]) |*popup| if (popup.hwnd == hwnd) return popup;
    return null;
}

pub fn isPopup(hwnd: usize) bool {
    return findPopup(hwnd) != null;
}

/// Shows the new size of the client area of a popup dialog.
pub fn popupResized(hwnd: usize, width: i32, height: i32) void {
    const popup = findPopup(hwnd) orelse return;
    popup.size = .{ width, height };
    if (frontPopup() == hwnd) renderer.sizeDialog(width, height);
}

fn openPopup(hwnd: usize, json: []const u8) void {
    user32.command_target.store(hwnd, .release);
    renderer.on_cancel_dialog = &cancelPopup;
    const infos = user32.snapshotAllWindowInfo();
    forgetControls(infos.entries[0..infos.count], hwnd);
    renderer.showDialog(json, popup_count);
    if (popup_count == popups.len) return;
    popups[popup_count] = .{ .hwnd = hwnd, .json = runtime.gpa().dupe(u8, json) catch return };
    popup_count += 1;
}

/// The close button of the dialog in front: IDCANCEL, which its procedure may
/// refuse. Nothing happens while the Cancel button is disabled.
fn cancelPopup() void {
    const IDCANCEL = 2;
    const cancel = user32.snapshotWindowInfo(user32.childWithId(user32.commandTarget(), IDCANCEL));
    if (cancel) |button| if ((@as(u32, @bitCast(button.style)) & DLGKB_WS_DISABLED) != 0) return;
    user32.postCommand(IDCANCEL);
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
    runtime.gpa().free(popups[index].json);
    popup_count -= 1;
    std.mem.copyForwards(Popup, popups[index..popup_count], popups[index + 1 .. popup_count + 1]);
    if (index != popup_count) return;
    renderer.closeDialog(popup_count);
    const infos = user32.snapshotAllWindowInfo();
    forgetControls(infos.entries[0..infos.count], hwnd);
    const below: Popup = if (popup_count > 0) popups[popup_count - 1] else .{ .hwnd = 0, .json = "" };
    user32.command_target.store(below.hwnd, .release);
    if (below.hwnd != 0) renderer.showDialog(below.json, popup_count - 1) else renderer.on_cancel_dialog = null;
    if (below.size) |size| renderer.sizeDialog(size[0], size[1]);
    if (menu.GetMenu(below.hwnd) != 0) menu.showDialogBar(menu.GetMenu(below.hwnd));
    // The template has the first texts and marks, the controls the current ones.
    // The controls of the window have lost what was dropped for their namesakes.
    for (infos.entries[0..infos.count]) |*info| {
        if (info.parent == hwnd) continue;
        // The template does not have the controls the guest added.
        if (below.hwnd != 0 and window.surfaceOfControl(info) != null and (!info.template or info.parent != below.hwnd)) window.showControl(info);
        if (if (below.hwnd != 0) info.parent == below.hwnd else user32.childWithId(hwnd, info.id) != 0) message.showControlState(info);
    }
}

/// Records the controls of a template as windows, so that the guest finds,
/// reads and changes them like any other child. A WH_CBT hook hears of each.
/// False when it, or a control itself, refuses and the dialog does not go
/// without that control.
/// With `own_ids` the frontend knows each control by its handle: other parts of the
/// window may use the same ids.
fn addControls(hwnd: usize, hInstance: usize, template: *const Template, no_fail: bool, own_ids: bool) bool {
    for (template.items) |item| {
        const control = window.newChildHwnd();
        const class = window.classes.find(item.class);
        if (class == null and !window.isSystemClass(item.class) and !std.mem.eql(u8, item.class, "Unknown")) {
            kernel32_error.SetLastError(1407); // ERROR_CANNOT_FIND_WND_CLASS
            if (no_fail) continue else return false;
        }
        {
            user32.window_info_mutex.lock();
            defer user32.window_info_mutex.unlock();
            const info = user32.getWindowInfoLocked(control) orelse return true;
            const id: i32 = if (item.ctrl_id) |own| own else if (item.id >= 0xFFFF) -1 else @intCast(item.id); // IDC_STATIC
            info.* = .{ .hwnd = control, .id = @intCast(if (own_ids) control else item.id), .ctrl_id = id, .style = @bitCast(item.style | w32.WS_CHILD), .exstyle = @bitCast(item.exstyle), .parent = hwnd, .template = true, .rect = item.pixels() };
            if (class) |c| {
                info.class = c.atom;
                info.proc = c.class.lpfnWndProc;
            }
        }
        message.setControlClass(control, item.class);
        window.foldCombo(control);
        user32.hwnd_texts.set(control, item.text);
        if (std.ascii.eqlIgnoreCase(item.class, "Static")) user32.updateWindowInfo(control, .picture, if (item.resource != 0) icon.named(item.style, hInstance, item.resource) else icon.titled(item.style, hInstance, item.text));
        if (class == null and !hook.installed(hook.WH_CBT)) continue;
        if (creationAllowed(control, hInstance, hwnd, item.ctrl_id orelse @min(item.id, 0xFFFF), item.style | w32.WS_CHILD, item.exstyle, item, class != null)) continue;
        _ = window.stub_DestroyWindow(control);
        if (!no_fail) return false;
    }
    return true;
}

/// Whether the main window is there: made by CreateWindowEx or as a dialog. A
/// hidden one of a system class only takes messages, as Calculator's does.
fn hasMainWindow() bool {
    const main_hwnd = user32.getGlobalHwnd();
    if (main_hwnd == 0x123) return (user32.getWindowStyle() & user32.WS_VISIBLE) != 0 or window.main_class.load(.acquire) != 0;
    return main_hwnd != 0 and user32.findWindowInfo(main_hwnd) != null;
}

/// A resource name as the resource calls take it: an ordinal or a guest string.
fn nameArgument(name: dialog_parser.Name) usize {
    return switch (name) {
        .none => 0,
        .ordinal => |ordinal| ordinal,
        .string => |units| x86_memory.hostToGuest(@intFromPtr(units.ptr)),
    };
}

/// Makes a dialog the main window, as CreateWindowEx does with its own. `area` is
/// the client area the template gives it.
fn becomeMain(hwnd: usize, hInstance: usize, style: u32, exstyle: u32, area: user32.RECT, menu_name: dialog_parser.Name, class: ?window.ClassTable.Entry) void {
    user32.setGlobalHwnd(hwnd);
    user32.updateWindowInfo(hwnd, .rect, null);
    user32.setWindowStyle(style);
    user32.setWindowExStyle(exstyle);
    window.main_class.store(if (class) |c| c.atom else 0, .release);
    user32.setGlobalWndproc(if (class) |c| c.class.lpfnWndProc else 0);
    user32.setWndclassBgBrush(if (class) |c| c.class.hbrBackground else @truncate(display.GetSysColorBrush(15))); // COLOR_3DFACE
    window.fillFramebuf(display.GetSysColor(15));
    if (menu_name != .none) menu.showBar(menu.loadMenu(resource.find(pe_resources.RT_MENU, hInstance, nameArgument(menu_name), true)));
    user32.setWindowX(area.left);
    user32.setWindowY(area.top);
    window.setClientSize(area.right - area.left, area.bottom - area.top);
    // Controls of the program's own classes paint on it. The page has them as text.
    if (renderer.placesControls()) renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
}

/// Creates a dialog with its controls, sends WM_INITDIALOG and activates it.
/// Returns 0 when there is no such template or a WH_CBT hook forbids it. A program whose first window is a
/// modeless dialog has it as its main window; other dialogs pop up over that,
/// apart from child dialogs, which are part of it.
pub fn createDialog(hInstance: usize, data: ?[]const u8, owner: usize, proc: usize, init_param: usize, running: ?*Modal) usize {
    const allocator = runtime.gpa();
    const bytes = data orelse {
        kernel32_error.SetLastError(1814); // ERROR_RESOURCE_NAME_NOT_FOUND
        return 0;
    };
    const json = (dialog_parser.parseDialogData(allocator, bytes) catch |err| {
        log.warn("dialog: parsing the template failed: {t}", .{err});
        return 0;
    }) orelse return 0;
    defer allocator.free(json);
    const parsed = std.json.parseFromSlice(Template, allocator, json, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    const template = &parsed.value;
    const style, const exstyle = templateStyle(bytes);

    const names = dialog_parser.parseNames(bytes);
    var class_buf: [256]u8 = undefined;
    const class_name = if (names.class == .string) user32.guestText(nameArgument(names.class), true, &class_buf) else "";
    const class = if (names.class == .ordinal) window.classes.findAtom(names.class.ordinal) else window.classes.find(class_name);
    // Without a class of the program's own, that of dialogs, which has no
    // WM_CREATE for the guest.
    const CW_USEDEFAULT16 = 0x8000;
    const x: i16 = @bitCast(@as(u16, @truncate(@as(u32, @bitCast(template.x)))));
    const y: i16 = @bitCast(@as(u16, @truncate(@as(u32, @bitCast(template.y)))));
    const frame: Template.Item = .{ .id = 0, .style = style, .class = if (class != null) class_name else "", .text = template.title, .x = if (template.x == CW_USEDEFAULT16) 0 else x, .y = y, .cx = template.cx, .cy = template.cy };

    user32.addWindowThread(@import("../kernel32/process.zig").GetCurrentThreadId());
    // The first modal dialog has a fixed handle, which the window text calls know.
    var hwnd = DIALOG_HWND;
    if (running == null or user32.findWindowInfo(hwnd) != null) {
        hwnd = @atomicRmw(usize, &next_dialog_hwnd, .Add, 1, .monotonic);
        while (user32.findWindowInfo(hwnd) != null) hwnd = @atomicRmw(usize, &next_dialog_hwnd, .Add, 1, .monotonic);
    }
    {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        if (user32.getWindowInfoLocked(hwnd)) |info| {
            // DialogBox shows its dialog whatever the template says.
            info.* = .{ .hwnd = hwnd, .proc = if (class) |c| c.class.lpfnWndProc else proc, .no_proc = class == null and proc == 0, .class = if (class) |c| c.atom else 0, .style = @bitCast(style | if (running != null) user32.WS_VISIBLE else 0), .exstyle = @bitCast(exstyle), .parent = owner, .rect = frame.pixels() };
            std.mem.writeInt(u32, info.extra[4..8], @truncate(proc), .little); // DWL_DLGPROC
        }
    }
    if (running) |m| m.hwnd = hwnd;
    if (trace.enable_tracing) trace.print("USER32: dialog {x} owner={x} dlgproc={x} controls={d}\n", .{ hwnd, owner, proc, template.items.len });

    if (!creationAllowed(hwnd, hInstance, owner, 0, style, exstyle, frame, class != null)) {
        user32.removeWindowInfo(hwnd);
        return 0;
    }
    const is_page = style & w32.WS_CHILD != 0 and isPopup(owner);
    const is_main = running == null and !is_page and !hasMainWindow();
    if (is_main) becomeMain(hwnd, hInstance, style, exstyle, frame.pixels(), names.menu, class);
    const DS_NOFAILCREATE = 0x10;
    // The page cannot hide a control, so there a child dialog replaces what the
    // window shows.
    const is_part = !is_main and running == null and (style & w32.WS_CHILD) != 0 and renderer.placesControls();
    if (!addControls(hwnd, hInstance, template, (style & DS_NOFAILCREATE) != 0, is_part)) {
        _ = window.stub_DestroyWindow(hwnd);
        if (is_main) user32.setGlobalHwnd(0);
        return 0;
    }
    if (is_part) {
        const infos = user32.snapshotAllWindowInfo();
        for (infos.entries[0..infos.count]) |*info| if (info.parent == hwnd) window.showControl(info);
    } else if (running != null or (!is_main and (style & w32.WS_CHILD) == 0)) {
        openPopup(hwnd, json);
        const bar = if (names.menu != .none and renderer.placesControls()) menu.loadMenu(resource.find(pe_resources.RT_MENU, hInstance, nameArgument(names.menu), true)) else 0;
        user32.updateWindowInfo(hwnd, .menu, bar);
        if (bar != 0) menu.showDialogBar(bar);
    } else {
        renderer.showControls(json);
        // Whatever its style: PuTTY's becomes visible by a WM_SETREDRAW that
        // answers a notification, and those are not sent.
        renderer.showWindow(true);
    }
    defer dressControls(hwnd);
    const made = user32.snapshotAllWindowInfo();
    for (made.entries[0..made.count]) |*info| if (info.parent == hwnd and message.isOfClass(info.hwnd, "msctls_updown32")) spin.adopt(info.hwnd);

    // The first control with WS_TABSTOP gets the focus, unless WM_INITDIALOG
    // moves it and returns FALSE. A dialog that may not be activated leaves the
    // focus where it was, and one without a procedure gives it to no control.
    const focused = user32.getFocusedHwnd();
    const first = nextTabStop(hwnd, 0, false);
    const keep_default = sendToDialog(hwnd, 0x0110, first, @bitCast(init_param)) != 0; // WM_INITDIALOG
    if (user32.findWindowInfo(hwnd) == null) return hwnd; // The guest destroyed it.
    if ((style & w32.WS_CHILD) == 0 and !hook.allowsActivate(hwnd, if (is_main) 0 else user32.getGlobalHwnd())) {
        if (user32.getFocusedHwnd() != focused) _ = window.stub_SetFocus(focused);
    } else if (first != 0 and proc != 0 and (keep_default or user32.getFocusedHwnd() == focused)) {
        _ = window.stub_SetFocus(first);
        if (user32.snapshotWindowInfo(first)) |info| renderer.focusControl(info.id, true);
    }
    return hwnd;
}

/// Shows the pictures of the controls, and asks the parent for what a template does
/// not say of them: their colors and what the owner draws.
fn dressControls(hwnd: usize) void {
    if (!renderer.placesControls()) return;
    const infos = user32.snapshotAllWindowInfo();
    for (infos.entries[0..infos.count]) |*info| {
        if (info.parent != hwnd or !info.template) continue;
        owner_draw.invalidate(info.hwnd);
        @import("ctl_color.zig").ask(info.hwnd);
    }
}

/// Whether `hwnd` is, or was, the handle of a dialog.
pub fn wasDialog(hwnd: usize) bool {
    return hwnd >= DIALOG_HWND and hwnd < @max(DIALOG_HWND + 1, @atomicLoad(usize, &next_dialog_hwnd, .monotonic));
}

/// DM_GETDEFID and DM_SETDEFID, null for any other message.
pub fn defaultButton(hDlg: usize, msg: u32, id: usize) ?isize {
    const DM_GETDEFID = 0x0400;
    const DM_SETDEFID = 0x0401;
    if (msg != DM_GETDEFID and msg != DM_SETDEFID) return null;
    const BM_SETSTYLE = 0x00F4;
    const BS_DEFPUSHBUTTON = 1;
    const all = user32.snapshotAllWindowInfo();
    const marked = for (all.entries[0..all.count]) |*info| {
        if (info.parent == hDlg and @as(u32, @bitCast(info.style)) & 0xF == BS_DEFPUSHBUTTON and message.isButton(info.hwnd)) break info;
    } else null;
    if (msg == DM_GETDEFID) {
        const DC_HASDEFID = 0x534B;
        return if (marked) |button| DC_HASDEFID << 16 | @as(isize, @as(u16, @truncate(@as(u32, @bitCast(button.ctrl_id))))) else 0;
    }
    const next = user32.childWithId(hDlg, @bitCast(@as(u32, @truncate(id))));
    if (marked) |button| if (button.hwnd != next) {
        _ = message.SendMessageA(button.hwnd, BM_SETSTYLE, 0, 1);
    };
    if (next != 0 and message.isButton(next)) _ = message.SendMessageA(next, BM_SETSTYLE, BS_DEFPUSHBUTTON, 1);
    return 1;
}

/// Asks the WH_CBT hook, which may subclass the window, and with `create` the
/// window itself. `item` has its place in dialog units; no class name is the
/// class of dialogs.
fn creationAllowed(hwnd: usize, hInstance: usize, parent: usize, id: usize, style: u32, exstyle: u32, item: Template.Item, create: bool) bool {
    const WC_DIALOG: usize = 0x8002; // the class atom
    const strings: [*]u8 = @ptrCast(shared.raw_alloc(512) orelse return true);
    defer shared.raw_free(strings);
    const title = strings[0..256];
    const class = strings[256..512];
    title[ansi.fromUtf8(item.text, title[0..255]).len] = 0;
    class[ansi.fromUtf8(item.class, class[0..255]).len] = 0;
    const place = item.pixels();
    const cs = window.newCreateStruct(exstyle, style, place.left, place.top, place.right - place.left, place.bottom - place.top, parent, id, .{
        .class = if (item.class.len == 0) WC_DIALOG else x86_memory.hostToGuest(@intFromPtr(class)),
        .name = x86_memory.hostToGuest(@intFromPtr(title)),
        .instance = hInstance,
        .param = 0,
    }) orelse return true;
    defer shared.raw_free(@ptrCast(cs));
    const address = x86_memory.hostToGuest(@intFromPtr(cs));
    return hook.allowsCreate(hwnd, address) and (!create or window.sendCreate(user32.getWndProc(hwnd) orelse 0, hwnd, address));
}

/// Calls the dialog's procedure, or the one a hook or the guest put before it.
fn sendToDialog(hwnd: usize, msg: u32, wParam: usize, lParam: isize) isize {
    const info = user32.snapshotWindowInfo(hwnd) orelse return 0;
    if (info.proc == 0) {
        var next = modal;
        while (next) |m| : (next = m.outer) if (m.hwnd == hwnd and msg == w32.WM_COMMAND) if (m.command) |run| {
            run(hwnd, wParam & 0xFFFF);
            return 1;
        };
        return propsheet.handle(hwnd, msg, wParam, lParam) orelse 0;
    }
    var err_flag: u32 = 0;
    const result = user32.callWndProcSafe(info.proc, hwnd, msg, wParam, lParam, &err_flag);
    // What DefDlgProc makes of a WM_CLOSE the dialog procedure leaves to it.
    if (msg == w32.WM_CLOSE and result == 0 and info.proc == std.mem.readInt(u32, info.extra[4..8], .little)) cancelPopup();
    return result;
}

/// Runs a modal dialog of our own. `opened` is called once it is there and `command` with
/// the ids of its controls; without that its messages go to `propsheet.handle`. -1 when it
/// could not be made.
pub fn runHosted(hInstance: usize, data: []const u8, owner: usize, with: anytype, comptime opened: fn (@TypeOf(with), usize) void, command: ?*const fn (usize, usize) void) isize {
    var self: Modal = .{ .outer = modal, .command = command };
    modal = &self;
    defer modal = self.outer;
    const hwnd = createDialog(hInstance, data, owner, 0, 0, &self);
    if (hwnd == 0) return -1;
    opened(with, hwnd);
    modalMessageLoop(&self);
    if (user32.findWindowInfo(hwnd) != null) _ = window.stub_DestroyWindow(hwnd);
    return self.result;
}

/// Gives the first control of a dialog that takes it the focus.
pub fn focusFirst(hwnd: usize) void {
    const first = nextTabStop(hwnd, 0, false);
    if (first == 0) return;
    _ = window.stub_SetFocus(first);
    if (user32.snapshotWindowInfo(first)) |info| renderer.focusControl(info.id, true);
}

fn dialogBox(hInstance: usize, data: ?[]const u8, owner: usize, proc: usize, init_param: usize) isize {
    // EndDialog may be called from within WM_INITDIALOG, so this precedes it.
    var self: Modal = .{ .outer = modal };
    modal = &self;
    defer modal = self.outer;
    const hwnd = createDialog(hInstance, data, owner, proc, init_param, &self);
    if (hwnd == 0) return -1;
    modalMessageLoop(&self);
    if (user32.findWindowInfo(hwnd) != null) _ = window.stub_DestroyWindow(hwnd);
    if (trace.enable_tracing) trace.print("USER32: modal dialog {x} returns {d}\n", .{ hwnd, self.result });
    return self.result;
}

/// Modal message loop, until EndDialog or until the dialog is destroyed. The
/// hooks see each message before the dialog, as they would from GetMessage.
fn modalMessageLoop(self: *const Modal) void {
    const hwnd = self.hwnd;
    while (true) {
        const epoch = user32.queue_event.current();
        if (self.ended.load(.acquire) or user32.findWindowInfo(hwnd) == null) return;
        var msg = takeModalMessage() orelse {
            // Avoid busy-waiting; the wait is simulated time under a virtual
            // clock, so a modal dialog advances the guest's timeline the same
            // way on every replay.
            _ = user32.queue_event.idle(epoch, null, 1 * std.time.ns_per_ms);
            continue;
        };
        if (!hook.filterMessage(&msg, true) or hook.takesDialogMessage(&msg)) continue;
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
        if (!user32.callTimerProc(msg) and !message.takeNotice(&msg)) _ = sendToDialog(hwnd, msg.message, msg.wParam, @as(i32, @bitCast(msg.lParam)));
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

/// Ends the modal dialog `hDlg`. Its DialogBox call returns once the dialogs in
/// front of it have ended.
pub fn EndDialog(hDlg: usize, nResult: isize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: EndDialog({x}, result={d})\n", .{ hDlg, nResult });
    var next = modal;
    while (next) |m| : (next = m.outer) {
        if (m.hwnd != hDlg) continue;
        m.result = nResult;
        m.ended.store(true, .release);
        user32.wakeQueue(); // Another thread may run the dialog.
        return 1;
    }
    return 0;
}

pub fn GetDlgItem(hDlg: usize, nIDDlgItem: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: GetDlgItem(id={d})\n", .{nIDDlgItem});
    const control = user32.childWithId(hDlg, nIDDlgItem);
    if (control == 0) kernel32_error.SetLastError(1421); // ERROR_CONTROL_ID_NOT_FOUND
    return control;
}

fn setItemText(hDlg: usize, id: i32, text: []const u8) i32 {
    const control = GetDlgItem(hDlg, id);
    if (control == 0) return 0;
    window.showText(control, text);
    return 1;
}

/// SetDlgItemText: no string empties the control.
fn setGuestItemText(hDlg: usize, id: i32, lpString: usize, wide: bool) i32 {
    if (lpString == 0) return setItemText(hDlg, id, "");
    const text = user32.dupGuestText(runtime.gpa(), lpString, wide) orelse return 0;
    defer runtime.gpa().free(text);
    return setItemText(hDlg, id, text);
}

/// GetDlgItemText: "" for a missing control.
fn getItemText(hDlg: usize, id: i32, lpString: usize, max: i32, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    const control = GetDlgItem(hDlg, id);
    return if (control == 0) copy("", lpString, max) else window.getWindowText(control, lpString, max, copy);
}

pub fn SetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    return setGuestItemText(hDlg, nIDDlgItem, lpString, false);
}

pub fn SetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize) callconv(w32cc.WINAPI) i32 {
    return setGuestItemText(hDlg, nIDDlgItem, lpString, true);
}

pub fn GetDlgItemTextA(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    return getItemText(hDlg, nIDDlgItem, lpString, cchMax, user32.copyAnsiToGuest);
}

pub fn GetDlgItemTextW(hDlg: usize, nIDDlgItem: i32, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    return getItemText(hDlg, nIDDlgItem, lpString, cchMax, user32.copyWideToGuest);
}

pub fn SendDlgItemMessageA(hDlg: usize, nIDDlgItem: i32, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    const control = GetDlgItem(hDlg, nIDDlgItem);
    return if (control == 0) 0 else message.SendMessageA(control, Msg, wParam, lParam);
}

pub fn SendDlgItemMessageW(hDlg: usize, nIDDlgItem: i32, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    const control = GetDlgItem(hDlg, nIDDlgItem);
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
    if (control == 0 or !message.setButtonCheckedOf(control, checked)) return false;
    renderer.updateControlChecked(message.controlIdOf(control), checked != 0);
    return true;
}

/// Check or uncheck a dialog button (BST_CHECKED = 1, BST_UNCHECKED = 0,
/// BST_INDETERMINATE = 2, as CheckDlgButton's uCheck). Returns nonzero on
/// success; real Win32 returns 0 only when the control does not exist.
pub fn stub_CheckDlgButton(hDlg: usize, nIDButton: i32, uCheck: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: CheckDlgButton(id={d}, check={d})\n", .{ nIDButton, uCheck });
    return @intFromBool(setChecked(hDlg, nIDButton, uCheck));
}

pub fn stub_CheckRadioButton(hDlg: usize, nIDFirstButton: i32, nIDLastButton: i32, nIDCheckButton: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: CheckRadioButton(first={d}, last={d}, check={d})\n", .{ nIDFirstButton, nIDLastButton, nIDCheckButton });
    var any = false;
    var id = nIDFirstButton;
    while (id <= nIDLastButton) : (id += 1) {
        if (setChecked(hDlg, id, @intFromBool(id == nIDCheckButton))) any = true;
    }
    return if (any) 1 else 0;
}

/// BST_CHECKED (1) / BST_UNCHECKED (0) / BST_INDETERMINATE (2) for a dialog
/// button; 0 when the control does not exist.
pub fn stub_IsDlgButtonChecked(hDlg: usize, nIDButton: i32) callconv(w32cc.WINAPI) u32 {
    return message.buttonChecked(GetDlgItem(hDlg, nIDButton)) orelse 0;
}

pub fn GetDlgItemInt(hDlg: usize, nIDDlgItem: i32, lpTranslated: usize, bSigned: i32) callconv(w32cc.WINAPI) u32 {
    var text_buf: [512]u8 = undefined;
    const text = message.getControlTextInto(GetDlgItem(hDlg, nIDDlgItem), &text_buf);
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
        // reporting translated=1 would report a value nobody typed.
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
    return createDialog(hInstance, resource.find(RT_DIALOG, hInstance, lpTemplateName, false), hWndParent, lpDialogFunc, dwInitParam, null);
}

pub fn CreateDialogParamW(hInstance: usize, lpTemplateName: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: usize) callconv(w32cc.WINAPI) usize {
    return createDialog(hInstance, resource.find(RT_DIALOG, hInstance, lpTemplateName, true), hWndParent, lpDialogFunc, dwInitParam, null);
}

/// CreateDialogParam for a template in memory (A and W: a template is Unicode).
pub fn CreateDialogIndirectParam(hInstance: usize, lpTemplate: usize, hWndParent: usize, lpDialogFunc: usize, dwInitParam: usize) callconv(w32cc.WINAPI) usize {
    return createDialog(hInstance, templateInMemory(lpTemplate), hWndParent, lpDialogFunc, dwInitParam, null);
}

pub fn SetDlgItemInt(hDlg: usize, nIDDlgItem: i32, uValue: u32, bSigned: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetDlgItemInt(id={d}, val={d})\n", .{ nIDDlgItem, uValue });
    // Format as a decimal string (signed when bSigned, else unsigned) and push
    // it through the same text path so GetDlgItemInt round-trips and the UI
    // shows the value.
    var buf: [16]u8 = undefined;
    const value: i64 = if (bSigned != 0) @as(i32, @bitCast(uValue)) else uValue;
    const text = std.mem.print(&buf, "{d}", .{value}) catch buf[0..0];
    return setItemText(hDlg, nIDDlgItem, text);
}

// Dialog utility

/// Sends WM_COMMAND to a dialog, as from its control `ctrl_id`.
fn sendDialogCommand(hDlg: usize, ctrl_id: u32) void {
    if (trace.enable_tracing) trace.print("USER32: IsDialogMessage -> WM_COMMAND({d}) to dialog {x}\n", .{ ctrl_id, hDlg });
    const control = if (std.math.cast(i32, ctrl_id)) |id| user32.childWithId(hDlg, id) else 0;
    _ = sendToDialog(hDlg, w32.WM_COMMAND, ctrl_id, @bitCast(control));
}

const DLGKB_WS_TABSTOP: u32 = 0x00010000;
const DLGKB_WS_VISIBLE = user32.WS_VISIBLE;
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
        // Both directions wrap modulo n. The backward walk is a subtraction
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
                const id = if (user32.snapshotWindowInfo(def_btn)) |info| @as(u16, @truncate(@as(u32, @bitCast(info.ctrl_id)))) else 1;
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
    if (hook.CallMsgFilter(lpMsg, 0) != 0) return 1; // MSGF_DIALOGBOX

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

/// The window procedure of a dialog: its dialog procedure (DWL_DLGPROC) and, for
/// what that leaves, the default. Partially implemented: apart from WM_CLOSE the
/// defaults are those of DefWindowProc.
pub fn DefDlgProcA(hDlg: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return askDialogProc(hDlg, Msg, wParam, lParam) orelse window.stub_DefWindowProcA(hDlg, Msg, wParam, lParam);
}

pub fn DefDlgProcW(hDlg: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return askDialogProc(hDlg, Msg, wParam, lParam) orelse window.DefWindowProcW(hDlg, Msg, wParam, lParam);
}

/// The result of a message the dialog procedure or the dialog manager handles.
fn askDialogProc(hDlg: usize, msg: u32, wParam: usize, lParam: isize) ?isize {
    const info = user32.snapshotWindowInfo(hDlg) orelse return 0;
    const procedure = std.mem.readInt(u32, info.extra[4..8], .little);
    // As the window procedure itself it has called this: asking it does not end.
    if (procedure != 0 and procedure != info.proc) {
        var err_flag: u32 = 0;
        const answer = user32.callWndProcSafe(procedure, hDlg, msg, wParam, lParam, &err_flag);
        switch (msg) {
            0x0110 => return answer, // WM_INITDIALOG
            // WM_VKEYTOITEM, CHARTOITEM, QUERYDRAGICON, COMPAREITEM, CTLCOLOR*:
            // the value itself, not whether there is one.
            0x002E, 0x002F, 0x0037, 0x0039, 0x0132...0x0138 => if (answer != 0) return answer,
            else => if (answer != 0) {
                const now = user32.snapshotWindowInfo(hDlg) orelse return 0;
                return std.mem.readInt(i32, now.extra[0..4], .little); // DWL_MSGRESULT
            },
        }
    }
    // Not with the brush of the class.
    if (msg == w32.WM_ERASEBKGND) return window.eraseDialog(hDlg, wParam);
    if (msg != w32.WM_CLOSE) return null;
    cancelPopup();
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
        fn mul(v: i32, num: i64, comptime den: i64) i32 {
            comptime std.debug.assert(den > 0);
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
        try testing.expect(addControls(dlg, 0, &template, false, false));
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

test "EndDialog ends the dialog it names" {
    var outer: Modal = .{ .hwnd = 0x5B20, .outer = modal };
    var inner: Modal = .{ .hwnd = 0x5B21, .outer = &outer };
    defer modal = outer.outer;
    modal = &inner;
    const epoch = user32.queue_event.current();
    try std.testing.expectEqual([2]i32{ 1, 0 }, [2]i32{ EndDialog(0x5B20, 7), EndDialog(0x5B22, 8) });
    try std.testing.expect(outer.ended.load(.acquire) and outer.result == 7 and !inner.ended.load(.acquire));
    // The loop of the dialog waits for this without a time limit.
    try std.testing.expect(user32.queue_event.current() != epoch);
}

test "the close button of a dialog sends IDCANCEL unless Cancel is disabled" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const testing = std.testing;
    const saved = user32.pending_command;
    defer user32.pending_command = saved;
    const hwnd: usize = 0x5B30;
    user32.getWindowInfo(hwnd).?.* = .{ .hwnd = hwnd };
    openPopup(hwnd, "{}");
    defer _ = window.stub_DestroyWindow(hwnd); // takes the popup with it
    for ([_]u32{ 0, DLGKB_WS_DISABLED }) |state| {
        const button = window.CreateWindowExA(0, @intFromPtr("Button"), @intFromPtr("Cancel"), w32.WS_CHILD | state, 0, 0, 9, 9, hwnd, 2, 0, 0);
        defer _ = window.stub_DestroyWindow(button);
        user32.pending_command = null;
        renderer.on_cancel_dialog.?();
        try testing.expectEqual(@as(?u32, if (state == 0) 2 else null), user32.pending_command);
    }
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

test "GetDlgItem finds every 16-bit control id and no missing one" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    const dlg: usize = 0x5B40;
    for ([_]i32{ 1, 0x3E8, 0xFFFF }) |id| {
        try std.testing.expectEqual(@as(usize, 0), GetDlgItem(dlg, id));
        const control = window.CreateWindowExA(0, @intFromPtr("Static"), 0, w32.WS_CHILD, 0, 0, 9, 9, dlg, @intCast(id), 0, 0);
        defer _ = window.stub_DestroyWindow(control);
        try std.testing.expectEqual(control, GetDlgItem(dlg, id));
        try std.testing.expectEqual(id, GetDlgCtrlID(control));
    }
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), SetDlgItemTextA(dlg, 1, @intFromPtr("x")));
    try std.testing.expectEqual(@as(u32, 1421), kernel32_error.GetLastError());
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
    // Scaling every edge would make the width grow with the offset; the size
    // scales, and the origin scales.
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

pub fn stub_WinHelpA(hWndMain: usize, lpszHelp: usize, uCommand: u32, dwData: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ hWndMain, lpszHelp, uCommand, dwData };
    if (trace.enable_tracing) trace.print("USER32: WinHelpA\n", .{});
    return 0; // There is no help viewer.
}

test "GetDlgItemInt reports an overflowing decimal as untranslated" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const dlg: usize = 0x5B41;
    const control = window.CreateWindowExA(0, @intFromPtr("Static"), 0, w32.WS_CHILD, 0, 0, 9, 9, dlg, 9101, 0, 0);
    defer _ = window.stub_DestroyWindow(control);
    var translated: i32 = -1;
    // 2^32 wraps to 0 under `*% 10`; maxInt(u32) is still a clean parse.
    _ = SetDlgItemTextA(dlg, 9101, @intFromPtr("4294967296"));
    try std.testing.expectEqual(@as(u32, 0), GetDlgItemInt(dlg, 9101, @intFromPtr(&translated), 0));
    try std.testing.expectEqual(@as(i32, 0), translated);

    _ = SetDlgItemTextA(dlg, 9101, @intFromPtr("4294967295"));
    translated = -1;
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), GetDlgItemInt(dlg, 9101, @intFromPtr(&translated), 0));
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
    // without `% n` would be past the end of the collected children.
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
    user32.window_info_table[saved_count] = .{ .hwnd = 0xB001, .id = 9201, .ctrl_id = 9201, .style = @bitCast(w32.WS_CHILD | 3), .parent = dlg };
    user32.window_info_table[saved_count + 1] = .{ .hwnd = 0xB002, .id = 9202, .ctrl_id = 9202, .style = @bitCast(w32.WS_CHILD | 9), .parent = dlg };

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
    defer user32.hwnd_texts.remove(9203);
    user32.hwnd_texts.set(9203, "caf\xC3\xA9");
    var small: [4]u8 = undefined;
    try testing.expectEqualStrings("caf", user32.hwnd_texts.copy(9203, &small));
}
