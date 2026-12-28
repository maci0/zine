//! ToolbarWindow32, and ReBarWindow32 as the band that holds one. The buttons are
//! pictures of an image list, sent to the frontend as they look.
//! Partially implemented, and only where `renderer.placesControls`: no notifications but TBN_DROPDOWN and those for tips, buttons
//! in one row, and a rebar has one band in a row and no grippers.
const std = @import("std");
const user32 = @import("state.zig");
const window = @import("window.zig");
const message = @import("message.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const runtime = @import("../../runtime.zig");
const renderer = @import("../../gui/renderer.zig");
const resource = @import("resource.zig");
const object = @import("../gdi32/object.zig");
const controls = @import("../comctl32/controls.zig");
const text_utils = @import("../../text_utils.zig");
const x86_memory = @import("../../x86/memory.zig");
const shared = @import("../shared.zig");
const icons = @import("../shell32/icons.zig");
const tips = @import("tips.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

/// The fields of TBBUTTON that mean something here, and its text.
const Button = struct {
    image: i32,
    command: u32,
    state: u8,
    style: u8,
    data: u32,
    text: [max_label]u8 = undefined,
    text_len: u8 = 0,

    fn label(button: *const Button) []const u8 {
        return button.text[0..button.text_len];
    }

    fn textWidth(button: *const Button) i32 {
        var units: [max_label]u16 = undefined;
        const len = text_utils.utf8ToWide(button.label(), &units);
        return renderer.uiTextWidth(u16, units[0..len]) orelse @intCast(6 * len);
    }
};
/// The image of a button with a text alone.
const I_IMAGENONE = -2;
const max_label = 48;
const text_height = 13;
/// The part of a button with the arrow.
const arrow_width = 13;

const TBSTATE_CHECKED = 0x01;
const TBSTATE_ENABLED = 0x04;
const TBSTATE_HIDDEN = 0x08;
const TBSTYLE_SEP = 0x01;
const TBSTYLE_CHECK = 0x02;
const TBSTYLE_GROUP = 0x04;
const TBSTYLE_DROPDOWN = 0x08;
const TBSTYLE_AUTOSIZE = 0x10;
const BTNS_SHOWTEXT = 0x40;
const BTNS_WHOLEDROPDOWN = 0x80;

/// Styles of the window.
const TBSTYLE_TOOLTIPS = 0x0100;
const TBSTYLE_FLAT = 0x0800;
const TBSTYLE_LIST = 0x1000;

const TBSTYLE_EX_DRAWDDARROWS = 0x1;
const TBSTYLE_EX_MIXEDBUTTONS = 0x8;

/// CCS_* styles: what places the bar itself.
const CCS_NORESIZE = 0x4;
const CCS_NOPARENTALIGN = 0x8;
const CCS_NODIVIDER = 0x40;

const Toolbar = struct {
    hwnd: usize,
    buttons: [max_buttons]Button = undefined,
    count: usize = 0,
    /// sizeof(TBBUTTON) as the program has it.
    button_bytes: usize = 20,
    images: usize = 0,
    disabled_images: usize = 0,
    /// The list made for TB_ADDBITMAP, 0 for none. Owned.
    own_images: usize = 0,
    image_size: [2]u32 = .{ 16, 15 },
    button_size: ?[2]i32 = null,
    extended: u32 = 0,
    /// The texts of TB_ADDSTRING, each with a NUL.
    strings: [2048]u8 = undefined,
    strings_len: usize = 0,

    const max_buttons = 64;

    /// The size of the buttons that have no width of their own.
    fn size(tb: *const Toolbar) [2]i32 {
        const image = tb.pictureSize();
        const width: i32, const height: i32 = .{ @intCast(image[0]), @intCast(image[1]) };
        var least = tb.button_size orelse [2]i32{ width + 8, height + 7 };
        const beside = tb.windowStyle() & TBSTYLE_LIST != 0;
        for (tb.buttons[0..tb.count]) |*button| if (tb.showsText(button)) {
            least[1] = @max(least[1], if (beside) text_height + 7 else height + text_height + 8);
            if (button.style & TBSTYLE_AUTOSIZE == 0) least[0] = @max(least[0], tb.ownWidth(button));
        };
        return least;
    }

    fn windowStyle(tb: *const Toolbar) u32 {
        return if (user32.snapshotWindowInfo(tb.hwnd)) |info| @bitCast(info.style) else 0;
    }

    /// In a list with mixed buttons only those that ask for it show their text.
    fn showsText(tb: *const Toolbar, button: *const Button) bool {
        if (button.text_len == 0 or button.style & TBSTYLE_SEP != 0) return false;
        return tb.windowStyle() & TBSTYLE_LIST == 0 or tb.extended & TBSTYLE_EX_MIXEDBUTTONS == 0 or button.style & BTNS_SHOWTEXT != 0;
    }

    /// What the picture and the text of a button take.
    fn ownWidth(tb: *const Toolbar, button: *const Button) i32 {
        const picture: i32 = @intCast(tb.pictureSize()[0]);
        if (!tb.showsText(button)) return picture + 8;
        const text = button.textWidth();
        if (tb.windowStyle() & TBSTYLE_LIST == 0) return @max(picture, text) +| 8;
        return text +| if (button.image == I_IMAGENONE) 10 else picture +| 13;
    }

    /// Whether the arrow of a button is a part of its own.
    fn splits(tb: *const Toolbar, button: *const Button) bool {
        return button.style & (TBSTYLE_DROPDOWN | BTNS_WHOLEDROPDOWN) == TBSTYLE_DROPDOWN and tb.extended & TBSTYLE_EX_DRAWDDARROWS != 0;
    }

    /// The string of TB_ADDSTRING with a number.
    fn string(tb: *const Toolbar, number: u32) []const u8 {
        var each = std.mem.splitScalar(u8, tb.strings[0..tb.strings_len], 0);
        for (0..number) |_| _ = each.next();
        return each.next() orelse "";
    }

    /// TB_ADDSTRING: strings with a NUL each and one more, or a resource where the first
    /// character stands between them. The number of the first.
    fn addStrings(tb: *Toolbar, instance: usize, address: usize, wide: bool) isize {
        const first = std.mem.countScalar(u8, tb.strings[0..tb.strings_len], 0);
        if (instance != 0 and address <= 0xFFFF) {
            const memory = shared.raw_alloc(4096) orelse return -1;
            defer shared.raw_free(memory);
            const guest = x86_memory.hostToGuest(@intFromPtr(memory));
            if (resource.LoadStringW(instance, @intCast(address), guest, 2048) <= 0) return -1;
            var buf: [2048]u8 = undefined;
            const all = user32.guestText(guest, true, &buf);
            if (all.len == 0) return -1;
            var each = std.mem.tokenizeScalar(u8, all[1..], all[0]);
            while (each.next()) |text| tb.addString(text);
            return @intCast(first);
        }
        var at = address;
        while (at > 0xFFFF) {
            var buf: [256]u8 = undefined;
            const units = if (wide) trace.c_span_w(at).len else trace.c_span(at).len;
            if (units == 0) break;
            tb.addString(user32.guestText(at, wide, &buf));
            at += (units + 1) * @as(usize, if (wide) 2 else 1);
        }
        return @intCast(first);
    }

    fn addString(tb: *Toolbar, text: []const u8) void {
        if (tb.strings_len + text.len + 1 > tb.strings.len) return;
        @memcpy(tb.strings[tb.strings_len..][0..text.len], text);
        tb.strings[tb.strings_len + text.len] = 0;
        tb.strings_len += text.len + 1;
    }

    fn list(tb: *const Toolbar) usize {
        return if (tb.images != 0) tb.images else tb.own_images;
    }

    fn pictureSize(tb: *const Toolbar) [2]u32 {
        return controls.imageSize(tb.list()) orelse tb.image_size;
    }

    fn widthOf(tb: *const Toolbar, button: Button) i32 {
        if (button.state & TBSTATE_HIDDEN != 0) return 0;
        if (button.style & TBSTYLE_SEP != 0) return if (button.image > 0) @min(button.image, 1024) else 8;
        const mixed = tb.windowStyle() & TBSTYLE_LIST != 0 and tb.extended & TBSTYLE_EX_MIXEDBUTTONS != 0;
        const width = if (button.style & TBSTYLE_AUTOSIZE != 0 or mixed) tb.ownWidth(&button) else tb.size()[0];
        const arrow: i32 = if (tb.splits(&button)) arrow_width else if (button.style & BTNS_WHOLEDROPDOWN != 0) 9 else 0;
        return width +| arrow;
    }

    fn find(tb: *Toolbar, command: usize) ?*Button {
        for (tb.buttons[0..tb.count]) |*button| if (button.command == command) return button;
        return null;
    }

    fn insert(tb: *Toolbar, at: usize, address: usize, wide: bool) bool {
        if (tb.count == max_buttons) return false;
        const place = @min(at, tb.count);
        const raw: *align(1) const extern struct { image: i32, command: u32, state: u8, style: u8, reserved: u16, data: u32 } = @ptrFromInt(trace.addr(address));
        std.mem.copyBackwards(Button, tb.buttons[place + 1 .. tb.count + 1], tb.buttons[place..tb.count]);
        const button = &tb.buttons[place];
        button.* = .{ .image = raw.image, .command = raw.command, .state = raw.state, .style = raw.style, .data = raw.data };
        tb.count += 1;
        if (tb.button_bytes < 20 or button.style & TBSTYLE_SEP != 0) return true;
        const text = @as(*align(1) const u32, @ptrFromInt(trace.addr(address + 16))).*;
        var buf: [max_label * 2]u8 = undefined;
        const label = text_utils.truncateUtf8(if (text > 0xFFFF and text != 0xFFFF_FFFF) user32.guestText(text, wide, &buf) else if (text <= 0xFFFF) tb.string(text) else "", max_label);
        // Without the marks of the keys, which no bar underlines.
        for (label, 0..) |char, i| if (char != '&' or (i > 0 and label[i - 1] == '&')) {
            button.text[button.text_len] = char;
            button.text_len += 1;
        };
        return true;
    }
};

const Band = struct { child: usize, min_height: i32 };
const Rebar = struct { hwnd: usize, bands: [8]Band = undefined, count: usize = 0 };

var toolbars: message.HwndTable(Toolbar, 8) = .{};
var rebars: message.HwndTable(Rebar, 4) = .{};
/// Guards both tables.
var mutex: runtime.Mutex = .{};

/// Whether windows of the class are bars that the frontend can show.
pub fn isBarClass(class: []const u8) bool {
    return renderer.placesControls() and (std.ascii.eqlIgnoreCase(class, "ToolbarWindow32") or std.ascii.eqlIgnoreCase(class, "ReBarWindow32"));
}

/// Starts the state of a new bar and puts it in its place.
pub fn create(hwnd: usize, class: []const u8) void {
    {
        mutex.lock();
        defer mutex.unlock();
        if (std.ascii.eqlIgnoreCase(class, "ReBarWindow32")) {
            _ = rebars.findOrAdd(hwnd);
        } else _ = toolbars.findOrAdd(hwnd);
    }
    dock(hwnd);
}

/// Forgets a destroyed window.
pub fn release(hwnd: usize) void {
    const own_images = blk: {
        mutex.lock();
        defer mutex.unlock();
        defer toolbars.remove(hwnd);
        rebars.remove(hwnd);
        break :blk if (toolbars.find(hwnd)) |tb| tb.own_images else 0;
    };
    if (own_images != 0) _ = controls.stub_ImageList_Destroy(own_images);
}

fn heightOf(rebar: *const Rebar) i32 {
    var height: i32 = 0;
    for (rebar.bands[0..rebar.count]) |band| height +|= band.min_height +| 4;
    return height;
}

/// Gives a bar the size and place it takes by itself: a toolbar lies across the top
/// of its parent, a rebar is as high as its bands and places what is in them.
pub fn dock(hwnd: usize) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const old = info.rect orelse return;
    const style: u32 = @bitCast(info.style);
    var bands: [8]Band = undefined;
    var band_count: usize = 0;
    const is_rebar, const inner = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (rebars.find(hwnd)) |rebar| {
            bands = rebar.bands;
            band_count = rebar.count;
            break :blk .{ true, heightOf(rebar) };
        }
        break :blk .{ false, (toolbars.find(hwnd) orelse return).size()[1] };
    };
    const edge: i32 = if (is_rebar and style & user32.WS_BORDER != 0) 2 else 0;
    if (style & CCS_NORESIZE == 0) {
        const height = if (is_rebar) inner +| 2 * edge else inner +| if (style & CCS_NODIVIDER != 0) @as(i32, 4) else 6;
        const align_top = style & CCS_NOPARENTALIGN == 0;
        const parent = window.clientArea(info.parent);
        const left, const top = if (align_top) .{ 0, 0 } else .{ old.left, old.top };
        const width = if (align_top or old.right <= old.left) parent.right -| parent.left else old.right -| old.left;
        user32.updateWindowInfo(hwnd, .rect, .{ .left = left, .top = top, .right = left +| width, .bottom = top +| height });
        if (user32.snapshotWindowInfo(hwnd)) |placed| window.placeControl(&placed);
    }
    const now = (user32.snapshotWindowInfo(hwnd) orelse return).rect orelse return;
    var top = edge;
    for (bands[0..band_count]) |band| {
        user32.updateWindowInfo(band.child, .rect, .{ .left = edge + 2, .top = top +| 2, .right = now.right -| now.left -| edge -| 2, .bottom = top +| 2 +| band.min_height });
        top +|= band.min_height +| 4;
        if (user32.snapshotWindowInfo(band.child)) |child| window.placeControl(&child);
    }
}

