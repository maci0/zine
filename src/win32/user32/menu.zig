const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const w32cc = @import("../../calling_convention.zig");
const json_escape = @import("../../json_escape.zig");
/// Guards the popup-menu table, item-state table, and handle counter in
/// this module: guest threads may call menu APIs concurrently, and each is
/// check-then-insert on its count or a read-modify-write counter.
var menu_mutex = @import("../../runtime.zig").Mutex{};

pub fn stub_GetMenu(hWnd: usize) callconv(w32cc.WINAPI) usize {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: GetMenu\n", .{});
    return 0x00000999; // Dummy menu handle
}

pub fn stub_DrawMenuBar(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: DrawMenuBar\n", .{});
    return 1;
}

pub fn SetMenu(hWnd: usize, hMenu: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: SetMenu\n", .{});
    if (hMenu != 0) user32.setWindowHasMenu(true);
    return 1;
}

pub fn stub_DestroyMenu(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    releasePopupMenu(hMenu);
    menu_mutex.lock();
    defer menu_mutex.unlock();
    releaseMenuHandleLocked(hMenu);
    return 1;
}

pub fn stub_GetSubMenu(hMenu: usize, nPos: i32) callconv(w32cc.WINAPI) usize {
    _ = hMenu;
    _ = nPos;
    return 0x00000AAA;
}

pub fn stub_TrackPopupMenu(hMenu: usize, uFlags: u32, x: i32, y: i32, nReserved: i32, hWnd: usize, prcRect: usize) callconv(w32cc.WINAPI) i32 {
    return TrackPopupMenu(hMenu, uFlags, x, y, nReserved, hWnd, prcRect);
}

// --- Popup menu content tracking (CreatePopupMenu + AppendMenu* -> TrackPopupMenu) ---
const PopupItem = struct {
    id: i32,
    text: [256]u8,
    len: u16,
    flags: u32, // MF_* flags (CHECKED/GRAYED/DISABLED/SEPARATOR)
};
const PopupMenu = struct {
    hMenu: usize,
    items: [48]PopupItem,
    count: usize,
};
var popup_menus: [16]PopupMenu = undefined;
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

fn findPopupMenu(hMenu: usize) ?*PopupMenu {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    return findPopupMenuLocked(hMenu);
}

/// Value copy of a popup menu (sanctioned copy-out, cf.
/// snapshotWindowInfo / copyControlClass). `findPopupMenu`'s pointer
/// escapes its lock: TrackPopupMenu built 4 KiB of JSON from it unlocked
/// while a concurrent DestroyMenu swap-removed/reused the slot.
fn snapshotPopupMenu(hMenu: usize) ?PopupMenu {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return null;
    var out: PopupMenu = undefined;
    @memcpy(@as([*]u8, @ptrCast(&out))[0..@sizeOf(PopupMenu)], @as([*]const u8, @ptrCast(pm))[0..@sizeOf(PopupMenu)]);
    _ = &out;
    return out;
}

/// Null when the table holds its 16 menus already. Handing back the last one
/// instead would alias a new menu onto an unrelated one, and every item the
/// guest appended to it would appear in the other menu. Caller holds
/// `menu_mutex`.
fn getOrCreatePopupMenuLocked(hMenu: usize) ?*PopupMenu {
    if (findPopupMenuLocked(hMenu)) |pm| return pm;
    if (popup_menu_count < popup_menus.len) {
        const pm = &popup_menus[popup_menu_count];
        popup_menu_count += 1;
        pm.* = .{ .hMenu = hMenu, .items = undefined, .count = 0 };
        return pm;
    }
    log.err("USER32: cannot track popup menu 0x{x}, the {d}-menu table is full", .{ hMenu, popup_menus.len });
    return null;
}

/// Swap-remove the tracked popup menu and its per-item state. Without this
/// DestroyMenu left the 16-entry table holding a dead handle forever, so a
/// create/append/destroy loop exhausted it and later menus showed nothing.
fn releasePopupMenu(hMenu: usize) void {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    var i: usize = popup_menu_count;
    while (i > 0) {
        i -= 1;
        if (popup_menus[i].hMenu != hMenu) continue;
        popup_menu_count -= 1;
        if (i != popup_menu_count) popup_menus[i] = popup_menus[popup_menu_count];
        break;
    }
    for (&menu_item_states) |*s| {
        if (s.used and s.key.hMenu == hMenu) s.used = false;
    }
}

