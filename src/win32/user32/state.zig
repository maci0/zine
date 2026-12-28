//! USER32 shared types, window tables and message-queue state.
//!
//! Imports only `platform`/`runtime` mutexes, `ansi`, `text_utils`, `trace` and
//! the `calling_convention` leaf, so `user32/*.zig` stubs can read the tables
//! and call `callWndProcSafe` without importing the `user32.zig` facade, which
//! imports them for registration (as `kernel32/state.zig`, `gdi32/state.zig`
//! and `msvcrt/state.zig` do). The facade re-exports every name here.

const std = @import("std");
const ansi = @import("../../ansi.zig");
const platform_mod = @import("../../platform.zig");
const runtime_mod = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const native_arch = @import("builtin").target.cpu.arch;

pub const MAX_WINDOWS = 128;
pub const RECT = w32.RECT;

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

pub const WS_VISIBLE: u32 = 0x10000000;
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

/// Guest address of the last registered class WndProc, 0 before the first.
/// Only `callWndProcSafe` may call it: the host cannot run guest code directly.
pub var global_wndproc: std.atomic.Value(usize) = .init(0);
pub var global_hwnd: std.atomic.Value(usize) = .init(0);
pub var main_form_created: std.atomic.Value(bool) = .init(false);
pub var needs_paint: std.atomic.Value(bool) = .init(false);
pub var wndclass_bg_brush: std.atomic.Value(u32) = .init(0); // hbrBackground from RegisterClass
pub var bg_needs_erase: std.atomic.Value(bool) = .init(true); // Set true on first paint / InvalidateRect

/// The window with keyboard focus (SetFocus/GetFocus).
/// Defaults to the main window; IsDialogMessage moves it between the
/// dialog's child controls on Tab and activates buttons on Enter/Escape.
pub var focused_hwnd: std.atomic.Value(usize) = .init(0);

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
    // Convert straight into the guest buffer in bounded chunks: a fixed scratch
    // buffer would cap every copy at its size. Each chunk is one whole
    // converted piece, so the copy stops exactly at `room` and never splits a
    // character's single CP1252 byte (every code point is one byte here, so
    // chunk edges are safe).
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
    // Counted, not converted into a fixed buffer: conversion would cap the
    // answer at the buffer size, and a guest that sizes its buffer from the
    // length getter would truncate a long title.
    return @intCast(ansi.fromUtf8Len(text));
}

/// Guards the window-info table, the per-hwnd text store, and the cached
/// main-window title below: guest threads reach CreateWindowEx /
/// SetWindowLong / SetWindowText concurrently, and the FLTK/web renderer
/// callbacks walk the same tables. Each is check-then-insert on its count
/// or a swap-remove a concurrent walk can tear (count published before the
/// slot is written, or a middle entry overwritten by the last one), so readers
/// get copies, not slices into the table. A plain spinlock is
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
    /// The control id the guest gave: the hMenu argument of CreateWindowEx, or
    /// the id in the dialog template. `id` is the one the frontend knows.
    ctrl_id: i32 = 0,
    /// Atom of the registered class it was created with, 0 for a system class.
    class: u16 = 0,
    /// cbWndExtra bytes. Windows 9x allowed 40.
    extra: [40]u8 = @splat(0),
    /// Its place in the parent's client area; null for the main window.
    rect: ?RECT = null,
    /// A dialog without a procedure, which the main window's is not for either.
    no_proc: bool = false,
    /// Of a combo box with its open list, when `rect` is the closed one; else 0.
    list_height: i32 = 0,
    /// Its place among its siblings: the lowest is in front, then the one made first.
    z: i32 = 0,
    /// A control of a dialog template: it paints itself.
    template: bool = false,
    /// See `owner_draw.invalidate`.
    undrawn: bool = false,
    /// The frontend has other colors for a control than the usual ones.
    colored: bool = false,
    /// The HICON or HBITMAP a static shows.
    picture: usize = 0,
    /// What an edit control has selected, as far as the program did it.
    selection: @import("edit.zig").Selection = .{},
    /// Whether the user changed the text of the edit control since the program set it.
    undoable: bool = false,
    /// The HFONT of a control, 0 for that of the UI.
    font: usize = 0,
    /// The menu bar of a dialog that is not the main window.
    menu: usize = 0,
    mdi: @import("mdi.zig").State = .{},
    // Per-window class-long storage for GetClassLong/SetClassLong:
    // the values SetClassLong stored for this hwnd, keyed below by the
    // GCL_ index. A fixed slot array (not a map) keeps lookups lock-only
    // and bounded; an index outside [-32, 32) is not storable and SetClassLong
    // reports failure for it.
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

