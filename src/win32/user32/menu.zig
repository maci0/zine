const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const window = @import("window.zig");
const dialog = @import("dialog.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const resource = @import("resource.zig");
const RT_MENU = @import("../../pe_resources.zig").RT_MENU;
const json_escape = @import("../../json_escape.zig");
const renderer = @import("../../gui/renderer.zig");
const runtime = @import("../../runtime.zig");
/// Guards the popup-menu table, item-state table, and handle counter in
/// this module: guest threads may call menu APIs concurrently, and each is
/// check-then-insert on its count or a read-modify-write counter.
var menu_mutex = runtime.Mutex{};

/// The main window's menu bar, 0 for none. Written under `menu_mutex`.
var bar: usize = 0;

/// Only the main window and dialogs have a menu bar.
pub fn GetMenu(hWnd: usize) callconv(w32cc.WINAPI) usize {
    if (hWnd != user32.getGlobalHwnd()) return if (user32.snapshotWindowInfo(hWnd)) |info| info.menu else 0;
    menu_mutex.lock();
    defer menu_mutex.unlock();
    return bar;
}

pub const WM_INITMENU = 0x0116;
pub const WM_INITMENUPOPUP = 0x0117;

/// The user opens the menu bar. FLTK opens the menus under it on its own, so the
/// program hears of all of them at once. False when there is no program to ask.
pub fn barOpens() bool {
    const message = @import("message.zig");
    const front = user32.commandTarget();
    const hwnd = if (GetMenu(front) != 0) front else user32.getGlobalHwnd();
    const menu = GetMenu(hwnd);
    if (hwnd == 0 or menu == 0) return false;
    user32.postMessageTo(hwnd, WM_INITMENU, menu, 0);
    tellPopups(hwnd, menu, 4, true);
    user32.postMessageTo(hwnd, message.WM_NOTIFY, 0, message.menu_notice);
    return true;
}

/// WM_INITMENUPOPUP for the menus under `menu`, posted or sent.
fn tellPopups(hwnd: usize, menu: usize, depth: u32, post: bool) void {
    var popups: [32]struct { menu: usize, position: isize } = undefined;
    var count: usize = 0;
    {
        menu_mutex.lock();
        defer menu_mutex.unlock();
        const pm = findPopupMenuLocked(menu) orelse return;
        for (pm.items[0..pm.count], 0..) |item, i| {
            if (item.flags & MF_POPUP == 0 or count == popups.len) continue;
            popups[count] = .{ .menu = @as(u32, @bitCast(item.id)), .position = @intCast(i) };
            count += 1;
        }
    }
    for (popups[0..count]) |popup| {
        if (post) {
            user32.postMessageTo(hwnd, WM_INITMENUPOPUP, popup.menu, popup.position);
        } else {
            _ = @import("message.zig").SendMessageA(hwnd, WM_INITMENUPOPUP, popup.menu, popup.position);
        }
        if (depth > 1) tellPopups(hwnd, popup.menu, depth - 1, post);
    }
}

/// Changes to the bar show at once, so there is nothing left to draw.
pub fn stub_DrawMenuBar(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: DrawMenuBar\n", .{});
    return 1;
}

pub fn SetMenu(hWnd: usize, hMenu: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetMenu({x})\n", .{hMenu});
    if (hWnd != user32.getGlobalHwnd()) {
        // The page shows dialogs without a menu.
        if (!renderer.placesControls() or !dialog.isPopup(hWnd)) return 0;
        window.setDialogMenu(hWnd, hMenu);
        if (dialog.frontPopup() == hWnd) showDialogBar(hMenu);
        return 1;
    }
    const had_menu = user32.getWindowHasMenu();
    showBar(hMenu);
    if (had_menu != (hMenu != 0)) window.menuBarChanged(hWnd);
    return 1;
}

/// Makes `hMenu` the menu bar of the main window and hands it to the frontends.
pub fn showBar(hMenu: usize) void {
    user32.setWindowHasMenu(hMenu != 0);
    {
        menu_mutex.lock();
        defer menu_mutex.unlock();
        // main.zig shows the program's first menu before there is a window.
        if (hMenu == 0 and bar == 0 and renderer.dynamic_menu_json == null) return;
        bar = hMenu;
    }
    const json = barJson(hMenu, 0) catch return;
    defer runtime.gpa().free(json);
    renderer.setMenu(json);
}

/// Shows `hMenu` as the menu bar of the dialog in front.
pub fn showDialogBar(hMenu: usize) void {
    const json = barJson(hMenu, dialog_numbers) catch return;
    defer runtime.gpa().free(json);
    renderer.setDialogMenu(json);
}

/// Where the numbers of the menus in a dialog's bar start, clear of those in the
/// bar of the main window.
const dialog_numbers: u32 = 0x8000;

/// A menu bar as the frontends take it. They know each submenu by its number:
/// `first` + 1 for the first, in the order they start. The caller frees it.
fn barJson(hMenu: usize, first: u32) (std.Io.Writer.Error || std.mem.Allocator.Error)![]u8 {
    var out: std.Io.Writer.Allocating = .init(runtime.gpa());
    defer out.deinit();
    menu_mutex.lock();
    defer menu_mutex.unlock();
    for (popup_menus[0..popup_menu_count]) |*pm| {
        if (pm.number) |number| if ((number >= dialog_numbers) == (first >= dialog_numbers)) {
            pm.number = null;
        };
    }
    var submenus = first;
    try out.writer.writeAll("{\"type\":\"menu\",\"menu\":");
    try writeMenuLocked(&out.writer, hMenu, first, &submenus);
    try out.writer.writeAll("}");
    return out.toOwnedSlice();
}

/// The items of `hMenu` as `parseMenuResource` writes them. A menu that is in
/// the bar already gets no second number and shows empty, which also ends a
/// menu that contains itself. Caller holds `menu_mutex`.
fn writeMenuLocked(writer: *std.Io.Writer, hMenu: usize, number: u32, submenus: *u32) !void {
    try writer.writeByte('[');
    if (findPopupMenuLocked(hMenu)) |pm| if (pm.number == null) {
        pm.number = number;
        for (pm.items[0..pm.count], 0..) |*it, i| {
            if (i > 0) try writer.writeByte(',');
            const is_popup = (it.flags & MF_POPUP) != 0;
            try writer.print("{{\"id\":{d},\"flags\":{d},\"name\":\"", .{ if (is_popup) 0 else @max(it.id, 0), it.flags });
            try @import("../../loader/json_utils.zig").writeJsonString(writer, it.text[0..it.len]);
            try writer.writeByte('"');
            if (is_popup) {
                submenus.* += 1;
                try writer.writeAll(",\"popup\":");
                try writeMenuLocked(writer, @intCast(it.id), submenus.*, submenus);
            }
            try writer.writeByte('}');
        }
    };
    try writer.writeByte(']');
}

/// Shows the bar again after a change of `hMenu`, if that is part of it.
fn refreshBar(hMenu: usize) void {
    menu_mutex.lock();
    const number = if (findPopupMenuLocked(hMenu)) |pm| pm.number else null;
    const handle = bar;
    menu_mutex.unlock();
    if (number != null and number.? >= dialog_numbers) return showDialogBar(GetMenu(dialog.frontPopup()));
    if (handle != 0 and (hMenu == handle or number != null)) showBar(handle);
}

pub fn LoadMenuA(hInstance: usize, lpMenuName: usize) callconv(w32cc.WINAPI) usize {
    return loadMenu(resource.find(RT_MENU, hInstance, lpMenuName, false));
}

pub fn LoadMenuW(hInstance: usize, lpMenuName: usize) callconv(w32cc.WINAPI) usize {
    return loadMenu(resource.find(RT_MENU, hInstance, lpMenuName, true));
}

const MenuNode = struct { id: u32, name: []const u8, flags: u32, popup: ?[]const MenuNode = null };

/// A menu of its own for the resource, 0 when there is none or it cannot be read.
pub fn loadMenu(data: ?[]const u8) usize {
    const bytes = data orelse return 0;
    const allocator = runtime.gpa();
    const json = @import("../../loader/menu_parser.zig").parseMenuResource(allocator, bytes) catch return 0;
    defer allocator.free(json);
    const parsed = std.json.parseFromSlice(struct { menu: []const MenuNode }, allocator, json, .{ .ignore_unknown_fields = true }) catch return 0;
    defer parsed.deinit();
    menu_mutex.lock();
    defer menu_mutex.unlock();
    return loadItemsLocked(parsed.value.menu);
}

fn loadItemsLocked(nodes: []const MenuNode) usize {
    const hMenu = allocMenuHandleLocked() orelse return 0;
    for (nodes) |node| {
        const separator = node.popup == null and node.name.len == 0 and (node.id == 0 or node.flags & MF_SEPARATOR != 0);
        const id = if (node.popup) |children| loadItemsLocked(children) else node.id;
        const it = addItemLocked(hMenu, null) orelse break;
        it.id = if (separator) -1 else @intCast(id);
        it.flags = (node.flags & ~MF_END) | if (separator) MF_SEPARATOR else 0;
        it.len = @intCast(text_utils.copyCString(&it.text, node.name));
    }
    return hMenu;
}

pub fn stub_DestroyMenu(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    if (hMenu == bar) bar = 0;
    return @intFromBool(releaseMenuLocked(hMenu));
}

pub fn IsMenu(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    return @intFromBool(menuHandleLiveLocked(hMenu) or findPopupMenuLocked(hMenu) != null);
}

pub fn GetSubMenu(hMenu: usize, nPos: i32) callconv(w32cc.WINAPI) usize {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const found = findItemLocked(hMenu, @bitCast(nPos), MF_BYPOSITION) orelse return 0;
    const it = found.item();
    return if ((it.flags & MF_POPUP) != 0) @intCast(it.id) else 0;
}

/// Id under which the frontends know submenu `n`: command ids have 16 bits.
const submenu_id_base: u32 = 0x10000;

// --- Popup menu content tracking (CreatePopupMenu + AppendMenu* -> TrackPopupMenu) ---
const PopupItem = struct {
    id: i32, // command id; the submenu's handle with MF_POPUP; -1 for a separator
    text: [256]u8,
    len: u16,
    flags: u32, // MF_* flags (CHECKED/GRAYED/DISABLED/SEPARATOR)
};
const PopupMenu = struct {
    hMenu: usize,
    /// Owned, `count` of them in use.
    items: []PopupItem = &.{},
    count: usize = 0,
    /// Its number within a menu bar, see `barJson`. The bar itself has 0 or `dialog_numbers`.
    number: ?u32 = null,
};
var popup_menus: [MAX_LIVE_MENUS]PopupMenu = undefined;
var popup_menu_count: usize = 0;

fn findPopupMenuLocked(hMenu: usize) ?*PopupMenu {
    var i: usize = popup_menu_count;
    while (i > 0) {
        i -= 1;
        const pm = &popup_menus[i];
        if (pm.hMenu == hMenu) return pm;
    }
    return null;
}

/// Makes room for one item before index `at`, or at the end; the caller fills
/// it in. Null when the table or the host's memory is full. Caller holds
/// `menu_mutex`.
fn addItemLocked(hMenu: usize, at: ?usize) ?*PopupItem {
    const pm = getOrCreatePopupMenuLocked(hMenu) orelse return null;
    if (pm.count == pm.items.len) {
        pm.items = runtime.gpa().realloc(pm.items, @max(8, pm.count * 2)) catch return null;
    }
    const index = at orelse pm.count;
    std.mem.copyBackwards(PopupItem, pm.items[index + 1 .. pm.count + 1], pm.items[index..pm.count]);
    pm.count += 1;
    return &pm.items[index];
}

/// Value copy of a popup menu (cf. snapshotWindowInfo / copyControlClass), because a concurrent
/// DestroyMenu may swap-remove or reuse the slot; the caller frees `items`.
fn snapshotPopupMenu(hMenu: usize) ?PopupMenu {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    var pm = (findPopupMenuLocked(hMenu) orelse return null).*;
    pm.items = runtime.gpa().dupe(PopupItem, pm.items[0..pm.count]) catch return null;
    return pm;
}

/// Null when the table is full. Handing back the last one would alias a new
/// menu onto an unrelated one. Caller holds `menu_mutex`.
fn getOrCreatePopupMenuLocked(hMenu: usize) ?*PopupMenu {
    if (findPopupMenuLocked(hMenu)) |pm| return pm;
    if (popup_menu_count < popup_menus.len) {
        const pm = &popup_menus[popup_menu_count];
        popup_menu_count += 1;
        pm.* = .{ .hMenu = hMenu };
        return pm;
    }
    log.err("USER32: cannot track popup menu 0x{x}, the {d}-menu table is full", .{ hMenu, popup_menus.len });
    return null;
}

/// Drops a menu with its submenus and the state of its items. Without this a
/// create/append/destroy loop would exhaust the table, and later menus would
/// show nothing. Returns whether there was such a menu. Caller holds
/// `menu_mutex`.
fn releaseMenuLocked(hMenu: usize) bool {
    const live = releaseMenuHandleLocked(hMenu);
    for (&menu_item_states) |*s| {
        if (s.used and s.key.hMenu == hMenu) s.used = false;
    }
    const pm = findPopupMenuLocked(hMenu) orelse return live;
    const items = pm.items;
    const count = pm.count;
    // Out of the table first: a menu may contain itself.
    popup_menu_count -= 1;
    pm.* = popup_menus[popup_menu_count];
    for (items[0..count]) |*it| {
        if ((it.flags & MF_POPUP) != 0) _ = releaseMenuLocked(@intCast(it.id));
    }
    runtime.gpa().free(items);
    return true;
}

const MF_BITMAP: u32 = 0x0004;
const MF_OWNERDRAW: u32 = 0x0100;
const MFT_RADIOCHECK: u32 = 0x0200;
const MF_SEPARATOR: u32 = 0x0800;
const MFS_DEFAULT: u32 = 0x1000;
const at_end: u32 = std.math.maxInt(u32);

/// AppendMenu / InsertMenu core. The new item goes in before `position`, an index
/// when by_position, else a command id in the menu or its submenus, and moves the
/// rest down. When there is no such item it goes at the end.
fn insertPopupItem(hMenu: usize, position: u32, by_position: bool, id: i32, text: []const u8, flags: u32) bool {
    defer refreshBar(hMenu); // After the unlock: it takes the lock.
    menu_mutex.lock();
    defer menu_mutex.unlock();
    // A separator's -1 is no command id.
    const before = if (by_position or position <= 0xFFFF) findItemLocked(hMenu, position, if (by_position) MF_BYPOSITION else 0) else null;
    const it = (if (before) |found| addItemLocked(found.menu.hMenu, found.index) else addItemLocked(hMenu, null)) orelse return false;
    it.id = id;
    it.flags = flags;
    it.len = @intCast(text_utils.copyCString(&it.text, text));
    return true;
}

/// Adds a command to a menu, or a line for the id 0.
pub fn addItem(hMenu: usize, id: u32, text: []const u8) void {
    _ = insertPopupItem(hMenu, at_end, true, if (id == 0) -1 else @intCast(id & 0xFFFF), text, if (id == 0) MF_SEPARATOR else 0);
}

pub const WindowEntry = struct { text: [128]u8 = undefined, len: usize = 0, checked: bool = false };

/// Puts the MDI windows of a program at the end of its Window menu, under a line, in place
/// of those before. Their command ids start with `first`.
pub fn listWindows(hMenu: usize, first: u32, entries: []const WindowEntry) void {
    {
        menu_mutex.lock();
        defer menu_mutex.unlock();
        const pm = findPopupMenuLocked(hMenu) orelse return;
        const items = pm.items[0..pm.count];
        const old = for (items, 0..) |*it, i| {
            if (it.flags & (MF_SEPARATOR | MF_POPUP) == 0 and @as(u32, @bitCast(it.id)) -% first < 9) break i;
        } else items.len;
        if (old < items.len) pm.count = if (old > 0 and items[old - 1].flags & MF_SEPARATOR != 0) old - 1 else old;
    }
    if (entries.len > 0) addItem(hMenu, 0, "");
    for (entries, 0..) |*entry, i| _ = insertPopupItem(hMenu, at_end, true, @intCast((first +% i) & 0xFFFF), entry.text[0..entry.len], if (entry.checked) MF_CHECKED else 0);
    refreshBar(hMenu);
}

/// The text of an item. One with a picture or drawn by the program has none.
fn itemText(flags: u32, address: usize, wide: bool, buf: *[256]u8) []const u8 {
    return if (address == 0 or (flags & (MF_BITMAP | MF_OWNERDRAW)) != 0) "" else user32.guestText(address, wide, buf);
}

fn appendMenu(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize, wide: bool) i32 {
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!insertPopupItem(hMenu, at_end, true, -1, "", uFlags)) return 0;
    } else if (lpNewItem != 0) {
        const id: u32 = @intCast(uIDNewItem & 0xFFFF);
        var text_buf: [256]u8 = undefined;
        if (!insertPopupItem(hMenu, at_end, true, @intCast(id), itemText(uFlags, lpNewItem, wide, &text_buf), uFlags)) return 0;
    }
    return 1;
}

