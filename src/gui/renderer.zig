//! Unified GUI rendering and input abstraction layer.
//!
//! Backends: Web UI via WebSocket or native FLTK. Manages the shared
//! framebuffer, input state, and UI component synchronization.

const std = @import("std");
const runtime = @import("../runtime.zig");
const path_utils = @import("../path_utils.zig");
const web_ui = @import("web_ui.zig");
const fltk_ui = @import("fltk_ui.zig");
const browser_ui = @import("browser_ui.zig");
const desktop_icons = @import("desktop_icons.zig");
const json_escape_mod = @import("../json_escape.zig");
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

/// Escapes a string for safe embedding in a JSON string value.
/// Handles quotes, backslashes, newlines, tabs, and control characters.
/// Bytes that are not valid UTF-8 become U+FFFD: guest text reaches this
/// escaper from CP1252 stores and host filenames, and a raw 0xE9 byte is a
/// frame no JSON parser accepts. Returns the number of bytes written to
/// `out`.
pub fn jsonEscape(text: []const u8, out: []u8) usize {
    return json_escape_mod.jsonEscape(text, out);
}

/// `jsonEscape` stops when the output buffer fills, with no error and no
/// marker in the result, so a long guest string reaches the browser cut in
/// half and nobody can tell from the log that the frame was short. Name the
/// drop at the call sites that quote unbounded guest text. The escaper
/// breaks out as soon as fewer than 6 bytes remain, so a result within 6
/// bytes of the buffer is whole only when the input ended exactly there.
fn warnIfEscapeTruncated(kind: []const u8, text_len: usize, esc_len: usize, cap: usize) void {
    if (cap > 6 and esc_len + 6 > cap) {
        log.warn("WebUI: {s} truncated by {d}-byte escape buffer (input {d} bytes)", .{ kind, cap, text_len });
    }
}

// --- Framebuffer (shared rendering surface) ---

/// Shared BGRA framebuffer surface capacity (1024x1024 pixels, 4 bytes each).
/// Single owner of the size: init, backends clearing the surface, and
/// tests derive lengths from it instead of restating the byte count,
/// so a capacity change cannot leave a backend clearing past (or
/// short of) the allocation.
pub const framebuf_bytes: usize = 1024 * 1024 * 4;

/// Shared BGRA framebuffer surface.
pub var global_framebuf: []u8 = &[_]u8{};
/// Current width of the framebuffer in pixels. Atomic: the guest thread
/// writes it in `setResolution` while backend threads (web broadcast,
/// FLTK enqueue) and other guest threads read it concurrently; a plain
/// pair of stores could be observed torn (new width, old height) and
/// every consumer multiplies the pair to size a framebuffer access.
pub var global_width: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
/// Current height of the framebuffer in pixels. See `global_width`.
pub var global_height: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
/// Whether the resolution has been explicitly set by the guest. Atomic
/// for the same reason: `pushFrame` polls it from the guest thread while
/// `setResolution` (guest thread) and test swaps write it.
pub var resolution_set: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Width snapshot for concurrent readers. Callers that need a matched
/// w/h pair should read both; the clamp in `setResolution` bounds any
/// interleaving pair to the framebuffer capacity either way.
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
/// two steps, silently swallow a delta that arrives in between. Every
/// critical section that takes this lock is a few arithmetic ops or a memcpy:
/// no socket writes, no guest calls, so the spinlock never waits on I/O.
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
/// Pending color dialog, replayed to reconnecting clients until answered;
/// closeColorDialog clears it like the sibling dialog caches.
pub var last_color_dialog_json: ?[]const u8 = null;
/// Cached JSON representation of the last controls state.
pub var last_controls_json: ?[]const u8 = null;
/// List of cached control text updates for replay.
pub var cached_control_text_updates: std.ArrayList([]const u8) = .empty;

var g_allocator: std.mem.Allocator = undefined;
/// True once renderer.init() ran. Console apps keep the .none backend and never
/// call init(), so g_allocator stays undefined — cache paths must skip it.
var g_allocator_ready: bool = false;
/// Milliseconds between two pushed frames.
const frame_interval_ms: i64 = 16;
var last_frame_time: ?i64 = null;

// --- Frame Batching ---

/// Whether the screen contents have changed and need to be flushed to the backend.
/// Atomic: any guest thread marks dirty while the message pump flushes;
/// a plain check-then-clear lost a mark that landed between the check and
/// the clear (frame never pushed until the next draw).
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

/// Flushes the framebuffer to the backend if it has been marked as dirty.
pub fn flushScreenIfDirty() void {
    // Load first: this runs on every empty PeekMessage poll, and an atomic
    // swap takes the cache line exclusive even when nothing is dirty. The
    // swap still arbitrates when the load saw dirty set: exactly one caller
    // takes the transition to false and pushes, and a mark landing after a
    // false load stays set for the next flush.
    if (!screen_dirty.load(.acquire)) return;
    if (screen_dirty.swap(false, .acq_rel)) {
        pushFrame();
    }
}

// --- Input Callbacks (set by Win32 stubs, called by backend) ---

/// Callback for menu or control commands (WM_COMMAND).
pub var on_command: ?*const fn (u32) void = null;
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
/// Callback for text find/replace actions.
pub var on_find_action: ?*const fn ([]const u8, []const u8, []const u8, bool, bool) void = null;
/// Callback for the color dialog result (0x00RRGGBB).
pub var on_color_selected: ?*const fn (u32) void = null;

/// Callback for listbox item selection (web/FLTK click).
pub var on_listbox_select: ?*const fn (u32, i32) void = null;

/// Message-box answer (Win32 id) reported by the frontend. Atomic for the
/// same reason as the context-menu pair: backend threads store it while the
/// guest thread polls in `showMessageBoxTyped`.
pub var message_box_chosen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
pub var message_box_result: std.atomic.Value(i32) = std.atomic.Value(i32).init(1);

// --- Edit text cache (synced from frontend textarea) ---