fn addPopupItem(hMenu: usize, id: i32, text: []const u8, flags: u32) bool {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = getOrCreatePopupMenuLocked(hMenu) orelse return false;
    // A command id names its item: a retry/rerun of the same setup step
    // (same menu, same id) replaces that item in place instead of
    // stacking a second entry the user would see twice. Separators
    // (id -1) have no key and always append.
    if (id >= 0) for (pm.items[0..pm.count]) |*it| {
        if (it.id == id) {
            it.flags = flags;
            it.len = @intCast(text_utils.copyCString(&it.text, text));
            return true;
        }
    };
    if (pm.count >= pm.items.len) return false;
    const it = &pm.items[pm.count];
    pm.count += 1;
    it.* = .{ .id = id, .text = undefined, .len = 0, .flags = flags };
    it.len = @intCast(text_utils.copyCString(&it.text, text));
    return true;
}

/// InsertMenuA core: inserts `text` at `position`, or replaces in place.
/// The natural key is the command id when by_id, else the position:
/// a retry/rerun of the same setup step at an existing id/index replaces
/// that item instead of stacking a second entry. An index at/past the
/// end appends. Separators (id -1) have no id key and always insert.
fn insertPopupItem(hMenu: usize, position: u32, by_position: bool, id: i32, text: []const u8, flags: u32) bool {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = getOrCreatePopupMenuLocked(hMenu) orelse return false;
    if (!by_position and id >= 0) for (pm.items[0..pm.count]) |*entry| {
        if (entry.id == id) {
            entry.flags = flags;
            entry.len = @intCast(text_utils.copyCString(&entry.text, text));
            return true;
        }
    };
    const at: usize = if (by_position) @min(@as(usize, position), pm.count) else pm.count;
    if (at < pm.count and by_position) {
        pm.items[at].flags = flags;
        pm.items[at].len = @intCast(text_utils.copyCString(&pm.items[at].text, text));
        if (id >= 0) pm.items[at].id = id;
        return true;
    }
    if (pm.count >= pm.items.len) return false;
    var i: usize = pm.count;
    while (i > at) : (i -= 1) pm.items[i] = pm.items[i - 1];
    pm.count += 1;
    const entry = &pm.items[at];
    entry.* = .{ .id = id, .text = undefined, .len = 0, .flags = flags };
    entry.len = @intCast(text_utils.copyCString(&entry.text, text));
    return true;
}

pub fn stub_AppendMenuA(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    const MF_SEPARATOR: u32 = 0x0800;
    if (trace.enable_tracing) trace.print("USER32: AppendMenuA(menu={X}, id={d}, flags={x})\n", .{ hMenu, uIDNewItem, uFlags });
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!addPopupItem(hMenu, -1, "", uFlags)) return 0;
    } else if (lpNewItem != 0) {
        var text_buf: [256]u8 = undefined;
        if (!addPopupItem(hMenu, @intCast(uIDNewItem & 0xFFFF), ansi.toUtf8(trace.c_span(lpNewItem), &text_buf), uFlags)) return 0;
        // Mirror CHECKED/GRAYED/DISABLED into the item-state table so
        // GetMenuState reports them (like real Win32 menu construction).
        mirrorMenuSlotFlags(menuItemKey(hMenu, @as(u32, @intCast(uIDNewItem & 0xFFFF))), uFlags);
    }
    return 1;
}

pub fn AppendMenuW(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize) callconv(w32cc.WINAPI) i32 {
    const MF_SEPARATOR: u32 = 0x0800;
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!addPopupItem(hMenu, -1, "", uFlags)) return 0;
    } else if (lpNewItem != 0) {
        const w = trace.c_span_w(lpNewItem);
        var buf: [256]u8 = undefined;
        const name = text_utils.wideToUtf8(w, &buf);
        if (!addPopupItem(hMenu, @intCast(uIDNewItem & 0xFFFF), name, uFlags)) return 0;
        mirrorMenuSlotFlags(menuItemKey(hMenu, @as(u32, @intCast(uIDNewItem & 0xFFFF))), uFlags);
    }
    return 1;
}

