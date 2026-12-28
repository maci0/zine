//! Property sheets and wizards: a dialog of zine's own around the dialogs of a program.
//! Partially implemented: no header or watermark of a Wizard97, and no resizing for a page
//! that is added later. Guest threads only.
const std = @import("std");
const w32cc = @import("../../calling_convention.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const runtime = @import("../../runtime.zig");
const x86_memory = @import("../../x86/memory.zig");
const dialog_parser = @import("../../loader/dialog_parser.zig");
const w32 = @import("../constants.zig");
const shared = @import("../shared.zig");
const com = @import("../com.zig");
const user32 = @import("../user32/state.zig");
const dialog = @import("../user32/dialog.zig");
const message = @import("../user32/message.zig");
const resource = @import("../user32/resource.zig");
const window = @import("../user32/window.zig");
const controls = @import("controls.zig");
const template = @import("../user32/template.zig");

/// PROPSHEETPAGE.
const PageStruct = extern struct { size: u32, flags: u32, instance: u32, template: u32, icon: u32, title: u32, proc: u32, param: u32, callback: u32, ref_parent: u32 };
const PSP_DLGINDIRECT = 0x01;
const PSP_USEHICON = 0x02;
const PSP_USEICONID = 0x04;
const PSP_USETITLE = 0x08;
const PSP_HASHELP = 0x20;
const PSP_USECALLBACK = 0x80;

/// PROPSHEETHEADER.
const Header = extern struct { size: u32, flags: u32, parent: u32, instance: u32, icon: u32, caption: u32, count: u32, start: u32, pages: u32, callback: u32 };
const PSH_PROPTITLE = 0x001;
const PSH_PROPSHEETPAGE = 0x008;
const PSH_WIZARD = 0x020;
const PSH_USEPSTARTPAGE = 0x040;
const PSH_NOAPPLYNOW = 0x080;
const PSH_USECALLBACK = 0x100;
const PSH_HASHELP = 0x200;
const PSH_MODELESS = 0x400;
const PSH_ANY_WIZARD = PSH_WIZARD | 0x2000 | 0x0100_0000; // WIZARD97 of either version

const PSN_SETACTIVE = -200;
const PSN_KILLACTIVE = -201;
const PSN_APPLY = -202;
const PSN_RESET = -203;
const PSN_HELP = -205;
const PSN_WIZBACK = -206;
const PSN_WIZNEXT = -207;
const PSN_WIZFINISH = -208;
const PSN_QUERYCANCEL = -209;

const id_ok = 1;
const id_cancel = 2;
const id_help = 9;
const id_tab = 0x3020;
const id_apply = 0x3021;
const id_back = 0x3023;
const id_next = 0x3024;
const id_finish = 0x3025;
const id_line = 0x3026;

const WS_POPUP = 0x8000_0000;
const WS_SYSMENU = 0x0008_0000;
const SWP_NOMOVE = 0x02;
const SWP_NOZORDER = 0x04;
const SWP_NOACTIVATE = 0x10;
const WM_NOTIFY = 0x004E;

const max_pages = 32;

const Page = struct {
    /// Guest address of a PROPSHEETPAGE of our own, which is also the HPROPSHEETPAGE.
    address: usize,
    hwnd: usize = 0,
    changed: bool = false,

    fn fields(page: *const Page) *align(1) const PageStruct {
        return @ptrFromInt(trace.addr(page.address));
    }

    fn isWide(page: *const Page) bool {
        return wideMark(page.address).* != 0;
    }

    fn data(page: *const Page) ?[]const u8 {
        const from = page.fields();
        if (from.flags & PSP_DLGINDIRECT != 0) return dialog.templateInMemory(from.template);
        return resource.find(5, from.instance, from.template, page.isWide()); // RT_DIALOG
    }

    fn title(page: *const Page, buf: []u8) []const u8 {
        const from = page.fields();
        if (from.flags & PSP_USETITLE != 0) return textOf(from.instance, from.title, page.isWide(), buf);
        const named = dialog_parser.parseNames(page.data() orelse return "").title;
        return if (named == .string) user32.guestText(x86_memory.hostToGuest(@intFromPtr(named.string.ptr)), true, buf) else "";
    }
};

const Sheet = struct {
    /// 0 for a slot that is free.
    hwnd: usize = 0,
    tab: usize = 0,
    flags: u32 = 0,
    pages: [max_pages]Page = undefined,
    count: usize = 0,
    /// `max_pages` before the first page shows and after the last.
    current: usize = max_pages,
    area: user32.RECT = .{},
    /// What PropertySheet returns for OK.
    result: isize = 1,

    fn isWizard(sheet: *const Sheet) bool {
        return sheet.flags & PSH_ANY_WIZARD != 0;
    }

    fn anyChanged(sheet: *const Sheet) bool {
        for (sheet.pages[0..sheet.count]) |page| if (page.changed) return true;
        return false;
    }

    fn indexOf(sheet: *const Sheet, hwnd: usize) ?usize {
        for (sheet.pages[0..sheet.count], 0..) |page, i| if (hwnd != 0 and page.hwnd == hwnd) return i;
        return null;
    }

    /// The page made from the dialog template with this number.
    fn indexOfTemplate(sheet: *const Sheet, id: usize) ?usize {
        for (sheet.pages[0..sheet.count], 0..) |page, i| if (id != 0 and page.fields().flags & PSP_DLGINDIRECT == 0 and page.fields().template == id) return i;
        return null;
    }
};
var sheets: [4]Sheet = @splat(.{});
var sheets_mutex: runtime.Mutex = .{};

fn sheetOf(hwnd: usize) ?*Sheet {
    if (hwnd == 0) return null;
    for (&sheets) |*sheet| if (sheet.hwnd == hwnd) return sheet;
    return null;
}

/// A free slot, or that of a modeless sheet the program has destroyed.
fn claim() ?*Sheet {
    sheets_mutex.lock();
    defer sheets_mutex.unlock();
    for (&sheets) |*sheet| {
        if (sheet.hwnd == claimed or sheet.hwnd != 0 and user32.findWindowInfo(sheet.hwnd) != null) continue;
        freePages(sheet);
        sheet.* = .{ .hwnd = claimed };
        return sheet;
    }
    return null;
}
const claimed = std.math.maxInt(u32);

fn freePages(sheet: *Sheet) void {
    for (sheet.pages[0..sheet.count]) |page| freePage(page.address);
    sheet.count = 0;
}

/// Whether the texts of a page are wide, in front of its struct.
fn wideMark(address: usize) *align(1) u32 {
    return @ptrFromInt(trace.addr(address - 4));
}

/// A copy of a PROPSHEETPAGE in guest memory; 0 without memory.
fn newPage(source: usize, wide: bool) usize {
    if (source == 0) return 0;
    const size = @as(*align(1) const u32, @ptrFromInt(trace.addr(source))).*;
    if (size < @sizeOf(PageStruct) or size > 1024) return 0;
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(4 + size) orelse return 0);
    @memcpy(memory[4..][0..size], @as([*]const u8, @ptrFromInt(trace.addr(source)))[0..size]);
    const address = x86_memory.hostToGuest(@intFromPtr(memory)) + 4;
    wideMark(address).* = @intFromBool(wide);
    return address;
}

