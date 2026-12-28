//! Unified GUI rendering and input abstraction layer.
//!
//! Backends: Web UI via WebSocket or native FLTK. Manages the shared
//! framebuffer, input state, and UI component synchronization.

const std = @import("std");
const runtime = @import("../runtime.zig");
const path_utils = @import("../path_utils.zig");
const web_ui = @import("web_ui.zig");
const fltk_ui = @import("fltk_ui.zig");
const font_sheet = @import("font_sheet.zig");
const browser_ui = @import("browser_ui.zig");
const desktop_icons = @import("desktop_icons.zig");
const json_escape = @import("../json_escape.zig");
const escaped = json_escape.escaped;
const log = @import("../log.zig");
const text_utils = @import("../text_utils.zig");

/// Available rendering backends.
pub const Backend = enum {
    /// Web-based UI using a WebSocket server and HTML5 Canvas frontend.
    web_ui,
    /// Native UI using the Fast Light Tool Kit (FLTK).
    fltk,
    /// Browser WASM UI via `zine_ui` host imports (`-Dbrowser_ui=true`).
    browser_wasm,
    /// No GUI backend (headless mode).
    none,
};

/// Active backend, defaulting to none until an entry point selects one.
/// Entry points that skip `init` (WASM, tests) must not inherit a web server.
pub var active_backend: Backend = .none;

// --- Framebuffer (shared rendering surface) ---

/// Shared BGRA framebuffer capacity (1024x1024x4). Single source of truth for sizing/clearing.
pub const framebuf_bytes: usize = 1024 * 1024 * 4;

/// Shared BGRA framebuffer surface.
pub var global_framebuf: []u8 = &[_]u8{};
/// Current framebuffer width (atomic: written by guest, read by backend threads).
pub var global_width: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
/// Current framebuffer height (see `global_width`).
pub var global_height: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
/// Whether guest set resolution explicitly (atomic for concurrent readers).
pub var resolution_set: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Acquire-load of width (`setResolution` clamp bounds any torn w/h pair).
pub fn frameWidth() u32 {
    return global_width.load(.acquire);
}
pub fn frameHeight() u32 {
    return global_height.load(.acquire);
}
pub fn setFrameWidth(w: u32) void {
    global_width.store(w, .release);
}
pub fn setFrameHeight(h: u32) void {
    global_height.store(h, .release);
}
pub fn resolutionIsSet() bool {
    return resolution_set.load(.acquire);
}
pub fn setResolutionIsSet(v: bool) void {
    resolution_set.store(v, .release);
}

// --- Input State (written by backend, read by stubs) ---

/// Guards every field in this section. The writers are the GUI backend
/// threads (one per web client, plus the FLTK thread) and the readers are the
/// guest thread inside the GetKeyboardState / GetCursorPos / DirectInput
/// stubs. Without it the 256-byte `keyboard_state` copy can be read half
/// updated, and `mouse_dx` / `mouse_dy`, which DirectInput reads and clears in
/// two steps, lose a delta that arrives in between. Every critical section that
/// takes this lock is a few arithmetic ops or a memcpy: no socket writes, no
/// guest calls, so the spinlock never waits on I/O.
pub var input_mutex: runtime.Mutex = .{};

/// Current state of the keyboard (256 keys).
pub var keyboard_state: [256]u8 = @as([256]u8, @splat(0));
/// Last recorded X coordinate of the mouse.
pub var last_mouse_x: i32 = 0;
/// Last recorded Y coordinate of the mouse.
pub var last_mouse_y: i32 = 0;
/// State of mouse buttons (0=left, 1=right, 2=middle, 3=x1).
pub var mouse_buttons: [4]u8 = @as([4]u8, @splat(0));
/// Accumulated mouse X delta (for DirectInput).
pub var mouse_dx: i32 = 0;
/// Accumulated mouse Y delta (for DirectInput).
pub var mouse_dy: i32 = 0;
/// Accumulated mouse Z (wheel) delta (for DirectInput).
pub var mouse_dz: i32 = 0;

// --- Cached state for reconnecting clients (web_ui internal) ---

/// Cached JSON representation of the current dynamic menu.
pub var dynamic_menu_json: ?[]const u8 = null;
/// Cached JSON representation of the current icon.
pub var icon_json: ?[]const u8 = null;
/// Cached JSON representation of the active dialog.
pub var active_dialog: ?[]const u8 = null;
/// Cached common dialog, which can be open over a dialog of the guest.
pub var active_common_dialog: ?[]const u8 = null;
/// Cached modeless find dialog, replayed like a modal one so a reconnecting
/// client gets its find window back. Kept apart from active_dialog: closing
/// the find dialog must not drop a modal prompt cached behind it.
pub var active_find_dialog: ?[]const u8 = null;
/// Cached typed message box awaiting an answer; replayed like a dialog
/// so a (re)connecting client sees (and can answer) the pending prompt.
pub var active_message_box: ?[]const u8 = null;
/// Cached JSON representation of the last window position.
pub var last_window_pos_json: ?[]const u8 = null;
/// Cached JSON representation of the last window title.
pub var last_title_json: ?[]const u8 = null;
/// Cached JSON representation of the last set resolution.
pub var last_resolution_json: ?[]const u8 = null;
/// Cached JSON representation of the last edit control state.
pub var last_edit_control_json: ?[]const u8 = null;
/// Cached JSON representation of the last audio format.
pub var last_audio_format_json: ?[]const u8 = null;
/// Cached JSON representation of the last controls state.
pub var last_controls_json: ?[]const u8 = null;
/// List of cached control text updates for replay.
pub var cached_control_text_updates: std.ArrayList([]const u8) = .empty;

var g_allocator: std.mem.Allocator = undefined;
/// True once renderer.init() ran. Console apps keep the .none backend and never
/// call init(), so g_allocator stays undefined and cache paths must skip it.
var g_allocator_ready: bool = false;
/// Milliseconds between two pushed frames.
const frame_interval_ms: i64 = 16;
var last_frame_time: ?i64 = null;

// --- Frame Batching ---

/// Whether the screen contents have changed and need to be flushed to the backend.
/// Atomic: any guest thread marks dirty while the message pump flushes;
/// a plain check-then-clear would lose a mark that lands between the check and
/// the clear, and the frame would wait for the next draw.
pub var screen_dirty: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Marks the screen as dirty, indicating a frame update is needed.
pub fn markScreenDirty() void {
    screen_dirty.store(true, .release);
}

/// Polls pending host input events (keyboard/mouse/close) when running under
/// the browser WASM backend. No-op on threaded native backends and headless mode.
pub fn pollHostEvents() void {
    if (active_backend == .browser_wasm) {
        browser_ui.pollEvents();
    }
}

/// Whether the last frame was one the guest presented, so that a flush may follow
/// it without a wait.
var frame_presented: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Pushes a frame the guest presents, with what was waiting for a flush.
pub fn presentFrame() void {
    screen_dirty.store(false, .release);
    pushFrame();
    frame_presented.store(true, .release);
}

/// Whether a frame could be pushed now without a wait.
pub fn frameIsDue() bool {
    return runtime.monoMilliTimestamp() - (last_frame_time orelse return true) >= frame_interval_ms;
}

/// Flushes the framebuffer to the backend if it has been marked as dirty. What a
/// guest draws after it presented a frame shows at once: the frames pace it, and a
/// wait here too would halve their rate.
pub fn flushScreenIfDirty() void {
    // Load first: this runs on every empty PeekMessage poll, and an atomic
    // swap takes the cache line exclusive even when nothing is dirty. The
    // swap still arbitrates when the load saw dirty set: exactly one caller
    // takes the transition to false and pushes, and a mark landing after a
    // false load stays set for the next flush.
    if (!screen_dirty.load(.acquire)) return;
    if (screen_dirty.swap(false, .acq_rel)) {
        if (frame_presented.swap(false, .acq_rel)) sendFrame() else pushFrame();
    }
}

// --- Input Callbacks (set by Win32 stubs, called by backend) ---

/// Callback for menu or control commands (WM_COMMAND).
pub var on_command: ?*const fn (u32) void = null;
/// A click on the control with this id, from a frontend that tells those from menu commands.
pub var on_click: ?*const fn (u32) void = null;
/// Callback for window resize events (WM_SIZE).
pub var on_resize: ?*const fn (i32, i32, usize) void = null;
/// Callback for keyboard events (WM_KEYDOWN/UP).
pub var on_key_event: ?*const fn (usize, bool) void = null;
/// Callback for mouse events (WM_MOUSEMOVE/LBUTTONDOWN/etc).
pub var on_mouse_event: ?*const fn (u32, i32, i32) void = null; // (msg_id, x, y)
/// Mouse wheel: (delta, x, y). Called by backends when the wheel turns.
pub var on_wheel_event: ?*const fn (i32, i32, i32) void = null;
/// Callback for window close events (WM_CLOSE).
pub var on_close: ?*const fn () void = null;
/// Callback for dialog cancellation.
pub var on_cancel_dialog: ?*const fn () void = null;
/// Callback for file upload events.
pub var on_file_uploaded: ?*const fn ([]const u8) void = null;
/// The same from the file dialog of the FLTK UI: the Win32 path, the number of the file
/// type from 1, and whether to open the file read-only.
pub var on_file_chosen: ?*const fn ([]const u8, u32, bool) void = null;
/// Callback for text find/replace actions.
pub var on_find_action: ?*const fn ([]const u8, []const u8, []const u8, bool, bool) void = null;
/// Callback for the color dialog result (0x00RRGGBB).
pub var on_color_selected: ?*const fn (u32) void = null;

/// Callback for listbox item selection (web/FLTK click).
pub var on_listbox_select: ?*const fn (u32, i32) void = null;
/// The width of each character below 256 in the font of the FLTK UI, in 1/64 pixel.
pub var ui_char_widths: ?[256]u16 = null;

/// How wide the FLTK UI draws a text, null in the other UIs. A character past 255
/// counts as an M.
pub fn uiTextWidth(comptime Unit: type, text: []align(1) const Unit) ?i32 {
    const widths = if (ui_char_widths) |*known| known else return null;
    var total: u64 = 0;
    for (text) |unit| total += widths[if (unit < widths.len) unit else 'M'];
    return std.math.lossyCast(i32, (total + 63) / 64);
}

/// The user opened (true) or closed a branch of a tree, by the index of its item.
pub var on_branch: ?*const fn (u32, i32, bool) void = null;
/// The user clicked a row of a list or tree twice.
pub var on_row_open: ?*const fn (u32) void = null;
/// A right click on a control, at (x, y) in the client area of the front window; (-1, -1)
/// for the menu key.
pub var on_right_click: ?*const fn (u32, i32, i32) void = null;
/// The user clicked the check box or the state image of a row: the control's id and the row.
pub var on_row_check: ?*const fn (u32, i32) void = null;
/// The user selected (true) or deselected a row of a list that takes several. The row with
/// the focus follows in `on_listbox_select`.
pub var on_row_select: ?*const fn (u32, i32, bool) void = null;
/// A button of the mouse went down on a list view or a tree: the row there, -1 for none, and
/// the column. It is followed by what that does.
pub var on_row_hit: ?*const fn (u32, i32, i32) void = null;
/// A button that `setMenuButtons` shows was clicked: its SC_* command.
pub var on_menu_button: ?*const fn (u32) void = null;
/// The user went to a control.
pub var on_focus: ?*const fn (u32) void = null;
/// A button of a toolbar: the id of that, the place of the button, and whether it was its
/// arrow.
pub var on_tool: ?*const fn (u32, i32, bool) void = null;
/// The pointer rests at (x, y) of the front window's client area, over the control with
/// the id or, for 0, over what the guest paints. `showTip` answers.
pub var on_pointer_rest: ?*const fn (u32, i32, i32) void = null;
/// The user moved a scroll bar or a trackbar: its id, an SB_* code and where the thumb is.
pub var on_scroll: ?*const fn (u32, u32, i32) void = null;
/// A click on the header of a list view's column, or its new width.
pub var on_column: ?*const fn (u32, i32, ?i32) void = null;
/// The menu bar of the FLTK UI is about to open. Returns whether the guest is asked for
/// changes, with `menu_ready` set once it has made them.
pub var on_menu_open: ?*const fn () bool = null;
pub var menu_ready: std.atomic.Value(bool) = .init(false);
/// What the user does with a combo box besides choosing an entry.
pub const ComboAct = enum(u8) { opens, cancelled, chosen, enter, escape };
/// Its id and the act. Returns whether the guest is asked for changes, as `on_menu_open`.
pub var on_combo: ?*const fn (u32, ComboAct) bool = null;
/// The user's selection in the text editor, in code points.
pub var on_edit_selection: ?*const fn (i32, i32) void = null;
/// Callback for text typed in an edit control of a dialog.
pub var on_control_text: ?*const fn (u32, []const u8) void = null;