/// Cap on the shared edit cache, matching the web `text_sync`/`clipboard_sync`
/// payload limit (`max_sync_text_len` in web_ui.zig). Guest `WM_SETTEXT` and
/// FLTK typing reach the same cache without that check, so the bound lives
/// here, checked before any growth allocation.
pub const max_edit_text_len: usize = 65536;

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
        // Empty is the guest-visible result of GetWindowText on an
        // allocation failure; without this the empty read looks like an
        // EDIT control that holds no text at all.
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
    // Mutate and snapshot under the lock, push after releasing it:
    // `setEditText` writes sockets / enqueues, and a backend thread replacing
    // the buffer meanwhile must not free the slice being pushed.
    const snapshot: ?[]const u8 = blk: {
        edit_text_mutex.lock();
        defer edit_text_mutex.unlock();
        if (cp == 0x08) {
            // Backspace: drop the last grapheme cluster (combining marks, ZWJ
            // sequences and flags go whole). Shrink in place.
            const end = text_utils.prevGraphemeStart(edit_text_data, edit_text_data.len);
            edit_text_data.len = end;
            edit_text_data.ptr[end] = 0;
            break :blk g_allocator.dupe(u8, edit_text_data[0..end]) catch |err| {
                log.err("renderer: edit backspace snapshot could not be copied: {t}; frontend not synced", .{err});
                break :blk null;
            };
        }
        if (cp < 0x20 and cp != '\t') break :blk null; // other control chars are ignored
        const n = std.unicode.utf8CodepointSequenceLength(cp) catch break :blk null;
        const old_len = edit_text_data.len;
        if (old_len + n > max_edit_text_len) break :blk null;
        const needed = old_len + n + 1; // +1 null terminator
        if (needed > edit_text_data_cap) {
            const new_cap = @max(needed, edit_text_data_cap * 2);
            const new_buf = g_allocator.alloc(u8, new_cap) catch |err| {
                log.err("renderer: editInsertChar could not grow the edit buffer to {d} bytes: {t}; character dropped", .{ new_cap, err });
                break :blk null;
            };
            if (edit_text_data_cap > 0) {
                // Preserve existing content across the realloc.
                @memcpy(new_buf[0..old_len], edit_text_data.ptr[0..old_len]);
                g_allocator.free(edit_text_data.ptr[0..edit_text_data_cap]);
            }
            edit_text_data.ptr = new_buf.ptr;
            edit_text_data_cap = new_cap;
        }
        _ = std.unicode.utf8Encode(cp, edit_text_data.ptr[old_len .. old_len + n]) catch |err| {
            log.err("renderer: editInsertChar could not encode U+{X}: {t}; character dropped", .{ cp, err });
            break :blk null;
        };
        edit_text_data.ptr[old_len + n] = 0;
        edit_text_data.len = old_len + n;
        break :blk g_allocator.dupe(u8, edit_text_data) catch |err| {
            log.err("renderer: editInsertChar snapshot could not be copied: {t}; frontend not synced", .{err});
            break :blk null;
        };
    };
    const text = snapshot orelse return;
    defer g_allocator.free(text);
    setEditText(text);
}

// --- Context menu blocking ---

/// Whether a context menu selection has been made. Atomic: the guest thread
/// polls this while FLTK/web backend threads store the selection.
pub var context_menu_chosen: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// The ID of the item chosen from the context menu.
pub var context_menu_result: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

// --- Cached JSON replay state (written by guest thread, read by web clients) ---

/// Guards the cached_*_json fields and cached_control_text_updates below:
/// writers free-and-replace under this lock, web_ui's reconnect burst reads
/// under it, so a client can never observe a freed buffer.
pub var cache_mutex: runtime.Mutex = .{};

/// Replaces a cached JSON string under `cache_mutex`, freeing the old value.
/// Takes ownership of nothing; duplicates `json` first so callers keep theirs.
fn cacheReplace(field: *?[]const u8, json: []const u8) void {
    const owned = g_allocator.dupe(u8, json) catch |err| {
        // The live frame still went out; only the reconnect-replay copy is
        // lost. Name it, as cacheControlUpdate does, so a desynced client
        // is not mistaken for a guest UI bug.
        log.err("renderer: cached frame copy failed ({d} bytes will not replay to reconnecting clients): {t}", .{ json.len, err });
        return;
    };
    cache_mutex.lock();
    defer cache_mutex.unlock();
    if (field.*) |old| g_allocator.free(old);
    field.* = owned;
}

/// Drops a cached JSON string, freeing it. The field owns what cacheReplace
/// stored, so clearing one without this strands that copy for the life of the
/// process: the next cacheReplace sees null and has nothing left to free.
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
    const owned = g_allocator.dupe(u8, json) catch |err| {
        // The update still reached live clients; only the reconnect-replay
        // copy is lost. Say so, or a reconnect desync looks like a UI bug
        // with no host-side trace.
        log.err("renderer: cacheControlUpdate copy failed ({d} bytes will not replay to reconnecting clients): {t}", .{ json.len, err });
        return;
    };
    cache_mutex.lock();
    defer cache_mutex.unlock();
    // A guest that re-issues the identical set (same control, same text or
    // value) has already been cached: appending again only makes a
    // reconnecting client apply the same set twice and evicts distinct
    // updates sooner. Consecutive duplicates drop; a repeat after a
    // different update is a fresh entry, as replay order requires.
    if (cached_control_text_updates.items.len > 0) {
        if (std.mem.eql(u8, cached_control_text_updates.items[cached_control_text_updates.items.len - 1], json)) {
            g_allocator.free(owned);
            return;
        }
    }
    // Evict in one batch instead of orderedRemove(0) per insert: that
    // memmoves the surviving 255 pointers on every update once the cap is
    // reached (progress bars update continuously), so drop a quarter of
    // the list at a time and append in O(1) amortized. Replay order and
    // the cap are unchanged; the cache simply holds 192..256 entries.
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

/// The COLOR_BTNFACE gray one BGRA pixel is, as little-endian bytes: the three
/// color channels are 0xC0 and alpha is 0xFF.
const btnface_pixel = [4]u8{ 0xC0, 0xC0, 0xC0, 0xFF };

/// Fills the first `len` bytes of the framebuffer with `btnface_pixel`,
/// rounding down to whole pixels so a partial trailing pixel is left alone.
///
/// The framebuffer is 4 MiB and `setResolution` refills the visible area every
/// time the guest picks new dimensions, so a byte-at-a-time loop is a million
/// iterations per fill. Seeding one pixel and doubling the written prefix with
/// `memcpy` covers the same whole pixels in log2 steps, each one a vectorized
/// block copy.
fn fillBtnface(len: usize) void {
    const whole = len - len % btnface_pixel.len;
    if (whole < btnface_pixel.len) return;
    @memcpy(global_framebuf[0..btnface_pixel.len], &btnface_pixel);
    var filled: usize = btnface_pixel.len;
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
    fillBtnface(global_framebuf.len);
    switch (active_backend) {
        .web_ui => try web_ui.init(),
        .fltk => try fltk_ui.init(allocator),
        .browser_wasm => browser_ui.init(),
        .none => {},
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

    switch (active_backend) {
        .web_ui => web_ui.pushFrame(),
        .fltk => fltk_ui.pushFrame(),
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
        fillBtnface(area);
    }

    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_resolution\",\"width\":{d},\"height\":{d}}}", .{ w, h }) catch return;
            cacheReplace(&last_resolution_json, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setResolution(w, h),
        .browser_wasm => browser_ui.setResolution(w, h),
        .none => {},
    }
}