/// TrackPopupMenu: show the popup menu in the web/FLTK UI and block modally
/// until the user picks an item (context_menu_select) or dismisses it.
pub fn TrackPopupMenu(hMenu: usize, uFlags: u32, x: i32, y: i32, nReserved: i32, hWnd: usize, prcRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = uFlags;
    _ = nReserved;
    _ = hWnd;
    _ = prcRect;
    const renderer = @import("../../gui/renderer.zig");
    const platform = @import("../../platform.zig");
    if (!platform.is_native or renderer.active_backend == .none) return 0; // no UI to show — don't block

    var pm_copy = snapshotPopupMenu(hMenu) orelse return 0;
    const pm = &pm_copy;

    // Items JSON for the frontend: [{"id":N,"text":"...","separator":..,"disabled":..,"checked":..}]
    var items_buf: [4096]u8 = undefined;
    var items_len: usize = 0;
    items_len = 1;
    items_buf[0] = '[';
    const MF_SEPARATOR: u32 = 0x0800;
    const MF_CHECKED: u32 = 0x0008;
    const MF_GRAYED: u32 = 0x0001;
    const MF_DISABLED: u32 = 0x0002;
    for (pm.items[0..pm.count], 0..) |it, idx| {
        var item_json: [512]u8 = undefined;
        var item_len: usize = 0;
        if ((it.flags & MF_SEPARATOR) != 0) {
            item_json[0] = '{';
            item_json[1] = '"';
            item_json[2] = 'i';
            item_json[3] = 'd';
            item_json[4] = '"';
            item_json[5] = ':';
            item_json[6] = '0';
            item_json[7] = ',';
            item_json[8] = '"';
            item_json[9] = 't';
            item_json[10] = 'e';
            item_json[11] = 'x';
            item_json[12] = 't';
            item_json[13] = '"';
            item_json[14] = ':';
            item_json[15] = '"';
            item_json[16] = '"';
            item_json[17] = ',';
            item_json[18] = '"';
            item_json[19] = 's';
            item_json[20] = 'e';
            item_json[21] = 'p';
            item_json[22] = 'a';
            item_json[23] = 'r';
            item_json[24] = 'a';
            item_json[25] = 't';
            item_json[26] = 'o';
            item_json[27] = 'r';
            item_json[28] = '"';
            item_json[29] = ':';
            item_json[30] = 't';
            item_json[31] = 'r';
            item_json[32] = 'u';
            item_json[33] = 'e';
            item_json[34] = '}';
            item_len = 35;
        } else {
            const disabled = (it.flags & (MF_GRAYED | MF_DISABLED)) != 0;
            const checked = (it.flags & MF_CHECKED) != 0;
            const written = std.mem.print(&item_json, "{{\"id\":{d},\"text\":\"", .{it.id}) catch return 0;
            item_len = written.len;
            item_len += json_escape.jsonEscape(it.text[0..it.len], item_json[item_len..]);
            const tail = std.mem.print(item_json[item_len..], "\",\"disabled\":{s},\"checked\":{s}}}", .{ if (disabled) "true" else "false", if (checked) "true" else "false" }) catch return 0;
            item_len += tail.len;
        }
        if (idx > 0) {
            if (items_len < items_buf.len) {
                items_buf[items_len] = ',';
                items_len += 1;
            }
        }
        if (items_len + item_len > items_buf.len) break;
        @memcpy(items_buf[items_len .. items_len + item_len], item_json[0..item_len]);
        items_len += item_len;
    }
    if (items_len < items_buf.len) {
        items_buf[items_len] = ']';
        items_len += 1;
    }

    if (trace.enable_tracing) trace.print("USER32: TrackPopupMenu({x}) -> show_context_menu({d},{d})\n", .{ hMenu, x, y });

    // Reset BEFORE publishing the menu: a selection stored by the backend
    // threads is only valid after this point, so it cannot be wiped by a
    // late-running reset on this thread.
    renderer.context_menu_chosen.store(false, .release);
    renderer.context_menu_result.store(0, .release);

    renderer.showContextMenu(x, y, items_buf[0..items_len]);

    // Block until the frontend reports a selection (context_menu_select).
    // Atomic load: the flag is stored from FLTK/web backend threads; a plain
    // bool could be hoisted out of this loop by the optimizer.
    while (!renderer.context_menu_chosen.load(.acquire)) {
        // Simulated time under a virtual clock: the guest's timeline advances
        // by the wait, not by how long the host needed to answer.
        @import("../../runtime.zig").pauseOrAdvance(10 * std.time.ns_per_ms);
    }
    const chosen = renderer.context_menu_result.load(.acquire);
    if (trace.enable_tracing) trace.print("USER32: TrackPopupMenu -> {d}\n", .{chosen});
    return @intCast(chosen);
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

/// Null when the table is full: the item then has no recorded state, which
/// reads back as no flags set. Reusing a live slot instead would report one
/// item's flags as another's.
fn findOrAllocMenuSlotLocked(key: MenuItemKey) ?*MenuItemState {
    // Find existing
    for (&menu_item_states) |*s| {
        if (s.used and s.key.hMenu == key.hMenu and s.key.uId == key.uId) return s;
    }
    // Allocate new
    for (&menu_item_states) |*s| {
        if (!s.used) {
            s.key = key;
            s.flags = 0;
            s.used = true;
            return s;
        }
    }
    return null;
}

/// Replaces the CHECKED/GRAYED/DISABLED bits of `key`'s slot with those in
/// `flags`, find-and-write in one critical section. Returning the slot for
/// the caller to write after the lock drops let a DeleteMenu free the slot
/// and a realloc for another item claim it in between, landing this item's
/// flags on the wrong menu item.
fn mirrorMenuSlotFlags(key: MenuItemKey, flags: u32) void {
    const mask: u32 = 0x0008 | 0x0001 | 0x0002; // MF_CHECKED | MF_GRAYED | MF_DISABLED
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const slot = findOrAllocMenuSlotLocked(key) orelse return;
    slot.flags = (slot.flags & ~mask) | (flags & mask);
}

pub fn CheckMenuItem(hMenu: usize, uIDCheckItem: u32, uCheck: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("USER32: CheckMenuItem(menu={X}, item={d}, check={x})\n", .{ hMenu, uIDCheckItem, uCheck });
    const MF_CHECKED: u32 = 0x0008;
    const key = menuItemKey(hMenu, uIDCheckItem);
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const slot = findOrAllocMenuSlotLocked(key) orelse return 0;
    const prev = slot.flags & MF_CHECKED;
    if ((uCheck & MF_CHECKED) != 0) {
        slot.flags |= MF_CHECKED;
    } else {
        slot.flags &= ~MF_CHECKED;
    }
    return prev;
}

var next_menu_handle: usize = 0x00001000;

/// Live menus created here, so DestroyMenu can recycle the handle value.
/// CreateMenu handed out a bare counter and DestroyMenu only released
/// tracking: a create/destroy loop burned handle space forever (and the
/// counter eventually wrapped into dummy ranges). Pool it like the
/// 16-entry tracking table already is. Caller holds menu_mutex; null when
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

const MAX_LIVE_MENUS = 64;
var live_menu_handles: [MAX_LIVE_MENUS]usize = @splat(0);
var live_menu_handle_count: usize = 0;

fn releaseMenuHandleLocked(handle: usize) void {
    for (live_menu_handles[0..live_menu_handle_count], 0..) |h, i| {
        if (h != handle) continue;
        live_menu_handle_count -= 1;
        if (i != live_menu_handle_count) live_menu_handles[i] = live_menu_handles[live_menu_handle_count];
        return;
    }
}

pub fn CreateMenu() callconv(w32cc.WINAPI) usize {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const handle = allocMenuHandleLocked() orelse return 0;
    if (trace.enable_tracing) trace.print("USER32: CreateMenu() -> 0x{X}\n", .{handle});
    return handle;
}

pub fn CreatePopupMenu() callconv(w32cc.WINAPI) usize {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const handle = allocMenuHandleLocked() orelse return 0;
    if (trace.enable_tracing) trace.print("USER32: CreatePopupMenu() -> 0x{X}\n", .{handle});
    return handle;
}

pub fn EnableMenuItem(hMenu: usize, uIDEnableItem: u32, uEnable: u32) callconv(w32cc.WINAPI) i32 {
    const MF_GRAYED: u32 = 0x0001;
    const MF_DISABLED: u32 = 0x0002;
    const key = menuItemKey(hMenu, uIDEnableItem);
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const slot = findOrAllocMenuSlotLocked(key) orelse return 0;
    const prev: i32 = @bitCast(slot.flags & (MF_GRAYED | MF_DISABLED));
    // Clear old enable state, set new
    slot.flags &= ~(MF_GRAYED | MF_DISABLED);
    slot.flags |= uEnable & (MF_GRAYED | MF_DISABLED);
    return prev;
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
    const MF_SEPARATOR: u32 = 0x0800;
    const MF_BYPOSITION: u32 = 0x0400;
    const MF_STRING: u32 = 0x0000;
    if (trace.enable_tracing) trace.print("USER32: InsertMenu{s} (menu={X}, pos={d}, id={d}, flags={x})\n", .{ if (wide) "W" else "A", hMenu, uPosition, uIDNewItem, uFlags });
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!insertPopupItem(hMenu, uPosition, true, -1, "", uFlags)) return 0;
        return 1;
    }
    if (lpNewItem == 0) return 1;
    // MF_BYCOMMAND is 0, so it cannot be told from the default by flags
    // alone. Win32 docs: the default is by position. Guests that mean by
    // command pass the command id in uPosition and the same id as
    // uIDNewItem (the only usable form, since a popup handle in that slot
    // for MF_POPUP is a different flag); when uPosition equals the id and
    // an item with that id already exists, key by id so a rerun replaces
    // it. Otherwise key by position (the documented default), which also
    // keeps one item per index on rerun.
    var text_buf: [256]u8 = undefined;
    var text: []const u8 = undefined;
    if (wide) {
        text = text_utils.wideToUtf8(trace.c_span_w(lpNewItem), &text_buf);
    } else {
        text = ansi.toUtf8(trace.c_span(lpNewItem), &text_buf);
    }
    _ = MF_STRING;
    const id: i32 = @intCast(uIDNewItem & 0xFFFF);
    const by_position = (uFlags & MF_BYPOSITION) != 0 or uPosition != uIDNewItem;
    if (!insertPopupItem(hMenu, uPosition, by_position, id, text, uFlags)) return 0;
    mirrorMenuSlotFlags(menuItemKey(hMenu, @as(u32, @intCast(uIDNewItem & 0xFFFF))), uFlags);
    return 1;
}

