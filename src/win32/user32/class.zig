const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const window = @import("window.zig");
const kernel32_error = @import("../kernel32/error.zig");
const text_utils = @import("../../text_utils.zig");
const user32 = @import("state.zig");

/// ERROR_CLASS_ALREADY_EXISTS: a repeat registration of a live class name.
const ERROR_CLASS_ALREADY_EXISTS: u32 = 1410;
/// ERROR_CLASS_NOT_FOUND: UnregisterClassA of a name/atom never registered.
const ERROR_CLASS_NOT_FOUND: u32 = 1411;

/// Registered class names (Ex variants share the table with RegisterClassA
/// in window.zig): a duplicate create fails with 0 +
/// ERROR_CLASS_ALREADY_EXISTS and leaves the first registration's window
/// procedure in place, so a guest retry (double-init, replayed setup)
/// cannot silently replace the class every window of that type uses.
/// Bounded table: past capacity a new name is not recorded and gets a
/// fresh atom each time, as before this table existed.
const MAX_REGISTERED_CLASSES_EX = 128;
const RegisteredClassNameEx = struct { buf: [255]u8 = @splat(0), len: usize = 0, atom: u16 = 0 };
var registered_classes_ex: [MAX_REGISTERED_CLASSES_EX]RegisteredClassNameEx = @splat(.{});
var registered_class_count_ex: usize = 0;
var next_class_atom_ex: u16 = 0xD000;
/// Guards this table + atom counter; same check-then-insert race as the
/// plain table in window.zig. The cross-table check in `findRegisteredClassEx`
/// runs after this lock is released, so no path holds both table locks.
var class_table_ex_mutex = @import("../../runtime.zig").Mutex{};

fn findRegisteredClassEx(name: []const u8) ?u16 {
    if (name.len == 0) return null;
    class_table_ex_mutex.lock();
    defer class_table_ex_mutex.unlock();
    for (registered_classes_ex[0..registered_class_count_ex]) |*entry| {
        if (text_utils.eqlIgnoreCaseName(entry.buf[0..entry.len], name)) return entry.atom;
    }
    return null;
}

/// Ex-table lookup plus the plain table in window.zig, in two separate
/// critical sections so neither lock is held while taking the other.
fn findRegisteredClassAny(name: []const u8) ?u16 {
    if (findRegisteredClassEx(name)) |atom| return atom;
    return window.findRegisteredClass(name);
}

fn allocClassAtomEx(name: []const u8) u16 {
    class_table_ex_mutex.lock();
    defer class_table_ex_mutex.unlock();
    if (name.len != 0) {
        for (registered_classes_ex[0..registered_class_count_ex]) |*entry| {
            if (text_utils.eqlIgnoreCaseName(entry.buf[0..entry.len], name)) return entry.atom;
        }
    }
    // Lowest free Ex-range atom (see window.zig allocClassAtom): a
    // marching u16 counter wraps into a live atom after 0x3000 cycles.
    var atom: ?u16 = null;
    var cand: u32 = 0xD000;
    while (cand <= 0xFFFF) : (cand += 1) {
        const c: u16 = @intCast(cand);
        var used = false;
        for (registered_classes_ex[0..registered_class_count_ex]) |*entry| {
            if (entry.atom == c) {
                used = true;
                break;
            }
        }
        if (!used) {
            atom = c;
            break;
        }
    }
    const got = atom orelse return 0;
    next_class_atom_ex = got +% 1;
    const atom_val = got;
    if (name.len > 0 and name.len <= 255 and registered_class_count_ex < MAX_REGISTERED_CLASSES_EX) {
        const entry = &registered_classes_ex[registered_class_count_ex];
        @memcpy(entry.buf[0..name.len], name);
        entry.len = name.len;
        entry.atom = atom_val;
        registered_class_count_ex += 1;
    }
    _ = window;
    return atom_val;
}

fn classAlreadyExistsEx() u16 {
    kernel32_error.SetLastError(ERROR_CLASS_ALREADY_EXISTS);
    return 0;
}

/// Create or open a window class (extended). Implementation status: Partially implemented
pub fn RegisterClassExA(lpwcx: usize) callconv(w32cc.WINAPI) u16 {
    if (lpwcx == 0) return classAlreadyExistsEx();
    const wc: *const w32.WNDCLASSEXA = @ptrFromInt(trace.addr(lpwcx));
    const name = if (wc.lpszClassName != 0) trace.c_span(wc.lpszClassName) else "";
    if (findRegisteredClassAny(name) != null) {
        if (trace.enable_tracing) trace.print("USER32: RegisterClassExA('{s}') -> already exists\n", .{name});
        return classAlreadyExistsEx();
    }
    if (trace.enable_tracing) trace.print("USER32: RegisterClassExA('{s}')\n", .{name});
    return allocClassAtomEx(name);
}