/// What a bar does with a message; null when `hwnd` is none or does not know it.
pub fn handle(hwnd: usize, msg: u32, wParam: usize, lParam: isize) ?isize {
    if (msg == 0x0005) { // WM_SIZE
        dock(hwnd);
        return null;
    }
    if (msg < 0x0401 or msg > 0x0460) return null;
    const param: usize = @as(u32, @truncate(@as(usize, @bitCast(lParam))));
    var changed = false;
    var is_rebar = false;
    const result = blk: {
        mutex.lock();
        defer mutex.unlock();
        if (toolbars.find(hwnd)) |tb| break :blk toolbarMessage(tb, msg, wParam, param, &changed);
        is_rebar = true;
        if (rebars.find(hwnd)) |rebar| break :blk rebarMessage(rebar, msg, wParam, param, &changed);
        return null;
    };
    if ((msg == 0x0413 or msg == 0x0432) and !is_rebar) { // TB_ADDBITMAP, TB_LOADIMAGES
        const added = if (msg == 0x0432) addPictures(hwnd, wParam) else if (param == 0) -1 else blk: {
            const instance, const id = @as(*align(1) const [2]u32, @ptrFromInt(trace.addr(param))).*;
            break :blk addBitmap(hwnd, wParam, instance, id);
        };
        dock(hwnd);
        show(hwnd);
        return added;
    }
    if (changed) {
        dock(hwnd);
        if (is_rebar and (msg == 0x0401 or msg == 0x040A)) adopt(hwnd, param); // RB_INSERTBAND
        show(hwnd);
    }
    return result;
}

