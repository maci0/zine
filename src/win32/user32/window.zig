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
const display = @import("display.zig");
const drawing = @import("../gdi32/drawing.zig");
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
    const Entry = struct {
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

// Check if an ANSI class name matches a target (case-insensitive)
fn ansiClassEql(class_ptr: usize, target: []const u8) bool {
    if (class_ptr == 0 or class_ptr <= 0xFFFF) return false;
    // Byte-wise ASCII folding misses NFC/NFD pairs and non-ASCII case;
    // the name comparison used for class identity folds code points.
    return text_utils.eqlIgnoreCaseName(trace.c_span(class_ptr), target);
}

/// CreateWindowEx arguments that reach the WndProc as the guest passed them.
pub const GuestCreateArgs = struct { class: usize, name: usize, instance: usize, param: usize };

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
    // Secondary top-level windows (e.g. Delphi secondary forms, TPUtilWindow,
    // WAVEMIX callback window) created after the main form exists get their own
    // unique HWND rather than aliasing onto main_hwnd (0x123).
    const is_secondary_toplevel = !is_child and user32.getGlobalHwnd() != 0 and user32.getMainFormCreated();
    if (!is_child and !is_secondary_toplevel) {
        const is_first_or_main = (user32.getGlobalHwnd() == 0) or !user32.getMainFormCreated();

        if (is_first_or_main) {
            user32.setWindowStyle(dwStyle);
            user32.setWindowExStyle(dwExStyle);
            // Windows places the window itself, and y has another meaning then.
            const default_place = x == w32.CW_USEDEFAULT;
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
            fillFramebufWhite();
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
            user32.setNeedsPaint(true);
        }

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
            info.style = @bitCast(dwStyle);
            info.exstyle = @bitCast(dwExStyle);
            info.parent = hWndParent;
            info.ctrl_id = @bitCast(@as(u32, @truncate(hMenu)));
            info.rect = .{ .left = x, .top = y, .right = x +| @max(nWidth, 0), .bottom = y +| @max(nHeight, 0) };
            if (class) |c| {
                info.class = c.atom;
                info.proc = c.class.lpfnWndProc;
            }
        }
    }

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

    if (is_edit or is_rich_edit) {
        // Multiline edit control: show native textarea in web UI. RichEdit
        // 1.0/2.0 uses the same text machinery (it is a superset of the edit
        // control) plus the EM_* rich messages.
        if (is_edit) user32.setEditHwnd(child_hwnd) else user32.setRichEditHwnd(child_hwnd);
        renderer.showEditControl((dwStyle & w32.ES_MULTILINE) != 0);
    } else if (class_name.len > 0 and class_name[0] != '?') {
        // Standard controls (BUTTON/STATIC) and common controls render as
        // native widgets in the web UI / FLTK. For standard controls the
        // command id reported back on click is the CONTROL ID (the hMenu
        // argument of CreateWindowEx), matching real Win32 WM_COMMAND.
        const is_std_control = isOneOf(class_name, &std_controls);
        const is_common_control = isOneOf(class_name, &common_controls);
        if (is_std_control or is_common_control) {
            const control_id: usize = if (is_std_control and hMenu != 0) hMenu else child_hwnd;
            // Store the control id so IsDialogMessage / GetDlgCtrlID can report
            // the WM_COMMAND id for the default button / tab navigation.
            user32.updateWindowInfo(child_hwnd, .id, @intCast(control_id));
            renderer.addControl(class_name, control_id, x, y, nWidth, nHeight, dwStyle, window_name);
            // Remember the class per-hwnd so SendMessage SB_*/PBM_* dispatch
            // (which share WM_USER numbers) can tell status bars from progress bars.
            const msg_mod = @import("message.zig");
            msg_mod.setControlClass(child_hwnd, class_name);
            // Ask the parent for the control's background color (WM_CTLCOLOR*)
            // and apply it to the renderer if a brush was returned.
            if (is_std_control) {
                _ = msg_mod.applyCtlColor(child_hwnd, class_name);
            }
        }
    }

    return child_hwnd;
}