fn freePage(address: usize) void {
    const PSPCB_RELEASE = 1;
    const fields: *align(1) const PageStruct = @ptrFromInt(trace.addr(address));
    if (fields.flags & PSP_USECALLBACK != 0 and fields.callback != 0) _ = com.callGuest(fields.callback, .{ @as(u32, 0), @as(u32, PSPCB_RELEASE), address });
    shared.raw_free(@ptrFromInt(trace.addr(address - 4)));
}

/// Implementation status: Fully implemented
pub fn CreatePropertySheetPageA(lppsp: usize) callconv(w32cc.WINAPI) usize {
    return newPage(lppsp, false);
}

pub fn CreatePropertySheetPageW(lppsp: usize) callconv(w32cc.WINAPI) usize {
    return newPage(lppsp, true);
}

pub fn DestroyPropertySheetPage(hPSPage: usize) callconv(w32cc.WINAPI) i32 {
    if (hPSPage == 0) return 0;
    freePage(hPSPage);
    return 1;
}

/// Shows a property sheet or a wizard. The result is positive for OK or Finish and 0 for
/// Cancel, -1 when there is none, and the window of a modeless one.
/// Implementation status: Partially implemented (see the top of the file)
pub fn PropertySheetA(lppsph: usize) callconv(w32cc.WINAPI) isize {
    return propertySheet(lppsph, false);
}

pub fn PropertySheetW(lppsph: usize) callconv(w32cc.WINAPI) isize {
    return propertySheet(lppsph, true);
}