fn toolbarMessage(tb: *Toolbar, msg: u32, wParam: usize, param: usize, changed: *bool) isize {
    const count = tb.count;
    switch (msg) {
        // TB_ENABLEBUTTON, CHECKBUTTON, PRESSBUTTON, HIDEBUTTON, INDETERMINATE
        0x0401...0x0405 => {
            const bit: u8 = switch (msg) {
                0x0401 => TBSTATE_ENABLED,
                0x0402 => TBSTATE_CHECKED,
                0x0403 => 0x02,
                0x0404 => TBSTATE_HIDDEN,
                else => 0x10,
            };
            const button = tb.find(wParam) orelse return 0;
            const state = if (param & 0xFFFF != 0) button.state | bit else button.state & ~bit;
            changed.* = state != button.state;
            button.state = state;
            return 1;
        },
        // TB_ISBUTTONENABLED, CHECKED, PRESSED, HIDDEN, INDETERMINATE
        0x0409...0x040D => {
            const button = tb.find(wParam) orelse return if (msg == 0x0409) 0 else -1;
            const bits = [_]u8{ TBSTATE_ENABLED, TBSTATE_CHECKED, 0x02, TBSTATE_HIDDEN, 0x10 };
            return @intFromBool(button.state & bits[msg - 0x0409] != 0);
        },
        0x0411 => { // TB_SETSTATE
            const button = tb.find(wParam) orelse return 0;
            changed.* = button.state != @as(u8, @truncate(param));
            button.state = @truncate(param);
            return 1;
        },
        0x0412 => return if (tb.find(wParam)) |button| button.state else -1, // TB_GETSTATE
        0x0414, 0x0444 => { // TB_ADDBUTTONSA, W
            if (param == 0) return 0;
            for (0..@min(wParam, Toolbar.max_buttons)) |i| {
                if (!tb.insert(tb.count, param + i * tb.button_bytes, msg == 0x0444)) break;
            }
            changed.* = tb.count != count;
            return @intFromBool(changed.*);
        },
        0x0415, 0x0443 => { // TB_INSERTBUTTONA, W
            changed.* = param != 0 and tb.insert(wParam, param, msg == 0x0443);
            return @intFromBool(changed.*);
        },
        0x0416 => { // TB_DELETEBUTTON
            if (wParam >= count) return 0;
            std.mem.copyForwards(Button, tb.buttons[wParam .. count - 1], tb.buttons[wParam + 1 .. count]);
            tb.count -= 1;
            changed.* = true;
            return 1;
        },
        0x0417 => { // TB_GETBUTTON
            if (wParam >= count or param == 0) return 0;
            const button = tb.buttons[wParam];
            const out: *align(1) [5]u32 = @ptrFromInt(trace.addr(param));
            out.* = .{ @bitCast(button.image), button.command, @as(u32, button.style) << 8 | button.state, button.data, 0 };
            return 1;
        },
        0x0418 => return @intCast(count), // TB_BUTTONCOUNT
        0x0419 => { // TB_COMMANDTOINDEX
            for (tb.buttons[0..count], 0..) |button, i| if (button.command == wParam) return @intCast(i);
            return -1;
        },
        0x041D, 0x0433 => { // TB_GETITEMRECT, TB_GETRECT: by place, by command
            const height = tb.size()[1];
            var left: i32 = 0;
            for (tb.buttons[0..count], 0..) |button, i| {
                const width = tb.widthOf(button);
                if (if (msg == 0x041D) i == wParam else button.command == wParam) {
                    if (param == 0 or width == 0) return 0;
                    @as(*align(1) user32.RECT, @ptrFromInt(trace.addr(param))).* = .{ .left = left, .top = 0, .right = left +| width, .bottom = height };
                    return 1;
                }
                left +|= width;
            }
            return 0;
        },
        0x041C, 0x044D => return tb.addStrings(wParam, param, msg == 0x044D), // TB_ADDSTRINGA, W
        0x041E => tb.button_bytes = if (wParam >= 16 and wParam <= 64) wParam else 20, // TB_BUTTONSTRUCTSIZE
        0x041F => { // TB_SETBUTTONSIZE
            const image = tb.pictureSize();
            tb.button_size = .{ @intCast(@max(param & 0x3FF, image[0] + 2)), @intCast(@max(param >> 16 & 0x3FF, image[1] + 2)) };
            changed.* = true;
            return 1;
        },
        0x0420 => { // TB_SETBITMAPSIZE
            tb.image_size = .{ @intCast(@max(param & 0xFF, 1)), @intCast(@max(param >> 16 & 0xFF, 1)) };
            return 1;
        },
        0x0421 => changed.* = true, // TB_AUTOSIZE
        0x0428 => return 1, // TB_GETROWS
        0x042B => { // TB_CHANGEBITMAP
            const button = tb.find(wParam) orelse return 0;
            changed.* = button.image != param & 0xFFFF;
            button.image = @intCast(param & 0xFFFF);
            return 1;
        },
        0x042C => return if (tb.find(wParam)) |button| button.image else 0, // TB_GETBITMAP
        0x0430, 0x0436 => { // TB_SETIMAGELIST, TB_SETDISABLEDIMAGELIST
            const slot = if (msg == 0x0430) &tb.images else &tb.disabled_images;
            defer slot.* = param;
            changed.* = true;
            return @bitCast(slot.*);
        },
        0x0431 => return @bitCast(tb.images), // TB_GETIMAGELIST
        0x0437 => return @bitCast(tb.disabled_images), // TB_GETDISABLEDIMAGELIST
        0x043A => { // TB_GETBUTTONSIZE
            const size = tb.size();
            return @as(isize, size[1]) << 16 | size[0];
        },
        0x0453 => { // TB_GETMAXSIZE
            if (param == 0) return 0;
            var width: i32 = 0;
            for (tb.buttons[0..count]) |button| width +|= tb.widthOf(button);
            @as(*align(1) [2]i32, @ptrFromInt(trace.addr(param))).* = .{ width, tb.size()[1] };
            return 1;
        },
        0x0454 => { // TB_SETEXTENDEDSTYLE
            const mask: u32 = if (wParam == 0) 0xFFFF_FFFF else @truncate(wParam);
            defer tb.extended = (tb.extended & ~mask) | (@as(u32, @truncate(param)) & mask);
            return @as(i32, @bitCast(tb.extended));
        },
        0x0455 => return @as(i32, @bitCast(tb.extended)), // TB_GETEXTENDEDSTYLE
        else => {},
    }
    return 0;
}

