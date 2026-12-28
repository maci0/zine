//! Multiple-document windows: the MDICLIENT class, the windows with captions inside it and
//! the default procedures of these and of their frame. Partially implemented: the client
//! area does not scroll, and the Window menu lists nine windows at most.

const std = @import("std");
const testing = std.testing;
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const x86_memory = @import("../../x86/memory.zig");
const shared = @import("../shared.zig");
const user32 = @import("state.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const menu = @import("menu.zig");
const scroll = @import("scroll.zig");
const display = @import("display.zig");
const icon = @import("icon.zig");
const frame_control = @import("frame_control.zig");
const dc = @import("../gdi32/dc.zig");
const gdi_state = @import("../gdi32/state.zig");
const gdi_object = @import("../gdi32/object.zig");
const drawing = @import("../gdi32/drawing.zig");
const region = @import("../gdi32/region.zig");
const Font = @import("../gdi32/font.zig").Font;
const Surface = @import("../gdi32/surface.zig").Surface;
const RECT = user32.RECT;
const WindowInfo = user32.WindowInfo;

/// What a window is in this.
pub const State = struct {
    kind: enum { none, client, child } = .none,
    /// Of a client: the child whose caption is lit, or 0.
    active: usize = 0,
    /// The menu that lists its children, or 0, and the command id of the first.
    menu: usize = 0,
    first_id: u32 = 0,
    /// How many children it has had.
    made: u32 = 0,
    /// Of a child: its place while it is neither maximized nor an icon.
    normal: RECT = .{},
    /// An icon that was maximized before.
    was_zoomed: bool = false,
    /// What GetSystemMenu gave out for it.
    system_menu: usize = 0,
    /// The WM_SETICON pictures, 0 for that of the class.
    icon: usize = 0,
    small_icon: usize = 0,
};

pub const WS_EX_MDICHILD = 0x40;
const MDIS_ALLCHILDSTYLES = 0x1;
const WS_POPUP = 0x8000_0000;
const WS_MINIMIZE = 0x2000_0000;
const WS_MAXIMIZE = 0x0100_0000;
const WS_DISABLED = 0x0800_0000;
const WS_CLIPSIBLINGS = 0x0400_0000;
const WS_SYSMENU = 0x0008_0000;
const WS_MINIMIZEBOX = 0x0002_0000;
const WS_MAXIMIZEBOX = 0x0001_0000;

const WM_SETFOCUS = 0x0007;
const WM_CHILDACTIVATE = 0x0022;
const WM_GETICON = 0x007F;
const WM_SETICON = 0x0080;
const WM_NCACTIVATE = 0x0086;
const WM_NCMOUSEMOVE = 0x00A0;
const WM_NCLBUTTONDOWN = 0x00A1;
const WM_NCLBUTTONUP = 0x00A2;
const WM_NCLBUTTONDBLCLK = 0x00A3;
const WM_NCRBUTTONDOWN = 0x00A4;
const WM_NCRBUTTONUP = 0x00A5;
const WM_NCMBUTTONDOWN = 0x00A7;
const WM_NCMBUTTONDBLCLK = 0x00A9;
const WM_SYSCOMMAND = 0x0112;
const WM_MDICREATE = 0x0220;
const WM_MDIDESTROY = 0x0221;
const WM_MDIACTIVATE = 0x0222;
const WM_MDIRESTORE = 0x0223;
const WM_MDINEXT = 0x0224;
const WM_MDIMAXIMIZE = 0x0225;
const WM_MDITILE = 0x0226;
const WM_MDICASCADE = 0x0227;
const WM_MDIICONARRANGE = 0x0228;
const WM_MDIGETACTIVE = 0x0229;
const WM_MDISETMENU = 0x0230;
const WM_MDIREFRESHMENU = 0x0234;

const SC_SIZE = 0xF000;
const SC_MOVE = 0xF010;
const SC_MINIMIZE = 0xF020;
const SC_MAXIMIZE = 0xF030;
const SC_NEXTWINDOW = 0xF040;
const SC_PREVWINDOW = 0xF050;
const SC_CLOSE = 0xF060;
const SC_MOUSEMENU = 0xF090;
const SC_KEYMENU = 0xF100;
const SC_RESTORE = 0xF120;

pub const HTCLIENT = 1;
const HTCAPTION = 2;
const HTSYSMENU = 3;
const HTMINBUTTON = 8;
const HTMAXBUTTON = 9;
const HTLEFT = 10;
const HTRIGHT = 11;
const HTTOP = 12;
const HTTOPLEFT = 13;
const HTTOPRIGHT = 14;
const HTBOTTOM = 15;
const HTBOTTOMLEFT = 16;
const HTBOTTOMRIGHT = 17;
const HTBORDER = 18;
const HTCLOSE = 20;

/// The bar of a caption; a line of the face is under it.
const bar_height = user32.SM_CYCAPTION - 1;
const icon_width = 160;
const icon_height = 24;
/// SM_CXMIN and SM_CYMIN.
const least_width = 112;
const least_height = 27;
/// From one cascaded window to the next.
const step = user32.SM_CYCAPTION + user32.SM_CYFRAME - 1;

const Size = enum {
    normal,
    zoomed,
    iconic,

    fn of(style: i32) Size {
        const bits: u32 = @bitCast(style);
        return if (bits & WS_MINIMIZE != 0) .iconic else if (bits & WS_MAXIMIZE != 0) .zoomed else .normal;
    }
};

pub fn isIconic(hwnd: usize) bool {
    const info = user32.snapshotWindowInfo(hwnd) orelse return false;
    return info.mdi.kind == .child and Size.of(info.style) == .iconic;
}

pub fn isZoomed(hwnd: usize) bool {
    const info = user32.snapshotWindowInfo(hwnd) orelse return false;
    return info.mdi.kind == .child and Size.of(info.style) == .zoomed;
}

fn stateOf(hwnd: usize) State {
    return if (user32.snapshotWindowInfo(hwnd)) |info| info.mdi else .{};
}

pub fn isClient(hwnd: usize) bool {
    return stateOf(hwnd).kind == .client;
}

/// The window with a caption that `hwnd` is, or is inside of, and its client; zeros for
/// none.
fn childAround(hwnd: usize) struct { child: usize = 0, client: usize = 0 } {
    var at = hwnd;
    for (0..32) |_| {
        const info = user32.snapshotWindowInfo(at) orelse break;
        if (info.mdi.kind == .child) return .{ .child = at, .client = info.parent };
        at = info.parent;
    }
    return .{};
}

pub fn isInside(hwnd: usize) bool {
    return childAround(hwnd).child != 0;
}

/// The children of a client, in the order they were made.
const Children = struct {
    items: [user32.MAX_WINDOWS]WindowInfo = undefined,
    len: usize = 0,

    /// `shown` leaves out the hidden ones.
    fn of(client: usize, shown: bool) Children {
        var list: Children = .{};
        const all = user32.snapshotAllWindowInfo();
        for (all.entries[0..all.count]) |*info| {
            if (info.parent != client or info.mdi.kind != .child or (shown and @as(u32, @bitCast(info.style)) & user32.WS_VISIBLE == 0)) continue;
            var at = list.len;
            while (at > 0 and list.items[at - 1].hwnd > info.hwnd) : (at -= 1) list.items[at] = list.items[at - 1];
            list.items[at] = info.*;
            list.len += 1;
        }
        return list;
    }

    /// Those that show, from the one in front to the one at the back.
    fn stacked(client: usize) Children {
        var list: Children = .of(client, true);
        std.mem.sort(WindowInfo, list.items[0..list.len], {}, struct {
            fn before(_: void, a: WindowInfo, b: WindowInfo) bool {
                return window.isInFront(&a, &b);
            }
        }.before);
        return list;
    }

    fn slice(self: *const Children) []const WindowInfo {
        return self.items[0..self.len];
    }
};

fn send(hwnd: usize, id: u32, wParam: usize, lParam: usize) void {
    _ = message.SendMessageA(hwnd, id, wParam, @bitCast(lParam));
}

fn clientSize(client: usize) [2]i32 {
    const area = window.clientArea(client);
    return .{ area.right -| area.left, area.bottom -| area.top };
}

// --- Making windows ---

/// An MDICLIENT window is there. `param` is its CLIENTCREATESTRUCT.
pub fn clientCreated(hwnd: usize, param: usize) void {
    var state = stateOf(hwnd);
    if (param != 0) {
        const given: *align(1) const [2]u32 = @ptrFromInt(trace.addr(param));
        state.menu = given[0];
        state.first_id = given[1];
    }
    user32.updateWindowInfo(hwnd, .mdi, state);
    // The title of the frame without that of a maximized child.
    var title: [512]u8 = undefined;
    user32.hwnd_texts.set(hwnd, user32.copyMainWindowTitle(&title) orelse "");
}

/// Where a child goes that leaves its place to Windows, and its size.
fn standardPlace(client: usize, index: u32) [4]i32 {
    const width, const height = clientSize(client);
    const steps = @divTrunc(@max(height, 0), 3 * step);
    const at = @as(i32, @intCast(index % @as(u32, @intCast(steps + 1)))) * step;
    return .{ at, at, @max(width -| steps * step, 0), @max(height -| steps * step, 0) };
}

const MDICREATESTRUCT = extern struct { class: u32, title: u32, owner: u32, x: i32, y: i32, cx: i32, cy: i32, style: u32, param: u32 };

/// CreateWindowEx with WS_EX_MDICHILD in an MDICLIENT window.
pub fn create(exstyle: u32, class_name: []const u8, window_name: []const u8, asked: u32, place: [4]i32, client: usize, args: window.GuestCreateArgs) usize {
    var style = asked | w32.WS_CHILD | WS_CLIPSIBLINGS;
    if (window.styleOf(client) & MDIS_ALLCHILDSTYLES == 0) style = style & ~@as(u32, WS_POPUP) | user32.WS_VISIBLE | user32.WS_CAPTION | WS_SYSMENU | user32.WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
    const size: Size = .of(@bitCast(style));
    style &= ~@as(u32, WS_MINIMIZE | WS_MAXIMIZE);
    var at = place;
    var state = stateOf(client);
    const standard = standardPlace(client, state.made);
    if (at[0] == w32.CW_USEDEFAULT) at[0..2].* = standard[0..2].*;
    if (at[1] == w32.CW_USEDEFAULT) at[1] = standard[1];
    for (at[2..4], standard[2..4]) |*side, usual| if (side.* == w32.CW_USEDEFAULT or side.* == 0) {
        side.* = usual;
    };
    state.made +%= 1;
    user32.updateWindowInfo(client, .mdi, state);

    const told: *align(1) MDICREATESTRUCT = @ptrCast(shared.raw_alloc(@sizeOf(MDICREATESTRUCT)) orelse return 0);
    defer shared.raw_free(@ptrCast(told));
    told.* = .{ .class = @truncate(args.class), .title = @truncate(args.name), .owner = @truncate(args.instance), .x = at[0], .y = at[1], .cx = at[2], .cy = at[3], .style = style, .param = @truncate(args.param) };
    var own = args;
    own.mdi = true;
    own.param = x86_memory.hostToGuest(@intFromPtr(told));
    const hwnd = window.createMdiChild(exstyle, class_name, window_name, style, at, client, state.first_id +% (state.made -% 1), own);
    if (hwnd == 0) return 0;
    if (user32.snapshotWindowInfo(hwnd)) |info| window.sendChildSize(&info);
    if (style & user32.WS_VISIBLE != 0) {
        if (size != .iconic) activate(client, hwnd);
        if (size != .normal) resize(hwnd, size);
    }
    refreshMenu(client);
    return hwnd;
}

/// Partially implemented: `hInstance` and `dwThreadId` change nothing.
pub fn CreateMDIWindowA(class: usize, name: usize, style: u32, x: i32, y: i32, cx: i32, cy: i32, parent: usize, instance: usize, param: usize) callconv(w32cc.WINAPI) usize {
    return window.CreateWindowExA(WS_EX_MDICHILD, class, name, style, x, y, cx, cy, parent, 0, instance, param);
}

pub fn CreateMDIWindowW(class: usize, name: usize, style: u32, x: i32, y: i32, cx: i32, cy: i32, parent: usize, instance: usize, param: usize) callconv(w32cc.WINAPI) usize {
    return window.CreateWindowExW(WS_EX_MDICHILD, class, name, style, x, y, cx, cy, parent, 0, instance, param);
}

// --- Which one is active, and how large ---

/// Makes a child, or none for 0, the active one. A maximized one hands that on.
fn activate(client: usize, hwnd: usize) void {
    var state = stateOf(client);
    const old = state.active;
    if (state.kind != .client or old == hwnd) return;
    state.active = hwnd;
    user32.updateWindowInfo(client, .mdi, state);
    const zoomed = isZoomed(old);
    if (user32.findWindowInfo(old) != null) {
        send(old, WM_NCACTIVATE, 0, 0);
        send(old, WM_MDIACTIVATE, old, hwnd);
    }
    if (hwnd != 0) {
        window.raise(hwnd);
        if (zoomed and !isIconic(hwnd)) resize(hwnd, .zoomed);
        if (zoomed) resize(old, .normal);
        send(hwnd, WM_NCACTIVATE, 1, 0);
        // A window outside of the client keeps the focus.
        const focused = user32.getFocusedHwnd();
        const around = childAround(focused);
        if (around.child != hwnd and (focused == 0 or focused == client or around.client == client or focused == user32.getGlobalHwnd())) _ = window.stub_SetFocus(hwnd);
        send(hwnd, WM_MDIACTIVATE, old, hwnd);
    } else if (childAround(user32.getFocusedHwnd()).client == client) _ = window.stub_SetFocus(client);
    refreshMenu(client);
    showFrame(client);
    user32.repaint();
}

/// The focus went to `hwnd`: the child it is in becomes the active one.
pub fn focusMoved(hwnd: usize) void {
    const around = childAround(hwnd);
    if (around.child != 0) activate(around.client, around.child);
}

/// A button went down on a window: the child it is in comes to the front.
pub fn clicked(msg: *const user32.MSG) void {
    switch (msg.message) {
        w32.WM_LBUTTONDOWN, 0x0203, w32.WM_RBUTTONDOWN, 0x0206, w32.WM_MBUTTONDOWN, 0x0209, WM_NCLBUTTONDOWN, WM_NCLBUTTONDBLCLK, WM_NCRBUTTONDOWN, WM_NCMBUTTONDOWN => focusMoved(msg.hwnd),
        else => {},
    }
}

/// The one below `hwnd` that shows, else the one in front: 0 when there is no other.
fn otherThan(client: usize, hwnd: usize, open_only: bool) usize {
    const list: Children = .stacked(client);
    var first: usize = 0;
    var passed = false;
    for (list.slice()) |*info| {
        if (info.hwnd == hwnd) {
            passed = true;
            continue;
        }
        if (@as(u32, @bitCast(info.style)) & WS_DISABLED != 0 or (open_only and Size.of(info.style) == .iconic)) continue;
        if (passed) return info.hwnd;
        if (first == 0) first = info.hwnd;
    }
    return first;
}

/// A child is about to go.
pub fn leaving(info: *const WindowInfo) void {
    if (info.mdi.kind != .child or stateOf(info.parent).active != info.hwnd) return;
    activate(info.parent, otherThan(info.parent, info.hwnd, false));
}

/// A child is gone.
pub fn left(info: *const WindowInfo) void {
    if (info.mdi.kind != .child) return;
    refreshMenu(info.parent);
    showFrame(info.parent);
    layer(info.parent);
    user32.repaint();
}

/// The place of an icon: the first free one in rows from the bottom.
fn iconPlace(client: usize, hwnd: usize) RECT {
    const width, const height = clientSize(client);
    const columns = @max(1, @divTrunc(width, icon_width));
    const list: Children = .of(client, true);
    var slot: i32 = 0;
    while (slot < user32.MAX_WINDOWS) : (slot += 1) {
        const x = @mod(slot, columns) * icon_width;
        const y = height -| (@divTrunc(slot, columns) + 1) * icon_height;
        const place: RECT = .{ .left = x, .top = y, .right = x +| icon_width, .bottom = y +| icon_height };
        const taken = for (list.slice()) |*info| {
            if (info.hwnd != hwnd and Size.of(info.style) == .iconic and std.meta.eql(info.rect, place)) break true;
        } else false;
        if (!taken) return place;
    }
    return .{ .right = icon_width, .bottom = icon_height };
}

fn resize(hwnd: usize, size: Size) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const before: Size = .of(info.style);
    if (info.mdi.kind != .child or before == size) return;
    var state = info.mdi;
    if (before == .normal) state.normal = info.rect orelse .{};
    state.was_zoomed = size == .iconic and before == .zoomed;
    user32.updateWindowInfo(hwnd, .mdi, state);
    const width, const height = clientSize(info.parent);
    const rest = @as(u32, @bitCast(info.style)) & ~@as(u32, WS_MINIMIZE | WS_MAXIMIZE);
    switch (size) {
        .normal => window.reframe(hwnd, rest, state.normal),
        .zoomed => window.reframe(hwnd, rest | WS_MAXIMIZE, .{ .right = width, .bottom = height }),
        .iconic => window.reframe(hwnd, rest | WS_MINIMIZE, iconPlace(info.parent, hwnd)),
    }
    showFrame(info.parent);
}