/// A text, or the string resource with that number.
fn textOf(instance: usize, text: usize, wide: bool, buf: []u8) []const u8 {
    if (text == 0) return "";
    if (text > 0xFFFF) return user32.guestText(text, wide, buf);
    const units = 256;
    const memory = shared.raw_alloc(units * 2) orelse return "";
    defer shared.raw_free(memory);
    const address = x86_memory.hostToGuest(@intFromPtr(memory));
    return if (resource.LoadStringW(instance, @intCast(text), address, units) > 0) user32.guestText(address, true, buf) else "";
}

fn propertySheet(address: usize, wide: bool) isize {
    if (address == 0) return -1;
    const header = @as(*align(1) const Header, @ptrFromInt(trace.addr(address))).*;
    if (trace.enable_tracing) trace.print("COMCTL32: PropertySheet(flags={x}, pages={d})\n", .{ header.flags, header.count });
    const sheet = claim() orelse return -1;
    var modeless = false;
    defer if (!modeless) {
        freePages(sheet);
        sheet.* = .{};
    };
    sheet.flags = header.flags;
    var at: usize = header.pages;
    for (0..@min(header.count, max_pages)) |_| {
        if (at == 0) break;
        const first = @as(*align(1) const u32, @ptrFromInt(trace.addr(at))).*;
        const page = if (header.flags & PSH_PROPSHEETPAGE != 0) newPage(at, wide) else first;
        at += if (header.flags & PSH_PROPSHEETPAGE != 0) first else 4;
        if (page == 0) continue;
        sheet.pages[sheet.count] = .{ .address = page };
        sheet.count += 1;
    }
    if (sheet.count == 0) return -1;

    var start: usize = header.start;
    if (header.flags & PSH_USEPSTARTPAGE != 0) {
        var buf: [2][256]u8 = undefined;
        const name = textOf(header.instance, header.start, wide, &buf[0]);
        start = for (sheet.pages[0..sheet.count], 0..) |*page, i| {
            if (std.mem.eql(u8, page.title(&buf[1]), name)) break i;
        } else 0;
    }
    if (start >= sheet.count) start = 0;

    var caption_buf: [280]u8 = undefined;
    const caption = textOf(header.instance, header.caption, wide, caption_buf[0..256]);
    if (header.flags & PSH_PROPTITLE != 0) {
        const suffix = " Properties";
        @memcpy(caption_buf[caption.len..][0..suffix.len], suffix);
    }
    const title = caption_buf[0 .. caption.len + if (header.flags & PSH_PROPTITLE != 0) " Properties".len else 0];

    var frame_buf: [2048]u8 = undefined;
    const frame = Frame.write(&frame_buf, sheet, title) catch return -1;
    if (header.flags & PSH_MODELESS != 0) {
        const hwnd = dialog.createDialog(header.instance, frame, header.parent, 0, 0, null);
        if (hwnd == 0) return -1;
        modeless = true;
        fill(sheet, hwnd, start, &header);
        return @intCast(hwnd);
    }
    const Opened = struct { sheet: *Sheet, start: usize, header: *const Header };
    return dialog.runHosted(header.instance, frame, header.parent, Opened{ .sheet = sheet, .start = start, .header = &header }, struct {
        fn opened(with: Opened, hwnd: usize) void {
            fill(with.sheet, hwnd, with.start, with.header);
        }
    }.opened, null);
}