const std_controls = [_][]const u8{ "Button", "Static", "ComboBox", "ListBox", "ScrollBar" };
const common_controls = [_][]const u8{
    "SysTabControl32", "SysListView32",     "msctls_statusbar32", "msctls_progress32", "SysTreeView32",  "SysHeader32",  "msctls_trackbar32",
    "msctls_updown32", "SysDateTimePick32", "SysMonthCal32",      "tooltips_class32",  "tooltips_class", "SysAnimate32",
};
/// System classes without a widget in the frontends.
const other_system_classes = [_][]const u8{
    "Edit",         "RichEdit",  "RICHEDIT20A",    "RICHEDIT20W",     "MDIClient",       "#32770",
    "SysLink",      "ComboLBox", "NativeFontCtl",  "RichEdit50W",     "ToolbarWindow32", "ReBarWindow32",
    "ComboBoxEx32", "SysPager",  "SysIPAddress32", "msctls_hotkey32",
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

fn fillFramebufWhite() void {
    const screen = @import("../gdi32/surface.zig").screenSurface();
    screen.fillRect(0, 0, @intCast(screen.w), @intCast(screen.h), 0xFFFFFF);
    // Ensure WM_ERASEBKGND fires on next BeginPaint to fill with correct color
    user32.setBgNeedsErase(true);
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
    if (isEditHwnd(hWnd)) {
        renderer.setEditTextFromSlice(text);
        renderer.setEditText(text);
        return 1;
    }
    if (trace.enable_tracing) trace.print("USER32: " ++ api ++ "('{s}')\n", .{text});
    if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
        user32.setMainWindowTitle(text);
        renderer.setTitle(text);
    } else if (hWnd == dialog.DIALOG_HWND) {
        user32.hwnd_texts.set(hWnd, text);
        renderer.setTitle(text);
    } else {
        user32.hwnd_texts.set(hWnd, text);
        renderer.updateControlText(@import("message.zig").controlIdOf(hWnd), text);
    }
    return 1;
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

/// The client area of a window on the screen. A child is all client area here:
/// the frontends draw its border inside.
pub fn clientArea(hWnd: usize) user32.RECT {
    const adj = user32.calcFrameAdjustments(user32.getWindowStyle(), user32.getWindowHasMenu(), user32.getWindowExStyle());
    const main_area = offsetBy(.{ .left = 0, .top = 0, .right = user32.getCurrentClientWidth(), .bottom = user32.getCurrentClientHeight() }, user32.getWindowX() +% adj.left, user32.getWindowY() +% adj.top);
    var area: ?user32.RECT = null;
    var hwnd = hWnd;
    // As many steps as windows: a cycle of parents ends too.
    for (0..user32.MAX_WINDOWS) |_| {
        const info = user32.snapshotWindowInfo(hwnd) orelse break;
        const rect = info.rect orelse break;
        area = if (area) |a| offsetBy(a, rect.left, rect.top) else rect;
        hwnd = info.parent;
    }
    return offsetBy(area orelse return main_area, main_area.left, main_area.top);
}

pub fn stub_GetClientRect(hWnd: usize, lpRect: *align(1) user32.RECT) callconv(w32cc.WINAPI) i32 {
    const area = clientArea(hWnd);
    lpRect.* = offsetBy(area, 0 -% area.left, 0 -% area.top);
    if (trace.enable_tracing) trace.print("USER32: GetClientRect({x}) -> {d}x{d}\n", .{ hWnd, lpRect.right, lpRect.bottom });
    return 1;
}

pub fn stub_GetWindowRect(hWnd: usize, lpRect: *align(1) user32.RECT) callconv(w32cc.WINAPI) i32 {
    const has_place = if (user32.snapshotWindowInfo(hWnd)) |info| info.rect != null else false;
    lpRect.* = if (has_place) clientArea(hWnd) else .{ .left = user32.getWindowX(), .top = user32.getWindowY(), .right = user32.getWindowX() +% user32.getWindowWidth(), .bottom = user32.getWindowY() +% user32.getWindowHeight() };
    if (trace.enable_tracing) trace.print("USER32: GetWindowRect({x}) -> {any}\n", .{ hWnd, lpRect.* });
    return 1;
}

pub fn stub_DefWindowProcA(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defWindowProc(hWnd, Msg, wParam, lParam, false);
}

pub fn DefWindowProcW(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
    return defWindowProc(hWnd, Msg, wParam, lParam, true);
}

fn defWindowProc(hWnd: usize, Msg: u32, wParam: usize, lParam: isize, wide: bool) isize {
    // WM_PAINT: call BeginPaint/EndPaint to validate the paint region
    if (Msg == 0x000F) { // WM_PAINT
        _ = stub_BeginPaint(hWnd, 0);
        _ = stub_EndPaint(0, 0);
        return 0;
    }

    // WM_ERASEBKGND: fill the client area with the class's hbrBackground
    if (Msg == 0x0014) { // WM_ERASEBKGND
        // All windows draw on the main one's surface: a child would erase that.
        if (!isMain(hWnd)) return 0;
        const hdc = wParam;
        // Without a class brush the application erases the window itself.
        const color = display.brushColor(user32.getWndclassBgBrush()) orelse return 0;
        if (drawing.getFramebufferForDc(hdc)) |fb| {
            fb.fillRect(0, 0, @intCast(fb.w), @intCast(fb.h), color);
            if (fb.is_screen) renderer.markScreenDirty();
        }
        return 1;
    }

    return switch (Msg) {
        0x0081 => 1, // WM_NCCREATE: must return TRUE to continue creation
        0x0001 => 0, // WM_CREATE: 0 = continue, -1 = fail
        0x0082 => 0, // WM_NCDESTROY
        0x000C => setGuestWindowText("WM_SETTEXT", hWnd, @bitCast(lParam), wide), // WM_SETTEXT
        0x000D => if (lParam == 0 or wParam == 0) 0 else @import("message.zig").getWindowText(hWnd, @bitCast(lParam), std.math.lossyCast(i32, wParam), wide), // WM_GETTEXT
        0x000E => @import("message.zig").getWindowText(hWnd, 0, 0, wide), // WM_GETTEXTLENGTH
        0x0084 => 1, // WM_NCHITTEST: HTCLIENT
        0x0112 => blk: { // WM_SYSCOMMAND: SC_CLOSE closes the window
            if (wParam & 0xFFF0 == 0xF060) _ = @import("message.zig").SendMessageA(hWnd, w32.WM_CLOSE, 0, 0);
            break :blk 0;
        },
        0x0010 => blk: { // WM_CLOSE: destroy the window (→ WM_DESTROY → PostQuitMessage)
            _ = stub_DestroyWindow(hWnd);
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

    if (trace.enable_tracing) trace.print("USER32: GetWindowLongA(hwnd={x}, index={d}) -> {x}\n", .{ hWnd, nIndex, @as(u32, @bitCast(result)) });
    return result;
}

pub fn stub_SetWindowLongA(hWnd: usize, nIndex: i32, dwNewLong: i32) callconv(w32cc.WINAPI) i32 {
    if (nIndex >= 0) return windowExtra(hWnd, nIndex, dwNewLong);
    const old = stub_GetWindowLongA(hWnd, nIndex);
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
                const new_proc = @as(usize, @bitCast(@as(isize, dwNewLong)));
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
    _ = hWndInsertAfter;
    if (trace.enable_tracing) trace.print("USER32: SetWindowPos(hwnd={x}, cx={d}, cy={d}, flags={x})\n", .{ hWnd, cx, cy, uFlags });

    const is_main_window = isMain(hWnd);
    if (is_main_window and (uFlags & SWP_NOMOVE) == 0) {
        user32.setWindowX(X);
        user32.setWindowY(Y);
    }

    if (is_main_window and (uFlags & w32.SWP_NOSIZE) == 0 and cx > 0 and cy > 0) {
        setWindowSize(cx, cy, user32.getWindowStyle(), user32.getWindowExStyle());
        if (trace.enable_tracing) trace.print("  -> client {d}x{d}\n", .{ user32.getCurrentClientWidth(), user32.getCurrentClientHeight() });

        renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
        renderer.setWindowPos(cx, cy, user32.getCurrentClientWidth(), user32.getCurrentClientHeight());

        // Send WM_SIZE synchronously so frameworks (e.g. Delphi VCL) see the
        // updated client dimensions before the next SetWindowPos call.
        const cw: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(user32.getCurrentClientWidth())))));
        const ch: u32 = @intCast(@as(u16, @truncate(@as(u32, @bitCast(user32.getCurrentClientHeight())))));
        const lparam: isize = @intCast((ch << 16) | cw);
        const wndproc = user32.windowProcOf(hWnd);
        if (wndproc != 0) {
            var err: u32 = 0;
            _ = user32.callWndProcSafe(wndproc, hWnd, w32.WM_SIZE, w32.SIZE_RESTORED, lparam, &err);
        } else {
            user32.postGenericMessage(w32.WM_SIZE, w32.SIZE_RESTORED, lparam);
        }
    } else if (!is_main_window) {
        placeChild(hWnd, X, Y, cx, cy, uFlags);
        // Child window: if it's the edit/rich-edit control, resize it in the renderer
        if ((hWnd == user32.getEditHwnd() or hWnd == user32.getRichEditHwnd()) and cx > 0 and cy > 0) {
            if (trace.enable_tracing) trace.print("  -> edit control resize to {d}x{d} at ({d},{d})\n", .{ cx, cy, X, Y });
            renderer.resizeEditControl(X, Y, cx, cy);
        }
    }

    return 1;
}