pub fn stub_AppendMenuA(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: AppendMenuA(menu={X}, id={d}, flags={x})\n", .{ hMenu, uIDNewItem, uFlags });
    return appendMenu(hMenu, uFlags, uIDNewItem, lpNewItem, false);
}

pub fn AppendMenuW(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    return appendMenu(hMenu, uFlags, uIDNewItem, lpNewItem, true);
}

/// The items of `hMenu` for a frontend: [{"id":N,"text":"...","disabled":..,"checked":..,
/// "flags":N,"popup":[...]}]. The page opens no menu from within one: it goes by
/// `disabled`, FLTK by `flags` and `popup`.
fn writeContextMenu(writer: *std.Io.Writer, hMenu: usize, depth: u32) std.Io.Writer.Error!void {
    try writer.writeByte('[');
    if (depth <= @import("../../loader/menu_parser.zig").max_popup_depth) if (snapshotPopupMenu(hMenu)) |menu| {
        defer runtime.gpa().free(menu.items);
        for (menu.items, 0..) |*it, i| {
            if (i > 0) try writer.writeByte(',');
            if (it.flags & MF_SEPARATOR != 0) {
                try writer.writeAll("{\"id\":0,\"text\":\"\",\"separator\":true}");
                continue;
            }
            const is_popup = it.flags & MF_POPUP != 0;
            try writer.print("{{\"id\":{d},\"text\":\"", .{if (is_popup) 0 else it.id});
            try @import("../../loader/json_utils.zig").writeJsonString(writer, it.text[0..it.len]);
            try writer.print("\",\"disabled\":{},\"checked\":{},\"flags\":{d}", .{ it.flags & (MF_GRAYED | MF_DISABLED | MF_POPUP) != 0, it.flags & MF_CHECKED != 0, it.flags });
            if (is_popup) {
                try writer.writeAll(",\"popup\":");
                try writeContextMenu(writer, @intCast(it.id), depth + 1);
            }
            try writer.writeByte('}');
        }
    };
    try writer.writeByte(']');
}