// --- Output: Window Chrome ---

/// Sets the title of the application window.
pub fn setTitle(title: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped: [512]u8 = undefined;
            const esc_len = jsonEscape(title, &escaped);
            var buf: [1024]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_title\",\"title\":\"{s}\"}}", .{escaped[0..esc_len]}) catch {
                log.warn("renderer: set_title record does not fit, title dropped (len={d})", .{esc_len});
                return;
            };
            cacheReplace(&last_title_json, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setTitle(title),
        .browser_wasm => browser_ui.setTitle(title),
        .none => {},
    }
}

/// Sets the window position and size.
pub fn setWindowPos(cx: i32, cy: i32, clientW: i32, clientH: i32) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [192]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_window_pos\",\"cx\":{d},\"cy\":{d},\"clientW\":{d},\"clientH\":{d}}}", .{ cx, cy, clientW, clientH }) catch return;
            cacheReplace(&last_window_pos_json, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setWindowPos(cx, cy, clientW, clientH),
        .none, .browser_wasm => {},
    }
}

/// Shows the native edit control (textbox).
pub fn showEditControl(multiline: bool) void {
    switch (active_backend) {
        .web_ui => {
            const msg = if (multiline) "{\"type\":\"show_edit_control\",\"multiline\":true}" else "{\"type\":\"show_edit_control\",\"multiline\":false}";
            cacheReplace(&last_edit_control_json, msg);
            web_ui.pushMessage(msg);
        },
        .fltk => fltk_ui.showEditControl(multiline),
        .none, .browser_wasm => {},
    }
}

/// Resizes the native edit control.
pub fn resizeEditControl(x: i32, y: i32, width: i32, height: i32) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [256]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"resize_edit_control\",\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}}}", .{ x, y, width, height }) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.resizeEditControl(x, y, width, height),
        .none, .browser_wasm => {},
    }
}

/// Sets the application icon from a JSON description.
pub fn setIcon(json: []const u8) void {
    cacheReplace(&icon_json, json);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.setIcon(json),
        .none, .browser_wasm => {},
    }
}

/// Sets the application menu from a JSON description.
pub fn setMenu(json: []const u8) void {
    cacheReplace(&dynamic_menu_json, json);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.setMenu(json),
        .none, .browser_wasm => {},
    }
}

/// Sets the font for the native edit control.
pub fn setEditFont(hwnd: usize, face: []const u8, pt_size: i32, bold: bool, italic: bool) void {
    switch (active_backend) {
        .web_ui => {
            var esc_face: [512]u8 = undefined;
            const face_len = jsonEscape(face, &esc_face);
            var buf: [1024]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"set_edit_font\",\"hwnd\":{d},\"face\":\"{s}\",\"size\":{d},\"bold\":{},\"italic\":{}}}",
                .{ hwnd, esc_face[0..face_len], pt_size, bold, italic },
            ) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setEditFont(hwnd, face, pt_size, bold, italic),
        .none, .browser_wasm => {},
    }
}

// --- Edit Control Operations (EM_* message support) ---

/// Sets the text selection in the native edit control. `start`/`end` are
/// byte offsets into the UTF-8 edit buffer (the unit the guest EM_* handler
/// and the FLTK backend use); translations at the unicode boundary happen
/// before this call (renderer.setEditSelectionUtf16).
pub fn setEditSelection(start: i32, end: i32) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"edit_setsel\",\"start\":{d},\"end\":{d}}}",
                .{ start, end },
            ) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setEditSelection(start, end),
        .none, .browser_wasm => {},
    }
}

/// Sets the edit selection from a guest EM_* code-point range. The browser
/// textarea counts UTF-16 units, whose count differs from both bytes and
/// code points for astral characters, so convert at this boundary: guest
/// (code points) -> byte offsets for the FLTK backend, -> UTF-16 units for
/// the web backend. `end_cp < 0` means end of text.
pub fn setEditSelectionUtf16(start_cp: i32, end_cp: i32, text: []const u8) void {
    const total_cp: i32 = @intCast(text_utils.codepointIndexOfByte(text, text.len));
    const clamp = struct {
        fn f(pos: i32, total: i32) i32 {
            if (pos < 0) return total;
            return @min(pos, total);
        }
    }.f;
    const s_cp = clamp(start_cp, total_cp);
    const e_cp = clamp(end_cp, total_cp);
    switch (active_backend) {
        .web_ui => {
            const s16: i32 = @intCast(text_utils.utf16Len(text[0..text_utils.byteOffsetOfCodepoint(text, @intCast(s_cp))]));
            const e16: i32 = @intCast(text_utils.utf16Len(text[0..text_utils.byteOffsetOfCodepoint(text, @intCast(e_cp))]));
            setEditSelection(s16, e16);
        },
        .fltk => {
            const s_b: i32 = @intCast(text_utils.byteOffsetOfCodepoint(text, @intCast(s_cp)));
            const e_b: i32 = @intCast(text_utils.byteOffsetOfCodepoint(text, @intCast(e_cp)));
            setEditSelection(s_b, e_b);
        },
        .none, .browser_wasm => {},
    }
}

/// Replaces the current selection in the native edit control with new text.
pub fn replaceEditSelection(text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped_buf: [4096]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped_buf);
            warnIfEscapeTruncated("edit replacement text", text.len, esc_len, escaped_buf.len);
            const escaped = escaped_buf[0..esc_len];

            var buf: [8192]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"edit_replacesel\",\"text\":\"{s}\"}}",
                .{escaped},
            ) catch {
                log.warn("WebUI: edit_replacesel frame did not fit its buffer (text {d} bytes); edit replace dropped", .{text.len});
                return;
            };
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.replaceEditSelection(text),
        .none, .browser_wasm => {},
    }
}

/// Triggers an undo operation in the native edit control.
pub fn editUndo() void {
    switch (active_backend) {
        .web_ui => web_ui.pushMessage("{\"type\":\"edit_undo\"}"),
        .fltk => fltk_ui.editUndo(),
        .none, .browser_wasm => {},
    }
}