/// Value copy of a `WindowInfo` entry: the way to read an entry for a caller
/// that cannot hold `window_info_mutex` across a guest call or other work,
/// since the entry pointer itself moves under swap-remove. The pointer form
/// (`findWindowInfo`) stays for same-thread field updates inside a short
/// section.
pub fn snapshotWindowInfo(hwnd: usize) ?WindowInfo {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const entry = findWindowInfoLocked(hwnd) orelse return null;
    return entry.*;
}

/// Value copies of every entry, in table order. For a caller sweeping the whole
/// table: it acts on the copies after the lock is released, so a guest callback
/// during the sweep cannot deadlock on the non-reentrant spinlock or race a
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
/// GetWndProc after DestroyWindow) would pin entries, since DestroyWindow's
/// removeWindowInfo only runs for live destroys, until the table fills and
/// every later CreateWindowEx child loses its info. Callers must copy the
/// fields they need before releasing `window_info_mutex` (or use
/// `snapshotWindowInfo`): holding the returned pointer across a guest call lets
/// a concurrent `removeWindowInfo` swap-remove its slot out from under the
/// reader.
pub fn findWindowInfo(hwnd: usize) ?*WindowInfo {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    return findWindowInfoLocked(hwnd);
}

/// Drops a destroyed window's entry so create/destroy cycles don't exhaust
/// the 128-slot table (after which WndProc lookup fails).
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
    if (snapshotWindowInfo(hwnd)) |info| if (info.proc != 0 or info.no_proc) return info.proc;
    return getGlobalWndproc();
}

/// Sets one field of a window's info under the lock, allocating the entry
/// when absent (the `getWindowInfo` contract). For the field-by-field
/// writes CreateWindowEx / SetWindowLongA make right after allocating:
/// the pointer that form returns can be moved by a concurrent
/// swap-remove before the caller stores through it, so the store must
/// re-resolve under the lock.
pub fn updateWindowInfo(hwnd: usize, comptime field: std.meta.FieldEnum(WindowInfo), value: FieldType(field)) void {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    const info = getWindowInfoLocked(hwnd) orelse return;
    @field(info, @tagName(field)) = value;
}

fn FieldType(comptime field: std.meta.FieldEnum(WindowInfo)) type {
    return @TypeOf(@field(@as(WindowInfo, undefined), @tagName(field)));
}
pub var edit_hwnd: std.atomic.Value(usize) = .init(0);
pub var rich_edit_hwnd: std.atomic.Value(usize) = .init(0);
/// The guest's LocalAlloc block with the text of the edit control (EM_GETHANDLE), 0
/// until the guest gives or asks for one.
pub var edit_text_handle: std.atomic.Value(usize) = .init(0);
/// Guest-side edit/RichEdit selection (EM_SETSEL/EM_GETSEL), kept in sync
/// with the frontend via renderer.setEditSelectionUtf16 and, in the FLTK UI,
/// renderer.on_edit_selection.
pub var edit_sel_start: std.atomic.Value(i32) = .init(0);
pub var edit_sel_end: std.atomic.Value(i32) = .init(0);

// --- Per-hwnd control text store ---
// SetWindowTextA/WM_SETTEXT on CreateWindowEx child controls (Button, Static,
// …) write here; GetWindowTextA / WM_GETTEXT read it back, so apps can query
// control text uniformly (control-ization of the window text APIs).
pub var hwnd_texts: TextStore(usize) = .{};

