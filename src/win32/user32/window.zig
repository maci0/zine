const std = @import("std");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");
const dialog = @import("dialog.zig");
const hook = @import("hook.zig");
const user32 = @import("state.zig");
const kernel32 = @import("../kernel32.zig");
const state = @import("../kernel32/state.zig");
const gdi32 = @import("../gdi32.zig");
const renderer = @import("../../gui/renderer.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const menu = @import("menu.zig");
const mdi = @import("mdi.zig");
const toolbar = @import("toolbar.zig");
const combo_ex = @import("combo_ex.zig");
const scroll = @import("scroll.zig");
const spin = @import("spin.zig");
const display = @import("display.zig");
const drawing = @import("../gdi32/drawing.zig");
const region = @import("../gdi32/region.zig");
const shape = @import("../gdi32/shape.zig");
const owner_draw = @import("owner_draw.zig");
const ctl_color = @import("ctl_color.zig");
const kernel32_error = @import("../kernel32/error.zig");

/// ERROR_CLASS_ALREADY_EXISTS
pub const ERROR_CLASS_ALREADY_EXISTS: u32 = 1410;

/// The classes this process registered, with the atom each was handed.
/// A duplicate RegisterClass* of a live name must fail (0 +
/// ERROR_CLASS_ALREADY_EXISTS) instead of returning the same atom as a
/// fresh success, so a guest retry cannot mistake "already there" for "just
/// created" or overwrite the first registration's window procedure. Bounded:
/// once the table is full a new name is handed a free atom and not recorded.
pub const ClassTable = struct {
    const max_classes = 128;
    const first_atom = 0xC000;
    pub const Entry = struct {
        buf: [255]u8 = @splat(0),
        len: usize = 0,
        atom: u16 = 0,
        class: w32.WNDCLASSEXA = .{},
        /// The class menu's resource. The guest's name need not outlive the call.
        menu: ?[]const u8 = null,

        pub fn name(entry: *const Entry) []const u8 {
            return entry.buf[0..entry.len];
        }
    };

    entries: [max_classes]Entry = @splat(.{}),
    count: usize = 0,
    /// Registration is check-then-insert: unguarded, two guest threads
    /// registering at once could both write slot `count` and lose one class.
    mutex: runtime.Mutex = .{},

    fn indexOfLocked(self: *const ClassTable, name: []const u8) ?usize {
        if (name.len == 0) return null;
        for (self.entries[0..self.count], 0..) |*entry, i| {
            if (text_utils.eqlIgnoreCaseName(entry.name(), name)) return i;
        }
        return null;
    }

    fn indexOfAtomLocked(self: *const ClassTable, atom: u16) ?usize {
        for (self.entries[0..self.count], 0..) |*entry, i| {
            if (entry.atom == atom) return i;
        }
        return null;
    }

    /// The class of this name, when registered (case-insensitive by the same
    /// fold module names use, so "MyClass" and "MYCLASS" are one class).
    pub fn find(self: *ClassTable, name: []const u8) ?Entry {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.entries[self.indexOfLocked(name) orelse return null];
    }

    pub fn findAtom(self: *ClassTable, atom: u16) ?Entry {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.entries[self.indexOfAtomLocked(atom) orelse return null];
    }

    /// The atom of the new class; 0 with the last error set when the name is
    /// taken or empty, or the table is full.
    pub fn add(self: *ClassTable, name: []const u8, class: *const w32.WNDCLASSEXA, menu_data: ?[]const u8) u16 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const refusal: u32 = if (self.indexOfLocked(name) != null)
            ERROR_CLASS_ALREADY_EXISTS
        else if (name.len == 0 or name.len > 255)
            87 // ERROR_INVALID_PARAMETER
        else if (self.count == max_classes)
            8 // ERROR_NOT_ENOUGH_MEMORY
        else
            0;
        if (refusal != 0) {
            kernel32_error.SetLastError(refusal);
            return 0;
        }
        // Lowest free atom, not a marching counter: a wrapped u16 counter would
        // re-issue a live class's atom. Freed atoms are reusable.
        var atom: u16 = first_atom;
        while (self.indexOfAtomLocked(atom) != null) atom += 1;
        const entry = &self.entries[self.count];
        entry.* = .{ .len = name.len, .atom = atom, .class = class.*, .menu = menu_data };
        @memcpy(entry.buf[0..name.len], name);
        self.count += 1;
        return atom;
    }

    /// Swap-remove by name (UnregisterClassA). Without this,
    /// Register+Unregister cycles with fresh names would exhaust the table and
    /// later classes would go unrecorded.
    pub fn remove(self: *ClassTable, name: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.removeAtLocked(self.indexOfLocked(name));
    }

    /// Swap-remove by atom (UnregisterClassA with a MAKEINTATOM).
    pub fn removeAtom(self: *ClassTable, atom: u16) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.removeAtLocked(self.indexOfAtomLocked(atom));
    }

    fn removeAtLocked(self: *ClassTable, index: ?usize) bool {
        const i = index orelse return false;
        self.count -= 1;
        self.entries[i] = self.entries[self.count];
        return true;
    }
};

pub var classes: ClassTable = .{};

pub fn SetRect(lprc: *user32.RECT, xLeft: i32, yTop: i32, xRight: i32, yBottom: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetRect\n", .{});
    lprc.left = xLeft;
    lprc.top = yTop;
    lprc.right = xRight;
    lprc.bottom = yBottom;
    return 1;
}

pub fn AdjustWindowRectEx(lpRect: *user32.RECT, dwStyle: u32, bMenu: i32, dwExStyle: u32) callconv(w32cc.WINAPI) i32 {
    const adj = user32.calcFrameAdjustments(dwStyle, bMenu != 0, dwExStyle);
    if (trace.enable_tracing) trace.print("USER32: AdjustWindowRectEx(style={x}, menu={d}, exstyle={x}) -> l={d} t={d} r={d} b={d}\n", .{ dwStyle, bMenu, dwExStyle, adj.left, adj.top, adj.right, adj.bottom });
    lpRect.left -= adj.left;
    lpRect.top -= adj.top;
    lpRect.right += adj.right;
    lpRect.bottom += adj.bottom;
    return 1;
}

pub fn AdjustWindowRect(lpRect: *user32.RECT, dwStyle: u32, bMenu: i32) callconv(w32cc.WINAPI) i32 {
    return AdjustWindowRectEx(lpRect, dwStyle, bMenu, 0);
}

pub fn SystemParametersInfoA(uiAction: u32, uiParam: u32, pvParam: ?*anyopaque, fWinIni: u32) callconv(w32cc.WINAPI) i32 {
    _ = .{ uiParam, fWinIni };
    return systemParametersInfo(uiAction, pvParam, false);
}

pub fn SystemParametersInfoW(uiAction: u32, uiParam: u32, pvParam: ?*anyopaque, fWinIni: u32) callconv(w32cc.WINAPI) i32 {
    _ = .{ uiParam, fWinIni };
    return systemParametersInfo(uiAction, pvParam, true);
}

/// Partially implemented: the two queries below. Another one with a pointer
/// fails rather than leave it unwritten; a plain setting is accepted.
fn systemParametersInfo(action: u32, param: ?*anyopaque, wide: bool) i32 {
    if (trace.enable_tracing) trace.print("USER32: SystemParametersInfo(action={x})\n", .{action});
    const out = param orelse return @intFromBool(action != w32.SPI_GETWORKAREA and action != w32.SPI_GETNONCLIENTMETRICS);
    if (action == w32.SPI_GETWORKAREA) {
        // SM_CXSCREEN, and SM_CYSCREEN without the taskbar (768 - 30).
        @as(*align(1) user32.RECT, @ptrCast(out)).* = .{ .left = 0, .top = 0, .right = 1024, .bottom = 738 };
    } else if (action == w32.SPI_GETNONCLIENTMETRICS) {
        // NONCLIENTMETRICSA and W differ in the 32 characters of each font name.
        const size: usize = if (wide) 500 else @sizeOf(w32.NONCLIENTMETRICSA);
        @memset(@as([*]u8, @ptrCast(out))[0..size], 0);
        const ncm: *align(1) w32.NONCLIENTMETRICSA = @ptrCast(out);
        ncm.cbSize = @intCast(size);
        ncm.iBorderWidth = 1;
        ncm.iScrollWidth = 16;
        ncm.iScrollHeight = 16;
        ncm.iCaptionWidth = 18;
        ncm.iCaptionHeight = 18;
        ncm.lfCaptionFont.lfHeight = -11; // 8pt @ 96dpi
        ncm.lfCaptionFont.lfWeight = 700; // FW_BOLD
    } else {
        kernel32_error.SetLastError(120); // ERROR_CALL_NOT_IMPLEMENTED
        return 0;
    }
    return 1;
}

pub fn GetSystemMetrics(nIndex: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: GetSystemMetrics({d})\n", .{nIndex});
    // Windows 2000 "Windows Standard" at 96 DPI
    return switch (nIndex) {
        0, 16, 78 => 1024, // SM_CXSCREEN, SM_CXFULLSCREEN, SM_CXVIRTUALSCREEN
        1, 79 => 768, // SM_CYSCREEN, SM_CYVIRTUALSCREEN
        17 => 719, // SM_CYFULLSCREEN: the work area without a caption
        2, 3, 9, 10, 20, 21 => 16, // scroll bars: SM_C?VSCROLL, SM_C?HSCROLL and the thumbs
        49, 50 => 16, // SM_CXSMICON, SM_CYSMICON
        4, 15 => 19, // SM_CYCAPTION, SM_CYMENU
        5, 6 => 1, // SM_CXBORDER, SM_CYBORDER
        7, 8 => 3, // SM_CXDLGFRAME, SM_CYDLGFRAME
        11...14 => 32, // SM_CXICON, SM_CYICON, SM_CXCURSOR, SM_CYCURSOR
        19, 75, 80 => 1, // SM_MOUSEPRESENT, SM_MOUSEWHEELPRESENT, SM_CMONITORS
        43 => 3, // SM_CMOUSEBUTTONS
        28, 34 => 112, // SM_CXMIN, SM_CXMINTRACK
        29, 35 => 27, // SM_CYMIN, SM_CYMINTRACK
        30, 31, 54, 55 => 18, // SM_CXSIZE, SM_CYSIZE, SM_CXMENUSIZE, SM_CYMENUSIZE
        32, 33 => 4, // SM_CXFRAME, SM_CYFRAME
        36, 37, 68, 69 => 4, // SM_CXDOUBLECLK, SM_CYDOUBLECLK, SM_CXDRAG, SM_CYDRAG
        38, 39 => 75, // SM_CXICONSPACING, SM_CYICONSPACING
        45, 46 => 2, // SM_CXEDGE, SM_CYEDGE
        47, 57 => 160, // SM_CXMINSPACING, SM_CXMINIMIZED
        48, 58 => 24, // SM_CYMINSPACING, SM_CYMINIMIZED
        51 => 15, // SM_CYSMCAPTION
        52 => 12, // SM_CXSMSIZE
        53 => 14, // SM_CYSMSIZE
        56 => 8, // SM_ARRANGE: ARW_HIDE
        59 => 1036, // SM_CXMAXTRACK
        60 => 780, // SM_CYMAXTRACK
        61 => 1032, // SM_CXMAXIMIZED: the work area with both frames
        62 => 746, // SM_CYMAXIMIZED
        71, 72 => 13, // SM_CXMENUCHECK, SM_CYMENUCHECK
        else => 0,
    };
}

var wide_conv_buf: [1024]u8 = undefined;
/// wideToUtf8 returns a slice into the shared buffer, so the fill and the
/// caller's use must not overlap another guest thread's fill. Callers that
/// hold two results at once (CreateWindowExW class + title) copy out first.
var wide_conv_mutex: runtime.Mutex = .{};

/// Converts a null-terminated UTF-16 string to a UTF-8 slice in wide_conv_buf,
/// decoding surrogate pairs. The buffer holds bytes, so a string longer than
/// its capacity is cut on a code point boundary rather than mid-sequence. The
/// returned slice is valid until the next call.
pub fn wideToUtf8(ptr: usize) []const u8 {
    if (ptr == 0) return "";
    wide_conv_mutex.lock();
    defer wide_conv_mutex.unlock();
    return text_utils.wideToUtf8(trace.c_span_w(ptr), &wide_conv_buf);
}

/// Copy of `wideToUtf8` that stays valid after the next conversion.
pub fn wideToUtf8Copy(ptr: usize, buf: []u8) []const u8 {
    if (ptr == 0) return "";
    wide_conv_mutex.lock();
    defer wide_conv_mutex.unlock();
    const converted = text_utils.wideToUtf8(trace.c_span_w(ptr), &wide_conv_buf);
    // Cut on a code point boundary, as wideToUtf8's own buffer does: a byte cut
    // would leave half an emoji (or half an accented letter) in the caller's
    // class/title buffer.
    const n = text_utils.truncateUtf8(converted, buf.len).len;
    @memcpy(buf[0..n], converted[0..n]);
    return buf[0..n];
}

fn applyWindowSize(dwStyle: u32, dwExStyle: u32, nWidth: i32, nHeight: i32) void {
    var w = nWidth;
    var h = nHeight;

    // CW_USEDEFAULT: Windows uses ~3/4 of the work area (1024x738)
    // This matches what real Win2K does for the first cascaded window
    if (w == w32.CW_USEDEFAULT or w <= 0) w = 768; // ~75% of 1024
    if (h == w32.CW_USEDEFAULT or h <= 0) h = 554; // ~75% of 738

    setWindowSize(w, h, dwStyle, dwExStyle);
    renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
}

/// Records the main window's outer size and the client size its frame leaves.
fn setWindowSize(w: i32, h: i32, dwStyle: u32, dwExStyle: u32) void {
    user32.setWindowWidth(w);
    user32.setWindowHeight(h);
    const adj = user32.calcFrameAdjustments(dwStyle, user32.getWindowHasMenu(), dwExStyle);
    user32.setCurrentClientWidth(@max(1, w - adj.left - adj.right));
    user32.setCurrentClientHeight(@max(1, h - adj.top - adj.bottom));
}

/// Gives the main window the outer size that leaves a client area of this one.
pub fn setClientSize(w: i32, h: i32) void {
    const style = user32.getWindowStyle();
    const exstyle = user32.getWindowExStyle();
    const adj = user32.calcFrameAdjustments(style, user32.getWindowHasMenu(), exstyle);
    setWindowSize(w +| adj.left +| adj.right, h +| adj.top +| adj.bottom, style, exstyle);
}

// Check if an ANSI class name matches a target (case-insensitive)
fn ansiClassEql(class_ptr: usize, target: []const u8) bool {
    if (class_ptr == 0 or class_ptr <= 0xFFFF) return false;
    // Byte-wise ASCII folding misses NFC/NFD pairs and non-ASCII case;
    // the name comparison used for class identity folds code points.
    return text_utils.eqlIgnoreCaseName(trace.c_span(class_ptr), target);
}

/// CreateWindowEx arguments that reach the WndProc as the guest passed them.
/// `mdi` is for a window with a caption in an MDICLIENT window, from `mdi.create`.
pub const GuestCreateArgs = struct { class: usize, name: usize, instance: usize, param: usize, mdi: bool = false };

/// CREATESTRUCT, in memory the guest can address. Freed with `raw_free`.
pub fn newCreateStruct(dwExStyle: u32, dwStyle: u32, x: i32, y: i32, nWidth: i32, nHeight: i32, hWndParent: usize, hMenu: usize, guest: GuestCreateArgs) ?*align(1) [12]u32 {
    const cs: *align(1) [12]u32 = @ptrCast(shared.raw_alloc(48) orelse return null);
    cs.* = .{
        @truncate(guest.param), // lpCreateParams
        @truncate(if (guest.instance != 0) guest.instance else state.main_module_handle),
        @truncate(hMenu),
        @truncate(hWndParent),
        @bitCast(nHeight),
        @bitCast(nWidth),
        @bitCast(y),
        @bitCast(x),
        dwStyle,
        @truncate(guest.name), // lpszName
        @truncate(guest.class), // lpszClass
        dwExStyle,
    };
    return cs;
}

/// WM_NCCREATE and WM_CREATE. False when the window refuses to be created.
pub fn sendCreate(proc: usize, hwnd: usize, create_struct: usize) bool {
    if (proc == 0) return true;
    const lp: isize = @bitCast(create_struct);
    var err_flag: u32 = 0;
    const nc_result = user32.callWndProcSafe(proc, hwnd, 0x0081, 0, lp, &err_flag); // WM_NCCREATE
    if (err_flag != 0) return true;
    if (nc_result == 0) return false;
    // WM_NCCREATE may subclass the window (e.g. Delphi VCL InitWndProc).
    const cur = user32.windowProcOf(hwnd);
    const create_proc = if (cur != 0) cur else proc;
    const result = user32.callWndProcSafe(create_proc, hwnd, 0x0001, 0, lp, &err_flag); // WM_CREATE
    if (err_flag != 0 or result != -1) return true;
    const destroy_cur = user32.windowProcOf(hwnd);
    const destroy_proc = if (destroy_cur != 0) destroy_cur else create_proc;
    sendOwn(destroy_proc, hwnd, w32.WM_DESTROY);
    sendOwn(destroy_proc, hwnd, WM_NCDESTROY);
    return false;
}

/// Class atom of the main window.
pub var main_class: std.atomic.Value(u16) = .init(0);

/// The class a window was created with, unless it is a system one.
pub fn classOf(hwnd: usize) ?ClassTable.Entry {
    const atom = if (hwnd == user32.getGlobalHwnd()) main_class.load(.acquire) else (user32.snapshotWindowInfo(hwnd) orelse return null).class;
    return if (atom == 0) null else classes.findAtom(atom);
}