/// Scrolls the native edit control to the current caret position.
pub fn editScrollCaret() void {
    switch (active_backend) {
        .web_ui => web_ui.pushMessage("{\"type\":\"edit_scrollcaret\"}"),
        .fltk => fltk_ui.editScrollCaret(),
        .none, .browser_wasm => {},
    }
}

/// Enables or disables a menu item by ID.
pub fn enableMenuItem(id: u32, enabled: bool) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"enable_menu_item\",\"id\":{d},\"enabled\":{}}}", .{ id, enabled }) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.enableMenuItem(id, enabled),
        .none, .browser_wasm => {},
    }
}

/// Sets the check state of a menu item by ID.
pub fn checkMenuItem(id: u32, checked: bool) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"check_menu_item\",\"id\":{d},\"checked\":{}}}", .{ id, checked }) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.checkMenuItem(id, checked),
        .none, .browser_wasm => {},
    }
}

// --- Status Bar ---

/// Sets the number of parts in the status bar.
pub fn setStatusBarParts(count: usize) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [64]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_statusbar_parts\",\"count\":{d}}}", .{count}) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setStatusBarParts(count),
        .none, .browser_wasm => {},
    }
}

/// Sets the text for a specific part of the status bar.
pub fn setStatusBarText(part: usize, text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped: [512]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped);
            var buf: [1024]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_statusbar_text\",\"part\":{d},\"text\":\"{s}\"}}", .{ part, escaped[0..esc_len] }) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setStatusBarText(part, text),
        .none, .browser_wasm => {},
    }
}

// --- Clipboard ---

/// Sets the system clipboard text.
pub fn setClipboard(text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped: [4096]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped);
            warnIfEscapeTruncated("clipboard text", text.len, esc_len, escaped.len);
            var buf: [8192]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_clipboard\",\"text\":\"{s}\"}}", .{escaped[0..esc_len]}) catch {
                log.warn("WebUI: set_clipboard frame did not fit its buffer (text {d} bytes); clipboard update dropped", .{text.len});
                return;
            };
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setClipboard(text),
        .none, .browser_wasm => {},
    }
}

// --- Edit Text Push ---

/// Sets the full text content of the native edit control.
pub fn setEditText(text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped_buf: [8192]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped_buf);
            warnIfEscapeTruncated("edit control text", text.len, esc_len, escaped_buf.len);
            const escaped = escaped_buf[0..esc_len];

            var buf: [16384]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_edit_text\",\"len\":{d},\"text\":\"{s}\"}}", .{ text.len, escaped }) catch {
                log.warn("WebUI: set_edit_text frame did not fit its buffer (text {d} bytes); edit text update dropped", .{text.len});
                return;
            };
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setEditText(text),
        .none, .browser_wasm => {},
    }
}

// --- Context Menu ---

/// Displays a context menu at the specified coordinates.
pub fn showContextMenu(x: i32, y: i32, items_json: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [4096]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"show_context_menu\",\"x\":{d},\"y\":{d},\"items\":{s}}}", .{ x, y, items_json }) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.showContextMenu(x, y, items_json),
        .none, .browser_wasm => {},
    }
}

// --- Output: Dialogs ---

/// Win32 MessageBox button layouts (low nibble of uType): (id, label) pairs
/// in display order. Unknown types fall back to OK so the user always has a
/// way out. Ids are the Win32 constants (IDOK=1, IDCANCEL=2, IDTRYAGAIN=10,
/// IDCONTINUE=11). Layout 6 is MB_CANCELTRYCONTINUE; layouts 7+ are not
/// defined by Win32 and take the OK fallback.
pub const MessageBoxButton = struct { id: i32, label: []const u8 };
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

pub fn showMessageBox(title: []const u8, text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped_buf: [4096]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped_buf);
            warnIfEscapeTruncated("message box text", text.len, esc_len, escaped_buf.len);
            const escaped = escaped_buf[0..esc_len];

            var title_escaped: [512]u8 = undefined;
            const title_esc_len = jsonEscape(title, &title_escaped);
            warnIfEscapeTruncated("message box title", title.len, title_esc_len, title_escaped.len);

            var buf: [8192]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"message_box\",\"title\":\"{s}\",\"text\":\"{s}\"}}", .{ title_escaped[0..title_esc_len], escaped }) catch {
                log.warn("WebUI: message_box frame did not fit its buffer (text {d} bytes, title {d} bytes); dialog not sent", .{ text.len, title.len });
                return;
            };
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.showMessageBox(title, text),
        .none, .browser_wasm => {},
    }
}

/// Displays a dialog from a JSON description.
pub fn showDialog(json: []const u8) void {
    cacheReplace(&active_dialog, json);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.showDialog(json),
        .none, .browser_wasm => {},
    }
}

/// Displays a message box with the buttons `u_type` asks for and blocks the
/// calling (guest) thread until the user answers one, returning that
/// button's Win32 id. Before this, every type showed OK and returned IDOK at
/// once, so a "Delete? Yes/No" prompt proceeded as if the user had agreed.
/// Headless (`.none`) has nobody to answer, so it returns the default.
/// Fully implemented for the web backend; FLTK via `fl_choice`.
pub fn showMessageBoxTyped(title: []const u8, text: []const u8, u_type: u32) i32 {
    switch (active_backend) {
        .none, .browser_wasm => return messageBoxDefault(u_type),
        .fltk => return fltk_ui.showMessageBoxTyped(title, text, u_type),
        .web_ui => {
            var escaped_buf: [4096]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped_buf);
            warnIfEscapeTruncated("message box text", text.len, esc_len, escaped_buf.len);
            var title_escaped: [512]u8 = undefined;
            const title_esc_len = jsonEscape(title, &title_escaped);
            warnIfEscapeTruncated("message box title", title.len, title_esc_len, title_escaped.len);
            var buttons_buf: [256]u8 = undefined;
            var blen: usize = 0;
            for (messageBoxButtons(u_type), 0..) |b, i| {
                const part = std.fmt.bufPrint(buttons_buf[blen..], "{s}{{\"id\":{d},\"label\":\"{s}\"}}", .{ if (i == 0) "" else ",", b.id, b.label }) catch break;
                blen += part.len;
            }
            var buf: [8192]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"message_box\",\"title\":\"{s}\",\"text\":\"{s}\",\"buttons\":[{s}],\"default\":{d},\"cancel\":{d}}}", .{ title_escaped[0..title_esc_len], escaped_buf[0..esc_len], buttons_buf[0..blen], messageBoxDefault(u_type), messageBoxCancelId(u_type) }) catch {
                // The guest thread blocks awaiting an answer that will never
                // arrive if the prompt is dropped silently; name it here so
                // an operator sees why the run hung instead of proceeded.
                log.err("WebUI: message_box frame did not fit its buffer (text {d} bytes, title {d} bytes); returning the default button without asking", .{ text.len, title.len });
                return messageBoxDefault(u_type);
            };
            // Reset BEFORE publishing, as TrackPopupMenu does: a result stored
            // by a backend thread is only valid after this point.
            message_box_chosen.store(false, .release);
            cacheReplace(&active_message_box, json);
            web_ui.pushMessage(json);
            while (!message_box_chosen.load(.acquire)) {
                runtime.pauseOrAdvance(10 * std.time.ns_per_ms);
            }
            const answer = message_box_result.load(.acquire);
            cacheClear(&active_message_box);
            return answer;
        },
    }
}