/// InsertMenuItemA. Implementation status: Partially implemented (reads
/// MENUITEMINFOA wID/fType/fState/dwTypeData from the guest struct).
pub fn stub_InsertMenuItemA(hMenu: usize, item: u32, fByPosition: i32, lpmi: usize) callconv(w32cc.WINAPI) i32 {
    const MF_SEPARATOR: u32 = 0x0800;
    const MF_CHECKED: u32 = 0x0008;
    const MF_GRAYED: u32 = 0x0001;
    const MF_DISABLED: u32 = 0x0002;
    const MFT_SEPARATOR: u32 = 0x00000800;
    const MIIM_ID: u32 = 0x02;
    const MIIM_TYPE: u32 = 0x10;
    const MIIM_STRING: u32 = 0x40;
    const MIIM_STATE: u32 = 0x01;
    const MIIM_FTYPE: u32 = 0x80;
    if (trace.enable_tracing) trace.print("USER32: InsertMenuItemA(menu={X}, item={d}, byPos={d})\n", .{ hMenu, item, fByPosition });
    if (lpmi == 0) return 1;
    const mi: [*]const u8 = @ptrFromInt(trace.addr(lpmi));
    const fmask = std.mem.readInt(u32, mi[4..8], .little);
    const ftype = std.mem.readInt(u32, mi[8..12], .little);
    var flags: u32 = 0;
    const is_sep = (fmask & (MIIM_TYPE | MIIM_FTYPE)) != 0 and (ftype & MFT_SEPARATOR) != 0;
    if (fmask & MIIM_STATE != 0) {
        const state = std.mem.readInt(u32, mi[16..20], .little);
        flags |= state & (MF_CHECKED | MF_GRAYED | MF_DISABLED);
    }
    if (is_sep) flags |= MF_SEPARATOR;
    const w_id = std.mem.readInt(u32, mi[12..16], .little);
    const id: i32 = if (fmask & MIIM_ID != 0) @intCast(w_id & 0xFFFF) else -1;
    var text_buf: [256]u8 = undefined;
    var text: []const u8 = "";
    if ((fmask & MIIM_STRING) != 0 and !is_sep) {
        const type_data = std.mem.readInt(u32, mi[32..36], .little);
        if (type_data != 0) text = ansi.toUtf8(trace.c_span(@as(usize, type_data)), &text_buf);
    }
    if (!insertPopupItem(hMenu, item, fByPosition != 0, id, text, flags)) return 0;
    if (id >= 0) {
        mirrorMenuSlotFlags(menuItemKey(hMenu, @as(u32, @intCast(w_id & 0xFFFF))), flags);
    }
    return 1;
}