const SWP_NOMOVE: u32 = 0x0002;
const WS_VISIBLE: i32 = 0x10000000;

/// Moves a window inside its parent. One with a procedure hears of a new size.
fn placeChild(hWnd: usize, x: i32, y: i32, cx: i32, cy: i32, flags: u32) void {
    const SWP_SHOWWINDOW: u32 = 0x0040;
    const SWP_HIDEWINDOW: u32 = 0x0080;
    const proc = blk: {
        user32.window_info_mutex.lock();
        defer user32.window_info_mutex.unlock();
        const info = user32.findWindowInfoLocked(hWnd) orelse return;
        if ((flags & SWP_SHOWWINDOW) != 0) info.style |= WS_VISIBLE;
        if ((flags & SWP_HIDEWINDOW) != 0) info.style &= ~WS_VISIBLE;
        const old = info.rect orelse return;
        const left, const top = if ((flags & SWP_NOMOVE) != 0) .{ old.left, old.top } else .{ x, y };
        const width, const height = if ((flags & w32.SWP_NOSIZE) != 0) .{ old.right - old.left, old.bottom - old.top } else .{ @max(cx, 0), @max(cy, 0) };
        info.rect = .{ .left = left, .top = top, .right = left +| width, .bottom = top +| height };
        if (info.parent == 0 and width > 0 and height > 0) {
            if ((flags & SWP_SHOWWINDOW) != 0 or ((info.style & WS_VISIBLE) != 0 and user32.getActiveFormHwnd() == hWnd)) {
                user32.setActiveFormHwnd(hWnd);
                renderer.setResolution(@intCast(width), @intCast(height));
                user32.setNeedsPaint(true);
            } else if ((flags & SWP_HIDEWINDOW) != 0 and user32.getActiveFormHwnd() == hWnd) {
                user32.setActiveFormHwnd(0);
                if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
                    renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
                }
                user32.setNeedsPaint(true);
            }
        }
        if (width == old.right - old.left and height == old.bottom - old.top) return;
        break :blk info.proc;
    };
    if (proc == 0) return;
    var err: u32 = 0;
    _ = user32.callWndProcSafe(proc, hWnd, w32.WM_SIZE, w32.SIZE_RESTORED, @as(i32, @bitCast((@as(u32, @bitCast(cy)) << 16) | (@as(u32, @bitCast(cx)) & 0xFFFF))), &err);
}