/// The template of the dialog around the pages, in dialog units.
const Frame = struct {
    const margin = 4;
    const button = [2]i16{ 50, 14 };

    /// The largest size of a page.
    fn pageSize(sheet: *const Sheet) [2]i16 {
        var size = [2]i16{ 0, 0 };
        for (sheet.pages[0..sheet.count]) |*page| {
            const bytes = page.data() orelse continue;
            const at: usize = if (isExtended(bytes)) 22 else 14;
            if (bytes.len < at + 4) continue;
            for (&size, 0..) |*side, i| side.* = @max(side.*, std.mem.readInt(i16, bytes[at + 2 * i ..][0..2], .little));
        }
        return .{ @min(size[0], 2000), @min(size[1], 2000) };
    }

    fn write(buf: []u8, sheet: *const Sheet, title: []const u8) ![]const u8 {
        var out: std.Io.Writer = .fixed(buf);
        const page = pageSize(sheet);
        const wizard = sheet.isWizard();
        const buttons: []const Button = if (wizard) &.{
            .{ .id = id_back, .text = "< &Back" },
            .{ .id = id_next, .text = "&Next >", .default = true },
            .{ .id = id_finish, .text = "Finish", .hidden = true },
            .{ .id = id_cancel, .text = "Cancel" },
            .{ .id = id_help, .text = "Help", .hidden = sheet.flags & PSH_HASHELP == 0 },
        } else &.{
            .{ .id = id_ok, .text = "OK", .default = true },
            .{ .id = id_cancel, .text = "Cancel" },
            .{ .id = id_apply, .text = "&Apply", .hidden = sheet.flags & PSH_NOAPPLYNOW != 0, .disabled = true },
            .{ .id = id_help, .text = "Help", .hidden = sheet.flags & PSH_HASHELP == 0 },
        };
        const tab_height = 16;
        const width = @max(page[0] + 2 * margin + 4, @as(i16, @intCast(buttons.len)) * (button[0] + margin) + margin);
        try template.begin(&out, .{ width, page[1] + tab_height + button[1] + 3 * margin }, buttons.len + 1, title);
        const SS_ETCHEDHORZ = 0x10;
        const TCS_MULTILINE = 0x200;
        if (wizard) {
            try template.item(&out, user32.WS_VISIBLE | SS_ETCHEDHORZ, .{ 0, page[1] + margin, width, 1 }, id_line, "Static", "");
        } else {
            try template.item(&out, user32.WS_VISIBLE | template.WS_TABSTOP | TCS_MULTILINE, .{ margin, margin, page[0] + 4, page[1] + tab_height }, id_tab, "SysTabControl32", "");
        }
        for (buttons) |b| {
            const shown: u32 = if (b.hidden) 0 else user32.WS_VISIBLE;
            const enabled: u32 = if (b.disabled) template.WS_DISABLED else 0;
            try template.item(&out, template.WS_TABSTOP | shown | enabled | @intFromBool(b.default), .{ 0, 0, button[0], button[1] }, b.id, "Button", b.text);
        }
        return out.buffered();
    }

    const Button = struct { id: u16, text: []const u8, default: bool = false, hidden: bool = false, disabled: bool = false };
};

fn isExtended(data: []const u8) bool {
    return data.len >= 4 and std.mem.readInt(u32, data[0..4], .little) == 0xFFFF_0001;
}

/// Puts the tabs and buttons of a new sheet in their places and shows its first page.
fn fill(sheet: *Sheet, hwnd: usize, start: usize, header: *const Header) void {
    sheet.hwnd = hwnd;
    sheet.tab = user32.childWithId(hwnd, id_tab);
    if (sheet.tab != 0) {
        var pictures: usize = 0;
        for (sheet.pages[0..sheet.count]) |*page| {
            var buf: [256]u8 = undefined;
            message.addTab(sheet.tab, page.title(&buf), addPicture(&pictures, page));
        }
        if (pictures != 0) _ = message.SendMessageA(sheet.tab, 0x1303, 0, @intCast(pictures)); // TCM_SETIMAGELIST
    }
    place(sheet);
    if (header.flags & PSH_USECALLBACK != 0 and header.callback != 0) {
        const PSCB_INITIALIZED = 1;
        _ = com.callGuest(header.callback, .{ hwnd, @as(u32, PSCB_INITIALIZED), @as(u32, 0) });
    }
    if (!turnTo(sheet, start, 1)) log.warn("COMCTL32: the property sheet has no page to show", .{});
}

/// The number of a page's icon in the list of the tabs, -1 for none.
fn addPicture(pictures: *usize, page: *const Page) i32 {
    const from = page.fields();
    const picture = if (from.flags & PSP_USEHICON != 0) from.icon else if (from.flags & PSP_USEICONID != 0) resource.stub_LoadImageW(from.instance, from.icon, 1, 16, 16, 0) else return -1;
    if (pictures.* == 0) pictures.* = controls.ImageList_Create(16, 16, 0, 0, 0);
    return controls.stub_ImageList_ReplaceIcon(pictures.*, -1, picture);
}

fn pixels(width: i32, height: i32) [2]i32 {
    var rect: user32.RECT = .{ .left = 0, .top = 0, .right = width, .bottom = height };
    _ = dialog.stub_MapDialogRect(0, x86_memory.hostToGuest(@intFromPtr(&rect)));
    return .{ rect.right, rect.bottom };
}

fn move(hwnd: usize, x: i32, y: i32, width: i32, height: i32) void {
    _ = window.stub_SetWindowPos(hwnd, 0, x, y, width, height, SWP_NOZORDER | SWP_NOACTIVATE);
}