/// Deletes a menu item (by position when MF_BYPOSITION set, else by
/// command id), freeing its item-state slot. RemoveMenu shares this stub:
/// it deletes the item but keeps the submenu. Previously a no-op, so a
/// guest rebuilding a menu in a loop (delete old item, append new) grew
/// the tracked popup list and the 64-entry item-state table until both
/// were full for the process lifetime.
pub fn stub_DeleteMenu(hMenu: usize, uPosition: u32, uFlags: u32) callconv(w32cc.WINAPI) i32 {
    const MF_BYPOSITION: u32 = 0x0400;
    if (trace.enable_tracing) trace.print("USER32: DeleteMenu(menu={X}, pos={d}, flags={x})\n", .{ hMenu, uPosition, uFlags });
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return 1;
    const by_position = (uFlags & MF_BYPOSITION) != 0;
    var idx: ?usize = null;
    for (pm.items[0..pm.count], 0..) |it, i| {
        if (by_position) {
            if (i == uPosition) {
                idx = i;
                break;
            }
        } else if (it.id >= 0 and @as(u32, @intCast(it.id)) == uPosition) {
            idx = i;
            break;
        } else if (it.id < 0 and uPosition == 0xFFFF_FFFF) {
            idx = i;
            break;
        }
    }
    const at = idx orelse {
        // Nothing tracked at that key: still drop any stale item state
        // for a by-command delete so the slot can be reused.
        if (!by_position) {
            for (&menu_item_states) |*s| {
                if (s.used and s.key.hMenu == hMenu and s.key.uId == uPosition) s.used = false;
            }
        }
        return 1;
    };
    const removed_id = pm.items[at].id;
    var i = at;
    while (i + 1 < pm.count) : (i += 1) pm.items[i] = pm.items[i + 1];
    pm.count -= 1;
    if (removed_id >= 0) {
        for (&menu_item_states) |*s| {
            if (s.used and s.key.hMenu == hMenu and s.key.uId == @as(u32, @intCast(removed_id))) s.used = false;
        }
    }
    return 1;
}

