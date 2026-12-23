//! USER32 shared types, window tables and message-queue state.
//!
//! Dependency-light on purpose: only `platform`/`runtime` mutexes, `ansi`,
//! `text_utils`, `trace` and the `calling_convention` leaf, so
//! `user32/*.zig` stubs can read the tables and call `callWndProcSafe`
//! without importing the `user32.zig` facade — which imports them for
//! registration. That edge is the same wrong-direction pattern
//! `kernel32/state.zig`, `gdi32/state.zig` and `msvcrt/state.zig` were
//! extracted to break. The facade re-exports every name here.

const std = @import("std");
const ansi = @import("../../ansi.zig");
const platform_mod = @import("../../platform.zig");
const runtime_mod = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const native_arch = @import("builtin").target.cpu.arch;
const x86_memory = @import("../../x86/memory.zig");

const MAX_WINDOWS = 128;
pub const RECT = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const MSG = extern struct {
    // 32-bit fields: the guest writes/reads this struct directly (Win32 MSG
    // is 28 bytes). usize fields would make it 44 bytes on x86_64, corrupting
    // the guest's stack and its direct msg.hwnd/msg.message reads.
    hwnd: u32,
    message: u32,
    wParam: u32,
    lParam: u32,
    time: u32,
    pt_x: i32,
    pt_y: i32,
};

// --- Win2K/2000 System Metrics Constants ---

pub const SM_CXBORDER: i32 = 1;
pub const SM_CYBORDER: i32 = 1;
pub const SM_CXFRAME: i32 = 4; // SM_CXSIZEFRAME
pub const SM_CYFRAME: i32 = 4;
pub const SM_CXDLGFRAME: i32 = 3; // SM_CXFIXEDFRAME
pub const SM_CYDLGFRAME: i32 = 3;
pub const SM_CYCAPTION: i32 = 19;
pub const SM_CYMENU: i32 = 19;
pub const SM_CXEDGE: i32 = 2;
pub const SM_CYEDGE: i32 = 2;

// --- Win32 Style Constants ---

pub const WS_BORDER: u32 = 0x00800000;
pub const WS_CAPTION: u32 = 0x00C00000; // WS_BORDER | WS_DLGFRAME
pub const WS_DLGFRAME: u32 = 0x00400000;
pub const WS_THICKFRAME: u32 = 0x00040000;
pub const WS_VSCROLL: u32 = 0x00200000;
pub const WS_HSCROLL: u32 = 0x00100000;
pub const WS_EX_CLIENTEDGE: u32 = 0x00000200;
pub const WS_EX_WINDOWEDGE: u32 = 0x00000100;
pub const WS_EX_STATICEDGE: u32 = 0x00020000;

// --- Shared Mutable State ---

pub var global_wndproc: std.atomic.Value(?*const fn (usize, u32, usize, isize) callconv(w32cc.WINAPI) isize) = std.atomic.Value(?*const fn (usize, u32, usize, isize) callconv(w32cc.WINAPI) isize).init(null);
pub var global_hwnd: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
pub var main_form_created: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var needs_paint: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var wndclass_bg_brush: std.atomic.Value(u32) = std.atomic.Value(u32).init(0); // hbrBackground from RegisterClass
pub var bg_needs_erase: std.atomic.Value(bool) = std.atomic.Value(bool).init(true); // Set true on first paint / InvalidateRect

/// The window with keyboard focus (SetFocus/GetFocus).
/// Defaults to the main window; IsDialogMessage moves it between the
/// dialog's child controls on Tab and activates buttons on Enter/Escape.
pub var focused_hwnd: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

/// Cached title of the main window (set via CreateWindowEx / SetWindowText),
/// so GetWindowText on the main window returns it.
pub var main_window_title: [256]u8 = undefined;
pub var main_window_title_len: usize = 0;

/// Copies a UTF-8 host string into a guest buffer as CP1252 ANSI bytes, the
/// form the `*A` getters return. Returns the byte count written, excluding
/// the terminator.
pub fn copyAnsiToGuest(text: []const u8, lpString: usize, nMaxCount: i32) i32 {
    if (lpString == 0 or nMaxCount <= 0) return 0;
    const dst: [*]u8 = @ptrFromInt(trace.addr(lpString));
    const room = @as(usize, @intCast(nMaxCount)) - 1;
    // Convert straight into the guest buffer in bounded chunks: converting
    // into a fixed scratch buffer first capped every copy at the scratch
    // size, so a guest with a larger buffer silently lost the tail of a
    // long string (and disagreed with the length getter when that was
    // fixed). Each chunk is one whole converted piece, so the copy stops
    // exactly at `room` and never splits a character's single CP1252 byte
    // (every code point is one byte here, so chunk edges are safe).
    var written: usize = 0;
    var rest = text;
    while (rest.len > 0 and written < room) {
        var chunk: [256]u8 = undefined;
        const piece = ansi.fromUtf8(rest, &chunk);
        if (piece.len == 0) break;
        const n = @min(piece.len, room - written);
        @memcpy(dst[written..][0..n], piece[0..n]);
        written += n;
        // Advance past the code points `piece` holds: fromUtf8 emits one
        // byte per code point (invalid bytes and a truncated tail one
        // each), so recounting the consumed prefix of `rest` by the same
        // walk lands on a code point boundary.
        var consumed: usize = 0;
        var count: usize = 0;
        while (count < n and consumed < rest.len) {
            const seq_len = std.unicode.utf8ByteSequenceLength(rest[consumed]) catch 1;
            if (seq_len <= 1 or consumed + seq_len > rest.len) {
                consumed += 1;
            } else if (std.unicode.utf8Decode(rest[consumed .. consumed + seq_len])) |_| {
                consumed += seq_len;
            } else |_| {
                consumed += 1;
            }
            count += 1;
        }
        if (consumed == 0) break;
        rest = rest[consumed..];
    }
    dst[written] = 0;
    return @intCast(written);
}