fn rebarMessage(rebar: *Rebar, msg: u32, wParam: usize, param: usize, changed: *bool) isize {
    switch (msg) {
        0x0401, 0x040A => { // RB_INSERTBANDA, W
            const band = bandChild(param) orelse return 0;
            if (rebar.count == rebar.bands.len) return 0;
            const at = @min(wParam, rebar.count);
            std.mem.copyBackwards(Band, rebar.bands[at + 1 .. rebar.count + 1], rebar.bands[at..rebar.count]);
            rebar.bands[at] = band;
            rebar.count += 1;
            changed.* = true;
            return 1;
        },
        0x0402 => { // RB_DELETEBAND
            if (wParam >= rebar.count) return 0;
            std.mem.copyForwards(Band, rebar.bands[wParam .. rebar.count - 1], rebar.bands[wParam + 1 .. rebar.count]);
            rebar.count -= 1;
            changed.* = true;
            return 1;
        },
        0x0404 => return 1, // RB_SETBARINFO
        0x040C, 0x040D => return @intCast(rebar.count), // RB_GETBANDCOUNT, RB_GETROWCOUNT
        0x040E => return if (wParam < rebar.count) rebar.bands[wParam].min_height +| 4 else 0, // RB_GETROWHEIGHT
        0x041B => return heightOf(rebar), // RB_GETBARHEIGHT
        else => return 0,
    }
}