/// Wide twin of RegisterClassExA. Implementation status: Partially implemented
pub fn RegisterClassExW(lpwcx: usize) callconv(w32cc.WINAPI) u16 {
    if (lpwcx == 0) return classAlreadyExistsEx();
    const wc: *const w32.WNDCLASSEXA = @ptrFromInt(trace.addr(lpwcx));
    const name = if (wc.lpszClassName != 0) window.wideToUtf8(wc.lpszClassName) else "";
    // wideToUtf8 returns a slice into a shared buffer valid until the next
    // call; copy into a stack buffer before the recorded-name compare.
    var name_buf: [256]u8 = undefined;
    const n = text_utils.truncateUtf8(name, name_buf.len).len;
    @memcpy(name_buf[0..n], name[0..n]);
    if (findRegisteredClassAny(name_buf[0..n]) != null) {
        if (trace.enable_tracing) trace.print("USER32: RegisterClassExW -> already exists\n", .{});
        return classAlreadyExistsEx();
    }
    if (trace.enable_tracing) trace.print("USER32: RegisterClassExW('{s}')\n", .{name_buf[0..n]});
    return allocClassAtomEx(name_buf[0..n]);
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

/// Swap-remove an Ex-table class by name. Mirrors window.zig's plain table.
fn removeRegisteredClassEx(name: []const u8) bool {
    if (name.len == 0) return false;
    class_table_ex_mutex.lock();
    defer class_table_ex_mutex.unlock();
    var i: usize = 0;
    while (i < registered_class_count_ex) : (i += 1) {
        if (!text_utils.eqlIgnoreCaseName(registered_classes_ex[i].buf[0..registered_classes_ex[i].len], name)) continue;
        registered_class_count_ex -= 1;
        if (i != registered_class_count_ex) registered_classes_ex[i] = registered_classes_ex[registered_class_count_ex];
        return true;
    }
    return false;
}

fn removeRegisteredClassExByAtom(atom: u16) bool {
    class_table_ex_mutex.lock();
    defer class_table_ex_mutex.unlock();
    var i: usize = 0;
    while (i < registered_class_count_ex) : (i += 1) {
        if (registered_classes_ex[i].atom != atom) continue;
        registered_class_count_ex -= 1;
        if (i != registered_class_count_ex) registered_classes_ex[i] = registered_classes_ex[registered_class_count_ex];
        return true;
    }
    return false;
}

/// Frees a registered class (RegisterClass[/Ex] -> UnregisterClass cycles
/// must recycle the bounded tables instead of filling them once).
/// Implementation status: Partially implemented (frees table slot; no window check)
pub fn stub_UnregisterClassA(lpClassName: usize, hInstance: usize) callconv(w32cc.WINAPI) i32 {
    _ = hInstance;
    if (lpClassName == 0) {
        kernel32_error.SetLastError(ERROR_CLASS_NOT_FOUND);
        return 0;
    }
    // MAKEINTATOM: low 16 bits nonzero, no name string to read.
    if (lpClassName <= 0xFFFF) {
        const atom: u16 = @truncate(lpClassName);
        if (window.removeRegisteredClassByAtom(atom) or removeRegisteredClassExByAtom(atom)) {
            if (trace.enable_tracing) trace.print("USER32: UnregisterClass(atom=0x{X}) -> 1\n", .{atom});
            return 1;
        }
        kernel32_error.SetLastError(ERROR_CLASS_NOT_FOUND);
        return 0;
    }
    const name = trace.c_span(lpClassName);
    // Copy before any wide conversion can reuse a shared buffer. Truncate
    // on a UTF-8 boundary like RegisterClassExW: a byte cut here made an
    // overlong unregister name alias the stored prefix class.
    var name_buf: [256]u8 = undefined;
    const n = text_utils.truncateUtf8(name, name_buf.len - 1).len;
    @memcpy(name_buf[0..n], name[0..n]);
    if (trace.enable_tracing) trace.print("USER32: UnregisterClassA('{s}')\n", .{name_buf[0..n]});
    if (window.removeRegisteredClass(name_buf[0..n]) or removeRegisteredClassEx(name_buf[0..n])) return 1;
    kernel32_error.SetLastError(ERROR_CLASS_NOT_FOUND);
    return 0;
}

pub fn stub_SetClassLongA(hWnd: usize, nIndex: i32, dwNewLong: i32) callconv(w32cc.WINAPI) u32 {
    _ = hWnd;
    _ = nIndex;
    _ = dwNewLong;
    return 0;
}

/// GetClassNameA — returns the class name for a window handle.
/// Implementation status: Partially implemented (recorded control class)
pub fn GetClassNameA(hWnd: usize, lpClassName: usize, nMaxCount: i32) callconv(w32cc.WINAPI) i32 {
    var cls_buf: [64]u8 = undefined;
    const name = @import("message.zig").copyControlClass(hWnd, &cls_buf) orelse "";
    if (trace.enable_tracing) trace.print("USER32: GetClassNameA -> {d}\n", .{name.len});
    if (lpClassName != 0 and nMaxCount > 0)
        return user32.copyAnsiToGuest(name, lpClassName, nMaxCount);
    return @intCast(name.len);
}

/// Wide twin of GetClassNameA. Implementation status: Partially implemented
/// (recorded control class)
pub fn GetClassNameW(hWnd: usize, lpString: usize, cchMax: i32) callconv(w32cc.WINAPI) i32 {
    var cls_buf: [64]u8 = undefined;
    const name = @import("message.zig").copyControlClass(hWnd, &cls_buf) orelse "";
    if (lpString == 0 or cchMax <= 0) return @intCast(name.len);
    const dst: [*]u16 = @ptrFromInt(trace.addr(lpString));
    const pos = text_utils.utf8ToWide(name, dst[0 .. @as(usize, @intCast(cchMax)) - 1]);
    dst[pos] = 0;
    if (trace.enable_tracing) trace.print("USER32: GetClassNameW -> {d}\n", .{pos});
    return @intCast(pos);
}

/// GetClassLongA — returns a value from the WNDCLASS structure.
/// Implementation status: Stub (returns 0)
pub fn GetClassLongA(hWnd: usize, nIndex: i32) callconv(w32cc.WINAPI) u32 {
    _ = hWnd;
    _ = nIndex;
    if (trace.enable_tracing) trace.print("USER32: GetClassLongA -> 0\n", .{});
    return 0;
}

/// GetClassInfoA — retrieves information about a window class.
/// Fills the WNDCLASSA struct with default values.
/// Returns 1 (found) for string class names, 0 for atoms.
pub fn GetClassInfoA(hInstance: usize, lpClassName: usize, lpWndClass: usize) callconv(w32cc.WINAPI) i32 {
    const is_string = lpClassName > 0xFFFF;

    if (trace.enable_tracing) {
        if (is_string) {
            const name = trace.c_span(lpClassName);
            trace.print("USER32: GetClassInfoA(hInst={x}, class='{s}', lpWndClass={x})\n", .{ hInstance, name, lpWndClass });
        } else {
            trace.print("USER32: GetClassInfoA(hInst={x}, atom={x}, lpWndClass={x})\n", .{ hInstance, lpClassName, lpWndClass });
        }
    }

    if (lpWndClass != 0) {
        // Zero out the WNDCLASSA struct (40 bytes)
        const wc_ptr = @as([*]u8, @ptrFromInt(lpWndClass));
        @memset(wc_ptr[0..40], 0);

        // Set lpfnWndProc at offset 8
        const wndproc_val: usize = if (user32.getGlobalWndproc()) |proc| @intFromPtr(proc) else 0;
        @as(*align(1) u32, @ptrFromInt(lpWndClass + 8)).* = @truncate(wndproc_val);

        // Set hInstance at offset 20
        @as(*align(1) u32, @ptrFromInt(lpWndClass + 20)).* = @truncate(hInstance);

        // Set hCursor at offset 24
        @as(*align(1) u32, @ptrFromInt(lpWndClass + 24)).* = 0x10001; // fake cursor
    }

    return if (is_string) 1 else 0;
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
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);
    var wc: w32.WNDCLASSEXA = .{ .lpszClassName = @as(u32, @truncate(@intFromPtr("CycleExClass".ptr))) };
    const first = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(first != 0);
    try std.testing.expectEqual(@as(i32, 1), stub_UnregisterClassA(@intFromPtr("CycleExClass"), 0));
    try std.testing.expect(RegisterClassExA(@intFromPtr(&wc)) != 0);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), stub_UnregisterClassA(@intFromPtr("NoSuchClassZine"), 0));
    try std.testing.expectEqual(ERROR_CLASS_NOT_FOUND, kernel32_error.GetLastError());
}

test "RegisterClassExA duplicate registration fails and keeps the atom" {
    registered_class_count_ex = 0;
    const saved_error = kernel32_error.GetLastError();
    defer kernel32_error.SetLastError(saved_error);

    const name = "IdempotentExClass";
    var wc: w32.WNDCLASSEXA = .{ .lpszClassName = @as(u32, @truncate(@intFromPtr(name.ptr))) };
    const first = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(first != 0);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u16, 0), RegisterClassExA(@intFromPtr(&wc)));
    try std.testing.expectEqual(ERROR_CLASS_ALREADY_EXISTS, kernel32_error.GetLastError());
    // Case-insensitive repeat is the same class.
    wc.lpszClassName = @as(u32, @truncate(@intFromPtr("idempotentexclass".ptr)));
    try std.testing.expectEqual(@as(u16, 0), RegisterClassExA(@intFromPtr(&wc)));
    // A different name is a different class with a different atom.
    wc.lpszClassName = @as(u32, @truncate(@intFromPtr("OtherExClass".ptr)));
    const other = RegisterClassExA(@intFromPtr(&wc));
    try std.testing.expect(other != 0 and other != first);
}
