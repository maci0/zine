const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const window = @import("window.zig");
const kernel32_error = @import("../kernel32/error.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");

/// ERROR_CLASS_NOT_FOUND: UnregisterClassA of a name/atom never registered.
const ERROR_CLASS_NOT_FOUND: u32 = 1411;

/// The four RegisterClass calls: `class` with every string and handle still as
/// the guest gave it.
fn registerClass(class: w32.WNDCLASSEXA, wide: bool) u16 {
    var name_buf: [256]u8 = undefined;
    const name = user32.guestText(class.lpszClassName, wide, &name_buf);
    const RT_MENU = @import("../../pe_resources.zig").RT_MENU;
    const menu = if (class.lpszMenuName != 0) @import("resource.zig").find(RT_MENU, class.hInstance, class.lpszMenuName, wide) else null;
    // A repeat of a live name leaves the first registration as it is: a guest
    // retry (double-init, replayed setup) gets ERROR_CLASS_ALREADY_EXISTS.
    const atom = window.classes.add(name, &class, menu);
    if (trace.enable_tracing) trace.print("USER32: RegisterClass('{s}', wndproc={x}) -> {x}\n", .{ name, class.lpfnWndProc, atom });
    return atom;
}

/// The WNDCLASSEX of a plain WNDCLASS, which lacks its first and last field.
fn registerPlainClass(lpwc: usize, wide: bool) u16 {
    if (lpwc == 0) return 0;
    const wc: *align(1) const w32.WNDCLASSA = @ptrFromInt(trace.addr(lpwc));
    var class: w32.WNDCLASSEXA = .{};
    inline for (@typeInfo(w32.WNDCLASSA).@"struct".field_names) |name| @field(class, name) = @field(wc, name);
    return registerClass(class, wide);
}

fn registerExClass(lpwcx: usize, wide: bool) u16 {
    if (lpwcx == 0) return 0;
    return registerClass(@as(*align(1) const w32.WNDCLASSEXA, @ptrFromInt(trace.addr(lpwcx))).*, wide);
}

pub fn RegisterClassA(lpWndClass: usize) callconv(w32cc.WINAPI) u16 {
    return registerPlainClass(lpWndClass, false);
}

pub fn RegisterClassW(lpWndClass: usize) callconv(w32cc.WINAPI) u16 {
    return registerPlainClass(lpWndClass, true);
}

pub fn RegisterClassExA(lpwcx: usize) callconv(w32cc.WINAPI) u16 {
    return registerExClass(lpwcx, false);
}

pub fn RegisterClassExW(lpwcx: usize) callconv(w32cc.WINAPI) u16 {
    return registerExClass(lpwcx, true);
}

var next_registered_msg: u32 = 0xC000;
/// Guards `reg_msgs`/`reg_msg_count`/`next_registered_msg` below: registration
/// is check-then-insert, so concurrent guest threads could mint two ids for
/// one name (breaking the same-name-same-id contract) or lose an entry.
var reg_msg_mutex = @import("../../runtime.zig").Mutex{};

/// Registered message and clipboard format names → ids. Win32 guarantees an
/// identical string maps to a single id for the life of the process, and both
/// kinds share one id space, so a guest comparing two results of
/// `RegisterWindowMessage` (or one result against a clipboard format) gets the
/// same answer every time. The name is compared at full length: a name too long
/// for the entry keeps its id only for the call that made it, rather than
/// aliasing every other name with the same prefix onto one id.
const RegMsg = struct { name: [64]u8, len: u8, id: u32 };
var reg_msgs: [64]RegMsg = undefined;
var reg_msg_count: usize = 0;

/// Return the id for `name`, minting one on first use. `label` names the calling
/// API for the trace record.
fn registerMessageName(label: []const u8, name: []const u8) u32 {
    reg_msg_mutex.lock();
    defer reg_msg_mutex.unlock();
    for (reg_msgs[0..reg_msg_count]) |*e| {
        if (e.len == name.len and std.mem.eql(u8, e.name[0..e.len], name)) {
            if (trace.enable_tracing) trace.print("USER32: {s}('{s}') -> 0x{X} (cached)\n", .{ label, name, e.id });
            return e.id;
        }
    }
    const id = next_registered_msg;
    next_registered_msg += 1;
    if (name.len <= reg_msgs[0].name.len and reg_msg_count < reg_msgs.len) {
        const e = &reg_msgs[reg_msg_count];
        reg_msg_count += 1;
        @memcpy(e.name[0..name.len], name);
        e.len = @intCast(name.len);
        e.id = id;
    }
    if (trace.enable_tracing) trace.print("USER32: {s}('{s}') -> 0x{X}\n", .{ label, name, id });
    return id;
}