/// The child and its least height in a REBARBANDINFO; null for a band without one.
fn bandChild(address: usize) ?Band {
    if (address == 0) return null;
    const info: *align(1) const [11]u32 = @ptrFromInt(trace.addr(address));
    const RBBIM_CHILD = 0x10;
    const RBBIM_CHILDSIZE = 0x20;
    if (info[0] < 44 or info[1] & RBBIM_CHILD == 0 or info[8] == 0) return null;
    const height: i32 = if (info[1] & RBBIM_CHILDSIZE != 0) @intCast(@min(info[10], 1024)) else 0;
    return .{ .child = info[8], .min_height = height };
}

/// Moves the child of a new band into the rebar, over it on the screen.
fn adopt(hwnd: usize, address: usize) void {
    const band = bandChild(address) orelse return;
    user32.updateWindowInfo(band.child, .parent, hwnd);
    dock(hwnd);
    if (user32.snapshotWindowInfo(band.child)) |child| if (message.hasControlClass(band.child)) window.showControl(&child);
    show(band.child);
}

/// Appends the pictures a TBADDBITMAP names: a bitmap, or a resource of a module or of
/// COMCTL32.
fn addBitmap(hwnd: usize, count: usize, instance: usize, id: usize) isize {
    const HINST_COMMCTRL = 0xFFFF_FFFF;
    if (instance == HINST_COMMCTRL) return addPictures(hwnd, id);
    const bitmap = if (instance == 0) id else resource.LoadBitmapA(instance, id);
    defer if (instance != 0 and bitmap != 0) {
        _ = object.stub_DeleteObject(bitmap);
    };
    mutex.lock();
    defer mutex.unlock();
    const tb = toolbars.find(hwnd) orelse return -1;
    if (tb.own_images == 0) tb.own_images = controls.ImageList_Create(@intCast(tb.image_size[0]), @intCast(tb.image_size[1]), 0, 0, 0);
    // The face of the pictures in resources is light gray.
    const first = controls.addMasked(tb.own_images, bitmap, 0xC0C0C0);
    if (first < 0) return -1;
    // One the frontend cannot show still counts, and the next bitmap comes after it.
    while (controls.stub_ImageList_GetImageCount(tb.own_images) < first + @as(i32, @intCast(@min(count, 256)))) {
        if (controls.addMasked(tb.own_images, 0, 0) < 0) break;
    }
    return first;
}

/// The pictures that come with COMCTL32, in the order of STD_*, VIEW_* and HIST_*.
const standard = [_]icons.Icon{ .cut, .copy, .paste, .undo, .redo, .delete, .file, .open, .save, .print_preview, .properties, .help, .find, .replace, .printer };
const views = [_]icons.Icon{ .view, .view, .view, .view, .sort, .sort, .sort, .sort, .up, .map_drive, .disconnect_drive, .new_folder };
const history = [_]icons.Icon{ .back, .forward, .favorites, .add_favorite, .tree };

/// Appends the pictures of an IDB_* number of COMCTL32, 16 pixels large or 24.
fn addPictures(hwnd: usize, id: usize) isize {
    const pictures: []const icons.Icon = switch (id) {
        0, 1 => &standard,
        4, 5 => &views,
        8, 9 => &history,
        else => return -1,
    };
    const side: i32 = if (id % 2 == 0) 16 else 24;
    mutex.lock();
    defer mutex.unlock();
    const tb = toolbars.find(hwnd) orelse return -1;
    if (tb.own_images == 0) {
        tb.image_size = @splat(@intCast(side));
        tb.own_images = controls.ImageList_Create(side, side, 0, 0, 0);
    }
    const first = controls.stub_ImageList_GetImageCount(tb.own_images);
    for (pictures) |which| if (controls.stub_ImageList_ReplaceIcon(tb.own_images, -1, icons.handleOf(which, side == 16)) < 0) return -1;
    return first;
}

