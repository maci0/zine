const std = @import("std");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const json_escape = @import("../../json_escape.zig");
/// Guards the popup-menu table, item-state table, and handle counter in
/// this module: guest threads may call menu APIs concurrently, and each is
/// check-then-insert on its count or a read-modify-write counter.
var menu_mutex = @import("../../runtime.zig").Mutex{};

pub fn stub_GetMenu(hWnd: usize) callconv(w32cc.WINAPI) usize {
    _ = hWnd;
    if (trace.enable_tracing) trace.print("USER32: GetMenu\n", .{});
    return bar_handle;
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

/// A submenu of the menu bar, or one a guest appended. LoadMenu answers with the
/// menu bar for every resource, so a position it lacks may exist in the menu the
/// guest meant: that gets a handle that names no items.
pub fn GetSubMenu(hMenu: usize, nPos: i32) callconv(w32cc.WINAPI) usize {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pos: u32 = @bitCast(nPos);
    if (findPopupMenuLocked(hMenu)) |pm| {
        if (pos >= pm.count or (pm.items[pos].flags & MF_POPUP) == 0) return 0;
        return @intCast(@max(pm.items[pos].id, 0));
    }
    if (findBarItemLocked(hMenu, pos, MF_BYPOSITION)) |item| if (item.submenu != 0) return submenu_handle_base + item.submenu;
    return 0x00000AAA;
}

// --- Items of the menu bar, from the resource the frontend shows ---

pub const bar_handle: usize = 0x00000999;
/// Plus the submenu's number: 1 for the first popup of the resource, in the order
/// they start. The frontends number them the same way.
const submenu_handle_base: usize = 0x0000AA00;
/// Id under which the frontends know submenu `n`: command ids have 16 bits.
const submenu_id_base: u32 = 0x10000;

/// `menu` is the submenu the item is in, 0 for the bar; `submenu` the one it
/// opens, 0 for a command.
const BarItem = struct { menu: u8, submenu: u8, id: u32, flags: u32 };
var bar_items: [256]BarItem = undefined;
var bar_count: usize = 0;
var bar_submenus: u8 = 0;
var bar_loaded = false;

/// Caller holds `menu_mutex`.
fn loadBarLocked() void {
    if (bar_loaded) return;
    const renderer = @import("../../gui/renderer.zig");
    const allocator = @import("../../runtime.zig").gpa();
    const json = blk: {
        renderer.cache_mutex.lock();
        defer renderer.cache_mutex.unlock();
        break :blk allocator.dupe(u8, renderer.dynamic_menu_json orelse return) catch return;
    };
    defer allocator.free(json);
    bar_loaded = true;
    const parsed = std.json.parseFromSlice(struct { menu: []const MenuNode }, allocator, json, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    addBarItemsLocked(parsed.value.menu, 0);
}

const MenuNode = struct { id: u32, flags: u32, popup: ?[]const MenuNode = null };

fn addBarItemsLocked(nodes: []const MenuNode, menu: u8) void {
    for (nodes) |node| {
        if (bar_count == bar_items.len or bar_submenus == 255) return;
        if (node.popup != null) bar_submenus += 1;
        const submenu = if (node.popup != null) bar_submenus else 0;
        bar_items[bar_count] = .{ .menu = menu, .submenu = submenu, .id = node.id, .flags = node.flags & ~MF_END };
        bar_count += 1;
        if (node.popup) |children| addBarItemsLocked(children, submenu);
    }
}

/// Number of the bar's submenu `hMenu` names, 0 for the bar itself; null for any
/// other menu, or when the program has no menu resource. Caller holds
/// `menu_mutex`.
fn barMenuLocked(hMenu: usize) ?u8 {
    loadBarLocked();
    if (bar_count == 0) return null;
    if (hMenu == bar_handle) return 0;
    if (hMenu <= submenu_handle_base or hMenu > submenu_handle_base + bar_submenus) return null;
    return @intCast(hMenu - submenu_handle_base);
}

/// The menu bar item `item` names: an index into `hMenu` with MF_BYPOSITION,
/// else a command id anywhere in the bar. Caller holds `menu_mutex`.
fn findBarItemLocked(hMenu: usize, item: u32, flags: u32) ?*BarItem {
    const menu = barMenuLocked(hMenu) orelse return null;
    const by_position = (flags & MF_BYPOSITION) != 0;
    var index: u32 = 0;
    for (bar_items[0..bar_count]) |*it| {
        if (!by_position) {
            if (it.submenu == 0 and it.id == item and item != 0) return it;
        } else if (it.menu == menu) {
            if (index == item) return it;
            index += 1;
        }
    }
    return null;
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

/// Value copy of a popup menu (sanctioned copy-out, cf.
/// snapshotWindowInfo / copyControlClass). TrackPopupMenu once built 4 KiB
/// of JSON from the live entry unlocked while a concurrent DestroyMenu swap-removed/reused the slot.
fn snapshotPopupMenu(hMenu: usize) ?PopupMenu {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = findPopupMenuLocked(hMenu) orelse return null;
    return pm.*;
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

const MF_SEPARATOR: u32 = 0x0800;
const at_end: u32 = std.math.maxInt(u32);

/// AppendMenu / InsertMenu core. A separator goes in before `position` (an
/// index when by_position, else the command id of the item it precedes) and
/// moves the rest down. Other items replace one in place: the natural key is
/// the command id when !by_position, else the position, so a retry/rerun of the
/// same setup step replaces that item instead of stacking a second entry the
/// user would see twice. An unknown id or an index at/past the end appends.
fn insertPopupItem(hMenu: usize, position: u32, by_position: bool, id: i32, text: []const u8, flags: u32) bool {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pm = getOrCreatePopupMenuLocked(hMenu) orelse return false;
    const separator = (flags & MF_SEPARATOR) != 0;
    const key: i64 = if (separator) position else id;
    const at = if (by_position) @min(position, pm.count) else for (pm.items[0..pm.count], 0..) |*it, i| {
        if (key >= 0 and it.id == key and (separator or (it.flags & MF_SEPARATOR) == 0)) break i;
    } else pm.count;
    const inserted = separator or at == pm.count;
    if (inserted) {
        if (pm.count >= pm.items.len) return false;
        std.mem.copyBackwards(PopupItem, pm.items[at + 1 .. pm.count + 1], pm.items[at..pm.count]);
        pm.count += 1;
    }
    const it = &pm.items[at];
    if (inserted or id >= 0) it.id = id;
    it.flags = flags;
    it.len = @intCast(text_utils.copyCString(&it.text, text));
    return true;
}

fn appendMenu(hMenu: usize, uFlags: u32, uIDNewItem: usize, lpNewItem: usize, wide: bool) i32 {
    if ((uFlags & MF_SEPARATOR) != 0) {
        if (!insertPopupItem(hMenu, at_end, true, -1, "", uFlags)) return 0;
    } else if (lpNewItem != 0) {
        const id: u32 = @intCast(uIDNewItem & 0xFFFF);
        var text_buf: [256]u8 = undefined;
        if (!insertPopupItem(hMenu, 0, false, @intCast(id), user32.guestText(lpNewItem, wide, &text_buf), uFlags)) return 0;
        // Mirror CHECKED/GRAYED/DISABLED into the item-state table so
        // GetMenuState reports them (like real Win32 menu construction).
        mirrorMenuSlotFlags(menuItemKey(hMenu, id), uFlags);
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

/// TrackPopupMenu: show the popup menu in the web/FLTK UI and block modally
/// until the user picks an item (context_menu_select) or dismisses it.
pub fn TrackPopupMenu(hMenu: usize, uFlags: u32, x: i32, y: i32, nReserved: i32, hWnd: usize, prcRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ nReserved, prcRect };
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
    for (pm.items[0..pm.count], 0..) |it, idx| {
        var item_json: [512]u8 = undefined;
        var item_len: usize = 0;
        if ((it.flags & MF_SEPARATOR) != 0) {
            const separator = "{\"id\":0,\"text\":\"\",\"separator\":true}";
            @memcpy(item_json[0..separator.len], separator);
            item_len = separator.len;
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
    while (true) {
        const epoch = user32.queue_event.epoch();
        if (renderer.context_menu_chosen.load(.acquire)) break;
        _ = user32.queue_event.wait(epoch, null, 10 * std.time.ns_per_ms);
    }
    const chosen = renderer.context_menu_result.load(.acquire);
    if (trace.enable_tracing) trace.print("USER32: TrackPopupMenu -> {d}\n", .{chosen});
    const TPM_NONOTIFY: u32 = 0x0080;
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

const MF_POPUP: u32 = 0x0010;
const MF_END: u32 = 0x0080;
const MF_BYPOSITION: u32 = 0x0400;
const MF_CHECKED: u32 = 0x0008;
const MF_GRAYED: u32 = 0x0001;
const MF_DISABLED: u32 = 0x0002;

/// The tracked item `item` names: an index with MF_BYPOSITION, else a command
/// id. Caller holds `menu_mutex`.
fn findPopupItemLocked(hMenu: usize, item: u32, flags: u32) ?*PopupItem {
    const pm = findPopupMenuLocked(hMenu) orelse return null;
    if ((flags & MF_BYPOSITION) != 0) return if (item < pm.count) &pm.items[item] else null;
    for (pm.items[0..pm.count]) |*it| {
        if (it.id == item) return it;
    }
    return null;
}

/// State key of the item `item` names. A position with no known command id gets
/// a key of its own: command ids have 16 bits, so bit 31 keeps the two apart.
/// Caller holds `menu_mutex`.
fn itemKeyLocked(hMenu: usize, item: u32, flags: u32) MenuItemKey {
    if ((flags & MF_BYPOSITION) == 0) return menuItemKey(hMenu, item);
    if (findPopupItemLocked(hMenu, item, flags)) |it| if (it.id >= 0) return menuItemKey(hMenu, @intCast(it.id));
    return menuItemKey(hMenu, item | 0x8000_0000);
}

/// Sets an item's `mask` bits to those in `flags` and returns the ones it had:
/// CheckMenuItem, EnableMenuItem. Returns -1 for a position the menu lacks. A
/// tracked popup menu shows its items' flags; the frontend holds the menu bar.
fn setMenuItemState(hMenu: usize, item: u32, flags: u32, mask: u32) u32 {
    const not_found: u32 = std.math.maxInt(u32);
    const previous, const shown_id: ?u32 = blk: {
        menu_mutex.lock();
        defer menu_mutex.unlock();
        const by_position = (flags & MF_BYPOSITION) != 0;
        if (findBarItemLocked(hMenu, item, flags)) |it| {
            const previous = it.flags & mask;
            it.flags = (it.flags & ~mask) | (flags & mask);
            break :blk .{ previous, if (it.submenu != 0) submenu_id_base + it.submenu else if (it.id != 0) it.id else null };
        }
        const tracked = findPopupMenuLocked(hMenu) != null;
        if (findPopupItemLocked(hMenu, item, flags)) |it| {
            it.flags = (it.flags & ~mask) | (flags & mask);
        } else if (by_position and (tracked or barMenuLocked(hMenu) != null)) break :blk .{ not_found, null };
        const shown_id: ?u32 = if (tracked or by_position) null else item;
        const slot = findOrAllocMenuSlotLocked(itemKeyLocked(hMenu, item, flags)) orelse break :blk .{ 0, shown_id };
        const previous = slot.flags & mask;
        slot.flags = (slot.flags & ~mask) | (flags & mask);
        break :blk .{ previous, shown_id };
    };
    if (shown_id) |id| {
        const renderer = @import("../../gui/renderer.zig");
        if (mask == MF_CHECKED) renderer.checkMenuItem(id, (flags & MF_CHECKED) != 0) else renderer.enableMenuItem(id, (flags & mask) == 0);
    }
    return previous;
}

pub fn CheckMenuItem(hMenu: usize, uIDCheckItem: u32, uCheck: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("USER32: CheckMenuItem(menu={X}, item={d}, check={x})\n", .{ hMenu, uIDCheckItem, uCheck });
    return setMenuItemState(hMenu, uIDCheckItem, uCheck, MF_CHECKED);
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
    return @bitCast(setMenuItemState(hMenu, uIDEnableItem, uEnable, MF_GRAYED | MF_DISABLED));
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
    // MF_BYCOMMAND is 0, so it cannot be told from the default by flags
    // alone. Win32 docs: the default is by position. Guests that mean by
    // command pass the command id in uPosition and the same id as
    // uIDNewItem (the only usable form, since a popup handle in that slot
    // for MF_POPUP is a different flag); when uPosition equals the id and
    // an item with that id already exists, key by id so a rerun replaces
    // it. Otherwise key by position (the documented default), which also
    // keeps one item per index on rerun.
    var text_buf: [256]u8 = undefined;
    const text = user32.guestText(lpNewItem, wide, &text_buf);
    const id: i32 = @intCast(uIDNewItem & 0xFFFF);
    const by_position = (uFlags & MF_BYPOSITION) != 0 or uPosition != uIDNewItem;
    if (!insertPopupItem(hMenu, uPosition, by_position, id, text, uFlags)) return 0;
    mirrorMenuSlotFlags(menuItemKey(hMenu, @as(u32, @intCast(uIDNewItem & 0xFFFF))), uFlags);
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
    const MFT_BITMAP: u32 = 0x0004;
    const MFT_OWNERDRAW: u32 = 0x0100;
    const state_flags: u32 = 0x0001 | 0x0002 | 0x0008; // MF_GRAYED | MF_DISABLED | MF_CHECKED
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "(menu={X}, item={d}, byPos={d})\n", .{ hMenu, item, fByPosition });
    if (lpmi == 0) return 1;
    const mi: MENUITEMINFO = @as(*align(1) const MENUITEMINFO, @ptrFromInt(trace.addr(lpmi))).*;
    const ftype = if ((mi.fMask & (MIIM_TYPE | MIIM_FTYPE)) != 0) mi.fType else 0;
    // MIIM_TYPE is the Win95 form: it sets the type and the string together.
    const has_text = (mi.fMask & MIIM_STRING) != 0 or
        ((mi.fMask & MIIM_TYPE) != 0 and (ftype & (MFT_BITMAP | MFT_OWNERDRAW)) == 0);
    var flags = ftype & MF_SEPARATOR;
    if ((mi.fMask & MIIM_STATE) != 0) flags |= mi.fState & state_flags;
    const id: i32 = if ((mi.fMask & MIIM_ID) != 0) @intCast(mi.wID & 0xFFFF) else -1;
    var text_buf: [256]u8 = undefined;
    const text = if (has_text and (flags & MF_SEPARATOR) == 0) user32.guestText(mi.dwTypeData, wide, &text_buf) else "";
    if (!insertPopupItem(hMenu, item, fByPosition != 0, id, text, flags)) return 0;
    if (id >= 0) mirrorMenuSlotFlags(menuItemKey(hMenu, @intCast(id)), flags);
    return 1;
}

/// Deletes a menu item (by position when MF_BYPOSITION set, else by
/// command id), freeing its item-state slot. RemoveMenu shares this stub:
/// it deletes the item but keeps the submenu. Previously a no-op, so a
/// guest rebuilding a menu in a loop (delete old item, append new) grew
/// the tracked popup list and the 64-entry item-state table until both
/// were full for the process lifetime.
pub fn stub_DeleteMenu(hMenu: usize, uPosition: u32, uFlags: u32) callconv(w32cc.WINAPI) i32 {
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
            if (findMenuSlotLocked(menuItemKey(hMenu, uPosition))) |s| s.used = false;
        }
        return 1;
    };
    const removed_id = pm.items[at].id;
    var i = at;
    while (i + 1 < pm.count) : (i += 1) pm.items[i] = pm.items[i + 1];
    pm.count -= 1;
    if (removed_id >= 0) {
        if (findMenuSlotLocked(menuItemKey(hMenu, @intCast(removed_id)))) |s| s.used = false;
    }
    return 1;
}

pub fn stub_GetMenuItemCount(hMenu: usize) callconv(w32cc.WINAPI) i32 {
    menu_mutex.lock();
    defer menu_mutex.unlock();
    if (barMenuLocked(hMenu)) |menu| return barItemCountLocked(menu);
    const pm = findPopupMenuLocked(hMenu) orelse return 0;
    return @intCast(pm.count);
}

/// Caller holds `menu_mutex`.
fn barItemCountLocked(menu: u8) i32 {
    var count: i32 = 0;
    for (bar_items[0..bar_count]) |*it| count += @intFromBool(it.menu == menu);
    return count;
}

/// Command id of the item at `nPos`; -1 when it opens a submenu or there is none.
pub fn GetMenuItemID(hMenu: usize, nPos: i32) callconv(w32cc.WINAPI) u32 {
    const none: u32 = std.math.maxInt(u32);
    menu_mutex.lock();
    defer menu_mutex.unlock();
    const pos: u32 = @bitCast(nPos);
    if (findBarItemLocked(hMenu, pos, MF_BYPOSITION)) |it| return if (it.submenu != 0) none else it.id;
    const it = findPopupItemLocked(hMenu, pos, MF_BYPOSITION) orelse return none;
    if ((it.flags & MF_POPUP) != 0) return none;
    return @intCast(@max(it.id, 0)); // A separator has the id 0.
}

pub fn GetMenuState(hMenu: usize, uId: u32, uFlags: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("USER32: GetMenuState(menu={X}, id={d})\n", .{ hMenu, uId });
    menu_mutex.lock();
    defer menu_mutex.unlock();
    if (findBarItemLocked(hMenu, uId, uFlags)) |it| {
        if (it.submenu == 0) return it.flags;
        const count: u32 = @intCast(barItemCountLocked(it.submenu));
        return (it.flags & 0xFF) | count << 8; // A submenu reports its item count.
    }
    return if (findMenuSlotLocked(itemKeyLocked(hMenu, uId, uFlags))) |s| s.flags else 0;
}

/// Checks one item of a group and clears the others. Implementation status:
/// Partially implemented (the mark is a check, not a bullet).
pub fn CheckMenuRadioItem(hMenu: usize, first: u32, last: u32, check: u32, flags: u32) callconv(w32cc.WINAPI) i32 {
    const by = flags & MF_BYPOSITION;
    var item = first;
    while (item <= @min(last, 0xFFFF)) : (item += 1) {
        // The state table has a slot per item it was told about, so a wide
        // group must not fill it with items that were never checked.
        if (item != check and (GetMenuState(hMenu, item, by) & MF_CHECKED) == 0) continue;
        _ = setMenuItemState(hMenu, item, by | if (item == check) MF_CHECKED else 0, MF_CHECKED);
    }
    return 1;
}

/// Retrieves information about a menu item.
/// Implementation status: Partially implemented (returns safe defaults for common fMask values)
pub fn GetMenuItemInfoA(hMenu: usize, uItem: u32, fByPosition: i32, lpmii: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMenu;
    if (trace.enable_tracing) trace.print("USER32: GetMenuItemInfoA(item={d}, byPos={d})\n", .{ uItem, fByPosition });
    if (lpmii == 0) return 0;

    const mi: *align(1) MENUITEMINFO = @ptrFromInt(trace.addr(lpmii));
    if ((mi.fMask & MIIM_TYPE) != 0) mi.fType = 0; // MFT_STRING
    if ((mi.fMask & MIIM_ID) != 0) mi.wID = uItem;
    if ((mi.fMask & MIIM_SUBMENU) != 0) mi.hSubMenu = 0;
    if ((mi.fMask & (MIIM_STRING | MIIM_TYPE)) != 0) {
        if (mi.dwTypeData != 0 and mi.cch != 0) @as(*u8, @ptrFromInt(trace.addr(mi.dwTypeData))).* = 0; // empty string
        mi.cch = 0;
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
    const pm = findPopupMenuLocked(0x7771).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 902, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 2), findPopupMenuLocked(0x7771).?.count);
    try std.testing.expectEqual(@as(i32, 1), stub_AppendMenuA(0x7771, mf_string, 902, @intFromPtr("Save As\x00".ptr)));
    const pm2 = findPopupMenuLocked(0x7771).?;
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
    const pm = findPopupMenuLocked(0x7772).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 1, mf_string | mf_byposition, 911, @intFromPtr("Save\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 2), findPopupMenuLocked(0x7772).?.count);
    // By position at an existing index with new text replaces that slot.
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 1, mf_string | mf_byposition, 911, @intFromPtr("Save As\x00".ptr)));
    const pm2 = findPopupMenuLocked(0x7772).?;
    try std.testing.expectEqual(@as(usize, 2), pm2.count);
    try std.testing.expectEqualStrings("Save As", pm2.items[1].text[0..pm2.items[1].len]);
    // By command: same id twice replaces, a new id appends.
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 911, mf_string | mf_bycommand, 911, @intFromPtr("Save Now\x00".ptr)));
    const pm3 = findPopupMenuLocked(0x7772).?;
    try std.testing.expectEqual(@as(usize, 2), pm3.count);
    try std.testing.expectEqualStrings("Save Now", pm3.items[1].text[0..pm3.items[1].len]);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuA(0x7772, 912, mf_string | mf_bycommand, 912, @intFromPtr("Exit\x00".ptr)));
    try std.testing.expectEqual(@as(usize, 3), findPopupMenuLocked(0x7772).?.count);
}