pub fn stub_MoveWindow(hWnd: usize, X: i32, Y: i32, nWidth: i32, nHeight: i32, bRepaint: i32) callconv(w32cc.WINAPI) i32 {
    _ = bRepaint;
    return stub_SetWindowPos(hWnd, 0, X, Y, nWidth, nHeight, 0);
}

pub fn stub_ShowWindow(hWnd: usize, nCmdShow: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: ShowWindow(hwnd={x}, nCmdShow={d})\n", .{ hWnd, nCmdShow });

    if (!isMain(hWnd)) {
        var top_w: i32 = 0;
        var top_h: i32 = 0;
        var is_top = false;
        user32.window_info_mutex.lock();
        if (user32.findWindowInfoLocked(hWnd)) |info| {
            if (info.parent == 0) {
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
        user32.setNeedsPaint(true);
    }

    // When showing (not hiding), trigger a paint cycle and dispatch
    // WM_SIZE + WM_SHOWWINDOW so Delphi lays out controls
    if (nCmdShow != 0 and isMain(hWnd)) {
        user32.setNeedsPaint(true);
        // Dispatch WM_SHOWWINDOW(TRUE) to the WndProc
        const wndproc_addr = user32.windowProcOf(hWnd);
        if (wndproc_addr != 0) {
            var err: u32 = 0;
            _ = user32.callWndProcSafe(wndproc_addr, hWnd, 0x0018, 1, 0, &err); // WM_SHOWWINDOW
        }
    }
    return @intFromBool(setStyleBit(hWnd, user32.WS_VISIBLE, nCmdShow != 0));
}

/// Sets or clears a style bit and returns whether it was set.
fn setStyleBit(hWnd: usize, bit: u32, on: bool) bool {
    const old = styleOf(hWnd);
    const new = if (on) old | bit else old & ~bit;
    if (new != old) _ = stub_SetWindowLongA(hWnd, w32.GWL_STYLE, @bitCast(new));
    return (old & bit) != 0;
}

/// Style bits of a window, 0 for one that is unknown.
fn styleOf(hWnd: usize) u32 {
    if (isMain(hWnd)) return user32.getWindowStyle();
    return if (user32.snapshotWindowInfo(hWnd)) |info| @bitCast(info.style) else 0;
}

/// Where WM_DESTROY goes: the window's own procedure, else the class-wide one. A
/// system control that is not subclassed handles it itself: the main window's
/// procedure would take it for its own end and post WM_QUIT.
fn destroyProcOf(hwnd: usize) usize {
    if (user32.getWndProc(hwnd)) |proc| return proc;
    return if (isEditHwnd(hwnd) or @import("message.zig").hasControlClass(hwnd)) 0 else user32.getGlobalWndproc();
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
    // Send WM_DESTROY to WndProc so the app calls PostQuitMessage
    sendOwn(destroyProcOf(hWnd), hWnd, w32.WM_DESTROY);
    if (user32.getActiveFormHwnd() == hWnd) {
        user32.setActiveFormHwnd(0);
        if (user32.getCurrentClientWidth() > 0 and user32.getCurrentClientHeight() > 0) {
            renderer.setResolution(@intCast(user32.getCurrentClientWidth()), @intCast(user32.getCurrentClientHeight()));
        }
        user32.setNeedsPaint(true);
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
    for (doomed[0..doomed_count]) |dead| {
        user32.removeWindowInfo(dead);
        dialog.closePopup(dead);
        removeProps(dead);
        user32.hwnd_texts.remove(dead);
        @import("message.zig").releaseControlState(dead);
        @import("input.zig").killTimersForWindow(dead);
        if (user32.getFocusedHwnd() == dead) user32.setFocusedHwnd(0);
        if (user32.getEditHwnd() == dead) user32.setEditHwnd(0);
        if (user32.getRichEditHwnd() == dead) user32.setRichEditHwnd(0);
    }
    // Keyboard input is delivered to focused_hwnd. It must not point at a
    // window that no longer exists (cleared per doomed window above).
    return 1;
}

const WS_DISABLED: u32 = 0x0800_0000;

/// Partially implemented: the frontends do not show a control as disabled.
pub fn EnableWindow(hWnd: usize, bEnable: i32) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(setStyleBit(hWnd, WS_DISABLED, bEnable == 0));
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
    return 0x00010010;
}

pub fn stub_SetFocus(hWnd: usize) callconv(w32cc.WINAPI) usize {
    const prev = user32.getFocusedHwnd();
    if (!hook.allows(hook.HCBT_SETFOCUS, hWnd, prev)) return 0;
    user32.setFocusedHwnd(hWnd);
    if (trace.enable_tracing) trace.print("USER32: SetFocus({x}) prev={x}\n", .{ hWnd, prev });
    return prev;
}

pub fn stub_GetFocus() callconv(w32cc.WINAPI) usize {
    if (user32.getFocusedHwnd() == 0) return user32.getGlobalHwnd();
    return user32.getFocusedHwnd();
}

pub fn stub_IsIconic(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return 0;
}

pub fn stub_UpdateWindow(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("USER32: UpdateWindow\n", .{});
    // In real Windows, UpdateWindow always sends WM_PAINT if the window has an
    // invalid region. After CreateWindow, the entire client area is invalid.
    // Always dispatch WM_PAINT to the WndProc.
    const wndproc = if (isMain(hWnd)) user32.getGlobalWndproc() else user32.getWndProc(hWnd) orelse 0;
    if (wndproc != 0) {
        if (trace.enable_tracing) trace.print("USER32: UpdateWindow -> dispatching WM_PAINT to WndProc\n", .{});
        var err: u32 = 0;
        _ = user32.callWndProcSafe(wndproc, hWnd, w32.WM_PAINT, 0, 0, &err);
    }
    if (isMain(hWnd)) user32.setNeedsPaint(false);
    return 1;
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

pub fn stub_InvalidateRect(hWnd: usize, lpRect: usize, bErase: i32) callconv(w32cc.WINAPI) i32 {
    _ = .{ hWnd, lpRect };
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

pub fn stub_FillRect(hDC: usize, lprc: usize, hbr: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;
    const color = display.brushColor(hbr) orelse return 0;
    if (drawing.getFramebufferForDc(hDC)) |fb| {
        const origin = gdi32.getDcOrigin(hDC);
        const rect = @as(*align(1) const w32.RECT, @ptrFromInt(trace.addr(lprc)));
        fb.fillRect(rect.left +% origin.x, rect.top +% origin.y, rect.right -| rect.left, rect.bottom -| rect.top, color);
        if (fb.is_screen) renderer.markScreenDirty();
    }
    return 1;
}

/// Ensure the singleton window DC is registered. `registerDc` upserts
/// by handle under `gdi_mutex`, so calling it on every GetDC/BeginPaint/
/// GetWindowDC is idempotent and race-free.
fn ensureWindowDcRegistered() void {
    _ = gdi32.registerDc(0xDC123);
}

pub fn stub_GetDC(hWnd: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: GetDC(hwnd={x})\n", .{hWnd});
    ensureWindowDcRegistered();
    return 0xDC123;
}

pub fn stub_ReleaseDC(hWnd: usize, hDC: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = hDC;
    return 1;
}

pub fn stub_BeginPaint(hWnd: usize, lpPaint: usize) callconv(w32cc.WINAPI) usize {
    const hdc: usize = 0xDC123;

    // Register the window DC so SelectObject/drawing functions can resolve
    // its selected pen/brush/font. GetDC does this; BeginPaint must too, or
    // every drawing call falls back to default colors.
    ensureWindowDcRegistered();
    const is_top = isMain(hWnd) or (if (user32.snapshotWindowInfo(hWnd)) |info| info.parent == 0 else false);
    if (!is_top) {
        const root_hwnd = user32.activeTargetHwnd();
        const root_area = clientArea(root_hwnd);
        const child_area = clientArea(hWnd);
        _ = gdi32.setDcOrigin(hdc, child_area.left -% root_area.left, child_area.top -% root_area.top);
    } else {
        _ = gdi32.setDcOrigin(hdc, 0, 0);
    }

    // Erase first: PAINTSTRUCT says what is left to do.
    const erase = !isMain(hWnd) or user32.getBgNeedsErase();
    if (isMain(hWnd)) user32.setBgNeedsErase(false);
    const wndproc = user32.windowProcOf(hWnd);
    var err_flag: u32 = 0;
    const erased = !erase or wndproc != 0 and user32.callWndProcSafe(wndproc, hWnd, 0x0014, hdc, 0, &err_flag) != 0; // WM_ERASEBKGND

    if (lpPaint != 0) {
        const ps: *align(1) extern struct { hdc: u32, fErase: i32, rcPaint: user32.RECT, reserved: [40]u8 } = @ptrFromInt(trace.addr(lpPaint));
        ps.* = .{ .hdc = @truncate(hdc), .fErase = @intFromBool(!erased), .rcPaint = undefined, .reserved = @splat(0) };
        _ = stub_GetClientRect(hWnd, &ps.rcPaint);
    }
    if (trace.enable_tracing) trace.print("USER32: BeginPaint(hwnd={x}) -> dc={x}\n", .{ hWnd, hdc });
    return hdc;
}

/// Finds the topmost visible child/owned window whose client area contains (x, y)
/// relative to `root_hwnd`, returning the target HWND and its local coordinates.
pub fn hitTestMouse(root_hwnd: usize, x: i32, y: i32) struct { hwnd: usize, x: i32, y: i32 } {
    const root_area = clientArea(root_hwnd);
    const screen_x = root_area.left +% x;
    const screen_y = root_area.top +% y;
    const infos = user32.snapshotAllWindowInfo();
    var i: usize = infos.count;
    while (i > 0) {
        i -= 1;
        const info = &infos.entries[i];
        if (info.proc == 0 or info.hwnd == root_hwnd) continue;
        if (!isChildTreeVisible(info.hwnd, root_hwnd)) continue;
        const area = clientArea(info.hwnd);
        if (screen_x >= area.left and screen_x < area.right and
            screen_y >= area.top and screen_y < area.bottom)
        {
            return .{ .hwnd = info.hwnd, .x = screen_x -% area.left, .y = screen_y -% area.top };
        }
    }
    return .{ .hwnd = root_hwnd, .x = x, .y = y };
}

fn isChildTreeVisible(hwnd: usize, root_hwnd: usize) bool {
    var cur = hwnd;
    var depth: usize = 0;
    while (cur != 0 and cur != root_hwnd and depth < 32) : (depth += 1) {
        const info = user32.snapshotWindowInfo(cur) orelse return false;
        if ((info.style & WS_VISIBLE) == 0) return false;
        if (info.parent == 0) return false;
        cur = info.parent;
    }
    return cur == root_hwnd;
}

var painting_children: std.atomic.Value(bool) = .init(false);

pub fn stub_EndPaint(hWnd: usize, lpPaint: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpPaint;
    _ = gdi32.setDcOrigin(0xDC123, 0, 0);
    // Paint visible child controls after the root window has erased/drawn its own background.
    const root_hwnd = user32.activeTargetHwnd();
    if (hWnd == root_hwnd and !painting_children.swap(true, .acq_rel)) {
        defer painting_children.store(false, .release);
        const infos = user32.snapshotAllWindowInfo();
        for (infos.entries[0..infos.count]) |*info| {
            if (info.proc == 0 or info.hwnd == root_hwnd) continue;
            if (!isChildTreeVisible(info.hwnd, root_hwnd)) continue;
            if (trace.enable_tracing) trace.print("USER32: WM_PAINT dispatch child hwnd={x} proc={x}\n", .{ info.hwnd, info.proc });
            var err: u32 = 0;
            _ = user32.callWndProcSafe(info.proc, info.hwnd, w32.WM_PAINT, 0, 0, &err);
        }
        _ = gdi32.setDcOrigin(0xDC123, 0, 0);
    }
    // Flush any batched screen updates accumulated during BeginPaint..EndPaint
    renderer.flushScreenIfDirty();
    return 1;
}

// --- Scroll ---

pub fn stub_SetScrollInfo(hwnd: usize, nBar: i32, lpsi: usize, redraw: i32) callconv(w32cc.WINAPI) i32 {
    _ = hwnd;
    _ = nBar;
    _ = lpsi;
    _ = redraw;
    return 0;
}

pub fn stub_GetScrollInfo(hwnd: usize, nBar: i32, lpsi: usize) callconv(w32cc.WINAPI) i32 {
    _ = hwnd;
    _ = nBar;
    _ = lpsi;
    return 0;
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

pub fn stub_DrawEdge(hdc: usize, qrc: usize, edge: u32, grfFlags: u32) callconv(w32cc.WINAPI) i32 {
    if (qrc == 0) return 0;

    const fb = drawing.getFramebufferForDc(hdc) orelse return 0;
    const rc = @as(*w32.RECT, @ptrFromInt(trace.addr(qrc)));

    if (trace.enable_tracing) trace.print("USER32: DrawEdge(edge={x}, flags={x}, rect={d},{d},{d},{d})\n", .{ edge, grfFlags, rc.left, rc.top, rc.right, rc.bottom });

    // Win32 edge flags
    const BDR_RAISEDOUTER: u32 = 0x0001;
    const BDR_SUNKENOUTER: u32 = 0x0002;
    const BDR_RAISEDINNER: u32 = 0x0004;
    const BDR_SUNKENINNER: u32 = 0x0008;
    // Edge types (combinations)
    // EDGE_RAISED = BDR_RAISEDOUTER | BDR_RAISEDINNER = 0x0005
    // EDGE_SUNKEN = BDR_SUNKENOUTER | BDR_SUNKENINNER = 0x000A
    // EDGE_ETCHED = BDR_SUNKENOUTER | BDR_RAISEDINNER = 0x0006
    // EDGE_BUMP   = BDR_RAISEDOUTER | BDR_SUNKENINNER = 0x0009

    // Border flags
    const BF_MIDDLE: u32 = 0x0800;
    const BF_ADJUST: u32 = 0x2000;

    // Win2k system colors for 3D effects (COLORREF = 0x00BBGGRR)
    const highlight = display.GetSysColor(20); // COLOR_BTNHIGHLIGHT (#FFFFFF)
    const light = display.GetSysColor(22); // COLOR_3DLIGHT (#D4D0C8)
    const shadow = display.GetSysColor(16); // COLOR_BTNSHADOW (#808080)
    const dkshadow = display.GetSysColor(21); // COLOR_3DDKSHADOW (#404040)
    const face = display.GetSysColor(15); // COLOR_BTNFACE (#D4D0C8)

    // Determine outer and inner edge colors
    var outer_tl: u32 = face; // top-left color
    var outer_br: u32 = face; // bottom-right color
    var inner_tl: u32 = face;
    var inner_br: u32 = face;

    // Outer edge
    if ((edge & BDR_RAISEDOUTER) != 0) {
        outer_tl = light;
        outer_br = dkshadow;
    } else if ((edge & BDR_SUNKENOUTER) != 0) {
        outer_tl = shadow;
        outer_br = highlight;
    }

    // Inner edge
    if ((edge & BDR_RAISEDINNER) != 0) {
        inner_tl = highlight;
        inner_br = shadow;
    } else if ((edge & BDR_SUNKENINNER) != 0) {
        inner_tl = dkshadow;
        inner_br = light;
    }

    const has_outer = (edge & (BDR_RAISEDOUTER | BDR_SUNKENOUTER)) != 0;
    const has_inner = (edge & (BDR_RAISEDINNER | BDR_SUNKENINNER)) != 0;
    const sides = if (grfFlags & BF_RECT != 0) grfFlags else BF_RECT;

    var left = rc.left;
    var top = rc.top;
    var right = rc.right;
    var bottom = rc.bottom;

    // Fill middle if requested
    if ((grfFlags & BF_MIDDLE) != 0) {
        fb.fillRect(left, top, right - left, bottom - top, face);
    }

    if (has_outer) {
        fillBorder(fb, left, top, right, bottom, sides, outer_tl, outer_br);
        left += 1;
        top += 1;
        right -= 1;
        bottom -= 1;
    }
    if (has_inner) {
        fillBorder(fb, left, top, right, bottom, sides, inner_tl, inner_br);
        left += 1;
        top += 1;
        right -= 1;
        bottom -= 1;
    }

    // BF_ADJUST: shrink the rect to the interior
    if ((grfFlags & BF_ADJUST) != 0) {
        rc.left = left;
        rc.top = top;
        rc.right = right;
        rc.bottom = bottom;
    }

    if (fb.is_screen) renderer.markScreenDirty();
    return 1;
}

pub fn stub_DrawFocusRect(hDC: usize, lprc: usize) callconv(w32cc.WINAPI) i32 {
    _ = hDC;
    _ = lprc;
    return 1;
}

pub fn stub_FrameRect(hDC: usize, lprc: usize, hbr: usize) callconv(w32cc.WINAPI) i32 {
    if (lprc == 0) return 0;

    const fb = drawing.getFramebufferForDc(hDC) orelse return 0;
    const rc = @as(*const w32.RECT, @ptrFromInt(trace.addr(lprc)));

    const color = display.brushColor(hbr) orelse return 0;
    fillBorder(fb, rc.left, rc.top, rc.right, rc.bottom, BF_RECT, color, color);

    if (fb.is_screen) renderer.markScreenDirty();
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

    /// The children of `parent` in creation order; for 0 the top-level windows.
    fn children(parent: usize) WindowList {
        if (parent == 0) return topLevel();
        var list: WindowList = .{};
        user32.window_info_mutex.lock();
        for (user32.window_info_table[0..user32.window_info_count]) |*info| {
            if (info.parent == parent and info.hwnd != parent and (@as(u32, @bitCast(info.style)) & w32.WS_CHILD) != 0) list.append(info.hwnd);
        }
        user32.window_info_mutex.unlock();
        // Handles count up; destroying a window reorders the table.
        std.mem.sort(usize, list.items[0..list.len], {}, std.sort.asc(usize));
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

pub fn EnumDesktopWindows(hDesktop: usize, lpfn: usize, lParam: usize) callconv(w32cc.WINAPI) i32 {
    _ = hDesktop;
    return EnumWindows(lpfn, lParam);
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

pub fn stub_GetIconInfo(hIcon: usize, piconinfo: usize) callconv(w32cc.WINAPI) i32 {
    _ = hIcon;
    _ = piconinfo;
    return 0;
}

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

// --- Clipboard ---

pub fn stub_OpenClipboard(hWndNewOwner: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWndNewOwner;
    return 1;
}

pub fn stub_CloseClipboard() callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_EmptyClipboard() callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_GetClipboardData(uFormat: u32) callconv(w32cc.WINAPI) usize {
    _ = uFormat;
    return 0;
}

pub fn stub_SetClipboardData(uFormat: u32, hMem: usize) callconv(w32cc.WINAPI) usize {
    const CF_TEXT = 1;
    const CF_UNICODETEXT = 13;
    if ((uFormat == CF_TEXT or uFormat == CF_UNICODETEXT) and hMem > 0xFFFF) {
        const text = user32.dupGuestText(runtime.gpa(), hMem, uFormat == CF_UNICODETEXT) orelse return 0;
        defer runtime.gpa().free(text);
        renderer.setClipboard(text);
        // The clipboard may hold text that must not leave the machine (a copied
        // password, an address, a token), so the trace records the size of the
        // transfer, never its content.
        if (trace.enable_tracing) trace.print("USER32: SetClipboardData(text, {d} bytes)\n", .{text.len});
    }
    return hMem;
}

pub fn stub_IsClipboardFormatAvailable(format: u32) callconv(w32cc.WINAPI) i32 {
    _ = format;
    return 0;
}

pub fn stub_GetClipboardOwner() callconv(w32cc.WINAPI) usize {
    return 0;
}

// --- Caret ---

pub fn stub_CreateCaret(hWnd: usize, hBitmap: usize, nWidth: i32, nHeight: i32) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    _ = hBitmap;
    _ = nWidth;
    _ = nHeight;
    return 1;
}

pub fn stub_DestroyCaret() callconv(w32cc.WINAPI) i32 {
    return 1;
}

pub fn stub_SetCaretPos(X: i32, Y: i32) callconv(w32cc.WINAPI) i32 {
    _ = X;
    _ = Y;
    return 1;
}

pub fn stub_ShowCaret(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return 1;
}

pub fn stub_HideCaret(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return 1;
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

pub fn stub_GetWindowDC(hWnd: usize) callconv(w32cc.WINAPI) usize {
    // Same registration as GetDC: a DC handed out without a table entry
    // makes every later SelectObject/drawing call fall back to defaults.
    _ = hWnd;
    ensureWindowDcRegistered();
    return 0xDC123; // same as GetDC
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
pub fn getWindowText(hWnd: usize, lpString: usize, nMaxCount: i32, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    if (isEditHwnd(hWnd)) {
        const text = renderer.copyEditText(runtime.gpa());
        defer if (text.len > 0) runtime.gpa().free(text);
        return copy(text, lpString, nMaxCount);
    }
    var text_buf: [512]u8 = undefined;
    return copy(windowText(hWnd, &text_buf) orelse "", lpString, nMaxCount);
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
    const message = @import("message.zig");
    const hwnd: usize = 0x1001D;
    const saved_proc = user32.getGlobalWndproc();
    defer user32.setGlobalWndproc(saved_proc);
    user32.setGlobalWndproc(0x401000);
    try std.testing.expectEqual(@as(usize, 0x401000), destroyProcOf(hwnd));
    message.setControlClass(hwnd, "Button");
    defer message.releaseControlState(hwnd);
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

pub fn stub_IsZoomed(hWnd: usize) callconv(w32cc.WINAPI) i32 {
    _ = hWnd;
    return 0;
}

pub fn stub_GetSystemMenu(hWnd: usize, bRevert: i32) callconv(w32cc.WINAPI) usize {
    _ = hWnd;
    _ = bRevert;
    if (trace.enable_tracing) trace.print("USER32: GetSystemMenu\n", .{});
    return 0x00000BBB;
}

/// Partially implemented: a window is hidden or normal, never minimized.
pub fn GetWindowPlacement(hWnd: usize, lpwndpl: usize) callconv(w32cc.WINAPI) i32 {
    if (lpwndpl == 0) return 0;
    const wp: *align(1) w32.WINDOWPLACEMENT = @ptrFromInt(trace.addr(lpwndpl));
    var rect: user32.RECT = undefined;
    _ = stub_GetWindowRect(hWnd, &rect);
    wp.* = .{
        .showCmd = @intCast(styleOf(hWnd) >> 28 & 1), // WS_VISIBLE: SW_SHOWNORMAL, else SW_HIDE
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
    _ = hWnd;
    return 1;
}

/// A window related to `hWnd`; siblings are in creation order.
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

/// Retrieves a handle to the window that contains the specified point.
pub fn WindowFromPoint(x: i32, y: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("USER32: WindowFromPoint({d}, {d}) -> 0x{X}\n", .{ x, y, user32.getGlobalHwnd() });
    return user32.getGlobalHwnd();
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
    fillFramebufWhite();
    try std.testing.expectEqual(@as([8]u8, @splat(3)), Screen.indices);
}