/// Creates a toolbar with its pictures and buttons.
/// Implementation status: Fully implemented
pub fn CreateToolbarEx(parent: usize, style: u32, id: u32, bitmaps: i32, instance: usize, bitmap: usize, buttons: usize, count: i32, button_width: i32, button_height: i32, width: i32, height: i32, struct_size: u32) callconv(w32cc.WINAPI) usize {
    const hwnd = window.createControl("ToolbarWindow32", style | w32.WS_CHILD, 0, 0, 100, 30, parent, id, 0);
    if (hwnd == 0) return 0;
    const tell = message.SendMessageA;
    _ = tell(hwnd, 0x041E, struct_size, 0); // TB_BUTTONSTRUCTSIZE
    if (width > 0 and height > 0) _ = tell(hwnd, 0x0420, 0, sizes(width, height)); // TB_SETBITMAPSIZE
    if (button_width > 0 and button_height > 0) _ = tell(hwnd, 0x041F, 0, sizes(button_width, button_height)); // TB_SETBUTTONSIZE
    if (bitmaps > 0) _ = addBitmap(hwnd, @intCast(bitmaps), instance, bitmap);
    if (count > 0) _ = tell(hwnd, 0x0414, @intCast(count), @bitCast(buttons)); // TB_ADDBUTTONSA
    return hwnd;
}

fn sizes(width: i32, height: i32) isize {
    return @as(isize, @min(height, 0x7FFF)) << 16 | @min(width, 0x7FFF);
}

/// What the frontend draws a button with, see `renderer.setToolbar`.
const Flag = struct {
    const separator = 1;
    const disabled = 2;
    const checked = 4;
    const arrow = 8;
    /// The arrow is a part of its own, `arrow_width` wide.
    const split = 16;
    /// The whole of it opens a menu when it goes down.
    const drops = 32;
    const no_picture = 64;
};

/// See `renderer.on_tool`.
pub fn clicked(ctrl_id: u32, index: i32, on_arrow: bool) void {
    const bar = message.frontendControl(ctrl_id, &.{"ToolbarWindow32"}) orelse return;
    if (index < 0 or index >= Toolbar.max_buttons) return;
    user32.postMessageTo(bar.parent, message.WM_NOTIFY, @as(u32, @bitCast(bar.ctrl_id)), message.tool_notice + 2 * @as(isize, index) + @intFromBool(on_arrow));
}

/// On the guest's thread: the command of a button, or TBN_DROPDOWN for one with a menu.
pub fn picked(hwnd: usize, index: usize, on_arrow: bool) void {
    var button: Button = undefined;
    var left: i32 = 0;
    const drops, const width, const height = blk: {
        mutex.lock();
        defer mutex.unlock();
        const tb = toolbars.find(hwnd) orelse return;
        if (index >= tb.count) return;
        button = tb.buttons[index];
        if (button.state & TBSTATE_ENABLED == 0) return;
        for (tb.buttons[0..index]) |before| left +|= tb.widthOf(before);
        const drops = on_arrow or button.style & BTNS_WHOLEDROPDOWN != 0 or (button.style & TBSTYLE_DROPDOWN != 0 and !tb.splits(&button));
        if (!drops and button.style & TBSTYLE_CHECK != 0) {
            const grouped = button.style & TBSTYLE_GROUP != 0;
            if (grouped) uncheckGroup(tb, index);
            tb.buttons[index].state = if (grouped) button.state | TBSTATE_CHECKED else button.state ^ TBSTATE_CHECKED;
        }
        break :blk .{ drops, tb.widthOf(button), tb.size()[1] };
    };
    const parent = noticeParent(hwnd);
    if (!drops) {
        if (button.style & TBSTYLE_CHECK != 0) show(hwnd);
        return user32.postMessageTo(parent, w32.WM_COMMAND, button.command, @intCast(hwnd));
    }
    // An NMTOOLBAR: the command, the TBBUTTON, no text, and the button's place.
    var after: [12]u32 = @splat(0);
    after[0] = button.command;
    after[1..5].* = .{ @bitCast(button.image), button.command, @as(u32, button.style) << 8 | button.state, button.data };
    after[8..12].* = .{ @bitCast(left), 0, @bitCast(left +| width), @bitCast(height) };
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    _ = message.askNotice(parent, hwnd, info.ctrl_id, -710, &after);
    show(hwnd); // The button comes up again.
}

/// The neighbors of a button in its group, up to the next one that is not in a group.
fn uncheckGroup(tb: *Toolbar, index: usize) void {
    var first = index;
    while (first > 0 and tb.buttons[first - 1].style & TBSTYLE_GROUP != 0) first -= 1;
    for (tb.buttons[first..tb.count]) |*button| {
        if (button.style & TBSTYLE_GROUP == 0) break;
        button.state &= ~@as(u8, TBSTATE_CHECKED);
    }
}

/// The window that hears from a toolbar: past the rebar it may be in.
fn noticeParent(hwnd: usize) usize {
    var at = hwnd;
    for (0..8) |_| {
        const info = user32.snapshotWindowInfo(at) orelse break;
        if (info.parent == 0) break;
        at = info.parent;
        if (!message.hasControlClass(at)) break;
    }
    return at;
}