/// What a control holds of a text, in bytes.
pub const max_text = 0xFFFF;

/// UTF-8 text up to `max_text` per window handle, or per part of a status bar. The lock
/// covers each scan and copy, and only copies leave it: `set` overwrites an entry in
/// place and `remove` moves the last entry into the freed slot, so a slice held
/// past the lock would read torn bytes or another window's text.
pub fn TextStore(comptime Key: type) type {
    return struct {
        mutex: runtime_mod.Mutex = .{},
        entries: [MAX_WINDOWS]Entry = undefined,
        count: usize = 0,

        /// `long` has the text when `short` is too small for it.
        const Entry = struct {
            key: Key,
            short: [512]u8 = undefined,
            len: u16 = 0,
            long: []u8 = &.{},

            fn slice(e: *const Entry) []const u8 {
                return if (e.long.len > 0) e.long else e.short[0..e.len];
            }
        };

        fn indexLocked(self: *@This(), key: Key) ?usize {
            for (self.entries[0..self.count], 0..) |*e, i| {
                if (e.key == key) return i;
            }
            return null;
        }

        /// Dropped when the key is new and every slot is taken, cut at 512 bytes when
        /// there is no memory for more.
        pub fn set(self: *@This(), key: Key, text: []const u8) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const i = self.indexLocked(key) orelse self.count;
            if (i == self.entries.len) return;
            const e = &self.entries[i];
            if (i == self.count) e.* = .{ .key = key };
            self.count = @max(self.count, i + 1);
            const long: []u8 = if (text.len > e.short.len) runtime_mod.gpa().dupe(u8, text_utils.truncateUtf8(text, max_text)) catch &.{} else &.{};
            const short = text_utils.truncateUtf8(text, e.short.len);
            @memcpy(e.short[0..short.len], short);
            e.len = @intCast(short.len);
            runtime_mod.gpa().free(e.long);
            e.long = long;
        }

        /// The key's whole text, for the caller to free; "" when it has none, or no
        /// memory is left.
        pub fn dupe(self: *@This(), allocator: std.mem.Allocator, key: Key) []const u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            const i = self.indexLocked(key) orelse return "";
            return allocator.dupe(u8, self.entries[i].slice()) catch "";
        }

        /// The key's text copied into `buf`, cut on a UTF-8 boundary so the
        /// ANSI/wide conversions never see half a sequence; "" when it has none.
        pub fn copy(self: *@This(), key: Key, buf: []u8) []const u8 {
            self.mutex.lock();
            defer self.mutex.unlock();
            const e = &self.entries[self.indexLocked(key) orelse return ""];
            const text = text_utils.truncateUtf8(e.slice(), buf.len);
            @memcpy(buf[0..text.len], text);
            return buf[0..text.len];
        }

        /// Frees a destroyed window's slot; an unknown key is a no-op.
        pub fn remove(self: *@This(), key: Key) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            const i = self.indexLocked(key) orelse return;
            runtime_mod.gpa().free(self.entries[i].long);
            self.count -= 1;
            self.entries[i] = self.entries[self.count];
        }
    };
}

// Main-window geometry/style/flags: written by CreateWindowEx/SetWindowPos
// on any guest thread and read by paint/message code on others, so each
// field is atomic (single-word). Compound read-modify-write sequences
// (e.g. MoveWindow computing client size from style+menu) are not atomic across
// fields.
pub var window_style: std.atomic.Value(u32) = .init(0);
pub var window_exstyle: std.atomic.Value(u32) = .init(0);
pub var window_x: std.atomic.Value(i32) = .init(0);
pub var window_y: std.atomic.Value(i32) = .init(0);
pub var window_width: std.atomic.Value(i32) = .init(0);
pub var window_height: std.atomic.Value(i32) = .init(0);
pub var window_has_menu: std.atomic.Value(bool) = .init(false);