/// Wide twin of `copyAnsiToGuest`: returns the UTF-16 code units written,
/// excluding the terminator, never splitting a surrogate pair.
pub fn copyWideToGuest(text: []const u8, lpString: usize, nMaxCount: i32) i32 {
    if (lpString == 0 or nMaxCount <= 0) return 0;
    const dst: [*]u16 = @ptrFromInt(trace.addr(lpString));
    const len = text_utils.utf8ToWide(text, dst[0 .. @as(usize, @intCast(nMaxCount)) - 1]);
    dst[len] = 0;
    return @intCast(len);
}

/// A guest string as UTF-8 in `buf`: CP1252 from an `*A` API, UTF-16 from its
/// `*W` twin. Cut on a character boundary when `buf` is too small.
pub fn guestText(ptr: usize, wide: bool, buf: []u8) []const u8 {
    return if (wide) text_utils.wideToUtf8(trace.c_span_w(ptr), buf) else ansi.toUtf8(trace.c_span(ptr), buf);
}

/// `guestText` without the length limit, for text an edit control keeps
/// whole. The caller frees it. Null when the host is out of memory.
pub fn dupGuestText(allocator: std.mem.Allocator, ptr: usize, wide: bool) ?[]u8 {
    // No CP1252 byte or UTF-16 unit takes more than three UTF-8 bytes.
    const units = if (wide) trace.c_span_w(ptr).len else trace.c_span(ptr).len;
    const buf = allocator.alloc(u8, units * 3) catch return null;
    const len = guestText(ptr, wide, buf).len;
    return allocator.realloc(buf, len) catch {
        allocator.free(buf);
        return null;
    };
}

/// Byte length a UTF-8 host string occupies once encoded as CP1252, the unit
/// the `*A` length getters report.
pub fn ansiLen(text: []const u8) i32 {
    // Counted, not converted into a fixed buffer: conversion capped the
    // answer at the buffer size, so a long title reported a shorter length
    // than its copy wrote, and a guest sizing its buffer from the length
    // getter truncated the string it then read back.
    return @intCast(ansi.fromUtf8Len(text));
}

/// Guards the window-info table, the per-hwnd text store, and the cached
/// main-window title below: guest threads reach CreateWindowEx /
/// SetWindowLong / SetWindowText concurrently, and the FLTK/web renderer
/// callbacks walk the same tables. Each is check-then-insert on its count
/// or a swap-remove a concurrent walk can tear (count published before the
/// slot is written, or a middle entry overwritten by the last one), and
/// `getHwndText` returned a slice into the table a concurrent swap-remove
/// could free under the reader — same hazard `windowText` already works
/// around for the edit control via `copyEditText`. A plain spinlock is
/// enough: critical sections are short table scans/copies, never I/O or
/// guest calls, and the callbacks that read these tables (button toggles,
/// listbox clicks) must not be made to wait on a message-loop turn.
pub var window_table_mutex: platform_mod.Mutex = .{};

/// Store the main window title (copied into the fixed buffer, cut on a
/// UTF-8 code point boundary so the stored text stays decodable).
pub fn setMainWindowTitle(title: []const u8) void {
    const n = text_utils.truncateUtf8(title, main_window_title.len - 1);
    window_table_mutex.lock();
    defer window_table_mutex.unlock();
    @memcpy(main_window_title[0..n.len], n);
    main_window_title[n.len] = 0;
    main_window_title_len = n.len;
}

/// Length-guarded copy of the cached main-window title for callers that
/// cannot hold `window_table_mutex` across their copy out. `null` when no
/// title was ever set.
pub fn copyMainWindowTitle(out: []u8) ?[]u8 {
    window_table_mutex.lock();
    defer window_table_mutex.unlock();
    if (main_window_title_len == 0) return null;
    const n = @min(main_window_title_len, out.len);
    @memcpy(out[0..n], main_window_title[0..n]);
    return out[0..n];
}