/// Message-box answer (Win32 id) reported by the frontend, for the guest thread
/// that waits in `showMessageBoxTyped`.
pub var message_box_chosen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var message_box_result: std.atomic.Value(i32) = std.atomic.Value(i32).init(1);
var message_box_answered: runtime.Condition = .{};

/// Reports the answer. The result goes first, as in `chooseContextMenu`.
pub fn answerMessageBox(id: i32) void {
    message_box_result.store(id, .release);
    message_box_chosen.store(true, .release);
    message_box_answered.broadcast();
}

// --- Edit text cache (synced from frontend textarea) ---

/// Cap on the shared edit cache: a web `text_sync` of the largest size
/// (`max_sync_text_len` in web_ui.zig) in which every byte is a line feed that
/// gets its carriage return back. Guest `WM_SETTEXT` reaches the same cache, so
/// the bound is checked here, before any growth allocation.
pub const max_edit_text_len: usize = 2 * 65536;

/// Shared buffer for edit control text data.
pub var edit_text_data: []u8 = &[_]u8{};
/// Capacity of the edit text data buffer.
pub var edit_text_data_cap: usize = 0;
/// Guards `edit_text_data`: web/FLTK backend threads replace it wholesale
/// (`text_sync` / edit callback) while the guest thread reads it in the
/// EDIT wndproc and appends via `editInsertChar`. Without it a grow frees
/// the buffer under a reader (torn len/ptr, use-after-free) and two writers
/// lose each other's text. Readers copy out under this lock; no guest call
/// or socket write runs inside it (spinlock, short sections only).
pub var edit_text_mutex: runtime.Mutex = .{};

/// Copies the current edit text into `allocator`. The result is caller-owned:
/// a backend thread cannot free it under the reader.
pub fn copyEditText(allocator: std.mem.Allocator) []const u8 {
    edit_text_mutex.lock();
    defer edit_text_mutex.unlock();
    return allocator.dupe(u8, edit_text_data) catch |err| {
        // An allocation failure reads as empty text to the guest; without this
        // log line it looks like an EDIT control that holds none.
        log.err("renderer: copyEditText could not copy {d} bytes of edit text: {t}; reporting empty text", .{ edit_text_data.len, err });
        return &[_]u8{};
    };
}

/// Returns the length of the current edit text data. Takes
/// `edit_text_mutex`; do not call with it held (spinlock is not reentrant).
pub fn editTextLen() usize {
    edit_text_mutex.lock();
    defer edit_text_mutex.unlock();
    return edit_text_data.len;
}

/// Sets the edit text data from a slice, growing the buffer if necessary.
pub fn setEditTextFromSlice(text: []const u8) void {
    edit_text_mutex.lock();
    defer edit_text_mutex.unlock();
    setEditTextFromSliceLocked(text);
    edit_modified.store(false, .release);
}

/// EM_GETMODIFY: whether the text differs from what the guest set.
pub var edit_modified: std.atomic.Value(bool) = .init(false);

/// Takes the text the user typed. Both UIs end a line with a line feed; the text
/// of a Win32 edit control has CR LF there.
pub fn setEditTextFromUi(text: []const u8) void {
    if (!g_allocator_ready) return;
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(g_allocator);
    // The worst case at once, so no append can fail halfway.
    lines.ensureTotalCapacityPrecise(g_allocator, text.len + std.mem.countScalar(u8, text, '\n')) catch |err| {
        log.err("renderer: {d} bytes of typed text could not be copied: {t}; update dropped", .{ text.len, err });
        return;
    };
    for (text, 0..) |ch, i| {
        if (ch == '\n' and (i == 0 or text[i - 1] != '\r')) lines.appendAssumeCapacity('\r');
        lines.appendAssumeCapacity(ch);
    }
    edit_text_mutex.lock();
    defer edit_text_mutex.unlock();
    if (std.mem.eql(u8, edit_text_data, lines.items)) return;
    setEditTextFromSliceLocked(lines.items);
    edit_modified.store(true, .release);
    edit_undoable.store(true, .release);
}

/// Test/fuzz hook: installs the cache allocator without bringing up a
/// backend (framebuffer, sockets), and reports the previous one so callers
/// can restore it. Production paths use `init`.
pub fn swapAllocatorForTest(allocator: std.mem.Allocator) ?std.mem.Allocator {
    // Null reports "no allocator was installed", so callers skip restores
    // that would dereference the undefined value init() never set.
    const previous: ?std.mem.Allocator = if (g_allocator_ready) g_allocator else null;
    g_allocator = allocator;
    g_allocator_ready = true;
    return previous;
}

/// Restores the allocator `swapAllocatorForTest` displaced (null leaves the
/// current one installed and the cache unready again).
pub fn restoreAllocatorForTest(previous: ?std.mem.Allocator) void {
    if (previous) |allocator| {
        g_allocator = allocator;
        g_allocator_ready = true;
    } else {
        g_allocator_ready = false;
    }
}

/// Frees the edit cache buffer allocated with `allocator` and resets it to
/// empty. Tests/fuzz restore state through this so no allocation outlives
/// the allocator that grew it.
pub fn clearEditText(allocator: std.mem.Allocator) void {
    edit_text_mutex.lock();
    defer edit_text_mutex.unlock();
    if (edit_text_data_cap > 0) allocator.free(edit_text_data.ptr[0..edit_text_data_cap]);
    edit_text_data = &[_]u8{};
    edit_text_data_cap = 0;
}

/// `setEditTextFromSlice` with `edit_text_mutex` already held.
fn setEditTextFromSliceLocked(text: []const u8) void {
    if (!g_allocator_ready) return;
    if (text.len > max_edit_text_len) {
        log.warn("renderer: edit text of {d} bytes exceeds {d}-byte cap; update dropped", .{ text.len, max_edit_text_len });
        return;
    }
    const needed = text.len + 1; // +1 for null terminator
    if (needed > edit_text_data_cap) {
        // Grow buffer
        const new_cap = @max(needed, edit_text_data_cap * 2);
        const new_buf = g_allocator.alloc(u8, new_cap) catch |err| {
            log.err("renderer: setEditText could not grow the edit buffer to {d} bytes: {t}; update dropped", .{ new_cap, err });
            return;
        };
        if (edit_text_data_cap > 0) g_allocator.free(edit_text_data.ptr[0..edit_text_data_cap]);
        edit_text_data.ptr = new_buf.ptr;
        edit_text_data_cap = new_cap;
    }
    @memcpy(edit_text_data.ptr[0..text.len], text);
    edit_text_data.ptr[text.len] = 0; // null terminate for C compat
    edit_text_data.len = text.len;
}

/// Handles WM_CHAR for the EDIT control: appends a character to the shared
/// edit buffer (or deletes the last code point on backspace) and pushes the
/// new text to the frontend so the native textarea stays in sync with
/// guest-driven input (SendMessage/PostMessage WM_CHAR).
pub fn editInsertChar(cp: u21) void {
    if (!g_allocator_ready) return;
    const backspace = cp == 0x08;
    if ((cp < 0x20 and cp != '\t' and !backspace) or cp == 0x7F) return;
    var utf8: [4]u8 = undefined;
    const added = if (backspace) "" else utf8[0 .. std.unicode.utf8Encode(cp, &utf8) catch return];
    // Mutate under the lock, push after releasing it: `setEditText` writes
    // sockets / enqueues, and a backend thread replacing the buffer meanwhile
    // must not free the slice being pushed.
    const text = blk: {
        edit_text_mutex.lock();
        defer edit_text_mutex.unlock();
        // Backspace drops the last grapheme cluster: combining marks, ZWJ
        // sequences, flags and line ends go whole.
        const old = edit_text_data;
        const kept = if (!backspace) old.len else if (std.mem.endsWith(u8, old, "\r\n")) old.len - 2 else text_utils.prevGraphemeStart(old, old.len);
        if (kept + added.len > max_edit_text_len) return;
        const text = std.mem.concat(g_allocator, u8, &.{ old[0..kept], added }) catch |err| {
            log.err("renderer: editInsertChar could not copy the edit text: {t}; U+{X} dropped", .{ err, cp });
            return;
        };
        setEditTextFromSliceLocked(text);
        edit_modified.store(true, .release);
        break :blk text;
    };
    defer g_allocator.free(text);
    setEditText(text);
}

// --- Context menu blocking ---

/// Whether a context menu selection has been made. Atomic: the guest thread
/// polls this while FLTK/web backend threads store the selection.
pub var context_menu_chosen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// The ID of the item chosen from the context menu.
pub var context_menu_result: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
/// Wakes the guest thread that waits in TrackPopupMenu.
pub var on_context_menu_chosen: ?*const fn () void = null;

/// Reports the chosen item to the waiting guest thread. The result goes first,
/// so a guest that sees `context_menu_chosen` also sees it.
pub fn chooseContextMenu(id: u32) void {
    context_menu_result.store(id, .release);
    context_menu_chosen.store(true, .release);
    if (on_context_menu_chosen) |cb| cb();
}

// --- Cached JSON replay state (written by guest thread, read by web clients) ---

/// Guards the cached_*_json fields and cached_control_text_updates below:
/// writers free-and-replace under this lock, web_ui's reconnect burst reads
/// under it, so a client can never observe a freed buffer.
pub var cache_mutex: runtime.Mutex = .{};

/// Replaces a cached JSON string under `cache_mutex`, freeing the old value.
/// Takes ownership of nothing; duplicates `json` first so callers keep theirs.
/// Without a backend nothing replays it, and there is no allocator to copy with.
fn cacheReplace(field: *?[]const u8, json: []const u8) void {
    if (!g_allocator_ready) return;
    const owned = g_allocator.dupe(u8, json) catch |err| {
        // The live frame still went out; only the reconnect-replay copy is
        // lost. Log it, as cacheControlUpdate does, so a desynced client is not
        // mistaken for a guest UI bug.
        log.err("renderer: cached frame copy failed ({d} bytes will not replay to reconnecting clients): {t}", .{ json.len, err });
        return;
    };
    cache_mutex.lock();
    defer cache_mutex.unlock();
    if (field.*) |old| g_allocator.free(old);
    field.* = owned;
}

/// Drops a cached JSON string, freeing it. The field owns what cacheReplace
/// stored; setting one to null without this leaks that copy.
fn cacheClear(field: *?[]const u8) void {
    cache_mutex.lock();
    defer cache_mutex.unlock();
    if (field.*) |old| g_allocator.free(old);
    field.* = null;
}

/// Cap on the control-update replay cache. Control updates arrive
/// continuously (progress bars, status text, window titles); each entry is a
/// heap string kept forever, and every web-client reconnect replays the whole
/// list, so without a cap both memory and reconnect cost grow without bound.
pub const MAX_CACHED_CONTROL_UPDATES = 256;

/// Caches a control-update JSON for replay to (re)connecting web clients,
/// dropping the oldest entries once over the cap. Duplicates `json`; takes
/// ownership of nothing.
fn cacheControlUpdate(json: []const u8) void {
    if (!g_allocator_ready) return;
    cache_mutex.lock();
    defer cache_mutex.unlock();
    cacheControlUpdateLocked(json);
}

/// Caches the state a record sets, in place of the entry it supersedes: the one
/// that also starts with `key`. Guests set menu states on every idle pass and a
/// progress bar at every step, which would otherwise push the controls out of
/// the list.
fn cacheControlState(key: []const u8, json: []const u8) void {
    if (!g_allocator_ready) return;
    cache_mutex.lock();
    defer cache_mutex.unlock();
    dropControlStateLocked(key);
    cacheControlUpdateLocked(json);
}

fn dropControlStateLocked(key: []const u8) void {
    for (cached_control_text_updates.items, 0..) |old, i| {
        if (std.mem.startsWith(u8, old, key)) return g_allocator.free(cached_control_text_updates.orderedRemove(i));
    }
}

/// Forgets what the controls called `id` show, not that they are there. A dialog
/// and the window under it may both have the id.
pub fn forgetControlState(id: i32) void {
    if (!g_allocator_ready) return;
    cache_mutex.lock();
    defer cache_mutex.unlock();
    inline for (.{ "update_control_text", "update_control_value", "update_control_range", "set_control_checked", "set_control_color", "set_control_limit", "set_listbox_items", "set_control_selection" }) |kind| {
        var buf: [64]u8 = undefined;
        dropControlStateLocked(std.mem.print(&buf, "{{\"type\":\"" ++ kind ++ "\",\"id\":{d},", .{id}) catch unreachable);
    }
}