/// Send dialog controls to be rendered in-place in the game container (not as a modal popup).
/// The JSON is a custom_dialog-format object but sent with type "show_controls".
pub fn showControls(json: []const u8) void {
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

    cacheReplace(&last_controls_json, buf.items);

    switch (active_backend) {
        .web_ui => web_ui.pushMessage(buf.items),
        .fltk => fltk_ui.showControls(buf.items),
        .none, .browser_wasm => {},
    }
}

/// Add a single child control to the in-place controls container.
pub fn addControl(class: []const u8, hwnd_id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, text: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var escaped: [512]u8 = undefined;
            const esc_len = jsonEscape(text, &escaped);
            var esc_class: [512]u8 = undefined;
            const class_len = jsonEscape(class, &esc_class);
            var buf: [2048]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"add_control\",\"class\":\"{s}\",\"id\":{d},\"x\":{d},\"y\":{d},\"cx\":{d},\"cy\":{d},\"style\":{d},\"text\":\"{s}\"}}",
                .{ esc_class[0..class_len], hwnd_id, x, y, w, h, style, escaped[0..esc_len] },
            ) catch return;
            web_ui.pushMessage(json);
            // Cache for reconnect: like resolution/title, controls created before
            // a client connects would otherwise never reach the browser.
            cacheControlUpdate(json);
        },
        .fltk => fltk_ui.addControl(class, hwnd_id, x, y, w, h, style, text),
        .none, .browser_wasm => {},
    }
}

/// Update the text of an existing control by its dialog item ID.
pub fn updateControlText(nIDDlgItem: i32, text: []const u8) void {
    var escaped: [512]u8 = undefined;
    const esc_len = jsonEscape(text, &escaped);
    var buf: [1024]u8 = undefined;
    const json = std.mem.print(&buf, "{{\"type\":\"update_control_text\",\"id\":{d},\"text\":\"{s}\"}}", .{ nIDDlgItem, escaped[0..esc_len] }) catch return;
    // Cache for replay on reconnect (only when the renderer allocator is live —
    // console apps keep backend .none and never call init()).
    cacheControlUpdate(json);

    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.updateControlText(nIDDlgItem, text),
        .none, .browser_wasm => {},
    }
}

/// Update the value (position) of a control, e.g. progress-bar fill.
/// Sets the background color of a control (from WM_CTLCOLOR). Color is
/// 0x00RRGGBB; 0xFFFFFFFF means "use the default".
pub fn updateControlColor(nIDDlgItem: i32, color: u32) void {
    if (color == 0xFFFFFFFF) return;
    switch (active_backend) {
        .web_ui => {
            var buf: [256]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_control_color\",\"id\":{d},\"color\":{d}}}", .{ nIDDlgItem, color }) catch return;
            cacheControlUpdate(json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setControlColor(nIDDlgItem, color),
        .none, .browser_wasm => {},
    }
}

/// Opens the host color chooser dialog (ChooseColor). The request is cached
/// for reconnect replay until answered; closeColorDialog drops that cache.
pub fn openColorDialog(initial: u32) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"show_color_dialog\",\"initial\":{d}}}", .{initial}) catch return;
            cacheReplace(&last_color_dialog_json, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.openColorDialog(initial),
        .none, .browser_wasm => {},
    }
}

/// Drops the color-dialog replay cache, so a reconnecting client is not
/// handed a chooser the guest already answered. Every sibling dialog clears
/// its cache on close (active_dialog, active_find_dialog, the typed message
/// box); the color field was the one left behind, and replaying it after
/// ChooseColor returned stranded the user behind a second, unanswered
/// chooser whose OK/Cancel answers nobody is waiting for.
pub fn closeColorDialog() void {
    cacheClear(&last_color_dialog_json);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage("{\"type\":\"close_dialog\"}"),
        .fltk => fltk_ui.closeDialog(),
        .none, .browser_wasm => {},
    }
}

/// Pushes the item list of a listbox control to the backend. `items` is a
/// newline-joined string (one item per line).
pub fn setControlItems(nIDDlgItem: i32, items: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            // JSON-escape and send as an array of strings.
            var esc: [8192]u8 = undefined;
            const esc_len = jsonEscape(items, &esc);
            warnIfEscapeTruncated("listbox items", items.len, esc_len, esc.len);
            var buf: [16384]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_listbox_items\",\"id\":{d},\"items\":\"{s}\"}}", .{ nIDDlgItem, esc[0..esc_len] }) catch {
                log.warn("WebUI: set_listbox_items frame did not fit its buffer (id {d}, items {d} bytes); listbox update dropped", .{ nIDDlgItem, items.len });
                return;
            };
            cacheControlUpdate(json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setListboxItems(nIDDlgItem, items),
        .none, .browser_wasm => {},
    }
}

/// Updates the checked state of a checkbox/radio button control.
pub fn updateControlChecked(nIDDlgItem: i32, checked: bool) void {
    var buf: [256]u8 = undefined;
    const json = std.mem.print(&buf, "{{\"type\":\"set_control_checked\",\"id\":{d},\"checked\":{}}}", .{ nIDDlgItem, checked }) catch return;
    cacheControlUpdate(json);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.updateControlChecked(nIDDlgItem, checked),
        .none, .browser_wasm => {},
    }
}

pub fn updateControlValue(nIDDlgItem: i32, value: i32) void {
    var buf: [256]u8 = undefined;
    const json = std.mem.print(&buf, "{{\"type\":\"update_control_value\",\"id\":{d},\"value\":{d}}}", .{ nIDDlgItem, value }) catch return;
    cacheControlUpdate(json);

    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.updateControlValue(nIDDlgItem, value),
        .none, .browser_wasm => {},
    }
}