/// TrackPopupMenu: show the popup menu in the web/FLTK UI and block modally
/// until the user picks an item (context_menu_select) or dismisses it.
pub fn TrackPopupMenu(hMenu: usize, uFlags: u32, x: i32, y: i32, nReserved: i32, hWnd: usize, prcRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ nReserved, prcRect };
    const platform = @import("../../platform.zig");
    if (!platform.is_native or renderer.active_backend == .none) return 0; // no UI to show: don't block

    const TPM_NONOTIFY = 0x0080;
    if (uFlags & TPM_NONOTIFY == 0) for ([_]u32{ WM_INITMENU, WM_INITMENUPOPUP }) |notice| {
        _ = @import("message.zig").SendMessageA(hWnd, notice, hMenu, 0);
    };
    if (uFlags & TPM_NONOTIFY == 0) tellPopups(hWnd, hMenu, 4, false);
    var items: std.Io.Writer.Allocating = .init(runtime.gpa());
    defer items.deinit();
    writeContextMenu(&items.writer, hMenu, 0) catch return 0;

    if (trace.enable_tracing) trace.print("USER32: TrackPopupMenu({x}) -> show_context_menu({d},{d})\n", .{ hMenu, x, y });

    // Reset BEFORE publishing the menu: a selection stored by the backend
    // threads is only valid after this point, so it cannot be wiped by a
    // late-running reset on this thread.
    renderer.context_menu_chosen.store(false, .release);
    renderer.context_menu_result.store(0, .release);

    const alignment = uFlags & 0x3C; // TPM_CENTERALIGN, TPM_RIGHTALIGN, TPM_VCENTERALIGN, TPM_BOTTOMALIGN
    const front = @import("window.zig").clientArea(@import("window.zig").frontWindow());
    renderer.showContextMenu(.{ x, y }, .{ x -% front.left, y -% front.top }, alignment, items.written());

    // Block until the frontend reports a selection (context_menu_select).
    // Atomic load: the flag is stored from FLTK/web backend threads; a plain
    // bool could be hoisted out of this loop by the optimizer.
    while (true) {
        const epoch = user32.queue_event.current();
        if (renderer.context_menu_chosen.load(.acquire)) break;
        _ = user32.queue_event.idle(epoch, null, 10 * std.time.ns_per_ms);
    }
    const chosen = renderer.context_menu_result.load(.acquire);
    if (trace.enable_tracing) trace.print("USER32: TrackPopupMenu -> {d}\n", .{chosen});
    const TPM_RETURNCMD: u32 = 0x0100;
    if ((uFlags & TPM_RETURNCMD) != 0) return @intCast(chosen);
    if (chosen != 0 and (uFlags & TPM_NONOTIFY) == 0) user32.postMessageTo(hWnd, w32.WM_COMMAND, chosen, 0);
    return 1;
}

pub fn TrackPopupMenuEx(hMenu: usize, uFlags: u32, x: i32, y: i32, hWnd: usize, lptpm: usize) callconv(w32cc.WINAPI) i32 {
    return TrackPopupMenu(hMenu, uFlags, x, y, 0, hWnd, lptpm);
}

// Menu item state tracking: key = (hMenu, uId), value = MF_* flags
const MenuItemKey = struct { hMenu: usize, uId: u32 };
const MenuItemState = struct {
    key: MenuItemKey = .{ .hMenu = 0, .uId = 0 },
    flags: u32 = 0,
    used: bool = false,
};
var menu_item_states: [64]MenuItemState = @splat(MenuItemState{});

fn menuItemKey(hMenu: usize, uId: u32) MenuItemKey {
    return .{ .hMenu = hMenu, .uId = uId };
}

fn findMenuSlotLocked(key: MenuItemKey) ?*MenuItemState {
    for (&menu_item_states) |*s| {
        if (s.used and s.key.hMenu == key.hMenu and s.key.uId == key.uId) return s;
    }
    return null;
}

/// State of an item the guest never added, so that it reads back what it set.
/// Null when the table is full: the item then has no recorded state, which
/// reads back as no flags set. Reusing a live slot instead would report one
/// item's flags as another's.
fn findOrAllocMenuSlotLocked(key: MenuItemKey) ?*MenuItemState {
    if (findMenuSlotLocked(key)) |s| return s;
    for (&menu_item_states) |*s| {
        if (!s.used) {
            s.* = .{ .key = key, .used = true };
            return s;
        }
    }
    return null;
}

const MF_POPUP: u32 = 0x0010;
const MF_END: u32 = 0x0080;
const MF_BYPOSITION: u32 = 0x0400;
const MF_CHECKED: u32 = 0x0008;
const SC_CLOSE = 0xF060;
const MF_GRAYED: u32 = 0x0001;
const MF_DISABLED: u32 = 0x0002;

const Found = struct {
    menu: *PopupMenu,
    index: usize,

    fn item(found: Found) *PopupItem {
        return &found.menu.items[found.index];
    }
};

/// The item `item` names: an index with MF_BYPOSITION, else a command id in the
/// menu or its submenus. Caller holds `menu_mutex`.
fn findItemLocked(hMenu: usize, item: u32, flags: u32) ?Found {
    if ((flags & MF_BYPOSITION) == 0) return findCommandLocked(hMenu, item, 0);
    const pm = findPopupMenuLocked(hMenu) orelse return null;
    return if (item < pm.count) .{ .menu = pm, .index = item } else null;
}

fn findCommandLocked(hMenu: usize, id: u32, depth: u32) ?Found {
    if (depth > @import("../../loader/menu_parser.zig").max_popup_depth) return null; // It contains itself.
    const pm = findPopupMenuLocked(hMenu) orelse return null;
    for (pm.items[0..pm.count], 0..) |*it, i| {
        if ((it.flags & MF_POPUP) != 0) {
            if (findCommandLocked(@intCast(it.id), id, depth + 1)) |found| return found;
        } else if (@as(u32, @bitCast(it.id)) == id) return .{ .menu = pm, .index = i };
    }
    return null;
}

/// State key of an item the menu does not have. Command ids have 16 bits, so bit
/// 31 keeps positions apart from them.
fn itemKey(hMenu: usize, item: u32, flags: u32) MenuItemKey {
    return menuItemKey(hMenu, if ((flags & MF_BYPOSITION) != 0) item | 0x8000_0000 else item);
}

const not_found: u32 = std.math.maxInt(u32);

/// Sets an item's `mask` bits to those in `flags` and returns the ones it had:
/// CheckMenuItem, EnableMenuItem. Returns -1 for an item the menu lacks.
fn setMenuItemState(hMenu: usize, item: u32, flags: u32, mask: u32) u32 {
    var in_dialog = false;
    var radio = false;
    const previous, const shown_id: ?u32 = blk: {
        menu_mutex.lock();
        defer menu_mutex.unlock();
        const found = findItemLocked(hMenu, item, flags) orelse {
            if (findPopupMenuLocked(hMenu) != null) return not_found;
            const slot = findOrAllocMenuSlotLocked(itemKey(hMenu, item, flags)) orelse return 0;
            defer slot.flags = (slot.flags & ~mask) | (flags & mask);
            return slot.flags & mask;
        };
        const it = found.item();
        defer it.flags = (it.flags & ~mask) | (flags & mask);
        radio = ((if (mask & MFT_RADIOCHECK != 0) flags else it.flags) & MFT_RADIOCHECK) != 0;
        in_dialog = (found.menu.number orelse 0) >= dialog_numbers;
        const shown_id: ?u32 = if (found.menu.number == null or in_dialog)
            null
        else if ((it.flags & MF_POPUP) == 0)
            if (it.id > 0) @intCast(it.id) else null
        else if (findPopupMenuLocked(@intCast(it.id))) |submenu|
            submenu_id_base + (submenu.number orelse break :blk .{ it.flags & mask, null })
        else
            null;
        break :blk .{ it.flags & mask, shown_id };
    };
    if (in_dialog) refreshBar(hMenu);
    if (shown_id) |id| {
        if (mask & MF_CHECKED != 0) renderer.checkMenuItem(id, (flags & MF_CHECKED) != 0, radio) else renderer.enableMenuItem(id, (flags & mask) == 0);
    }
    return previous;
}

pub fn CheckMenuItem(hMenu: usize, uIDCheckItem: u32, uCheck: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("USER32: CheckMenuItem(menu={X}, item={d}, check={x})\n", .{ hMenu, uIDCheckItem, uCheck });
    return setMenuItemState(hMenu, uIDCheckItem, uCheck, MF_CHECKED);
}

var next_menu_handle: usize = 0x00001000;

/// Live menus created here, so DestroyMenu can recycle the handle value.
/// With a bare counter a create/destroy loop would run through the handle space
/// and wrap into the dummy ranges. Caller holds menu_mutex; null when
/// the table is full, so the full-check and the append stay one section.
fn allocMenuHandleLocked() ?usize {
    if (live_menu_handle_count >= MAX_LIVE_MENUS) return null;
    // Reuse the lowest handle not currently live/tracked.
    var candidate: usize = 0x1000;
    while (candidate < next_menu_handle) : (candidate += 1) {
        if (findPopupMenuLocked(candidate) == null and !menuHandleLiveLocked(candidate)) break;
    } else {
        candidate = next_menu_handle;
    }
    if (candidate >= next_menu_handle) next_menu_handle = candidate + 1;
    live_menu_handles[live_menu_handle_count] = candidate;
    live_menu_handle_count += 1;
    return candidate;
}

fn menuHandleLiveLocked(handle: usize) bool {
    for (live_menu_handles[0..live_menu_handle_count]) |h| {
        if (h == handle) return true;
    }
    return false;
}

const MAX_LIVE_MENUS = 128;
var live_menu_handles: [MAX_LIVE_MENUS]usize = @splat(0);
var live_menu_handle_count: usize = 0;