fn cacheControlUpdateLocked(json: []const u8) void {
    // Check consecutive duplicate before allocating so repeated identical
    // control updates do zero heap work.
    if (cached_control_text_updates.items.len > 0) {
        if (std.mem.eql(u8, cached_control_text_updates.items[cached_control_text_updates.items.len - 1], json)) {
            return;
        }
    }
    const owned = g_allocator.dupe(u8, json) catch |err| {
        // The update still reached live clients; only the reconnect-replay
        // copy is lost. Log it, or a reconnect desync looks like a UI bug with
        // no host-side trace.
        log.err("renderer: cacheControlUpdate copy failed ({d} bytes will not replay to reconnecting clients): {t}", .{ json.len, err });
        return;
    };
    // Drop a quarter of the list at a time, so an append is O(1) amortized:
    // orderedRemove(0) per insert would memmove 255 pointers on every update
    // once the cap is reached (progress bars update continuously). At the cap
    // the cache holds 192..256 entries.
    if (cached_control_text_updates.items.len >= MAX_CACHED_CONTROL_UPDATES) {
        const drop = MAX_CACHED_CONTROL_UPDATES / 4;
        for (cached_control_text_updates.items[0..drop]) |old| g_allocator.free(old);
        const rest = cached_control_text_updates.items.len - drop;
        std.mem.copyForwards([]const u8, cached_control_text_updates.items[0..rest], cached_control_text_updates.items[drop..]);
        cached_control_text_updates.shrinkRetainingCapacity(rest);
    }
    cached_control_text_updates.append(g_allocator, owned) catch |err| {
        log.err("renderer: cacheControlUpdate append failed ({d} bytes will not replay to reconnecting clients): {t}", .{ json.len, err });
        g_allocator.free(owned);
    };
}

// --- Lifecycle ---

/// One opaque BGRA pixel of COLOR_BTNFACE, #D4D0C8.
const btnface_pixel = [4]u8{ 0xC8, 0xD0, 0xD4, 0xFF };

/// Fills the first `len` bytes of the framebuffer with `pixel`,
/// rounding down to whole pixels so a partial trailing pixel is left alone.
///
/// The framebuffer is 4 MiB and `setResolution` refills the visible area every
/// time the guest picks new dimensions, so a pixel-at-a-time loop is a million
/// iterations per fill. Seeding one pixel and doubling the written prefix with
/// `memcpy` takes log2 steps, each one a vectorized block copy.
pub fn fillPixels(len: usize, pixel: [4]u8) void {
    const whole = len - len % pixel.len;
    if (whole < pixel.len) return;
    @memcpy(global_framebuf[0..pixel.len], &pixel);
    var filled: usize = pixel.len;
    while (filled < whole) {
        const n = @min(filled, whole - filled);
        @memcpy(global_framebuf[filled..][0..n], global_framebuf[0..n]);
        filled += n;
    }
}

/// Initializes the renderer and the active backend.
pub fn init(allocator: std.mem.Allocator) !void {
    g_allocator = allocator;
    g_allocator_ready = true;
    global_framebuf = try allocator.alloc(u8, framebuf_bytes);
    // Unpainted areas default to the Win32 button face instead of black.
    fillPixels(global_framebuf.len, btnface_pixel);
    switch (active_backend) {
        .web_ui => try web_ui.init(),
        .fltk => try fltk_ui.init(allocator),
        .browser_wasm, .none => {},
    }
    // Send desktop icons to the web UI
    sendDesktopIcons();
}

// --- Output: Framebuffer ---

/// Pushes the current framebuffer to the active backend for display.
pub fn pushFrame() void {
    // Don't push frames before the app has set real window dimensions
    if (!resolutionIsSet()) return;

    // Frame pacing measures a duration: use the monotonic clock so a
    // wall-clock step cannot produce a negative or huge frame delta.
    const current_time = runtime.monoMilliTimestamp();
    if (last_frame_time) |last_time| {
        const diff = current_time - last_time;
        if (diff < frame_interval_ms) {
            // Under a virtual clock the remainder is simulated time, so a
            // replay paces its frames on the same timeline the guest sees.
            runtime.pauseOrAdvance(@as(u64, @intCast(frame_interval_ms - diff)) * std.time.ns_per_ms);
        }
    }
    last_frame_time = runtime.monoMilliTimestamp();
    sendFrame();
}

/// Brings the framebuffer up to date before it is shown.
pub var before_frame: ?*const fn () void = null;

fn sendFrame() void {
    if (!resolutionIsSet()) return;
    if (before_frame) |update| update();
    switch (active_backend) {
        .web_ui => web_ui.pushFrame(),
        .fltk => fltk_ui.send(.{ .set_framebuf = .{ .w = frameWidth(), .h = frameHeight() } }),
        .browser_wasm => browser_ui.pushFrame(),
        .none => {},
    }
}

/// Largest framebuffer dimension the shared surface can hold, in pixels.
const MAX_DIMENSION: u32 = 4096;

/// Clamp a guest-supplied resolution to what the framebuffer can hold.
///
/// The guest picks these dimensions (window size, D3D back buffer). Every
/// consumer multiplies them by 4 to index `global_framebuf`, so an oversized
/// request would read and write far past the buffer and abort the process.
/// Dimensions are scaled down proportionally, keeping the aspect ratio.
fn clampResolution(w_in: u32, h_in: u32) struct { w: u32, h: u32 } {
    const w0 = @min(@max(w_in, 1), MAX_DIMENSION);
    const h0 = @min(@max(h_in, 1), MAX_DIMENSION);
    if (global_framebuf.len == 0) return .{ .w = w0, .h = h0 };
    const max_pixels: u64 = @max(global_framebuf.len / 4, 1);
    const total: u64 = @as(u64, w0) * h0;
    if (total <= max_pixels) return .{ .w = w0, .h = h0 };

    const scale = @sqrt(@as(f64, @floatFromInt(max_pixels)) / @as(f64, @floatFromInt(total)));
    var w: u32 = @intFromFloat(@as(f64, @floatFromInt(w0)) * scale);
    var h: u32 = @intFromFloat(@as(f64, @floatFromInt(h0)) * scale);
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    // Rounding up can overshoot the budget; trim the longer axis until it fits.
    while (@as(u64, w) * h > max_pixels) {
        if (w >= h) w -= 1 else h -= 1;
    }
    return .{ .w = w, .h = h };
}

/// Sets the window resolution and re-initializes the framebuffer.
///
/// The guest picks these dimensions (window size, D3D back buffer), so they
/// are clamped to what the framebuffer can hold. Without the clamp a guest
/// asking for 65535x65535 makes every consumer of `global_width * height * 4`
/// index far past `global_framebuf` and abort the process.
pub fn setResolution(w_in: u32, h_in: u32) void {
    const clamped = clampResolution(w_in, h_in);
    const w = clamped.w;
    const h = clamped.h;
    setFrameWidth(w);
    setFrameHeight(h);
    setResolutionIsSet(true);

    // Re-initialize visible framebuffer area to gray (BGRA) when resolution
    // changes to prevent stale pixels from a previous stride causing stagger artifacts.
    const area = @as(usize, w) * @as(usize, h) * 4;
    if (area <= global_framebuf.len) {
        fillPixels(area, btnface_pixel);
    }

    switch (active_backend) {
        .web_ui => {
            pushRecord(.{ .field = &last_resolution_json }, "{{\"type\":\"set_resolution\",\"width\":{d},\"height\":{d}}}", .{ w, h });
            web_ui.forgetSentFrame();
        },
        .fltk => fltk_ui.send(.{ .resize_window = .{ .w = @intCast(w), .h = @intCast(h) } }),
        .browser_wasm => browser_ui.setResolution(w, h),
        .none => {},
    }
}

// --- Records ---

/// Where a record stays for web clients that connect later.
const Replay = union(enum) {
    never,
    field: *?[]const u8,
    /// In `cached_control_text_updates`, after the earlier ones.
    update,
    /// In that list, in place of the last record whose first `n` fields are the same.
    state: usize,
    /// `state` that is not sent: it came from the page, which would undo a later
    /// choice or keystroke with it.
    kept: usize,
};

/// Keeps `json` for replay and sends it to the web clients. Only the web backend
/// has clients that connect later, so the native ones keep nothing.
fn pushJson(replay: Replay, json: []const u8) void {
    switch (active_backend) {
        .web_ui, .none => {},
        .fltk, .browser_wasm => return,
    }
    switch (replay) {
        .never => {},
        .field => |field| cacheReplace(field, json),
        .update => cacheControlUpdate(json),
        .state, .kept => |fields| {
            var key_len: usize = 0;
            for (0..fields) |_| key_len = std.mem.findScalarPos(u8, json, key_len, ',').? + 1;
            cacheControlState(json[0..key_len], json);
        },
    }
    if (active_backend == .web_ui and replay != .kept) web_ui.pushMessage(json);
}

/// `pushJson` of a formatted record. Guest text goes in as `escaped(text)`.
fn pushRecord(replay: Replay, comptime fmt: []const u8, args: anytype) void {
    if (!g_allocator_ready or active_backend == .fltk or active_backend == .browser_wasm) return;
    var stack: [1024]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&stack, g_allocator);
    var record: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(buffer_first.allocator(), stack.len) catch unreachable;
    defer record.deinit();
    record.writer.print(fmt, args) catch |err| {
        log.err("renderer: record dropped, it could not be built ({t}): {s}", .{ err, fmt });
        return;
    };
    pushJson(replay, record.written());
}

fn toFltk(command: fltk_ui.Command) void {
    if (active_backend == .fltk) fltk_ui.send(command);
}

// --- Output: Window Chrome ---

/// Sets the title of the application window.
pub fn setTitle(title: []const u8) void {
    pushRecord(.{ .field = &last_title_json }, "{{\"type\":\"set_title\",\"title\":\"{f}\"}}", .{escaped(title)});
    toFltk(.{ .set_title = title });
    if (active_backend == .browser_wasm) browser_ui.setTitle(title);
}

/// Sets the window position and size. The native window stays where the user put it.
pub fn setWindowPos(cx: i32, cy: i32, clientW: i32, clientH: i32) void {
    pushRecord(.{ .field = &last_window_pos_json }, "{{\"type\":\"set_window_pos\",\"cx\":{d},\"cy\":{d},\"clientW\":{d},\"clientH\":{d}}}", .{ cx, cy, clientW, clientH });
    toFltk(.{ .resize_window = .{ .w = clientW, .h = clientH } });
}

/// Shows or hides the program's window. Only in the FLTK UI: the page is there
/// from the start.
pub fn showWindow(visible: bool) void {
    toFltk(.{ .show_window = visible });
}

/// Shows the native edit control (textbox). `style` is its window style, which
/// says in the FLTK UI whether it wraps and which scroll bars it has.
pub fn showEditControl(style: u32, rich: bool) void {
    const multiline = style & 4 != 0; // ES_MULTILINE
    pushRecord(.{ .field = &last_edit_control_json }, "{{\"type\":\"show_edit_control\",\"multiline\":{}}}", .{multiline});
    toFltk(.{ .edit_show = .{ .style = style, .rich = rich } });
}

/// Resizes the native edit control.
pub fn resizeEditControl(x: i32, y: i32, width: i32, height: i32) void {
    pushRecord(.{ .state = 1 }, "{{\"type\":\"resize_edit_control\",\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}}}", .{ x, y, width, height });
    toFltk(.{ .edit_resize = .{ .x = x, .y = y, .w = width, .h = height } });
}

/// Gives the native edit control the keyboard. Only in the FLTK UI.
pub fn focusEditControl() void {
    toFltk(.edit_focus);
}

/// The font of the native edit control. Only in the FLTK UI.
pub fn setEditFont(font: font_sheet.Key) void {
    toFltk(.{ .edit_font = font });
}

pub const CursorPicture = struct { width: i32 = 0, height: i32 = 0, hot: [2]u16 = .{ 0, 0 }, rgba: []const u8 = "" };

/// The cursor over what the program draws: one of Windows by its IDC_* number, 0 for none
/// and -1 for `picture`. Only in the FLTK UI.
pub fn setCursor(id: i32, picture: CursorPicture) void {
    toFltk(.{ .set_cursor = .{ .id = id, .rgba = picture.rgba, .w = picture.width, .h = picture.height, .hot_x = picture.hot[0], .hot_y = picture.hot[1] } });
}

/// The font of a control. Only in the FLTK UI.
pub fn setControlFont(id: i32, font: font_sheet.Key, underline: bool, strike_out: bool) void {
    toFltk(.{ .set_control_font = .{ .id = id, .font = font, .underline = underline, .strike_out = strike_out } });
}

/// Sets the application icon from a JSON description.
pub fn setIcon(json: []const u8) void {
    pushJson(.{ .field = &icon_json }, json);
    toFltk(.{ .set_icon = json });
}

/// Shows what the program drew over the menu bar, BGRA with 0 as the alpha of what it did
/// not. Only in the FLTK UI.
pub fn setMenuPicture(w: i32, h: i32, pixels: []const u8) void {
    toFltk(.{ .set_menu_picture = .{ .w = w, .h = h, .pixels = pixels } });
}

/// Shows the buttons of a maximized MDI window at the ends of the menu bar, with its icon of
/// 16 by 16 RGBA pixels; null takes them away. Only in the FLTK UI.
pub fn setMenuButtons(icon: ?[]const u8, can_close: bool, can_minimize: bool) void {
    toFltk(.{ .set_menu_buttons = .{ .icon = icon orelse "", .shown = icon != null, .can_close = can_close, .can_minimize = can_minimize } });
}