fn createWindowExInternal(
    dwExStyle: u32,
    class_name: []const u8,
    window_name: []const u8,
    dwStyle: u32,
    x: i32,
    y: i32,
    nWidth: i32,
    nHeight: i32,
    hWndParent: usize,
    hMenu: usize,
    is_child: bool,
    is_edit: bool,
    is_rich_edit: bool,
    guest: GuestCreateArgs,
) usize {
    const class = if (guest.class <= 0xFFFF) classes.findAtom(@intCast(guest.class)) else classes.find(class_name);
    if (class == null and !isSystemClass(class_name)) {
        kernel32_error.SetLastError(1407); // ERROR_CANNOT_FIND_WND_CLASS
        return 0;
    }
    user32.addWindowThread(@import("../kernel32/process.zig").GetCurrentThreadId());
    if (dwExStyle & mdi.WS_EX_MDICHILD != 0 and !guest.mdi and mdi.isClient(hWndParent)) return mdi.create(dwExStyle, class_name, window_name, dwStyle, .{ x, y, nWidth, nHeight }, hWndParent, guest);
    // Secondary top-level windows (e.g. Delphi secondary forms, TPUtilWindow,
    // WAVEMIX callback window) created after the main form exists get their own
    // unique HWND rather than aliasing onto main_hwnd (0x123).
    // The same goes for one next to a dialog that is the main window, and for a control
    // such as a tooltip or the hidden field with which Calculator copies.
    const main_hwnd = user32.getGlobalHwnd();
    // Windows places the window itself, and y is what ShowWindow gets then.
    const default_place = !is_child and x == w32.CW_USEDEFAULT;
    const SW_HIDE = 0;
    const visible = dwStyle & user32.WS_VISIBLE != 0 and !(default_place and y == SW_HIDE);
    const dialog_is_main = dialog.wasDialog(main_hwnd) and user32.findWindowInfo(main_hwnd) != null;
    const is_control = class == null and !std.ascii.eqlIgnoreCase(class_name, "#32770");
    const is_secondary_toplevel = !is_child and if (main_hwnd == 0) is_control and !visible else dialog_is_main or is_control or user32.getMainFormCreated();
    if (!is_child and !is_secondary_toplevel) {
        const is_first_or_main = (user32.getGlobalHwnd() == 0) or !user32.getMainFormCreated();

        if (is_first_or_main) {
            user32.setWindowStyle(if (visible) dwStyle else dwStyle & ~user32.WS_VISIBLE);
            user32.setWindowExStyle(dwExStyle);
            user32.setWindowX(if (default_place) 0 else x);
            user32.setWindowY(if (default_place or y == w32.CW_USEDEFAULT) 0 else y);
            menu.showBar(if (hMenu != 0) hMenu else if (class) |c| menu.loadMenu(c.menu) else 0);
            if (class) |c| {
                user32.setGlobalWndproc(c.class.lpfnWndProc);
                user32.setWndclassBgBrush(c.class.hbrBackground);
                main_class.store(c.atom, .release);
            }
            applyWindowSize(dwStyle, dwExStyle, nWidth, nHeight);
        }

        if (trace.enable_tracing) trace.print("USER32: CreateWindowEx(style={x}, exstyle={x}, {d}x{d}, menu={x}) -> client {d}x{d}\n", .{ dwStyle, dwExStyle, nWidth, nHeight, hMenu, user32.getCurrentClientWidth(), user32.getCurrentClientHeight() });

        if (is_first_or_main) {
            if (window_name.len > 0) {
                user32.setMainWindowTitle(window_name);
                renderer.setTitle(window_name);
            }
            if (user32.getWindowWidth() > 0 and user32.getWindowHeight() > 0) {
                renderer.setWindowPos(user32.getWindowWidth(), user32.getWindowHeight(), user32.getCurrentClientWidth(), user32.getCurrentClientHeight());
            }
            placeScrollBars(0);
            renderer.showWindow((user32.getWindowStyle() & user32.WS_VISIBLE) != 0);
            fillFramebuf(0xFFFFFF);
        }

        if (user32.getGlobalHwnd() == 0x00000123 and !user32.getMainFormCreated()) {
            // Second top-level window = main form
            user32.setMainFormCreated(true);
            // Suppress access violations during Delphi form initialization.
            const k32_err = @import("../kernel32/error.zig");
            k32_err.suppressAccessViolations(true);
            // Show the main form on the web UI immediately
            if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
                renderer.setResolution(
                    @intCast(user32.getCurrentClientWidth()),
                    @intCast(user32.getCurrentClientHeight()),
                );
            }
        }
        user32.setGlobalHwnd(0x00000123);

        const cs = newCreateStruct(dwExStyle, dwStyle, x, y, nWidth, nHeight, hWndParent, hMenu, guest) orelse return 0;
        defer shared.raw_free(@ptrCast(cs));
        const cs_address = x86_memory.hostToGuest(@intFromPtr(cs));
        // The hook may subclass the window: it runs before the WndProc is read.
        const main_proc = user32.getGlobalWndproc();
        if (!hook.allowsCreate(user32.getGlobalHwnd(), cs_address)) return 0;
        const subclassed = user32.getGlobalWndproc() != main_proc;
        // Later top-level windows share the main one's handle, not its class.
        const wndproc = if (is_first_or_main or subclassed or class == null) user32.getGlobalWndproc() else class.?.class.lpfnWndProc;
        if (!sendCreate(wndproc, user32.getGlobalHwnd(), cs_address)) return 0;

        // For the main form, post WM_SIZE and WM_SHOWWINDOW so Delphi
        // lays out controls and triggers painting.
        if (user32.getMainFormCreated()) {
            const msg_mod = @import("message.zig");
            const cw: u16 = @intCast(@as(u32, @bitCast(user32.getCurrentClientWidth())) & 0xFFFF);
            const ch: u16 = @intCast(@as(u32, @bitCast(user32.getCurrentClientHeight())) & 0xFFFF);
            const size_lp: isize = @bitCast(@as(usize, cw) | (@as(usize, ch) << 16));
            _ = msg_mod.PostMessageA(user32.getGlobalHwnd(), 0x0005, 0, size_lp); // WM_SIZE
            _ = msg_mod.PostMessageA(user32.getGlobalHwnd(), 0x0018, 1, 0); // WM_SHOWWINDOW
            user32.repaint();
        } else if (is_first_or_main and (user32.getWindowStyle() & user32.WS_VISIBLE) != 0) sendSize(user32.windowProcOf(user32.getGlobalHwnd()), user32.getGlobalHwnd());

        return user32.getGlobalHwnd();
    }

    // Child window
    const child_hwnd = newChildHwnd();

    if (trace.enable_tracing) trace.print("USER32: CreateWindowEx child(class={s}, name='{s}', style={x}, parent={x}, pos={d},{d},{d},{d}) -> {x}\n", .{ class_name, window_name, dwStyle, hWndParent, x, y, nWidth, nHeight, child_hwnd });

    // Store window info so GetWindowLong works for child windows. Reset
    // first so a slot reused from a destroyed window cannot leak the old
    // window's proc/id/style into the new child (message dispatch would
    // route to a dead proc). One locked section: two guest threads
    // creating children at once must not each reset the other's fields. It
    // ends here: the control setup below takes the lock again and calls the
    // parent's WndProc.
    {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        if (user32.getWindowInfoLocked(child_hwnd)) |info| {
            info.* = .{ .hwnd = child_hwnd };
            info.style = @bitCast(if (visible) dwStyle else dwStyle & ~user32.WS_VISIBLE);
            info.exstyle = @bitCast(dwExStyle);
            info.parent = hWndParent;
            info.ctrl_id = @bitCast(@as(u32, @truncate(hMenu)));
            info.rect = .{ .left = x, .top = y, .right = x +| @max(nWidth, 0), .bottom = y +| @max(nHeight, 0) };
            if (class) |c| {
                info.class = c.atom;
                info.proc = c.class.lpfnWndProc;
            }
            const is_client = class == null and std.ascii.eqlIgnoreCase(class_name, "MDIClient");
            if (is_client or guest.mdi) info.mdi.kind = if (is_client) .client else .child;
            // Its bars appear when they are of use.
            if (is_client) info.style &= ~@as(i32, user32.WS_HSCROLL | user32.WS_VSCROLL);
        }
    }
    if (mdi.isClient(child_hwnd)) mdi.clientCreated(child_hwnd, guest.param);

    // Remember the control's initial text so GetWindowText / WM_GETTEXT read
    // it back (the edit/rich-edit controls use their own buffer instead).
    if (window_name.len > 0) {
        user32.hwnd_texts.set(child_hwnd, window_name);
    }

    {
        const cs = newCreateStruct(dwExStyle, dwStyle, x, y, nWidth, nHeight, hWndParent, hMenu, guest) orelse return 0;
        defer shared.raw_free(@ptrCast(cs));
        const cs_address = x86_memory.hostToGuest(@intFromPtr(cs));
        // A system control handles its own creation; the hook may subclass both.
        if (!hook.allowsCreate(child_hwnd, cs_address) or (class != null and !sendCreate(user32.getWndProc(child_hwnd) orelse 0, child_hwnd, cs_address))) {
            user32.removeWindowInfo(child_hwnd);
            user32.hwnd_texts.remove(child_hwnd);
            return 0;
        }
    }

    const msg_mod = @import("message.zig");
    // The program's own class can be built on one of these.
    var kind_buf: [64]u8 = undefined;
    const kind = msg_mod.copyControlClass(child_hwnd, &kind_buf) orelse class_name;
    const surface = dialog.surfaceOf(child_hwnd);
    const multiline = (dwStyle & w32.ES_MULTILINE) != 0;
    // There is one text editor. A dialog, a form with more fields and a field that is a
    // window of its own have ordinary edit controls.
    const is_field = !is_edit and std.ascii.eqlIgnoreCase(kind, "Edit") or is_edit and (is_secondary_toplevel or dialog.wasDialog(hWndParent) or mdi.isInside(hWndParent) or surface.kind != .window or (!multiline and user32.getEditHwnd() != 0));
    if ((is_edit or is_rich_edit) and !is_field) {
        // Multiline edit control: show native textarea in web UI. RichEdit
        // 1.0/2.0 uses the same text machinery (it is a superset of the edit
        // control) plus the EM_* rich messages.
        if (is_edit) user32.setEditHwnd(child_hwnd) else user32.setRichEditHwnd(child_hwnd);
        user32.edit_text_handle.store(0, .release);
        renderer.showEditControl(dwStyle, is_rich_edit);
        if (nWidth > 0 and nHeight > 0) {
            const at = placeIn(surface.root, child_hwnd);
            renderer.resizeEditControl(at.left, at.top, nWidth, nHeight);
        }
    } else if (kind.len > 0 and kind[0] != '?') {
        // Standard controls (BUTTON/STATIC) and common controls render as
        // native widgets in the web UI / FLTK. For standard controls the
        // command id reported back on click is the CONTROL ID (the hMenu
        // argument of CreateWindowEx), matching real Win32 WM_COMMAND.
        const is_std_control = is_field or isOneOf(kind, &std_controls);
        const is_common_control = isOneOf(kind, &common_controls);
        const is_bar = toolbar.isBarClass(kind);
        if (is_std_control or is_common_control or is_bar) {
            // IDC_STATIC, which several controls can have, names none of them.
            const has_id = is_std_control and hMenu != 0 and hMenu & 0xFFFF != 0xFFFF;
            user32.updateWindowInfo(child_hwnd, .id, if (has_id) frontendIdFor(child_hwnd, hMenu) else @intCast(child_hwnd));
            // Remember the class per-hwnd so SendMessage SB_*/PBM_* dispatch
            // (which share WM_USER numbers) can tell status bars from progress bars.
            msg_mod.setControlClass(child_hwnd, kind);
            foldCombo(child_hwnd);
            if (msg_mod.isStatusBar(child_hwnd)) dockStatusBar(child_hwnd);
            if (is_bar) toolbar.create(child_hwnd, kind);
            defer if (std.ascii.eqlIgnoreCase(kind, "msctls_updown32")) spin.adopt(child_hwnd);
            if (std.ascii.eqlIgnoreCase(kind, "Static")) user32.updateWindowInfo(child_hwnd, .picture, @import("icon.zig").titled(dwStyle, guest.instance, window_name));
            if (user32.snapshotWindowInfo(child_hwnd)) |info| showControl(&info);
            if (is_std_control) ctl_color.ask(child_hwnd);
        }
    }
    // One the program paints can have scroll bars, and hide a control behind it.
    if (!msg_mod.hasControlClass(child_hwnd)) placeControls(child_hwnd) else mdi.layerAround(child_hwnd);

    return child_hwnd;
}

/// What the frontend calls a new control: its id, or its handle when that is no id or
/// another control of the same surface has it.
pub fn frontendIdFor(hwnd: usize, id: usize) i32 {
    const own: i32 = @intCast(hwnd);
    if (id > 0xFFFF) return own;
    const root = dialog.surfaceOf(hwnd).root;
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*other| {
        if (other.id == id and other.hwnd != hwnd and dialog.surfaceOf(other.hwnd).root == root) return own;
    }
    return @intCast(id);
}

pub fn createMdiChild(exstyle: u32, class_name: []const u8, window_name: []const u8, style: u32, place: [4]i32, parent: usize, id: usize, guest: GuestCreateArgs) usize {
    return createWindowExInternal(exstyle, class_name, window_name, style, place[0], place[1], place[2], place[3], parent, id, true, false, false, guest);
}

/// A child window of a system class, for the calls that make one.
pub fn createControl(class: []const u8, style: u32, x: i32, y: i32, w: i32, h: i32, parent: usize, id: usize, instance: usize) usize {
    return createWindowExInternal(0, class, "", style | w32.WS_CHILD, x, y, w, h, parent, id, true, false, false, .{ .class = 0, .name = 0, .instance = instance, .param = 0 });
}

const std_controls = [_][]const u8{ "Button", "Static", "ComboBox", "ListBox", "ScrollBar" };
const common_controls = [_][]const u8{
    "SysTabControl32", "SysListView32",     "msctls_statusbar32", "msctls_progress32", "SysTreeView32",  "SysHeader32",  "msctls_trackbar32",
    "msctls_updown32", "SysDateTimePick32", "SysMonthCal32",      "tooltips_class32",  "tooltips_class", "SysAnimate32", "ComboBoxEx32",
};
/// Those whose windows are controls in the frontends.
pub const control_classes = std_controls ++ [_][]const u8{"Edit"} ++ common_controls;
/// System classes without a widget in the frontends.
const other_system_classes = [_][]const u8{
    "Edit",     "RichEdit",       "RICHEDIT20A",     "RICHEDIT20W", "MDIClient",       "#32770",
    "SysLink",  "ComboLBox",      "NativeFontCtl",   "RichEdit50W", "ToolbarWindow32", "ReBarWindow32",
    "SysPager", "SysIPAddress32", "msctls_hotkey32", "Link Window",
};

/// Those whose procedure a program can call.
pub const classes_with_procedure = control_classes ++ [_][]const u8{
    "RichEdit", "RICHEDIT20A",    "RICHEDIT20W",   "RichEdit50W",     "SysLink",         "NativeFontCtl",
    "SysPager", "SysIPAddress32", "ReBarWindow32", "ToolbarWindow32", "msctls_hotkey32",
};

fn isOneOf(class_name: []const u8, names: []const []const u8) bool {
    for (names) |name| if (std.ascii.eqlIgnoreCase(class_name, name)) return true;
    return false;
}

pub fn isSystemClass(name: []const u8) bool {
    return isOneOf(name, &std_controls) or isOneOf(name, &common_controls) or isOneOf(name, &other_system_classes);
}

// Detect if a wide class name matches an ASCII string (case-insensitive)
fn wideClassEql(class_ptr: usize, target: []const u8) bool {
    if (class_ptr == 0 or class_ptr <= 0xFFFF) return false; // ATOM, not a string
    // Convert to UTF-8 first: the fold compares code points (NFC/NFD included).
    var buf: [512]u8 = undefined;
    const name = text_utils.wideToUtf8(trace.c_span_w(class_ptr), &buf);
    return text_utils.eqlIgnoreCaseName(name, target);
}

const first_child_hwnd: usize = 0x00001000;
var next_child_hwnd: usize = first_child_hwnd;

/// A handle for a part of the control `parent` that the frontend draws with it.
pub fn createInner(parent: usize) usize {
    const hwnd = newChildHwnd();
    user32.window_info_mutex.lock();
    defer user32.window_info_mutex.unlock();
    const info = user32.getWindowInfoLocked(hwnd) orelse return 0;
    info.* = .{ .hwnd = hwnd, .parent = parent, .id = 0xFFFF, .style = @bitCast(w32.WS_CHILD | user32.WS_VISIBLE), .rect = .{} };
    return hwnd;
}

pub fn newChildHwnd() usize {
    return @atomicRmw(usize, &next_child_hwnd, .Add, 1, .monotonic);
}

pub fn CreateWindowExA(
    dwExStyle: u32,
    lpClassName: usize,
    lpWindowName: usize,
    dwStyle: u32,
    x: i32,
    y: i32,
    nWidth: i32,
    nHeight: i32,
    hWndParent: usize,
    hMenu: usize,
    hInstance: usize,
    lpParam: usize,
) callconv(w32cc.WINAPI) usize {
    const is_child = (dwStyle & w32.WS_CHILD) != 0;
    const is_edit = ansiClassEql(lpClassName, "Edit");
    const is_rich_edit = ansiClassEql(lpClassName, "RichEdit20A") or
        ansiClassEql(lpClassName, "RICHEDIT") or
        ansiClassEql(lpClassName, "RichEdit");
    const class_name = if (lpClassName > 0xFFFF) trace.c_span(lpClassName) else "?";
    const window_name = if (lpWindowName > 0xFFFF) trace.c_span(lpWindowName) else "";

    return createWindowExInternal(dwExStyle, class_name, window_name, dwStyle, x, y, nWidth, nHeight, hWndParent, hMenu, is_child, is_edit, is_rich_edit, .{ .class = lpClassName, .name = lpWindowName, .instance = hInstance, .param = lpParam });
}

pub fn CreateWindowExW(
    dwExStyle: u32,
    lpClassName: usize,
    lpWindowName: usize,
    dwStyle: u32,
    x: i32,
    y: i32,
    nWidth: i32,
    nHeight: i32,
    hWndParent: usize,
    hMenu: usize,
    hInstance: usize,
    lpParam: usize,
) callconv(w32cc.WINAPI) usize {
    const is_child = (dwStyle & w32.WS_CHILD) != 0;
    const is_edit = wideClassEql(lpClassName, "Edit");
    const is_rich_edit = wideClassEql(lpClassName, "RichEdit20A") or
        wideClassEql(lpClassName, "RICHEDIT") or
        wideClassEql(lpClassName, "RichEdit");
    var class_buf: [1024]u8 = undefined;
    var name_buf: [1024]u8 = undefined;
    const class_name = if (lpClassName > 0xFFFF) wideToUtf8Copy(lpClassName, &class_buf) else "?";
    const window_name = if (lpWindowName > 0xFFFF) wideToUtf8Copy(lpWindowName, &name_buf) else "";

    return createWindowExInternal(dwExStyle, class_name, window_name, dwStyle, x, y, nWidth, nHeight, hWndParent, hMenu, is_child, is_edit, is_rich_edit, .{ .class = lpClassName, .name = lpWindowName, .instance = hInstance, .param = lpParam });
}

pub fn fillFramebuf(color: u32) void {
    const screen = @import("../gdi32/surface.zig").screenSurface();
    screen.fillRect(0, 0, @intCast(screen.w), @intCast(screen.h), color);
    user32.repaint(); // in the right color
}

pub fn stub_SetWindowTextA(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) i32 {
    return setGuestWindowText("SetWindowTextA", hWnd, lpString, false);
}

pub fn stub_SetWindowTextW(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) i32 {
    return setGuestWindowText("SetWindowTextW", hWnd, lpString, true);
}

/// SetWindowText and WM_SETTEXT: stores the guest string where the matching
/// getters read it back, and shows it. A null string leaves the text alone.
pub fn setGuestWindowText(comptime api: []const u8, hWnd: usize, lpString: usize, wide: bool) i32 {
    if (lpString == 0) return 1;
    const text = user32.dupGuestText(runtime.gpa(), lpString, wide) orelse return 0;
    defer runtime.gpa().free(text);
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "('{s}')\n", .{text});
    showText(hWnd, text);
    return 1;
}

/// `setGuestWindowText` with a host string.
pub fn showText(window: usize, text: []const u8) void {
    const hWnd = combo_ex.textHolder(window);
    if (isEditHwnd(hWnd)) {
        renderer.setEditTextFromSlice(text);
        renderer.setEditText(text);
        return;
    }
    if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
        const framed = mdi.framedTitle(text);
        defer if (framed) |both| runtime.gpa().free(both);
        user32.setMainWindowTitle(framed orelse text);
        renderer.setTitle(framed orelse text);
    } else if (hWnd == dialog.DIALOG_HWND) {
        user32.hwnd_texts.set(hWnd, text);
        renderer.setTitle(text);
    } else {
        user32.hwnd_texts.set(hWnd, text);
        @import("edit.zig").textReplaced(hWnd, false);
        renderer.updateControlText(@import("message.zig").controlIdOf(hWnd), text);
        owner_draw.invalidate(hWnd);
        mdi.retitled(hWnd);
    }
}

/// Whether the calls about "the window" mean the main one, which keeps its
/// state in atomics of its own.
fn isMain(hWnd: usize) bool {
    return hWnd == 0 or hWnd == user32.getGlobalHwnd();
}

fn offsetBy(rect: user32.RECT, dx: i32, dy: i32) user32.RECT {
    var moved = rect;
    _ = stub_OffsetRect(&moved, dx, dy);
    return moved;
}

/// The client area of a window on the screen. A control is all client area here:
/// the frontends draw its border inside.
pub fn clientArea(hWnd: usize) user32.RECT {
    const adj = user32.calcFrameAdjustments(user32.getWindowStyle(), user32.getWindowHasMenu(), user32.getWindowExStyle());
    const main_area = offsetBy(.{ .left = 0, .top = 0, .right = user32.getCurrentClientWidth(), .bottom = user32.getCurrentClientHeight() }, user32.getWindowX() +% adj.left, user32.getWindowY() +% adj.top);
    var area: ?user32.RECT = null;
    var hwnd = hWnd;
    // As many steps as windows: a cycle of parents ends too.
    for (0..user32.MAX_WINDOWS) |_| {
        const info = user32.snapshotWindowInfo(hwnd) orelse break;
        const rect = insetBy(info.rect orelse break, childFrame(&info));
        area = if (area) |a| offsetBy(a, rect.left, rect.top) else rect;
        hwnd = info.parent;
    }
    return offsetBy(area orelse return main_area, main_area.left, main_area.top);
}

const no_frame: user32.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };

/// `rect` without a frame of these widths.
fn insetBy(rect: user32.RECT, frame: user32.RECT) user32.RECT {
    const left, const top = .{ rect.left +| frame.left, rect.top +| frame.top };
    return .{ .left = left, .top = top, .right = @max(rect.right -| frame.right, left), .bottom = @max(rect.bottom -| frame.bottom, top) };
}

/// The place of a window inside another one on the screen, with its frame.
pub fn outerArea(info: *const user32.WindowInfo) user32.RECT {
    const frame = childFrame(info);
    return insetBy(clientArea(info.hwnd), .{ .left = -frame.left, .top = -frame.top, .right = -frame.right, .bottom = -frame.bottom });
}

/// Whether this window inside another one is painted on the canvas, by the program or as
/// an MDICLIENT window.
fn isOwnChild(info: *const user32.WindowInfo) bool {
    if (info.mdi.kind == .client) return true;
    return info.proc != 0 and info.class != 0 and info.parent != 0 and !info.template and
        @as(u32, @bitCast(info.style)) & w32.WS_CHILD != 0 and !@import("message.zig").hasControlClass(info.hwnd);
}

/// Whether a window inside another one shows that the program paints.
pub fn hasPaintingChild() bool {
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*info| if (info.style & WS_VISIBLE != 0 and isOwnChild(info)) return true;
    return false;
}

/// The width of the border of such a window: raised from 3 pixels on, else a line. One
/// with a caption shows it in an MDICLIENT window.
fn lineOf(info: *const user32.WindowInfo) i32 {
    const style: u32 = @bitCast(info.style);
    if (!isOwnChild(info) or (style & user32.WS_CAPTION == user32.WS_CAPTION and info.mdi.kind != .child)) return 0;
    return mdi.borderOf(info) orelse if (style & user32.WS_THICKFRAME != 0) 4 else if (style & user32.WS_DLGFRAME != 0) 3 else if (style & user32.WS_BORDER != 0) 1 else 0;
}

/// The widths of the border and the edge of the client area together.
pub fn edgesOf(info: *const user32.WindowInfo) i32 {
    const style: u32 = @bitCast(info.style);
    const exstyle: u32 = @bitCast(info.exstyle);
    if (!isOwnChild(info) or (style & user32.WS_CAPTION == user32.WS_CAPTION and info.mdi.kind != .child)) return 0;
    if (mdi.borderOf(info)) |border| return border;
    return lineOf(info) + @as(i32, if (exstyle & user32.WS_EX_CLIENTEDGE != 0) 2 else 0) + @intFromBool(exstyle & user32.WS_EX_STATICEDGE != 0);
}

/// How far the edges and the scroll bars of a window the program paints reach into its
/// `rect`.
fn childFrame(info: *const user32.WindowInfo) user32.RECT {
    if (!isOwnChild(info)) return no_frame;
    const edge = edgesOf(info);
    const style: u32 = @bitCast(info.style);
    return .{
        .left = edge,
        .top = edge + mdi.captionHeight(info),
        .right = edge + @as(i32, if (style & user32.WS_VSCROLL != 0) scroll.thickness else 0),
        .bottom = edge + @as(i32, if (style & user32.WS_HSCROLL != 0) scroll.thickness else 0),
    };
}

/// How far the window of a popup dialog reaches past its client area, which is its
/// `rect`. The `rect` of a child has its frame.
fn popupFrame(hWnd: usize) user32.RECT {
    const info = user32.snapshotWindowInfo(hWnd);
    if (info == null or !dialog.isPopup(hWnd)) return no_frame;
    const frame = user32.calcFrameAdjustments(@bitCast(info.?.style), info.?.menu != 0, @bitCast(info.?.exstyle));
    return .{ .left = frame.left, .top = frame.top, .right = frame.right, .bottom = frame.bottom };
}

/// Changes the menu bar of a popup dialog, which keeps its size.
pub fn setDialogMenu(hWnd: usize, hMenu: usize) void {
    const info = user32.snapshotWindowInfo(hWnd) orelse return;
    const frame = popupFrame(hWnd);
    user32.updateWindowInfo(hWnd, .menu, hMenu);
    const rect = info.rect orelse return;
    placeChild(hWnd, rect.left -| frame.left, rect.top -| frame.top, rect.right -| rect.left +| frame.left +| frame.right, rect.bottom -| rect.top +| frame.top +| frame.bottom, 0);
}

/// Shows the scroll bars in the frame of a window where it now is.
pub fn placeScrollBars(hWnd: usize) void {
    if (!renderer.placesControls()) return;
    if (isMain(hWnd)) {
        const style = user32.getWindowStyle();
        const beside: i32 = if (style & user32.WS_VSCROLL != 0) scroll.thickness else 0;
        const below: i32 = if (style & user32.WS_HSCROLL != 0) scroll.thickness else 0;
        renderer.setWindowMargins(beside, below);
        scroll.place(user32.getGlobalHwnd(), .{ .left = 0, .top = 0, .right = user32.getCurrentClientWidth() +| beside, .bottom = user32.getCurrentClientHeight() +| below }, true, false);
        return;
    }
    const info = user32.snapshotWindowInfo(hWnd) orelse return;
    const surface = dialog.surfaceOf(hWnd);
    if (!isOwnChild(&info) or surface.kind == .none) return;
    // The client area and the bars beside it.
    var area = placeIn(surface.root, hWnd);
    const frame = childFrame(&info);
    area.right +|= frame.right - frame.left;
    area.bottom +|= frame.bottom - frame.top;
    scroll.place(hWnd, area, isChildTreeVisible(hWnd, surface.root), surface.kind == .dialog);
}