// Per-hwnd WndProc lookup table (for dialogs, subclassed windows, etc.)
pub const WindowInfo = struct {
    hwnd: usize = 0,
    proc: usize = 0,
    original_proc: u32 = 0, // First non-trampoline WndProc (class WndProc before MakeObjectInstance)
    userdata: i32 = 0,
    id: i32 = 0,
    style: i32 = 0,
    exstyle: i32 = 0,
    parent: usize = 0,
    // Per-window class-long storage for GetClassLong/SetClassLong:
    // the values SetClassLong stored for this hwnd, keyed below by the
    // GCL_ index. A fixed slot array (not a map) keeps lookups lock-only
    // and bounded; an index outside [-32, 32) is not storable and
    // SetClassLong reports failure for it instead of silently dropping.
    class_longs: [64]u32 = @splat(0),
    class_longs_set: [64]bool = @splat(false),
};
pub var window_info_table: [MAX_WINDOWS]WindowInfo = @as([MAX_WINDOWS]WindowInfo, @splat(.{}));
pub var window_info_count: usize = 0;
/// Serializes `window_info_table`/`window_info_count` and the field writes
/// through pointers returned by `getWindowInfo`/`findWindowInfo`: guest
/// threads create/destroy windows while the web/FLTK thread reads them, and
/// an unlocked check-then-insert lets two threads claim one slot or tear
/// the count (see `window_info_mutex` below for the copy-out rule).
pub var window_info_mutex: runtime_mod.Mutex = .{};

/// Caller must hold `window_info_mutex`.
pub fn findWindowInfoLocked(hwnd: usize) ?*WindowInfo {
    for (window_info_table[0..window_info_count]) |*entry| {
        if (entry.hwnd == hwnd) return entry;
    }
    return null;
}

/// `getWindowInfo` without the lock, for callers already holding
/// `window_info_mutex`. Caller must hold it (a spinlock is not reentrant).
pub fn getWindowInfoLocked(hwnd: usize) ?*WindowInfo {
    if (findWindowInfoLocked(hwnd)) |entry| return entry;
    if (window_info_count < MAX_WINDOWS) {
        const entry = &window_info_table[window_info_count];
        entry.* = .{ .hwnd = hwnd };
        window_info_count += 1;
        return entry;
    }
    return null;
}

pub fn getWindowInfo(hwnd: usize) ?*WindowInfo {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    return getWindowInfoLocked(hwnd);
}

/// Value copy of a `WindowInfo` entry: the sanctioned way for a caller that
/// cannot hold `window_info_mutex` across a guest call or other work to
/// read an entry, since the entry pointer itself moves under swap-remove.
/// The pointer form (`findWindowInfo`) stays for same-thread field updates
/// inside a short section.
pub fn snapshotWindowInfo(hwnd: usize) ?WindowInfo {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const entry = findWindowInfoLocked(hwnd) orelse return null;
    return entry.*;
}

/// Value copies of every entry, in table order. The sanctioned walk for a
/// caller sweeping the whole table: the caller copies under the lock, then
/// acts on the copies after releasing it, so a guest callback during the
/// sweep cannot deadlock on the non-reentrant spinlock or race a
/// swap-remove.
pub fn snapshotAllWindowInfo() struct { entries: [MAX_WINDOWS]WindowInfo, count: usize } {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const out: [MAX_WINDOWS]WindowInfo = window_info_table;
    return .{ .entries = out, .count = window_info_count };
}

/// Lookup without allocating: a read-only probe must not consume one of the
/// 128 slots for a window that may never be created, stored, or destroyed.
/// Without this, probing dead hwnds (GetWindowLong on a destroyed handle,
/// GetWndProc after DestroyWindow) pins entries forever — DestroyWindow's
/// removeWindowInfo only runs for live destroys — until the table fills
/// and every later CreateWindowEx child loses its info.
/// Callers must copy the fields they need before releasing
/// `window_info_mutex` (or use `snapshotWindowInfo`): holding the returned
/// pointer across a guest call lets a concurrent `removeWindowInfo`
/// swap-remove its slot out from under the reader.
pub fn findWindowInfo(hwnd: usize) ?*WindowInfo {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    return findWindowInfoLocked(hwnd);
}

/// Drops a destroyed window's entry so create/destroy cycles don't exhaust
/// the 128-slot table (after which WndProc lookup silently fails).
pub fn removeWindowInfo(hwnd: usize) void {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    for (window_info_table[0..window_info_count], 0..) |*entry, i| {
        if (entry.hwnd == hwnd) {
            window_info_table[i] = window_info_table[window_info_count - 1];
            window_info_table[window_info_count - 1] = .{};
            window_info_count -= 1;
            return;
        }
    }
}

pub fn setWndProc(hwnd: usize, proc_addr: usize) void {
    if (proc_addr == 0) return;
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    if (getWindowInfoLocked(hwnd)) |info| {
        info.proc = proc_addr;
    }
}