/// The MDI windows with the controls in each, from the back to the front. Each has its
/// place, that of its inside, how many controls it has, and their ids. Only in the FLTK UI.
pub fn setLayers(layers: []const i32) void {
    toFltk(.{ .set_layers = std.mem.sliceAsBytes(layers) });
}

/// Sets the application menu from a JSON description.
pub fn setMenu(json: []const u8) void {
    {
        // The states so far belong to the menu before this one.
        cache_mutex.lock();
        defer cache_mutex.unlock();
        var i: usize = 0;
        while (i < cached_control_text_updates.items.len) {
            const old = cached_control_text_updates.items[i];
            const is_state = std.mem.startsWith(u8, old, "{\"type\":\"enable_menu_item\"") or std.mem.startsWith(u8, old, "{\"type\":\"check_menu_item\"");
            if (is_state) g_allocator.free(cached_control_text_updates.orderedRemove(i)) else i += 1;
        }
    }
    pushJson(.{ .field = &dynamic_menu_json }, json);
    toFltk(.{ .set_menu = .{ .in_dialog = false, .json = json } });
}

/// Gives the dialog in front a menu bar, where `placesControls`.
pub fn setDialogMenu(json: []const u8) void {
    toFltk(.{ .set_menu = .{ .in_dialog = true, .json = json } });
}

/// Resizes the client area of the dialog in front, where `placesControls`.
pub fn sizeDialog(w: i32, h: i32) void {
    toFltk(.{ .size_dialog = .{ .w = w, .h = h } });
}

// --- Edit Control Operations (EM_* message support) ---

/// Selects the code points [start_cp, end_cp) of `text`, the current edit text;
/// a negative position is its end.
pub fn setEditSelectionUtf16(start_cp: i32, end_cp: i32, text: []const u8) void {
    const start, const end = .{ uiOffset(text, start_cp), uiOffset(text, end_cp) };
    pushRecord(.never, "{{\"type\":\"edit_setsel\",\"start\":{d},\"end\":{d}}}", .{ start, end });
    toFltk(.{ .edit_set_sel = .{ .start = start, .end = end } });
}

/// Where the UI has the code point `cp` of `text`: UTF-16 units in the browser,
/// bytes in FLTK, and no CR in either.
fn uiOffset(text: []const u8, cp: i32) i32 {
    const before = if (cp < 0) text else text[0..text_utils.byteOffsetOfCodepoint(text, @intCast(cp))];
    const units = if (active_backend == .fltk) before.len else text_utils.utf16Len(before);
    return @intCast(units - std.mem.countScalar(u8, before, '\r'));
}

/// Takes the user's selection in the FLTK text editor, byte offsets in its text.
pub fn setEditSelectionFromUi(start: usize, end: usize) void {
    const report = on_edit_selection orelse return;
    edit_text_mutex.lock();
    const first, const last = .{ guestOffset(edit_text_data, start), guestOffset(edit_text_data, end) };
    edit_text_mutex.unlock();
    report(first, last);
}

/// The code point of `text` that FLTK, which has no CR, has at byte `offset`.
fn guestOffset(text: []const u8, offset: usize) i32 {
    var left = offset;
    var at: usize = 0;
    while (at < text.len and left > 0) : (at += 1) left -= @intFromBool(text[at] != '\r');
    return @intCast(text_utils.codepointIndexOfByte(text, at));
}

/// Replaces the current selection in the native edit control with new text.
pub fn replaceEditSelection(text: []const u8) void {
    pushRecord(.never, "{{\"type\":\"edit_replacesel\",\"text\":\"{f}\"}}", .{escaped(text)});
    toFltk(.{ .edit_replace_sel = text });
}

/// Enables or disables a menu item by ID.
pub fn enableMenuItem(id: u32, enabled: bool) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"enable_menu_item\",\"id\":{d},\"enabled\":{}}}", .{ id, enabled });
    toFltk(.{ .enable_menu_item = .{ .id = id, .enabled = enabled } });
}

/// Sets the check state of a menu item by ID. FLTK marks a `radio` item with a bullet.
pub fn checkMenuItem(id: u32, checked: bool, radio: bool) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"check_menu_item\",\"id\":{d},\"checked\":{}}}", .{ id, checked });
    toFltk(.{ .check_menu_item = .{ .id = id, .checked = checked, .radio = radio } });
}

// --- Status Bar ---

/// Sets the number of parts in the status bar, all empty.
pub fn setStatusBarParts(count: usize) void {
    pushRecord(.{ .state = 1 }, "{{\"type\":\"set_statusbar_parts\",\"count\":{d}}}", .{count});
    toFltk(.{ .statusbar_set_parts = count });
}

/// Sets the right edges of the parts of the status bar, -1 for the bar's own. The
/// page has parts of equal width.
pub fn setStatusBarEdges(edges: []const i32) void {
    toFltk(.{ .statusbar_set_edges = std.mem.sliceAsBytes(edges) });
}

/// Sets the text for a specific part of the status bar.
pub fn setStatusBarText(part: usize, text: []const u8) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"set_statusbar_text\",\"part\":{d},\"text\":\"{f}\"}}", .{ part, escaped(text) });
    toFltk(.{ .statusbar_set_text = .{ .part = part, .text = text } });
}

// --- Clipboard ---

/// Sets the system clipboard text.
pub fn setClipboard(text: []const u8) void {
    pushRecord(.never, "{{\"type\":\"set_clipboard\",\"text\":\"{f}\"}}", .{escaped(text)});
    toFltk(.{ .set_clipboard = text });
}

/// Whether the clipboard of the host has text, in the FLTK UI.
pub var clipboard_has_text: std.atomic.Value(bool) = .init(false);
/// When the user last pressed a key or a button, in ms of a clock that wraps.
var last_input: std.atomic.Value(u32) = .init(0);
var clipboard_mutex: runtime.Mutex = .{};
var clipboard_answered: runtime.Condition = .{};
/// The answer to `readClipboard`, until it takes it.
var clipboard_text: ?[]u8 = null;

fn inputClock() u32 {
    return @truncate(@as(u128, @bitCast(@divTrunc(runtime.hostMonoNanoTimestamp(), std.time.ns_per_ms))));
}

pub fn noteInput() void {
    last_input.store(@max(1, inputClock()), .release);
}

/// Whether the user did something in the last 5 seconds. As in a browser, only then may a
/// guest see what other programs copied.
pub fn userActed() bool {
    const last = last_input.load(.acquire);
    return last != 0 and inputClock() -% last < 5000;
}

/// The text on the clipboard of the host, owned by the caller; null for none, for a host
/// that does not answer in half a second, and without `userActed`.
pub fn readClipboard(allocator: std.mem.Allocator) ?[]u8 {
    if (!clipboard_has_text.load(.acquire) or !userActed()) return null;
    clipboard_mutex.lock();
    defer clipboard_mutex.unlock();
    if (clipboard_text) |late| g_allocator.free(late);
    clipboard_text = null;
    toFltk(.read_clipboard);
    for (0..50) |_| {
        if (clipboard_text != null) break;
        clipboard_answered.wait(&clipboard_mutex, 10 * std.time.ns_per_ms);
    }
    const text = clipboard_text orelse return null;
    defer g_allocator.free(text);
    clipboard_text = null;
    return allocator.dupe(u8, text) catch null;
}

/// The UI's answer to `readClipboard`.
pub fn clipboardRead(text: []const u8) void {
    if (text.len > 4 << 20) return;
    const copy = g_allocator.dupe(u8, text) catch return;
    clipboard_mutex.lock();
    defer clipboard_mutex.unlock();
    if (clipboard_text) |old| g_allocator.free(old);
    clipboard_text = copy;
    clipboard_answered.broadcast();
}

/// Whether the user changed the text editor since the program gave it a text.
pub var edit_undoable: std.atomic.Value(bool) = .init(false);

/// What the menu of a field does. The numbers are those of the bridge.
pub const EditCommand = enum(c_int) { undo = 1, cut, copy, paste, delete };

/// Runs a command in the field `id`, 0 for the text editor of the window, in the FLTK UI.
/// Pasting takes `userActed`.
pub fn editCommand(id: u32, command: EditCommand) void {
    if (command == .paste and !userActed()) return;
    toFltk(.{ .edit_command = .{ .id = id, .command = command } });
}

// --- Edit Text Push ---

/// Sets the full text content of the native edit control.
pub fn setEditText(text: []const u8) void {
    edit_undoable.store(false, .release);
    pushRecord(.never, "{{\"type\":\"set_edit_text\",\"len\":{d},\"text\":\"{f}\"}}", .{ text.len, escaped(text) });
    toFltk(.{ .edit_set_text = text });
}

// --- Caret ---

/// Shows the caret of the guest at a place of the main window's client area, in the FLTK
/// UI only; null hides it.
pub fn showCaret(at: ?[4]i32) void {
    toFltk(.{ .set_caret = at orelse @splat(0) });
}

// --- Context Menu ---

/// Displays a context menu at a point of the screen, which is `client` in the client area
/// of the front window. `alignment` has the TPM_* bits of how the menu lies to it.
pub fn showContextMenu(screen: [2]i32, client: [2]i32, alignment: u32, items_json: []const u8) void {
    pushRecord(.never, "{{\"type\":\"show_context_menu\",\"x\":{d},\"y\":{d},\"items\":{s}}}", .{ screen[0], screen[1], items_json });
    toFltk(.{ .show_context_menu = .{ .x = client[0], .y = client[1], .alignment = alignment, .json = items_json } });
}

// --- Output: Dialogs ---

/// Win32 MessageBox button layouts (low nibble of uType): (id, label) pairs
/// in display order. Unknown types fall back to OK so the user always has a
/// way out. Ids are the Win32 constants (IDOK=1, IDCANCEL=2, IDTRYAGAIN=10,
/// IDCONTINUE=11). Layout 6 is MB_CANCELTRYCONTINUE; layouts 7+ are not
/// defined by Win32 and take the OK fallback.
pub const MessageBoxButton = struct { id: i32, label: [:0]const u8 };
pub fn messageBoxButtons(u_type: u32) []const MessageBoxButton {
    return switch (u_type & 0xF) {
        1 => &.{ .{ .id = 1, .label = "OK" }, .{ .id = 2, .label = "Cancel" } },
        2 => &.{ .{ .id = 3, .label = "Abort" }, .{ .id = 4, .label = "Retry" }, .{ .id = 5, .label = "Ignore" } },
        3 => &.{ .{ .id = 6, .label = "Yes" }, .{ .id = 7, .label = "No" }, .{ .id = 2, .label = "Cancel" } },
        4 => &.{ .{ .id = 6, .label = "Yes" }, .{ .id = 7, .label = "No" } },
        5 => &.{ .{ .id = 4, .label = "Retry" }, .{ .id = 2, .label = "Cancel" } },
        6 => &.{ .{ .id = 2, .label = "Cancel" }, .{ .id = 10, .label = "Try Again" }, .{ .id = 11, .label = "Continue" } },
        else => &.{.{ .id = 1, .label = "OK" }},
    };
}

/// Default button: first by default, second with MB_DEFBUTTON2 (0x100),
/// third with MB_DEFBUTTON3 (0x200) in `u_type`. A layout with fewer
/// buttons than the selector names falls back to the first.
pub fn messageBoxDefault(u_type: u32) i32 {
    const buttons = messageBoxButtons(u_type);
    const idx: usize = switch (u_type & 0xF00) {
        0x100 => 1,
        0x200 => 2,
        else => 0,
    };
    return buttons[if (idx < buttons.len) idx else 0].id;
}

/// Escape / titlebar-X answer: Cancel when offered, else the default.
pub fn messageBoxCancelId(u_type: u32) i32 {
    for (messageBoxButtons(u_type)) |b| {
        if (b.id == 2) return b.id;
    }
    return messageBoxDefault(u_type);
}

/// Displays a message box with an OK button and does not wait for it.
/// `icon` is one of the MB_ICON* values; the web page shows none.
pub fn showMessageBox(title: []const u8, text: []const u8, icon: u32) void {
    pushRecord(.never, "{{\"type\":\"message_box\",\"title\":\"{f}\",\"text\":\"{f}\"}}", .{ escaped(title), escaped(text) });
    toFltk(.{ .show_message_box = .{ .title = title, .text = text, .u_type = null, .icon = icon } });
}

/// Displays a dialog from a JSON description. The page shows no other with it;
/// FLTK leaves the `behind` dialogs under it on the screen.
pub fn showDialog(json: []const u8, behind: usize) void {
    pushJson(.{ .field = &active_dialog }, json);
    toFltk(.{ .show_dialog = .{ .json = json, .behind = @intCast(behind) } });
}