/// WM_WINDOWPOSCHANGING for a child with a new state: MFC gives the client an edge or takes
/// it away then. The place is not up to the program.
pub fn placing(hwnd: usize, rect: RECT) void {
    if (stateOf(hwnd).kind != .child) return;
    const WM_WINDOWPOSCHANGING = 0x0046;
    const Position = extern struct { hwnd: u32, after: u32 = 0, x: i32, y: i32, cx: i32, cy: i32, flags: u32 = 0x24 }; // SWP_NOZORDER, SWP_FRAMECHANGED
    const told: *align(1) Position = @ptrCast(shared.raw_alloc(@sizeOf(Position)) orelse return);
    defer shared.raw_free(@ptrCast(told));
    told.* = .{ .hwnd = @truncate(hwnd), .x = rect.left, .y = rect.top, .cx = rect.right -| rect.left, .cy = rect.bottom -| rect.top };
    send(hwnd, WM_WINDOWPOSCHANGING, 0, x86_memory.hostToGuest(@intFromPtr(told)));
}

/// ShowWindow of a child: whether it showed before. Null for any other window.
pub fn show(hwnd: usize, command: i32) ?i32 {
    const info = user32.snapshotWindowInfo(hwnd) orelse return null;
    if (info.mdi.kind != .child) return null;
    const client = info.parent;
    const shown = @as(u32, @bitCast(info.style)) & user32.WS_VISIBLE != 0;
    if (command == 0) { // SW_HIDE
        if (stateOf(client).active == hwnd) activate(client, otherThan(client, hwnd, false));
        _ = window.setStyleBit(hwnd, user32.WS_VISIBLE, false);
    } else {
        switch (command) {
            1 => resize(hwnd, .normal), // SW_SHOWNORMAL
            9 => resize(hwnd, if (info.mdi.was_zoomed) .zoomed else .normal), // SW_RESTORE
            2, 6, 7 => resize(hwnd, .iconic), // SW_SHOWMINIMIZED, SW_MINIMIZE, SW_SHOWMINNOACTIVE
            else => {},
        }
        _ = window.setStyleBit(hwnd, user32.WS_VISIBLE, true);
        const next = if (command == 6 and stateOf(client).active == hwnd) otherThan(client, hwnd, true) else 0;
        switch (command) {
            6 => if (next != 0) activate(client, next), // The next one below that is open.
            4, 7, 8 => {}, // SW_SHOWNOACTIVATE, SW_SHOWMINNOACTIVE, SW_SHOWNA
            else => activate(client, hwnd),
        }
        if (command == 3) resize(hwnd, .zoomed); // SW_SHOWMAXIMIZED
    }
    refreshMenu(client);
    layer(client);
    user32.repaint();
    return @intFromBool(shown);
}