pub fn getWndProc(hwnd: usize) ?usize {
    if (snapshotWindowInfo(hwnd)) |info| {
        if (info.proc != 0) return info.proc;
    }
    return null;
}

/// The window's own WndProc, else the class-wide one, else 0.
pub fn windowProcOf(hwnd: usize) usize {
    if (getWndProc(hwnd)) |proc| return proc;
    return if (getGlobalWndproc()) |proc| @intFromPtr(proc) else 0;
}

/// Sets one field of a window's info under the lock, allocating the entry
/// when absent (the `getWindowInfo` contract). For the field-by-field
/// writes CreateWindowEx / SetWindowLongA make right after allocating:
/// the pointer that form returns can be moved by a concurrent
/// swap-remove before the caller stores through it, so the store must
/// re-resolve under the lock instead.
pub fn updateWindowInfo(hwnd: usize, comptime field: std.meta.FieldEnum(WindowInfo), value: FieldType(field)) void {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const info = getWindowInfoLocked(hwnd) orelse return;
    @field(info, @tagName(field)) = value;
}

fn FieldType(comptime field: std.meta.FieldEnum(WindowInfo)) type {
    return @TypeOf(@field(@as(WindowInfo, undefined), @tagName(field)));
}
pub var edit_hwnd: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
pub var rich_edit_hwnd: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
/// Guest-side edit/RichEdit selection (EM_SETSEL/EM_GETSEL), kept in sync
/// with the frontend via renderer.setEditSelection.
pub var edit_sel_start: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
pub var edit_sel_end: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);

// --- Per-hwnd control text store ---
// SetWindowTextA/WM_SETTEXT on CreateWindowEx child controls (Button, Static,
// …) write here; GetWindowTextA / WM_GETTEXT read it back, so apps can query
// control text uniformly (control-ization of the window text APIs).
pub var hwnd_texts: TextStore(usize) = .{};

/// Bounded UTF-8 text per window handle or dialog control id. The lock covers
/// each scan and copy, and only copies leave it: `set` overwrites an entry in
/// place and `remove` moves the last entry into the freed slot, so a slice held
/// past the lock would read torn bytes or another window's text.
pub fn TextStore(comptime Key: type) type {
    return struct {
        mutex: runtime_mod.Mutex = .{},
        entries: [64]struct { key: Key, text: [512]u8, len: u16 } = undefined,
        count: usize = 0,

        fn indexLocked(self: *@This(), key: Key) ?usize {
            for (self.entries[0..self.count], 0..) |*e, i| {
                if (e.key == key) return i;
            }
            return null;
        }

        /// Dropped when the key is new and every slot is taken.
        pub fn set(self: *@This(), key: Key, text: []const u8) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const i = self.indexLocked(key) orelse self.count;
            if (i == self.entries.len) return;
            const e = &self.entries[i];
            const kept = text_utils.truncateUtf8(text, e.text.len);
            e.key = key;
            @memcpy(e.text[0..kept.len], kept);
            e.len = @intCast(kept.len);
            self.count = @max(self.count, i + 1);
        }

        /// The key's text copied into `buf`, cut on a UTF-8 boundary so the
        /// ANSI/wide conversions never see half a sequence; "" when it has none.
        pub fn copy(self: *@This(), key: Key, buf: []u8) []const u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            const e = &self.entries[self.indexLocked(key) orelse return ""];
            const text = text_utils.truncateUtf8(e.text[0..e.len], buf.len);
            @memcpy(buf[0..text.len], text);
            return buf[0..text.len];
        }

        /// Frees a destroyed window's slot; an unknown key is a no-op.
        pub fn remove(self: *@This(), key: Key) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const i = self.indexLocked(key) orelse return;
            self.count -= 1;
            self.entries[i] = self.entries[self.count];
        }
    };
}

// Main-window geometry/style/flags: written by CreateWindowEx/SetWindowPos
// on any guest thread and read by paint/message code on others, so each
// field is atomic (single-word). Compound read-modify-write sequences
// (e.g. MoveWindow computing client size from style+menu) were already
// not atomic across fields; this removes the torn/racing accesses.
pub var window_style: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub var window_exstyle: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub var window_x: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
pub var window_y: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
pub var window_width: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
pub var window_height: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
pub var window_has_menu: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub var current_client_width: std.atomic.Value(i32) = std.atomic.Value(i32).init(160);
pub var current_client_height: std.atomic.Value(i32) = std.atomic.Value(i32).init(144);