/// Gives the frame the size the pages need, whatever rows their tabs take.
fn place(sheet: *Sheet) void {
    const gap = 6;
    const page_units = Frame.pageSize(sheet);
    const page = pixels(page_units[0], page_units[1]);
    const button = pixels(Frame.button[0], Frame.button[1]);
    var area: user32.RECT = .{ .left = gap, .top = gap + 1, .right = gap +| page[0], .bottom = gap + 1 +| page[1] };
    const shown = shownButtons(sheet);
    const needed = @as(i32, @intCast(shown.count)) *| (button[0] + gap) -| gap;
    var bottom: i32 = undefined;
    var right: i32 = undefined;
    if (sheet.tab != 0) {
        const around = [2]i32{ @max(page[0] +| 2 * 4, needed), 4096 };
        move(sheet.tab, gap, gap + 1, around[0], around[1]);
        if (shared.raw_alloc(@sizeOf(user32.RECT))) |memory| {
            defer shared.raw_free(memory);
            const rect: *align(1) user32.RECT = @ptrCast(memory);
            rect.* = .{ .left = gap, .top = gap + 1, .right = gap +| around[0], .bottom = gap + 1 +| around[1] };
            _ = message.SendMessageA(sheet.tab, 0x1328, 0, @intCast(x86_memory.hostToGuest(@intFromPtr(memory)))); // TCM_ADJUSTRECT
            area = .{ .left = rect.left, .top = rect.top, .right = rect.right, .bottom = rect.top +| page[1] };
        }
        bottom = area.bottom +| 4;
        right = gap +| around[0];
        move(sheet.tab, gap, gap + 1, around[0], bottom -| (gap + 1));
    } else {
        right = @max(area.right, gap +| needed);
        area.right = right;
        bottom = area.bottom +| gap;
        move(user32.childWithId(sheet.hwnd, id_line), 0, bottom, right +| gap, 2);
        bottom +|= 2;
    }
    sheet.area = area;
    var x = right;
    var left = shown.count;
    while (left > 0) {
        left -= 1;
        const id = shown.ids[left];
        x -|= button[0];
        move(user32.childWithId(sheet.hwnd, id), x, bottom +| gap + 1, button[0], button[1]);
        // Back and Next touch, and Finish is where Next is.
        if (id == id_next) move(user32.childWithId(sheet.hwnd, id_finish), x, bottom +| gap + 1, button[0], button[1]);
        if (id != id_next) x -|= gap;
    }
    const info = user32.snapshotWindowInfo(sheet.hwnd) orelse return;
    const edges = user32.calcFrameAdjustments(@bitCast(info.style), false, @bitCast(info.exstyle));
    _ = window.stub_SetWindowPos(sheet.hwnd, 0, 0, 0, right +| gap +| edges.left +| edges.right, bottom +| gap + 1 +| button[1] +| gap + 1 +| edges.top +| edges.bottom, SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOMOVE);
}

const Shown = struct { ids: [4]u16 = undefined, count: usize = 0 };

/// The buttons from the left; Finish, which takes the place of Next, not among them.
fn shownButtons(sheet: *const Sheet) Shown {
    var shown: Shown = .{};
    const all: []const u16 = if (sheet.isWizard()) &.{ id_back, id_next, id_cancel, id_help } else &.{ id_ok, id_cancel, id_apply, id_help };
    for (all) |id| {
        if (id == id_apply and sheet.flags & PSH_NOAPPLYNOW != 0 or id == id_help and sheet.flags & PSH_HASHELP == 0) continue;
        shown.ids[shown.count] = id;
        shown.count += 1;
    }
    return shown;
}

/// Sends a page a PSHNOTIFY. Its answer, 0 when it leaves the notice alone.
fn tell(sheet: *const Sheet, index: usize, code: i32, param: u32) i32 {
    if (index >= sheet.count or sheet.pages[index].hwnd == 0) return 0;
    const hwnd = sheet.pages[index].hwnd;
    _ = window.stub_SetWindowLongA(hwnd, 0, 0); // DWL_MSGRESULT
    if (message.sendNotice(hwnd, sheet.hwnd, 0, code, &.{param}) == 0) return 0;
    return window.stub_GetWindowLongA(hwnd, 0);
}