/// Update the range (min/max) of a control, e.g. progress-bar bounds.
pub fn updateControlRange(nIDDlgItem: i32, min: i32, max: i32) void {
    var buf: [256]u8 = undefined;
    const json = std.mem.print(&buf, "{{\"type\":\"update_control_range\",\"id\":{d},\"min\":{d},\"max\":{d}}}", .{ nIDDlgItem, min, max }) catch return;
    cacheControlUpdate(json);

    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => fltk_ui.updateControlRange(nIDDlgItem, min, max),
        .none, .browser_wasm => {},
    }
}

/// Opens a file selection dialog.
pub fn openFileDialog(filters: ?[]const u8, is_save: bool) void {
    switch (active_backend) {
        .web_ui => {
            var files_json: std.ArrayList(u8) = .empty;
            defer files_json.deinit(g_allocator);

            if (buildFileDialog(&files_json, filters, is_save)) |ok| {
                if (!ok) return;
            } else |e| {
                log.err("open file dialog: JSON build failed ({t}); dialog not sent", .{e});
                return;
            }
            cacheReplace(&active_dialog, files_json.items);
            web_ui.pushMessage(files_json.items);
        },
        .fltk => fltk_ui.openFileDialog(filters, is_save),
        .none, .browser_wasm => {},
    }
}

/// List directory contents and send as a directory_listing message.
/// Called by web_ui when the client sends a browse_directory request.
pub fn listDirectory(path: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var json: std.ArrayList(u8) = .empty;
            defer json.deinit(g_allocator);

            if (buildDirectoryListing(&json, path)) |ok| {
                if (!ok) return;
            } else |e| {
                log.err("directory listing for '{s}': JSON build failed ({t}); listing not sent", .{ path, e });
                return;
            }
            web_ui.pushMessage(json.items);
        },
        .fltk => {},
        .none, .browser_wasm => {},
    }
}

fn buildFileDialog(json: *std.ArrayList(u8), filters: ?[]const u8, is_save: bool) !bool {
    try json.appendSlice(g_allocator, "{\"type\":\"open_file_dialog\"");
    if (is_save) try json.appendSlice(g_allocator, ",\"mode\":\"save\"");
    if (!try appendDirectoryListing(json, "Desktop")) return false;
    if (filters) |f| {
        try json.appendSlice(g_allocator, ",\"filters\":");
        try json.appendSlice(g_allocator, f);
    }
    try json.appendSlice(g_allocator, ",\"path\":\"Desktop\"}");
    return true;
}

fn buildDirectoryListing(json: *std.ArrayList(u8), path: []const u8) !bool {
    try json.appendSlice(g_allocator, "{\"type\":\"directory_listing\"");
    // The client controls this string, so it must be escaped: an unescaped
    // quote or newline would let a request corrupt the JSON broadcast to
    // every client.
    try json.appendSlice(g_allocator, ",\"path\":\"");
    try jsonEscapeAppend(json, path);
    try json.appendSlice(g_allocator, "\"");
    if (!try appendDirectoryListing(json, path)) return false;
    try json.appendSlice(g_allocator, "}");
    return true;
}

/// Helper: append ",\"folders\":[...],\"files\":[...]" to a JSON builder
/// by iterating the given path relative to cwd. false means a directory was
/// opened and then could not be closed, so the caller must not send a
/// message that was built while a handle leaked.
fn appendDirectoryListing(json: *std.ArrayList(u8), path: []const u8) !bool {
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

    // One pass over the directory, buffering the escaped names per kind:
    // folders must precede files in the JSON, but a single readdir yields
    // them interleaved, and re-opening to re-scan (the previous shape)
    // doubled the syscalls and raced directory changes between passes.
    var folders_buf: std.ArrayList(u8) = .empty;
    defer folders_buf.deinit(g_allocator);
    var files_buf: std.ArrayList(u8) = .empty;
    defer files_buf.deinit(g_allocator);
    // readdir order is host filesystem order: buffer names per kind and
    // sort, so the listing replays byte-for-byte.
    var folder_names: std.ArrayList([]u8) = .empty;
    defer {
        for (folder_names.items) |n| g_allocator.free(n);
        folder_names.deinit(g_allocator);
    }
    var file_names: std.ArrayList([]u8) = .empty;
    defer {
        for (file_names.items) |n| g_allocator.free(n);
        file_names.deinit(g_allocator);
    }
    if (dir) |*d| {
        defer d.close(runtime.io());
        var it = d.iterate();
        while (try nextEntry(&it, host_path)) |entry| {
            const is_dir = entry.kind == .directory;
            if (!is_dir and entry.kind != .file) continue;
            const list = if (is_dir) &folder_names else &file_names;
            try list.append(g_allocator, try g_allocator.dupe(u8, entry.name));
        }
    }
    const byName = struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan;
    std.mem.sort([]u8, folder_names.items, {}, byName);
    std.mem.sort([]u8, file_names.items, {}, byName);
    for (folder_names.items, 0..) |name, idx| {
        if (idx > 0) try folders_buf.appendSlice(g_allocator, ",");
        try folders_buf.appendSlice(g_allocator, "\"");
        try jsonEscapeAppend(&folders_buf, name);
        try folders_buf.appendSlice(g_allocator, "\"");
    }
    for (file_names.items, 0..) |name, idx| {
        if (idx > 0) try files_buf.appendSlice(g_allocator, ",");
        try files_buf.appendSlice(g_allocator, "\"");
        try jsonEscapeAppend(&files_buf, name);
        try files_buf.appendSlice(g_allocator, "\"");
    }

    try json.appendSlice(g_allocator, ",\"folders\":[");
    try json.appendSlice(g_allocator, folders_buf.items);
    try json.appendSlice(g_allocator, "],\"files\":[");
    try json.appendSlice(g_allocator, files_buf.items);
    try json.appendSlice(g_allocator, "]");
    return true;
}

fn nextEntry(it: *std.Io.Dir.Iterator, host_path: []const u8) std.Io.Dir.Iterator.Error!?std.Io.Dir.Entry {
    return it.next(runtime.io()) catch |e| {
        log.err("directory listing for '{s}': reading an entry failed ({t}); listing stopped", .{ host_path, e });
        return e;
    };
}

/// Append a string to the JSON builder, escaping special JSON characters.
pub fn jsonEscapeAppend(json: *std.ArrayList(u8), s: []const u8) error{OutOfMemory}!void {
    return json_escape_mod.jsonEscapeAppend(g_allocator, json, s);
}

/// Callback for when a font is chosen in the font dialog.
pub var on_font_chosen: ?*const fn ([]const u8, i32, bool, bool) void = null;