/// Displays a message box with the buttons `u_type` asks for and blocks the
/// calling (guest) thread until the user answers one, returning that
/// button's Win32 id.
/// Headless (`.none`) has nobody to answer, so it returns the default.
/// Fully implemented for the web and FLTK backends.
pub fn showMessageBoxTyped(title: []const u8, text: []const u8, u_type: u32) i32 {
    if (active_backend == .none or active_backend == .browser_wasm) return messageBoxDefault(u_type);
    // Reset BEFORE publishing, as TrackPopupMenu does: a result stored
    // by a backend thread is only valid after this point.
    message_box_chosen.store(false, .release);
    pushRecord(
        .{ .field = &active_message_box },
        "{{\"type\":\"message_box\",\"title\":\"{f}\",\"text\":\"{f}\",\"buttons\":{f},\"default\":{d},\"cancel\":{d}}}",
        .{ escaped(title), escaped(text), std.json.fmt(messageBoxButtons(u_type), .{}), messageBoxDefault(u_type), messageBoxCancelId(u_type) },
    );
    // Out of memory: no client will ever answer.
    if (active_backend == .web_ui and active_message_box == null) return messageBoxDefault(u_type);
    toFltk(.{ .show_message_box = .{ .title = title, .text = text, .u_type = u_type } });
    while (true) {
        const seen = message_box_answered.current();
        if (message_box_chosen.load(.acquire)) break;
        // The virtual clock advances with each idle pass, not with the host's.
        if (runtime.useVirtualClock()) {
            runtime.pauseOrAdvance(10 * std.time.ns_per_ms);
        } else message_box_answered.park(seen, null);
    }
    cacheClear(&active_message_box);
    return message_box_result.load(.acquire);
}

/// Send dialog controls to be rendered in-place in the game container (not as a modal popup).
/// The JSON is a custom_dialog-format object but sent with type "show_controls".
pub fn showControls(json: []const u8) void {
    if (!g_allocator_ready) return;
    // Rewrite the type field from "custom_dialog" to "show_controls"
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(g_allocator);
    buf.appendSlice(g_allocator, "{\"type\":\"show_controls\",") catch return;
    // Skip past the original type field: {"type": "custom_dialog",
    if (std.mem.find(u8, json, ",")) |comma_pos| {
        buf.appendSlice(g_allocator, json[comma_pos + 1 ..]) catch return;
    } else {
        buf.appendSlice(g_allocator, json) catch return;
    }

    pushJson(.{ .field = &last_controls_json }, buf.items);
    toFltk(.{ .show_controls = buf.items });
}

/// The spellings both UIs dispatch on.
const control_classes = [_][]const u8{
    "Button",          "Static",             "Edit",              "ListBox",
    "ComboBox",        "ScrollBar",          "SysTabControl32",   "SysListView32",
    "SysTreeView32",   "SysHeader32",        "SysDateTimePick32", "SysMonthCal32",
    "SysAnimate32",    "msctls_statusbar32", "msctls_progress32", "msctls_trackbar32",
    "msctls_updown32", "ToolbarWindow32",    "ReBarWindow32",     "ComboBoxEx32",
    "SysLink",
};

/// The UIs' spelling of a window class: Win32 class names ignore case, and
/// guests write "BUTTON" as often as "Button".
pub fn controlClass(class: []const u8) []const u8 {
    for (control_classes) |known| if (std.ascii.eqlIgnoreCase(class, known)) return known;
    // The class SHELL32 had before COMCTL32 took it over.
    return if (std.ascii.eqlIgnoreCase(class, "Link Window")) "SysLink" else class;
}

/// Adds a control to the window or, with `in_dialog`, to the dialog in front. The
/// page knows only the window, and no extended styles.
pub fn addControl(in_dialog: bool, class: []const u8, hwnd_id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, exstyle: u32, text: []const u8) void {
    const kind = controlClass(class);
    pushRecord(
        .update,
        "{{\"type\":\"add_control\",\"class\":\"{f}\",\"id\":{d},\"x\":{d},\"y\":{d},\"cx\":{d},\"cy\":{d},\"style\":{d},\"text\":\"{f}\"}}",
        .{ escaped(if (std.mem.eql(u8, kind, "ComboBoxEx32")) "ComboBox" else kind), hwnd_id, x, y, w, h, style, escaped(text) },
    );
    toFltk(.{ .add_control = .{ .in_dialog = in_dialog, .class = kind, .id = hwnd_id, .x = x, .y = y, .w = w, .h = h, .style = style, .exstyle = exstyle, .text = text } });
}

/// Whether the UI follows a control the guest moves, hides or destroys.
pub fn placesControls() bool {
    return active_backend == .fltk;
}

/// Moves a control and shows or hides it, where `placesControls`.
pub fn placeControl(id: i32, x: i32, y: i32, w: i32, h: i32, visible: bool) void {
    toFltk(.{ .place_control = .{ .id = id, .x = x, .y = y, .w = w, .h = h, .visible = visible } });
}

/// A control's new window style, where `placesControls`.
pub fn setControlStyle(id: i32, style: u32) void {
    toFltk(.{ .set_control_style = .{ .id = id, .style = style } });
}

/// The range, page and position of a scroll bar, where `placesControls`. The user moves
/// it only through `on_scroll`.
pub fn setScroll(id: i32, min: i32, max: i32, page: i32, pos: i32, disabled: bool) void {
    toFltk(.{ .set_scroll = .{ .id = id, .min = min, .max = max, .page = page, .pos = pos, .disabled = disabled } });
}

/// How far the arrow keys and a click beside the thumb move a trackbar, and every how
/// many positions it has a tick, where `placesControls`.
pub fn setTrackSteps(id: i32, line: i32, page: i32, ticks: i32) void {
    toFltk(.{ .set_track_steps = .{ .id = id, .line = line, .page = page, .ticks = ticks } });
}

/// The control an up-down control counts in: its arrows stand inside the edge of that,
/// where `placesControls`.
pub fn setSpinBuddy(id: i32, buddy: i32) void {
    toFltk(.{ .set_spin_buddy = .{ .id = id, .buddy = buddy } });
}

/// Room for scroll bars beside and below the client area of the main window, where
/// `placesControls`.
pub fn setWindowMargins(beside: i32, below: i32) void {
    toFltk(.{ .set_window_margins = .{ .beside = beside, .below = below } });
}

/// Takes a destroyed control away, where `placesControls`.
pub fn removeControl(id: i32) void {
    toFltk(.{ .remove_control = id });
}

/// Shows what the program drew for an owner-drawn control, where `placesControls`.
/// `rgb` has the pixels of each look one after another, `text` is a
/// `gdi32/state.zig` TextLog.
pub fn setControlPictures(id: i32, w: i32, h: i32, rgb: []const u8, text: []const u8) void {
    toFltk(.{ .set_control_pictures = .{ .id = id, .w = w, .h = h, .rgb = rgb, .text = text } });
}

/// The buttons of a toolbar, `height` high and centered in it.
pub const Toolbar = struct {
    height: i32,
    /// Of a picture.
    w: u32,
    h: u32,
    /// The pixels of every button's as RGBA.
    pictures: []const u8,
    /// Four i32 for each: its left edge, its width, its command and the flags of
    /// `fltk_set_toolbar`.
    buttons: []const u8,
    /// One for each, with a newline.
    texts: []const u8,
    /// The buttons have no edge until the pointer is over them.
    flat: bool,
    /// The texts are at the right of the pictures.
    beside: bool,
};

/// Shows the buttons of a toolbar, where `placesControls`.
pub fn setToolbar(id: i32, toolbar: Toolbar) void {
    toFltk(.{ .set_toolbar = .{ .id = id, .height = toolbar.height, .w = toolbar.w, .h = toolbar.h, .pictures = toolbar.pictures, .buttons = toolbar.buttons, .texts = toolbar.texts, .flat = toolbar.flat, .beside = toolbar.beside } });
}

/// Shows a tip at the pointer while that is in `area` (left, top, width and height) of the
/// front window's client area. Only in the FLTK UI.
pub fn showTip(area: [4]i32, text: []const u8) void {
    toFltk(.{ .show_tip = .{ .x = area[0], .y = area[1], .w = area[2], .h = area[3], .text = text } });
}

/// Keeps text that the page already shows, for a client that connects later.
pub fn rememberControlText(id: i32, text: []const u8) void {
    pushRecord(.{ .kept = 2 }, "{{\"type\":\"update_control_text\",\"id\":{d},\"text\":\"{f}\"}}", .{ id, escaped(text) });
}

/// Selects the row, tab or entry at `index` of a control, -1 for none. With
/// `push` off the user made the choice, and the UI shows it already.
pub fn setControlSelection(push: bool, id: i32, index: i32) void {
    pushRecord(if (push) .{ .state = 2 } else .{ .kept = 2 }, "{{\"type\":\"set_control_selection\",\"id\":{d},\"index\":{d}}}", .{ id, index });
    if (push) toFltk(.{ .set_control_selection = .{ .id = id, .index = index } });
}

/// Selects the characters [start, end) of `text`, that of a field. Only in the FLTK UI.
pub fn selectControlText(id: i32, text: []const u8, start: u32, end: u32) void {
    if (active_backend != .fltk) return;
    toFltk(.{ .select_control_text = .{ .id = id, .start = uiOffset(text, @intCast(start)), .end = uiOffset(text, @intCast(end)) } });
}

/// EM_LIMITTEXT: the most characters the user can type.
pub fn setControlLimit(id: i32, limit: u32) void {
    toFltk(.{ .set_control_limit = .{ .id = id, .limit = limit } });
    pushRecord(.{ .state = 2 }, "{{\"type\":\"set_control_limit\",\"id\":{d},\"limit\":{d}}}", .{ id, limit });
}

/// Update the text of an existing control by its dialog item ID.
pub fn updateControlText(id: i32, text: []const u8) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"update_control_text\",\"id\":{d},\"text\":\"{f}\"}}", .{ id, escaped(text) });
    toFltk(.{ .update_control_text = .{ .id = id, .text = text } });
}

/// Shows a day, "2000-12-31", in a date picker or a calendar. The FLTK UI shows the
/// `clock`, "23:59:59", too when the `format` of DTM_SETFORMAT or the style has fields for
/// it, and no date for `none`. It gives back day and clock with a space between them, or
/// "" for none, through `on_control_text`.
pub fn showDate(id: i32, day: []const u8, clock: []const u8, none: bool, format: []const u8) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"update_control_text\",\"id\":{d},\"text\":\"{f}\"}}", .{ id, escaped(day) });
    toFltk(.{ .set_date = .{ .id = id, .day = day, .clock = clock, .none = none, .format = format } });
}

/// What WM_CTLCOLOR* gives a control, as 0x00RRGGBB.
pub const ControlColors = struct {
    pub const Ground = union(enum) { usual, none, color: u32 };

    ground: Ground = .usual,
    /// 0 for the usual color.
    text: u32 = 0,
};

/// Sets the colors of a control. The page follows only the color of the ground.
pub fn setControlColors(id: i32, colors: ControlColors) void {
    if (colors.ground == .color) pushRecord(.{ .state = 2 }, "{{\"type\":\"set_control_color\",\"id\":{d},\"color\":{d}}}", .{ id, colors.ground.color });
    toFltk(.{ .set_control_colors = .{ .id = id, .colors = colors } });
}

/// Opens the host color chooser dialog (ChooseColor). The request is cached
/// for reconnect replay until answered; closeCommonDialog drops that cache.
pub fn openColorDialog(initial: u32) void {
    pushRecord(.{ .field = &active_common_dialog }, "{{\"type\":\"show_color_dialog\",\"initial\":{d}}}", .{initial});
    toFltk(.{ .open_color_dialog = initial });
}

/// What stands beside the text of a row. `parent` is the number of the row above it in
/// a tree, counted from 1, 0 for none; `parental` marks one whose children are not
/// made yet. `open` is a selected row of a list that takes several. `state` is an image of the list of states, from 1 on and 0 for none; without
/// that list 1 is an empty check box and 2 a checked one. For a combo box it is the indent. `images` are in the list of
/// `setListPictures`, -1 for none, the second
/// for a selected row of a tree.
pub const RowShape = extern struct { parent: u16 = 0, open: bool = false, parental: bool = false, images: [2]i16 = .{ -1, -1 }, state: u16 = 0 };

/// The selected row, -1 for none. The list keeps its place with `keep`, else it starts
/// at the top, and then scrolls to the row `reveal`, -1 for none.
pub const RowsView = struct { selected: i32, keep: bool, reveal: i32 };

/// Pushes the item list of a listbox control to the backend. `items` is a
/// newline-joined string (one item per line). `shapes` has one for each item of a
/// tree, of a list or combo box with images and of a list that takes several, and is empty for the others. The page shows a tree
/// as a list, and has no pictures.
pub fn setControlItems(id: i32, items: []const u8, shapes: []const RowShape, view: RowsView) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"set_listbox_items\",\"id\":{d},\"items\":\"{f}\"}}", .{ id, escaped(items) });
    toFltk(.{ .set_listbox_items = .{ .id = id, .items = items, .shapes = std.mem.sliceAsBytes(shapes), .view = view } });
}