/// Gives a window scroll bars in its frame or takes them, `bits` of WS_HSCROLL and
/// WS_VSCROLL, which changes its client area.
pub fn setScrollStyle(hWnd: usize, bits: u32, on: bool) void {
    const old = styleOf(hWnd);
    const new = if (on) old | bits else old & ~bits;
    if (new == old) return;
    _ = stub_SetWindowLongA(hWnd, w32.GWL_STYLE, @bitCast(new));
    frameChanged(hWnd);
}

/// Follows a new style: the window keeps its size, and its client area gets what the
/// frame leaves.
fn frameChanged(hWnd: usize) void {
    if (isMain(hWnd)) {
        if (user32.getWindowWidth() <= 0) return;
        const frame = user32.calcFrameAdjustments(user32.getWindowStyle(), user32.getWindowHasMenu(), user32.getWindowExStyle());
        if (user32.getWindowWidth() -| frame.left -| frame.right != user32.getCurrentClientWidth() or
            user32.getWindowHeight() -| frame.top -| frame.bottom != user32.getCurrentClientHeight()) resizeMain(hWnd, user32.getWindowWidth(), user32.getWindowHeight());
        return placeScrollBars(hWnd);
    }
    const info = user32.snapshotWindowInfo(hWnd) orelse return;
    if (!isOwnChild(&info)) return;
    placeScrollBars(hWnd);
    sendChildSize(&info);
    user32.repaint();
}

/// WM_SIZE of a window inside another one.
pub fn sendChildSize(info: *const user32.WindowInfo) void {
    if (info.proc == 0 and info.mdi.kind != .client) return;
    const kind: usize = @as(u32, @bitCast(info.style)) >> 29 & 1 | (@as(u32, @bitCast(info.style)) >> 24 & 1) << 1; // WS_MINIMIZE, WS_MAXIMIZE
    const area = insetBy(info.rect orelse return, childFrame(info));
    const width: u32 = @bitCast(area.right -| area.left);
    const height: u32 = @bitCast(area.bottom -| area.top);
    _ = @import("message.zig").SendMessageA(info.hwnd, w32.WM_SIZE, kind, @as(i32, @bitCast(height << 16 | (width & 0xFFFF))));
}

/// Moves the windows inside `hWnd`, not those inside them.
pub fn moveChildren(hWnd: usize, dx: i32, dy: i32) void {
    const list = WindowList.children(hWnd);
    for (list.items[0..list.len]) |child| {
        const rect = (user32.snapshotWindowInfo(child) orelse continue).rect orelse continue;
        placeChild(child, rect.left +| dx, rect.top +| dy, 0, 0, w32.SWP_NOSIZE);
    }
}

/// Gives a window inside another one a style and a place with it, and tells it.
pub fn reframe(hWnd: usize, style: u32, rect: user32.RECT) void {
    {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        const info = user32.findWindowInfoLocked(hWnd) orelse return;
        info.style = @bitCast(style);
        info.rect = rect;
    }
    mdi.placing(hWnd, rect);
    placeControls(hWnd);
    sendChildSize(&(user32.snapshotWindowInfo(hWnd) orelse return));
    user32.repaint();
}

/// The window whose client area the controls in `hWnd` count from in the frontend.
pub fn surfaceRoot(hWnd: usize) usize {
    return dialog.surfaceOf(hWnd).root;
}

/// The place of `hWnd` in the client area of the window `root` it is inside of.
pub fn placeIn(root: usize, hWnd: usize) user32.RECT {
    const area = clientArea(root);
    return offsetBy(clientArea(hWnd), 0 -% area.left, 0 -% area.top);
}

/// Where the frontend shows a control, null when it does not or knows another
/// control in front by the same id.
pub fn surfaceOfControl(info: *const user32.WindowInfo) ?dialog.Surface {
    if (info.rect == null or !@import("message.zig").hasControlClass(info.hwnd)) return null;
    const surface = dialog.surfaceOf(info.hwnd);
    const front = dialog.frontPopup();
    if (surface.kind == .none or (surface.kind == .window and front != 0 and user32.childWithId(front, info.ctrl_id) != 0)) return null;
    return surface;
}

/// Adds a control to what the frontend shows.
pub fn showControl(info: *const user32.WindowInfo) void {
    const surface = dialog.surfaceOf(info.hwnd);
    if (surface.kind == .none) return;
    var class_buf: [64]u8 = undefined;
    const class = @import("message.zig").copyControlClass(info.hwnd, &class_buf) orelse return;
    const text = user32.hwnd_texts.dupe(runtime.gpa(), info.hwnd);
    defer runtime.gpa().free(text);
    const at = placeIn(surface.root, info.hwnd);
    var style: u32 = @bitCast(info.style);
    if (!isChildTreeVisible(info.hwnd, surface.root) or isCovered(info)) style &= ~user32.WS_VISIBLE;
    renderer.addControl(surface.kind == .dialog, class, @intCast(info.id), at.left, at.top, at.right -| at.left, @max(at.bottom -| at.top, info.list_height), style, @bitCast(info.exstyle), text);
    if (info.font != 0) applyFont(info.hwnd);
    owner_draw.invalidate(info.hwnd);
    @import("date.zig").show(info.hwnd);
}

/// How high a combo box is that shows its entries only when asked.
const combo_height = 22;

fn dropsDown(hwnd: usize) bool {
    return styleOf(hwnd) & 3 >= 2 and @import("message.zig").isCombo(hwnd); // CBS_DROPDOWN, CBS_DROPDOWNLIST
}

/// The height a program gives such a combo box is that of the box with its open list.
pub fn foldCombo(hwnd: usize) void {
    if (!dropsDown(hwnd)) return;
    user32.window_info_mutex.lock();
    defer user32.window_info_mutex.unlock();
    const info = user32.findWindowInfoLocked(hwnd) orelse return;
    const rect = if (info.rect) |*known| known else return;
    fold(info, rect.bottom -| rect.top);
    rect.bottom = rect.top +| combo_height;
}

fn fold(info: *user32.WindowInfo, height: i32) void {
    if (height > combo_height) info.list_height = height;
}

/// Shows a control in the font it was given.
pub fn applyFont(hwnd: usize) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const object = gdi32.copyObject(info.font) orelse gdi32.stockObject(17, 0) orelse return; // DEFAULT_GUI_FONT
    if (object.obj_type != .Font) return;
    const font = object.data.font;
    if (isEditHwnd(hwnd)) renderer.setEditFont(font.key()) else renderer.setControlFont(info.id, font.key(), font.underline, font.strike_out);
}

/// Tells the frontend where a control now is and whether it shows.
pub fn placeControl(info: *const user32.WindowInfo) void {
    if (!renderer.placesControls()) return;
    const surface = surfaceOfControl(info) orelse return;
    const at = placeIn(surface.root, info.hwnd);
    renderer.placeControl(info.id, at.left, at.top, at.right -| at.left, @max(at.bottom -| at.top, info.list_height), isChildTreeVisible(info.hwnd, surface.root) and !isCovered(info));
}

/// Whether a window the program paints hides this control behind it: the frontend
/// shows controls over all that is painted.
fn isCovered(info: *const user32.WindowInfo) bool {
    if (@as(u32, @bitCast(info.style)) & WS_CLIPSIBLINGS == 0) return false;
    const rect = info.rect orelse return false;
    const all = user32.snapshotAllWindowInfo();
    for (all.entries[0..all.count]) |*other| {
        const over = other.rect orelse continue;
        if (other.parent != info.parent or !isInFront(other, info) or other.style & WS_VISIBLE == 0) continue;
        if (over.left <= rect.left and over.top <= rect.top and over.right >= rect.right and over.bottom >= rect.bottom and isOwnChild(other)) return true;
    }
    return false;
}

/// Puts a window in front of its siblings.
pub fn raise(hWnd: usize) void {
    restack(hWnd, 0);
    placeControls(hWnd);
}

/// Puts a window behind its siblings.
pub fn lower(hWnd: usize) void {
    restack(hWnd, 1);
    placeControls(hWnd);
}

/// Whether `a` is in front of its sibling `b`.
pub fn isInFront(a: *const user32.WindowInfo, b: *const user32.WindowInfo) bool {
    return if (a.z != b.z) a.z < b.z else a.hwnd < b.hwnd;
}

/// Moves a child window among its siblings. `after` is the one in front of it, or 0 for
/// the front and 1 for the back.
fn restack(hWnd: usize, after: usize) void {
    user32.window_info_mutex.lock();
    defer user32.window_info_mutex.unlock();
    const info = user32.findWindowInfoLocked(hWnd) orelse return;
    const infos = user32.window_info_table[0..user32.window_info_count];
    const before = if (after > 1) user32.findWindowInfoLocked(after) else null;
    if (before) |front| {
        if (front.parent != info.parent or front == info) return;
        const at = front.*;
        for (infos) |*other| if (other.parent == info.parent and isInFront(&at, other)) {
            other.z +|= 2;
        };
        info.z = at.z +| 1;
        return;
    }
    for (infos) |*other| {
        if (other == info or other.parent != info.parent) continue;
        if (after == 1) info.z = @max(info.z, other.z +| 1) else info.z = @min(info.z, other.z -| 1);
    }
}

/// `placeControl` for `hWnd`, all inside it and what it can hide.
fn placeControls(hWnd: usize) void {
    if (!renderer.placesControls()) return;
    const infos = user32.snapshotAllWindowInfo();
    const beside = for (infos.entries[0..infos.count]) |*info| {
        if (info.hwnd == hWnd) break if (isOwnChild(info)) info.parent else 0;
    } else 0;
    for (infos.entries[0..infos.count]) |*info| {
        if (info.hwnd == hWnd or IsChild(hWnd, info.hwnd) != 0) {
            if (isOwnChild(info)) placeScrollBars(info.hwnd) else placeControl(info);
            @import("message.zig").placed(info.hwnd);
        } else if (beside != 0 and info.parent == beside and @as(u32, @bitCast(info.style)) & WS_CLIPSIBLINGS != 0) placeControl(info);
    }
    mdi.layerAround(hWnd);
}

/// Shows what WS_VISIBLE of `hWnd` now says. A second top-level window takes the
/// place of the main one while it is there.
fn visibilityChanged(hWnd: usize, visible: bool) void {
    const surface = dialog.surfaceOf(hWnd);
    if (isMain(hWnd)) return renderer.showWindow(visible);
    if (surface.root == hWnd and surface.kind == .window) return renderer.showWindow(visible or (user32.getWindowStyle() & user32.WS_VISIBLE) != 0);
    placeControls(hWnd);
}

pub fn stub_GetClientRect(hWnd: usize, lpRect: *align(1) user32.RECT) callconv(w32cc.WINAPI) i32 {
    const area = if (hWnd == desktop_hwnd) desktop else clientArea(hWnd);
    lpRect.* = offsetBy(area, 0 -% area.left, 0 -% area.top);
    if (trace.enable_tracing) trace.print("USER32: GetClientRect({x}) -> {d}x{d}\n", .{ hWnd, lpRect.right, lpRect.bottom });
    return 1;
}

pub fn stub_GetWindowRect(hWnd: usize, lpRect: *align(1) user32.RECT) callconv(w32cc.WINAPI) i32 {
    const has_place = if (user32.snapshotWindowInfo(hWnd)) |info| info.rect != null else false;
    if (has_place) {
        const area = clientArea(hWnd);
        const frame = if (dialog.isPopup(hWnd)) popupFrame(hWnd) else if (user32.snapshotWindowInfo(hWnd)) |info| childFrame(&info) else no_frame;
        lpRect.* = .{ .left = area.left -| frame.left, .top = area.top -| frame.top, .right = area.right +| frame.right, .bottom = area.bottom +| frame.bottom };
    } else lpRect.* = if (hWnd == desktop_hwnd) desktop else .{ .left = user32.getWindowX(), .top = user32.getWindowY(), .right = user32.getWindowX() +% user32.getWindowWidth(), .bottom = user32.getWindowY() +% user32.getWindowHeight() };
    if (trace.enable_tracing) trace.print("USER32: GetWindowRect({x}) -> {any}\n", .{ hWnd, lpRect.* });
    return 1;
}

pub fn stub_DefWindowProcA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defWindowProc(hWnd, Msg, wParam, lParam, false);
}

pub fn DefWindowProcW(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defWindowProc(hWnd, Msg, wParam, lParam, true);
}

/// WM_ERASEBKGND of a dialog. One that is not the main window draws on that one's
/// surface, where it would erase what is there.
pub fn eraseDialog(hWnd: usize, hdc: usize) isize {
    if (!isMain(hWnd)) return 0;
    const fb = drawing.getFramebufferForDc(hdc) orelse return 0;
    fb.fillRect(0, 0, @intCast(fb.w), @intCast(fb.h), display.GetSysColor(15)); // COLOR_3DFACE
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

fn defWindowProc(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) isize {
    // WM_PAINT: call BeginPaint/EndPaint to validate the paint region
    if (Msg == 0x000F) { // WM_PAINT
        _ = stub_BeginPaint(hWnd, 0);
        _ = stub_EndPaint(hWnd, 0);
        ctl_color.ask(hWnd);
        return 0;
    }
    if (ctl_color.defWindowProc(Msg, wParam)) |brush| return brush;

    // WM_ERASEBKGND: fill the client area with the class's hbrBackground
    if (Msg == 0x0014) { // WM_ERASEBKGND
        // Dialogs and controls draw on the main window's surface: one would erase that.
        const info = user32.snapshotWindowInfo(hWnd);
        const background = if (isMain(hWnd))
            user32.getWndclassBgBrush()
        else if (info != null and isOwnChild(&info.?))
            (if (classOf(hWnd)) |entry| entry.class.hbrBackground else 0)
        else
            return 0;
        // Without a class brush the application erases the window itself.
        const brush = display.brushOf(background) orelse return 0;
        const fb = drawing.getFramebufferForDc(wParam) orelse return 0;
        shape.fillRect(wParam, .{ .right = std.math.lossyCast(i32, fb.w), .bottom = std.math.lossyCast(i32, fb.h) }, &brush);
        return 1;
    }

    if (@import("message.zig").asksContextMenu(hWnd, Msg, wParam, lParam)) return 0;
    if (mdi.defWindowProc(hWnd, Msg, wParam, lParam)) |answer| return answer;

    return switch (Msg) {
        0x0081 => 1, // WM_NCCREATE: must return TRUE to continue creation
        0x0001 => 0, // WM_CREATE: 0 = continue, -1 = fail
        0x0082 => 0, // WM_NCDESTROY
        0x000C => setGuestWindowText("WM_SETTEXT", hWnd, @bitCast(lParam), wide), // WM_SETTEXT
        0x000D => if (lParam == 0 or wParam == 0) 0 else @import("message.zig").getWindowText(hWnd, @bitCast(lParam), std.math.lossyCast(i32, wParam), wide), // WM_GETTEXT
        0x000E => @import("message.zig").getWindowText(hWnd, 0, 0, wide), // WM_GETTEXTLENGTH
        0x0020 => @import("cursor.zig").defWindowProc(hWnd, wParam, lParam), // WM_SETCURSOR
        0x0084 => 1, // WM_NCHITTEST: HTCLIENT
        0x0112 => blk: { // WM_SYSCOMMAND: SC_CLOSE closes the window
            if (wParam & 0xFFF0 == 0xF060) _ = @import("message.zig").SendMessageA(hWnd, w32.WM_CLOSE, 0, 0);
            break :blk 0;
        },
        0x0010 => blk: { // WM_CLOSE: destroy the window (→ WM_DESTROY → PostQuitMessage)
            _ = stub_DestroyWindow(hWnd);
            break :blk 0;
        },
        w32.WM_ACTIVATE => blk: { // The focus goes to the window, unless one inside it has it.
            if (wParam & 0xFFFF != 0 and user32.getFocusedHwnd() == 0 and !dialog.wasDialog(hWnd)) _ = stub_SetFocus(hWnd);
            break :blk 0;
        },
        else => 0,
    };
}

/// Reads, or replaces and returns, the four bytes at `index` of the memory a
/// window has beyond its own (cbWndExtra; DWL_* of a dialog).
fn windowExtra(hWnd: usize, index: i32, new: ?i32) i32 {
    const size: i32 = if (dialog.wasDialog(hWnd)) dialog.DLGWINDOWEXTRA else if (classOf(hWnd)) |c| c.class.cbWndExtra else 0;
    user32.window_info_mutex.lock();
    defer user32.window_info_mutex.unlock();
    const info = if (index + 4 <= @min(size, @sizeOf(@FieldType(user32.WindowInfo, "extra")))) user32.getWindowInfoLocked(hWnd) else null;
    const slot: *align(1) i32 = @ptrCast(&(info orelse {
        kernel32_error.SetLastError(1413); // ERROR_INVALID_INDEX
        return 0;
    }).extra[@intCast(index)]);
    defer if (new) |value| {
        slot.* = value;
    };
    return slot.*;
}

pub fn stub_GetWindowLongA(hWnd: usize, nIndex: i32) callconv(w32cc.WINAPI) i32 {
    return getWindowLong(hWnd, nIndex, false);
}

pub fn GetWindowLongW(hWnd: usize, nIndex: i32) callconv(w32cc.WINAPI) i32 {
    return getWindowLong(hWnd, nIndex, true);
}

/// The procedure of a system control that the program has not subclassed, or 0.
fn controlProcOf(hWnd: usize, wide: bool) u32 {
    var buf: [64]u8 = undefined;
    return @import("class.zig").systemProc(@import("message.zig").copyControlClass(hWnd, &buf) orelse return 0, wide);
}

fn getWindowLong(hWnd: usize, nIndex: i32, wide: bool) i32 {
    const is_main = isMain(hWnd);
    var result: i32 = 0;

    if (nIndex >= 0) return windowExtra(hWnd, nIndex, null);
    if (user32.snapshotWindowInfo(hWnd)) |info| {
        result = switch (nIndex) {
            w32.GWL_STYLE => if (is_main) @bitCast(user32.getWindowStyle()) else info.style,
            w32.GWL_EXSTYLE => if (is_main) @bitCast(user32.getWindowExStyle()) else info.exstyle,
            w32.GWL_WNDPROC => @bitCast(@as(u32, @truncate(info.proc))),
            w32.GWL_USERDATA => info.userdata,
            w32.GWL_ID => info.ctrl_id,
            w32.GWL_HINSTANCE => @bitCast(@as(u32, @truncate(state.main_module_handle))),
            -8 => @bitCast(@as(u32, @truncate(info.parent))), // GWL_HWNDPARENT
            else => 0,
        };
    } else {
        result = switch (nIndex) {
            w32.GWL_STYLE => if (is_main) @bitCast(user32.getWindowStyle()) else 0,
            w32.GWL_EXSTYLE => if (is_main) @bitCast(user32.getWindowExStyle()) else 0,
            w32.GWL_HINSTANCE => @bitCast(@as(u32, @truncate(state.main_module_handle))),
            else => 0,
        };
    }

    // Fallback for main window WndProc if not in info table
    if (nIndex == w32.GWL_WNDPROC and result == 0 and is_main) {
        result = @bitCast(@as(u32, @truncate(user32.getGlobalWndproc())));
    }
    if (nIndex == w32.GWL_WNDPROC and result == 0) result = @bitCast(controlProcOf(hWnd, wide));

    if (trace.enable_tracing) trace.print("USER32: GetWindowLongA(hwnd={x}, index={d}) -> {x}\n", .{ hWnd, nIndex, @as(u32, @bitCast(result)) });
    return result;
}

pub fn stub_SetWindowLongA(hWnd: usize, nIndex: i32, dwNewLong: i32) callconv(w32cc.WINAPI) i32 {
    return setWindowLong(hWnd, nIndex, dwNewLong, false);
}

pub fn SetWindowLongW(hWnd: usize, nIndex: i32, dwNewLong: i32) callconv(w32cc.WINAPI) i32 {
    return setWindowLong(hWnd, nIndex, dwNewLong, true);
}

fn setWindowLong(hWnd: usize, nIndex: i32, dwNewLong: i32, wide: bool) i32 {
    if (hWnd == 0) return kernel32_error.fail(1400); // ERROR_INVALID_WINDOW_HANDLE
    if (nIndex >= 0) return windowExtra(hWnd, nIndex, dwNewLong);
    const old = getWindowLong(hWnd, nIndex, wide);
    const is_main = isMain(hWnd);
    var return_value = old;

    // The entry is re-resolved under `window_info_mutex` for each store:
    // a pointer taken here could be moved by a concurrent swap-remove
    // before the store lands. The WNDPROC arm additionally has to keep
    // `original_proc` consistent with `proc` in one critical section.
    switch (nIndex) {
        w32.GWL_STYLE => {
            user32.updateWindowInfo(hWnd, .style, dwNewLong);
            if (is_main) user32.setWindowStyle(@bitCast(dwNewLong));
            if (((old ^ dwNewLong) & WS_VISIBLE) != 0) visibilityChanged(hWnd, (dwNewLong & WS_VISIBLE) != 0);
            // The styles of the class.
            if (!is_main and (old ^ dwNewLong) & 0xFFFF != 0) {
                renderer.setControlStyle(@import("message.zig").controlIdOf(hWnd), @bitCast(dwNewLong));
                if ((old ^ dwNewLong) & 3 != 0) @import("message.zig").viewChanged(hWnd);
            }
        },
        w32.GWL_EXSTYLE => {
            user32.updateWindowInfo(hWnd, .exstyle, dwNewLong);
            if (is_main) user32.setWindowExStyle(@bitCast(dwNewLong));
        },
        w32.GWL_USERDATA => user32.updateWindowInfo(hWnd, .userdata, dwNewLong),
        w32.GWL_ID => user32.updateWindowInfo(hWnd, .ctrl_id, dwNewLong),
        w32.GWL_WNDPROC => {
            if (dwNewLong != 0) {
                const old_u: u32 = @bitCast(old);
                // A control that gets its own procedure back is no longer subclassed.
                const own = [2]u32{ controlProcOf(hWnd, false), controlProcOf(hWnd, true) };
                const new_proc = if (std.mem.findScalar(u32, &own, @bitCast(dwNewLong)) != null) 0 else @as(usize, @bitCast(@as(isize, dwNewLong)));
                user32.window_info_mutex.lock();
                defer user32.window_info_mutex.unlock();
                if (user32.getWindowInfoLocked(hWnd)) |info| {
                    // Track the original (non-trampoline) WndProc for this window.
                    // Delphi's MakeObjectInstance creates x86 trampolines via VirtualAlloc
                    // (addresses >= 0x20000000). When SetWindowLong replaces one trampoline
                    // with another, Delphi stores the return value in object fields and later
                    // dereferences it as a Delphi object. Returning the original class WndProc
                    // (a code address in the PE image) prevents this corruption.
                    if (old_u != 0 and old_u < 0x20000000 and info.original_proc == 0) {
                        info.original_proc = old_u;
                    }
                    if (old_u >= 0x20000000 and info.original_proc != 0) {
                        return_value = @bitCast(info.original_proc);
                    }
                    info.proc = new_proc;
                    if (is_main) user32.setGlobalWndproc(new_proc);
                }
            }
        },
        else => {},
    }

    if (trace.enable_tracing) trace.print("USER32: SetWindowLongA(hwnd={x}, index={d}, val={x}) -> old={x}\n", .{ hWnd, nIndex, @as(u32, @bitCast(dwNewLong)), @as(u32, @bitCast(return_value)) });
    return return_value;
}

pub fn stub_SetWindowPos(hWnd: usize, hWndInsertAfter: usize, X: i32, Y: i32, cx: i32, cy: i32, uFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: SetWindowPos(hwnd={x}, cx={d}, cy={d}, flags={x})\n", .{ hWnd, cx, cy, uFlags });
    const SWP_NOZORDER = 0x0004;
    const SWP_FRAMECHANGED = 0x0020;

    const is_main_window = isMain(hWnd);
    if (is_main_window and (uFlags & (SWP_SHOWWINDOW | SWP_HIDEWINDOW)) != 0) _ = setStyleBit(hWnd, user32.WS_VISIBLE, (uFlags & SWP_SHOWWINDOW) != 0);
    if (is_main_window and (uFlags & SWP_NOMOVE) == 0) {
        user32.setWindowX(X);
        user32.setWindowY(Y);
    }

    if (is_main_window and (uFlags & w32.SWP_NOSIZE) == 0 and cx > 0 and cy > 0) {
        // Calculator fits its window to the controls in every WM_SIZE.
        if (in_size.load(.acquire) and cx == user32.getWindowWidth() and cy == user32.getWindowHeight()) return 1;
        resizeMain(hWnd, cx, cy);
    } else if (!is_main_window) {
        const SWP_NOACTIVATE = 0x0010;
        if ((uFlags & SWP_NOZORDER) == 0) restack(hWnd, hWndInsertAfter);
        placeChild(hWnd, X, Y, cx, cy, uFlags);
        if (uFlags & (SWP_NOACTIVATE | SWP_NOZORDER | SWP_HIDEWINDOW) == 0 and hWndInsertAfter == 0) mdi.raised(hWnd);
        // Child window: if it's the edit/rich-edit control, resize it in the renderer
        if ((hWnd == user32.getEditHwnd() or hWnd == user32.getRichEditHwnd()) and cx > 0 and cy > 0) {
            if (trace.enable_tracing) trace.print("  -> edit control resize to {d}x{d} at ({d},{d})\n", .{ cx, cy, X, Y });
            renderer.resizeEditControl(X, Y, cx, cy);
        }
    }
    if ((uFlags & SWP_FRAMECHANGED) != 0) frameChanged(hWnd);

    return 1;
}

/// Gives the main window an outer size and sends WM_SIZE at once: Delphi's VCL
/// reads the new client area before its next SetWindowPos.
fn resizeMain(hWnd: usize, cx: i32, cy: i32) void {
    setWindowSize(cx, cy, user32.getWindowStyle(), user32.getWindowExStyle());
    const cw = user32.getCurrentClientWidth();
    const ch = user32.getCurrentClientHeight();
    if (trace.enable_tracing) trace.print("  -> client {d}x{d}\n", .{ cw, ch });
    renderer.setResolution(@intCast(cw), @intCast(ch));
    renderer.setWindowPos(cx, cy, cw, ch);
    placeScrollBars(hWnd);
    const wndproc = user32.windowProcOf(hWnd);
    if (wndproc != 0) sendSize(wndproc, hWnd) else user32.postGenericMessage(w32.WM_SIZE, w32.SIZE_RESTORED, clientSizeParam());
}

/// A menu bar that appears or goes takes its row from the client area; the
/// window keeps its size.
pub fn menuBarChanged(hWnd: usize) void {
    if (user32.snapshotWindowInfo(hWnd) != null) resizeMain(hWnd, user32.getWindowWidth(), user32.getWindowHeight());
}

/// Whether the main window is handling a WM_SIZE.
var in_size: std.atomic.Value(bool) = .init(false);

/// The client size of the main window as WM_SIZE has it.
fn clientSizeParam() isize {
    const cw: u16 = @truncate(@as(u32, @bitCast(user32.getCurrentClientWidth())));
    const ch: u16 = @truncate(@as(u32, @bitCast(user32.getCurrentClientHeight())));
    return @as(i32, @bitCast(@as(u32, ch) << 16 | cw));
}

/// WM_SIZE of the main window.
fn sendSize(proc: usize, hWnd: usize) void {
    var err: u32 = 0;
    const nested = in_size.swap(true, .acq_rel);
    defer in_size.store(nested, .release);
    _ = user32.callWndProcSafe(proc, hWnd, w32.WM_SIZE, w32.SIZE_RESTORED, clientSizeParam(), &err);
}

const SWP_NOMOVE: u32 = 0x0002;
const SWP_SHOWWINDOW: u32 = 0x0040;
const SWP_HIDEWINDOW: u32 = 0x0080;
const WS_VISIBLE: i32 = 0x10000000;
const WS_CLIPSIBLINGS: u32 = 0x0400_0000;

/// A status bar takes the lowest rows of its parent, whatever place it is given.
pub fn dockStatusBar(hWnd: usize) void {
    const height = 20; // as the frontends draw it
    const parent = clientArea((user32.snapshotWindowInfo(hWnd) orelse return).parent);
    const bottom = parent.bottom -| parent.top;
    user32.updateWindowInfo(hWnd, .rect, .{ .left = 0, .top = bottom -| height, .right = parent.right -| parent.left, .bottom = bottom });
}

/// Moves a window inside its parent. One with a procedure hears of a new size.
fn placeChild(hWnd: usize, x: i32, y: i32, cx: i32, cy: i32, flags: u32) void {
    defer if (@import("message.zig").isStatusBar(hWnd)) dockStatusBar(hWnd);
    defer {
        toolbar.dock(hWnd);
        if ((flags & (SWP_SHOWWINDOW | SWP_HIDEWINDOW)) != 0) visibilityChanged(hWnd, (flags & SWP_SHOWWINDOW) != 0) else placeControls(hWnd);
    }
    const is_popup = dialog.isPopup(hWnd);
    const frame = popupFrame(hWnd);
    const drops = dropsDown(hWnd);
    const paints = if (user32.snapshotWindowInfo(hWnd)) |info| !is_popup and isOwnChild(&info) else false;
    const placed, const width, const height = blk: {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        const info = user32.findWindowInfoLocked(hWnd) orelse return;
        if ((flags & SWP_SHOWWINDOW) != 0) info.style |= WS_VISIBLE;
        if ((flags & SWP_HIDEWINDOW) != 0) info.style &= ~WS_VISIBLE;
        const old = info.rect orelse return;
        const left, const top = if ((flags & SWP_NOMOVE) != 0) .{ old.left, old.top } else .{ x +| frame.left, y +| frame.top };
        const sized = (flags & w32.SWP_NOSIZE) == 0;
        if (drops and sized) fold(info, cy);
        const width = if (sized) @max(cx -| frame.left -| frame.right, 0) else old.right - old.left;
        const height = if (sized and !drops) @max(cy -| frame.top -| frame.bottom, 0) else old.bottom - old.top;
        info.rect = .{ .left = left, .top = top, .right = left +| width, .bottom = top +| height };
        if (info.parent == 0 and !is_popup and width > 0 and height > 0) {
            if ((flags & SWP_SHOWWINDOW) != 0 or ((info.style & WS_VISIBLE) != 0 and user32.getActiveFormHwnd() == hWnd)) {
                user32.setActiveFormHwnd(hWnd);
                renderer.setResolution(@intCast(width), @intCast(height));
                user32.repaint();
            } else if ((flags & SWP_HIDEWINDOW) != 0 and user32.getActiveFormHwnd() == hWnd) {
                user32.setActiveFormHwnd(0);
                if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
                    renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
                }
                user32.repaint();
            }
        }
        const kept = width == old.right - old.left and height == old.bottom - old.top;
        // What the program drew does not move along.
        if (paints and !(kept and left == old.left and top == old.top) and info.style & WS_VISIBLE != 0) user32.repaint();
        if (kept) return;
        break :blk .{ info.*, width, height };
    };
    if (is_popup) dialog.popupResized(hWnd, width, height);
    owner_draw.invalidate(hWnd);
    sendChildSize(&placed);
}