/// Creates the dialog of a page, hidden. False when the program or its template refuses.
fn openPage(sheet: *Sheet, index: usize) bool {
    const page = &sheet.pages[index];
    if (page.hwnd != 0) return true;
    const from = page.fields().*;
    const PSPCB_CREATE = 2;
    if (from.flags & PSP_USECALLBACK != 0 and from.callback != 0 and com.callGuest(from.callback, .{ @as(u32, 0), @as(u32, PSPCB_CREATE), page.address }) == 0) return false;
    const bytes = page.data() orelse return false;
    if (bytes.len < 18) return false;
    // In guest memory: a class of the program is looked up by its name there.
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(bytes.len) orelse return false);
    defer shared.raw_free(memory);
    @memcpy(memory[0..bytes.len], bytes);
    const style = memory[if (isExtended(bytes)) 12 else 0..][0..4];
    const dropped = WS_POPUP | user32.WS_CAPTION | WS_SYSMENU | user32.WS_THICKFRAME | user32.WS_VISIBLE | template.WS_DISABLED;
    std.mem.writeInt(u32, style, std.mem.readInt(u32, style, .little) & ~@as(u32, dropped) | w32.WS_CHILD, .little);
    page.hwnd = dialog.createDialog(from.instance, memory[0..bytes.len], sheet.hwnd, from.proc, page.address, null);
    if (page.hwnd == 0) return false;
    const area = sheet.area;
    move(page.hwnd, area.left, area.top, area.right -| area.left, area.bottom -| area.top);
    return true;
}

/// Shows another page. The one that shows may refuse to go, and one that is to show may
/// name another or be passed over, in the direction of `step`.
fn turnTo(sheet: *Sheet, index: usize, step: i2) bool {
    const old = sheet.current;
    if (index >= sheet.count or index == old) return false;
    if (tell(sheet, old, PSN_KILLACTIVE, 0) != 0) {
        selectTab(sheet, old);
        return false;
    }
    var next = index;
    for (0..max_pages) |_| {
        if (openPage(sheet, next)) {
            const answer = tell(sheet, next, PSN_SETACTIVE, 0);
            if (answer == 0) break;
            if (sheet.indexOfTemplate(@as(u32, @bitCast(answer)))) |named| {
                next = named;
                continue;
            }
        }
        next = std.math.add(usize, next, @bitCast(@as(isize, step))) catch next -% @abs(step);
        if (next >= sheet.count) {
            selectTab(sheet, old);
            return false;
        }
    } else return false;
    sheet.current = next;
    selectTab(sheet, next);
    if (old < sheet.count) _ = window.stub_ShowWindow(sheet.pages[old].hwnd, 0);
    const page = &sheet.pages[next];
    _ = window.stub_ShowWindow(page.hwnd, 5); // SW_SHOW
    if (sheet.isWizard()) {
        var buf: [256]u8 = undefined;
        const title = page.title(&buf);
        if (title.len > 0) window.showText(sheet.hwnd, title);
    }
    showHelp(sheet);
    dialog.focusFirst(page.hwnd);
    return true;
}

fn selectTab(sheet: *const Sheet, index: usize) void {
    if (sheet.tab != 0 and index < sheet.count) _ = message.SendMessageA(sheet.tab, 0x130C, index, 0); // TCM_SETCURSEL
}

fn enable(sheet: *const Sheet, id: u16, on: bool) void {
    _ = window.EnableWindow(user32.childWithId(sheet.hwnd, id), @intFromBool(on));
}

fn showHelp(sheet: *const Sheet) void {
    if (sheet.current < sheet.count) enable(sheet, id_help, sheet.pages[sheet.current].fields().flags & PSP_HASHELP != 0);
}

/// Has every page that was opened keep its changes. The first that refuses shows.
fn apply(sheet: *Sheet, closing: bool) bool {
    if (tell(sheet, sheet.current, PSN_KILLACTIVE, 0) != 0) return false;
    for (0..sheet.count) |i| {
        const PSNRET_NOERROR = 0;
        if (tell(sheet, i, PSN_APPLY, @intFromBool(closing)) == PSNRET_NOERROR) continue;
        if (i != sheet.current) _ = turnTo(sheet, i, 1);
        return false;
    }
    for (sheet.pages[0..sheet.count]) |*page| page.changed = false;
    enable(sheet, id_apply, false);
    return true;
}

fn close(sheet: *Sheet, result: isize) void {
    if (sheet.flags & PSH_MODELESS == 0) {
        _ = dialog.EndDialog(sheet.hwnd, result);
    } else sheet.current = max_pages; // PSM_GETCURRENTPAGEHWND tells the program.
}