/// SetWindowPos or BringWindowToTop put a child in front.
pub fn raised(hwnd: usize) void {
    if (stateOf(hwnd).kind == .child) send(hwnd, WM_CHILDACTIVATE, 0, 0);
}

// --- The frame window ---

/// The client in the main window, or 0.
fn mainClient() usize {
    const frame = user32.getGlobalHwnd();
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*info| if (info.mdi.kind == .client and info.parent == frame) return info.hwnd;
    return 0;
}

/// The title of the main window: with a maximized child, `title` and that of the child.
/// Keeps `title` for later. The caller frees the result, null for `title` itself.
pub fn framedTitle(title: []const u8) ?[]u8 {
    const client = mainClient();
    if (client == 0) return null;
    user32.hwnd_texts.set(client, title);
    return composed(client, title);
}

fn composed(client: usize, title: []const u8) ?[]u8 {
    const active = stateOf(client).active;
    if (!isZoomed(active)) return null;
    const own = user32.hwnd_texts.dupe(runtime.gpa(), active);
    defer runtime.gpa().free(own);
    return if (own.len == 0) null else std.mem.concat(runtime.gpa(), u8, &.{ title, " - [", own, "]" }) catch null;
}

/// Brings the title of the main window and the buttons on its menu bar up to date.
fn showFrame(client: usize) void {
    if (client != mainClient()) return;
    const title = user32.hwnd_texts.dupe(runtime.gpa(), client);
    defer runtime.gpa().free(title);
    const both = composed(client, title);
    defer if (both) |text| runtime.gpa().free(text);
    user32.setMainWindowTitle(both orelse title);
    renderer.setTitle(both orelse title);
    const active = stateOf(client).active;
    if (!isZoomed(active)) return renderer.setMenuButtons(null, false, false);
    const image = smallIcon(active);
    const state = stateOf(active);
    renderer.setMenuButtons(if (image) |picture| picture.rgba else "", closes(&state), window.styleOf(active) & WS_MINIMIZEBOX != 0);
}

/// The title of a child changed.
pub fn retitled(hwnd: usize) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    if (info.mdi.kind != .child) return;
    refreshMenu(info.parent);
    showFrame(info.parent);
    window.drawFrame(&info);
}

/// The buttons on the menu bar: an SC_* command, or SC_MOUSEMENU for the icon. Runs on the
/// thread of the frontend.
pub fn menuButton(command: u32) void {
    const active = stateOf(mainClient()).active;
    if (active != 0) user32.postMessageTo(active, WM_SYSCOMMAND, command, 0);
}

/// Lists the children at the end of the Window menu, the active one with a check mark.
fn refreshMenu(client: usize) void {
    const state = stateOf(client);
    if (state.kind != .client) return;
    const list: Children = .of(client, true);
    for (list.slice(), 0..) |*info, i| user32.updateWindowInfo(info.hwnd, .ctrl_id, @bitCast(state.first_id +% @as(u32, @intCast(i))));
    if (state.menu == 0) return;
    var entries: [9]menu.WindowEntry = undefined;
    const count = @min(list.len, entries.len);
    for (entries[0..count], list.items[0..count], 1..) |*entry, *info, number| {
        entry.* = .{ .checked = info.hwnd == state.active };
        const title = user32.hwnd_texts.dupe(runtime.gpa(), info.hwnd);
        defer runtime.gpa().free(title);
        entry.len = (std.mem.print(&entry.text, "&{d} {s}", .{ number, title[0..@min(title.len, entry.text.len - 4)] }) catch continue).len;
    }
    menu.listWindows(state.menu, state.first_id, entries[0..count]);
}

/// `layer` for the client that a window is, is in, or is around.
pub fn layerAround(hwnd: usize) void {
    if (!renderer.placesControls()) return;
    if (isClient(hwnd)) return layer(hwnd);
    const around = childAround(hwnd);
    if (around.client != 0) return layer(around.client);
    const client = mainClient();
    if (client != 0 and window.IsChild(hwnd, client) != 0) layer(client);
}