pub fn stub_MoveWindow(hWnd: usize, X: i32, Y: i32, nWidth: i32, nHeight: i32, bRepaint: i32) callconv(w32cc.WINAPI) i32 {
    _ = bRepaint;
    return stub_SetWindowPos(hWnd, 0, X, Y, nWidth, nHeight, 0);
}

pub fn stub_ShowWindow(hWnd: usize, nCmdShow: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: ShowWindow(hwnd={x}, nCmdShow={d})\n", .{ hWnd, nCmdShow });
    if (hWnd == 0) return 0; // A control the program looked for in vain.
    if (mdi.show(hWnd, nCmdShow)) |was_shown| return was_shown;

    if (!isMain(hWnd)) {
        var top_w: i32 = 0;
        var top_h: i32 = 0;
        var is_top = false;
        user32.window_info_mutex.lock();
        if (user32.findWindowInfoLocked(hWnd)) |info| {
            if (info.parent == 0 and !dialog.isPopup(hWnd)) {
                is_top = true;
                if (info.rect) |r| {
                    top_w = r.right -| r.left;
                    top_h = r.bottom -| r.top;
                }
            }
        }
        user32.window_info_mutex.unlock();
        if (is_top) {
            if (nCmdShow != 0 and top_w > 0 and top_h > 0) {
                user32.setActiveFormHwnd(hWnd);
                renderer.setResolution(@intCast(top_w), @intCast(top_h));
            } else if (nCmdShow == 0 and user32.getActiveFormHwnd() == hWnd) {
                user32.setActiveFormHwnd(0);
                if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
                    renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
                }
            }
        }
        user32.repaint();
    }

    // When showing (not hiding), trigger a paint cycle and dispatch
    // WM_SHOWWINDOW and WM_SIZE so Delphi lays out controls
    if (nCmdShow != 0 and isMain(hWnd)) {
        user32.repaint();
        // Dispatch WM_SHOWWINDOW(TRUE) to the WndProc
        const wndproc_addr = user32.windowProcOf(hWnd);
        if (wndproc_addr != 0) {
            var err: u32 = 0;
            _ = user32.callWndProcSafe(wndproc_addr, hWnd, 0x0018, 1, 0, &err); // WM_SHOWWINDOW
            if (styleOf(hWnd) & user32.WS_VISIBLE == 0) sendSize(wndproc_addr, hWnd);
        }
    }
    return @intFromBool(setStyleBit(hWnd, user32.WS_VISIBLE, nCmdShow != 0));
}

/// Sets or clears a style bit and returns whether it was set.
pub fn setStyleBit(hWnd: usize, bit: u32, on: bool) bool {
    const old = styleOf(hWnd);
    const new = if (on) old | bit else old & ~bit;
    if (new != old) _ = stub_SetWindowLongA(hWnd, w32.GWL_STYLE, @bitCast(new));
    return (old & bit) != 0;
}

/// Style bits of a window, 0 for one that is unknown.
pub fn styleOf(hWnd: usize) u32 {
    if (isMain(hWnd)) return user32.getWindowStyle();
    return if (user32.snapshotWindowInfo(hWnd)) |info| @bitCast(info.style) else 0;
}

/// Where WM_DESTROY goes: the window's own procedure, else the class-wide one for
/// the main window. That one would take the end of a system control that is not
/// subclassed for its own and post WM_QUIT.
fn destroyProcOf(hwnd: usize) usize {
    return user32.getWndProc(hwnd) orelse if (isMain(hwnd)) user32.getGlobalWndproc() else 0;
}

const WM_NCDESTROY: u32 = 0x0082;

fn sendOwn(proc: usize, hwnd: usize, message: u32) void {
    if (proc == 0) return;
    var err: u32 = 0;
    _ = user32.callWndProcSafe(proc, hwnd, message, 0, 0, &err);
}

pub fn stub_DestroyWindow(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: DestroyWindow(0x{X})\n", .{hWnd});
    if (!hook.allows(hook.HCBT_DESTROYWND, hWnd, 0)) return 0;
    const going = user32.snapshotWindowInfo(hWnd);
    if (going) |*info| mdi.leaving(info);
    @import("clipboard.zig").leaving(hWnd);
    defer if (going) |*info| mdi.left(info);
    const had_focus = dialog.wasDialog(hWnd) and (user32.getFocusedHwnd() == hWnd or IsChild(hWnd, user32.getFocusedHwnd()) != 0);
    // Send WM_DESTROY to WndProc so the app calls PostQuitMessage
    sendOwn(destroyProcOf(hWnd), hWnd, w32.WM_DESTROY);
    if (user32.getActiveFormHwnd() == hWnd) {
        user32.setActiveFormHwnd(0);
        if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
            renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
        }
        user32.repaint();
    }
    // Release the per-window registry entries so create/destroy cycles don't
    // exhaust the fixed tables. Descendants first (in any order, as every slot
    // is dropped): a parent destroy must not leave children pinned in the
    // 128-slot tables with their timers armed, or dialog controls that can
    // never be reached again exhaust both.
    var doomed: [128]usize = undefined;
    var doomed_count: usize = 0;
    doomed[doomed_count] = hWnd;
    doomed_count += 1;
    const destroy_infos = user32.snapshotAllWindowInfo();
    var scan: usize = 0;
    while (scan < doomed_count) : (scan += 1) {
        const parent = doomed[scan];
        for (destroy_infos.entries[0..destroy_infos.count]) |*entry| {
            if (entry.parent == parent and doomed_count < doomed.len) {
                var seen = false;
                for (doomed[0..doomed_count]) |d| if (d == entry.hwnd) {
                    seen = true;
                };
                if (!seen) {
                    doomed[doomed_count] = entry.hwnd;
                    doomed_count += 1;
                }
            }
        }
    }
    // The descendants with a procedure of their own hear of it too, and every
    // window ends with WM_NCDESTROY, the last below first: MFC lets go of the
    // handle there.
    for (doomed[1..doomed_count]) |dead| sendOwn(user32.getWndProc(dead) orelse 0, dead, w32.WM_DESTROY);
    var last = doomed_count;
    while (last > 1) {
        last -= 1;
        sendOwn(user32.getWndProc(doomed[last]) orelse 0, doomed[last], WM_NCDESTROY);
    }
    sendOwn(destroyProcOf(hWnd), hWnd, WM_NCDESTROY);
    if (renderer.placesControls()) for (doomed[0..doomed_count]) |dead| {
        const info = user32.snapshotWindowInfo(dead) orelse continue;
        if (info.id != 0xFFFF and surfaceOfControl(&info) != null) renderer.removeControl(info.id);
    };
    for (doomed[0..doomed_count]) |dead| {
        if (user32.snapshotWindowInfo(dead)) |info| for ([_]usize{ info.menu, info.mdi.system_menu }) |owned| {
            _ = menu.stub_DestroyMenu(owned);
        };
        user32.removeWindowInfo(dead);
        _ = gdi32.unregisterDc(child_dc | dead);
        _ = gdi32.unregisterDc(child_frame_dc | dead);
        dialog.closePopup(dead);
        removeProps(dead);
        scroll.forget(dead);
        user32.hwnd_texts.remove(dead);
        @import("message.zig").releaseControlState(dead);
        @import("input.zig").forget(dead);
        @import("input.zig").killTimersForWindow(dead);
        if (user32.getFocusedHwnd() == dead) user32.setFocusedHwnd(0);
        if (user32.getEditHwnd() == dead) user32.setEditHwnd(0);
        if (user32.getRichEditHwnd() == dead) user32.setRichEditHwnd(0);
    }
    // Keyboard input is delivered to focused_hwnd. It must not point at a
    // window that no longer exists (cleared per doomed window above).
    if (had_focus and hWnd != user32.commandTarget()) _ = stub_SetFocus(user32.commandTarget());
    return 1;
}

const WS_DISABLED: u32 = 0x0800_0000;

/// Partially implemented: the web UI does not show a control as disabled.
pub fn EnableWindow(hWnd: usize, bEnable: i32) callconv(w32cc.WINAPI) i32 {
    if (hWnd == 0) return 0;
    const message = @import("message.zig");
    const was_disabled = setStyleBit(hWnd, WS_DISABLED, bEnable == 0);
    if (message.hasControlClass(hWnd)) renderer.enableControl(message.controlIdOf(hWnd), bEnable != 0);
    owner_draw.invalidate(hWnd);
    return @intFromBool(was_disabled);
}

/// FALSE for no handle and for a window that was destroyed. The windows without
/// an entry in the table (the main one, common controls) count as existing.
pub fn IsWindow(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (hWnd == 0) return 0;
    user32.window_info_mutex.lock();
    defer user32.window_info_mutex.unlock();
    for (user32.window_info_table[0..user32.window_info_count]) |*info| if (info.hwnd == hWnd) return 1;
    // When the table is full, a living window may be missing from it.
    if (user32.window_info_count == user32.MAX_WINDOWS) return 1;
    const was_child = hWnd >= first_child_hwnd and hWnd < @atomicLoad(usize, &next_child_hwnd, .monotonic);
    return @intFromBool(!was_child and !dialog.wasDialog(hWnd));
}

/// The dialog in front, else the main window: the program is always active.
pub fn stub_GetForegroundWindow() callconv(w32cc.WINAPI) usize {
    return user32.commandTarget();
}

pub fn stub_SetForegroundWindow(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return 1;
}

pub fn stub_GetDesktopWindow() callconv(w32cc.WINAPI) usize {
    return desktop_hwnd;
}

const desktop_hwnd = 0x00010010;
/// SM_CXSCREEN and SM_CYSCREEN.
const desktop: user32.RECT = .{ .left = 0, .top = 0, .right = 1024, .bottom = 768 };

pub fn stub_SetFocus(hWnd: usize) callconv(w32cc.WINAPI) usize {
    const prev = user32.getFocusedHwnd();
    if (!hook.allows(hook.HCBT_SETFOCUS, hWnd, prev)) return 0;
    if (trace.enable_tracing) trace.print("USER32: SetFocus({x}) prev={x}\n", .{ hWnd, prev });
    if (isEditHwnd(hWnd)) {
        renderer.focusEditControl();
    } else if (user32.snapshotWindowInfo(hWnd)) |info| renderer.focusControl(if (isMain(hWnd) or isOwnChild(&info)) 0 else info.id, false);
    moveFocus(hWnd);
    return prev;
}

/// The focus is in a window, where the frontend has it by now. Guest threads only: both
/// windows have handled it when this returns.
pub fn moveFocus(hWnd: usize) void {
    const prev = user32.getFocusedHwnd();
    user32.setFocusedHwnd(hWnd);
    if (hWnd == prev) return;
    const message = @import("message.zig");
    sendFocus(prev, WM_KILLFOCUS, hWnd);
    message.focusChanged(prev, false);
    sendFocus(hWnd, WM_SETFOCUS, prev);
    message.focusChanged(hWnd, true);
    mdi.focusMoved(hWnd);
}

const WM_SETFOCUS = 0x0007;
const WM_KILLFOCUS = 0x0008;

/// Tells a window with a procedure that it has the focus, from `other`, or lost it to
/// that. A dialog hands it on to a control, which `dialog.zig` does itself.
fn sendFocus(hWnd: usize, message: u32, other: usize) void {
    if (hWnd == 0 or dialog.wasDialog(hWnd)) return;
    const proc = if (isMain(hWnd)) user32.windowProcOf(hWnd) else user32.getWndProc(hWnd) orelse 0;
    if (proc == 0) {
        _ = mdi.handle(hWnd, message, other, 0, false);
        return;
    }
    var err: u32 = 0;
    _ = user32.callWndProcSafe(proc, hWnd, message, other, 0, &err);
}

pub fn stub_GetFocus() callconv(w32cc.WINAPI) usize {
    if (user32.getFocusedHwnd() == 0) return user32.getGlobalHwnd();
    return user32.getFocusedHwnd();
}

/// Fully implemented: only a window in an MDICLIENT window can be an icon.
pub fn IsIconic(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(mdi.isIconic(hWnd));
}

pub fn stub_UpdateWindow(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: UpdateWindow\n", .{});
    // In real Windows, UpdateWindow always sends WM_PAINT if the window has an
    // invalid region. After CreateWindow, the entire client area is invalid.
    // Always dispatch WM_PAINT to the WndProc.
    const wndproc = if (isMain(hWnd)) user32.getGlobalWndproc() else user32.getWndProc(hWnd) orelse 0;
    if (wndproc != 0) {
        if (trace.enable_tracing) trace.print("USER32: UpdateWindow -> dispatching WM_PAINT to WndProc\n", .{});
        user32.idle_paint.store(false, .release);
        var err: u32 = 0;
        _ = user32.callWndProcSafe(wndproc, hWnd, w32.WM_PAINT, 0, 0, &err);
    }
    if (isMain(hWnd)) user32.setNeedsPaint(false);
    return 1;
}

/// Paints what a message loop would, for a box that blocks the program. Windows runs
/// a loop there. Main guest thread only, which owns every window.
pub fn paintPending() void {
    if (!renderer.placesControls() or @import("../kernel32/process.zig").GetCurrentThreadId() != @import("../kernel32/process.zig").main_thread_id) return;
    if (user32.getNeedsPaint() and IsWindowVisible(user32.getGlobalHwnd()) != 0) _ = stub_UpdateWindow(user32.getGlobalHwnd());
    owner_draw.drawPending(null);
    @import("message.zig").showPendingRows(null);
}

pub fn stub_RedrawWindow(hWnd: usize, lprcUpdate: usize, hrgnUpdate: usize, flags: u32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = lprcUpdate;
    _ = hrgnUpdate;
    if (trace.enable_tracing) trace.print("USER32: RedrawWindow(flags={x})\n", .{flags});
    const RDW_INVALIDATE: u32 = 0x0001;
    const RDW_ERASE: u32 = 0x0004;
    if ((flags & RDW_INVALIDATE) != 0) user32.setNeedsPaint(true);
    if ((flags & RDW_ERASE) != 0) user32.setBgNeedsErase(true);
    return 1;
}

/// A control that is drawn again asks for its colors again, but not while it is asked.
fn recolor(hWnd: usize) void {
    const Asking = struct {
        var now: std.atomic.Value(bool) = .init(false);
    };
    if (!renderer.placesControls() or Asking.now.swap(true, .acq_rel)) return;
    defer Asking.now.store(false, .release);
    ctl_color.ask(hWnd);
}