/// The name of a registered message or clipboard format in `buf`, "" for none.
pub fn registeredName(id: u32, buf: *[64]u8) []const u8 {
    reg_msg_mutex.lock();
    defer reg_msg_mutex.unlock();
    for (reg_msgs[0..reg_msg_count]) |*e| {
        if (e.id != id) continue;
        @memcpy(buf[0..e.len], e.name[0..e.len]);
        return buf[0..e.len];
    }
    return "";
}

fn nextRegisteredMsgId() u32 {
    reg_msg_mutex.lock();
    defer reg_msg_mutex.unlock();
    const id = next_registered_msg;
    next_registered_msg += 1;
    return id;
}

pub fn RegisterWindowMessageA(lpString: usize) callconv(w32cc.WINAPI) u32 {
    if (lpString != 0 and lpString > 0xFFFF) {
        return registerMessageName("RegisterWindowMessageA", trace.c_span(lpString));
    }
    return nextRegisteredMsgId();
}

pub fn RegisterWindowMessageW(lpString: usize) callconv(w32cc.WINAPI) u32 {
    if (lpString == 0) return nextRegisteredMsgId();
    return registerMessageName("RegisterWindowMessageW", window.wideToUtf8(lpString));
}

pub fn RegisterClipboardFormatA(lpszFormat: usize) callconv(w32cc.WINAPI) u32 {
    if (lpszFormat != 0 and lpszFormat > 0xFFFF) {
        return registerMessageName("RegisterClipboardFormatA", trace.c_span(lpszFormat));
    }
    return nextRegisteredMsgId();
}

pub fn RegisterClipboardFormatW(lpszFormat: usize) callconv(w32cc.WINAPI) u32 {
    if (lpszFormat == 0) return nextRegisteredMsgId();
    return registerMessageName("RegisterClipboardFormatW", window.wideToUtf8(lpszFormat));
}

/// Frees a registered class (RegisterClass[/Ex] -> UnregisterClass cycles
/// must recycle the bounded table instead of filling it once).
/// Implementation status: Partially implemented (frees table slot; no window check)
fn unregisterClass(lpClassName: usize, wide: bool) i32 {
    var name_buf: [256]u8 = undefined;
    // MAKEINTATOM: no name string to read. 0 is no atom, so it matches none.
    const removed = if (lpClassName <= 0xFFFF)
        window.classes.removeAtom(@intCast(lpClassName))
    else
        window.classes.remove(user32.guestText(lpClassName, wide, &name_buf));
    if (!removed) kernel32_error.SetLastError(ERROR_CLASS_NOT_FOUND);
    return @intFromBool(removed);
}

pub fn UnregisterClassA(lpClassName: usize, hInstance: usize) callconv(w32cc.WINAPI) i32 {
    _ = hInstance;
    return unregisterClass(lpClassName, false);
}

pub fn UnregisterClassW(lpClassName: usize, hInstance: usize) callconv(w32cc.WINAPI) i32 {
    _ = hInstance;
    return unregisterClass(lpClassName, true);
}

/// GCL_HMENU (-8): offset of the menu handle in WNDCLASS.
const GCL_HMENU: i32 = -8;
/// GCL_HBRBACKGROUND (-10): offset of the background brush in WNDCLASS.
const GCL_HBRBACKGROUND: i32 = -10;
/// GCL_STYLE (-16): WNDCLASS style field.
const GCL_STYLE: i32 = -16;
/// GCL_WNDPROC (-24): offset of the window procedure in WNDCLASS.
const GCL_WNDPROC: i32 = -24;
/// GCL_HMODULE (-2): offset of the instance handle in WNDCLASS.
const GCL_HMODULE: i32 = -2;