/// Tells the frontend which controls are in which child, from the back to the front: it
/// shows them over all that is painted otherwise.
pub fn layer(client: usize) void {
    if (!renderer.placesControls()) return;
    const root = window.surfaceRoot(client);
    const list: Children = .stacked(client);
    const area = window.placeIn(root, client);
    const all = user32.snapshotAllWindowInfo();
    var data: std.ArrayList(i32) = .empty;
    defer data.deinit(runtime.gpa());
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const info = &list.items[i];
        const rect = info.rect orelse continue;
        const outer: RECT = .{ .left = area.left +| rect.left, .top = area.top +| rect.top, .right = area.left +| rect.right, .bottom = area.top +| rect.bottom };
        const edge = window.edgesOf(info);
        const above = edge + captionHeight(info);
        const inner: RECT = .{ .left = outer.left +| edge, .top = outer.top +| above, .right = outer.right -| edge, .bottom = outer.bottom -| edge };
        for ([2]RECT{ overlap(outer, area), overlap(inner, area) }) |part| data.appendSlice(runtime.gpa(), &.{ part.left, part.top, part.right -| part.left, part.bottom -| part.top }) catch return;
        const counted = data.items.len;
        data.append(runtime.gpa(), 0) catch return;
        for (all.entries[0..all.count]) |*inside| {
            if (inside.hwnd != info.hwnd and window.IsChild(info.hwnd, inside.hwnd) == 0) continue;
            if (message.hasControlClass(inside.hwnd)) data.append(runtime.gpa(), inside.id) catch return;
            for (scroll.frameBars(inside.hwnd)) |bar| if (bar) |id| data.append(runtime.gpa(), @bitCast(id)) catch return;
        }
        data.items[counted] = @intCast(data.items.len - counted - 1);
    }
    renderer.setLayers(data.items);
}

fn overlap(a: RECT, b: RECT) RECT {
    const x, const y = .{ @max(a.left, b.left), @max(a.top, b.top) };
    return .{ .left = x, .top = y, .right = @max(x, @min(a.right, b.right)), .bottom = @max(y, @min(a.bottom, b.bottom)) };
}

// --- Messages of the client ---

/// What the MDICLIENT class does with a message; null for one it has no use for.
pub fn handle(hwnd: usize, id: u32, wParam: usize, lParam: isize, wide: bool) ?isize {
    const state = stateOf(hwnd);
    if (state.kind != .client) return null;
    const param: usize = @as(u32, @truncate(@as(usize, @bitCast(lParam))));
    switch (id) {
        w32.WM_ERASEBKGND => return 1,
        w32.WM_PAINT => {
            const hdc = window.stub_BeginPaint(hwnd, 0);
            if (drawing.getFramebufferForDc(hdc)) |fb| {
                fb.fillRect(0, 0, std.math.lossyCast(i32, fb.w), std.math.lossyCast(i32, fb.h), display.GetSysColor(12)); // COLOR_APPWORKSPACE
                if (fb.is_screen) renderer.markScreenDirty();
            }
            _ = window.stub_EndPaint(hwnd, 0);
        },
        w32.WM_SIZE => fit(hwnd),
        WM_SETFOCUS => if (state.active != 0) {
            _ = window.stub_SetFocus(state.active);
        },
        WM_MDICREATE => {
            if (param == 0) return 0;
            const m: *align(1) const MDICREATESTRUCT = @ptrFromInt(trace.addr(param));
            const made = if (wide)
                window.CreateWindowExW(WS_EX_MDICHILD, m.class, m.title, m.style, m.x, m.y, m.cx, m.cy, hwnd, 0, m.owner, m.param)
            else
                window.CreateWindowExA(WS_EX_MDICHILD, m.class, m.title, m.style, m.x, m.y, m.cx, m.cy, hwnd, 0, m.owner, m.param);
            return @bitCast(made);
        },
        WM_MDIDESTROY => _ = window.stub_DestroyWindow(wParam),
        WM_MDIACTIVATE => if (stateOf(wParam).kind == .child) {
            window.raise(wParam);
            activate(hwnd, wParam);
        },
        WM_MDIRESTORE => _ = show(wParam, 9),
        WM_MDIMAXIMIZE => _ = show(wParam, 3),
        WM_MDINEXT => {
            const from = if (wParam != 0) wParam else state.active;
            if (lParam == 0) {
                const next = otherThan(hwnd, from, false);
                if (next == 0) return 0;
                activate(hwnd, next);
                window.lower(from);
            } else {
                const list: Children = .stacked(hwnd);
                if (list.len > 1) activate(hwnd, list.items[list.len - 1].hwnd);
            }
            layer(hwnd);
        },
        WM_MDITILE => {
            const MDITILE_HORIZONTAL = 1;
            tile(hwnd, wParam & MDITILE_HORIZONTAL != 0);
            return 1;
        },
        WM_MDICASCADE => {
            cascade(hwnd);
            return 1;
        },
        WM_MDIICONARRANGE => arrangeIcons(hwnd),
        WM_MDIGETACTIVE => {
            if (param != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(param))).* = @intFromBool(isZoomed(state.active));
            return @bitCast(state.active);
        },
        WM_MDISETMENU => {
            const frame = user32.getGlobalHwnd();
            const before = menu.GetMenu(frame);
            if (param != 0) {
                var changed = state;
                if (state.menu != param) menu.listWindows(state.menu, state.first_id, &.{});
                changed.menu = param;
                user32.updateWindowInfo(hwnd, .mdi, changed);
            }
            if (wParam != 0 and wParam != before) _ = menu.SetMenu(frame, wParam);
            refreshMenu(hwnd);
            return @bitCast(before);
        },
        WM_MDIREFRESHMENU => refreshMenu(hwnd),
        else => return null,
    }
    return 0;
}

/// The client has a new size.
fn fit(client: usize) void {
    const width, const height = clientSize(client);
    const list: Children = .of(client, false);
    for (list.slice()) |*info| if (Size.of(info.style) == .zoomed) window.reframe(info.hwnd, @bitCast(info.style), .{ .right = width, .bottom = height });
    arrangeIcons(client);
}

fn arrangeIcons(client: usize) void {
    const list: Children = .of(client, true);
    // All of them leave their places first.
    for (list.slice()) |*info| if (Size.of(info.style) == .iconic) user32.updateWindowInfo(info.hwnd, .rect, .{});
    for (list.slice()) |*info| {
        if (Size.of(info.style) != .iconic) continue;
        const at = iconPlace(client, info.hwnd);
        _ = window.stub_SetWindowPos(info.hwnd, 0, at.left, at.top, icon_width, icon_height, 0x14); // SWP_NOZORDER, SWP_NOACTIVATE
    }
}

/// Room above the icons, if there are any.
fn openHeight(client: usize, list: *const Children) i32 {
    const height = clientSize(client)[1];
    for (list.slice()) |*info| if (Size.of(info.style) == .iconic) return @max(height -| icon_height, 0);
    return height;
}

fn cascade(client: usize) void {
    const list: Children = .stacked(client);
    const active = stateOf(client).active;
    if (isZoomed(active)) resize(active, .normal);
    var i = list.len;
    var index: u32 = 0;
    while (i > 0) {
        i -= 1;
        const info = &list.items[i];
        if (Size.of(info.style) == .iconic) continue;
        const at = standardPlace(client, index);
        const fixed: u32 = if (@as(u32, @bitCast(info.style)) & user32.WS_THICKFRAME == 0) w32.SWP_NOSIZE else 0;
        _ = window.stub_SetWindowPos(info.hwnd, 0, at[0], at[1], at[2], at[3], 0x14 | fixed);
        index += 1;
    }
}

fn tile(client: usize, one_above_the_other: bool) void {
    const active = stateOf(client).active;
    if (isZoomed(active)) resize(active, .normal);
    const list: Children = .stacked(client);
    const width = clientSize(client)[0];
    const height = openHeight(client, &list);
    var open: i32 = 0;
    for (list.slice()) |*info| open += @intFromBool(Size.of(info.style) != .iconic);
    if (open == 0) return;
    const side: i32 = std.math.sqrt(@as(u32, @intCast(open)));
    const rows = if (one_above_the_other) @divTrunc(open, side) else side;
    const columns = @divTrunc(open, rows);
    // The last columns have one more each when they do not come out even.
    const short = columns - (open - rows * columns);
    var column: i32 = 0;
    var row: i32 = 0;
    for (list.slice()) |*info| {
        if (Size.of(info.style) == .iconic) continue;
        const in_column = if (column < short) rows else rows + 1;
        const w, const h = .{ @divTrunc(width, columns), @divTrunc(height, in_column) };
        _ = window.stub_SetWindowPos(info.hwnd, 0, column * w, row * h, w, h, 0x14);
        row += 1;
        if (row < in_column) continue;
        row = 0;
        column += 1;
    }
}