pub var current_client_width: std.atomic.Value(i32) = .init(160);
pub var current_client_height: std.atomic.Value(i32) = .init(144);

pub var has_activated: std.atomic.Value(bool) = .init(false);

/// Atomic accessors for the main-window identity fields. Written by
/// CreateWindowEx/RegisterClass/SetFocus on one guest thread, read by
/// message dispatch on others; each word is atomic. (`global_wndproc`
/// is a pointer-width atomic; a concurrent RegisterClass replacing it
/// mid-dispatch hands the caller the new proc, never a torn pointer.)
fn Field(comptime field: anytype) type {
    const T = @FieldType(@TypeOf(field.*), "raw");
    return struct {
        fn get() T {
            return field.load(.acquire);
        }
        fn set(value: T) void {
            field.store(value, .release);
        }
    };
}

pub const getEditHwnd = Field(&edit_hwnd).get;
pub const setEditHwnd = Field(&edit_hwnd).set;
pub const getRichEditHwnd = Field(&rich_edit_hwnd).get;
pub const setRichEditHwnd = Field(&rich_edit_hwnd).set;
pub const getEditSelStart = Field(&edit_sel_start).get;
pub const setEditSelStart = Field(&edit_sel_start).set;
pub const getEditSelEnd = Field(&edit_sel_end).get;
pub const setEditSelEnd = Field(&edit_sel_end).set;
pub const getGlobalWndproc = Field(&global_wndproc).get;
pub const setGlobalWndproc = Field(&global_wndproc).set;
pub const getGlobalHwnd = Field(&global_hwnd).get;
pub const setGlobalHwnd = Field(&global_hwnd).set;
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

pub const getWndclassBgBrush = Field(&wndclass_bg_brush).get;
pub const setWndclassBgBrush = Field(&wndclass_bg_brush).set;
pub const getFocusedHwnd = Field(&focused_hwnd).get;
pub const setFocusedHwnd = Field(&focused_hwnd).set;

pub const getMainFormCreated = Field(&main_form_created).get;
pub const setMainFormCreated = Field(&main_form_created).set;
pub const getNeedsPaint = Field(&needs_paint).get;
pub fn setNeedsPaint(v: bool) void {
    needs_paint.store(v, .release);
    if (v) wakeQueue();
}
/// Whether the WM_PAINT the guest got is one that only wakes its loop, with nothing to paint.
pub var idle_paint: std.atomic.Value(bool) = .init(false);

/// Has the main window painted anew, its background first.
pub fn repaint() void {
    bg_needs_erase.store(true, .release);
    setNeedsPaint(true);
}
pub const getBgNeedsErase = Field(&bg_needs_erase).get;
pub const setBgNeedsErase = Field(&bg_needs_erase).set;
pub const getHasActivated = Field(&has_activated).get;
pub const setHasActivated = Field(&has_activated).set;
pub const getWindowStyle = Field(&window_style).get;
pub const setWindowStyle = Field(&window_style).set;
pub const getWindowExStyle = Field(&window_exstyle).get;
pub const setWindowExStyle = Field(&window_exstyle).set;
pub const getWindowX = Field(&window_x).get;
pub const setWindowX = Field(&window_x).set;
pub const getWindowY = Field(&window_y).get;
pub const setWindowY = Field(&window_y).set;
pub const getWindowWidth = Field(&window_width).get;
pub const setWindowWidth = Field(&window_width).set;
pub const getWindowHeight = Field(&window_height).get;
pub const setWindowHeight = Field(&window_height).set;
pub const getWindowHasMenu = Field(&window_has_menu).get;
pub const setWindowHasMenu = Field(&window_has_menu).set;
pub const getCurrentClientWidth = Field(&current_client_width).get;
pub const setCurrentClientWidth = Field(&current_client_width).set;
pub const getCurrentClientHeight = Field(&current_client_height).get;
pub const setCurrentClientHeight = Field(&current_client_height).set;