pub fn stub_InvalidateRect(hWnd: usize, lpRect: usize, bErase: i32) callconv(w32cc.WINAPI) i32 {
    _ = lpRect;
    owner_draw.invalidate(hWnd);
    recolor(hWnd);
    if (bErase != 0) user32.setBgNeedsErase(true);
    user32.setNeedsPaint(true);
    return 1;
}

pub fn stub_ClientToScreen(hWnd: usize, lpPoint: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPoint == 0) return 0;
    const area = clientArea(hWnd);
    movePoints(lpPoint, 1, area.left, area.top);
    return 1;
}

pub fn stub_ScreenToClient(hWnd: usize, lpPoint: usize) callconv(w32cc.WINAPI) i32 {
    if (lpPoint == 0) return 0;
    const area = clientArea(hWnd);
    movePoints(lpPoint, 1, 0 -% area.left, 0 -% area.top);
    return 1;
}

/// Returns the offset it added. No window is the desktop, with screen points.
pub fn MapWindowPoints(hWndFrom: usize, hWndTo: usize, lpPoints: usize, cPoints: u32) callconv(w32cc.WINAPI) i32 {
    var offset: [2]i32 = .{ 0, 0 };
    for ([_]usize{ hWndFrom, hWndTo }, [_]i32{ 1, -1 }) |hwnd, sign| {
        if (hwnd == 0 or hwnd == stub_GetDesktopWindow()) continue;
        const area = clientArea(hwnd);
        offset[0] +%= sign *% area.left;
        offset[1] +%= sign *% area.top;
    }
    if (lpPoints != 0) movePoints(lpPoints, cPoints, offset[0], offset[1]);
    return offset[1] << 16 | (offset[0] & 0xFFFF);
}

fn movePoints(lpPoints: usize, count: u32, dx: i32, dy: i32) void {
    for (@as([*]align(1) w32.POINT, @ptrFromInt(trace.addr(lpPoints)))[0..count]) |*pt| {
        pt.x +%= dx;
        pt.y +%= dy;
    }
}

/// A guest RECT of a DC on the surface it draws on.
pub fn surfaceRect(hdc: usize, lprc: usize) w32.RECT {
    return surfacePart(hdc, @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprc))).*);
}

fn surfacePart(hdc: usize, rect: w32.RECT) w32.RECT {
    const origin = gdi32.getDcOrigin(hdc);
    return offsetBy(rect, origin.x, origin.y);
}

/// Implementation status: Fully implemented
pub fn InvertRect(hDC: usize, lprc: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;
    const rc = @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprc))).*;
    return drawing.PatBlt(hDC, rc.left, rc.top, rc.right -| rc.left, rc.bottom -| rc.top, 0x00550009); // DSTINVERT
}

pub fn stub_FillRect(hDC: usize, lprc: usize, hbr: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;
    const brush = display.brushOf(hbr) orelse return 0;
    shape.fillRect(hDC, @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprc))).*, &brush);
    return 1;
}

/// DC of the desktop and of the windows that fill the frontend's.
const main_dc: usize = 0xDC123;
/// The DC of a child window is this with the window's handle.
const child_dc: usize = 0xDC00_0000;

/// The DC of all of a child window is this with the window's handle.
const child_frame_dc: usize = 0xDD00_0000;
/// The DC of all of the main window.
const frame_dc: usize = 0xDC124;

/// The parts of a window that show: not under a window in front of it or of one it is
/// inside of, not outside of those, and, where its style says so, not under one inside it
/// that the program paints. `area` is what its DC covers, in the coordinates of its parent.
/// Null for all of it. The frontend shows controls over what is painted.
fn visiblePart(info: *const user32.WindowInfo, area: w32.RECT, out: *[2]region.Buffer) ?[]w32.RECT {
    const WS_CLIPCHILDREN = 0x0200_0000;
    var one: [1]w32.RECT = undefined;
    var left: []w32.RECT = region.ofRect(&one, .{ .left = -0x8000, .top = -0x8000, .right = 0x7FFF, .bottom = 0x7FFF });
    var into: usize = 0;
    const all = user32.snapshotAllWindowInfo();
    const infos = all.entries[0..all.count];
    if (@as(u32, @bitCast(info.style)) & WS_CLIPCHILDREN != 0) for (infos) |*other| {
        if (other.parent != info.hwnd or !covers(other)) continue;
        var hole: [1]w32.RECT = undefined;
        left = region.combine(&out[into], left, region.ofRect(&hole, other.rect orelse continue), .without) orelse continue;
        into = 1 - into;
    };
    const width, const height = .{ area.right -| area.left, area.bottom -| area.top };
    // The corner of the DC in the parent of `level`.
    var x, var y = .{ area.left, area.top };
    var level = info;
    for (0..max_nesting) |_| {
        if (level.parent == 0 or level.rect == null) break;
        if (@as(u32, @bitCast(level.style)) & WS_CLIPSIBLINGS != 0) for (infos) |*other| {
            if (other.parent != level.parent or other.hwnd == level.hwnd or !isInFront(other, level) or !covers(other)) continue;
            var hole: [1]w32.RECT = undefined;
            left = region.combine(&out[into], left, region.ofRect(&hole, offsetBy(other.rect orelse continue, 0 -| x, 0 -| y)), .without) orelse continue;
            into = 1 - into;
        };
        const parent = for (infos) |*other| {
            if (other.hwnd == level.parent) break other;
        } else break;
        const inside = insetBy(parent.rect orelse break, childFrame(parent));
        const end_x, const end_y = .{ inside.right -| inside.left, inside.bottom -| inside.top };
        if (x < 0 or y < 0 or x +| width > end_x or y +| height > end_y) {
            var room: [1]w32.RECT = undefined;
            if (region.combine(&out[into], left, region.ofRect(&room, .{ .left = 0 -| x, .top = 0 -| y, .right = end_x -| x, .bottom = end_y -| y }), .both)) |cut| {
                left = cut;
                into = 1 - into;
            }
        }
        x +|= inside.left;
        y +|= inside.top;
        level = parent;
    }
    return if (left.ptr == &one) null else left;
}

/// Whether a window hides what is behind it.
fn covers(info: *const user32.WindowInfo) bool {
    const WS_EX_TRANSPARENT = 0x20;
    return info.style & WS_VISIBLE != 0 and info.exstyle & WS_EX_TRANSPARENT == 0 and isOwnChild(info);
}

/// The DC that draws on `hWnd`, which keeps its attributes until the window is
/// gone. A child window's starts at its corner and ends at its edges.
fn windowDc(hWnd: usize) usize {
    // Registered, or SelectObject would have no effect on it.
    _ = gdi32.registerDc(main_dc);
    const info = user32.snapshotWindowInfo(hWnd) orelse return main_dc;
    var parts: [2]region.Buffer = undefined;
    if (isMain(hWnd) or info.parent == 0) {
        gdi32.setDcArea(main_dc, null, false);
        gdi32.setDcClip(main_dc, .visible, visiblePart(&info, info.rect orelse .{}, &parts));
        return main_dc;
    }
    const hdc = child_dc | hWnd;
    if (!gdi32.registerDc(hdc)) return main_dc;
    var class_buf: [64]u8 = undefined;
    const is_control = @import("message.zig").copyControlClass(hWnd, &class_buf) != null;
    gdi32.setDcArea(hdc, placeIn(user32.activeTargetHwnd(), hWnd), is_control);
    gdi32.setDcClip(hdc, .visible, visiblePart(&info, insetBy(info.rect orelse .{}, childFrame(&info)), &parts));
    return hdc;
}

/// A DC of a window is a new one each time, unless its class has one for each.
fn forgetClip(hWnd: usize, hdc: usize) void {
    const CS_OWNDC = 0x20;
    if (if (classOf(hWnd)) |entry| entry.class.style & CS_OWNDC == 0 else true) gdi32.setDcClip(hdc, .clip, null);
}

/// The pixels of `frame_dc` while it is out: 0 in the high byte of those the program has
/// not drawn.
var frame_pixels: []u32 = &.{};
/// What programs drew on the menu bar, in the same form.
var menu_strip: []u32 = &.{};
const frame_bitmap: usize = 0x0B0B_0124;

/// How far the main window reaches past its client area.
fn mainFrame() user32.RECT {
    const adj = user32.calcFrameAdjustments(user32.getWindowStyle(), user32.getWindowHasMenu(), user32.getWindowExStyle());
    return .{ .left = adj.left, .top = adj.top, .right = adj.right, .bottom = adj.bottom };
}

fn openFrameDc() usize {
    if (frame_pixels.len != 0) closeFrameDc();
    const frame = mainFrame();
    const screen = @import("../gdi32/surface.zig").screenSurface();
    const width = std.math.cast(u32, user32.getCurrentClientWidth() +| frame.left +| frame.right) orelse return main_dc;
    const height = std.math.cast(u32, user32.getCurrentClientHeight() +| frame.top +| frame.bottom) orelse return main_dc;
    if (width == 0 or height == 0 or @as(u64, width) * height * 4 > gdi32.max_dib_bytes) return main_dc;
    const pixels = std.heap.page_allocator.alloc(u32, @as(usize, width) * height) catch return main_dc;
    @memset(pixels, @byteSwap(display.GetSysColor(4)) >> 8); // COLOR_MENU
    const whole: drawing.FramebufferInfo = .{ .buf = std.mem.sliceAsBytes(pixels), .w = width, .h = height, .is_screen = false };
    _ = @import("../gdi32/surface.zig").blit(&whole, &screen, .unscaled(frame.left, 0, screen.w), .unscaled(frame.top, 0, screen.h), .{});
    for (pixels) |*pixel| pixel.* &= 0xFFFFFF;
    if (!gdi32.registerDib(frame_bitmap, @intFromPtr(pixels.ptr), width, height, 32, pixels.len * 4, false) or !gdi32.registerDc(frame_dc)) {
        std.heap.page_allocator.free(pixels);
        return main_dc;
    }
    frame_pixels = pixels;
    gdi32.bindDcBitmap(frame_dc, frame_bitmap);
    return frame_dc;
}

/// Shows what was drawn through `frame_dc`. The frame and the caption are the desktop's.
fn closeFrameDc() void {
    const pixels = frame_pixels;
    const dib = gdi32.findDibCopy(frame_bitmap) orelse return;
    frame_pixels = &.{};
    _ = gdi32.unregisterDc(frame_dc);
    _ = gdi32.unregisterObject(frame_bitmap);
    defer std.heap.page_allocator.free(pixels);
    const frame = mainFrame();
    const width: usize = dib.width;
    const top: usize = @intCast(@max(frame.top, 0));
    const left: usize = @intCast(@max(frame.left, 0));
    const screen = @import("../gdi32/surface.zig").screenSurface();
    var drawn = false;
    for (top..dib.height) |y| for (left..width) |x| {
        const pixel = pixels[y * width + x];
        if (pixel >> 24 == 0) continue;
        screen.setPixel(@intCast(x - left), @intCast(y - top), @byteSwap(pixel) >> 8);
        drawn = true;
    };
    if (drawn) renderer.markScreenDirty();
    if (!user32.getWindowHasMenu()) return;
    const menu_height: usize = @intCast(user32.SM_CYMENU);
    const strip_width = width -| left -| @as(usize, @intCast(@max(frame.right, 0)));
    if (menu_strip.len != strip_width * menu_height) {
        std.heap.page_allocator.free(menu_strip);
        menu_strip = std.heap.page_allocator.alloc(u32, strip_width * menu_height) catch &.{};
        @memset(menu_strip, 0);
    }
    if (menu_strip.len == 0 or top < menu_height or dib.height < top) return;
    var on_menu = false;
    for (0..menu_height) |y| for (0..strip_width) |x| {
        const pixel = pixels[(top - menu_height + y) * width + left + x];
        if (pixel >> 24 == 0) continue;
        menu_strip[y * strip_width + x] = pixel;
        on_menu = true;
    };
    if (on_menu) renderer.setMenuPicture(@intCast(strip_width), @intCast(menu_height), std.mem.sliceAsBytes(menu_strip));
}

pub fn stub_GetDC(hWnd: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: GetDC(hwnd={x})\n", .{hWnd});
    return windowDc(hWnd);
}

pub fn stub_ReleaseDC(hWnd: usize, hDC: usize) callconv(w32cc.WINAPI) i32 {
    if (hDC == frame_dc) closeFrameDc() else forgetClip(hWnd, hDC);
    return 1;
}

pub fn stub_BeginPaint(hWnd: usize, lpPaint: usize) callconv(w32cc.WINAPI) usize {
    const hdc = windowDc(hWnd);
    _ = gdi32.setDcOrigin(hdc, 0, 0);
    forgetClip(hWnd, hdc);

    // Erase first: PAINTSTRUCT says what is left to do.
    const idle = user32.idle_paint.swap(false, .acq_rel) and hdc == main_dc and !user32.getNeedsPaint() and !user32.getBgNeedsErase();
    // With nothing to paint nothing shows, or a text would thicken with every pass.
    if (idle) gdi32.setDcArea(hdc, .{}, false);
    const erase = !idle and (!isMain(hWnd) or user32.getBgNeedsErase());
    if (isMain(hWnd) and !idle) user32.setBgNeedsErase(false);
    const wndproc = user32.windowProcOf(hWnd);
    var err_flag: u32 = 0;
    const erased = !erase or wndproc != 0 and user32.callWndProcSafe(wndproc, hWnd, w32.WM_ERASEBKGND, hdc, 0, &err_flag) != 0 or
        // A dialog procedure leaves it to DefDlgProc.
        dialog.wasDialog(hWnd) and eraseDialog(hWnd, hdc) != 0;

    if (lpPaint != 0) {
        const ps: *align(1) extern struct { hdc: u32, fErase: i32, rcPaint: user32.RECT, reserved: [40]u8 } = @ptrFromInt(trace.addr(lpPaint));
        ps.* = .{ .hdc = @truncate(hdc), .fErase = @intFromBool(!erased), .rcPaint = undefined, .reserved = @splat(0) };
        if (idle) ps.rcPaint = .{} else _ = stub_GetClientRect(hWnd, &ps.rcPaint);
    }
    if (trace.enable_tracing) trace.print("USER32: BeginPaint(hwnd={x}) -> dc={x}\n", .{ hWnd, hdc });
    return hdc;
}

/// The window whose client area the frontend counts the pointer from.
pub fn frontWindow() usize {
    const front = if (renderer.placesControls()) user32.command_target.load(.acquire) else 0;
    return if (front != 0) front else user32.activeTargetHwnd();
}

/// The window that gets the mouse at (x, y) in `root_hwnd`, with the point in its own
/// coordinates: the one with the capture, or the visible one in front.
/// `part` is the HT* number of the frame it is on, else HTCLIENT.
pub fn hitTestMouse(root_hwnd: usize, x: i32, y: i32) struct { hwnd: usize, x: i32, y: i32, part: u32 = mdi.HTCLIENT } {
    const root_area = clientArea(root_hwnd);
    const screen_x = root_area.left +% x;
    const screen_y = root_area.top +% y;
    const infos = user32.snapshotAllWindowInfo();
    const captor = @import("input.zig").GetCapture();
    const captured = captor == root_hwnd or (captor != 0 and IsChild(root_hwnd, captor) != 0);
    const hit = if (captured) captor else frontmost(infos.entries[0..infos.count], root_hwnd, screen_x, screen_y, 0);
    if (hit == 0 or hit == root_hwnd) return .{ .hwnd = root_hwnd, .x = x, .y = y };
    const area = clientArea(hit);
    if (!captured and !isIn(area, screen_x, screen_y)) if (user32.snapshotWindowInfo(hit)) |info| {
        const outer = outerArea(&info);
        return .{ .hwnd = hit, .x = screen_x, .y = screen_y, .part = mdi.hitTest(&info, screen_x -% outer.left, screen_y -% outer.top) };
    };
    return .{ .hwnd = hit, .x = screen_x -% area.left, .y = screen_y -% area.top };
}

const max_nesting = 32;

/// The window with a procedure in front at a point of the screen inside `parent`, or 0.
fn frontmost(infos: []const user32.WindowInfo, parent: usize, x: i32, y: i32, depth: u32) usize {
    if (depth == max_nesting) return 0;
    var siblings: Siblings = .{ .infos = infos, .parent = parent, .to_front = false };
    while (siblings.next()) |info| {
        const area = clientArea(info.hwnd);
        if (!isIn(area, x, y)) {
            if (info.mdi.kind == .child and isIn(outerArea(info), x, y)) return info.hwnd;
            continue;
        }
        const inner = frontmost(infos, info.hwnd, x, y, depth + 1);
        if (inner != 0) return inner;
        if (takesMouse(info)) return info.hwnd;
    }
    return 0;
}

/// Whether the mouse goes to a window and not to what is behind it. The frontend's widgets
/// take that of the other controls.
fn takesMouse(info: *const user32.WindowInfo) bool {
    const SS_NOTIFY = 0x100;
    const BS_GROUPBOX = 7;
    if (info.mdi.kind == .client) return true;
    const style: u32 = @bitCast(info.style);
    if (@import("message.zig").isStatic(info.hwnd)) return style & SS_NOTIFY != 0;
    return info.proc != 0 and !(style & 0xF == BS_GROUPBOX and @import("message.zig").isButton(info.hwnd));
}

fn isIn(area: user32.RECT, x: i32, y: i32) bool {
    return x >= area.left and x < area.right and y >= area.top and y < area.bottom;
}

/// The windows inside `parent`, from the back to the front or the other way.
const Siblings = struct {
    infos: []const user32.WindowInfo,
    parent: usize,
    to_front: bool,
    hidden: bool = false,
    last: ?*const user32.WindowInfo = null,

    fn next(self: *Siblings) ?*const user32.WindowInfo {
        var found: ?*const user32.WindowInfo = null;
        for (self.infos) |*info| {
            if (info.parent != self.parent or info.hwnd == self.parent or (!self.hidden and info.style & WS_VISIBLE == 0)) continue;
            if (self.last) |last| if (!self.follows(last, info)) continue;
            if (found) |best| if (!self.follows(info, best)) continue;
            found = info;
        }
        if (found) |info| self.last = info;
        return found;
    }

    fn follows(self: *const Siblings, a: *const user32.WindowInfo, b: *const user32.WindowInfo) bool {
        return if (self.to_front) isInFront(b, a) else isInFront(a, b);
    }
};

fn isChildTreeVisible(hwnd: usize, root_hwnd: usize) bool {
    var cur = hwnd;
    var depth: usize = 0;
    while (cur != 0 and cur != root_hwnd and depth < 32) : (depth += 1) {
        const info = user32.snapshotWindowInfo(cur) orelse return false;
        if ((info.style & WS_VISIBLE) == 0 or info.parent == 0) return false;
        if (cur != hwnd and mdi.isIconic(cur)) return false;
        cur = info.parent;
    }
    return cur == root_hwnd;
}

var painting_children: std.atomic.Value(bool) = .init(false);

pub fn stub_EndPaint(hWnd: usize, lpPaint: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpPaint;
    const hdc = windowDc(hWnd);
    _ = gdi32.setDcOrigin(hdc, 0, 0);
    forgetClip(hWnd, hdc);
    // Paint visible child controls after the root window has erased/drawn its own background.
    const root_hwnd = user32.activeTargetHwnd();
    if (hWnd == root_hwnd and !painting_children.swap(true, .acq_rel)) {
        defer painting_children.store(false, .release);
        const infos = user32.snapshotAllWindowInfo();
        paintInside(infos.entries[0..infos.count], root_hwnd, 0);
    }
    // One frame for a window and all in it: each flush can wait for its turn.
    if (!painting_children.load(.acquire)) renderer.flushScreenIfDirty();
    return 1;
}

/// Paints the windows inside `parent` that have a procedure, the front ones last.
fn paintInside(infos: []const user32.WindowInfo, parent: usize, depth: u32) void {
    if (depth == max_nesting) return;
    var siblings: Siblings = .{ .infos = infos, .parent = parent, .to_front = true };
    while (siblings.next()) |info| {
        if (info.proc != 0 or info.mdi.kind == .client) {
            if (trace.enable_tracing) trace.print("USER32: WM_PAINT dispatch child hwnd={x} proc={x}\n", .{ info.hwnd, info.proc });
            drawFrame(info);
            if (mdi.isIconic(info.hwnd)) continue;
            var err: u32 = 0;
            _ = if (info.proc != 0) user32.callWndProcSafe(info.proc, info.hwnd, w32.WM_PAINT, 0, 0, &err) else mdi.handle(info.hwnd, w32.WM_PAINT, 0, 0, false);
        }
        paintInside(infos, info.hwnd, depth + 1);
    }
}

/// Draws the edge around a window the program paints with its caption, and the corner its
/// scroll bars leave.
pub fn drawFrame(info: *const user32.WindowInfo) void {
    const style: u32 = @bitCast(info.style);
    const exstyle: u32 = @bitCast(info.exstyle);
    const both = user32.WS_VSCROLL | user32.WS_HSCROLL;
    const edge = edgesOf(info);
    const rect = info.rect orelse return;
    if (edge == 0 and mdi.captionHeight(info) == 0 and (style & both != both or !isOwnChild(info))) return;
    const hdc = stub_GetWindowDC(info.hwnd);
    const fb = drawing.getFramebufferForDc(hdc) orelse return;
    var rc = surfacePart(hdc, .{ .right = rect.right -| rect.left, .bottom = rect.bottom -| rect.top });
    const client = insetBy(rc, childFrame(info));
    if (style & both == both) fb.fillRect(client.right, client.bottom, scroll.thickness, scroll.thickness, display.GetSysColor(15)); // COLOR_3DFACE
    const shadow, const light = .{ display.GetSysColor(16), display.GetSysColor(20) }; // COLOR_3DSHADOW, COLOR_3DHILIGHT
    const line = lineOf(info);
    if (line > 1) {
        fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, display.GetSysColor(22), display.GetSysColor(21)); // COLOR_3DLIGHT, COLOR_3DDKSHADOW
        _ = InflateRect(&rc, -1, -1);
        fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, light, shadow);
        _ = InflateRect(&rc, -1, -1);
        const face = display.GetSysColor(15);
        for (0..@intCast(line - 2)) |_| {
            fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, face, face);
            _ = InflateRect(&rc, -1, -1);
        }
    } else if (line == 1) {
        const color = display.GetSysColor(6); // COLOR_WINDOWFRAME
        fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, color, color);
        _ = InflateRect(&rc, -1, -1);
    }
    mdi.drawCaption(info, hdc, &fb, rc);
    rc.top +|= mdi.captionHeight(info);
    if (edge > line) {
        if (exstyle & user32.WS_EX_STATICEDGE != 0) {
            fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, shadow, light);
            _ = InflateRect(&rc, -1, -1);
        }
        if (exstyle & user32.WS_EX_CLIENTEDGE != 0) {
            fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, shadow, light);
            fillBorder(fb, rc.left +| 1, rc.top +| 1, rc.right -| 1, rc.bottom -| 1, BF_RECT, display.GetSysColor(21), display.GetSysColor(22)); // COLOR_3DDKSHADOW, COLOR_3DLIGHT
        }
    }
    if (fb.is_screen) renderer.markScreenDirty();
}