// --- Default procedures ---

fn defFrameProc(hwnd: usize, client: usize, id: u32, wParam: usize, lParam: isize, wide: bool) isize {
    const state = stateOf(client);
    if (state.kind == .client) switch (id) {
        w32.WM_COMMAND => {
            const command: u32 = @truncate(wParam & 0xFFFF);
            const list: Children = .of(client, true);
            if (command -% state.first_id < list.len) {
                const chosen = list.items[command -% state.first_id].hwnd;
                if (isIconic(chosen)) _ = show(chosen, 9);
                send(client, WM_MDIACTIVATE, chosen, 0);
                return 0;
            }
            if (command & 0xF00F == 0xF000 and state.active != 0) return message.SendMessageA(state.active, WM_SYSCOMMAND, command, lParam);
        },
        w32.WM_SIZE => {
            const size: u32 = @truncate(@as(usize, @bitCast(lParam)));
            if (wParam != 1) _ = window.stub_MoveWindow(client, 0, 0, @intCast(size & 0xFFFF), @intCast(size >> 16), 1); // SIZE_MINIMIZED
        },
        WM_SETFOCUS => {
            _ = window.stub_SetFocus(client);
            return 0;
        },
        else => {},
    };
    return if (wide) window.DefWindowProcW(hwnd, id, wParam, lParam) else window.stub_DefWindowProcA(hwnd, id, wParam, lParam);
}

pub fn DefFrameProcA(hWnd: usize, hWndMDIClient: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defFrameProc(hWnd, hWndMDIClient, uMsg, wParam, lParam, false);
}

pub fn DefFrameProcW(hWnd: usize, hWndMDIClient: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defFrameProc(hWnd, hWndMDIClient, uMsg, wParam, lParam, true);
}

fn defChildProc(hwnd: usize, id: u32, wParam: usize, lParam: isize, wide: bool) isize {
    const around = childAround(hwnd);
    if (around.child == hwnd) switch (id) {
        w32.WM_CLOSE => {
            send(around.client, WM_MDIDESTROY, hwnd, 0);
            return 0;
        },
        WM_CHILDACTIVATE, WM_SETFOCUS => {
            activate(around.client, hwnd);
            return 0;
        },
        else => {},
    };
    return if (wide) window.DefWindowProcW(hwnd, id, wParam, lParam) else window.stub_DefWindowProcA(hwnd, id, wParam, lParam);
}

pub fn DefMDIChildProcA(hWnd: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defChildProc(hWnd, uMsg, wParam, lParam, false);
}

pub fn DefMDIChildProcW(hWnd: usize, uMsg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defChildProc(hWnd, uMsg, wParam, lParam, true);
}

/// Ctrl+F4, Ctrl+F6 and Ctrl+Tab. Fully implemented
pub fn TranslateMDISysAccel(client: usize, lpMsg: ?*const user32.MSG) callconv(w32cc.WINAPI) i32 {
    const msg = lpMsg orelse return 0;
    const active = stateOf(client).active;
    const keys = message.heldModifiers();
    if (active == 0 or !keys.control or keys.alt or (msg.message != w32.WM_KEYDOWN and msg.message != w32.WM_SYSKEYDOWN)) return 0;
    const command: u32 = switch (msg.wParam) {
        0x73 => SC_CLOSE, // VK_F4
        0x75, 0x09 => if (keys.shift) SC_PREVWINDOW else SC_NEXTWINDOW, // VK_F6, VK_TAB
        else => return 0,
    };
    send(active, WM_SYSCOMMAND, command, @as(u16, @truncate(msg.wParam)));
    return 1;
}

/// What DefWindowProc does with the messages of a window with a caption here. Null for the
/// others.
pub fn defWindowProc(hwnd: usize, id: u32, wParam: usize, lParam: isize) ?isize {
    switch (id) {
        WM_GETICON, WM_SETICON, WM_NCACTIVATE, WM_NCMOUSEMOVE...WM_NCMBUTTONDBLCLK, w32.WM_SYSCHAR, WM_SYSCOMMAND => {},
        else => return null,
    }
    const info = user32.snapshotWindowInfo(hwnd) orelse return null;
    if (info.mdi.kind != .child) return null;
    const param: u32 = @truncate(@as(usize, @bitCast(lParam)));
    const x, const y = .{ @as(i16, @bitCast(@as(u16, @truncate(param)))), @as(i16, @bitCast(@as(u16, @truncate(param >> 16)))) };
    switch (id) {
        WM_GETICON => return @bitCast(if (wParam == 1) info.mdi.icon else info.mdi.small_icon), // ICON_BIG
        WM_SETICON => {
            var state = info.mdi;
            const slot = if (wParam == 1) &state.icon else &state.small_icon;
            const before = slot.*;
            slot.* = param;
            user32.updateWindowInfo(hwnd, .mdi, state);
            window.drawFrame(&info);
            return @bitCast(before);
        },
        WM_NCACTIVATE => {
            window.drawFrame(&info);
            return 1;
        },
        WM_NCLBUTTONDOWN => switch (wParam) {
            HTCAPTION => send(hwnd, WM_SYSCOMMAND, SC_MOVE | HTCAPTION, param),
            HTLEFT...HTBOTTOMRIGHT => send(hwnd, WM_SYSCOMMAND, SC_SIZE | (wParam - HTLEFT + 1), param),
            HTMINBUTTON, HTMAXBUTTON, HTCLOSE => if (pressButton(hwnd, @intCast(wParam))) {
                const command: u32 = switch (wParam) {
                    HTCLOSE => SC_CLOSE,
                    HTMINBUTTON => if (isIconic(hwnd)) SC_RESTORE else SC_MINIMIZE,
                    else => SC_MAXIMIZE,
                };
                send(hwnd, WM_SYSCOMMAND, command, param);
            },
            HTSYSMENU => {
                const area = window.clientArea(hwnd);
                openSystemMenu(hwnd, area.left, area.top);
            },
            else => {},
        },
        WM_NCLBUTTONDBLCLK => switch (wParam) {
            HTCAPTION => if (Size.of(info.style) != .normal)
                send(hwnd, WM_SYSCOMMAND, SC_RESTORE, param)
            else if (@as(u32, @bitCast(info.style)) & WS_MAXIMIZEBOX != 0)
                send(hwnd, WM_SYSCOMMAND, SC_MAXIMIZE, param),
            HTSYSMENU => send(hwnd, WM_SYSCOMMAND, SC_CLOSE, param),
            else => return defWindowProc(hwnd, WM_NCLBUTTONDOWN, wParam, lParam),
        },
        WM_NCRBUTTONUP => if (wParam == HTCAPTION or wParam == HTSYSMENU) openSystemMenu(hwnd, x, y),
        w32.WM_SYSCHAR => {
            if (wParam != '-') return null;
            send(hwnd, WM_SYSCOMMAND, SC_KEYMENU, '-');
        },
        WM_SYSCOMMAND => switch (wParam & 0xFFF0) {
            SC_MOVE => track(hwnd, 0, wParam & 0xF != 0),
            SC_SIZE => track(hwnd, @intCast(if (wParam & 0xF == 0) HTBOTTOMRIGHT else HTLEFT - 1 + (wParam & 0xF)), wParam & 0xF != 0),
            SC_MINIMIZE => _ = show(hwnd, 6),
            SC_MAXIMIZE => _ = show(hwnd, 3),
            SC_RESTORE => _ = show(hwnd, 9),
            SC_NEXTWINDOW => send(info.parent, WM_MDINEXT, hwnd, 0),
            SC_PREVWINDOW => send(info.parent, WM_MDINEXT, hwnd, 1),
            SC_KEYMENU, SC_MOUSEMENU => {
                const area = if (Size.of(info.style) == .zoomed) window.clientArea(info.parent) else window.clientArea(hwnd);
                openSystemMenu(hwnd, area.left, area.top);
            },
            else => return null, // SC_CLOSE as for any window
        },
        else => {},
    }
    return 0;
}

// --- The menu of a caption ---

