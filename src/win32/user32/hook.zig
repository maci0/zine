//! Windows hooks: WH_MSGFILTER, WH_KEYBOARD, WH_GETMESSAGE and WH_CBT procedures of the
//! guest.
//! Implementation status: Partially implemented. A WH_CBT procedure hears of
//! windows CreateWindowEx makes, of dialogs (not of the controls of their
//! templates) and their activation, DestroyWindow and SetFocus. A WH_MSGFILTER
//! procedure sees the messages of dialogs, not those of menus. The other hook
//! types are refused, so that a guest does not wait for calls that never come.

const std = @import("std");
const user32 = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const runtime = @import("../../runtime.zig");
const shared = @import("../shared.zig");
const x86_memory = @import("../../x86/memory.zig");
const process = @import("../kernel32/process.zig");
const callGuest = @import("../com.zig").callGuest;
const SetLastError = @import("../kernel32/error.zig").SetLastError;

const WH_MSGFILTER: i32 = -1;
const WH_KEYBOARD: i32 = 2;
const WH_GETMESSAGE: i32 = 3;
pub const WH_CBT: i32 = 5;

const MSGF_DIALOGBOX: i32 = 0;
pub const HCBT_CREATEWND: i32 = 3;
pub const HCBT_ACTIVATE: i32 = 5;
pub const HCBT_DESTROYWND: i32 = 4;
pub const HCBT_SETFOCUS: i32 = 9;

const Hook = struct { handle: usize, kind: i32, proc: usize, thread: u32 };

/// Oldest first: the newest hook of a type runs first and reaches the older
/// ones through CallNextHookEx.
var hooks: [16]Hook = undefined;
var hook_count: std.atomic.Value(usize) = .init(0);
var next_handle: usize = 0x0003_0001;
var mutex: runtime.Mutex = .{};

pub fn SetWindowsHookEx(idHook: i32, lpfn: usize, hmod: usize, dwThreadId: u32) callconv(w32cc.WINAPI) usize {
    const refusal: u32 = if (idHook < -1 or idHook > 14)
        1426 // ERROR_INVALID_HOOK_FILTER
    else if (lpfn == 0)
        1427 // ERROR_INVALID_FILTER_PROC
    else if (hmod == 0 and dwThreadId == 0)
        1428 // ERROR_HOOK_NEEDS_HMOD
    else if (idHook != WH_MSGFILTER and idHook != WH_KEYBOARD and idHook != WH_GETMESSAGE and idHook != WH_CBT)
        120 // ERROR_CALL_NOT_IMPLEMENTED
    else
        0;
    if (refusal != 0) {
        SetLastError(refusal);
        return 0;
    }
    mutex.lock();
    defer mutex.unlock();
    const count = hook_count.load(.monotonic);
    if (count == hooks.len) {
        SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0;
    }
    const handle = next_handle;
    next_handle += 1;
    hooks[count] = .{ .handle = handle, .kind = idHook, .proc = lpfn, .thread = dwThreadId };
    hook_count.store(count + 1, .release);
    return handle;
}

pub fn UnhookWindowsHookEx(hhk: usize) callconv(w32cc.WINAPI) i32 {
    mutex.lock();
    defer mutex.unlock();
    const count = hook_count.load(.monotonic);
    for (hooks[0..count], 0..) |hook, i| {
        if (hook.handle != hhk) continue;
        std.mem.copyForwards(Hook, hooks[i .. count - 1], hooks[i + 1 .. count]);
        hook_count.store(count - 1, .release);
        return 1;
    }
    SetLastError(1404); // ERROR_INVALID_HOOK_HANDLE
    return 0;
}

pub fn CallNextHookEx(hhk: usize, nCode: i32, wParam: usize, lParam: usize) callconv(w32cc.WINAPI) usize {
    const thread = process.GetCurrentThreadId();
    const older = blk: {
        mutex.lock();
        defer mutex.unlock();
        const index = for (hooks[0..hook_count.load(.monotonic)], 0..) |hook, i| {
            if (hook.handle == hhk) break i;
        } else return 0;
        break :blk newestLocked(hooks[0..index], hooks[index].kind, thread) orelse return 0;
    };
    return callGuest(older, .{ @as(u32, @bitCast(nCode)), wParam, lParam });
}