// --- Drawing ---

pub fn stub_CopyImage(h: usize, typ: u32, cx: i32, cy: i32, flags: u32) callconv(w32cc.WINAPI) usize {
    _ = typ;
    _ = cx;
    _ = cy;
    _ = flags;
    return h;
}

const BF_LEFT: u32 = 0x0001;
const BF_TOP: u32 = 0x0002;
const BF_RIGHT: u32 = 0x0004;
const BF_BOTTOM: u32 = 0x0008;
const BF_RECT = BF_LEFT | BF_TOP | BF_RIGHT | BF_BOTTOM;

/// Draws the one-pixel sides named by the BF_* bits just inside the rectangle.
fn fillBorder(fb: anytype, left: i32, top: i32, right: i32, bottom: i32, sides: u32, top_left: u32, bottom_right: u32) void {
    if ((sides & BF_TOP) != 0) fb.fillRect(left, top, right - left, 1, top_left);
    if ((sides & BF_LEFT) != 0) fb.fillRect(left, top, 1, bottom - top, top_left);
    if ((sides & BF_BOTTOM) != 0) fb.fillRect(left, bottom - 1, right - left, 1, bottom_right);
    if ((sides & BF_RIGHT) != 0) fb.fillRect(right - 1, top, 1, bottom - top, bottom_right);
}

/// Fully implemented, except that BF_DIAGONAL draws the sides without the diagonal.
pub fn stub_DrawEdge(hdc: usize, qrc: usize, edge: u32, grfFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (qrc == 0) return 0;
    const fb = drawing.getFramebufferForDc(hdc) orelse return 0;
    const rc = @as(*align(1) w32.RECT, @ptrFromInt(trace.addr(qrc)));
    if (trace.enable_tracing) trace.print("USER32: DrawEdge(edge={x}, flags={x}, rect={d},{d},{d},{d})\n", .{ edge, grfFlags, rc.left, rc.top, rc.right, rc.bottom });

    const BDR_RAISEDOUTER = 0x0001;
    const BDR_SUNKENOUTER = 0x0002;
    const BDR_RAISEDINNER = 0x0004;
    const BDR_SUNKENINNER = 0x0008;
    const BF_MIDDLE = 0x0800;
    const BF_SOFT = 0x1000;
    const BF_ADJUST = 0x2000;
    const BF_FLAT = 0x4000;
    const BF_MONO = 0x8000;

    const highlight = display.GetSysColor(20); // COLOR_BTNHIGHLIGHT
    const light = display.GetSysColor(22); // COLOR_3DLIGHT
    const shadow = display.GetSysColor(16); // COLOR_BTNSHADOW
    const dkshadow = display.GetSysColor(21); // COLOR_3DDKSHADOW
    const face = display.GetSysColor(if (grfFlags & BF_MONO != 0) 5 else 15); // COLOR_WINDOW, COLOR_BTNFACE

    // Top left and bottom right of the outer and the inner line.
    const Line = struct { u32, u32 };
    const soft = grfFlags & BF_SOFT != 0;
    var outer: ?Line = if (edge & BDR_RAISEDOUTER != 0)
        .{ if (soft) highlight else light, dkshadow }
    else if (edge & BDR_SUNKENOUTER != 0)
        .{ if (soft) dkshadow else shadow, highlight }
    else
        null;
    var inner: ?Line = if (edge & BDR_RAISEDINNER != 0)
        .{ if (soft) light else highlight, shadow }
    else if (edge & BDR_SUNKENINNER != 0)
        .{ if (soft) shadow else dkshadow, light }
    else
        null;
    if (grfFlags & (BF_FLAT | BF_MONO) != 0) {
        const line = if (grfFlags & BF_MONO != 0) display.GetSysColor(6) else shadow; // COLOR_WINDOWFRAME
        if (outer != null) outer = .{ line, line };
        if (inner != null) inner = .{ face, face };
    }

    var at = surfaceRect(hdc, qrc);
    var inset: i32 = 0;
    for ([_]?Line{ outer, inner }) |colors| {
        const pair = colors orelse continue;
        fillBorder(fb, at.left, at.top, at.right, at.bottom, grfFlags, pair[0], pair[1]);
        shrink(&at, grfFlags, 1);
        inset += 1;
    }
    if (grfFlags & BF_MIDDLE != 0) fb.fillRect(at.left, at.top, at.right - at.left, at.bottom - at.top, face);
    if (grfFlags & BF_ADJUST != 0) shrink(rc, grfFlags, inset);

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

test "DrawEdge draws the sides it is given, inset, soft, flat or mono" {
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const back = 0xFF102030;
    const EDGE_RAISED = 0x5;
    const EDGE_SUNKEN = 0xA;
    var px: [8 * 8]u32 = @splat(back);
    const hdc = try drawing.testDc(&px, 8);
    const color = struct {
        fn color(index: i32) u32 {
            const rgb = display.GetSysColor(index);
            return 0xFF000000 | (rgb & 0xFF) << 16 | (rgb & 0xFF00) | ((rgb >> 16) & 0xFF);
        }
    }.color;
    const white, const light, const gray, const dark, const face = .{ color(20), color(22), color(16), color(21), color(15) };
    // The first two pixels of a row from the left and the last two.
    const cases = [_]struct { u32, u32, [4]u32 }{
        .{ EDGE_RAISED, BF_RECT, .{ light, white, gray, dark } },
        .{ EDGE_RAISED, BF_RECT | 0x1000, .{ white, light, gray, dark } }, // BF_SOFT
        .{ EDGE_SUNKEN, BF_RECT, .{ gray, dark, light, white } },
        .{ EDGE_RAISED, BF_RECT | 0x4000, .{ gray, face, face, gray } }, // BF_FLAT
        .{ EDGE_RAISED, BF_RECT | 0x8000, .{ color(6), color(5), color(5), color(6) } }, // BF_MONO
        .{ EDGE_RAISED, BF_LEFT, .{ light, white, back, back } },
        .{ EDGE_RAISED, 0, .{ back, back, back, back } },
    };
    for (cases) |case| {
        px = @splat(back);
        var rc: w32.RECT = .{ .left = 1, .top = 1, .right = 7, .bottom = 7 };
        try testing.expectEqual(1, stub_DrawEdge(hdc, @intFromPtr(&rc), case[0], case[1] | 0x2000)); // BF_ADJUST
        const row = px[4 * 8 ..][0..8];
        try testing.expectEqual(case[2], [4]u32{ row[1], row[2], row[5], row[6] });
        try testing.expectEqual([3]u32{ back, back, back }, [3]u32{ row[0], row[3], row[7] });
        const inset = [2]i32{ if (case[1] & BF_LEFT != 0) 3 else 1, if (case[1] & BF_RIGHT != 0) 5 else 7 };
        try testing.expectEqual(inset, [2]i32{ rc.left, rc.right });
    }
    const rc: w32.RECT = .{ .left = 1, .top = 1, .right = 7, .bottom = 7 };
    _ = stub_DrawEdge(hdc, @intFromPtr(&rc), EDGE_RAISED, BF_RECT | 0x800); // BF_MIDDLE
    try testing.expectEqual(face, px[4 * 8 + 4]);
}

/// Moves the sides named by the BF_* bits inward.
fn shrink(rect: anytype, sides: u32, by: i32) void {
    if (sides & BF_LEFT != 0) rect.left +|= by;
    if (sides & BF_TOP != 0) rect.top +|= by;
    if (sides & BF_RIGHT != 0) rect.right -|= by;
    if (sides & BF_BOTTOM != 0) rect.bottom -|= by;
}

/// Inverts every other pixel of the edge, so a second call takes the first back.
pub fn stub_DrawFocusRect(hDC: usize, lprc: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;
    const fb = drawing.getFramebufferForDc(hDC) orelse return 0;
    const rc = surfaceRect(hDC, lprc);
    const right = @min(rc.right, @as(i32, @intCast(@min(fb.w, std.math.maxInt(i32)))));
    const bottom = @min(rc.bottom, @as(i32, @intCast(@min(fb.h, std.math.maxInt(i32)))));
    var y = @max(rc.top, 0);
    while (y < bottom) : (y += 1) {
        const whole_row = y == rc.top or y == rc.bottom -| 1;
        var x = @max(rc.left, 0);
        while (x < right) : (x += 1) {
            if (!whole_row and x != rc.left and x != rc.right -| 1) continue;
            if ((x ^ y) & 1 == 0) fb.setPixel(x, y, fb.getPixel(x, y) ^ 0xFFFFFF);
        }
    }
    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn stub_FrameRect(hDC: usize, lprc: usize, hbr: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;

    const rc = @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprc))).*;
    const brush = display.brushOf(hbr) orelse return 0;
    if (rc.right <= rc.left or rc.bottom <= rc.top) return 0;
    for ([4]w32.RECT{
        .{ .left = rc.left, .top = rc.top, .right = rc.right, .bottom = rc.top +| 1 },
        .{ .left = rc.left, .top = rc.bottom -| 1, .right = rc.right, .bottom = rc.bottom },
        .{ .left = rc.left, .top = rc.top, .right = rc.left +| 1, .bottom = rc.bottom },
        .{ .left = rc.right -| 1, .top = rc.top, .right = rc.right, .bottom = rc.bottom },
    }) |side| shape.fillRect(hDC, side, &brush);
    return 1;
}

// --- Window Enumeration & State ---

/// Handles collected before a guest callback runs: it may create or destroy
/// windows, and no lock may be held while it does.
const WindowList = struct {
    items: [user32.MAX_WINDOWS + 1]usize = undefined,
    len: usize = 0,

    fn append(self: *WindowList, hwnd: usize) void {
        if (self.len == self.items.len or std.mem.findScalar(usize, self.items[0..self.len], hwnd) != null) return;
        self.items[self.len] = hwnd;
        self.len += 1;
    }

    /// The main window, then every other window that is not a child.
    fn topLevel() WindowList {
        var list: WindowList = .{};
        const main_hwnd = user32.getGlobalHwnd();
        if (main_hwnd != 0) list.append(main_hwnd);
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        for (user32.window_info_table[0..user32.window_info_count]) |*info| {
            if (info.parent == 0 or (@as(u32, @bitCast(info.style)) & w32.WS_CHILD) == 0) list.append(info.hwnd);
        }
        return list;
    }

    /// The children of `parent`, the one in front first; for 0 the top-level windows.
    fn children(parent: usize) WindowList {
        if (parent == 0) return topLevel();
        var list: WindowList = .{};
        const all = user32.snapshotAllWindowInfo();
        var siblings: Siblings = .{ .infos = all.entries[0..all.count], .parent = parent, .to_front = false, .hidden = true };
        while (siblings.next()) |info| {
            if ((@as(u32, @bitCast(info.style)) & w32.WS_CHILD) != 0) list.append(info.hwnd);
        }
        return list;
    }

    /// Every descendant of `parent`, each level after the one above it.
    fn descendants(parent: usize) WindowList {
        var list: WindowList = .{};
        var above = parent;
        var next: usize = 0;
        while (true) : (next += 1) {
            const level = children(above);
            for (level.items[0..level.len]) |hwnd| if (hwnd != parent) list.append(hwnd);
            if (next == list.len) return list;
            above = list.items[next];
        }
    }

    /// Calls `callback(hwnd, lParam)` per window until it returns FALSE, which
    /// is then the result too. A window an earlier call destroyed is skipped.
    fn enumerate(self: *const WindowList, callback: usize, lParam: usize) i32 {
        if (callback == 0) {
            @import("../kernel32/error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
            return 0;
        }
        const main_hwnd = user32.getGlobalHwnd();
        for (self.items[0..self.len]) |hwnd| {
            if (hwnd != main_hwnd and user32.findWindowInfo(hwnd) == null) continue;
            if (@import("../com.zig").callGuest(callback, .{ hwnd, lParam }) == 0) return 0;
        }
        return 1;
    }
};

/// Fully implemented for the guest's own windows; there are no others.
pub fn EnumWindows(lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    return WindowList.topLevel().enumerate(lpEnumFunc, lParam);
}

/// Every window belongs to the main thread, as GetWindowThreadProcessId says.
pub fn EnumThreadWindows(dwThreadId: u32, lpfn: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    if (dwThreadId != @import("../kernel32/process.zig").main_thread_id) return 0;
    const list = WindowList.topLevel();
    return if (list.len == 0) 0 else list.enumerate(lpfn, lParam);
}

pub fn EnumChildWindows(hWndParent: usize, lpEnumFunc: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    if (hWndParent == 0) return EnumWindows(lpEnumFunc, lParam);
    return WindowList.descendants(hWndParent).enumerate(lpEnumFunc, lParam);
}

pub fn IsChild(hWndParent: usize, hWnd: usize) callconv(w32cc.WINAPI) i32 {
    var hwnd = hWnd;
    // As many steps as windows: a cycle of parents ends too.
    for (0..user32.MAX_WINDOWS) |_| {
        const info = user32.snapshotWindowInfo(hwnd) orelse return 0;
        if ((@as(u32, @bitCast(info.style)) & w32.WS_CHILD) == 0 or info.parent == 0) return 0;
        if (info.parent == hWndParent) return 1;
        hwnd = info.parent;
    }
    return 0;
}

pub fn IsWindowEnabled(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return @intFromBool((styleOf(hWnd) & WS_DISABLED) == 0);
}

// --- Icons & Cursors ---

pub fn stub_DestroyIcon(hIcon: usize) callconv(w32cc.WINAPI) i32 {
    // Free the GDI slot LoadImageA/LoadIcon registered, if any: a guest
    // load/destroy loop otherwise burned handle space forever.
    _ = gdi32.state.unregisterObject(hIcon);
    return 1;
}

pub fn stub_DestroyCursor(hCursor: usize) callconv(w32cc.WINAPI) i32 {
    _ = gdi32.state.unregisterObject(hCursor);
    return 1;
}

// --- Caret ---

/// The one caret of the guest. `hidden` counts HideCaret less ShowCaret, from 1.
const Caret = struct {
    hwnd: usize = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    hidden: u32 = 1,

    /// Where it shows in the main window's client area.
    fn place(self: *const Caret) ?[4]i32 {
        if (self.hwnd == 0 or self.hidden != 0) return null;
        const area, const main_area = .{ clientArea(self.hwnd), clientArea(user32.getGlobalHwnd()) };
        return .{ area.left -% main_area.left +% self.x, area.top -% main_area.top +% self.y, self.w, self.h };
    }
};
var caret: Caret = .{};
var caret_mutex: runtime.Mutex = .{};

/// Fully implemented for the FLTK UI; the web page shows none. `hBitmap` is a bitmap or
/// 1 for a grey caret, which shows solid.
pub fn stub_CreateCaret(hWnd: usize, hBitmap: usize, nWidth: i32, nHeight: i32) callconv(w32cc.WINAPI) i32 {
    var w: i32, var h: i32 = .{ @max(nWidth, 1), @max(nHeight, 1) }; // SM_CXBORDER, SM_CYBORDER
    if (hBitmap > 1) if (@import("icon.zig").bitmapOf(hBitmap)) |bitmap| {
        w, h = .{ std.math.lossyCast(i32, bitmap.width), std.math.lossyCast(i32, bitmap.height) };
    };
    setCaret(.{ .hwnd = hWnd, .w = w, .h = h });
    return 1;
}

pub fn stub_DestroyCaret() callconv(w32cc.WINAPI) i32 {
    setCaret(.{});
    return 1;
}

fn setCaret(new: Caret) void {
    caret_mutex.lock();
    defer caret_mutex.unlock();
    const before = caret.place();
    caret = new;
    const now = caret.place();
    if (!std.meta.eql(before, now)) renderer.showCaret(now);
}

fn currentCaret() Caret {
    caret_mutex.lock();
    defer caret_mutex.unlock();
    return caret;
}

pub fn stub_SetCaretPos(X: i32, Y: i32) callconv(w32cc.WINAPI) i32 {
    var new = currentCaret();
    new.x, new.y = .{ X, Y };
    setCaret(new);
    return 1;
}

pub fn GetCaretPos(lpPoint: *align(1) w32.POINT) callconv(w32cc.WINAPI) i32 {
    const now = currentCaret();
    lpPoint.* = .{ .x = now.x, .y = now.y };
    return 1;
}

/// Fails unless the caret is in `hWnd`; 0 means any window.
fn countCaret(hWnd: usize, by: enum { show, hide }) i32 {
    var new = currentCaret();
    if (new.hwnd == 0 or (hWnd != 0 and hWnd != new.hwnd)) {
        kernel32_error.SetLastError(5); // ERROR_ACCESS_DENIED
        return 0;
    }
    new.hidden = if (by == .show) new.hidden -| 1 else new.hidden +| 1;
    setCaret(new);
    return 1;
}

pub fn stub_ShowCaret(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return countCaret(hWnd, .show);
}

pub fn stub_HideCaret(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return countCaret(hWnd, .hide);
}

test "the caret shows once it is made, placed and shown, and hides as often as it is asked" {
    const saved = caret;
    defer caret = saved;
    caret = .{};
    var at: w32.POINT = undefined;
    try testing.expectEqual(0, stub_ShowCaret(0));
    try testing.expectEqual(1, stub_CreateCaret(0xB320, 0, 0, 13));
    try testing.expectEqual(1, stub_SetCaretPos(7, 9));
    try testing.expectEqual(null, caret.place());
    try testing.expectEqual(0, stub_ShowCaret(0xB321));
    try testing.expectEqual(1, stub_ShowCaret(0xB320));
    try testing.expectEqual([4]i32{ 7, 9, 1, 13 }, caret.place().?);
    for (0..2) |_| _ = stub_HideCaret(0xB320);
    _ = stub_ShowCaret(0);
    try testing.expectEqual(null, caret.place());
    try testing.expectEqual(1, GetCaretPos(&at));
    try testing.expectEqual(w32.POINT{ .x = 7, .y = 9 }, at);
}

// --- Rect Utilities (faithful Win32 implementations) ---

pub fn stub_CopyRect(lprcDst: *align(1) user32.RECT, lprcSrc: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    lprcDst.* = lprcSrc.*;
    return 1;
}

pub fn stub_PtInRect(lprc: *align(1) const user32.RECT, ptX: i32, ptY: i32) callconv(w32cc.WINAPI) i32 {
    // Win32: returns TRUE if point is inside rect (left <= x < right, top <= y < bottom)
    if (ptX >= lprc.left and ptX < lprc.right and ptY >= lprc.top and ptY < lprc.bottom) return 1;
    return 0;
}

pub fn stub_OffsetRect(lprc: *align(1) user32.RECT, dx: i32, dy: i32) callconv(w32cc.WINAPI) i32 {
    lprc.* = .{ .left = lprc.left +% dx, .top = lprc.top +% dy, .right = lprc.right +% dx, .bottom = lprc.bottom +% dy };
    return 1;
}

pub fn stub_SetRectEmpty(lprc: *align(1) user32.RECT) callconv(w32cc.WINAPI) i32 {
    lprc.* = std.mem.zeroes(user32.RECT);
    return 1;
}

pub fn stub_IsRectEmpty(lprc: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    // Win32: empty if width <= 0 or height <= 0
    if (lprc.right <= lprc.left or lprc.bottom <= lprc.top) return 1;
    return 0;
}

pub fn EqualRect(lprc1: *align(1) const user32.RECT, lprc2: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    if (lprc1.left == lprc2.left and lprc1.top == lprc2.top and
        lprc1.right == lprc2.right and lprc1.bottom == lprc2.bottom) return 1;
    return 0;
}

pub fn InflateRect(lprc: *align(1) user32.RECT, dx: i32, dy: i32) callconv(w32cc.WINAPI) i32 {
    lprc.* = .{ .left = lprc.left -% dx, .top = lprc.top -% dy, .right = lprc.right +% dx, .bottom = lprc.bottom +% dy };
    return 1;
}

/// Stores a rectangle, all zero when it is empty, and returns whether it is not.
fn storeRect(dst: *align(1) user32.RECT, rect: user32.RECT) i32 {
    const empty = stub_IsRectEmpty(&rect) != 0;
    dst.* = if (empty) std.mem.zeroes(user32.RECT) else rect;
    return @intFromBool(!empty);
}

pub fn IntersectRect(lprcDst: *align(1) user32.RECT, lprcSrc1: *align(1) const user32.RECT, lprcSrc2: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    const a = lprcSrc1.*;
    const b = lprcSrc2.*;
    // Two rectangles can meet only in one that is not empty itself.
    if (stub_IsRectEmpty(&a) != 0 or stub_IsRectEmpty(&b) != 0) return storeRect(lprcDst, std.mem.zeroes(user32.RECT));
    return storeRect(lprcDst, .{ .left = @max(a.left, b.left), .top = @max(a.top, b.top), .right = @min(a.right, b.right), .bottom = @min(a.bottom, b.bottom) });
}

/// An empty rectangle adds nothing to the other.
pub fn stub_UnionRect(lprcDst: *align(1) user32.RECT, lprcSrc1: *align(1) const user32.RECT, lprcSrc2: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    const a = lprcSrc1.*;
    const b = lprcSrc2.*;
    if (stub_IsRectEmpty(&a) != 0) return storeRect(lprcDst, b);
    if (stub_IsRectEmpty(&b) != 0) return storeRect(lprcDst, a);
    return storeRect(lprcDst, .{ .left = @min(a.left, b.left), .top = @min(a.top, b.top), .right = @max(a.right, b.right), .bottom = @max(a.bottom, b.bottom) });
}

/// Cuts the second rectangle off the first where it covers a whole side: only
/// then the rest is a rectangle.
pub fn stub_SubtractRect(lprcDst: *align(1) user32.RECT, lprcSrc1: *align(1) const user32.RECT, lprcSrc2: *align(1) const user32.RECT) callconv(w32cc.WINAPI) i32 {
    var rest = lprcSrc1.*;
    var cut: user32.RECT = undefined;
    if (IntersectRect(&cut, lprcSrc1, lprcSrc2) != 0) {
        if (cut.top == rest.top and cut.bottom == rest.bottom) {
            if (cut.left == rest.left) rest.left = cut.right else if (cut.right == rest.right) rest.right = cut.left;
        } else if (cut.left == rest.left and cut.right == rest.right) {
            if (cut.top == rest.top) rest.top = cut.bottom else if (cut.bottom == rest.bottom) rest.bottom = cut.top;
        }
    }
    return storeRect(lprcDst, rest);
}

test "rectangle functions follow their contracts at the edges" {
    const rect = struct {
        fn f(left: i32, top: i32, right: i32, bottom: i32) user32.RECT {
            return .{ .left = left, .top = top, .right = right, .bottom = bottom };
        }
    }.f;
    var out: user32.RECT = undefined;
    // The union with an empty rectangle is the other one.
    try testing.expectEqual(@as(i32, 1), stub_UnionRect(&out, &rect(0, 0, 0, 0), &rect(5, 6, 7, 8)));
    try testing.expectEqual(rect(5, 6, 7, 8), out);
    try testing.expectEqual(@as(i32, 0), stub_UnionRect(&out, &rect(3, 3, 3, 9), &rect(0, 0, 0, 0)));
    try testing.expectEqual(rect(0, 0, 0, 0), out);
    for ([_][3]user32.RECT{
        .{ rect(0, 0, 10, 10), rect(-1, -1, 4, 11), rect(4, 0, 10, 10) },
        .{ rect(0, 0, 10, 10), rect(0, 6, 10, 10), rect(0, 0, 10, 6) },
        .{ rect(0, 0, 10, 10), rect(2, 2, 4, 11), rect(0, 0, 10, 10) }, // no rectangle left
        .{ rect(0, 0, 10, 10), rect(20, 0, 30, 10), rect(0, 0, 10, 10) },
        .{ rect(0, 0, 10, 10), rect(0, 0, 10, 10), rect(0, 0, 0, 0) },
    }) |case| {
        try testing.expectEqual(@intFromBool(case[2].right != 0), stub_SubtractRect(&out, &case[0], &case[1]));
        try testing.expectEqual(case[2], out);
    }
    out = rect(std.math.maxInt(i32), 0, 5, 5);
    try testing.expectEqual(@as(i32, 1), stub_OffsetRect(&out, 1, 0)); // wraps, as the addition of the CPU does
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), out.left);
    // A buffer may be both source and result.
    out = rect(0, 0, 4, 4);
    try testing.expectEqual(@as(i32, 1), IntersectRect(&out, &out, &rect(2, 2, 9, 9)));
    try testing.expectEqual(rect(2, 2, 4, 4), out);
}