pub fn systemMenu(hwnd: usize) usize {
    var state = stateOf(hwnd);
    if (state.kind != .child) return 0;
    if (state.system_menu != 0 and menu.IsMenu(state.system_menu) != 0) return state.system_menu;
    const made = menu.CreateMenu();
    if (made == 0) return 0;
    for ([_]struct { u32, []const u8 }{
        .{ SC_RESTORE, "&Restore" },
        .{ SC_MOVE, "&Move" },
        .{ SC_SIZE, "&Size" },
        .{ SC_MINIMIZE, "Mi&nimize" },
        .{ SC_MAXIMIZE, "Ma&ximize" },
        .{ 0, "" },
        .{ SC_CLOSE, "&Close\tCtrl+F4" },
        .{ 0, "" },
        .{ SC_NEXTWINDOW, "Nex&t\tCtrl+F6" },
    }) |entry| menu.addItem(made, entry[0], entry[1]);
    _ = menu.SetMenuDefaultItem(made, SC_CLOSE, 0);
    state.system_menu = made;
    user32.updateWindowInfo(hwnd, .mdi, state);
    return made;
}

/// Whether Close in the menu of a window can be chosen: its button follows that.
fn closes(state: *const State) bool {
    const MF_GRAYED = 1;
    const MF_DISABLED = 2;
    return state.system_menu == 0 or menu.GetMenuState(state.system_menu, SC_CLOSE, 0) & (MF_GRAYED | MF_DISABLED) == 0;
}

/// The program changed the item SC_CLOSE of a menu.
pub fn closeChanged(changed: usize) void {
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*info| {
        if (info.mdi.kind != .child or info.mdi.system_menu != changed) continue;
        window.drawFrame(info);
        showFrame(info.parent);
        renderer.flushScreenIfDirty();
    }
}

/// Shows the menu of a window at a point of the screen and sends what is chosen.
fn openSystemMenu(hwnd: usize, x: i32, y: i32) void {
    const opened = systemMenu(hwnd);
    if (opened == 0) return;
    const style = window.styleOf(hwnd);
    const size: Size = .of(@bitCast(style));
    for ([_]struct { u32, bool }{
        .{ SC_RESTORE, size != .normal },
        .{ SC_MOVE, size != .zoomed },
        .{ SC_SIZE, size == .normal and style & user32.WS_THICKFRAME != 0 },
        .{ SC_MINIMIZE, size != .iconic and style & WS_MINIMIZEBOX != 0 },
        .{ SC_MAXIMIZE, size != .zoomed and style & WS_MAXIMIZEBOX != 0 },
    }) |entry| _ = menu.EnableMenuItem(opened, entry[0], @intFromBool(!entry[1])); // MF_GRAYED
    const TPM_RETURNCMD = 0x0100;
    const chosen = menu.TrackPopupMenu(opened, TPM_RETURNCMD, x, y, 0, hwnd, 0);
    if (chosen != 0) user32.postMessageTo(hwnd, WM_SYSCOMMAND, @intCast(chosen), 0);
}

// --- The caption ---

fn hasCaption(info: *const WindowInfo) bool {
    return info.mdi.kind == .child and Size.of(info.style) != .zoomed and @as(u32, @bitCast(info.style)) & user32.WS_CAPTION == user32.WS_CAPTION;
}

pub fn captionHeight(info: *const WindowInfo) i32 {
    return if (hasCaption(info)) user32.SM_CYCAPTION else 0;
}

/// The sizing border of a window, 0 when `edgesOf` has the usual ones. A maximized one has
/// none.
pub fn borderOf(info: *const WindowInfo) ?i32 {
    if (info.mdi.kind != .child) return null;
    return switch (Size.of(info.style)) {
        .normal => null,
        .zoomed => 0,
        .iconic => 3,
    };
}

const Button = struct { hit: u32, which: frame_control.Caption, rect: RECT, off: bool = false };

/// The buttons in a caption whose right end is `right`, from the right.
fn buttonsOf(info: *const WindowInfo, right: i32, top: i32) [3]?Button {
    var list: [3]?Button = @splat(null);
    const style: u32 = @bitCast(info.style);
    if (style & WS_SYSMENU == 0) return list;
    const width, const height = .{ 16, 14 };
    var at: RECT = .{ .left = right - 2 - width, .top = top + 2, .right = right - 2, .bottom = top + 2 + height };
    list[0] = .{ .hit = HTCLOSE, .which = .close, .rect = at, .off = !closes(&info.mdi) };
    if (style & (WS_MINIMIZEBOX | WS_MAXIMIZEBOX) == 0) return list;
    at.left -= width + 2;
    at.right -= width + 2;
    list[1] = .{ .hit = HTMAXBUTTON, .which = .maximize, .rect = at, .off = style & WS_MAXIMIZEBOX == 0 };
    at.left -= width;
    at.right -= width;
    list[2] = .{ .hit = HTMINBUTTON, .which = if (style & WS_MINIMIZE != 0) .restore else .minimize, .rect = at, .off = style & WS_MINIMIZEBOX == 0 };
    return list;
}

/// Which part of the frame a point is on: an HT* number. It counts from the corner of the
/// window.
pub fn hitTest(info: *const WindowInfo, x: i32, y: i32) u32 {
    const rect = info.rect orelse return HTBORDER;
    const width, const height = .{ rect.right -| rect.left, rect.bottom -| rect.top };
    const style: u32 = @bitCast(info.style);
    const edge = borderOf(info) orelse window.edgesOf(&frameOnly(info));
    if (x < edge or y < edge or x >= width -| edge or y >= height -| edge) {
        if (style & user32.WS_THICKFRAME == 0 or Size.of(info.style) != .normal) return HTBORDER;
        // The corners reach as far as the buttons.
        const reach = edge + 16;
        const across: usize = if (x < reach) 0 else if (x >= width -| reach) 2 else 1;
        const down: usize = if (y < reach) 0 else if (y >= height -| reach) 2 else 1;
        return ([3][3]u32{ .{ HTTOPLEFT, HTTOP, HTTOPRIGHT }, .{ HTLEFT, HTBORDER, HTRIGHT }, .{ HTBOTTOMLEFT, HTBOTTOM, HTBOTTOMRIGHT } })[down][across];
    }
    if (!hasCaption(info) or y >= edge + bar_height) return HTBORDER;
    for (buttonsOf(info, width -| edge, edge)) |entry| if (entry) |button| {
        if (x >= button.rect.left and x < button.rect.right and y >= button.rect.top and y < button.rect.bottom) return button.hit;
    };
    return if (style & WS_SYSMENU != 0 and x < edge + 18) HTSYSMENU else HTCAPTION;
}

/// The same window without the edge of its client area.
fn frameOnly(info: *const WindowInfo) WindowInfo {
    var bare = info.*;
    bare.exstyle = 0;
    return bare;
}

/// The caption button that is held down with the pointer on it.
var held: struct { hwnd: usize = 0, hit: u32 = 0 } = .{};

fn mix(from: u32, to: u32, part: i32, whole: i32) u32 {
    var mixed: u32 = 0;
    for ([3]u5{ 0, 8, 16 }) |shift| {
        const a: i32 = @intCast(from >> shift & 0xFF);
        const b: i32 = @intCast(to >> shift & 0xFF);
        mixed |= @as(u32, @intCast(a + @divTrunc((b - a) * part, @max(whole, 1)))) << shift;
    }
    return mixed;
}