test "retry: InsertMenuItemA by position twice keeps one item" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    defer releasePopupMenu(0x7773);
    var mii: MENUITEMINFO = .{ .fMask = MIIM_STATE | MIIM_ID | MIIM_STRING, .wID = 920 };
    const label = "Print\x00";
    mii.dwTypeData = @intCast(@intFromPtr(label.ptr));
    const lp = @intFromPtr(&mii);
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 0, 1, lp));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 0, 1, lp));
    const pm = findPopupMenuLocked(0x7773).?;
    try std.testing.expectEqual(@as(usize, 1), pm.count);
    try std.testing.expectEqualStrings("Print", pm.items[0].text[0..pm.items[0].len]);
    // By command at the same id replaces text, still one item.
    const label2 = "Print Preview\x00";
    mii.dwTypeData = @intCast(@intFromPtr(label2.ptr));
    try std.testing.expectEqual(@as(i32, 1), stub_InsertMenuItemA(0x7773, 920, 0, lp));
    const pm2 = findPopupMenuLocked(0x7773).?;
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

test "InsertMenu separators move the later items down" {
    defer releasePopupMenu(0x7774);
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
    defer releasePopupMenu(0x7775);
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
    try std.testing.expectEqual(@as(u32, 0), raw[10]);
    try std.testing.expectEqual(@as(u8, 0), guest.text[0]);
}