/// The images of a tree, a list view or a tab control, or those of the `states` of their
/// rows, as RGBA one after another, where `placesControls`. No size takes them away.
pub fn setListPictures(id: i32, states: bool, size: [2]u32, pictures: []const u8) void {
    toFltk(.{ .set_list_pictures = .{ .id = id, .states = states, .w = size[0], .h = size[1], .pictures = pictures } });
}

/// The place of a tab without the 2 pixels that the selected one grows on every side, and
/// its image in the list of `setListPictures`, -1 for none.
pub const TabShape = extern struct { left: i32, top: i32, width: i32, image: i32 };

/// `shapes` has a `TabShape` for each tab. The page starts at `height`, 0 for tabs that are
/// buttons and have none.
pub const Tabs = struct { shapes: []const u8, selected: i32, tab_height: i32, height: i32 };

/// Gives a tab control its tabs, whose texts have a line each, where `placesControls`.
pub fn setTabs(id: i32, texts: []const u8, tabs: Tabs) void {
    toFltk(.{ .set_tabs = .{ .id = id, .texts = texts, .shapes = tabs.shapes, .selected = tabs.selected, .tab_height = tabs.tab_height, .height = tabs.height } });
}

/// Scrolls a list or tree to a row, where `placesControls`.
pub fn revealRow(id: i32, index: i32) void {
    toFltk(.{ .reveal_row = .{ .id = id, .index = index } });
}

/// LVS_EX_FULLROWSELECT, a row is marked in every column, and LVS_EX_GRIDLINES.
pub const ListLooks = packed struct(u32) { full_row: bool, ruled: bool, _: u30 = 0 };

/// Gives a list view its columns: the names, one per line, and the width and
/// LVCFMT_* alignment of each. Only in
/// the FLTK UI, where the items of `setControlItems` have a tab between columns.
pub fn setListColumns(id: i32, names: []const u8, shape: []const [2]i32, looks: ListLooks) void {
    toFltk(.{ .set_list_columns = .{ .id = id, .names = names, .shape = std.mem.sliceAsBytes(shape), .looks = looks } });
}

/// Updates the checked state of a checkbox/radio button control.
pub fn updateControlChecked(id: i32, checked: bool) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"set_control_checked\",\"id\":{d},\"checked\":{}}}", .{ id, checked });
    toFltk(.{ .update_control_checked = .{ .id = id, .checked = checked } });
}

/// Shows a control as enabled or disabled. Only in the FLTK UI.
pub fn enableControl(id: i32, enabled: bool) void {
    toFltk(.{ .enable_control = .{ .id = id, .enabled = enabled } });
}

/// Gives a control the keyboard, an edit control with its text selected if
/// `select`. Only in the FLTK UI.
pub fn focusControl(id: i32, select: bool) void {
    toFltk(.{ .focus_control = .{ .id = id, .select = select } });
}

/// Update the value (position) of a control, e.g. progress-bar fill.
pub fn updateControlValue(id: i32, value: i32) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"update_control_value\",\"id\":{d},\"value\":{d}}}", .{ id, value });
    toFltk(.{ .update_control_value = .{ .id = id, .value = value } });
}

/// Update the range (min/max) of a control, e.g. progress-bar bounds.
pub fn updateControlRange(id: i32, min: i32, max: i32) void {
    pushRecord(.{ .state = 2 }, "{{\"type\":\"update_control_range\",\"id\":{d},\"min\":{d},\"max\":{d}}}", .{ id, min, max });
    toFltk(.{ .update_control_range = .{ .id = id, .min = min, .max = max } });
}

/// A folder or file in the file dialog of the FLTK UI.
pub const FileEntry = struct {
    name: [:0]const u8,
    /// Of a drive; else it is the folder's with the name.
    path: [:0]const u8,
    type_name: [:0]const u8,
    /// In the system image list.
    icon: u8,
    is_folder: bool,
    size: u64,
    /// In seconds since 1970.
    modified: i96,
};

/// What is at a path: nothing, not even its folder, a file, or a folder.
pub const FoundFile = enum(c_int) { missing, no_folder, file, folder };

/// How that dialog reaches the files. See win32/comdlg32/file_browser.zig.
pub const FileBrowser = struct {
    list: *const fn (folder: []const u8, patterns: []const u8, add: *const fn (*const FileEntry) void) bool,
    find: *const fn (folder: []const u8, typed: []const u8, out: *[1024]u8) FoundFile,
    put: *const fn (folder: []const u8, from: []const u8, to: []const u8) bool,
    icons: *const fn (small: bool) ?[]const u8,
};

/// An OPENFILENAME in UTF-8, with Win32 paths.
pub const FileDialog = struct {
    /// Four strings, each with a NUL: the title or nothing for the usual one, the open
    /// folder, the file name, and the extension for a name without one.
    texts: []const u8,
    /// Names and patterns in turn, each with a NUL.
    filters: []const u8,
    /// The chosen pair, from 1; 0 for the first.
    filter: u32,
    flags: u32,
    is_save: bool,
    browser: *const FileBrowser,
};

/// A BROWSEINFO in UTF-8, with Win32 paths.
pub const FolderDialog = struct {
    /// Three strings, each with a NUL: the text over the tree, the folder it starts at (""
    /// for Desktop, a backslash for My Computer) and the one selected first, or "".
    texts: []const u8,
    /// Whether the answer must have a path, which My Computer has not.
    on_disk: bool,
    browser: *const FileBrowser,
};

/// Opens a tree of folders in the FLTK UI. The answer goes to `on_file_chosen`.
pub fn openFolderDialog(dialog: FolderDialog) void {
    toFltk(.{ .open_folder_dialog = dialog });
}

/// Opens a file selection dialog. `filters` is a JSON array of descriptions for the web UI.
pub fn openFileDialog(filters: ?[]const u8, dialog: FileDialog) void {
    toFltk(.{ .open_file_dialog = dialog });
    if (active_backend != .web_ui) return;
    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(g_allocator);
    appendDirectoryListing(&listing, "Desktop") catch |e| {
        log.err("open file dialog: JSON build failed ({t}); dialog not sent", .{e});
        return;
    };
    pushRecord(.{ .field = &active_common_dialog }, "{{\"type\":\"open_file_dialog\"{s}{s}{s}{s},\"path\":\"Desktop\"}}", .{
        if (dialog.is_save) ",\"mode\":\"save\"" else "",
        listing.items,
        if (filters != null) ",\"filters\":" else "",
        filters orelse "",
    });
}

/// List directory contents and send as a directory_listing message.
/// Called by web_ui when the client sends a browse_directory request.
pub fn listDirectory(path: []const u8) void {
    if (active_backend != .web_ui) return;
    var listing: std.ArrayList(u8) = .empty;
    defer listing.deinit(g_allocator);
    appendDirectoryListing(&listing, path) catch |e| {
        log.err("directory listing for '{s}': JSON build failed ({t}); listing not sent", .{ path, e });
        return;
    };
    // The client chose the path, so it is escaped like guest text.
    pushRecord(.never, "{{\"type\":\"directory_listing\",\"path\":\"{f}\"{s}}}", .{ escaped(path), listing.items });
}