/// Reads one class field for GetClassLong from the class as registered. The
/// brush, and the procedure of a window of no known class, are the main
/// window's. Returns null for indices this layer does not track, so the caller
/// falls through to the per-window SetClassLong store.
fn trackedClassLong(hWnd: usize, nIndex: i32) ?u32 {
    return switch (nIndex) {
        GCL_WNDPROC => blk: {
            if (window.classOf(hWnd)) |c| break :blk c.class.lpfnWndProc;
            if (user32.getWndProc(hWnd)) |p| break :blk @truncate(p);
            break :blk @truncate(user32.getGlobalWndproc());
        },
        GCL_HBRBACKGROUND => user32.getWndclassBgBrush(),
        GCL_HMODULE => @truncate(@import("../kernel32/state.zig").main_module_handle),
        else => {
            const class = (window.classOf(hWnd) orelse return null).class;
            return switch (nIndex) {
                GCL_STYLE => class.style,
                -12 => class.hCursor,
                -14 => class.hIcon,
                -18 => @bitCast(class.cbWndExtra),
                -20 => @bitCast(class.cbClsExtra),
                -34 => class.hIconSm,
                else => null,
            };
        },
    };
}

/// SetClassLongA/W: stores a value in the window class structure and
/// returns the previous value.
/// Implementation status: Partially implemented (tracked fields + per-window store)
pub fn SetClassLongA(hWnd: usize, nIndex: i32, dwNewLong: u32) callconv(w32cc.WINAPI) u32 {
    // Previous value: a value stored by an earlier SetClassLong wins;
    // otherwise the tracked registration field (WndProc/brush/module).
    const stored_prev = user32.getClassLong(hWnd, nIndex);
    const prev: u32 = stored_prev orelse trackedClassLong(hWnd, nIndex) orelse 0;
    if (user32.setClassLong(hWnd, nIndex, dwNewLong) == null) {
        // Unstorable index (outside [-32,32)): fail rather than drop.
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        if (trace.enable_tracing) trace.print("USER32: SetClassLongA(hwnd={x}, index={d}) -> 0 (invalid index)\n", .{ hWnd, nIndex });
        return 0;
    }
    // Keep the tracked fields in sync so dispatch and paint see the new
    // class values, not just GetClassLong round-trips.
    switch (nIndex) {
        GCL_WNDPROC => {
            if (dwNewLong != 0) {
                user32.setWndProc(hWnd, dwNewLong);
                if (hWnd == user32.getGlobalHwnd() or hWnd == 0) {
                    user32.setGlobalWndproc(dwNewLong);
                }
            }
        },
        GCL_HBRBACKGROUND => user32.setWndclassBgBrush(dwNewLong),
        else => {},
    }
    if (trace.enable_tracing) trace.print("USER32: SetClassLongA(hwnd={x}, index={d}, val={x}) -> old={x}\n", .{ hWnd, nIndex, dwNewLong, prev });
    return prev;
}

/// Copies the class name of a window: the one registered, or a system control's.
/// Implementation status: Partially implemented (no name for dialogs)
fn getClassName(hWnd: usize, dst: usize, max: i32, comptime copy: fn ([]const u8, usize, i32) i32) i32 {
    var cls_buf: [64]u8 = undefined;
    if (window.classOf(hWnd)) |c| return copy(c.name(), dst, max);
    return copy(@import("message.zig").copyControlClass(hWnd, &cls_buf) orelse "", dst, max);
}

pub fn GetClassNameA(hWnd: usize, lpClassName: usize, nMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    return getClassName(hWnd, lpClassName, nMaxCount, window.copyTextA);
}

pub fn GetClassNameW(hWnd: usize, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    return getClassName(hWnd, lpString, cchMax, window.copyTextW);
}

/// GetClassLongA/W: returns a value from the WNDCLASS structure:
/// a value stored by SetClassLong, else the tracked registration field
/// (WndProc, background brush, module handle), else 0.
/// Implementation status: Partially implemented
pub fn GetClassLongA(hWnd: usize, nIndex: i32) callconv(w32cc.WINAPI) u32 {
    const stored = user32.getClassLong(hWnd, nIndex);
    const result: u32 = stored orelse trackedClassLong(hWnd, nIndex) orelse 0;
    if (trace.enable_tracing) trace.print("USER32: GetClassLongA(hwnd={x}, index={d}) -> {x}\n", .{ hWnd, nIndex, result });
    return result;
}