pub fn stub_GetMenuItemCount(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return 0;
    return @intCast(pm.count);
}

pub fn GetMenuState(hMenu: usize, uId: u32, uFlags: u32) callconv(w32cc.WINAPI) u32 {
    _ = uFlags;
    const key = menuItemKey(hMenu, uId);
    if (trace.enable_tracing) trace.print("USER32: GetMenuState(menu={X}, id={d})\n", .{ hMenu, uId });
    menu_mutex.lock();
    defer menu_mutex.unlock();
    for (&menu_item_states) |*s| {
        if (s.used and s.key.hMenu == key.hMenu and s.key.uId == key.uId) return s.flags;
    }
    return 0;
}

pub fn stub_CheckMenuRadioItem(hMenu: usize, first: u32, last: u32, check: u32, flags: u32) callconv(w32cc.WINAPI) i32 {
    _ = hMenu;
    _ = first;
    _ = last;
    _ = check;
    _ = flags;
    return 1;
}

/// Retrieves information about a menu item.
/// Implementation status: Partially implemented (returns safe defaults for common fMask values)
pub fn GetMenuItemInfoA(hMenu: usize, uItem: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMenu;
    if (trace.enable_tracing) trace.print("USER32: GetMenuItemInfoA(item={d}, byPos={d})\n", .{ uItem, fByPosition });
    if (lpmii == 0) return 0;

    // Read fMask at offset +4
    const fMask = @as(*align(1) const u32, @ptrFromInt(lpmii + 4)).*;

    const MIIM_ID: u32 = 0x02;
    const MIIM_SUBMENU: u32 = 0x04;
    const MIIM_TYPE: u32 = 0x10;
    const MIIM_STRING: u32 = 0x40;

    // If fMask has MIIM_TYPE (0x10), set fType at +8 to MFT_STRING (0)
    if (fMask & MIIM_TYPE != 0) {
        @as(*align(1) u32, @ptrFromInt(lpmii + 8)).* = 0; // MFT_STRING
    }

    // If fMask has MIIM_ID (0x02), set wID at +12 to uItem
    if (fMask & MIIM_ID != 0) {
        @as(*align(1) u32, @ptrFromInt(lpmii + 12)).* = uItem;
    }

    // If fMask has MIIM_SUBMENU (0x04), set hSubMenu at +20 to 0
    if (fMask & MIIM_SUBMENU != 0) {
        @as(*align(1) u32, @ptrFromInt(lpmii + 20)).* = 0;
    }

    // If fMask has MIIM_STRING (0x40), write empty string to dwTypeData
    if (fMask & MIIM_STRING != 0) {
        const dwTypeData = @as(*align(1) u32, @ptrFromInt(lpmii + 32)).*;
        if (dwTypeData != 0) {
            @as(*u8, @ptrFromInt(dwTypeData)).* = 0; // empty string
        }
        // Set cch at +36 to 0 (empty string length)
        @as(*align(1) u32, @ptrFromInt(lpmii + 36)).* = 0;
    }

    return 1; // success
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

test "retry: AppendMenuA same id twice keeps one popup item" {
    defer releasePopupMenu(0x7771);
    const mf_string: u32 = 0x0000;
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 901, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 901, @intFromPtr("Open\x00".ptr)));
    const pm = findPopupMenu(0x7771).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 902, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 2), findPopupMenu(0x7771).?.count);
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 902, @intFromPtr("Save As\x00".ptr)));
    const pm2 = findPopupMenu(0x7771).?;
    try std.testing.expectEqual(@as(usize, 2), pm2.count);
    try std.testing.expectEqualStrings("Save As", pm2.items[1].text[0..pm2.items[1].len]);
}