/// Appends ",\"folders\":[...],\"files\":[...]" to a JSON builder
/// by iterating the given path relative to cwd.
fn appendDirectoryListing(json: *std.ArrayList(u8), path: []const u8) !void {
    // The path is a logical Win32 path (e.g. "Desktop", "Desktop/subfolder").
    // Map it to the host filesystem under drive_c/. Anything virtualPathToDriveC
    // refuses (absolute, drive-qualified, backslash, NUL, a "." or ".."
    // component, more components than its stack capacity) yields an empty
    // listing rather than a fallback to the raw string, which would let a
    // client read directories outside drive_c/.
    var host_path_buf: [1024]u8 = undefined;
    const host_path_len = path_utils.virtualPathToDriveC(path, &host_path_buf);
    const host_path = host_path_buf[0..@min(host_path_len, host_path_buf.len)];

    var dir: ?std.Io.Dir = if (host_path_len == 0)
        null
    else
        (std.Io.Dir.cwd().openDir(runtime.io(), host_path, .{ .iterate = true }) catch |e| blk: {
            log.err("directory listing for '{s}': open failed ({t}); sending an empty listing", .{ host_path, e });
            break :blk null;
        });

    // One pass over the directory: folders must precede files in the JSON, but
    // readdir yields them interleaved in host filesystem order. Buffer names
    // per kind and sort, so the listing replays byte-for-byte; a second scan
    // would double the syscalls and race directory changes.
    var arena_state: std.heap.ArenaAllocator = .init(g_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var folders: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    if (dir) |*d| {
        defer d.close(runtime.io());
        var it = d.iterate();
        while (it.next(runtime.io()) catch |e| {
            log.err("directory listing for '{s}': reading an entry failed ({t}); listing stopped", .{ host_path, e });
            return e;
        }) |entry| {
            const list = switch (entry.kind) {
                .directory => &folders,
                .file => &files,
                else => continue,
            };
            try list.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    try json.appendSlice(g_allocator, ",\"folders\":[");
    try appendSortedNames(json, folders.items);
    try json.appendSlice(g_allocator, "],\"files\":[");
    try appendSortedNames(json, files.items);
    try json.appendSlice(g_allocator, "]");
}

fn appendSortedNames(json: *std.ArrayList(u8), names: [][]const u8) !void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan);
    for (names, 0..) |name, idx| {
        try json.print(g_allocator, "{s}\"{f}\"", .{ if (idx > 0) "," else "", escaped(name) });
    }
}

/// Callback for when a font is chosen in the font dialog.
pub var on_font_chosen: ?*const fn ([]const u8, i32, bool, bool) void = null;

/// Callback for when a print dialog is confirmed: (from_page, to_page, copies).
pub var on_print_chosen: ?*const fn (i32, i32, i32) void = null;

/// Callback for when a page-setup dialog is confirmed:
/// (left, top, right, bottom, paper_w, paper_h, orientation). Margins and paper
/// size in the dialog's units; orientation 0 = portrait, 1 = landscape.
pub var on_page_setup_chosen: ?*const fn (i32, i32, i32, i32, i32, i32, i32) void = null;

/// Opens a font selection dialog.
pub fn openFontDialog(face_name: []const u8, point_size: i32, bold: bool, italic: bool) void {
    pushRecord(.{ .field = &active_common_dialog }, "{{\"type\":\"open_font_dialog\",\"face\":\"{f}\",\"size\":{d},\"bold\":{},\"italic\":{}}}", .{ escaped(face_name), point_size, bold, italic });
    toFltk(.{ .open_font_dialog = .{ .face = face_name, .size = point_size, .bold = bold, .italic = italic } });
}

/// Opens a host print dialog (PrintDlg) with the caller's page range + copies.
pub fn openPrintDialog(from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32) void {
    pushRecord(.{ .field = &active_common_dialog }, "{{\"type\":\"show_print_dialog\",\"from\":{d},\"to\":{d},\"min\":{d},\"max\":{d},\"copies\":{d}}}", .{ from_page, to_page, min_page, max_page, copies });
    toFltk(.{ .open_print_dialog = .{ .from_page = from_page, .to_page = to_page, .min_page = min_page, .max_page = max_page, .copies = copies } });
}

/// Opens a modeless Find/Replace dialog (FindTextA / ReplaceTextA).
pub fn openFindDialog(find_text: []const u8, replace_text: []const u8, is_replace: bool) void {
    const mode = if (is_replace) "replace" else "find";
    pushRecord(.{ .field = &active_find_dialog }, "{{\"type\":\"open_find_dialog\",\"mode\":\"{s}\",\"findText\":\"{f}\",\"replaceText\":\"{f}\"}}", .{ mode, escaped(find_text), escaped(replace_text) });
    toFltk(.{ .open_find_dialog = .{ .find_text = find_text, .replace_text = replace_text, .is_replace = is_replace } });
}

/// Opens a host page-setup dialog (PageSetupDlg). Margins/paper in the
/// caller's units (thousandths of an inch by default); orientation 0 =
/// portrait, 1 = landscape.
pub fn openPageSetupDialog(left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units: []const u8) void {
    pushRecord(
        .{ .field = &active_common_dialog },
        "{{\"type\":\"show_page_setup_dialog\",\"left\":{d},\"top\":{d},\"right\":{d},\"bottom\":{d},\"paperW\":{d},\"paperH\":{d},\"orientation\":{d},\"units\":\"{f}\"}}",
        .{ left, top, right, bottom, paper_w, paper_h, orientation, escaped(units) },
    );
    toFltk(.{ .open_page_setup_dialog = .{ .left = left, .top = top, .right = right, .bottom = bottom, .paper_w = paper_w, .paper_h = paper_h, .orientation = orientation, .units = units } });
}

/// Closes the modeless find dialog and drops its replay cache, so a
/// reconnecting client is not handed a find window the user closed.
/// The modal cache is left alone: the two can be open at once.
pub fn closeFindDialog() void {
    cacheClear(&active_find_dialog);
    pushJson(.never, "{\"type\":\"close_find_dialog\"}");
    toFltk(.close_find_dialog);
}

/// Closes the active dialog of the guest, which has `left` others.
pub fn closeDialog(left: usize) void {
    closeCachedDialog(&active_dialog);
    toFltk(.{ .close_dialog = @intCast(left) });
}

/// Closes the common dialog (file, color, font, print, page setup) of the page;
/// those of FLTK close themselves. A guest dialog under it stays cached, so a
/// client that connects later gets it.
pub fn closeCommonDialog() void {
    closeCachedDialog(&active_common_dialog);
}

fn closeCachedDialog(cache: *?[]const u8) void {
    // Drop the cached dialog under the lock, then send outside it.
    // cache_mutex guards the cached_*_json fields and is a plain spinlock;
    // web_ui.pushMessage takes its own registry lock and then blocks on a
    // socket write, so sending while holding cache_mutex would stall every
    // other cache writer (the guest thread) behind one slow client.
    cacheClear(cache);
    pushJson(.never, "{\"type\":\"close_dialog\"}");
}

// --- Input: Volume changed from UI ---

/// Callback for when the audio volume is changed via the UI.
pub var on_volume_change: ?*const fn (f32) void = null;

// --- Output: Audio (unimplemented in the FLTK backend) ---

/// Sanitises a linear gain (0.0 to 1.0) for the audio backends: a NaN
/// compares false against every bound, so `clamp(NaN, 0, 1)` would report
/// full volume (100) to the web UI. Non-finite input is silence.
pub fn sanitiseLinearGain(linear: f32) f32 {
    if (!std.math.isFinite(linear)) return 0.0;
    return std.math.clamp(linear, 0.0, 1.0);
}

/// Sets the master audio volume (0.0 to 1.0).
pub fn setVolume(linear: f32) void {
    // Round rather than truncate: a linear gain of 0.9998 is a
    // 100% volume setting, not 99%.
    const percent: u32 = @intFromFloat(@round(sanitiseLinearGain(linear) * 100.0));
    pushRecord(.never, "{{\"type\":\"set_volume\",\"volume\":{d}}}", .{percent});
}

/// Sets the output audio format.
pub fn setAudioFormat(sample_rate: u32, channels: u16, bits_per_sample: u16) void {
    pushRecord(.{ .field = &last_audio_format_json }, "{{\"type\":\"audio_format\",\"sampleRate\":{d},\"channels\":{d},\"bitsPerSample\":{d}}}", .{ sample_rate, channels, bits_per_sample });
    if (active_backend == .browser_wasm) browser_ui.setAudioFormat(sample_rate, channels, bits_per_sample);
}

/// Pushes raw PCM audio data to the active backend for playback.
pub fn pushAudio(data: []const u8) void {
    switch (active_backend) {
        .web_ui => web_ui.pushAudio(data),
        .browser_wasm => browser_ui.pushAudio(data),
        .fltk, .none => {},
    }
}

// --- Desktop Icons ---

/// Cached JSON representation of desktop icons.
pub var desktop_icons_json: ?[]const u8 = null;

/// Scans the Desktop directory and sends icon metadata to the web UI.
fn sendDesktopIcons() void {
    if (active_backend != .web_ui) return;

    const json = desktop_icons.build(g_allocator) catch |e| {
        log.err("desktop icons: listing drive_c/Desktop failed ({t}); icons not sent", .{e});
        return;
    };
    defer g_allocator.free(json);

    pushJson(.{ .field = &desktop_icons_json }, json);
}

test "what is drawn after a presented frame neither waits nor stays unseen" {
    const saved = .{ resolutionIsSet(), last_frame_time, before_frame };
    defer {
        setResolutionIsSet(saved[0]);
        last_frame_time = saved[1];
        before_frame = saved[2];
    }
    var clock = runtime.VirtualClock{ .now_ns = 0, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();
    setResolutionIsSet(true);
    last_frame_time = null;
    const Shown = struct {
        var count: u32 = 0;
        fn count1() void {
            count += 1;
        }
    };
    before_frame = Shown.count1;
    // Presents and draws like a game that changes the palette after each Flip.
    for (0..10) |_| {
        presentFrame();
        markScreenDirty();
        flushScreenIfDirty();
        try std.testing.expect(!screen_dirty.load(.acquire));
    }
    try std.testing.expectEqual(@as(u32, 20), Shown.count);
    try std.testing.expectEqual(@as(i64, 9 * frame_interval_ms), runtime.monoMilliTimestamp());
    // Drawing alone is paced, from the second frame after the last one presented.
    for (0..10) |_| {
        markScreenDirty();
        flushScreenIfDirty();
    }
    try std.testing.expectEqual(@as(i64, 19 * frame_interval_ms), runtime.monoMilliTimestamp());
}

test "a dialog, its controls, and a menu are dropped when no backend was initialized" {
    // --no-gui never calls init, so the cache allocator stays undefined.
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_backend = active_backend;
    defer {
        restoreAllocatorForTest(saved_allocator);
        active_backend = saved_backend;
    }
    g_allocator_ready = false;
    active_backend = .none;

    const showDialogAlone = struct {
        fn call(json: []const u8) void {
            showDialog(json, 0);
        }
    }.call;
    inline for (.{ &active_dialog, &last_controls_json, &dynamic_menu_json }, .{ showDialogAlone, showControls, setMenu }) |field, show| {
        const before = field.*;
        show("{\"type\": \"custom_dialog\", \"items\": []}");
        const after = field.*;
        field.* = before;
        if (after) |leaked| if (before == null) std.testing.allocator.free(leaked);
        try std.testing.expect(after == null or before != null);
    }
}

test "closeDialog frees the dialog it drops from the cache" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_backend = active_backend;
    const saved_dialog = active_dialog;
    defer {
        restoreAllocatorForTest(saved_allocator);
        active_backend = saved_backend;
        active_dialog = saved_dialog;
    }
    active_backend = .none;
    active_dialog = null;

    // Open, close, open again: each close must free the copy cacheReplace owns,
    // or a guest that cycles dialogs leaks one string per cycle.
    var cycle: usize = 0;
    while (cycle < 3) : (cycle += 1) {
        cacheReplace(&active_dialog, "{\"type\":\"show_dialog\"}");
        try std.testing.expect(active_dialog != null);
        closeDialog(0);
        try std.testing.expect(active_dialog == null);
    }
}

test "a common dialog over a guest dialog leaves that one cached" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved = .{ active_backend, active_dialog, active_common_dialog };
    defer {
        active_backend, active_dialog, active_common_dialog = saved;
        restoreAllocatorForTest(saved_allocator);
    }
    active_dialog = null;
    active_common_dialog = null;
    active_backend = .none;
    showDialog("{\"type\":\"custom_dialog\"}", 0);
    active_backend = .web_ui;
    openPrintDialog(1, 2, 1, 2, 1);
    try std.testing.expect(active_common_dialog != null);
    closeCommonDialog();
    try std.testing.expectEqualStrings("{\"type\":\"custom_dialog\"}", active_dialog.?);
    try std.testing.expectEqual(null, active_common_dialog);
    closeDialog(0);
    try std.testing.expectEqual(null, active_dialog);
}

test "closeFindDialog drops only the find cache, not a modal behind it" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_backend = active_backend;
    const saved_dialog = active_dialog;
    const saved_find = active_find_dialog;
    defer {
        restoreAllocatorForTest(saved_allocator);
        active_backend = saved_backend;
        active_dialog = saved_dialog;
        active_find_dialog = saved_find;
    }
    active_backend = .none;
    active_dialog = null;
    active_find_dialog = null;
    defer {
        if (active_dialog) |d| {
            g_allocator.free(d);
            active_dialog = null;
        }
        if (active_find_dialog) |d| {
            g_allocator.free(d);
            active_find_dialog = null;
        }
    }

    cacheReplace(&active_dialog, "{\"type\":\"show_dialog\"}");
    cacheReplace(&active_find_dialog, "{\"type\":\"open_find_dialog\"}");
    closeFindDialog();
    // The closed find window must not replay on reconnect, and the modal
    // prompt cached behind it must survive for its own close.
    try std.testing.expect(active_find_dialog == null);
    try std.testing.expect(active_dialog != null);
}