/// The window procedure of a system class, for a program that builds a class of its
/// own on it. With WM_NCCREATE the window becomes such a control, whatever its class
/// is called.
fn SystemProc(comptime name: []const u8, comptime wide: bool) type {
    return struct {
        const export_name = name ++ "WndProc" ++ if (wide) "W" else "A";

        fn proc(hWnd: usize, Msg: u32, wParam: usize, lParam: isize) callconv(w32cc.WINAPI) isize {
            const message = @import("message.zig");
            switch (Msg) {
                0x0081 => { // WM_NCCREATE
                    message.setControlClass(hWnd, name);
                    return 1;
                },
                0x0001 => return 0, // WM_CREATE
                else => return message.controlProc(hWnd, Msg, wParam, lParam, wide),
            }
        }
    };
}

/// The exports are not Windows' own, which keeps these procedures to itself: they
/// give the procedures an address the guest can call.
pub fn registerSystemProcs(environment: *@import("../../loader/env.zig").Environment, comptime dll: []const u8) !void {
    inline for (window.classes_with_procedure) |name| {
        inline for (.{ false, true }) |wide| {
            const System = SystemProc(name, wide);
            try environment.addBuiltinExportComptime(dll, System.export_name, System.proc);
        }
    }
}

/// Address of the procedure of the system class `name`, 0 for one without.
pub fn systemProc(name: []const u8, wide: bool) u32 {
    const process = @import("../kernel32/process.zig");
    inline for (window.classes_with_procedure) |known| if (std.ascii.eqlIgnoreCase(name, known)) {
        const export_name: [*:0]const u8 = if (wide) SystemProc(known, true).export_name else SystemProc(known, false).export_name;
        return @truncate(process.GetProcAddress(process.GetModuleHandleA(@intFromPtr("USER32.dll")), @intFromPtr(export_name)));
    };
    return 0;
}

/// Fills a WNDCLASS or WNDCLASSEX with a class as it was registered. A name nobody
/// registered fails, unless it is one of the system's.
/// Implementation status: Partially implemented: the procedure of an MDICLIENT and
/// of a dialog reads as the main window's.
fn getClassInfo(comptime Class: type, hInstance: usize, lpClassName: usize, lpWndClass: usize, wide: bool) i32 {
    var name_buf: [256]u8 = undefined;
    const name = if (lpClassName > 0xFFFF) user32.guestText(lpClassName, wide, &name_buf) else "";
    const entry = if (lpClassName > 0xFFFF) window.classes.find(name) else window.classes.findAtom(@intCast(lpClassName));
    const class: w32.WNDCLASSEXA = if (entry) |e| e.class else if (window.isSystemClass(name)) .{
        .lpfnWndProc = switch (systemProc(name, wide)) {
            0 => @truncate(user32.getGlobalWndproc()),
            else => |proc| proc,
        },
        .hInstance = @truncate(hInstance),
        .hCursor = @import("cursor.zig").arrow,
    } else {
        kernel32_error.SetLastError(ERROR_CLASS_NOT_FOUND);
        return 0;
    };
    if (lpWndClass != 0) {
        const out: *align(1) Class = @ptrFromInt(trace.addr(lpWndClass));
        inline for (@typeInfo(Class).@"struct".field_names) |field| {
            if (comptime !std.mem.eql(u8, field, "cbSize")) @field(out, field) = @field(class, field);
        }
    }
    return if (entry) |e| e.atom else 1;
}

pub fn GetClassInfoA(hInstance: usize, lpClassName: usize, lpWndClass: usize) callconv(w32cc.WINAPI) i32 {
    return getClassInfo(w32.WNDCLASSA, hInstance, lpClassName, lpWndClass, false);
}

pub fn GetClassInfoW(hInstance: usize, lpClassName: usize, lpWndClass: usize) callconv(w32cc.WINAPI) i32 {
    return getClassInfo(w32.WNDCLASSA, hInstance, lpClassName, lpWndClass, true);
}

pub fn GetClassInfoExA(hInstance: usize, lpszClass: usize, lpwcx: usize) callconv(w32cc.WINAPI) i32 {
    return getClassInfo(w32.WNDCLASSEXA, hInstance, lpszClass, lpwcx, false);
}