/// The tip of the button at a point of a toolbar.
pub fn tipAt(hwnd: usize, point: [2]i32, buf: *[tips.max_text]u8) ?tips.Found {
    const info = user32.snapshotWindowInfo(hwnd) orelse return null;
    if (@as(u32, @bitCast(info.style)) & TBSTYLE_TOOLTIPS == 0) return null;
    const command, const rect = blk: {
        mutex.lock();
        defer mutex.unlock();
        const tb = toolbars.find(hwnd) orelse return null;
        const height = tb.size()[1];
        const top = @divFloor((info.rect orelse return null).bottom -| info.rect.?.top -| height, 2);
        var left: i32 = 0;
        for (tb.buttons[0..tb.count]) |button| {
            const width = tb.widthOf(button);
            defer left +|= width;
            if (point[0] < left or point[0] >= left +| width) continue;
            if (button.style & TBSTYLE_SEP != 0 or point[1] < top or point[1] >= top +| height) return null;
            break :blk .{ button.command, user32.RECT{ .left = left, .top = top, .right = left +| width, .bottom = top +| height } };
        }
        return null;
    };
    const parent = noticeParent(hwnd);
    const asked = infoTip(parent, hwnd, info.ctrl_id, command, buf);
    return .{ .text = if (asked.len > 0) asked else tips.askOwner(parent, hwnd, command, 0, buf), .rect = rect };
}

/// TBN_GETINFOTIP in either character set.
fn infoTip(parent: usize, hwnd: usize, ctrl_id: i32, command: u32, buf: *[tips.max_text]u8) []const u8 {
    const most = 256;
    const memory = shared.raw_alloc(2 * most) orelse return "";
    defer shared.raw_free(memory);
    @memset(@as([*]u8, @ptrCast(memory))[0 .. 2 * most], 0);
    const guest = x86_memory.hostToGuest(@intFromPtr(memory));
    for ([_]i32{ -719, -718 }) |code| {
        var after = [_]u32{ @intCast(guest), most, command, 0 };
        _ = message.askNotice(parent, hwnd, ctrl_id, code, &after);
        const text = user32.guestText(guest, code == -719, buf);
        if (text.len > 0) return text;
    }
    return "";
}

/// Shows the buttons of a toolbar; nothing for another window.
pub fn show(hwnd: usize) void {
    const id = (user32.snapshotWindowInfo(hwnd) orelse return).id;
    const tb = blk: {
        mutex.lock();
        defer mutex.unlock();
        break :blk (toolbars.find(hwnd) orelse return).*;
    };
    send(id, &tb) catch |err| log.warn("USER32: toolbar {x}: {t}", .{ hwnd, err });
}

fn send(id: i32, tb: *const Toolbar) !void {
    const allocator = runtime.gpa();
    const width, const height = tb.pictureSize();
    // A disabled picture has an edge below and to the right of it.
    const picture_bytes = (width + 1) * (height + 1) * 4;
    const pictures = try allocator.alloc(u8, picture_bytes * tb.count);
    defer allocator.free(pictures);
    @memset(pictures, 0);
    const image = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(image);
    var shape: [Toolbar.max_buttons][4]i32 = undefined;
    var texts: std.Io.Writer.Allocating = .init(allocator);
    defer texts.deinit();
    var left: i32 = 0;
    for (tb.buttons[0..tb.count], 0..) |button, i| {
        const button_width = tb.widthOf(button);
        const is_separator = button.style & TBSTYLE_SEP != 0;
        const enabled = button.state & TBSTATE_ENABLED != 0;
        var flags: i32 = 0;
        if (is_separator) flags |= Flag.separator;
        if (!enabled) flags |= Flag.disabled;
        if (button.state & TBSTATE_CHECKED != 0) flags |= Flag.checked;
        if (button.style & BTNS_WHOLEDROPDOWN != 0) flags |= Flag.arrow | Flag.drops else if (tb.splits(&button)) {
            flags |= Flag.arrow | Flag.split;
        } else if (button.style & TBSTYLE_DROPDOWN != 0) flags |= Flag.drops;
        if (button.image == I_IMAGENONE) flags |= Flag.no_picture;
        try texts.writer.print("{s}\n", .{if (tb.showsText(&button)) button.label() else ""});
        shape[i] = .{ left, button_width, @bitCast(button.command), flags };
        left +|= button_width;
        if (is_separator or button_width == 0) continue;
        const ready = !enabled and controls.copyImage(tb.disabled_images, button.image, image);
        if (!ready and !controls.copyImage(tb.list(), button.image, image)) continue;
        copyPicture(image, width, pictures[picture_bytes * i ..][0..picture_bytes], !enabled and !ready);
    }
    const style = tb.windowStyle();
    renderer.setToolbar(id, .{
        .height = tb.size()[1],
        .w = width + 1,
        .h = height + 1,
        .pictures = pictures,
        .buttons = std.mem.sliceAsBytes(shape[0..tb.count]),
        .texts = texts.written(),
        .flat = style & (TBSTYLE_FLAT | TBSTYLE_LIST) != 0,
        .beside = style & TBSTYLE_LIST != 0,
    });
}

/// Copies an RGBA picture into one a pixel wider and higher. `gray` has its dark
/// parts sunk into the button, as Windows draws a disabled one.
pub fn copyPicture(image: []const u8, width: usize, out: []u8, gray: bool) void {
    const rows = image.len / 4 / width;
    const Pass = struct { offset: usize, color: [4]u8 };
    const passes = [_]Pass{ .{ .offset = 1, .color = .{ 0xFF, 0xFF, 0xFF, 0xFF } }, .{ .offset = 0, .color = .{ 0x80, 0x80, 0x80, 0xFF } } };
    for (passes[if (gray) 0 else 1..]) |pass| {
        for (0..rows) |y| for (0..width) |x| {
            const pixel = image[(y * width + x) * 4 ..][0..4];
            const light = @as(u32, pixel[0]) * 3 + @as(u32, pixel[1]) * 6 + pixel[2] >= 10 * 0xC0;
            if (pixel[3] < @as(u8, if (gray) 0x80 else 1) or (gray and light)) continue;
            out[((y + pass.offset) * (width + 1) + x + pass.offset) * 4 ..][0..4].* = if (gray) pass.color else pixel.*;
        };
    }
}