test "system metrics are numbered as in winuser.h" {
    // SM_MOUSEPRESENT, SM_SWAPBUTTON, SM_DEBUG, SM_CLEANBOOT, SM_CXMINTRACK, SM_CXDOUBLECLK
    const expected = [6]i32{ 1, 0, 0, 0, 112, 4 };
    for ([6]i32{ 19, 23, 22, 67, 34, 36 }, expected) |index, value| try testing.expectEqual(value, GetSystemMetrics(index));
}

// --- Window/Class W variants ---

pub fn stub_FindWindowW(lpClassName: usize, lpWindowName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpClassName;
    _ = lpWindowName;
    if (trace.enable_tracing) trace.print("USER32: FindWindowW -> 0\n", .{});
    return 0; // not found
}

pub fn stub_FindWindowExW(hWndParent: usize, hWndChildAfter: usize, lpszClass: usize, lpszWindow: usize) callconv(w32cc.WINAPI) usize {
    _ = hWndParent;
    _ = hWndChildAfter;
    _ = lpszClass;
    _ = lpszWindow;
    return 0;
}

pub fn stub_GetUpdateRect(hWnd: usize, lpRect: usize, bErase: i32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = bErase;
    if (lpRect != 0) {
        const rect = @as(*user32.RECT, @ptrFromInt(trace.addr(lpRect)));
        rect.* = std.mem.zeroes(user32.RECT);
    }
    return 0; // no update region
}

/// The DC of a window with its frame. ReleaseDC shows what is drawn on the main window's,
/// of which the frontend has the menu bar and not the caption.
pub fn stub_GetWindowDC(hWnd: usize) callconv(w32cc.WINAPI) usize {
    const info = user32.snapshotWindowInfo(hWnd) orelse return windowDc(hWnd);
    if (isMain(hWnd)) return openFrameDc();
    if (!isOwnChild(&info)) return windowDc(hWnd);
    const hdc = child_frame_dc | hWnd;
    if (!gdi32.registerDc(hdc)) return windowDc(hWnd);
    const frame = childFrame(&info);
    gdi32.setDcArea(hdc, insetBy(placeIn(user32.activeTargetHwnd(), hWnd), .{ .left = -frame.left, .top = -frame.top, .right = -frame.right, .bottom = -frame.bottom }), false);
    _ = gdi32.setDcOrigin(hdc, 0, 0);
    var parts: [2]region.Buffer = undefined;
    var whole = info;
    whole.style &= ~@as(i32, 0x0200_0000); // WS_CLIPCHILDREN: the frame has none.
    gdi32.setDcClip(hdc, .visible, visiblePart(&whole, info.rect orelse .{}, &parts));
    return hdc;
}

// Window query / property / rect

pub fn stub_SetActiveWindow(hWnd: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: SetActiveWindow(0x{X})\n", .{hWnd});
    return user32.commandTarget(); // The previous one.
}

/// The parent of a child window or the owner of a popup; an overlapped window
/// reports neither.
pub fn GetParent(hWnd: usize) callconv(w32cc.WINAPI) usize {
    const info = user32.snapshotWindowInfo(hWnd) orelse return 0;
    const WS_POPUP: u32 = 0x8000_0000;
    return if ((@as(u32, @bitCast(info.style)) & (w32.WS_CHILD | WS_POPUP)) != 0) info.parent else 0;
}

pub fn stub_FindWindowA(lpClassName: usize, lpWindowName: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        const cls = if (lpClassName != 0 and lpClassName > 0xFFFF) trace.c_span(lpClassName) else "(null)";
        const name = if (lpWindowName != 0) trace.c_span(lpWindowName) else "(null)";
        trace.print("USER32: FindWindowA(class='{s}', name='{s}') -> 0\n", .{ cls, name });
    }
    return 0;
}

/// The text the window-text APIs report for `hWnd`, or null when the window
/// has none. GetWindowTextA and GetWindowTextLengthA both read it, so sizing a
/// buffer with the length API and filling it with the text API cannot disagree.
pub fn isEditHwnd(hWnd: usize) bool {
    if (hWnd == 0) return false; // Both hold 0 until their control exists.
    return hWnd == user32.getEditHwnd() or hWnd == user32.getRichEditHwnd();
}

fn windowText(hWnd: usize, out: []u8) ?[]u8 {
    // EDIT/RichEdit is not served here: its buffer is replaced by backend
    // threads, so callers copy it out via `copyEditText` (see below) instead
    // of borrowing a slice a concurrent `text_sync` can free.
    // Main window: the cached title (set via CreateWindowEx/SetWindowText).
    // Copied out under the same rule: a concurrent SetWindowText can
    // overwrite the title buffer (or a dialog/listbox read below can
    // swap-remove its slot) while the caller is still copying it to the
    // guest, so the borrowed-slice form is only safe inside the lock.
    if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
        return user32.copyMainWindowTitle(out) orelse null;
    }
    // Other controls (control-ization): dialog children, ListBox/ComboBox
    // selection text, and per-hwnd texts set via SetWindowTextA.
    const msg_mod = @import("message.zig");
    const text = out[0..msg_mod.getControlTextInto(hWnd, out).len];
    return if (text.len > 0) text else null;
}

/// Hands `hWnd`'s text to `copy` with the guest's buffer and count. No text is
/// the empty string: it reads back as a NUL and a length of 0.
pub fn getWindowText(window: usize, lpString: usize, nMaxCount: i32, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    const hWnd = combo_ex.textHolder(window);
    if (isEditHwnd(hWnd)) {
        const text = renderer.copyEditText(runtime.gpa());
        defer if (text.len > 0) runtime.gpa().free(text);
        return copy(text, lpString, nMaxCount);
    }
    var text_buf: [512]u8 = undefined;
    const whole = user32.hwnd_texts.dupe(runtime.gpa(), hWnd);
    defer runtime.gpa().free(whole);
    return copy(if (whole.len > text_buf.len) whole else windowText(hWnd, &text_buf) orelse "", lpString, nMaxCount);
}

/// The CP1252 length when the guest gave no buffer, else what was copied.
pub fn copyTextA(text: []const u8, lpString: usize, nMaxCount: i32) i32 {
    if (lpString == 0 or nMaxCount <= 0) return user32.ansiLen(text);
    return user32.copyAnsiToGuest(text, lpString, nMaxCount);
}

/// Wide twin of `copyTextA`: UTF-16 code units, not CP1252 bytes.
pub fn copyTextW(text: []const u8, lpString: usize, nMaxCount: i32) i32 {
    if (lpString == 0 or nMaxCount <= 0) return @intCast(text_utils.utf16Len(text));
    return user32.copyWideToGuest(text, lpString, nMaxCount);
}

pub fn stub_GetWindowTextA(hWnd: usize, lpString: usize, nMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    return getWindowText(hWnd, lpString, nMaxCount, copyTextA);
}

pub fn stub_GetWindowTextLengthA(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return getWindowText(hWnd, 0, 0, copyTextA);
}

/// Implementation status: Partially implemented (windowText source)
pub fn GetWindowTextW(hWnd: usize, lpString: usize, nMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    return getWindowText(hWnd, lpString, nMaxCount, copyTextW);
}

/// Implementation status: Partially implemented (windowText source)
pub fn GetWindowTextLengthW(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return getWindowText(hWnd, 0, 0, copyTextW);
}

const testing = std.testing;

test "relations between windows follow creation order" {
    const style: i32 = @bitCast(w32.WS_CHILD);
    const top: usize = 0x5A00;
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    user32.window_info_count = 0;
    // Destroying a window reorders the table, so the newest child may be first.
    for ([_]user32.WindowInfo{
        .{ .hwnd = 0x5A03, .style = style, .parent = top, .ctrl_id = 12 },
        .{ .hwnd = top, .parent = 0x5A10, .style = std.math.minInt(i32) }, // WS_POPUP: owned
        .{ .hwnd = 0x5A20, .parent = 0x5A10 }, // overlapped
        .{ .hwnd = 0x5A01, .style = style, .parent = top, .ctrl_id = -1 },
        .{ .hwnd = 0x5A02, .style = style, .parent = top, .ctrl_id = 11 },
        .{ .hwnd = 0x5A04, .style = style, .parent = 0x5A02, .ctrl_id = 13 },
    }) |info| {
        user32.window_info_table[user32.window_info_count] = info;
        user32.window_info_count += 1;
    }
    const all = WindowList.descendants(top);
    try testing.expectEqualSlices(usize, &.{ 0x5A01, 0x5A02, 0x5A03, 0x5A04 }, all.items[0..all.len]);
    try testing.expectEqual(@as(usize, 0x5A01), GetWindow(top, 5)); // GW_CHILD
    try testing.expectEqual(@as(usize, 0x5A01), GetTopWindow(top));
    try testing.expectEqual(@as(usize, 0x5A10), GetWindow(top, 4)); // GW_OWNER
    try testing.expectEqual(@as(usize, 0), GetWindow(0x5A02, 4));
    const siblings = [4]usize{ GetWindow(0x5A02, 0), GetWindow(0x5A02, 1), GetWindow(0x5A02, 2), GetWindow(0x5A02, 3) };
    try testing.expectEqual([4]usize{ 0x5A01, 0x5A03, 0x5A03, 0x5A01 }, siblings);
    try testing.expectEqual(@as(usize, 0), GetWindow(0x5A03, 2));
    try testing.expectEqual([3]i32{ 1, 1, 0 }, [3]i32{ IsChild(top, 0x5A04), IsChild(0x5A02, 0x5A04), IsChild(0x5A10, 0x5A04) });
    try testing.expectEqual([3]usize{ top, 0x5A10, 0 }, [3]usize{ GetParent(0x5A03), GetParent(top), GetParent(0x5A20) });
    try testing.expectEqual(@as(usize, 0x5A02), dialog.GetDlgItem(top, 11));
    try testing.expectEqual([2]i32{ -1, 12 }, [2]i32{ dialog.GetDlgCtrlID(0x5A01), dialog.GetDlgCtrlID(0x5A03) });
}

test "IsWindow is false once a window is destroyed" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const child = CreateWindowExA(0, @intFromPtr("Button"), @intFromPtr("OK"), w32.WS_CHILD, 1, 2, 30, 12, 0x456, 78, 0, 0);
    try testing.expectEqual([2]i32{ 1, 0 }, [2]i32{ IsWindow(child), IsWindow(0) });
    _ = stub_DestroyWindow(child);
    try testing.expectEqual(@as(i32, 0), IsWindow(child));
}

test "destroying a system control does not reach the main window's procedure" {
    const hwnd: usize = 0x1001D;
    const saved_proc = user32.getGlobalWndproc();
    defer user32.setGlobalWndproc(saved_proc);
    user32.setGlobalWndproc(0x401000);
    try std.testing.expectEqual(@as(usize, 0x401000), destroyProcOf(user32.getGlobalHwnd()));
    try std.testing.expectEqual(@as(usize, 0), destroyProcOf(hwnd));
    user32.setWndProc(hwnd, 0x402000);
    defer user32.removeWindowInfo(hwnd);
    try std.testing.expectEqual(@as(usize, 0x402000), destroyProcOf(hwnd));
}

test "window lists hold each window once, children below their parent" {
    const saved_table = user32.window_info_table;
    const saved_count = user32.window_info_count;
    const saved_hwnd = user32.getGlobalHwnd();
    defer {
        user32.window_info_table = saved_table;
        user32.window_info_count = saved_count;
        user32.setGlobalHwnd(saved_hwnd);
    }
    user32.window_info_count = 0;
    user32.setGlobalHwnd(0x123);
    for ([_][3]usize{
        .{ 0x123, 0, 0 },
        .{ 0x2001, 0x2000, w32.WS_CHILD }, // a grandchild listed before its parent
        .{ 0x2000, 0x123, w32.WS_CHILD },
        .{ 0x2002, 0x123, w32.WS_CHILD },
        .{ 0x457, 0, 0 },
        .{ 0x458, 0x123, 0 }, // owned, not a child
        .{ 0x2003, 0x2003, w32.WS_CHILD }, // its own parent
    }) |row| {
        user32.updateWindowInfo(row[0], .parent, row[1]);
        user32.updateWindowInfo(row[0], .style, @intCast(row[2]));
    }
    const top = WindowList.topLevel();
    try std.testing.expectEqualSlices(usize, &.{ 0x123, 0x457, 0x458 }, top.items[0..top.len]);
    const below = WindowList.descendants(0x123);
    try std.testing.expectEqualSlices(usize, &.{ 0x2000, 0x2002, 0x2001 }, below.items[0..below.len]);
    try std.testing.expectEqual(@as(usize, 0), WindowList.descendants(0x2003).len);
    try std.testing.expectEqual(@as(i32, 0), EnumThreadWindows(0xDEAD, 1, 0));
    try std.testing.expectEqual(@as(i32, 0), EnumWindows(0, 0));
}

test "window text: length and text APIs agree for a control with text" {
    const hWnd: usize = 0x7788;
    user32.hwnd_texts.set(hWnd, "Hello");
    defer user32.hwnd_texts.remove(hWnd);

    var buf: [64]u8 = @splat(0xFF);
    const copied = stub_GetWindowTextA(hWnd, @intFromPtr(&buf), @intCast(buf.len));
    try testing.expectEqualStrings("Hello", buf[0..@intCast(copied)]);
    try testing.expectEqual(@as(i32, copied), stub_GetWindowTextLengthA(hWnd));
}

test "window text: length and text APIs agree when there is no text" {
    const hWnd: usize = 0x7799;
    var buf: [8]u8 = @splat(0xFF);
    const copied = stub_GetWindowTextA(hWnd, @intFromPtr(&buf), @intCast(buf.len));
    try testing.expectEqual(@as(i32, 0), copied);
    try testing.expectEqual(@as(u8, 0), buf[0]);
    try testing.expectEqual(@as(i32, 0), stub_GetWindowTextLengthA(hWnd));
}

test "DestroyWindow drops focus held by the destroyed window" {
    const saved_focus = user32.getFocusedHwnd();
    const saved_edit = user32.getEditHwnd();
    const saved_rich = user32.getRichEditHwnd();
    defer {
        user32.setFocusedHwnd(saved_focus);
        user32.setEditHwnd(saved_edit);
        user32.setRichEditHwnd(saved_rich);
    }

    user32.setFocusedHwnd(0xABCD);
    user32.setEditHwnd(0xABCD);
    try testing.expectEqual(@as(i32, 1), stub_DestroyWindow(0xABCD));
    try testing.expectEqual(@as(usize, 0), user32.getFocusedHwnd());
    try testing.expectEqual(@as(usize, 0), user32.getEditHwnd());

    // A window that does not hold focus leaves the current focus alone.
    user32.setFocusedHwnd(0x1111);
    try testing.expectEqual(@as(i32, 1), stub_DestroyWindow(0x2222));
    try testing.expectEqual(@as(usize, 0x1111), user32.getFocusedHwnd());
}

/// Fully implemented for the windows that can be maximized, those in an MDICLIENT window.
pub fn IsZoomed(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(mdi.isZoomed(hWnd));
}

/// Partially implemented: `bRevert` changes nothing, and the menu of the main window, which
/// the desktop shows, is only a number.
pub fn stub_GetSystemMenu(hWnd: usize, bRevert: i32) callconv(w32cc.WINAPI) usize {
    _ = bRevert;
    if (trace.enable_tracing) trace.print("USER32: GetSystemMenu\n", .{});
    const own = mdi.systemMenu(hWnd);
    return if (own != 0) own else 0x00000BBB;
}

/// Partially implemented: the main window is hidden or normal, never minimized.
pub fn GetWindowPlacement(hWnd: usize, lpwndpl: usize) callconv(w32cc.WINAPI) i32 {
    if (lpwndpl == 0) return 0;
    const wp: *align(1) w32.WINDOWPLACEMENT = @ptrFromInt(trace.addr(lpwndpl));
    // That of a child is in its parent.
    const info = user32.snapshotWindowInfo(hWnd);
    const inside = if (info) |known| if (@as(u32, @bitCast(known.style)) & w32.WS_CHILD != 0) known.rect else null else null;
    var rect: user32.RECT = undefined;
    if (inside) |place| rect = if (mdi.isIconic(hWnd) or mdi.isZoomed(hWnd)) info.?.mdi.normal else place else _ = stub_GetWindowRect(hWnd, &rect);
    wp.* = .{
        // WS_VISIBLE: SW_SHOWNORMAL, else SW_HIDE.
        .showCmd = if (mdi.isIconic(hWnd)) 2 else if (mdi.isZoomed(hWnd)) 3 else @intCast(styleOf(hWnd) >> 28 & 1),
        .ptMinPosition = .{ .x = -1, .y = -1 },
        .ptMaxPosition = .{ .x = -1, .y = -1 },
        .rcNormalPosition = rect,
    };
    return 1;
}

pub fn SetWindowPlacement(hWnd: usize, lpwndpl: usize) callconv(w32cc.WINAPI) i32 {
    if (lpwndpl == 0) return 0;
    const wp: *align(1) const w32.WINDOWPLACEMENT = @ptrFromInt(trace.addr(lpwndpl));
    const rect = wp.rcNormalPosition;
    _ = stub_SetWindowPos(hWnd, 0, rect.left, rect.top, rect.right -| rect.left, rect.bottom -| rect.top, 0);
    _ = stub_ShowWindow(hWnd, @bitCast(wp.showCmd));
    return 1;
}

pub fn stub_ValidateRect(hWnd: usize, lpRect: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = lpRect;
    return 1;
}

/// A window shows only when each window it is inside of does.
pub fn IsWindowVisible(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    var hwnd = hWnd;
    for (0..user32.MAX_WINDOWS) |_| {
        const style = styleOf(hwnd);
        if ((style & user32.WS_VISIBLE) == 0) return 0;
        if (isMain(hwnd) or (style & w32.WS_CHILD) == 0) return 1;
        hwnd = (user32.snapshotWindowInfo(hwnd) orelse return 0).parent;
    }
    return 0;
}

pub fn stub_BringWindowToTop(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (isMain(hWnd)) return 1;
    raise(hWnd);
    mdi.raised(hWnd);
    user32.repaint();
    return 1;
}

/// A window related to `hWnd`; siblings are from the front to the back.
pub fn GetWindow(hWnd: usize, uCmd: u32) callconv(w32cc.WINAPI) usize {
    const GW_HWNDLAST = 1;
    const GW_HWNDNEXT = 2;
    const GW_HWNDPREV = 3;
    const GW_OWNER = 4;
    const GW_CHILD = 5;
    if (uCmd == GW_CHILD) {
        if (hWnd == 0) return 0;
        const list = WindowList.children(hWnd);
        return if (list.len == 0) 0 else list.items[0];
    }
    const info = user32.snapshotWindowInfo(hWnd);
    const is_child = if (info) |i| (@as(u32, @bitCast(i.style)) & w32.WS_CHILD) != 0 else false;
    const parent = if (info) |i| i.parent else 0;
    if (uCmd == GW_OWNER) return if (is_child) 0 else parent;
    if (uCmd > GW_OWNER) return 0;
    const list = WindowList.children(if (is_child) parent else 0);
    const siblings = list.items[0..list.len];
    const at = std.mem.findScalar(usize, siblings, hWnd) orelse return 0;
    return switch (uCmd) {
        GW_HWNDLAST => siblings[siblings.len - 1],
        GW_HWNDNEXT => if (at + 1 < siblings.len) siblings[at + 1] else 0,
        GW_HWNDPREV => if (at > 0) siblings[at - 1] else 0,
        else => siblings[0], // GW_HWNDFIRST
    };
}

pub fn GetTopWindow(hWnd: usize) callconv(w32cc.WINAPI) usize {
    const list = WindowList.children(hWnd);
    return if (list.len == 0) 0 else list.items[0];
}

pub fn GetWindowThreadProcessId(hWnd: usize, lpdwProcessId: usize) callconv(w32cc.WINAPI) u32 {
    _ = hWnd;
    // Same guest-visible ids GetCurrentProcessId/GetCurrentThreadId report,
    // so a guest comparing them across APIs sees one pair, and a replay
    // sees the same pair every run.
    const pid = @import("../../platform.zig").guest_process_id;
    if (lpdwProcessId != 0) {
        @as(*u32, @ptrFromInt(trace.addr(lpdwProcessId))).* = pid;
    }
    return @import("../kernel32/process.zig").main_thread_id;
}

const Prop = struct { hwnd: usize, name: []const u8, data: usize };
/// The properties of all windows; each owns its name. An atom is named "#n".
var props: std.ArrayList(Prop) = .empty;
var props_mutex: runtime.Mutex = .{};

fn propIndexLocked(hWnd: usize, name: []const u8) ?usize {
    for (props.items, 0..) |prop, i| {
        if (prop.hwnd == hWnd and text_utils.eqlIgnoreCaseName(prop.name, name)) return i;
    }
    return null;
}

fn propName(ptr: usize, wide: bool, buf: *[256]u8) []const u8 {
    return if (ptr <= 0xFFFF) std.mem.print(buf, "#{d}", .{ptr}) catch unreachable else user32.guestText(ptr, wide, buf);
}