pub fn GetClassInfoExW(hInstance: usize, lpszClass: usize, lpwcx: usize) callconv(w32cc.WINAPI) i32 {
    return getClassInfo(w32.WNDCLASSEXA, hInstance, lpszClass, lpwcx, true);
}

test "GetClassNameA/W report the recorded control class" {
    const message = @import("message.zig");
    const hwnd: usize = 0x5A17;
    defer message.releaseControlState(hwnd);
    message.setControlClass(hwnd, "Button");

    var buf: [32]u8 = @splat(0xFF);
    const n = GetClassNameA(hwnd, @intFromPtr(&buf), @intCast(buf.len));
    try std.testing.expectEqual(@as(i32, 6), n);
    try std.testing.expectEqualStrings("Button", buf[0..@intCast(n)]);

    var wide: [16]u16 = @splat(0xFFFF);
    const wn = GetClassNameW(hwnd, @intFromPtr(&wide), @intCast(wide.len));
    try std.testing.expectEqual(@as(i32, 6), wn);
    try std.testing.expectEqual(@as(u16, 'B'), wide[0]);
    try std.testing.expectEqual(@as(u16, 0), wide[6]);

    // Unrecorded hwnd: empty name, NUL written, 0 returned.
    var empty_buf: [8]u8 = @splat(0xFF);
    try std.testing.expectEqual(@as(i32, 0), GetClassNameA(0x5A18, @intFromPtr(&empty_buf), @intCast(empty_buf.len)));
    try std.testing.expectEqual(@as(u8, 0), empty_buf[0]);
}

test "a registered message name keeps one id across calls" {
    const first = RegisterWindowMessageA(@intFromPtr("ZINE_REG_MSG_TEST"));
    const again = RegisterWindowMessageA(@intFromPtr("ZINE_REG_MSG_TEST"));
    try std.testing.expectEqual(first, again);

    const other = RegisterClipboardFormatA(@intFromPtr("ZINE_REG_MSG_TEST"));
    try std.testing.expectEqual(first, other);
    try std.testing.expect(RegisterWindowMessageA(@intFromPtr("ZINE_REG_MSG_OTHER")) != first);
}

test "menu item state is keyed by menu and id together" {
    const menu = @import("menu.zig");
    const first = menu.CreateMenu();
    const second = menu.CreateMenu();
    _ = menu.CheckMenuItem(first, 7, 0x0008);
    _ = menu.CheckMenuItem(second, 8, 0x0008);
    try std.testing.expectEqual(@as(u32, 0x0008), menu.GetMenuState(first, 7, 0));
    try std.testing.expectEqual(@as(u32, 0), menu.GetMenuState(first, 8, 0));
    try std.testing.expectEqual(@as(u32, 0x0008), menu.GetMenuState(second, 8, 0));
    _ = menu.stub_DestroyMenu(first);
    try std.testing.expectEqual(@as(u32, 0), menu.GetMenuState(first, 7, 0));
}

test "UnregisterClassA frees the slot so re-registering succeeds" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    var wc: w32.WNDCLASSEXA = .{ .lpszClassName = @as(u32, @truncate(@intFromPtr("CycleExClass".ptr))) };
    const first = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(@as(i32, 1), UnregisterClassA(@intFromPtr("CycleExClass"), 0));
    try std.testing.expect(RegisterClassExA(@intFromPtr(&wc)) != 0);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), UnregisterClassA(@intFromPtr("NoSuchClassZine"), 0));
    try std.testing.expectEqual(ERROR_CLASS_NOT_FOUND, kernel32_error.GetLastError());
}

test "RegisterClassExA duplicate registration fails and keeps the atom" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    // Save/restore the whole table: resetting only the count would orphan
    // entries of other tests and leave this test's behind.
    const saved_classes = window.classes;
    defer window.classes = saved_classes;
    window.classes.count = 0;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    const name = "IdempotentExClass";
    var wc: w32.WNDCLASSEXA = .{ .lpszClassName = @as(u32, @truncate(@intFromPtr(name.ptr))) };
    const first = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(first != 0);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u16, 0), RegisterClassExA(@intFromPtr(&wc)));
    try std.testing.expectEqual(window.ERROR_CLASS_ALREADY_EXISTS, kernel32_error.GetLastError());
    // Case-insensitive repeat is the same class.
    wc.lpszClassName = @as(u32, @truncate(@intFromPtr("idempotentexclass".ptr)));
    try std.testing.expectEqual(@as(u16, 0), RegisterClassExA(@intFromPtr(&wc)));
    // A different name is a different class with a different atom.
    wc.lpszClassName = @as(u32, @truncate(@intFromPtr("OtherExClass".ptr)));
    const other = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(other != 0 and other != first);
}