fn command(sheet: *Sheet, id: usize) void {
    switch (id) {
        id_ok => if (apply(sheet, true)) close(sheet, sheet.result),
        id_apply => if (apply(sheet, false)) {
            _ = tell(sheet, sheet.current, PSN_SETACTIVE, 0);
        },
        id_cancel => {
            if (tell(sheet, sheet.current, PSN_QUERYCANCEL, 0) != 0) return;
            for (0..sheet.count) |i| _ = tell(sheet, i, PSN_RESET, 0);
            close(sheet, 0);
        },
        id_help => _ = tell(sheet, sheet.current, PSN_HELP, 0),
        id_back, id_next => {
            const forward = id == id_next;
            const answer = tell(sheet, sheet.current, if (forward) PSN_WIZNEXT else PSN_WIZBACK, 0);
            if (answer == -1 or !forward and sheet.current == 0) return;
            const beside = if (forward) sheet.current + 1 else sheet.current - 1;
            const to = if (answer != 0) sheet.indexOfTemplate(@as(u32, @bitCast(answer))) orelse return else beside;
            _ = turnTo(sheet, to, if (forward) 1 else -1);
        },
        id_finish => if (tell(sheet, sheet.current, PSN_WIZFINISH, 0) == 0) close(sheet, sheet.result),
        else => {},
    }
}

/// A PSM_* message of a page or the program, or one of the frame's own controls; null when
/// `hwnd` is no property sheet or does not know it.
pub fn handle(hwnd: usize, msg: u32, wParam: usize, lParam: isize) ?isize {
    const sheet = sheetOf(hwnd) orelse return null;
    const param: usize = @as(u32, @truncate(@as(usize, @bitCast(lParam))));
    switch (msg) {
        w32.WM_COMMAND => command(sheet, wParam & 0xFFFF),
        WM_NOTIFY => {
            if (wParam != id_tab) return null;
            const chosen = message.SendMessageA(sheet.tab, 0x130B, 0, 0); // TCM_GETCURSEL
            if (chosen >= 0) _ = turnTo(sheet, @intCast(chosen), if (chosen < sheet.current) -1 else 1);
        },
        0x0465 => { // PSM_SETCURSEL: a handle, or else an index
            const index = for (sheet.pages[0..sheet.count], 0..) |page, i| {
                if (param != 0 and page.address == param) break i;
            } else wParam;
            return @intFromBool(turnTo(sheet, index, 1));
        },
        0x0472 => return @intFromBool(turnTo(sheet, sheet.indexOfTemplate(param) orelse return 0, 1)), // PSM_SETCURSELID
        0x0468, 0x046D => { // PSM_CHANGED, PSM_UNCHANGED
            const index = sheet.indexOf(wParam) orelse return 0;
            sheet.pages[index].changed = msg == 0x0468;
            enable(sheet, id_apply, sheet.anyChanged());
        },
        0x0469 => sheet.result = @max(sheet.result, 2), // PSM_RESTARTWINDOWS: ID_PSRESTARTWINDOWS
        0x046A => sheet.result = 3, // PSM_REBOOTSYSTEM: ID_PSREBOOTSYSTEM
        0x046B => { // PSM_CANCELTOCLOSE
            window.showText(user32.childWithId(hwnd, id_ok), "Close");
            enable(sheet, id_cancel, false);
        },
        0x046C => { // PSM_QUERYSIBLINGS: the first answer that is not 0
            for (sheet.pages[0..sheet.count]) |page| {
                const answer = if (page.hwnd != 0) message.SendMessageA(page.hwnd, msg, wParam, lParam) else 0;
                if (answer != 0) return answer;
            }
        },
        0x046E => return @intFromBool(apply(sheet, false)), // PSM_APPLY
        0x046F, 0x0478 => { // PSM_SETTITLEA, PSM_SETTITLEW
            var buf: [280]u8 = undefined;
            var text = textOf(0, param, msg == 0x0478, buf[0..256]);
            if (wParam & PSH_PROPTITLE != 0) {
                const suffix = " Properties";
                @memcpy(buf[text.len..][0..suffix.len], suffix);
                text = buf[0 .. text.len + suffix.len];
            }
            window.showText(hwnd, text);
        },
        0x0470 => { // PSM_SETWIZBUTTONS: Back, Next, Finish, a disabled Finish
            enable(sheet, id_back, param & 1 != 0);
            enable(sheet, id_next, param & 2 != 0);
            enable(sheet, id_finish, param & 8 == 0);
            showFinish(sheet, param & (4 | 8) != 0);
        },
        0x0471 => command(sheet, switch (wParam) { // PSM_PRESSBUTTON
            0 => id_back,
            1 => id_next,
            2 => id_finish,
            3 => id_ok,
            4 => id_apply,
            5 => id_cancel,
            6 => id_help,
            else => return 0,
        }),
        0x0473, 0x0479 => { // PSM_SETFINISHTEXTA, PSM_SETFINISHTEXTW
            var buf: [256]u8 = undefined;
            const finish = user32.childWithId(hwnd, id_finish);
            if (param != 0) window.showText(finish, user32.guestText(param, msg == 0x0479, &buf));
            enable(sheet, id_finish, true);
            showFinish(sheet, true);
            _ = window.stub_ShowWindow(user32.childWithId(hwnd, id_back), 0);
        },
        0x0474 => return @intCast(sheet.tab), // PSM_GETTABCONTROL
        0x0475 => return dialog.IsDialogMessageA(hwnd, param), // PSM_ISDIALOGMESSAGE
        0x0476 => return if (sheet.current < sheet.count) @intCast(sheet.pages[sheet.current].hwnd) else 0, // PSM_GETCURRENTPAGEHWND
        0x0466 => { // PSM_REMOVEPAGE
            const index = for (sheet.pages[0..sheet.count], 0..) |page, i| {
                if (param != 0 and page.address == param) break i;
            } else wParam;
            removePage(sheet, index);
        },
        0x0467 => return @intFromBool(addPage(sheet, param)), // PSM_ADDPAGE
        else => return null,
    }
    return 0;
}