pub var has_activated: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Atomic accessors for the main-window fields above. `user32.zig` re-exports
/// them, so every module (window/message/menu/ddraw/d3d7) goes through here
/// instead of touching the `std.atomic.Value` directly.
/// Atomic accessors for the main-window identity fields. Written by
/// CreateWindowEx/RegisterClass/SetFocus on one guest thread, read by
/// message dispatch on others; each word is atomic. (`global_wndproc`
/// is a pointer-width atomic; a concurrent RegisterClass replacing it
/// mid-dispatch hands the caller the new proc, never a torn pointer.)
pub fn getEditHwnd() usize {
    return edit_hwnd.load(.acquire);
}
pub fn setEditHwnd(v: usize) void {
    edit_hwnd.store(v, .release);
}
pub fn getRichEditHwnd() usize {
    return rich_edit_hwnd.load(.acquire);
}
pub fn setRichEditHwnd(v: usize) void {
    rich_edit_hwnd.store(v, .release);
}
pub fn getEditSelStart() i32 {
    return edit_sel_start.load(.acquire);
}
pub fn setEditSelStart(v: i32) void {
    edit_sel_start.store(v, .release);
}
pub fn getEditSelEnd() i32 {
    return edit_sel_end.load(.acquire);
}
pub fn setEditSelEnd(v: i32) void {
    edit_sel_end.store(v, .release);
}
pub fn getGlobalWndproc() ?*const fn (usize, u32, usize, isize) callconv(w32cc.WINAPI) isize {
    return global_wndproc.load(.acquire);
}
pub fn setGlobalWndproc(v: ?*const fn (usize, u32, usize, isize) callconv(w32cc.WINAPI) isize) void {
    global_wndproc.store(v, .release);
}
pub fn getGlobalHwnd() usize {
    return global_hwnd.load(.acquire);
}
pub fn setGlobalHwnd(v: usize) void {
    global_hwnd.store(v, .release);
}
/// Class-long helpers for GetClassLong/SetClassLong (class.zig).
/// Index mapping: GCL_* offsets are negative; slot = index + 32, so the
/// storable range is [-32, 32). Returns null outside that range.
pub fn classLongSlot(nIndex: i32) ?usize {
    if (nIndex < -32 or nIndex >= 32) return null;
    return @intCast(nIndex + 32);
}

pub fn getClassLong(hwnd: usize, nIndex: i32) ?u32 {
    const slot = classLongSlot(nIndex) orelse return null;
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const info = findWindowInfoLocked(hwnd) orelse return null;
    if (!info.class_longs_set[slot]) return null;
    return info.class_longs[slot];
}

/// Stores `value` for (hwnd, nIndex) and returns the previous value
/// (0 when none was stored). Allocates the window-info entry when the
/// hwnd has none yet, matching updateWindowInfo's contract.
pub fn setClassLong(hwnd: usize, nIndex: i32, value: u32) ?u32 {
    const slot = classLongSlot(nIndex) orelse return null;
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const info = getWindowInfoLocked(hwnd) orelse return null;
    const prev: u32 = if (info.class_longs_set[slot]) info.class_longs[slot] else 0;
    info.class_longs[slot] = value;
    info.class_longs_set[slot] = true;
    return prev;
}

pub fn getWndclassBgBrush() u32 {
    return wndclass_bg_brush.load(.acquire);
}
pub fn setWndclassBgBrush(v: u32) void {
    wndclass_bg_brush.store(v, .release);
}
pub fn getFocusedHwnd() usize {
    return focused_hwnd.load(.acquire);
}
pub fn setFocusedHwnd(v: usize) void {
    focused_hwnd.store(v, .release);
}

pub fn getMainFormCreated() bool {
    return main_form_created.load(.acquire);
}
pub fn setMainFormCreated(v: bool) void {
    main_form_created.store(v, .release);
}
pub fn getNeedsPaint() bool {
    return needs_paint.load(.acquire);
}
pub fn setNeedsPaint(v: bool) void {
    needs_paint.store(v, .release);
    if (v) queue_event.wake();
}
pub fn getBgNeedsErase() bool {
    return bg_needs_erase.load(.acquire);
}
pub fn setBgNeedsErase(v: bool) void {
    bg_needs_erase.store(v, .release);
}
pub fn getHasActivated() bool {
    return has_activated.load(.acquire);
}
pub fn setHasActivated(v: bool) void {
    has_activated.store(v, .release);
}
pub fn getWindowStyle() u32 {
    return window_style.load(.acquire);
}
pub fn setWindowStyle(v: u32) void {
    window_style.store(v, .release);
}
pub fn getWindowExStyle() u32 {
    return window_exstyle.load(.acquire);
}
pub fn setWindowExStyle(v: u32) void {
    window_exstyle.store(v, .release);
}
pub fn getWindowX() i32 {
    return window_x.load(.acquire);
}
pub fn setWindowX(v: i32) void {
    window_x.store(v, .release);
}
pub fn getWindowY() i32 {
    return window_y.load(.acquire);
}
pub fn setWindowY(v: i32) void {
    window_y.store(v, .release);
}
pub fn getWindowWidth() i32 {
    return window_width.load(.acquire);
}
pub fn setWindowWidth(v: i32) void {
    window_width.store(v, .release);
}
pub fn getWindowHeight() i32 {
    return window_height.load(.acquire);
}
pub fn setWindowHeight(v: i32) void {
    window_height.store(v, .release);
}
pub fn getWindowHasMenu() bool {
    return window_has_menu.load(.acquire);
}
pub fn setWindowHasMenu(v: bool) void {
    window_has_menu.store(v, .release);
}
pub fn getCurrentClientWidth() i32 {
    return current_client_width.load(.acquire);
}
pub fn setCurrentClientWidth(v: i32) void {
    current_client_width.store(v, .release);
}
pub fn getCurrentClientHeight() i32 {
    return current_client_height.load(.acquire);
}
pub fn setCurrentClientHeight(v: i32) void {
    current_client_height.store(v, .release);
}