test "EnableMenuItem and CheckMenuItem change the shown popup item" {
    defer releasePopupMenu(0x7777);
    for ([_]usize{ 951, 952, 953 }) |id| _ = stub_AppendMenuA(0x7777, 0, id, @intFromPtr("Item"));
    try std.testing.expectEqual(@as(i32, 0), EnableMenuItem(0x7777, 951, MF_GRAYED));
    try std.testing.expectEqual(@as(i32, 1), EnableMenuItem(0x7777, 0, MF_BYPOSITION)); // the same item
    try std.testing.expectEqual(@as(i32, 0), EnableMenuItem(0x7777, 1, MF_BYPOSITION | MF_GRAYED));
    try std.testing.expectEqual(MF_GRAYED, GetMenuState(0x7777, 952, 0));
    _ = CheckMenuItem(0x7777, 951, MF_CHECKED);
    try std.testing.expectEqual(@as(i32, 1), CheckMenuRadioItem(0x7777, 951, 953, 953, 0));
    const menu = snapshotPopupMenu(0x7777).?;
    try std.testing.expectEqual([3]u32{ 0, MF_GRAYED, MF_CHECKED }, [3]u32{ menu.items[0].flags, menu.items[1].flags, menu.items[2].flags });
    // Position 5 of the menu bar is not command 5.
    defer releasePopupMenu(0x7778);
    _ = CheckMenuItem(0x7778, 5, MF_BYPOSITION | MF_CHECKED);
    try std.testing.expectEqual(@as(u32, 0), GetMenuState(0x7778, 5, 0));
    try std.testing.expectEqual(MF_CHECKED, GetMenuState(0x7778, 5, MF_BYPOSITION));
}