test "retry: InsertMenuA by position and by command keeps one item" {
    defer releasePopupMenu(0x7772);
    const mf_string: u32 = 0x0000;
    const mf_byposition: u32 = 0x0400;
    const mf_bycommand: u32 = 0x0000;
    // By position: same index twice replaces, does not stack.
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 0, mf_string | mf_byposition, 910, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 0, mf_string | mf_byposition, 910, @intFromPtr("Open\x00".ptr)));
    const pm = findPopupMenu(0x7772).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 1, mf_string | mf_byposition, 911, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 2), findPopupMenu(0x7772).?.count);
    // By position at an existing index with new text replaces that slot.
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 1, mf_string | mf_byposition, 911, @intFromPtr("Save As\x00".ptr)));
    const pm2 = findPopupMenu(0x7772).?;
    try std.testing.expectEqual(@as(usize, 2), pm2.count);
    try std.testing.expectEqualStrings("Save As", pm2.items[1].text[0..pm2.items[1].len]);
    // By command: same id twice replaces, a new id appends.
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 911, mf_string | mf_bycommand, 911, @intFromPtr("Save Now\x00".ptr)));
    const pm3 = findPopupMenu(0x7772).?;
    try std.testing.expectEqual(@as(usize, 2), pm3.count);
    try std.testing.expectEqualStrings("Save Now", pm3.items[1].text[0..pm3.items[1].len]);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 912, mf_string | mf_bycommand, 912, @intFromPtr("Exit\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 3), findPopupMenu(0x7772).?.count);
}