/// Callback for when a print dialog is confirmed: (from_page, to_page, copies).
pub var on_print_chosen: ?*const fn (i32, i32, i32) void = null;

/// Callback for when a page-setup dialog is confirmed:
/// (left, top, right, bottom, paper_w, paper_h, orientation) — margins and
/// paper size in the dialog's units; orientation 0 = portrait, 1 = landscape.
pub var on_page_setup_chosen: ?*const fn (i32, i32, i32, i32, i32, i32, i32) void = null;

/// Opens a font selection dialog.
pub fn openFontDialog(face_name: []const u8, point_size: i32, bold: bool, italic: bool) void {
    switch (active_backend) {
        .web_ui => {
            var esc_face: [512]u8 = undefined;
            const f_len = jsonEscape(face_name, &esc_face);
            var buf: [1024]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"open_font_dialog\",\"face\":\"{s}\",\"size\":{d},\"bold\":{},\"italic\":{}}}",
                .{ esc_face[0..f_len], point_size, bold, italic },
            ) catch return;
            cacheReplace(&active_dialog, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.openFontDialog(face_name, point_size, bold, italic),
        .none, .browser_wasm => {},
    }
}

/// Opens a host print dialog (PrintDlg) with the caller's page range + copies.
pub fn openPrintDialog(from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [256]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"show_print_dialog\",\"from\":{d},\"to\":{d},\"min\":{d},\"max\":{d},\"copies\":{d}}}",
                .{ from_page, to_page, min_page, max_page, copies },
            ) catch return;
            cacheReplace(&active_dialog, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.openPrintDialog(from_page, to_page, min_page, max_page, copies),
        .none, .browser_wasm => {},
    }
}