fn releaseMenuHandleLocked(handle: usize) bool {
    for (live_menu_handles[0..live_menu_handle_count], 0..) |h, i| {
        if (h != handle) continue;
        live_menu_handle_count -= 1;
        if (i != live_menu_handle_count) live_menu_handles[i] = live_menu_handles[live_menu_handle_count];
        return true;
    }
    return false;
}

pub fn CreateMenu() callconv(w32cc.WINAPI) usize {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const handle = allocMenuHandleLocked() orelse return 0;
    if (trace.enable_tracing) trace.print("USER32: CreateMenu() -> 0x{X}\n", .{handle});
    return handle;
}

pub fn EnableMenuItem(hMenu: usize, uIDEnableItem: u32, uEnable: u32) callconv(w32cc.WINAPI) i32 {
    const before = setMenuItemState(hMenu, uIDEnableItem, uEnable, MF_GRAYED | MF_DISABLED);
    if (uIDEnableItem == SC_CLOSE and uEnable & MF_BYPOSITION == 0 and before != uEnable & (MF_GRAYED | MF_DISABLED)) @import("mdi.zig").closeChanged(hMenu);
    return @bitCast(before);
}

/// InsertMenuA. Implementation status: Partially implemented (tracked
/// popup-menu table only, like AppendMenuA).
pub fn stub_InsertMenuA(hMenu: usize, uPosition: u32, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    return insertMenuCommon(hMenu, uPosition, uFlags, uIDNewItem, lpNewItem, false);
}

/// InsertMenuW. Implementation status: Partially implemented (tracked
/// popup-menu table only, like AppendMenuW).
pub fn stub_InsertMenuW(hMenu: usize, uPosition: u32, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    return insertMenuCommon(hMenu, uPosition, uFlags, uIDNewItem, lpNewItem, true);
}

fn insertMenuCommon(hMenu: usize, uPosition: u32, uFlags: u32, uIDNewItem: usize, lpNewItem: usize, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: InsertMenu{s} (menu={X}, pos={d}, id={d}, flags={x})\n", .{ if (wide) "W" else "A", hMenu, uPosition, uIDNewItem, uFlags });
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!insertPopupItem(hMenu, uPosition, (uFlags & MF_BYPOSITION) != 0, -1, "", uFlags)) return 0;
        return 1;
    }
    if (lpNewItem == 0) return 1;
    var text_buf: [256]u8 = undefined;
    const text = itemText(uFlags, lpNewItem, wide, &text_buf);
    const id: i32 = @intCast(uIDNewItem & 0xFFFF);
    const by_position = (uFlags & MF_BYPOSITION) != 0;
    if (!insertPopupItem(hMenu, uPosition, by_position, id, text, uFlags)) return 0;
    return 1;
}

/// Win98/2000 MENUITEMINFO, the same 48 bytes for the A and W forms.
const MENUITEMINFO = extern struct {
    cbSize: u32 = 48,
    fMask: u32 = 0,
    fType: u32 = 0,
    fState: u32 = 0,
    wID: u32 = 0,
    hSubMenu: u32 = 0,
    hbmpChecked: u32 = 0,
    hbmpUnchecked: u32 = 0,
    dwItemData: u32 = 0,
    dwTypeData: u32 = 0,
    cch: u32 = 0,
    hbmpItem: u32 = 0,
};
const MIIM_STATE: u32 = 0x01;
const MIIM_ID: u32 = 0x02;
const MIIM_SUBMENU: u32 = 0x04;
const MIIM_TYPE: u32 = 0x10;
const MIIM_DATA: u32 = 0x20;
const MIIM_STRING: u32 = 0x40;
const MIIM_FTYPE: u32 = 0x100;

/// InsertMenuItemA. Implementation status: Partially implemented (reads
/// MENUITEMINFOA wID/fType/fState/dwTypeData from the guest struct).
pub fn stub_InsertMenuItemA(hMenu: usize, item: u32, fByPosition: i32, lpmi: usize) callconv(w32cc.WINAPI) i32 {
    return insertMenuItem("InsertMenuItemA", hMenu, item, fByPosition, lpmi, false);
}

pub fn InsertMenuItemW(hMenu: usize, item: u32, fByPosition: i32, lpmi: usize) callconv(w32cc.WINAPI) i32 {
    return insertMenuItem("InsertMenuItemW", hMenu, item, fByPosition, lpmi, true);
}

fn insertMenuItem(comptime api: []const u8, hMenu: usize, item: u32, fByPosition: i32, lpmi: usize, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "(menu={X}, item={d}, byPos={d})\n", .{ hMenu, item, fByPosition });
    if (lpmi == 0) return 1;
    var text_buf: [256]u8 = undefined;
    const change = readItemInfo(lpmi, wide, &text_buf);
    var it: PopupItem = .{ .id = -1, .text = undefined, .len = 0, .flags = 0 };
    change.apply(&it);
    return @intFromBool(insertPopupItem(hMenu, item, fByPosition != 0, it.id, it.text[0..it.len], it.flags));
}

/// What a MENUITEMINFO sets of an item; null leaves it as it is.
const ItemChange = struct {
    kind: ?u32 = null,
    state: ?u32 = null,
    id: ?u32 = null,
    submenu: ?u32 = null,
    text: ?[]const u8 = null,

    fn apply(change: ItemChange, it: *PopupItem) void {
        if (change.kind) |kind| it.flags = (it.flags & ~(MF_SEPARATOR | MFT_RADIOCHECK)) | (kind & (MF_SEPARATOR | MFT_RADIOCHECK));
        const states = MF_GRAYED | MF_DISABLED | MF_CHECKED | MFS_DEFAULT;
        if (change.state) |state| it.flags = (it.flags & ~states) | (state & states);
        if (change.submenu) |submenu| {
            const had_one = it.flags & MF_POPUP != 0;
            it.flags = (it.flags & ~MF_POPUP) | if (submenu != 0) MF_POPUP else 0;
            if (submenu != 0) it.id = @bitCast(submenu) else if (had_one) it.id = -1;
        }
        if (it.flags & MF_POPUP == 0) if (change.id) |id| {
            it.id = @intCast(id & 0xFFFF);
        };
        if (change.text) |text| it.len = @intCast(text_utils.copyCString(&it.text, text));
        if (it.flags & MF_SEPARATOR != 0) {
            it.id = -1;
            it.len = 0;
        }
    }
};

fn readItemInfo(address: usize, wide: bool, buf: *[256]u8) ItemChange {
    const mi: MENUITEMINFO = @as(*align(1) const MENUITEMINFO, @ptrFromInt(trace.addr(address))).*;
    const kind: ?u32 = if ((mi.fMask & (MIIM_TYPE | MIIM_FTYPE)) != 0) mi.fType else null;
    // MIIM_TYPE is the Win95 form: it sets the type and the string together.
    const has_text = (mi.fMask & (MIIM_STRING | MIIM_TYPE)) != 0 and (kind orelse 0) & MF_SEPARATOR == 0;
    return .{
        .kind = kind,
        .state = if ((mi.fMask & MIIM_STATE) != 0) mi.fState else null,
        .id = if ((mi.fMask & MIIM_ID) != 0) mi.wID else null,
        .submenu = if ((mi.fMask & MIIM_SUBMENU) != 0) mi.hSubMenu else null,
        .text = if (has_text) itemText(kind orelse 0, mi.dwTypeData, wide, buf) else null,
    };
}

/// Changes an item of a menu. Partially implemented: bitmaps and dwItemData are not kept.
pub fn SetMenuItemInfoA(hMenu: usize, item: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    return setMenuItemInfo(hMenu, item, fByPosition, lpmii, false);
}

pub fn SetMenuItemInfoW(hMenu: usize, item: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    return setMenuItemInfo(hMenu, item, fByPosition, lpmii, true);
}

fn setMenuItemInfo(hMenu: usize, item: u32, fByPosition: i32, lpmii: usize, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetMenuItemInfo(menu={X}, item={d}, byPos={d})\n", .{ hMenu, item, fByPosition });
    if (lpmii == 0) return 0;
    var text_buf: [256]u8 = undefined;
    return changeItem(hMenu, item, if (fByPosition != 0) MF_BYPOSITION else 0, readItemInfo(lpmii, wide, &text_buf));
}

/// Shows the bar again only for a real change: a program can call this for every key.
fn changeItem(hMenu: usize, item: u32, flags: u32, change: ItemChange) i32 {
    var changed = false;
    defer if (changed) refreshBar(hMenu); // After the unlock: it takes the lock.
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const it = (findItemLocked(hMenu, item, flags) orelse return 0).item();
    const before = it.*;
    change.apply(it);
    changed = it.id != before.id or it.flags != before.flags or !std.mem.eql(u8, it.text[0..it.len], before.text[0..before.len]);
    return 1;
}

/// Replaces an item. Partially implemented: a bitmap or an item the program draws shows empty.
pub fn ModifyMenuA(hMenu: usize, uPosition: u32, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    return modifyMenu(hMenu, uPosition, uFlags, uIDNewItem, lpNewItem, false);
}

pub fn ModifyMenuW(hMenu: usize, uPosition: u32, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    return modifyMenu(hMenu, uPosition, uFlags, uIDNewItem, lpNewItem, true);
}

fn modifyMenu(hMenu: usize, position: u32, flags: u32, new_id: usize, text: usize, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: ModifyMenu(menu={X}, item={d}, flags={x}, id={d})\n", .{ hMenu, position, flags, new_id });
    var text_buf: [256]u8 = undefined;
    const id: u32 = @intCast(new_id & 0xFFFF);
    return changeItem(hMenu, position, flags, .{
        .kind = flags,
        .state = flags & (MF_GRAYED | MF_DISABLED | MF_CHECKED),
        .id = id,
        .submenu = if (flags & MF_POPUP != 0) id else 0,
        .text = itemText(flags, text, wide, &text_buf),
    });
}