test "fillPixels covers every whole pixel and stops at a partial tail" {
    const saved = global_framebuf;
    defer global_framebuf = saved;
    // 3002 bytes is 750 whole pixels plus a 2-byte tail, and the doubling copy
    // ends on a partial block, so it exercises both the fill and the
    // round-down.
    global_framebuf = try std.testing.allocator.alloc(u8, 3002);
    defer std.testing.allocator.free(global_framebuf);
    @memset(global_framebuf, 0);

    fillPixels(3002, btnface_pixel);
    for (global_framebuf[0..3000], 0..) |byte, i| {
        try std.testing.expectEqual(btnface_pixel[i % 4], byte);
    }
    for (global_framebuf[3000..3002]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    // A length below one pixel writes nothing at all.
    @memset(global_framebuf, 0);
    fillPixels(3, btnface_pixel);
    for (global_framebuf[0..3]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "clampResolution keeps guest dimensions inside the framebuffer" {
    const saved = global_framebuf;
    defer global_framebuf = saved;
    global_framebuf = try std.testing.allocator.alloc(u8, framebuf_bytes);
    defer std.testing.allocator.free(global_framebuf);

    const ordinary = clampResolution(800, 600);
    try std.testing.expectEqual(@as(u32, 800), ordinary.w);
    try std.testing.expectEqual(@as(u32, 600), ordinary.h);

    // 65535x65535 needs 17 GiB of BGRA; the clamp scales it into the surface.
    const huge = clampResolution(65535, 65535);
    try std.testing.expect(@as(u64, huge.w) * huge.h * 4 <= global_framebuf.len);
    try std.testing.expect(@as(u64, huge.w) * huge.h * 4 > global_framebuf.len / 2);

    const degenerate = clampResolution(0, 0);
    try std.testing.expectEqual(@as(u32, 1), degenerate.w);
    try std.testing.expectEqual(@as(u32, 1), degenerate.h);
}

test "jsonEscape keeps guest text inside one JSON string value" {
    // The escaped bytes must parse back out of a JSON string as the original
    // text: guest window titles, menu items, and dialog text are all embedded
    // this way. CR is the documented exception, dropped so a Windows CRLF
    // reaches the client as LF.
    const cases = [_]struct { text: []const u8, decoded: []const u8 }{
        .{ .text = "plain", .decoded = "plain" },
        .{ .text = "a \"type\" b", .decoded = "a \"type\" b" },
        .{ .text = "a\\b", .decoded = "a\\b" },
        .{ .text = "line\none\ttabbed", .decoded = "line\none\ttabbed" },
        .{ .text = "crlf\r\nhere", .decoded = "crlf\nhere" },
        .{ .text = "bell\x07null-ish\x01end", .decoded = "bell\x07null-ish\x01end" },
        .{ .text = "\x08\x0c\x1f", .decoded = "\x08\x0c\x1f" },
        // Bytes above 0x7f are not valid UTF-8 on their own, but the escaping
        // is byte transparent, so a UTF-8 sequence survives unchanged.
        .{ .text = "caf\xc3\xa9 \xe2\x9c\x93", .decoded = "caf\xc3\xa9 \xe2\x9c\x93" },
        .{ .text = "", .decoded = "" },
    };
    for (cases) |case| {
        var buf: [64]u8 = undefined;
        const len = json_escape.jsonEscape(case.text, &buf);
        var frame_buf: [128]u8 = undefined;
        const frame = try std.mem.print(&frame_buf, "{{\"message\":\"{s}\"}}", .{buf[0..len]});
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(case.decoded, parsed.value.object.get("message").?.string);
    }
}

test "jsonEscape replaces invalid UTF-8 bytes with U+FFFD" {
    // Guest text is not always valid UTF-8 (a CP1252 byte that reached a
    // UTF-8 store, a host filename). Raw bytes no JSON parser accepts must
    // not reach the client: each invalid byte becomes one U+FFFD, matching
    // the utf8ToWide invalid-input policy.
    var buf: [64]u8 = undefined;
    const text = "caf\xE9 \xFF\xC3\x28 ok \xC3\xA9";
    const len = json_escape.jsonEscape(text, &buf);
    const result = buf[0..len];
    _ = try std.unicode.Utf8View.init(result);
    var frame_buf: [128]u8 = undefined;
    const frame = try std.mem.print(&frame_buf, "{{\"message\":\"{s}\"}}", .{result});
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("caf\u{FFFD} \u{FFFD}\u{FFFD}( ok \u{00E9}", parsed.value.object.get("message").?.string);
    // The append form follows the same rule.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try json_escape.jsonEscapeAppend(std.testing.allocator, &list, text);
    try std.testing.expectEqualStrings(result, list.items);
}

test "jsonEscape never writes past the buffer or half an escape" {
    // Callers size the buffer for the worst case, but a short one must stop
    // at a character boundary: a truncated \u00XX leaves the client reading a
    // backslash escape that was never finished.
    const text = "a\"b\\c\nd\x01e";
    var full: [text.len * 6]u8 = undefined;
    const full_len = json_escape.jsonEscape(text, &full);
    for (0..full_len + 1) |out_len| {
        var buf: [text.len * 6]u8 = @splat(0xAA);
        const len = json_escape.jsonEscape(text, buf[0..out_len]);
        try std.testing.expect(len <= out_len);
        // Whatever survived has to be a prefix of the untruncated escape, so
        // it never ends mid-escape.
        try std.testing.expectEqualStrings(full[0..len], buf[0..len]);
    }
}

test "appendEscapesMatch" {
    const sample = "line\none\ttab";
    var out: [128]u8 = undefined;
    const n = json_escape.jsonEscape(sample, &out);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try json_escape.jsonEscapeAppend(std.testing.allocator, &list, sample);
    try std.testing.expectEqual(@as(usize, n), list.items.len);
    try std.testing.expect(std.mem.eql(u8, list.items, out[0..n]));
}

test "messageBoxButtons maps uType to the buttons and ids the guest asked for" {
    try std.testing.expectEqual(@as(i32, 1), messageBoxButtons(0)[0].id);
    try std.testing.expectEqual(@as(usize, 2), messageBoxButtons(1).len);
    try std.testing.expectEqual(@as(i32, 2), messageBoxButtons(1)[1].id);
    try std.testing.expectEqual(@as(i32, 6), messageBoxButtons(4)[0].id);
    try std.testing.expectEqual(@as(i32, 7), messageBoxButtons(4)[1].id);
    try std.testing.expectEqual(@as(i32, 2), messageBoxButtons(3)[2].id);
    // Unknown low nibble falls back to OK, never an empty box.
    try std.testing.expectEqual(@as(i32, 1), messageBoxButtons(0xFF)[0].id);
    // MB_DEFBUTTON2 selects the second button; Escape answers Cancel when
    // offered and the default otherwise.
    try std.testing.expectEqual(@as(i32, 7), messageBoxDefault(4 | 0x100));
    try std.testing.expectEqual(@as(i32, 6), messageBoxDefault(4));
    try std.testing.expectEqual(@as(i32, 2), messageBoxCancelId(1));
    try std.testing.expectEqual(@as(i32, 6), messageBoxCancelId(4));
    // MB_CANCELTRYCONTINUE (6): Cancel/Try Again/Continue = IDCANCEL/
    // IDTRYAGAIN/IDCONTINUE, and Escape/X must answer IDCANCEL, not fall
    // through to the default.
    try std.testing.expectEqual(@as(usize, 3), messageBoxButtons(6).len);
    try std.testing.expectEqual(@as(i32, 2), messageBoxButtons(6)[0].id);
    try std.testing.expectEqual(@as(i32, 10), messageBoxButtons(6)[1].id);
    try std.testing.expectEqual(@as(i32, 11), messageBoxButtons(6)[2].id);
    try std.testing.expectEqualStrings("Try Again", messageBoxButtons(6)[1].label);
    try std.testing.expectEqual(@as(i32, 2), messageBoxDefault(6));
    try std.testing.expectEqual(@as(i32, 2), messageBoxCancelId(6));
    // MB_DEFBUTTON3 selects the third button where one exists; a layout
    // with fewer buttons falls back to the first rather than indexing out.
    try std.testing.expectEqual(@as(i32, 5), messageBoxDefault(2 | 0x200));
    try std.testing.expectEqual(@as(i32, 11), messageBoxDefault(6 | 0x200));
    try std.testing.expectEqual(@as(i32, 6), messageBoxDefault(4 | 0x200));
}

test "edit cache refuses text past max_edit_text_len before allocating" {
    const previous = swapAllocatorForTest(std.testing.allocator);
    defer restoreAllocatorForTest(previous);
    clearEditText(std.testing.allocator);
    defer clearEditText(std.testing.allocator);

    const big = try std.testing.allocator.alloc(u8, max_edit_text_len + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'A');
    setEditTextFromSlice(big);
    try std.testing.expectEqual(@as(usize, 0), editTextLen());

    setEditTextFromSlice(big[0..max_edit_text_len]);
    try std.testing.expectEqual(max_edit_text_len, editTextLen());
    editInsertChar('B');
    try std.testing.expectEqual(max_edit_text_len, editTextLen());
}

test "setVolume sanitises non-finite linear gain to silence" {
    try std.testing.expectEqual(@as(f32, 0.0), sanitiseLinearGain(std.math.nan(f32)));
    try std.testing.expectEqual(@as(f32, 0.0), sanitiseLinearGain(std.math.inf(f32)));
    try std.testing.expectEqual(@as(f32, 1.0), sanitiseLinearGain(2.0));
    try std.testing.expectEqual(@as(f32, 0.5), sanitiseLinearGain(0.5));
}

test "caching the same control update twice keeps one replay entry" {
    const previous = swapAllocatorForTest(std.testing.allocator);
    defer restoreAllocatorForTest(previous);
    cache_mutex.lock();
    const saved = cached_control_text_updates;
    cached_control_text_updates = .empty;
    cache_mutex.unlock();
    defer {
        cache_mutex.lock();
        for (cached_control_text_updates.items) |old| g_allocator.free(old);
        cached_control_text_updates.deinit(g_allocator);
        cached_control_text_updates = saved;
        cache_mutex.unlock();
    }

    const json = "{\"type\":\"update_control_text\",\"id\":7,\"text\":\"hi\"}";
    cacheControlUpdate(json);
    cacheControlUpdate(json);
    cache_mutex.lock();
    const count = cached_control_text_updates.items.len;
    cache_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 1), count);
    // A different update still appends, and a repeat of the first after
    // another update is a new entry again (only consecutive duplicates drop).
    cacheControlUpdate("{\"type\":\"update_control_value\",\"id\":7,\"value\":3}");
    cacheControlUpdate(json);
    cache_mutex.lock();
    const grown = cached_control_text_updates.items.len;
    cache_mutex.unlock();
    try std.testing.expectEqual(@as(usize, 3), grown);
}

test "a client that connects later gets every control and its last state" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_updates = cached_control_text_updates;
    defer {
        for (cached_control_text_updates.items) |old| std.testing.allocator.free(old);
        cached_control_text_updates.deinit(std.testing.allocator);
        cached_control_text_updates = saved_updates;
        restoreAllocatorForTest(saved_allocator);
    }
    cached_control_text_updates = .empty;
    checkMenuItem(4, true, false);
    checkMenuItem(40, true, false);
    setStatusBarText(1, "old");
    addControl(false, "msctls_progress32", 7, 0, 0, 1, 1, 0, 0, "");
    // A guest sets these all the time: one entry each, however often.
    for (0..300) |i| enableMenuItem(4, i % 2 == 0);
    for (0..300) |i| updateControlValue(7, @intCast(i));
    checkMenuItem(4, false, false);
    setStatusBarParts(2);
    setStatusBarText(1, "new");
    const want = [_][]const u8{
        "{\"type\":\"check_menu_item\",\"id\":40,\"checked\":true}",
        "{\"type\":\"add_control\",\"class\":\"msctls_progress32\",\"id\":7,\"x\":0,\"y\":0,\"cx\":1,\"cy\":1,\"style\":0,\"text\":\"\"}",
        "{\"type\":\"enable_menu_item\",\"id\":4,\"enabled\":false}",
        "{\"type\":\"update_control_value\",\"id\":7,\"value\":299}",
        "{\"type\":\"check_menu_item\",\"id\":4,\"checked\":false}",
        "{\"type\":\"set_statusbar_parts\",\"count\":2}",
        "{\"type\":\"set_statusbar_text\",\"part\":1,\"text\":\"new\"}",
    };
    const got = cached_control_text_updates.items;
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "progress updates do not push the controls out of the replay" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_updates = cached_control_text_updates;
    const saved_backend = active_backend;
    defer {
        for (cached_control_text_updates.items) |old| std.testing.allocator.free(old);
        cached_control_text_updates.deinit(std.testing.allocator);
        cached_control_text_updates = saved_updates;
        active_backend = saved_backend;
        restoreAllocatorForTest(saved_allocator);
    }
    active_backend = .web_ui;
    cached_control_text_updates = .empty;
    addControl(false, "msctls_progress32", 310, 0, 0, 10, 10, 0, 0, "");
    for (0..2 * MAX_CACHED_CONTROL_UPDATES) |i| updateControlValue(310, @intCast(i % 100));
    updateControlText(31, "other");
    setControlSelection(false, 310, 2);
    var got = cached_control_text_updates.items;
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expect(std.mem.find(u8, got[0], "add_control") != null);
    try std.testing.expectEqualStrings("{\"type\":\"update_control_value\",\"id\":310,\"value\":11}", got[1]);

    // A dialog with a control 310 of its own takes over the state, not the control.
    forgetControlState(310);
    got = cached_control_text_updates.items;
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expect(std.mem.find(u8, got[1], "other") != null);
}

test "closeCommonDialog drops the color replay cache" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_backend = active_backend;
    const saved_color = active_common_dialog;
    defer {
        restoreAllocatorForTest(saved_allocator);
        active_backend = saved_backend;
        active_common_dialog = saved_color;
    }
    active_backend = .none;
    active_common_dialog = null;

    // Reconnecting after ChooseColor returned must not replay the answered
    // chooser: nobody waits on that dialog.
    cacheReplace(&active_common_dialog, "{\"type\":\"show_color_dialog\"}");
    try std.testing.expect(active_common_dialog != null);
    closeCommonDialog();
    try std.testing.expect(active_common_dialog == null);
}

test "a control reaches the UI under the class spelling it dispatches on" {
    const saved_allocator = swapAllocatorForTest(std.testing.allocator);
    const saved_backend = active_backend;
    const saved_updates = cached_control_text_updates;
    defer {
        for (cached_control_text_updates.items) |old| std.testing.allocator.free(old);
        cached_control_text_updates.deinit(std.testing.allocator);
        cached_control_text_updates = saved_updates;
        active_backend = saved_backend;
        restoreAllocatorForTest(saved_allocator);
    }
    active_backend = .web_ui;
    cached_control_text_updates = .empty;

    addControl(false, "BUTTON", 1, 0, 0, 10, 10, 0, 0, "OK");
    addControl(false, "SYSLISTVIEW32", 2, 0, 0, 10, 10, 0, 0, "");
    addControl(false, "MyGuestClass", 3, 0, 0, 10, 10, 0, 0, "");
    const sent = cached_control_text_updates.items;
    try std.testing.expect(std.mem.find(u8, sent[0], "\"class\":\"Button\"") != null);
    try std.testing.expect(std.mem.find(u8, sent[1], "\"class\":\"SysListView32\"") != null);
    try std.testing.expect(std.mem.find(u8, sent[2], "\"class\":\"MyGuestClass\"") != null);
}

test "typed text gets its carriage returns back, and offsets for a UI skip them" {
    const previous = swapAllocatorForTest(std.testing.allocator);
    defer restoreAllocatorForTest(previous);
    clearEditText(std.testing.allocator);
    defer clearEditText(std.testing.allocator);

    // Backspace in an edit control that never had text.
    editInsertChar(0x08);
    try std.testing.expectEqual(@as(usize, 0), editTextLen());

    setEditTextFromUi("\na\n\nb\r\nc");
    const text = copyEditText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("\r\na\r\n\r\nb\r\nc", text);
    // "c" is the 11th code point here and the 7th in a UI.
    try std.testing.expectEqual(@as(i32, 6), uiOffset(text, 10));
    try std.testing.expectEqual(@as(i32, 7), uiOffset(text, -1));

    // The browser counts UTF-16 units.
    try std.testing.expectEqual(@as(i32, 3), uiOffset("\u{1F600}e", -1));

    // A backspace takes the whole line end.
    setEditTextFromUi("a\n");
    editInsertChar(0x08);
    try std.testing.expectEqualStrings("a", edit_text_data);
}

test "a record holds guest text of any length" {
    const previous = swapAllocatorForTest(std.testing.allocator);
    defer restoreAllocatorForTest(previous);
    const saved = cached_control_text_updates;
    cached_control_text_updates = .empty;
    defer {
        for (cached_control_text_updates.items) |json| std.testing.allocator.free(json);
        cached_control_text_updates.deinit(std.testing.allocator);
        cached_control_text_updates = saved;
    }
    const text: [20000]u8 = @splat('"');
    updateControlText(7, &text);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, cached_control_text_updates.items[0], .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&text, parsed.value.object.get("text").?.string);
}

test "a place in the text of FLTK is the same place in the CR LF text of the guest" {
    const text = "a\r\nb\u{e9}\r\n";
    for ([_]i32{ 0, 1, 3, 4 }, 0..) |cp, offset| {
        try std.testing.expectEqual(cp, guestOffset(text, offset));
    }
    try std.testing.expectEqual(@as(i32, 5), guestOffset(text, 5)); // behind the two bytes of the letter
    try std.testing.expectEqual(@as(i32, 7), guestOffset(text, 6));
    try std.testing.expectEqual(@as(i32, 7), guestOffset(text, 99));
}