/// Counted wakeup for threads idling on host state that other threads change.
/// A waiter reads `epoch` before it checks that state and passes the reading
/// to `wait`, so a `wake` between the check and the sleep is never lost.
pub const WakeEvent = struct {
    seq: std.atomic.Value(u32) = .init(0),
    waiters: std.atomic.Value(u32) = .init(0),

    const has_futex = @import("builtin").target.os.tag == .linux;

    pub fn epoch(self: *const WakeEvent) u32 {
        return self.seq.load(.seq_cst);
    }

    /// Call after publishing the state change.
    pub fn wake(self: *WakeEvent) void {
        _ = self.seq.fetchAdd(1, .seq_cst);
        if (comptime !has_futex) return;
        if (self.waiters.load(.seq_cst) == 0) return;
        _ = std.os.linux.futex_3arg(&self.seq.raw, .{ .cmd = .WAKE, .private = true }, std.math.maxInt(i32));
    }

    /// Sleeps until a `wake` after `seen` or for `max_ns` (null: no limit),
    /// and returns the nanoseconds waited. May return early. A virtual clock
    /// is charged `poll_ns` instead, so simulated time depends on the number
    /// of idle passes and never on the host; a host without futexes sleeps
    /// `poll_ns`, and the caller polls. The raw syscall reads no TLS, which
    /// the compat-mode dispatch handler requires (see `runtime.Mutex`).
    pub fn wait(self: *WakeEvent, seen: u32, max_ns: ?u64, poll_ns: u64) u64 {
        if ((comptime !has_futex) or runtime_mod.useVirtualClock()) {
            runtime_mod.pauseOrAdvance(poll_ns);
            return poll_ns;
        }
        const linux = std.os.linux;
        var ts: linux.timespec = undefined;
        if (max_ns) |ns| ts = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
        const start = runtime_mod.hostMonoNanoTimestamp();
        _ = self.waiters.fetchAdd(1, .seq_cst);
        _ = linux.futex_4arg(&self.seq.raw, .{ .cmd = .WAIT, .private = true }, seen, if (max_ns != null) &ts else null);
        _ = self.waiters.fetchSub(1, .seq_cst);
        return @intCast(runtime_mod.hostMonoNanoTimestamp() - start);
    }
};

/// Woken by everything the message pumps check: posted messages and commands,
/// a requested repaint, and a dismissed modal dialog.
pub var queue_event: WakeEvent = .{};

pub var pending_command: ?u32 = null;
pub var pending_command_mutex: platform_mod.Mutex = .{};

pub var pending_messages: [32]MSG = undefined;
pub var pending_messages_head: usize = 0;
pub var pending_messages_tail: usize = 0;

/// Enqueue one message on the pending-messages ring. Caller must hold
/// `pending_command_mutex`. Returns false without touching the ring when
/// it is full: `head + 1 == tail` would make full indistinguishable from
/// empty, so one slot is always kept unused.
pub fn enqueuePendingMessage(msg: MSG) bool {
    const next_head = (pending_messages_head + 1) % pending_messages.len;
    if (next_head == pending_messages_tail) return false;
    pending_messages[pending_messages_head] = msg;
    pending_messages_head = next_head;
    return true;
}

// --- Shared Helpers ---