/// The item a double click stands for, in bold; none for -1. Fully implemented.
pub fn SetMenuDefaultItem(hMenu: usize, item: u32, by_position: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetMenuDefaultItem(menu={X}, item={d}, byPos={d})\n", .{ hMenu, item, by_position });
    defer refreshBar(hMenu); // After the unlock: it takes the lock.
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return 0;
    const chosen = if (item == not_found) null else findItemLocked(hMenu, item, if (by_position != 0) MF_BYPOSITION else 0) orelse return 0;
    for (pm.items[0..pm.count]) |*it| it.flags &= ~MFS_DEFAULT;
    if (chosen) |found| found.item().flags |= MFS_DEFAULT;
    return 1;
}

/// -1 for none. Partially implemented: GMDI_GOINTOPOPUPS is not followed.
pub fn GetMenuDefaultItem(hMenu: usize, by_position: u32, flags: u32) callconv(w32cc.WINAPI) u32 {
    const use_disabled = flags & 1 != 0; // GMDI_USEDISABLED
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return not_found;
    for (pm.items[0..pm.count], 0..) |*it, i| {
        if (it.flags & MFS_DEFAULT == 0) continue;
        if (it.flags & (MF_GRAYED | MF_DISABLED) != 0 and !use_disabled) return not_found;
        return if (by_position != 0) @intCast(i) else if (it.flags & MF_POPUP != 0) not_found else @intCast(@max(it.id, 0));
    }
    return not_found;
}

/// Deletes a menu item, by position with MF_BYPOSITION, else by command id. A
/// submenu it opens is destroyed with it.
pub fn stub_DeleteMenu(hMenu: usize, uPosition: u32, uFlags: u32) callconv(w32cc.WINAPI) i32 {
    return removeItem(hMenu, uPosition, uFlags, true);
}

/// DeleteMenu that leaves a submenu to the application.
pub fn RemoveMenu(hMenu: usize, uPosition: u32, uFlags: u32) callconv(w32cc.WINAPI) i32 {
    return removeItem(hMenu, uPosition, uFlags, false);
}

fn removeItem(hMenu: usize, item: u32, flags: u32, destroy: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: DeleteMenu/RemoveMenu(menu={X}, pos={d}, flags={x})\n", .{ hMenu, item, flags });
    // After the unlock: they take the lock.
    defer refreshBar(hMenu);
    defer if (item == SC_CLOSE and flags & MF_BYPOSITION == 0) @import("mdi.zig").closeChanged(hMenu);
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const found = findItemLocked(hMenu, item, flags) orelse return 0;
    const removed = found.item().*;
    const pm = found.menu;
    std.mem.copyForwards(PopupItem, pm.items[found.index .. pm.count - 1], pm.items[found.index + 1 .. pm.count]);
    pm.count -= 1;
    if (destroy and (removed.flags & MF_POPUP) != 0) _ = releaseMenuLocked(@intCast(removed.id));
    return 1;
}

/// -1 for no such menu; one that was created and has no items yet has 0.
pub fn GetMenuItemCount(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return if (menuHandleLiveLocked(hMenu)) 0 else -1;
    return @intCast(pm.count);
}

/// Command id of the item at `nPos`; -1 when it opens a submenu or there is none.
pub fn GetMenuItemID(hMenu: usize, nPos: i32) callconv(w32cc.WINAPI) u32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const it = (findItemLocked(hMenu, @bitCast(nPos), MF_BYPOSITION) orelse return not_found).item();
    return if ((it.flags & MF_POPUP) != 0) not_found else @intCast(@max(it.id, 0)); // A separator has the id 0.
}

pub fn GetMenuState(hMenu: usize, uId: u32, uFlags: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("USER32: GetMenuState(menu={X}, id={d})\n", .{ hMenu, uId });
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const it = (findItemLocked(hMenu, uId, uFlags) orelse {
        if (findPopupMenuLocked(hMenu) != null) return not_found;
        return if (findMenuSlotLocked(itemKey(hMenu, uId, uFlags))) |s| s.flags else 0;
    }).item();
    if ((it.flags & MF_POPUP) == 0) return it.flags;
    const count: u32 = if (findPopupMenuLocked(@intCast(it.id))) |submenu| @intCast(submenu.count) else 0;
    return (it.flags & 0xFF) | count << 8; // A submenu reports its item count.
}

/// Checks one item of a group with a bullet and clears the others. Fully implemented.
pub fn CheckMenuRadioItem(hMenu: usize, first: u32, last: u32, check: u32, flags: u32) callconv(w32cc.WINAPI) i32 {
    const by = flags & MF_BYPOSITION;
    var item = first;
    while (item <= @min(last, 0xFFFF)) : (item += 1) {
        // The state table has a slot per item it was told about, so a wide
        // group must not fill it with items that were never checked.
        if (item != check and (GetMenuState(hMenu, item, by) & MF_CHECKED) == 0) continue;
        const mark = MF_CHECKED | MFT_RADIOCHECK;
        _ = setMenuItemState(hMenu, item, by | if (item == check) mark else 0, mark);
    }
    return 1;
}

/// Copies an item's text and returns its length; only the length for no buffer.
fn getMenuString(hMenu: usize, item: u32, text: usize, max: i32, flags: u32, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const it = (findItemLocked(hMenu, item, flags) orelse return 0).item();
    return copy(it.text[0..it.len], text, max);
}

pub fn GetMenuStringA(hMenu: usize, uIDItem: u32, lpString: usize, cchMax: i32, flags: u32) callconv(w32cc.WINAPI) i32 {
    return getMenuString(hMenu, uIDItem, lpString, cchMax, flags, window.copyTextA);
}

pub fn GetMenuStringW(hMenu: usize, uIDItem: u32, lpString: usize, cchMax: i32, flags: u32) callconv(w32cc.WINAPI) i32 {
    return getMenuString(hMenu, uIDItem, lpString, cchMax, flags, window.copyTextW);
}

/// Partially implemented: bitmaps and dwItemData are not kept and read as 0.
pub fn GetMenuItemInfoA(hMenu: usize, uItem: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    return getMenuItemInfo(hMenu, uItem, fByPosition, lpmii, window.copyTextA);
}

pub fn GetMenuItemInfoW(hMenu: usize, uItem: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    return getMenuItemInfo(hMenu, uItem, fByPosition, lpmii, window.copyTextW);
}

fn getMenuItemInfo(hMenu: usize, uItem: u32, fByPosition: i32, lpmii: usize, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    if (lpmii == 0) return 0;
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const it = (findItemLocked(hMenu, uItem, if (fByPosition != 0) MF_BYPOSITION else 0) orelse return 0).item();
    const mi: *align(1) MENUITEMINFO = @ptrFromInt(trace.addr(lpmii));
    const is_popup = (it.flags & MF_POPUP) != 0;
    if ((mi.fMask & (MIIM_TYPE | MIIM_FTYPE)) != 0) mi.fType = it.flags & (MF_SEPARATOR | MFT_RADIOCHECK);
    if ((mi.fMask & MIIM_STATE) != 0) mi.fState = it.flags & (MF_GRAYED | MF_DISABLED | MF_CHECKED | MFS_DEFAULT);
    if ((mi.fMask & MIIM_ID) != 0) mi.wID = @intCast(@max(it.id, 0));
    if ((mi.fMask & MIIM_SUBMENU) != 0) mi.hSubMenu = if (is_popup) @intCast(it.id) else 0;
    if ((mi.fMask & MIIM_DATA) != 0) mi.dwItemData = 0;
    if ((mi.fMask & (MIIM_STRING | MIIM_TYPE)) != 0) mi.cch = @intCast(copy(it.text[0..it.len], mi.dwTypeData, std.math.lossyCast(i32, mi.cch)));
    return 1;
}

test "menu text escapes control bytes so the context-menu frame stays valid JSON" {
    var out: [64]u8 = undefined;
    const n = json_escape.jsonEscape("a\x01\x1b\tb\"c\\d\re", &out);
    try std.testing.expectEqualStrings("a\\u0001\\u001b\\tb\\\"c\\\\de", out[0..n]);
    const wrapped = try std.testing.allocator.print("\"{s}\"", .{out[0..n]});
    defer std.testing.allocator.free(wrapped);
    var parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, wrapped, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("a\x01\x1b\tb\"c\\de", parsed.value);
}

test "menu text replaces invalid UTF-8 bytes instead of emitting them raw" {
    // A lone 0xE9 (a CP1252 byte that never became UTF-8) and a truncated
    // sequence at the end: raw, both would make the show_context_menu
    // frame unparseable by the client. Valid text passes through whole.
    var out: [64]u8 = undefined;
    const n = json_escape.jsonEscape("caf\xe9 \u{00e9}\xc3", &out);
    // Shared escaper spells invalid bytes as raw U+FFFD (not \uFFFD);
    // decoded value below is the contract, spelling follows json_escape.
    try std.testing.expectEqualStrings("caf\u{FFFD} \u{00e9}\u{FFFD}", out[0..n]);
    const wrapped = try std.testing.allocator.print("\"{s}\"", .{out[0..n]});
    defer std.testing.allocator.free(wrapped);
    var parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, wrapped, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("caf\u{FFFD} \u{00E9}\u{FFFD}", parsed.value);
}

fn expectMenu(hMenu: usize, want: []const []const u8) !void {
    const pm = findPopupMenuLocked(hMenu).?;
    try std.testing.expectEqual(want.len, pm.count);
    for (want, pm.items[0..pm.count]) |text, *it| try std.testing.expectEqualStrings(text, it.text[0..it.len]);
}