/// Draws the caption at the top of `rc`, a part of the surface of `hdc`.
pub fn drawCaption(info: *const WindowInfo, hdc: usize, fb: *const Surface, rc: RECT) void {
    if (!hasCaption(info)) return;
    const style: u32 = @bitCast(info.style);
    const lit = stateOf(info.parent).active == info.hwnd;
    const from, const to = .{ display.GetSysColor(if (lit) 2 else 3), display.GetSysColor(if (lit) 27 else 28) }; // COLOR_ACTIVECAPTION, COLOR_GRADIENTACTIVECAPTION
    const width = rc.right -| rc.left;
    var x: i32 = 0;
    while (x < width) : (x += 1) fb.fillRect(rc.left +| x, rc.top, 1, bar_height, mix(from, to, x, width - 1));
    fb.fillRect(rc.left, rc.top +| bar_height, width, 1, display.GetSysColor(15)); // COLOR_3DFACE

    var room: RECT = .{ .left = rc.left +| 2, .top = rc.top, .right = rc.right -| 2, .bottom = rc.top +| bar_height };
    const origin = gdi_state.getDcOrigin(hdc);
    if (style & WS_SYSMENU != 0) {
        if (smallIcon(info.hwnd)) |image| _ = icon.drawImage(hdc, room.left -| origin.x, room.top +| 1 -| origin.y, image, 16, 16);
        room.left +|= 18;
    }
    for (buttonsOf(info, rc.right, rc.top)) |entry| if (entry) |button| {
        const down = held.hwnd == info.hwnd and held.hit == button.hit;
        frame_control.caption(fb, button.rect, button.which, (if (down) @as(u32, frame_control.DFCS_PUSHED) else 0) | (if (button.off) @as(u32, frame_control.DFCS_INACTIVE) else 0));
        room.right = button.rect.left -| 2;
    };
    room.left -|= origin.x;
    room.right -|= origin.x;
    drawTitle(hdc, info.hwnd, room, rc.top -| origin.y, display.GetSysColor(if (lit) 9 else 19)); // COLOR_CAPTIONTEXT, COLOR_INACTIVECAPTIONTEXT
}

const caption_font = 0x0B0B_0125;

fn drawTitle(hdc: usize, hwnd: usize, room: RECT, top: i32, color: u32) void {
    const face = "MS Shell Dlg";
    if (gdi_state.copyObject(caption_font) == null) _ = gdi_state.registerObject(.{ .handle = caption_font, .obj_type = .Font, .data = .{ .font = .{ .height = -11, .weight = 700, .face_name = face.* ++ @as([32 - face.len]u8, @splat(0)), .face_len = face.len } } });
    const title = user32.hwnd_texts.dupe(runtime.gpa(), hwnd);
    defer runtime.gpa().free(title);
    var buf: [256]u8 = undefined;
    var text = ansi.fromUtf8(title, buf[0 .. buf.len - 3]);
    const saved = dc.SaveDC(hdc);
    defer _ = dc.RestoreDC(hdc, saved);
    _ = gdi_object.SelectObject(hdc, caption_font);
    _ = dc.SetTextColor(hdc, color);
    _ = dc.SetTextAlign(hdc, 0);
    _ = dc.SetBkMode(hdc, 1); // TRANSPARENT
    const font: Font = .of(hdc);
    if (font.measure(u8, text) > room.right -| room.left) {
        const dots = "...";
        const dots_width = font.measure(u8, dots);
        var len = text.len;
        while (len > 0 and font.measure(u8, text[0..len]) +| dots_width > room.right -| room.left) len -= 1;
        buf[len..][0..dots.len].* = dots.*;
        text = buf[0 .. len + dots.len];
    }
    drawing.drawText(hdc, room.left, top +| @divTrunc(bar_height - font.lineHeight(), 2), text, .{ .clip = room });
}

fn smallIcon(hwnd: usize) ?@import("../../loader/icon_parser.zig").Image {
    const state = stateOf(hwnd);
    const class = window.classOf(hwnd);
    const large: usize = if (state.icon != 0) state.icon else if (class) |entry| entry.class.hIcon else 0;
    const given: usize = if (state.small_icon != 0) state.small_icon else if (class) |entry| entry.class.hIconSm else 0;
    const handle_ = if (given != 0) given else icon.smaller(large);
    return icon.imageOf(handle_) orelse icon.imageOf(large) orelse icon.imageOf(@import("../shell32/icons.zig").handleOf(.program, true));
}

// --- The mouse on the frame ---

fn pointer() w32.POINT {
    renderer.input_mutex.lock();
    defer renderer.input_mutex.unlock();
    return .{ .x = renderer.last_mouse_x, .y = renderer.last_mouse_y };
}

/// The next message for a loop that has the mouse and the keys. Null once the program ends.
fn nextInput() ?user32.MSG {
    var msg: user32.MSG = undefined;
    while (true) {
        const epoch = user32.queue_event.current();
        if (message.PeekMessageA(&msg, 0, 0, 0, w32.PM_REMOVE) == 0) {
            _ = user32.queue_event.idle(epoch, null, std.time.ns_per_ms);
            continue;
        }
        switch (msg.message) {
            w32.WM_QUIT => {
                message.PostQuitMessage(@bitCast(msg.wParam));
                return null;
            },
            WM_NCMOUSEMOVE...WM_NCMBUTTONDBLCLK, 0x0100...0x0109, 0x0200...0x020A => return msg,
            else => _ = message.DispatchMessageA(&msg),
        }
    }
}

/// Follows a press on a button of the caption. Whether it ends on the button.
fn pressButton(hwnd: usize, hit: u32) bool {
    const first = user32.snapshotWindowInfo(hwnd) orelse return false;
    for (buttonsOf(&first, 0, 0)) |entry| if (entry) |button| if (button.hit == hit and button.off) return false;
    defer held = .{};
    while (true) {
        const info = user32.snapshotWindowInfo(hwnd) orelse return false;
        const at = pointer();
        const front = window.clientArea(window.frontWindow());
        const outer = window.outerArea(&info);
        const over = hitTest(&info, front.left +| at.x -| outer.left, front.top +| at.y -| outer.top) == hit;
        if (over != (held.hit == hit)) {
            held = if (over) .{ .hwnd = hwnd, .hit = hit } else .{};
            window.drawFrame(&info);
            renderer.flushScreenIfDirty();
        }
        const msg = nextInput() orelse return false;
        if (msg.message != w32.WM_LBUTTONUP and msg.message != WM_NCLBUTTONUP) continue;
        held = .{};
        window.drawFrame(&info);
        return over;
    }
}

/// `rect` after a side or a corner moved, or all of it for 0.
fn dragged(rect: RECT, hit: u32, dx: i32, dy: i32) RECT {
    if (hit == 0) return .{ .left = rect.left +| dx, .top = rect.top +| dy, .right = rect.right +| dx, .bottom = rect.bottom +| dy };
    var to = rect;
    switch (hit) {
        HTLEFT, HTTOPLEFT, HTBOTTOMLEFT => to.left = @min(rect.left +| dx, rect.right -| least_width),
        HTRIGHT, HTTOPRIGHT, HTBOTTOMRIGHT => to.right = @max(rect.right +| dx, rect.left +| least_width),
        else => {},
    }
    switch (hit) {
        HTTOP, HTTOPLEFT, HTTOPRIGHT => to.top = @min(rect.top +| dy, rect.bottom -| least_height),
        HTBOTTOM, HTBOTTOMLEFT, HTBOTTOMRIGHT => to.bottom = @max(rect.bottom +| dy, rect.top +| least_height),
        else => {},
    }
    return to;
}

/// Moves a window with the mouse or the arrow keys, or sizes it by the part `hit` of its
/// frame. Escape takes it back.
fn track(hwnd: usize, hit: u32, by_mouse: bool) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const size: Size = .of(info.style);
    if (size == .zoomed or (size == .iconic and hit != 0)) return;
    const before = info.rect orelse return;
    // The pointer stays inside the client area of the parent.
    const area = window.clientArea(info.parent);
    const front = window.clientArea(window.frontWindow());
    const start = pointer();
    var keys: w32.POINT = .{};
    var shown = before;
    while (user32.findWindowInfo(hwnd) != null) {
        const msg = nextInput() orelse return;
        switch (msg.message) {
            w32.WM_LBUTTONUP, WM_NCLBUTTONUP => if (by_mouse) return,
            w32.WM_LBUTTONDOWN, WM_NCLBUTTONDOWN => return,
            w32.WM_KEYDOWN, w32.WM_SYSKEYDOWN => switch (msg.wParam) {
                0x0D => return,
                0x1B => {
                    _ = window.stub_SetWindowPos(hwnd, 0, before.left, before.top, before.right -| before.left, before.bottom -| before.top, 0x14);
                    return;
                },
                0x25, 0x27 => keys.x +|= if (msg.wParam == 0x25) -8 else 8,
                0x26, 0x28 => keys.y +|= if (msg.wParam == 0x26) -8 else 8,
                else => continue,
            },
            w32.WM_MOUSEMOVE, WM_NCMOUSEMOVE => if (!by_mouse) continue,
            else => continue,
        }
        const at = pointer();
        const x = std.math.clamp(front.left +| at.x, area.left, @max(area.left, area.right -| 1)) -| front.left;
        const y = std.math.clamp(front.top +| at.y, area.top, @max(area.top, area.bottom -| 1)) -| front.top;
        const by: [2]i32 = if (by_mouse) .{ x -| start.x, y -| start.y } else .{ 0, 0 };
        const to = dragged(before, hit, by[0] +| keys.x, by[1] +| keys.y);
        if (std.meta.eql(to, shown)) continue;
        shown = to;
        _ = window.stub_SetWindowPos(hwnd, 0, to.left, to.top, to.right -| to.left, to.bottom -| to.top, 0x14);
    }
}