pub fn calcFrameAdjustments(dwStyle: u32, bMenu: bool, dwExStyle: u32) struct { left: i32, top: i32, right: i32, bottom: i32 } {
    var left: i32 = 0;
    var top: i32 = 0;
    var right: i32 = 0;
    var bottom: i32 = 0;

    if ((dwStyle & WS_THICKFRAME) != 0) {
        left += SM_CXFRAME;
        right += SM_CXFRAME;
        top += SM_CYFRAME;
        bottom += SM_CYFRAME;
    } else if ((dwStyle & WS_DLGFRAME) != 0) {
        left += SM_CXDLGFRAME;
        right += SM_CXDLGFRAME;
        top += SM_CYDLGFRAME;
        bottom += SM_CYDLGFRAME;
    } else if ((dwStyle & WS_BORDER) != 0) {
        left += SM_CXBORDER;
        right += SM_CXBORDER;
        top += SM_CYBORDER;
        bottom += SM_CYBORDER;
    }

    if ((dwStyle & WS_CAPTION) == WS_CAPTION) {
        top += SM_CYCAPTION;
    }

    if (bMenu) {
        top += SM_CYMENU;
    }

    if ((dwStyle & WS_VSCROLL) != 0) {
        right += 17; // SM_CXVSCROLL
    }
    if ((dwStyle & WS_HSCROLL) != 0) {
        bottom += 17; // SM_CYHSCROLL
    }

    if ((dwExStyle & WS_EX_CLIENTEDGE) != 0) {
        left += SM_CXEDGE;
        right += SM_CXEDGE;
        top += SM_CYEDGE;
        bottom += SM_CYEDGE;
    }

    if ((dwExStyle & WS_EX_WINDOWEDGE) != 0) {
        left += SM_CXEDGE;
        right += SM_CXEDGE;
        top += SM_CYEDGE;
        bottom += SM_CYEDGE;
    }

    if ((dwExStyle & WS_EX_STATICEDGE) != 0) {
        left += SM_CXBORDER;
        right += SM_CXBORDER;
        top += SM_CYBORDER;
        bottom += SM_CYBORDER;
    }

    return .{ .left = left, .top = top, .right = right, .bottom = bottom };
}

// --- Public API for web_ui ---

/// The MSG.time stamp for a message entering the queue: a GetTickCount
/// reading, on the same monotonic clock and with the same 32-bit wrap
/// (GetMessageTime and GetTickCount read the same value), so a guest that
/// computes an age as `GetTickCount() - msg.time` gets a duration and not an
/// underflow. A zero here says "posted at boot": the age comes out as the
/// whole session uptime, and a guest that times a loop with
/// `msg.time - start` wraps the other way and gives up instantly.
pub fn msgTime() u32 {
    return @truncate(@as(u64, @bitCast(runtime_mod.monoMilliTimestamp())));
}

/// A queue entry stamped with the current message time.
pub fn makeMsg(hwnd: usize, message: u32, wParam: usize, lParam: isize) MSG {
    return .{
        .hwnd = @intCast(hwnd),
        .message = message,
        .wParam = @intCast(wParam),
        .lParam = @truncate(@as(u64, @bitCast(@as(i64, @intCast(lParam))))),
        .time = msgTime(),
        .pt_x = 0,
        .pt_y = 0,
    };
}

pub fn postCommand(id: u32) void {
    defer queue_event.wake(); // After the unlock: the woken pump takes the lock.
    pending_command_mutex.lock();
    defer pending_command_mutex.unlock();
    pending_command = id;
}

/// Posts a message to the queue targeting a specific hwnd.
pub fn postMessageTo(hwnd: usize, message: u32, wParam: usize, lParam: isize) void {
    defer queue_event.wake(); // After the unlock: the woken pump takes the lock.
    pending_command_mutex.lock();
    defer pending_command_mutex.unlock();
    _ = enqueuePendingMessage(makeMsg(hwnd, message, wParam, lParam));
}

pub fn postGenericMessage(msg_id: u32, wParam: usize, lParam: isize) void {
    postMessageTo(getGlobalHwnd(), msg_id, wParam, lParam);
}

// --- Renderer Input Callbacks ---

// --- SEH / WndProc Safe Call ---

const SEH_Frame = extern struct {
    next: *SEH_Frame,
    handler: usize,
    catch_eip: u32,
    catch_esp: u32,
    catch_ebp: u32,
};

export fn user32_seh_handler(record: *anyopaque, frame_ptr: *SEH_Frame, context: *@import("../../teb_layout.zig").CONTEXT, dispatch: usize) callconv(.c) u32 {
    _ = record;
    _ = dispatch;
    if (trace.enable_tracing) trace.print("USER32: Swallowing exception in WindowProc, jumping to catch handler.\n", .{});
    context.Eip = frame_ptr.catch_eip;
    context.Esp = frame_ptr.catch_esp;
    context.Ebp = frame_ptr.catch_ebp;
    return 0; // ExceptionContinueExecution
}

comptime {
    if (native_arch == .x86 and @import("builtin").target.os.tag != .windows) {
        asm (
            \\.global callWndProcSafe_extern
            \\.type callWndProcSafe_extern, @function
            \\callWndProcSafe_extern:
            \\  pushl %ebp
            \\  movl %esp, %ebp
            \\
            \\  // Build SEH frame on stack
            \\  pushl %ebp       // frame.catch_ebp
            \\  pushl %esp       // frame.catch_esp
            \\  pushl $.L_catch  // frame.catch_eip
            \\  pushl $user32_seh_handler // frame.handler
            \\  movl %fs:0, %eax
            \\  pushl %eax       // frame.next
            \\
            \\  // Install SEH
            \\  movl %esp, %fs:0
            \\
            \\  // Call WndProc (stdcall)
            \\  pushl 24(%ebp)
            \\  pushl 20(%ebp)
            \\  pushl 16(%ebp)
            \\  pushl 12(%ebp)
            \\  movl 8(%ebp), %eax
            \\  call *%eax
            \\
            \\.L_cleanup:
            \\  // Uninstall SEH — pop the saved next pointer into ECX so the
            \\  // WndProc's return value in EAX is preserved.
            \\  popl %ecx
            \\  movl %ecx, %fs:0
            \\  addl $16, %esp   // Pop rest of SEH frame
            \\
            \\  movl %ebp, %esp
            \\  popl %ebp
            \\  ret
            \\
            \\.L_catch:
            \\  movl 28(%ebp), %edx
            \\  movl $1, (%edx)
            \\  xorl %eax, %eax
            \\  subl $16, %esp
            \\  jmp .L_cleanup
        );
    }
}