test "items of the menu bar are found by position" {
    const saved = .{ bar_items, bar_count, bar_submenus, bar_loaded };
    defer bar_items, bar_count, bar_submenus, bar_loaded = saved;
    bar_count = 0;
    bar_submenus = 0;
    bar_loaded = true;
    const file = [_]MenuNode{
        .{ .id = 1, .flags = 0 },
        .{ .id = 0, .flags = 0 }, // a separator
        .{ .id = 0, .flags = MF_POPUP, .popup = &.{.{ .id = 7, .flags = MF_END }} },
        .{ .id = 2, .flags = MF_GRAYED | MF_END },
    };
    addBarItemsLocked(&.{
        .{ .id = 0, .flags = MF_POPUP, .popup = &file },
        .{ .id = 0, .flags = MF_POPUP, .popup = &.{.{ .id = 3, .flags = MF_END }} },
        .{ .id = 4, .flags = MF_END },
    }, 0);
    const testing = std.testing;
    const file_menu = GetSubMenu(bar_handle, 0);
    const recent_menu = GetSubMenu(file_menu, 2);
    try testing.expectEqual([3]i32{ 3, 4, 1 }, [3]i32{ stub_GetMenuItemCount(bar_handle), stub_GetMenuItemCount(file_menu), stub_GetMenuItemCount(recent_menu) });
    try testing.expectEqual(@as(u32, 7), GetMenuItemID(recent_menu, 0));
    try testing.expectEqual(@as(u32, 3), GetMenuItemID(GetSubMenu(bar_handle, 1), 0));
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), GetMenuItemID(bar_handle, 0));
    // The resource's own state, then the one set: by position or by command.
    try testing.expectEqual(@as(i32, 1), EnableMenuItem(file_menu, 3, MF_BYPOSITION));
    try testing.expectEqual(@as(u32, 0), GetMenuState(bar_handle, 2, 0));
    try testing.expectEqual(@as(u32, 0), CheckMenuItem(bar_handle, 7, MF_CHECKED));
    try testing.expectEqual(MF_CHECKED, GetMenuState(recent_menu, 0, MF_BYPOSITION));
    try testing.expectEqual(@as(i32, 0), EnableMenuItem(bar_handle, 0, MF_BYPOSITION | MF_GRAYED));
    try testing.expectEqual(@as(u32, 4 << 8 | MF_POPUP | MF_GRAYED), GetMenuState(bar_handle, 0, MF_BYPOSITION));
    try testing.expectEqual(@as(i32, -1), EnableMenuItem(bar_handle, 9, MF_BYPOSITION));
}

test "TrackPopupMenu returns the command or posts it" {
    const renderer = @import("../../gui/renderer.zig");
    const Frontend = struct {
        fn choose() void {
            // TrackPopupMenu resets the flag before it shows the menu.
            while (renderer.context_menu_chosen.load(.acquire)) std.atomic.spinLoopHint();
            @import("../../runtime.zig").pauseOrAdvance(20 * std.time.ns_per_ms);
            renderer.chooseContextMenu(941);
        }
    };
    const saved_hook = renderer.on_context_menu_chosen;
    defer renderer.on_context_menu_chosen = saved_hook;
    renderer.on_context_menu_chosen = struct {
        fn wake() void {
            user32.queue_event.wake();
        }
    }.wake;
    const saved_backend = renderer.active_backend;
    defer renderer.active_backend = saved_backend;
    renderer.active_backend = .browser_wasm; // Shows nothing and does not refuse.
    defer releasePopupMenu(0x7776);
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