/// Procedure of the last hook of `kind` in `list` that watches `thread`.
fn newestLocked(list: []const Hook, kind: i32, thread: u32) ?usize {
    var i = list.len;
    while (i > 0) {
        i -= 1;
        if (list[i].kind == kind and (list[i].thread == 0 or list[i].thread == thread)) return list[i].proc;
    }
    return null;
}

/// Whether a hook of `kind` watches the calling thread.
pub fn installed(kind: i32) bool {
    if (hook_count.load(.acquire) == 0) return false;
    const thread = process.GetCurrentThreadId();
    mutex.lock();
    defer mutex.unlock();
    return newestLocked(hooks[0..hook_count.load(.monotonic)], kind, thread) != null;
}

/// Runs the newest hook of `kind`; 0, the answer that changes nothing, without
/// one. `lParam` is a dword or a pointer `callGuest` copies.
fn run(kind: i32, code: i32, wParam: usize, lParam: anytype) u32 {
    if (hook_count.load(.acquire) == 0) return 0;
    const thread = process.GetCurrentThreadId();
    const proc = blk: {
        mutex.lock();
        defer mutex.unlock();
        break :blk newestLocked(hooks[0..hook_count.load(.monotonic)], kind, thread) orelse return 0;
    };
    return callGuest(proc, .{ @as(u32, @bitCast(code)), wParam, lParam });
}

/// Shows a message to the hooks before GetMessage or PeekMessage returns it: a
/// WH_GETMESSAGE procedure may change it. False when a WH_KEYBOARD procedure
/// discards the keystroke.
pub fn filterMessage(msg: *user32.MSG, removed: bool) bool {
    if (hook_count.load(.acquire) == 0) return true;
    const code: i32 = if (removed) 0 else 3; // HC_ACTION, HC_NOREMOVE
    switch (msg.message) {
        w32.WM_KEYDOWN, w32.WM_KEYUP, w32.WM_SYSKEYDOWN, w32.WM_SYSKEYUP => {
            if (run(WH_KEYBOARD, code, msg.wParam, msg.lParam) != 0) return false;
        },
        else => {},
    }
    const guest: *align(1) user32.MSG = @ptrCast(shared.raw_alloc(@sizeOf(user32.MSG)) orelse return true);
    defer shared.raw_free(@ptrCast(guest));
    guest.* = msg.*;
    _ = run(WH_GETMESSAGE, 0, @intFromBool(removed), x86_memory.hostToGuest(@intFromPtr(guest)));
    msg.* = guest.*;
    return true;
}

/// Shows a message of a dialog, or what CallMsgFilter got, to the WH_MSGFILTER hook.
/// Whether that took it. `msg` is a guest address.
pub fn takesFiltered(code: i32, msg: usize) bool {
    return run(WH_MSGFILTER, code, 0, msg) != 0;
}

/// `takesFiltered` for a message that is not in the memory of the guest.
pub fn takesDialogMessage(msg: *const user32.MSG) bool {
    if (!installed(WH_MSGFILTER)) return false;
    const guest: *align(1) user32.MSG = @ptrCast(shared.raw_alloc(@sizeOf(user32.MSG)) orelse return false);
    defer shared.raw_free(@ptrCast(guest));
    guest.* = msg.*;
    return takesFiltered(MSGF_DIALOGBOX, x86_memory.hostToGuest(@intFromPtr(guest)));
}

/// Fully implemented
pub fn CallMsgFilter(lpMsg: usize, nCode: i32) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(lpMsg != 0 and takesFiltered(nCode, lpMsg));
}

/// Asks the WH_CBT hook about an action. False when it forbids it.
pub fn allows(code: i32, wParam: usize, lParam: usize) bool {
    return run(WH_CBT, code, wParam, lParam) == 0;
}

/// `allows` for HCBT_CREATEWND. `create_struct` is a guest address.
pub fn allowsCreate(hwnd: usize, create_struct: usize) bool {
    const cbt = [2]u32{ @intCast(create_struct), 0 }; // CBT_CREATEWND: lpcs, hwndInsertAfter
    return run(WH_CBT, HCBT_CREATEWND, hwnd, &cbt) == 0;
}

/// `allows` for HCBT_ACTIVATE. `active` is the window that was active.
pub fn allowsActivate(hwnd: usize, active: usize) bool {
    const activate = [2]u32{ 0, @intCast(active) }; // CBTACTIVATESTRUCT: fMouse, hWndActive
    return run(WH_CBT, HCBT_ACTIVATE, hwnd, &activate) == 0;
}