pub const callWndProcSafe = if (native_arch == .x86 and @import("builtin").target.os.tag != .windows) callWndProcSafe_extern else callWndProcSafe_zig;

extern fn callWndProcSafe_extern(wndproc: usize, hwnd: usize, msg: u32, wParam: usize, lParam: isize, err_out: *u32) callconv(.c) isize;

/// x86_64: the guest WndProc is 32-bit code running in compatibility mode
/// (CS=0x23). It must be entered through the compat transition — a direct
/// call from 64-bit mode executes 32-bit bytes as 64-bit code and faults.
/// WASM: the guest WndProc is x86 code at a guest VA — a guest function
/// pointer is not a valid WASM indirect-call index, so it must run on a
/// nested interpreter CPU (mirrors callComparator's WASM path).
fn callWndProcSafe_zig(wndproc: usize, hwnd: usize, msg: u32, wParam: usize, lParam: isize, err_out: *u32) callconv(.c) isize {
    err_out.* = 0;
    if (wndproc == 0) return 0;
    if (native_arch == .x86_64) {
        const compat = @import("../../x86/compat_thunks.zig");
        const result = compat.callCompat32_4(
            @truncate(wndproc),
            @truncate(hwnd),
            msg,
            @truncate(wParam),
            @truncate(@as(u64, @bitCast(lParam))),
        );
        return @as(isize, @bitCast(@as(u64, result)));
    }
    if (comptime @import("../../platform.zig").is_wasm) {
        const x86_cpu = @import("../../x86/cpu.zig");
        const x86_execute = @import("../../x86/execute.zig");
        const teb_mod = @import("../../teb_layout.zig");
        const stack_size: u32 = 64 * 1024;
        var cpu = x86_cpu.Cpu{};
        if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
        const teb_base = teb_mod.tebBaseAddr();
        if (teb_base != 0) cpu.fs_base = @intCast(teb_base);
        // Allocate on the process-wide GuestMemory (not the CPU copy, whose
        // heap cursor is stale) and reuse it: see wndproc_stack_va below.
        const owner = @as(?*const anyopaque, @ptrCast(x86_memory.guest_memory));
        if (wndproc_stack_owner != owner) {
            wndproc_stack_va = if (x86_memory.guest_memory) |gm| gm.guestAlloc(stack_size) else 0;
            wndproc_stack_owner = owner;
        }
        const stack_va = wndproc_stack_va;
        if (stack_va == 0) return 0;
        // HLT byte as the return address so the interpreter halts cleanly.
        // It lives at the bottom of the reused stack region; the stack grows
        // down from the top, so no call frame reaches it.
        const halt_va = stack_va;
        cpu.memory.write8(halt_va, 0xF4); // HLT
        cpu.esp = stack_va + stack_size - 16;
        // stdcall: args pushed right-to-left, then the (halting) return addr.
        cpu.push32(@truncate(@as(u64, @bitCast(@as(i64, lParam)))));
        cpu.push32(@truncate(wParam));
        cpu.push32(msg);
        cpu.push32(@truncate(hwnd));
        cpu.push32(halt_va);
        cpu.eip = @truncate(wndproc);
        x86_execute.run(&cpu);
        return @as(i32, @bitCast(cpu.eax));
    }
    const WndProc = *const fn (usize, u32, usize, isize) callconv(w32cc.WINAPI) isize;
    const func = @as(WndProc, @ptrFromInt(wndproc));
    return func(hwnd, msg, wParam, lParam);
}

// Faithful implementations — Tier 3

/// Reused guest stack for the WASM WndProc runs in callWndProcSafe_zig. The
/// runs are strictly sequential (a WndProc returns before the next message is
/// dispatched), so one region serves every call. Allocating a fresh 64KB
/// stack per message bumped the never-rewinding guest heap cursor on every
/// dispatch - a GUI app posts hundreds of messages a second and exhausted
/// the heap - and the per-call 1-byte halt allocation leaked the same way.
/// Reuse bounds both to one allocation per guest-memory instance (mirrors
/// callComparator).
var wndproc_stack_va: u32 = 0;
var wndproc_stack_owner: ?*const anyopaque = null;