test "AppendMenu adds an item even when its id is taken" {
    defer releaseForTest(0x7771);
    for ([_][:0]const u8{ "Open", "Open", "Save" }) |text| {
        try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, 0, 901, @intFromPtr(text.ptr)));
    }
    try expectMenu(0x7771, &.{ "Open", "Open", "Save" });
}

test "InsertMenu goes before the item that the position or the command id names" {
    defer releaseForTest(0x7772);
    const Step = struct { at: u32, flags: u32, id: usize, text: [:0]const u8 };
    const end = std.math.maxInt(u32);
    for ([_]Step{
        .{ .at = 0, .flags = MF_BYPOSITION, .id = 910, .text = "Save" },
        .{ .at = 0, .flags = MF_BYPOSITION, .id = 911, .text = "Open" },
        .{ .at = 910, .flags = 0, .id = 912, .text = "Close" }, // MF_BYCOMMAND is 0
        .{ .at = 912, .flags = 0, .id = 912, .text = "Print" },
        .{ .at = 555, .flags = 0, .id = 913, .text = "Help" }, // No such id
        .{ .at = 0, .flags = MF_BYPOSITION | MF_SEPARATOR, .id = 0, .text = "" },
        .{ .at = end, .flags = 0, .id = 914, .text = "Info" },
        .{ .at = end, .flags = MF_BYPOSITION, .id = 915, .text = "Exit" },
    }) |step| try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, step.at, step.flags, step.id, @intFromPtr(step.text.ptr)));
    try expectMenu(0x7772, &.{ "", "Open", "Print", "Close", "Save", "Help", "Info", "Exit" });
}

test "InsertMenuItem goes before the item that the position or the command id names" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer releaseForTest(0x7773);
    for ([_][:0]const u8{ "Print", "Open", "New" }, [_]u32{ 0, 0, 921 }, [_]i32{ 1, 1, 0 }, 920..) |text, at, by_position, id| {
        const mii: MENUITEMINFO = .{ .fMask = MIIM_ID | MIIM_STRING, .wID = @intCast(id), .dwTypeData = @intCast(@intFromPtr(text.ptr)) };
        try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, at, by_position, @intFromPtr(&mii)));
    }
    try expectMenu(0x7773, &.{ "New", "Open", "Print" });
}

test "DeleteMenu removes the item and frees its state slot" {
    defer releaseForTest(0x7774);
    const mf_string: u32 = 0x0000;
    const mf_bypposition: u32 = 0x0400;
    const mf_checked: u32 = 0x0008;
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string | mf_checked, 930, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string, 931, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 2), GetMenuItemCount(0x7774));
    try std.testing.expectEqual(@as(u32, mf_checked), GetMenuState(0x7774, 930, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteMenu(0x7774, 930, mf_string));
    try std.testing.expectEqual(@as(i32, 1), GetMenuItemCount(0x7774));
    try std.testing.expectEqual(not_found, GetMenuState(0x7774, 930, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteMenu(0x7774, 0, mf_bypposition));
    try std.testing.expectEqual(@as(i32, 0), GetMenuItemCount(0x7774));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string, 930, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), GetMenuItemCount(0x7774));
}

test "CreateMenu/DestroyMenu cycle recycles handle values" {
    for (0..200) |_| {
        const h = CreateMenu();
        try std.testing.expect(h != 0);
        try std.testing.expectEqual(@as(i32, 1), stub_DestroyMenu(h));
    }
    const a = CreateMenu();
    const b = CreateMenu();
    try std.testing.expect(a != 0 and b != 0 and a != b);
    _ = stub_DestroyMenu(a);
    _ = stub_DestroyMenu(b);
}

test "concurrent CreateMenu at a near-full table hands out only the free slots" {
    // Prefill the live-handle table, free four slots, then race sixteen
    // creators at it: exactly the four freed slots may succeed each round.
    // If the full-check and the append were separate lock acquisitions, every
    // racer could pass the check and append past the array end.
    var prefill: [MAX_LIVE_MENUS]usize = @splat(0);
    var prefill_count: usize = 0;
    while (true) {
        const h = CreateMenu();
        if (h == 0) break;
        prefill[prefill_count] = h;
        prefill_count += 1;
    }
    try std.testing.expect(prefill_count >= 4);
    const kept_count = prefill_count - 4;

    const Ctx = struct {
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        handles: [16]usize = @splat(0),
        fn run(ctx: *@This(), worker: usize) void {
            while (!ctx.start.load(.acquire)) std.atomic.spinLoopHint();
            ctx.handles[worker] = CreateMenu();
        }
    };

    const rounds = 65;
    var round: usize = 0;
    while (round < rounds) : (round += 1) {
        for (prefill[kept_count..prefill_count]) |h| _ = stub_DestroyMenu(h);
        var ctx: Ctx = .{};
        var threads: [16]std.Thread = undefined;
        for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Ctx.run, .{ &ctx, i });
        ctx.start.store(true, .release);
        for (threads) |t| t.join();

        var successes: usize = 0;
        for (ctx.handles, 0..) |h, i| {
            if (h == 0) continue;
            successes += 1;
            for (ctx.handles[0..i]) |other| try std.testing.expect(other != h);
            for (prefill[0..kept_count]) |live| try std.testing.expect(live != h);
            _ = stub_DestroyMenu(h);
        }
        try std.testing.expectEqual(@as(usize, 4), successes);
    }
    for (prefill[0..kept_count]) |h| _ = stub_DestroyMenu(h);
}

test "concurrent menu flag mirror never writes a freed-then-reused state slot" {
    // AppendMenuA mirrors MF_CHECKED|MF_GRAYED|MF_DISABLED into the item
    // state table through a slot pointer the allocator hands out under
    // menu_mutex. Writing it after the lock drops lets a DeleteMenu free
    // the slot and a realloc for another item claim it in between, so the
    // mirror lands on the wrong item: item B below (only ever appended
    // with flags 0) must never read back MF_CHECKED, which only item A's
    // appends carry.
    const menu_a: usize = 0x7A20;
    const menu_b: usize = 0x7A21;
    const id_a: u32 = 950;
    const id_b: u32 = 951;
    defer releaseForTest(menu_a);
    defer releaseForTest(menu_b);
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(menu_a, 0x0008, id_a, @intFromPtr("A\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(menu_b, 0, id_b, @intFromPtr("B\x00".ptr)));

    const Ctx = struct {
        fn appendA() void {
            var i: usize = 0;
            while (i < 20000) : (i += 1) {
                _ = stub_AppendMenuA(0x7A20, 0x0008, 950, @intFromPtr("A\x00".ptr));
            }
        }
        fn churnB() void {
            var i: usize = 0;
            while (i < 20000) : (i += 1) {
                _ = stub_DeleteMenu(0x7A21, 951, 0);
                _ = stub_AppendMenuA(0x7A21, 0, 951, @intFromPtr("B\x00".ptr));
            }
        }
        fn churnADelete() void {
            var i: usize = 0;
            while (i < 20000) : (i += 1) {
                _ = stub_DeleteMenu(0x7A20, 950, 0);
                _ = stub_AppendMenuA(0x7A20, 0, 950, @intFromPtr("A\x00".ptr));
            }
        }
    };
    const ta = try std.Thread.spawn(.{}, Ctx.appendA, .{});
    const tb = try std.Thread.spawn(.{}, Ctx.churnB, .{});
    const tc = try std.Thread.spawn(.{}, Ctx.churnADelete, .{});
    ta.join();
    tb.join();
    tc.join();

    try std.testing.expectEqual(@as(u32, 0), GetMenuState(menu_b, id_b, 0) & 0x0008);
}

test "concurrent menu flag updates stay within serializable outcomes" {
    const hMenu: usize = 0x7A19;
    const item_id: u32 = 940;
    defer releaseForTest(hMenu);
    const rounds: u32 = 4096;
    const Ctx = struct {
        hMenu: usize,
        item_id: u32,
        phase: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        fn awaitRound(self: *@This(), round: u32) void {
            while (self.phase.load(.acquire) != round) std.atomic.spinLoopHint();
        }
        fn appendGrayed(self: *@This()) void {
            var round: u32 = 0;
            while (round < rounds) : (round += 1) {
                self.awaitRound(round + 1);
                _ = stub_AppendMenuA(self.hMenu, 0x0001, self.item_id, @intFromPtr("Item\x00".ptr));
                _ = self.done.fetchAdd(1, .acq_rel);
            }
        }
        fn checkItem(self: *@This()) void {
            var round: u32 = 0;
            while (round < rounds) : (round += 1) {
                self.awaitRound(round + 1);
                _ = CheckMenuItem(self.hMenu, self.item_id, 0x0008);
                _ = self.done.fetchAdd(1, .acq_rel);
            }
        }
    };
    var ctx = Ctx{ .hMenu = hMenu, .item_id = item_id };
    const ta = try std.Thread.spawn(.{}, Ctx.appendGrayed, .{&ctx});
    const tb = try std.Thread.spawn(.{}, Ctx.checkItem, .{&ctx});
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        menu_mutex.lock();
        const slot = findOrAllocMenuSlotLocked(menuItemKey(hMenu, item_id)).?;
        slot.flags = 0;
        menu_mutex.unlock();
        ctx.phase.store(round + 1, .release);
        while (ctx.done.load(.acquire) < 2 * (round + 1)) std.atomic.spinLoopHint();
        const flags = GetMenuState(hMenu, item_id, 0);
        try std.testing.expect(flags == 0x0001 or flags == 0x0009);
    }
    ta.join();
    tb.join();
}

test "InsertMenu separators move the later items down" {
    defer releaseForTest(0x7774);
    const mf_byposition: u32 = 0x0400;
    for ([_]u32{ 921, 922, 923 }) |id| _ = stub_AppendMenuA(0x7774, 0, id, @intFromPtr("Item"));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7774, 1, MF_SEPARATOR | mf_byposition, 0, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7774, 923, MF_SEPARATOR, 0, 0)); // Before item 923.
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, MF_SEPARATOR, 0, 0));
    const pm = findPopupMenuLocked(0x7774).?;
    var ids: [6]i32 = undefined;
    try std.testing.expectEqual(ids.len, pm.count);
    for (pm.items[0..pm.count], &ids) |it, *id| id.* = if ((it.flags & MF_SEPARATOR) != 0) 0 else it.id;
    try std.testing.expectEqualSlices(i32, &.{ 921, 0, 922, 0, 923, 0 }, &ids);
}