test "GetClassLong/SetClassLong round-trip and report the previous value" {
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    const saved_proc = user32.getGlobalWndproc();
    const saved_brush = user32.getWndclassBgBrush();
    defer {
        user32.setGlobalWndproc(saved_proc);
        user32.setWndclassBgBrush(saved_brush);
    }

    const hwnd: usize = 0xC1A55;
    defer user32.removeWindowInfo(hwnd);

    // Untracked index with nothing stored reads 0 (no fabricated field).
    try std.testing.expectEqual(@as(u32, 0), GetClassLongA(hwnd, GCL_HMENU));

    // Store, then read back; the second store reports the first value.
    try std.testing.expectEqual(@as(u32, 0), SetClassLongA(hwnd, GCL_HMENU, 0x1234));
    try std.testing.expectEqual(@as(u32, 0x1234), GetClassLongA(hwnd, GCL_HMENU));
    try std.testing.expectEqual(@as(u32, 0x1234), SetClassLongA(hwnd, GCL_HMENU, 0x5678));
    try std.testing.expectEqual(@as(u32, 0x5678), GetClassLongA(hwnd, GCL_HMENU));

    // Per-window: another hwnd does not see this window's store.
    try std.testing.expectEqual(@as(u32, 0), GetClassLongA(hwnd + 1, GCL_HMENU));

    // Style is a plain stored long (untracked at registration).
    try std.testing.expectEqual(@as(u32, 0), SetClassLongA(hwnd, GCL_STYLE, 0x8000));
    try std.testing.expectEqual(@as(u32, 0x8000), GetClassLongA(hwnd, GCL_STYLE));

    // WndProc: previous value is the tracked class proc (0 here), and a
    // later Get returns the stored proc, which dispatch also sees.
    try std.testing.expectEqual(@as(u32, 0), SetClassLongA(hwnd, GCL_WNDPROC, 0xBEEF));
    try std.testing.expectEqual(@as(u32, 0xBEEF), GetClassLongA(hwnd, GCL_WNDPROC));
    try std.testing.expectEqual(@as(?usize, 0xBEEF), user32.getWndProc(hwnd));

    // Background brush: tracked at registration, SetClassLong updates it.
    user32.setWndclassBgBrush(0xAAAA);
    try std.testing.expectEqual(@as(u32, 0xAAAA), GetClassLongA(hwnd + 2, GCL_HBRBACKGROUND));
    try std.testing.expectEqual(@as(u32, 0xAAAA), SetClassLongA(hwnd, GCL_HBRBACKGROUND, 0xBBBB));
    try std.testing.expectEqual(@as(u32, 0xBBBB), user32.getWndclassBgBrush());
    try std.testing.expectEqual(@as(u32, 0xBBBB), GetClassLongA(hwnd, GCL_HBRBACKGROUND));

    // Out-of-range index fails with ERROR_INVALID_PARAMETER, stores nothing.
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u32, 0), SetClassLongA(hwnd, 999, 1));
    try std.testing.expectEqual(@as(u32, 87), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(u32, 0), GetClassLongA(hwnd, 999));
}

test "GetClassInfoA fills WNDCLASSA at its own offsets" {
    const saved_proc = user32.getGlobalWndproc();
    defer user32.setGlobalWndproc(saved_proc);
    user32.setGlobalWndproc(0x401000);
    // style, lpfnWndProc, cbClsExtra, cbWndExtra, hInstance, hIcon, hCursor,
    // hbrBackground, lpszMenuName, lpszClassName
    var raw: [10]u32 = @splat(0xCCCCCCCC);
    try std.testing.expectEqual(@as(i32, 1), GetClassInfoA(0x400000, @intFromPtr("Edit"), @intFromPtr(&raw)));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x401000, 0, 0, 0x400000, 0, @import("cursor.zig").arrow, 0, 0, 0 }, &raw);
}