fn showFinish(sheet: *const Sheet, finish: bool) void {
    const buttons = [2]usize{ user32.childWithId(sheet.hwnd, id_next), user32.childWithId(sheet.hwnd, id_finish) };
    _ = window.stub_ShowWindow(buttons[@intFromBool(!finish)], 0);
    _ = window.stub_ShowWindow(buttons[@intFromBool(finish)], 5);
    _ = dialog.defaultButton(sheet.hwnd, 0x0401, if (finish) id_finish else id_next); // DM_SETDEFID
}

fn addPage(sheet: *Sheet, address: usize) bool {
    if (address == 0 or sheet.count == max_pages) return false;
    const page = &sheet.pages[sheet.count];
    page.* = .{ .address = address };
    sheet.count += 1;
    var buf: [256]u8 = undefined;
    if (sheet.tab != 0) message.addTab(sheet.tab, page.title(&buf), -1);
    return true;
}

fn removePage(sheet: *Sheet, index: usize) void {
    if (index >= sheet.count) return;
    if (index == sheet.current) {
        if (sheet.count == 1 or !turnTo(sheet, if (index + 1 < sheet.count) index + 1 else index - 1, 1)) return;
    }
    const page = sheet.pages[index];
    if (page.hwnd != 0) _ = window.stub_DestroyWindow(page.hwnd);
    freePage(page.address);
    std.mem.copyForwards(Page, sheet.pages[index .. sheet.count - 1], sheet.pages[index + 1 .. sheet.count]);
    sheet.count -= 1;
    if (sheet.current > index) sheet.current -= 1;
    if (sheet.tab != 0) _ = message.SendMessageA(sheet.tab, 0x1308, index, 0); // TCM_DELETEITEM
}

const testing = std.testing;

test "the frame of a sheet is a template with its tabs and buttons" {
    var sheet: Sheet = .{};
    var buf: [2048]u8 = undefined;
    for ([_]struct { u32, []const []const u8 }{
        .{ 0, &.{ "SysTabControl32", "OK", "Cancel", "&Apply", "Help" } },
        .{ PSH_WIZARD, &.{ "< &Back", "&Next >", "Finish", "Cancel", "Help" } },
    }) |case| {
        sheet.flags = case[0];
        const json = (try dialog_parser.parseDialogData(testing.allocator, try Frame.write(&buf, &sheet, "Sound Properties"))).?;
        defer testing.allocator.free(json);
        try testing.expect(std.mem.find(u8, json, "Sound Properties") != null);
        for (case[1]) |text| try testing.expect(std.mem.find(u8, json, text) != null);
    }
    // Apply is not there and Help was not asked for.
    sheet.flags = PSH_NOAPPLYNOW;
    try testing.expectEqualSlices(u16, &.{ id_ok, id_cancel }, shownButtons(&sheet).ids[0..2]);
    try testing.expectEqual(2, shownButtons(&sheet).count);
}