test "menu item info uses the documented 48-byte layout" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer releaseForTest(0x7775);
    // cbSize, fMask, fType, fState, wID, hSubMenu, two bitmaps, dwItemData,
    // dwTypeData, cch, hbmpItem, as a guest lays them out.
    var raw: [12]u32 = @splat(0);
    raw[0] = 48;
    raw[1] = 0x01 | 0x02 | 0x10; // MIIM_STATE | MIIM_ID | MIIM_TYPE
    raw[3] = 0x0008; // MFS_CHECKED
    raw[4] = 930;
    raw[9] = @intCast(@intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral("caf\u{00E9}")));
    try std.testing.expectEqual(@as(i32, 1), InsertMenuItemW(0x7775, 0, 1, @intFromPtr(&raw)));
    const it = &findPopupMenuLocked(0x7775).?.items[0];
    try std.testing.expectEqual(@as(i32, 930), it.id);
    try std.testing.expectEqual(@as(u32, 0x0008), it.flags);
    try std.testing.expectEqualStrings("caf\u{00E9}", it.text[0..it.len]);

    // Static, so its address fits the 32-bit field.
    const guest = struct {
        var text: [4]u8 = @splat(0xCC);
    };
    raw = @splat(0xCCCCCCCC);
    raw[1] = 0x02 | 0x40; // MIIM_ID | MIIM_STRING
    raw[9] = @intCast(@intFromPtr(&guest.text));
    raw[10] = guest.text.len;
    try std.testing.expectEqual(@as(i32, 1), GetMenuItemInfoA(0x7775, 930, 0, @intFromPtr(&raw)));
    try std.testing.expectEqual(@as(u32, 0xCCCCCCCC), raw[3]);
    try std.testing.expectEqual(@as(u32, 930), raw[4]);
    try std.testing.expectEqual(@as(u32, 0xCCCCCCCC), raw[8]);
    try std.testing.expectEqual(@as(u32, 3), raw[10]);
    try std.testing.expectEqualStrings("caf\x00", &guest.text);
}

test "EnableMenuItem and CheckMenuItem change the shown popup item" {
    defer releaseForTest(0x7777);
    for ([_]usize{ 951, 952, 953 }) |id| _ = stub_AppendMenuA(0x7777, 0, id, @intFromPtr("Item"));
    try std.testing.expectEqual(@as(i32, 0), EnableMenuItem(0x7777, 951, MF_GRAYED));
    try std.testing.expectEqual(@as(i32, 1), EnableMenuItem(0x7777, 0, MF_BYPOSITION)); // the same item
    try std.testing.expectEqual(@as(i32, 0), EnableMenuItem(0x7777, 1, MF_BYPOSITION | MF_GRAYED));
    try std.testing.expectEqual(MF_GRAYED, GetMenuState(0x7777, 952, 0));
    _ = CheckMenuItem(0x7777, 951, MF_CHECKED);
    try std.testing.expectEqual(@as(i32, 1), CheckMenuRadioItem(0x7777, 951, 953, 953, 0));
    const menu = snapshotPopupMenu(0x7777).?;
    defer runtime.gpa().free(menu.items);
    try std.testing.expectEqual([3]u32{ 0, MF_GRAYED, MF_CHECKED | MFT_RADIOCHECK }, [3]u32{ menu.items[0].flags, menu.items[1].flags, menu.items[2].flags });
    // Position 5 of the menu bar is not command 5.
    defer releaseForTest(0x7778);
    _ = CheckMenuItem(0x7778, 5, MF_BYPOSITION | MF_CHECKED);
    try std.testing.expectEqual(@as(u32, 0), GetMenuState(0x7778, 5, 0));
    try std.testing.expectEqual(MF_CHECKED, GetMenuState(0x7778, 5, MF_BYPOSITION));
}

test "SetMenuItemInfo, ModifyMenu and SetMenuDefaultItem change an item in place" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer releaseForTest(0x7779);
    for ([_]usize{ 961, 962 }) |id| _ = stub_AppendMenuA(0x7779, 0, id, @intFromPtr("Item"));
    const guest = struct {
        var text: [5]u8 = "Undo\x00".*;
    };
    var info: MENUITEMINFO = .{ .fMask = MIIM_TYPE | MIIM_STATE, .fType = MFT_RADIOCHECK, .fState = MF_CHECKED, .dwTypeData = @intCast(@intFromPtr(&guest.text)) };
    try std.testing.expectEqual(@as(i32, 1), SetMenuItemInfoA(0x7779, 961, 0, @intFromPtr(&info)));
    try std.testing.expectEqual(@as(i32, 0), SetMenuItemInfoA(0x7779, 999, 0, @intFromPtr(&info)));
    try expectMenu(0x7779, &.{ "Undo", "Item" });
    try std.testing.expectEqual(MF_CHECKED | MFT_RADIOCHECK, GetMenuState(0x7779, 961, 0));

    try std.testing.expectEqual(not_found, GetMenuDefaultItem(0x7779, 0, 0));
    try std.testing.expectEqual(@as(i32, 1), SetMenuDefaultItem(0x7779, 961, 0));
    try std.testing.expectEqual(@as(i32, 1), SetMenuDefaultItem(0x7779, 1, 1));
    try std.testing.expectEqual(@as(u32, 962), GetMenuDefaultItem(0x7779, 0, 0));
    try std.testing.expectEqual(MF_CHECKED | MFT_RADIOCHECK, GetMenuState(0x7779, 961, 0));

    try std.testing.expectEqual(@as(i32, 1), ModifyMenuA(0x7779, 0, MF_BYPOSITION | MF_GRAYED, 970, @intFromPtr("New")));
    try expectMenu(0x7779, &.{ "New", "Item" });
    try std.testing.expectEqual(MF_GRAYED, GetMenuState(0x7779, 970, 0));
}

test "a context menu lists the items of its submenus" {
    defer releaseForTest(0x777A);
    defer releaseForTest(0x777B);
    _ = stub_AppendMenuA(0x777A, 0, 981, @intFromPtr("Open"));
    _ = stub_AppendMenuA(0x777A, MF_SEPARATOR, 0, 0);
    _ = stub_AppendMenuA(0x777A, MF_POPUP, 0x777B, @intFromPtr("More"));
    _ = stub_AppendMenuA(0x777B, MF_CHECKED, 982, @intFromPtr("In"));
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeContextMenu(&out.writer, 0x777A, 0);
    try std.testing.expectEqualStrings(
        "[{\"id\":981,\"text\":\"Open\",\"disabled\":false,\"checked\":false,\"flags\":0}," ++
            "{\"id\":0,\"text\":\"\",\"separator\":true}," ++
            "{\"id\":0,\"text\":\"More\",\"disabled\":true,\"checked\":false,\"flags\":16,\"popup\":[" ++
            "{\"id\":982,\"text\":\"In\",\"disabled\":false,\"checked\":true,\"flags\":8}]}]",
        out.written(),
    );
}

fn releaseForTest(hMenu: usize) void {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    _ = releaseMenuLocked(hMenu);
}