fn setProp(hWnd: usize, lpString: usize, hData: usize, wide: bool) i32 {
    var buf: [256]u8 = undefined;
    const name = propName(lpString, wide, &buf);
    props_mutex.lock();
    defer props_mutex.unlock();
    if (propIndexLocked(hWnd, name)) |i| {
        props.items[i].data = hData;
        return 1;
    }
    const owned = runtime.gpa().dupe(u8, name) catch return 0;
    props.append(runtime.gpa(), .{ .hwnd = hWnd, .name = owned, .data = hData }) catch {
        runtime.gpa().free(owned);
        return 0;
    };
    return 1;
}

fn getProp(hWnd: usize, lpString: usize, wide: bool, remove: bool) usize {
    var buf: [256]u8 = undefined;
    const name = propName(lpString, wide, &buf);
    props_mutex.lock();
    defer props_mutex.unlock();
    const i = propIndexLocked(hWnd, name) orelse return 0;
    defer if (remove) runtime.gpa().free(props.swapRemove(i).name);
    return props.items[i].data;
}

fn removeProps(hWnd: usize) void {
    props_mutex.lock();
    defer props_mutex.unlock();
    var i = props.items.len;
    while (i > 0) {
        i -= 1;
        if (props.items[i].hwnd == hWnd) runtime.gpa().free(props.swapRemove(i).name);
    }
}

pub fn SetPropA(hWnd: usize, lpString: usize, hData: usize) callconv(w32cc.WINAPI) i32 {
    return setProp(hWnd, lpString, hData, false);
}

pub fn SetPropW(hWnd: usize, lpString: usize, hData: usize) callconv(w32cc.WINAPI) i32 {
    return setProp(hWnd, lpString, hData, true);
}

pub fn GetPropA(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) usize {
    return getProp(hWnd, lpString, false, false);
}

pub fn GetPropW(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) usize {
    return getProp(hWnd, lpString, true, false);
}

pub fn RemovePropA(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) usize {
    return getProp(hWnd, lpString, false, true);
}

pub fn RemovePropW(hWnd: usize, lpString: usize) callconv(w32cc.WINAPI) usize {
    return getProp(hWnd, lpString, true, true);
}

test "a window keeps its properties until they or it are removed" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const hwnd: usize = 0x5C10;
    runtime.init(std.Options.debug_io, testing.allocator, .empty);
    defer props.clearAndFree(testing.allocator);
    try testing.expectEqual(@as(i32, 1), SetPropA(hwnd, @intFromPtr("Data"), 7));
    try testing.expectEqual(@as(i32, 1), SetPropW(hwnd, @intFromPtr(L("data")), 8)); // the same one
    try testing.expectEqual(@as(i32, 1), SetPropA(hwnd, 0xC123, 9)); // by atom
    try testing.expectEqual([4]usize{ 8, 9, 0, 0 }, [4]usize{ GetPropA(hwnd, @intFromPtr("Data")), GetPropW(hwnd, 0xC123), GetPropA(hwnd, @intFromPtr("Other")), GetPropA(0x5C11, 0xC123) });
    try testing.expectEqual([2]usize{ 8, 0 }, [2]usize{ RemovePropW(hwnd, @intFromPtr(L("Data"))), GetPropA(hwnd, @intFromPtr("Data")) });
    _ = stub_DestroyWindow(hwnd);
    try testing.expectEqual(@as(usize, 0), GetPropA(hwnd, 0xC123));
}

test "a main window at the edge of the coordinates keeps its size" {
    const saved = [_]i32{ user32.getWindowX(), user32.getWindowY(), user32.getWindowWidth(), user32.getWindowHeight(), user32.getCurrentClientWidth(), user32.getCurrentClientHeight() };
    defer inline for (.{ user32.setWindowX, user32.setWindowY, user32.setWindowWidth, user32.setWindowHeight, user32.setCurrentClientWidth, user32.setCurrentClientHeight }, saved) |set, value| set(value);
    setWindowSize(360, 240, 0x00CF0000, 0);
    const client: user32.RECT = .{ .left = 0, .top = 0, .right = user32.getCurrentClientWidth(), .bottom = user32.getCurrentClientHeight() };
    for ([_]i32{ std.math.minInt(i32), std.math.minInt(i32) + 1, std.math.maxInt(i32) }) |at| {
        user32.setWindowX(at);
        user32.setWindowY(at);
        var rect: user32.RECT = undefined;
        _ = stub_GetClientRect(0, &rect);
        try testing.expectEqual(client, rect);
        _ = stub_GetWindowRect(0, &rect);
        try testing.expectEqual([2]i32{ 360, 240 }, [2]i32{ rect.right -% rect.left, rect.bottom -% rect.top });
        const area = clientArea(0);
        var point: w32.POINT = .{ .x = area.left, .y = area.top };
        if (comptime @import("../../platform.zig").host_pointers_fit_u32) {
            _ = stub_ScreenToClient(0, @intFromPtr(&point));
            try testing.expectEqual(w32.POINT{ .x = 0, .y = 0 }, point);
        }
    }
}

test "a child has a place, a style and a visibility of its own" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const child = CreateWindowExA(0, @intFromPtr("Static"), 0, w32.WS_CHILD | user32.WS_VISIBLE, 10, 20, 30, 40, 0x5C20, 5, 0, 0);
    defer _ = stub_DestroyWindow(child);
    const inner = CreateWindowExA(0, @intFromPtr("Static"), 0, w32.WS_CHILD | user32.WS_VISIBLE, 1, 2, 3, 4, child, 6, 0, 0);
    var rect: user32.RECT = undefined;
    _ = stub_GetClientRect(inner, &rect);
    try testing.expectEqual(user32.RECT{ .left = 0, .top = 0, .right = 3, .bottom = 4 }, rect);
    var point: w32.POINT = .{ .x = 0, .y = 0 };
    try testing.expectEqual(@as(i32, 2 << 16 | 1), MapWindowPoints(inner, child, @intFromPtr(&point), 1));
    try testing.expectEqual(w32.POINT{ .x = 1, .y = 2 }, point);
    const outer = clientArea(child);
    _ = stub_SetWindowPos(child, 0, 15, 26, 0, 0, w32.SWP_NOSIZE);
    try testing.expectEqual(offsetBy(outer, 5, 6), clientArea(child));
    try testing.expectEqual(outer.left + 6, clientArea(inner).left);

    try testing.expectEqual([3]i32{ 0, 0, 1 }, [3]i32{ EnableWindow(child, 0), IsWindowEnabled(child), EnableWindow(child, 1) });
    // The parent is no window, so nothing in it shows.
    try testing.expectEqual(@as(i32, 0), IsWindowVisible(inner));
    user32.updateWindowInfo(0x5C20, .style, @bitCast(user32.WS_VISIBLE));
    defer user32.removeWindowInfo(0x5C20);
    try testing.expectEqual(@as(i32, 1), IsWindowVisible(inner));
    try testing.expectEqual([2]i32{ 1, 0 }, [2]i32{ stub_ShowWindow(child, 0), IsWindowVisible(inner) });
}

test "siblings are in creation order until one is moved, and a window that paints is known" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    const parent = 0x5C30;
    for ([_]usize{ 0x5C31, 0x5C32, 0x5C33 }, 0..) |hwnd, i| user32.window_info_table[i] = .{ .hwnd = hwnd, .parent = parent, .style = @bitCast(w32.WS_CHILD) };
    user32.window_info_count = 3;
    const GW_HWNDNEXT = 2;
    const order = struct {
        fn order() [3]usize {
            const first = GetTopWindow(parent);
            const second = GetWindow(first, GW_HWNDNEXT);
            return .{ first, second, GetWindow(second, GW_HWNDNEXT) };
        }
    }.order;
    try testing.expectEqual([3]usize{ 0x5C31, 0x5C32, 0x5C33 }, order());
    restack(0x5C33, 0); // HWND_TOP
    try testing.expectEqual([3]usize{ 0x5C33, 0x5C31, 0x5C32 }, order());
    restack(0x5C33, 0x5C31);
    try testing.expectEqual([3]usize{ 0x5C31, 0x5C33, 0x5C32 }, order());
    restack(0x5C31, 1); // HWND_BOTTOM
    try testing.expectEqual([3]usize{ 0x5C33, 0x5C32, 0x5C31 }, order());

    try testing.expect(!hasPaintingChild());
    user32.window_info_table[0].proc = 0x402000;
    user32.window_info_table[0].class = 1;
    try testing.expect(!hasPaintingChild()); // hidden
    user32.window_info_table[0].style = @bitCast(w32.WS_CHILD | user32.WS_VISIBLE);
    try testing.expect(hasPaintingChild());
}

/// Retrieves a handle to the window that contains the specified point.
pub fn WindowFromPoint(x: i32, y: i32) callconv(w32cc.WINAPI) usize {
    const found = windowAt(x, y);
    if (trace.enable_tracing) trace.print("USER32: WindowFromPoint({d}, {d}) -> 0x{X}\n", .{ x, y, found });
    return found;
}

/// The innermost visible and enabled window at a point of the screen, or 0.
fn windowAt(x: i32, y: i32) usize {
    const list = WindowList.topLevel();
    const front = frontWindow();
    // The popups are in front of the main window, which the list starts with, the newest first.
    var hwnd = if (IsWindowVisible(front) != 0 and isWithin(front, x, y)) front else 0;
    var i = list.len;
    while (hwnd == 0 and i > 0) {
        i -= 1;
        if (IsWindowVisible(list.items[i]) != 0 and isWithin(list.items[i], x, y)) hwnd = list.items[i];
    }
    if (hwnd == 0) return 0;
    for (0..max_nesting) |_| {
        const inner = childAt(hwnd, x, y, CWP_SKIPINVISIBLE | CWP_SKIPDISABLED);
        if (inner == 0) break;
        hwnd = inner;
    }
    return hwnd;
}

fn isWithin(hwnd: usize, x: i32, y: i32) bool {
    var rect: user32.RECT = undefined;
    _ = stub_GetWindowRect(hwnd, &rect);
    return x >= rect.left and x < rect.right and y >= rect.top and y < rect.bottom;
}

const CWP_SKIPINVISIBLE = 1;
const CWP_SKIPDISABLED = 2;
const CWP_SKIPTRANSPARENT = 4;

/// The child in front at a point of the screen, or 0.
fn childAt(parent: usize, x: i32, y: i32, flags: u32) usize {
    const infos = user32.snapshotAllWindowInfo();
    var siblings: Siblings = .{ .infos = infos.entries[0..infos.count], .parent = parent, .to_front = false, .hidden = flags & CWP_SKIPINVISIBLE == 0 };
    while (siblings.next()) |info| {
        if (@as(u32, @bitCast(info.style)) & w32.WS_CHILD == 0) continue;
        if (flags & CWP_SKIPDISABLED != 0 and @as(u32, @bitCast(info.style)) & 0x08000000 != 0) continue;
        if (flags & CWP_SKIPTRANSPARENT != 0 and @as(u32, @bitCast(info.exstyle)) & 0x20 != 0) continue; // WS_EX_TRANSPARENT
        if (isWithin(info.hwnd, x, y)) return info.hwnd;
    }
    return 0;
}

/// The child at a point of the client area, `hWnd` where there is none, and 0
/// outside of the area.
/// Fully implemented
pub fn ChildWindowFromPointEx(hWnd: usize, x: i32, y: i32, flags: u32) callconv(w32cc.WINAPI) usize {
    const area = clientArea(hWnd);
    const at_x = area.left +% x;
    const at_y = area.top +% y;
    if (x < 0 or y < 0 or at_x >= area.right or at_y >= area.bottom) return 0;
    const found = childAt(hWnd, at_x, at_y, flags);
    return if (found != 0) found else hWnd;
}

/// Fully implemented
pub fn ChildWindowFromPoint(hWnd: usize, x: i32, y: i32) callconv(w32cc.WINAPI) usize {
    return ChildWindowFromPointEx(hWnd, x, y, 0);
}

/// Determines whether the specified window is a native Unicode window.
pub fn IsWindowUnicode(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: IsWindowUnicode(0x{X}) -> 0\n", .{hWnd});
    return 0;
}

test "SystemParametersInfo accepts packed nonclient metrics without overwriting neighbours" {
    var bytes: [2 + @sizeOf(w32.NONCLIENTMETRICSA)]u8 align(4) = @splat(0xaa);
    const data = bytes[1..][0..@sizeOf(w32.NONCLIENTMETRICSA)];
    try std.testing.expectEqual(@as(i32, 1), SystemParametersInfoA(w32.SPI_GETNONCLIENTMETRICS, @intCast(data.len), @ptrCast(data.ptr), 0));
    const metrics: *align(1) const w32.NONCLIENTMETRICSA = @ptrCast(data.ptr);
    try std.testing.expectEqual(@as(i32, 1), metrics.iBorderWidth);
    try std.testing.expectEqual(@as(i32, -11), metrics.lfCaptionFont.lfHeight);
    try std.testing.expectEqual(@as(u8, 0xaa), bytes[0]);
    try std.testing.expectEqual(@as(u8, 0xaa), bytes[bytes.len - 1]);
}

test "RegisterClassA duplicate registration fails, first class intact" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const RegisterClassA = @import("class.zig").RegisterClassA;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    const name = "IdemClass";
    var wc: w32.WNDCLASSA = .{ .lpszClassName = @as(u32, @truncate(@intFromPtr(name.ptr))), .lpfnWndProc = 0x1111 };
    const first = RegisterClassA(@intFromPtr(&wc));
    defer _ = classes.remove(name);
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(@as(u32, 0x1111), classes.find(name).?.class.lpfnWndProc);

    wc.lpfnWndProc = 0x2222;
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u16, 0), RegisterClassA(@intFromPtr(&wc)));
    try std.testing.expectEqual(@as(u32, ERROR_CLASS_ALREADY_EXISTS), kernel32_error.GetLastError());
    // The retry did not replace the first registration's window procedure.
    try std.testing.expectEqual(@as(u32, 0x1111), classes.find(name).?.class.lpfnWndProc);
}

test "GetWindowTextW copies UTF-16 units and its length agrees" {
    const hWnd: usize = 0x779A;
    user32.hwnd_texts.set(hWnd, "Hello");
    defer user32.hwnd_texts.remove(hWnd);

    var buf: [16]u16 = @splat(0xFFFF);
    const copied = GetWindowTextW(hWnd, @intFromPtr(&buf), @intCast(buf.len));
    try testing.expectEqual(@as(i32, 5), copied);
    try testing.expectEqual(@as(u16, 'H'), buf[0]);
    try testing.expectEqual(@as(u16, 0), buf[5]);
    try testing.expectEqual(@as(i32, 5), GetWindowTextLengthW(hWnd));
    try testing.expectEqual(@as(i32, copied), GetWindowTextLengthW(hWnd));

    // No text: empty string, zero length, NUL written.
    var empty_buf: [4]u16 = @splat(0xFFFF);
    try testing.expectEqual(@as(i32, 0), GetWindowTextW(0x779B, @intFromPtr(&empty_buf), @intCast(empty_buf.len)));
    try testing.expectEqual(@as(u16, 0), empty_buf[0]);
    try testing.expectEqual(@as(i32, 0), GetWindowTextLengthW(0x779B));
}

test "wideToUtf8Copy cuts on a code point boundary" {
    // "ab" + U+1F600 (F0 9F 98 80) + "cd" as UTF-16; a 4-byte buffer
    // byte-cut would keep half the emoji (F0 9F).
    var src = [_:0]u16{ 'a', 'b', 0xD83D, 0xDE00, 'c', 'd' };
    var buf: [4]u8 = @splat(0xFF);
    const got = wideToUtf8Copy(@intFromPtr(&src), &buf);
    try testing.expectEqualStrings("ab", got);
}

test "creating a standard control child returns and records its id" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const child = CreateWindowExA(0, @intFromPtr("Button"), @intFromPtr("OK"), w32.WS_CHILD, 1, 2, 30, 12, 0x456, 77, 0, 0);
    defer _ = stub_DestroyWindow(child);
    const info = user32.snapshotWindowInfo(child).?;
    try testing.expectEqual(@as(i32, 77), info.id);
    try testing.expectEqual(@as(usize, 0x456), info.parent);
}

test "SetWindowTextW sets the text of the window it names" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const child: usize = 0x779C;
    defer user32.hwnd_texts.remove(child);
    var title_buf: [512]u8 = undefined;
    const saved_title = user32.copyMainWindowTitle(&title_buf) orelse "";
    defer user32.setMainWindowTitle(saved_title);
    user32.setMainWindowTitle("Main");

    var out: [16]u16 = @splat(0xFFFF);
    try testing.expectEqual(@as(i32, 1), stub_SetWindowTextW(child, @intFromPtr(L("\u{0416}uk"))));
    try testing.expectEqual(@as(i32, 3), GetWindowTextW(child, @intFromPtr(&out), out.len));
    try testing.expectEqualSlices(u16, L("\u{0416}uk"), out[0..3]);
    try testing.expectEqual(@as(i32, 4), stub_GetWindowTextLengthA(0));

    try testing.expectEqual(@as(i32, 1), stub_SetWindowTextW(0, @intFromPtr(L("Title"))));
    try testing.expectEqual(@as(i32, 5), stub_GetWindowTextLengthA(0));
    // An empty string clears the text.
    try testing.expectEqual(@as(i32, 1), stub_SetWindowTextW(child, @intFromPtr(L(""))));
    try testing.expectEqual(@as(i32, 0), GetWindowTextLengthW(child));
}

test "WM_SETTEXT and WM_GETTEXT share the SetWindowText stores" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const message = @import("message.zig");
    const child: usize = 0x779D;
    defer user32.hwnd_texts.remove(child);
    var title_buf: [512]u8 = undefined;
    const saved_title = user32.copyMainWindowTitle(&title_buf) orelse "";
    defer user32.setMainWindowTitle(saved_title);

    // The dialog's own children, by the handle GetDlgItem gives for id 77.
    const created = CreateWindowExA(0, @intFromPtr("Static"), 0, w32.WS_CHILD, 0, 0, 9, 9, dialog.DIALOG_HWND, 77, 0, 0);
    defer _ = stub_DestroyWindow(created);
    const dialog_child = dialog.GetDlgItem(dialog.DIALOG_HWND, 77);
    try testing.expectEqual(created, dialog_child);
    var out: [16]u16 = @splat(0xFFFF);
    for ([_]usize{ child, dialog_child }) |hWnd| {
        try testing.expectEqual(@as(isize, 1), message.SendMessageW(hWnd, 0x000C, 0, @bitCast(@intFromPtr(L("caf\u{00E9}")))));
        try testing.expectEqual(@as(isize, 4), message.SendMessageW(hWnd, 0x000E, 0, 0));
        try testing.expectEqual(@as(isize, 4), message.SendMessageW(hWnd, 0x000D, out.len, @bitCast(@intFromPtr(&out))));
        try testing.expectEqualSlices(u16, L("caf\u{00E9}"), out[0..4]);
    }
    try testing.expectEqual(@as(isize, 1), message.SendMessageA(0, 0x000C, 0, @bitCast(@intFromPtr("Title"))));
    try testing.expectEqual(@as(i32, 5), stub_GetWindowTextLengthA(0));
    // A guest WndProc that forwards the message gets the same answers.
    try testing.expectEqual(@as(isize, 1), DefWindowProcW(0, 0x000C, 0, @bitCast(@intFromPtr(L("Other title")))));
    try testing.expectEqual(@as(isize, 11), stub_DefWindowProcA(0, 0x000E, 0, 0));
}

test "a new window whitens an 8bpp primary, not the framebuffer behind it" {
    const surface = @import("../gdi32/surface.zig");
    const Screen = struct {
        var indices: [8]u8 = undefined;
        // White is the color of index 3.
        const palette = [_]u32{ 0, 0xFF0000, 0x00FF00, 0xFFFFFF } ++ @as([252]u32, @splat(0));

        fn get() ?surface.Surface {
            return .{ .buf = &indices, .w = 4, .h = 2, .format = .index8, .palette = &palette, .is_screen = true };
        }
    };
    Screen.indices = @splat(1);
    const saved = surface.indexed_screen;
    defer surface.indexed_screen = saved;
    surface.indexed_screen = Screen.get;
    fillFramebuf(0xFFFFFF);
    try std.testing.expectEqual(@as([8]u8, @splat(3)), Screen.indices);
}

test "frame controls have two edges, and focus and inversion take themselves back" {
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    var px: [8 * 7]u32 = @splat(0xFF102030);
    const hdc = try drawing.testDc(&px, 8);
    const rc: w32.RECT = .{ .left = 1, .top = 1, .right = 7, .bottom = 6 };
    const lprc = @intFromPtr(&rc);

    const plain = px;
    for ([_]*const fn (usize, usize) callconv(w32cc.WINAPI) i32{ &stub_DrawFocusRect, &InvertRect }) |draw| {
        try testing.expectEqual(@as(i32, 1), draw(hdc, lprc));
        try testing.expect(!std.mem.eql(u32, &plain, &px));
        try testing.expectEqual(plain[0], px[0]);
        try testing.expectEqual(@as(i32, 1), draw(hdc, lprc));
        try testing.expectEqualSlices(u32, &plain, &px);
    }

    const DrawFrameControl = @import("frame_control.zig").DrawFrameControl;
    const DFC_BUTTON = 4;
    try testing.expectEqual(@as(i32, 1), DrawFrameControl(hdc, lprc, DFC_BUTTON, 0x10)); // DFCS_BUTTONPUSH
    const raised = px;
    try testing.expectEqual(@as(i32, 1), DrawFrameControl(hdc, lprc, DFC_BUTTON, 0x210)); // DFCS_PUSHED
    // Two edges at the top left and the bottom right, and the face between.
    const at = [_]usize{ 1 * 8 + 1, 2 * 8 + 2, 4 * 8 + 5, 5 * 8 + 6 };
    for (at, [_]usize{ at[3], at[2], at[1], at[0] }) |i, opposite| try testing.expectEqual(raised[i], px[opposite]);
    try testing.expectEqual(raised[3 * 8 + 3], px[3 * 8 + 4]);
    try testing.expectEqual(plain[0], px[0]);
}

test "a status bar takes the lowest rows of its parent" {
    const saved = .{ user32.window_info_table, user32.window_info_count };
    defer user32.window_info_table, user32.window_info_count = saved;
    user32.window_info_count = 0;
    for ([_]user32.WindowInfo{
        .{ .hwnd = 0x5B00, .parent = 0x5B10, .rect = .{ .left = 10, .top = 10, .right = 210, .bottom = 110 } },
        .{ .hwnd = 0x5B01, .parent = 0x5B00, .rect = .{ .left = 5, .top = 5, .right = 6, .bottom = 6 } },
    }, 0..) |info, i| user32.window_info_table[i] = info;
    user32.window_info_count = 2;
    dockStatusBar(0x5B01);
    const area = clientArea(0x5B00);
    const bar = user32.snapshotWindowInfo(0x5B01).?.rect.?;
    try testing.expectEqual([4]i32{ 0, area.bottom - area.top - 20, area.right - area.left, area.bottom - area.top }, [4]i32{ bar.left, bar.top, bar.right, bar.bottom });
}