test "a disabled picture has its dark pixels sunk into the button" {
    const dark = [4]u8{ 10, 20, 30, 255 };
    const light = [4]u8{ 250, 250, 250, 255 };
    const clear = [4]u8{ 0, 0, 0, 0 };
    const white = [4]u8{ 255, 255, 255, 255 };
    const shadow = [4]u8{ 128, 128, 128, 255 };
    const image = dark ++ light;
    var out: [6][4]u8 = @splat(clear);
    copyPicture(&image, 2, std.mem.sliceAsBytes(&out), false);
    try std.testing.expectEqual([6][4]u8{ dark, light, clear, clear, clear, clear }, out);
    out = @splat(clear);
    copyPicture(&image, 2, std.mem.sliceAsBytes(&out), true);
    try std.testing.expectEqual([6][4]u8{ shadow, clear, clear, clear, white, clear }, out);
}

test "a toolbar keeps its buttons and a rebar is as high as what it holds" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const testing = std.testing;
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const bar = 0x5D01;
    const rebar = 0x5D02;
    user32.window_info_table[0] = .{ .hwnd = bar, .rect = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 }, .style = CCS_NOPARENTALIGN | CCS_NODIVIDER };
    user32.window_info_table[1] = .{ .hwnd = rebar, .rect = .{ .left = 0, .top = 0, .right = 300, .bottom = 0 }, .style = @bitCast(CCS_NOPARENTALIGN | user32.WS_BORDER) };
    user32.window_info_count = 2;
    create(bar, "ToolbarWindow32");
    create(rebar, "rebarwindow32");
    defer release(bar);
    defer release(rebar);

    const TBBUTTON = extern struct { image: i32, command: u32, state: u8, style: u8, reserved: u16 = 0, data: u32 = 0, text: u32 = 0 };
    const buttons = [_]TBBUTTON{
        .{ .image = 0, .command = 40, .state = TBSTATE_ENABLED, .style = 0 },
        .{ .image = 0, .command = 0, .state = 0, .style = TBSTYLE_SEP },
        .{ .image = 1, .command = 41, .state = 0, .style = 0 },
    };
    const at: isize = @intCast(@intFromPtr(&buttons));
    try testing.expectEqual(1, handle(bar, 0x0414, 3, at).?); // TB_ADDBUTTONS
    try testing.expectEqual(1, handle(bar, 0x0415, 0, at + 2 * @sizeOf(TBBUTTON)).?); // TB_INSERTBUTTON
    try testing.expectEqual(1, handle(bar, 0x0416, 3, 0).?); // TB_DELETEBUTTON
    try testing.expectEqual([3]isize{ 3, 0, 1 }, [3]isize{ handle(bar, 0x0418, 0, 0).?, handle(bar, 0x0419, 41, 0).?, handle(bar, 0x0419, 40, 0).? });
    try testing.expectEqual([2]isize{ 0, 1 }, [2]isize{ handle(bar, 0x0409, 41, 0).?, handle(bar, 0x0409, 40, 0).? });
    try testing.expectEqual(1, handle(bar, 0x0401, 41, 1).?); // TB_ENABLEBUTTON
    try testing.expectEqual(TBSTATE_ENABLED, handle(bar, 0x0412, 41, 0).?);
    try testing.expectEqual(-1, handle(bar, 0x0412, 99, 0).?);
    const S = struct { // below 4 GB, as a stack is not
        var rect: user32.RECT = undefined;
        var band: [14]u32 = @splat(0);
    };
    const rect = &S.rect;
    try testing.expectEqual(1, handle(bar, 0x041D, 2, @intCast(@intFromPtr(rect))).?);
    try testing.expectEqual([4]i32{ 48, 0, 56, 22 }, [4]i32{ rect.left, rect.top, rect.right, rect.bottom });
    try testing.expectEqual(22 << 16 | 24, handle(bar, 0x043A, 0, 0).?); // TB_GETBUTTONSIZE

    const band = &S.band;
    band[0] = 56;
    band[1] = 0x30;
    band[8] = bar;
    band[10] = 22;
    try testing.expectEqual(1, handle(rebar, 0x0401, 0xFFFF_FFFF, @intCast(@intFromPtr(band))).?);
    try testing.expectEqual(26, handle(rebar, 0x041B, 0, 0).?);
    const outer = user32.snapshotWindowInfo(rebar).?.rect.?;
    const inner = user32.snapshotWindowInfo(bar).?;
    try testing.expectEqual([2]i32{ 300, 30 }, [2]i32{ outer.right, outer.bottom });
    try testing.expectEqual(rebar, inner.parent);
    try testing.expectEqual([4]i32{ 4, 4, 296, 26 }, [4]i32{ inner.rect.?.left, inner.rect.?.top, inner.rect.?.right, inner.rect.?.bottom });
    try testing.expectEqual(null, handle(0x5D03, 0x0418, 0, 0));
}