/// Woken by everything the message pumps check: posted messages and commands,
/// a requested repaint, and a dismissed modal dialog.
pub var queue_event: runtime_mod.Condition = .{};

/// Call after publishing the change, outside the lock a woken pump takes.
pub fn wakeQueue() void {
    queue_event.broadcast();
    runtime_mod.object_signaled.broadcast(); // MsgWaitForMultipleObjects
}

pub var pending_command: ?u32 = null;
pub var pending_command_mutex: platform_mod.Mutex = .{};

/// A program that posts to itself for a while must not lose its WM_QUIT.
pub var pending_messages: [1024]MSG = undefined;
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

/// Posts a message ahead of those that wait: TranslateMessage's characters come before
/// the next keystroke.
pub fn postMessageNext(hwnd: usize, message: u32, wParam: usize, lParam: isize) void {
    defer wakeQueue();
    pending_command_mutex.lock();
    defer pending_command_mutex.unlock();
    const before = (pending_messages_tail + pending_messages.len - 1) % pending_messages.len;
    if (before == pending_messages_head) return; // full
    pending_messages[before] = makeMsg(hwnd, message, wParam, lParam);
    pending_messages_tail = before;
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
        right += 16; // SM_CXVSCROLL
    }
    if ((dwStyle & WS_HSCROLL) != 0) {
        bottom += 16; // SM_CYHSCROLL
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
/// underflow. A zero here would say "posted at boot": the age would come out as
/// the whole session uptime.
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
    defer wakeQueue(); // After the unlock: the woken pump takes the lock.
    pending_command_mutex.lock();
    defer pending_command_mutex.unlock();
    pending_command = id;
}

/// The popup dialog in front, which gets the commands of its controls; 0 when
/// they are the main window's.
pub var command_target: std.atomic.Value(usize) = .init(0);

/// Window a click in the frontend sends WM_COMMAND to.
pub fn commandTarget() usize {
    const dialog = command_target.load(.acquire);
    return if (dialog != 0) dialog else getGlobalHwnd();
}

/// WM_COMMAND for a click in the frontend, from the control when it is known.
pub fn commandMsg(id: u32) MSG {
    const target = commandTarget();
    var control = if (id != 0 and id <= 0xFFFF) childWithId(target, @intCast(id)) else 0;
    // A menu command has no control, and may share its id with one.
    if (!@import("message.zig").isButton(control)) control = 0;
    return makeMsg(target, w32.WM_COMMAND, id, @intCast(control));
}

/// Child of `parent` with a control id, or 0.
pub fn childWithId(parent: usize, id: i32) usize {
    window_info_mutex.lock();
    defer window_info_mutex.unlock();
    for (window_info_table[0..window_info_count]) |*info| {
        if (info.parent == parent and info.ctrl_id == id and (@as(u32, @bitCast(info.style)) & w32.WS_CHILD) != 0) return info.hwnd;
    }
    return 0;
}

/// Posts a message to the queue targeting a specific hwnd.
pub fn postMessageTo(hwnd: usize, message: u32, wParam: usize, lParam: isize) void {
    _ = tryPostMessage(hwnd, message, wParam, lParam);
}

/// False when the queue is full.
pub fn tryPostMessage(hwnd: usize, message: u32, wParam: usize, lParam: isize) bool {
    defer wakeQueue(); // After the unlock: the woken pump takes the lock.
    pending_command_mutex.lock();
    defer pending_command_mutex.unlock();
    return enqueuePendingMessage(makeMsg(hwnd, message, wParam, lParam));
}

/// `postMessageTo`, unless the same message already waits in the queue.
pub fn postMessageOnce(hwnd: usize, message: u32, wParam: usize, lParam: isize) void {
    {
        pending_command_mutex.lock();
        defer pending_command_mutex.unlock();
        var at = pending_messages_tail;
        while (at != pending_messages_head) : (at = (at + 1) % pending_messages.len) {
            const msg = &pending_messages[at];
            if (msg.hwnd == hwnd and msg.message == message and msg.wParam == wParam and msg.lParam == lParam) return;
        }
    }
    postMessageTo(hwnd, message, wParam, lParam);
}