test "retry: InsertMenuItemA by position twice keeps one item" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer releasePopupMenu(0x7773);
    var mii: [48]u8 = @splat(0);
    // cbSize, fMask=STATE|ID|STRING, fType=0, wID, fState, dwTypeData at +32.
    std.mem.writeInt(u32, mii[4..8], 0x01 | 0x02 | 0x40, .little);
    std.mem.writeInt(u32, mii[12..16], 920, .little);
    const label = "Print\x00";
    std.mem.writeInt(u32, mii[32..36], @intCast(@intFromPtr(label.ptr)), .little);
    const lp = @intFromPtr(&mii);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 0, 1, lp));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 0, 1, lp));
    const pm = findPopupMenu(0x7773).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqualStrings("Print", pm.items[0].text[0..pm.items[0].len]);
    // By command at the same id replaces text, still one item.
    const label2 = "Print Preview\x00";
    std.mem.writeInt(u32, mii[32..36], @intCast(@intFromPtr(label2.ptr)), .little);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 920, 0, lp));
    const pm2 = findPopupMenu(0x7773).?;
    try std.testing.expectEqual(@as(usize, 1), pm2.count);
    try std.testing.expectEqualStrings("Print Preview", pm2.items[0].text[0..pm2.items[0].len]);
}

test "DeleteMenu removes the item and frees its state slot" {
    defer releasePopupMenu(0x7774);
    const mf_string: u32 = 0x0000;
    const mf_bypposition: u32 = 0x0400;
    const mf_checked: u32 = 0x0008;
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string | mf_checked, 930, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string, 931, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 2), stub_GetMenuItemCount(0x7774));
    try std.testing.expectEqual(@as(u32, mf_checked), GetMenuState(0x7774, 930, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteMenu(0x7774, 930, mf_string));
    try std.testing.expectEqual(@as(i32, 1), stub_GetMenuItemCount(0x7774));
    try std.testing.expectEqual(@as(u32, 0), GetMenuState(0x7774, 930, 0));
    try std.testing.expectEqual(@as(i32, 1), stub_DeleteMenu(0x7774, 0, mf_bypposition));
    try std.testing.expectEqual(@as(i32, 0), stub_GetMenuItemCount(0x7774));
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7774, mf_string, 930, @intFromPtr("Open\x00".ptr)));
    try std.testing.expectEqual(@as(i32, 1), stub_GetMenuItemCount(0x7774));
}

test "CreateMenu/DestroyMenu cycle recycles handle values" {
    for (0..200) |_| {
        const h = CreateMenu();
        try std.testing.expect(h != 0);
        try std.testing.expectEqual(@as(i32, 1), stub_DestroyMenu(h));
    }
    const a = CreatePopupMenu();
    const b = CreatePopupMenu();
    try std.testing.expect(a != 0 and b != 0 and a != b);
    _ = stub_DestroyMenu(a);
    _ = stub_DestroyMenu(b);
}

test "concurrent CreateMenu at a near-full table hands out only the free slots" {
    // Prefill the live-handle table, free four slots, then race sixteen
    // creators at it: exactly the four freed slots may succeed each round.
    // The full-check and the append used to be separate lock acquisitions,
    // so every racer passed the check and appended past the array end
    // (bounds panic in debug, silent corruption of adjacent globals in
    // release), and handed out more handles than the table has slots for.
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
    defer releasePopupMenu(menu_a);
    defer releasePopupMenu(menu_b);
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
    defer releasePopupMenu(hMenu);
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