/// Opens a modeless Find/Replace dialog (FindTextA / ReplaceTextA).
pub fn openFindDialog(find_text: []const u8, replace_text: []const u8, is_replace: bool) void {
    switch (active_backend) {
        .web_ui => {
            var esc_find: [512]u8 = undefined;
            const f_len = jsonEscape(find_text, &esc_find);
            var esc_repl: [512]u8 = undefined;
            const r_len = jsonEscape(replace_text, &esc_repl);
            var buf: [1536]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"open_find_dialog\",\"mode\":\"{s}\",\"findText\":\"{s}\",\"replaceText\":\"{s}\"}}",
                .{ if (is_replace) "replace" else "find", esc_find[0..f_len], esc_repl[0..r_len] },
            ) catch return;
            cacheReplace(&active_find_dialog, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.openFindDialog(find_text, replace_text, is_replace),
        .none, .browser_wasm => {},
    }
}

/// Opens a host page-setup dialog (PageSetupDlg). Margins/paper in the
/// caller's units (thousandths of an inch by default); orientation 0 =
/// portrait, 1 = landscape.
pub fn openPageSetupDialog(left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units_label: []const u8) void {
    switch (active_backend) {
        .web_ui => {
            var esc_label: [64]u8 = undefined;
            const l_len = jsonEscape(units_label, &esc_label);
            var buf: [512]u8 = undefined;
            const json = std.mem.print(
                &buf,
                "{{\"type\":\"show_page_setup_dialog\",\"left\":{d},\"top\":{d},\"right\":{d},\"bottom\":{d},\"paperW\":{d},\"paperH\":{d},\"orientation\":{d},\"units\":\"{s}\"}}",
                .{ left, top, right, bottom, paper_w, paper_h, orientation, esc_label[0..l_len] },
            ) catch return;
            cacheReplace(&active_dialog, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.openPageSetupDialog(left, top, right, bottom, paper_w, paper_h, orientation, units_label),
        .none, .browser_wasm => {},
    }
}

/// Closes the modeless find dialog and drops its replay cache, so a
/// reconnecting client is not handed a find window the user closed.
/// The modal cache is left alone: the two can be open at once.
pub fn closeFindDialog() void {
    cacheClear(&active_find_dialog);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage("{\"type\":\"close_find_dialog\"}"),
        .fltk => fltk_ui.closeFindDialog(),
        .none, .browser_wasm => {},
    }
}

/// Closes the active dialog.
pub fn closeDialog() void {
    // Drop the cached dialog under the lock, then send outside it.
    // cache_mutex guards the cached_*_json fields and is a plain spinlock;
    // web_ui.pushMessage takes its own registry lock and then blocks on a
    // socket write, so sending while holding cache_mutex would stall every
    // other cache writer (the guest thread) behind one slow client.
    cacheClear(&active_dialog);
    switch (active_backend) {
        .web_ui => web_ui.pushMessage("{\"type\":\"close_dialog\"}"),
        .fltk => fltk_ui.closeDialog(),
        .none, .browser_wasm => {},
    }
}

// --- Input: Volume changed from UI ---

/// Callback for when the audio volume is changed via the UI.
pub var on_volume_change: ?*const fn (f32) void = null;

// --- Output: Audio ---

/// Sanitises a linear gain (0.0 to 1.0) for the audio backends: a NaN
/// compares false against every bound, so `clamp(NaN, 0, 1)` would report
/// full volume (100) to the web UI. Non-finite input is silence.
pub fn sanitiseLinearGain(linear: f32) f32 {
    if (!std.math.isFinite(linear)) return 0.0;
    return std.math.clamp(linear, 0.0, 1.0);
}

/// Sets the master audio volume (0.0 to 1.0).
pub fn setVolume(linear: f32) void {
    const clamped = sanitiseLinearGain(linear);
    switch (active_backend) {
        .web_ui => {
            // Round rather than truncate: a linear gain of 0.9998 is a
            // 100% volume setting, not 99%.
            const vol_int: u32 = @intFromFloat(@round(clamped * 100.0));
            var buf: [64]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"set_volume\",\"volume\":{d}}}", .{vol_int}) catch return;
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setVolume(clamped),
        .none, .browser_wasm => {},
    }
}

/// Sets the output audio format.
pub fn setAudioFormat(sample_rate: u32, channels: u16, bits_per_sample: u16) void {
    switch (active_backend) {
        .web_ui => {
            var buf: [128]u8 = undefined;
            const json = std.mem.print(&buf, "{{\"type\":\"audio_format\",\"sampleRate\":{d},\"channels\":{d},\"bitsPerSample\":{d}}}", .{ sample_rate, channels, bits_per_sample }) catch return;
            cacheReplace(&last_audio_format_json, json);
            web_ui.pushMessage(json);
        },
        .fltk => fltk_ui.setAudioFormat(sample_rate, channels, bits_per_sample),
        .browser_wasm => browser_ui.setAudioFormat(sample_rate, channels, bits_per_sample),
        .none => {},
    }
}

/// Pushes raw PCM audio data to the active backend for playback.
pub fn pushAudio(data: []const u8) void {
    switch (active_backend) {
        .web_ui => web_ui.pushAudio(data),
        .fltk => fltk_ui.pushAudio(data),
        .browser_wasm => browser_ui.pushAudio(data),
        .none => {},
    }
}

// --- Internal: raw message push (web_ui only, kept for web_ui.zig internal use) ---

/// Pushes a raw JSON message to the web UI backend.
pub fn pushMessage(json: []const u8) void {
    switch (active_backend) {
        .web_ui => web_ui.pushMessage(json),
        .fltk => {}, // FLTK uses typed dispatch, not JSON messages
        .none, .browser_wasm => {},
    }
}

// --- Desktop Icons ---

/// Cached JSON representation of desktop icons.
pub var desktop_icons_json: ?[]const u8 = null;

/// Scans the Desktop directory and sends icon metadata to the web UI.
pub fn sendDesktopIcons() void {
    if (active_backend != .web_ui) return;

    const json = desktop_icons.build(g_allocator) catch |e| {
        log.err("desktop icons: listing drive_c/Desktop failed ({t}); icons not sent", .{e});
        return;
    };
    defer g_allocator.free(json);

    cacheReplace(&desktop_icons_json, json);
    web_ui.pushMessage(json);
}

test "closeDialog frees the dialog it drops from the cache" {
    const saved_allocator = g_allocator;
    const saved_backend = active_backend;
    const saved_dialog = active_dialog;
    defer {
        g_allocator = saved_allocator;
        active_backend = saved_backend;
        active_dialog = saved_dialog;
    }
    g_allocator = std.testing.allocator;
    active_backend = .none;
    active_dialog = null;

    // Open, close, open again. Each close used to null the field without
    // freeing the copy cacheReplace owned, and the next open had nothing left
    // to free, so a guest that cycled dialogs leaked one string per cycle.
    var cycle: usize = 0;
    while (cycle < 3) : (cycle += 1) {
        cacheReplace(&active_dialog, "{\"type\":\"show_dialog\"}");
        try std.testing.expect(active_dialog != null);
        closeDialog();
        try std.testing.expect(active_dialog == null);
    }
}

test "closeFindDialog drops only the find cache, not a modal behind it" {
    const saved_allocator = g_allocator;
    const saved_backend = active_backend;
    const saved_dialog = active_dialog;
    const saved_find = active_find_dialog;
    defer {
        g_allocator = saved_allocator;
        active_backend = saved_backend;
        active_dialog = saved_dialog;
        active_find_dialog = saved_find;
    }
    g_allocator = std.testing.allocator;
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

test "fillBtnface covers every whole pixel and stops at a partial tail" {
    const saved = global_framebuf;
    defer global_framebuf = saved;
    // 3002 bytes is 750 whole pixels plus a 2-byte tail, and it is past the
    // point where the doubling copy has to take a partial final block, so it
    // exercises both the fill and the round-down.
    global_framebuf = try std.testing.allocator.alloc(u8, 3002);
    defer std.testing.allocator.free(global_framebuf);
    @memset(global_framebuf, 0);

    fillBtnface(3002);
    for (global_framebuf[0..3000], 0..) |byte, i| {
        try std.testing.expectEqual(btnface_pixel[i % 4], byte);
    }
    for (global_framebuf[3000..3002]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    // A length below one pixel writes nothing at all.
    @memset(global_framebuf, 0);
    fillBtnface(3);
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
    // The property callers depend on is that the escaped bytes parse back out
    // of a JSON string as the original text: guest window titles, menu items,
    // and dialog text are all embedded this way, and an unescaped quote is a
    // frame the client cannot parse. CR is the documented exception, dropped
    // so a Windows CRLF reaches the client as LF.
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
        const len = jsonEscape(case.text, &buf);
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
    const len = jsonEscape(text, &buf);
    const escaped = buf[0..len];
    _ = try std.unicode.Utf8View.init(escaped);
    var frame_buf: [128]u8 = undefined;
    const frame = try std.mem.print(&frame_buf, "{{\"message\":\"{s}\"}}", .{escaped});
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("caf\u{FFFD} \u{FFFD}\u{FFFD}( ok \u{00E9}", parsed.value.object.get("message").?.string);
    // The append form follows the same rule.
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    const saved = g_allocator;
    defer g_allocator = saved;
    g_allocator = std.testing.allocator;
    try jsonEscapeAppend(&list, text);
    try std.testing.expectEqualStrings(escaped, list.items);
}

test "jsonEscape never writes past the buffer or half an escape" {
    // Callers size the buffer for the worst case, but a short one must stop
    // at a character boundary: a truncated \u00XX leaves the client reading a
    // backslash escape that was never finished.
    const text = "a\"b\\c\nd\x01e";
    var full: [text.len * 6]u8 = undefined;
    const full_len = jsonEscape(text, &full);
    for (0..full_len + 1) |out_len| {
        var buf: [text.len * 6]u8 = @splat(0xAA);
        const len = jsonEscape(text, buf[0..out_len]);
        try std.testing.expect(len <= out_len);
        // Whatever survived has to be a prefix of the untruncated escape, so
        // it never ends mid-escape.
        try std.testing.expectEqualStrings(full[0..len], buf[0..len]);
    }
}

test "appendEscapesMatch" {
    const sample = "line\none\ttab";
    var out: [128]u8 = undefined;
    const n = jsonEscape(sample, &out);
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    const saved = g_allocator;
    defer g_allocator = saved;
    g_allocator = std.testing.allocator;
    try jsonEscapeAppend(&list, sample);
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
    // through to the default (which the old OK-only fallback returned).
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

test "closeColorDialog drops the color replay cache" {
    const saved_allocator = g_allocator;
    const saved_backend = active_backend;
    const saved_color = last_color_dialog_json;
    defer {
        g_allocator = saved_allocator;
        active_backend = saved_backend;
        last_color_dialog_json = saved_color;
    }
    g_allocator = std.testing.allocator;
    active_backend = .none;
    last_color_dialog_json = null;

    // Reconnecting after ChooseColor returned used to replay the answered
    // chooser, stranding the user behind a dialog nobody waits on.
    cacheReplace(&last_color_dialog_json, "{\"type\":\"show_color_dialog\"}");
    try std.testing.expect(last_color_dialog_json != null);
    closeColorDialog();
    try std.testing.expect(last_color_dialog_json == null);
}