/// Posts WM_HSCROLL or WM_VSCROLL. A thumb that still moves takes the place of its last
/// position when the guest has not read that yet.
pub fn postScroll(hwnd: usize, message: u32, wParam: usize, lParam: isize) void {
    const SB_THUMBTRACK = 5;
    {
        pending_command_mutex.lock();
        defer pending_command_mutex.unlock();
        if (pending_messages_head != pending_messages_tail and wParam & 0xFFFF == SB_THUMBTRACK) {
            const newest = &pending_messages[(pending_messages_head + pending_messages.len - 1) % pending_messages.len];
            const now = makeMsg(hwnd, message, wParam, lParam);
            if (newest.hwnd == now.hwnd and newest.message == now.message and newest.lParam == now.lParam and newest.wParam & 0xFFFF == SB_THUMBTRACK) {
                newest.* = now;
                return;
            }
        }
    }
    postMessageTo(hwnd, message, wParam, lParam);
}

/// Guest threads that have made a window. All messages share one queue, and only
/// these take what is for a window: a worker's message loop would lose it.
var window_threads: [@import("../thread_limits.zig").MAX_GUEST_THREADS + 1]std.atomic.Value(u32) = @splat(.init(0));

/// Records that the thread `id` makes a window.
pub fn addWindowThread(id: u32) void {
    for (&window_threads) |*slot| {
        const taken = slot.cmpxchgStrong(0, id, .acq_rel, .acquire) orelse return;
        if (taken == id) return;
    }
}

/// Whether any thread has made a window, but not the thread `id`.
pub fn isWindowlessThread(id: u32) bool {
    for (&window_threads, 0..) |*slot, i| switch (slot.load(.acquire)) {
        0 => return i != 0,
        else => |owner| if (owner == id) return false,
    };
    return false;
}

/// Active secondary top-level form (e.g. Delphi modal/popup form); 0 means main_hwnd.
var active_form_hwnd: std.atomic.Value(usize) = .init(0);

pub fn getActiveFormHwnd() usize {
    return active_form_hwnd.load(.acquire);
}

pub fn setActiveFormHwnd(hwnd: usize) void {
    active_form_hwnd.store(hwnd, .release);
}

pub fn activeTargetHwnd() usize {
    const active = getActiveFormHwnd();
    return if (active != 0) active else getGlobalHwnd();
}

pub fn postGenericMessage(msg_id: u32, wParam: usize, lParam: isize) void {
    postMessageTo(activeTargetHwnd(), msg_id, wParam, lParam);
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
            \\  // Uninstall SEH: pop the saved next pointer into ECX so the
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

/// Hosts without the assembly above. `callGuest` enters the 32-bit code through
/// the compat transition or an interpreter; a nested call (a WndProc that sends
/// a message) gets a guest stack of its own.
fn callWndProcSafe_zig(wndproc: usize, hwnd: usize, msg: u32, wParam: usize, lParam: isize, err_out: *u32) callconv(.c) isize {
    err_out.* = 0;
    if (wndproc == 0) return 0;
    const result = @import("../com.zig").callGuest(wndproc, .{
        @as(u32, @truncate(hwnd)),
        msg,
        @as(u32, @truncate(wParam)),
        @as(u32, @truncate(@as(usize, @bitCast(lParam)))),
    });
    return @as(i32, @bitCast(result));
}

/// Calls the TimerProc a WM_TIMER carries in lParam: TimerProc(hwnd, WM_TIMER,
/// id, tick count). False when the message has none.
pub fn callTimerProc(msg: MSG) bool {
    if (msg.message != w32.WM_TIMER or msg.lParam == 0) return false;
    var err_flag: u32 = 0;
    _ = callWndProcSafe(@intCast(msg.lParam), msg.hwnd, msg.message, msg.wParam, @bitCast(@as(usize, msg.time)), &err_flag);
    return true;
}

// Tier 3