/// A client of 400 by 300 with `count` children of 200 by 150.
const Workspace = struct {
    saved: @TypeOf(.{ user32.window_info_table, user32.window_info_count, user32.getFocusedHwnd() }),
    client: usize,
    made: [3]usize = @splat(0),

    const class_name = "ZineMdiTest";

    fn open(count: usize) !Workspace {
        var self: Workspace = .{ .saved = .{ user32.window_info_table, user32.window_info_count, user32.getFocusedHwnd() }, .client = 0 };
        user32.window_info_count = 0;
        const Class = struct {
            var name: [class_name.len:0]u8 = class_name.*;
            var wc: w32.WNDCLASSA = undefined;
            var client: [2]u32 = .{ 0, 0xFF00 };
        };
        Class.wc = .{ .lpszClassName = @intCast(@intFromPtr(&Class.name)), .lpfnWndProc = 0 };
        if (@import("class.zig").RegisterClassA(@intFromPtr(&Class.wc)) == 0) return error.NoClass;
        user32.updateWindowInfo(0x5C50, .style, @bitCast(user32.WS_VISIBLE));
        self.client = window.CreateWindowExA(0, @intFromPtr("MDICLIENT"), 0, w32.WS_CHILD | user32.WS_VISIBLE, 0, 0, 400, 300, 0x5C50, 1, 0, @intFromPtr(&Class.client));
        for (self.made[0..count]) |*hwnd| {
            hwnd.* = CreateMDIWindowA(@intFromPtr(&Class.name), @intFromPtr(&Class.name), 0, 10, 20, 200, 150, self.client, 0, 0);
            if (hwnd.* == 0) return error.NoWindow;
        }
        return self;
    }

    fn close(self: *const Workspace) void {
        for (self.made) |hwnd| if (hwnd != 0) {
            _ = window.stub_DestroyWindow(hwnd);
        };
        _ = window.stub_DestroyWindow(self.client);
        _ = window.classes.remove(class_name);
        user32.window_info_table, user32.window_info_count, _ = self.saved;
        user32.setFocusedHwnd(self.saved[2]);
    }

    fn rectOf(hwnd: usize) RECT {
        return user32.snapshotWindowInfo(hwnd).?.rect.?;
    }
};

test "the newest MDI child is active, and the next one takes over from it" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const space: Workspace = try .open(3);
    defer space.close();
    const a, const b, const c = space.made;
    try testing.expectEqual(c, stateOf(space.client).active);
    try testing.expectEqual(0xFF02, user32.snapshotWindowInfo(c).?.ctrl_id);
    _ = handle(space.client, WM_MDINEXT, c, 0, false);
    try testing.expectEqual(b, stateOf(space.client).active);
    _ = handle(space.client, WM_MDIACTIVATE, a, 0, false);
    try testing.expectEqual(@as(isize, @bitCast(a)), handle(space.client, WM_MDIGETACTIVE, 0, 0, false));
    _ = window.stub_DestroyWindow(a);
    try testing.expectEqual(b, stateOf(space.client).active);
}

test "a maximized MDI child fills the client and hands that on" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const space: Workspace = try .open(2);
    defer space.close();
    const a, const b, _ = space.made;
    const usual: RECT = .{ .left = 10, .top = 20, .right = 210, .bottom = 170 };
    const whole: RECT = .{ .right = 400, .bottom = 300 };
    _ = window.stub_ShowWindow(b, 3); // SW_SHOWMAXIMIZED
    try testing.expectEqual(whole, Workspace.rectOf(b));
    try testing.expectEqual(1, window.IsZoomed(b));
    _ = handle(space.client, WM_MDIACTIVATE, a, 0, false);
    try testing.expectEqual([2]RECT{ whole, usual }, [2]RECT{ Workspace.rectOf(a), Workspace.rectOf(b) });
    _ = handle(space.client, WM_MDIRESTORE, a, 0, false);
    try testing.expectEqual(usual, Workspace.rectOf(a));

    _ = window.stub_ShowWindow(a, 6); // SW_MINIMIZE
    try testing.expectEqual(RECT{ .top = 276, .right = 160, .bottom = 300 }, Workspace.rectOf(a));
    try testing.expectEqual(b, stateOf(space.client).active);
    _ = window.stub_ShowWindow(a, 9); // SW_RESTORE
    try testing.expectEqual(usual, Workspace.rectOf(a));
}

test "MDI children are laid out in columns, in rows, or one behind the other" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const space: Workspace = try .open(2);
    defer space.close();
    const a, const b, _ = space.made;
    try testing.expectEqual(1, handle(space.client, WM_MDITILE, 0, 0, false));
    try testing.expectEqual(RECT{ .right = 200, .bottom = 300 }, Workspace.rectOf(b));
    try testing.expectEqual(RECT{ .left = 200, .right = 400, .bottom = 300 }, Workspace.rectOf(a));
    try testing.expectEqual(1, handle(space.client, WM_MDITILE, 1, 0, false)); // MDITILE_HORIZONTAL
    try testing.expectEqual(RECT{ .right = 400, .bottom = 150 }, Workspace.rectOf(b));
    try testing.expectEqual(1, handle(space.client, WM_MDICASCADE, 0, 0, false));
    const first, const second = .{ Workspace.rectOf(a), Workspace.rectOf(b) };
    try testing.expectEqual([4]i32{ 0, 0, step, step }, [4]i32{ first.left, first.top, second.left, second.top });
}

test "the parts of an MDI child's frame are where they are drawn" {
    const style = w32.WS_CHILD | user32.WS_VISIBLE | user32.WS_CAPTION | WS_SYSMENU | user32.WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
    var info: WindowInfo = .{ .hwnd = 0x5C61, .style = @bitCast(@as(u32, style)), .rect = .{ .right = 200, .bottom = 150 }, .parent = 0x5C60, .proc = 0x402000, .class = 1, .mdi = .{ .kind = .child } };
    const cases = [_]struct { i32, i32, u32 }{
        .{ 0, 0, HTTOPLEFT },      .{ 100, 1, HTTOP },     .{ 199, 149, HTBOTTOMRIGHT }, .{ 1, 75, HTLEFT },
        .{ 8, 10, HTSYSMENU },     .{ 80, 10, HTCAPTION }, .{ 185, 12, HTCLOSE },        .{ 167, 12, HTMAXBUTTON },
        .{ 151, 12, HTMINBUTTON }, .{ 199, 75, HTRIGHT },
    };
    for (cases) |case| try testing.expectEqual(case[2], hitTest(&info, case[0], case[1]));
    info.style = @bitCast(@as(u32, style) & ~@as(u32, user32.WS_THICKFRAME) | WS_MINIMIZE);
    info.rect = .{ .right = icon_width, .bottom = icon_height };
    try testing.expectEqual(HTBORDER, hitTest(&info, 0, 0));
    try testing.expectEqual(HTMINBUTTON, hitTest(&info, icon_width - 3 - 45, 12));
}

test "a side of a frame is dragged no closer to the other than the least size" {
    const rect: RECT = .{ .left = 10, .top = 10, .right = 210, .bottom = 160 };
    try testing.expectEqual(RECT{ .left = 98, .top = 10, .right = 210, .bottom = 160 }, dragged(rect, HTLEFT, 150, 9));
    try testing.expectEqual(RECT{ .left = 10, .top = 10, .right = 215, .bottom = 37 }, dragged(rect, HTBOTTOMRIGHT, 5, -140));
    try testing.expectEqual(RECT{ .left = 15, .top = 4, .right = 215, .bottom = 154 }, dragged(rect, 0, 5, -6));
}