test "a menu loaded from a resource is found by position and by command" {
    const testing = std.testing;
    // MENUITEMTEMPLATEHEADER, then flags, id unless a popup, and the name.
    const E = MF_END;
    const template = [_]u16{ 0, 0 } ++
        [_]u16{ MF_POPUP, 'F', 0, 0, 1, 'A', 0, 0, 0, 0 } ++ // F: A, a separator,
        [_]u16{ MF_POPUP, 'R', 0, E, 7, 'S', 0 } ++ // R with S,
        [_]u16{ E | MF_GRAYED, 2, 'B', 0 } ++ // and B
        [_]u16{ MF_POPUP, 'E', 0, E, 3, 'C', 0 } ++
        [_]u16{ E, 4, 'H', 0 };
    const root = loadMenu(std.mem.sliceAsBytes(&template));
    const other = loadMenu(std.mem.sliceAsBytes(&template));
    defer _ = stub_DestroyMenu(other);
    try testing.expect(root != 0 and other != 0 and root != other);
    const file_menu = GetSubMenu(root, 0);
    const recent_menu = GetSubMenu(file_menu, 2);
    try testing.expectEqual([3]i32{ 3, 4, 1 }, [3]i32{ GetMenuItemCount(root), GetMenuItemCount(file_menu), GetMenuItemCount(recent_menu) });
    try testing.expectEqual(@as(u32, 7), GetMenuItemID(recent_menu, 0));
    try testing.expectEqual(@as(u32, 3), GetMenuItemID(GetSubMenu(root, 1), 0));
    try testing.expectEqual(not_found, GetMenuItemID(root, 0));
    try testing.expectEqual(@as(usize, 0), GetSubMenu(root, 2));
    // The resource's own state, then the one set: by position or by command.
    try testing.expectEqual(@as(i32, 1), EnableMenuItem(file_menu, 3, MF_BYPOSITION));
    try testing.expectEqual(@as(u32, 0), GetMenuState(root, 2, 0));
    try testing.expectEqual(@as(u32, 0), CheckMenuItem(root, 7, MF_CHECKED));
    try testing.expectEqual(MF_CHECKED, GetMenuState(recent_menu, 0, MF_BYPOSITION));
    try testing.expectEqual(@as(i32, 0), EnableMenuItem(root, 0, MF_BYPOSITION | MF_GRAYED));
    try testing.expectEqual(@as(u32, 4 << 8 | MF_POPUP | MF_GRAYED), GetMenuState(root, 0, MF_BYPOSITION));
    try testing.expectEqual(@as(i32, -1), EnableMenuItem(root, 9, MF_BYPOSITION));
    try testing.expectEqual(@as(u32, 0), GetMenuState(other, 7, 0)); // a menu of its own
    var text: [4]u8 = @splat(0xCC);
    try testing.expectEqual(@as(i32, 1), GetMenuStringA(root, 7, @intFromPtr(&text), text.len, 0));
    try testing.expectEqualStrings("S\x00", text[0..2]);

    // As the menu bar: the frontends number the submenus in the order they start.
    const saved = .{ bar, user32.getWindowHasMenu() };
    defer {
        bar = saved[0];
        user32.setWindowHasMenu(saved[1]);
    }
    const hwnd = user32.getGlobalHwnd();
    try testing.expectEqual(@as(i32, 1), SetMenu(hwnd, root));
    try testing.expectEqual(root, GetMenu(hwnd));
    const numbers = [_]?u32{ findPopupMenuLocked(root).?.number, findPopupMenuLocked(file_menu).?.number, findPopupMenuLocked(recent_menu).?.number, findPopupMenuLocked(GetSubMenu(root, 1)).?.number };
    try testing.expectEqualSlices(?u32, &.{ 0, 1, 2, 3 }, &numbers);
    try testing.expectEqual(@as(?u32, null), findPopupMenuLocked(other).?.number);

    // A menu goes with its submenus, and out of the bar.
    try testing.expectEqual([2]i32{ 1, 1 }, [2]i32{ IsMenu(root), IsMenu(recent_menu) });
    try testing.expectEqual(@as(i32, 1), stub_DestroyMenu(root));
    try testing.expectEqual([3]i32{ 0, 0, 0 }, [3]i32{ IsMenu(root), IsMenu(recent_menu), stub_DestroyMenu(root) });
    try testing.expectEqual(@as(usize, 0), GetMenu(hwnd));
    try testing.expectEqual(@as(i32, -1), GetMenuItemCount(file_menu));
}

test "a menu that contains itself is shown and destroyed once" {
    const h = CreateMenu();
    for ([_]usize{ h, 5 }, [_]u32{ MF_POPUP, 0 }) |id, flags| _ = stub_AppendMenuA(h, flags, id, @intFromPtr("Item"));
    var out: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    var submenus: u32 = 0;
    try writeMenuLocked(&writer, h, 0, &submenus);
    try std.testing.expectEqualStrings("[{\"id\":0,\"flags\":16,\"name\":\"Item\",\"popup\":[]},{\"id\":5,\"flags\":0,\"name\":\"Item\"}]", writer.buffered());
    try std.testing.expectEqual(@as(u32, 0), CheckMenuItem(h, 5, MF_CHECKED));
    try std.testing.expectEqual(@as(i32, 1), stub_DestroyMenu(h));
}

test "TrackPopupMenu returns the command or posts it" {
    const Frontend = struct {
        fn choose() void {
            // TrackPopupMenu resets the flag before it shows the menu.
            while (renderer.context_menu_chosen.load(.acquire)) std.atomic.spinLoopHint();
            runtime.pauseOrAdvance(20 * std.time.ns_per_ms);
            renderer.chooseContextMenu(941);
        }
    };
    const saved_hook = renderer.on_context_menu_chosen;
    defer renderer.on_context_menu_chosen = saved_hook;
    renderer.on_context_menu_chosen = struct {
        fn wake() void {
            user32.wakeQueue();
        }
    }.wake;
    const saved_backend = renderer.active_backend;
    defer renderer.active_backend = saved_backend;
    renderer.active_backend = .browser_wasm; // Shows nothing and does not refuse.
    defer releaseForTest(0x7776);
    _ = stub_AppendMenuA(0x7776, 0, 941, @intFromPtr("Item"));
    user32.pending_command_mutex.lock();
    const saved_head = user32.pending_messages_head;
    user32.pending_messages_head = user32.pending_messages_tail;
    user32.pending_command_mutex.unlock();
    defer {
        user32.pending_command_mutex.lock();
        user32.pending_messages_head = saved_head;
        user32.pending_command_mutex.unlock();
    }
    for ([_]struct { u32, i32, bool }{
        .{ 0x0100, 941, false }, // TPM_RETURNCMD
        .{ 0x0080, 1, false }, // TPM_NONOTIFY
        .{ 0, 1, true },
    }) |case| {
        renderer.context_menu_chosen.store(true, .release);
        const frontend = try std.Thread.spawn(.{}, Frontend.choose, .{});
        defer frontend.join();
        try std.testing.expectEqual(case[1], TrackPopupMenu(0x7776, case[0], 0, 0, 0, 0x4321, 0));
        try std.testing.expectEqual(case[2], user32.pending_messages_head != user32.pending_messages_tail);
    }
    const msg = user32.pending_messages[user32.pending_messages_tail];
    try std.testing.expectEqual([3]u32{ 0x4321, w32.WM_COMMAND, 941 }, [3]u32{ msg.hwnd, msg.message, msg.wParam });
}

test "a menu bar takes its row from the client area of the window" {
    const testing = std.testing;
    const hwnd = user32.getGlobalHwnd();
    const saved_info = .{ user32.window_info_table, user32.window_info_count };
    const saved = .{ bar, user32.getWindowHasMenu(), user32.getWindowWidth(), user32.getWindowHeight(), user32.getCurrentClientWidth(), user32.getCurrentClientHeight(), user32.getWindowStyle() };
    defer {
        user32.window_info_table, user32.window_info_count = saved_info;
        bar = saved[0];
        user32.setWindowHasMenu(saved[1]);
        user32.setWindowWidth(saved[2]);
        user32.setWindowHeight(saved[3]);
        user32.setCurrentClientWidth(saved[4]);
        user32.setCurrentClientHeight(saved[5]);
        user32.setWindowStyle(saved[6]);
    }
    user32.window_info_table[0] = .{ .hwnd = hwnd };
    user32.window_info_count = 1;
    user32.setWindowStyle(0x00CF0000); // WS_OVERLAPPEDWINDOW
    user32.setWindowWidth(200);
    user32.setWindowHeight(150);
    bar = 0;
    user32.setWindowHasMenu(false);
    window.menuBarChanged(hwnd);
    const without = [2]i32{ user32.getCurrentClientWidth(), user32.getCurrentClientHeight() };
    const root = CreateMenu();
    defer _ = stub_DestroyMenu(root);
    try testing.expectEqual(@as(i32, 1), SetMenu(hwnd, root));
    const row = user32.calcFrameAdjustments(user32.getWindowStyle(), true, 0).top - user32.calcFrameAdjustments(user32.getWindowStyle(), false, 0).top;
    try testing.expect(row > 0);
    try testing.expectEqual([4]i32{ without[0], without[1] - row, 200, 150 }, [4]i32{ user32.getCurrentClientWidth(), user32.getCurrentClientHeight(), user32.getWindowWidth(), user32.getWindowHeight() });
    try testing.expectEqual(@as(i32, 1), SetMenu(hwnd, 0));
    try testing.expectEqual(without, [2]i32{ user32.getCurrentClientWidth(), user32.getCurrentClientHeight() });
}

test "a program hears of every menu under the bar before it opens, then the UI" {
    const testing = std.testing;
    const message = @import("message.zig");
    const saved = .{ bar, user32.getGlobalHwnd() };
    defer {
        bar = saved[0];
        user32.setGlobalHwnd(saved[1]);
    }
    const hwnd = 0x5C01;
    user32.setGlobalHwnd(hwnd);
    bar = 0;
    try testing.expect(!barOpens());

    const root = CreateMenu();
    defer _ = stub_DestroyMenu(root);
    const file = CreateMenu();
    const recent = CreateMenu();
    try testing.expect(insertPopupItem(root, at_end, true, 7, "Command", 0));
    try testing.expect(insertPopupItem(root, at_end, true, @intCast(file), "File", MF_POPUP));
    try testing.expect(insertPopupItem(file, at_end, true, @intCast(recent), "Recent", MF_POPUP));
    bar = root;
    renderer.menu_ready.store(false, .release);
    try testing.expect(barOpens());
    const expected = [_][3]usize{ .{ WM_INITMENU, root, 0 }, .{ WM_INITMENUPOPUP, file, 1 }, .{ WM_INITMENUPOPUP, recent, 0 }, .{ message.WM_NOTIFY, 0, message.menu_notice } };
    for (expected) |want| {
        var msg: user32.MSG = undefined;
        try testing.expectEqual(@as(i32, 1), message.PeekMessageA(&msg, hwnd, @intCast(want[0]), @intCast(want[0]), w32.PM_REMOVE));
        try testing.expectEqual(want, [3]usize{ msg.message, msg.wParam, @intCast(msg.lParam) });
        try testing.expect(!renderer.menu_ready.load(.acquire));
        try testing.expectEqual(want[0] == message.WM_NOTIFY, message.takeNotice(&msg));
    }
    try testing.expect(renderer.menu_ready.swap(false, .acq_rel));
}
