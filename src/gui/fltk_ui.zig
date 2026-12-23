//! FLTK Backend
//!
//! This module bridges Zig to native FLTK via the C bridge in fltk_bridge.cpp.
//!
//! Threading model:
//!   - Linux: Main thread creates/shows the window before setupFS switches FS
//!     to the guest TEB, then spawns the FLTK thread (Fl::check() + drainQueue)
//!     and runs the guest.
//!   - macOS: Cocoa/AppKit requires all GUI event pumping on the main thread,
//!     so init() does not spawn an FLTK thread; main.zig runs the guest
//!     interpreter on a worker thread and calls runMainThreadLoop() on the main
//!     thread.
//!
//! The guest thread enqueues commands into a mutex-guarded ring buffer. No
//! Fl::awake() is called: host TLS is corrupted in the guest-thread signal
//! dispatch context (compat mode leaves FS = guest TEB), which crashed Xlib.
//! On Linux a raw eventfd write, which needs no TLS, ends the event loop's
//! Fl::wait instead; the macOS loop polls every 1ms.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");
const runtime = @import("../runtime.zig");
const log = @import("../log.zig");
const renderer = @import("renderer.zig");
const text_utils = @import("../text_utils.zig");
const constants = @import("../win32/constants.zig");
const build_options = @import("build_options");

/// Conditionally import the C bridge — only available when -Dfltk=true
const c = if (build_options.use_fltk) @import("fltk_bridge") else struct {};

var g_allocator: std.mem.Allocator = undefined;

/// Eventfd the FLTK thread watches from Fl::wait, or -1 when there is none:
/// macOS, before init, or a failed eventfd call (the loop then polls every
/// 1ms). Written once by init, before the guest runs.
var wake_fd: i32 = -1;

// --- Command queue (worker → FLTK thread) ---

const Command = union(enum) {
    set_title: []const u8,
    set_framebuf: struct { w: u32, h: u32 },
    resize_window: struct { x: i32, y: i32, w: i32, h: i32 },
    set_menu: []const u8,
    show_message_box: struct { title: []const u8, text: []const u8 },
    show_message_box_typed: struct { title: []const u8, text: []const u8, u_type: u32 },
    set_resolution: struct { w: u32, h: u32 },
    redraw,
    add_control: struct { class: []const u8, id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, text: []const u8 },
    update_control_text: struct { id: i32, text: []const u8 },
    update_control_value: struct { id: i32, value: i32 },
    update_control_range: struct { id: i32, min: i32, max: i32 },
    update_control_checked: struct { id: i32, checked: bool },
    set_listbox_items: struct { id: i32, items: []const u8 },
    set_control_color: struct { id: i32, color: u32 },
    open_color_dialog: u32,
    show_context_menu: struct { x: i32, y: i32, json: []const u8 },
    show_dialog: []const u8,
    show_controls: []const u8,
    close_dialog,
    close_find_dialog,
    set_clipboard: []const u8,
    set_icon: []const u8,
    open_file_dialog: struct { filters: []const u8, is_save: bool },
    open_font_dialog: struct { face: []const u8, size: i32, bold: bool, italic: bool },
    open_print_dialog: struct { from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32 },
    open_find_dialog: struct { find_text: []const u8, replace_text: []const u8, is_replace: bool },
    open_page_setup_dialog: struct { left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units: []const u8 },
    edit_show: struct { multiline: bool },
    edit_resize: struct { x: i32, y: i32, w: i32, h: i32 },
    edit_set_text: []const u8,
    edit_set_sel: struct { start: i32, end: i32 },
    edit_replace_sel: []const u8,
    edit_undo,
    edit_scroll_caret,
    edit_set_font: struct { face: []const u8, size: i32, bold: bool, italic: bool },
    statusbar_set_parts: usize,
    statusbar_set_text: struct { part: usize, text: []const u8 },
};

const QUEUE_SIZE = 256;
var cmd_queue: [QUEUE_SIZE]Command = undefined;
var cmd_write: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var cmd_read: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var queue_mutex: runtime.Mutex = .{};

/// Frees the heap strings owned by a command's payload. Callers enqueue
/// `g_allocator.dupe`d slices; once the command has been delivered (or is
/// dropped because the queue is full) nobody references them again — the FLTK
/// bridge copies every string it keeps. Every `[]const u8` in a payload is
/// owned, so the type alone says what to free.
fn freeCommandPayload(cmd: *const Command) void {
    switch (cmd.*) {
        inline else => |payload| {
            const Payload = @TypeOf(payload);
            if (Payload == []const u8) {
                g_allocator.free(payload);
            } else if (@typeInfo(Payload) == .@"struct") {
                inline for (comptime std.meta.fieldNames(Payload)) |name| {
                    if (@FieldType(Payload, name) == []const u8) g_allocator.free(@field(payload, name));
                }
            }
        },
    }
}

/// Drops at the full command queue, counted so the warn below can stay
/// rare: under load the guest issues commands faster than the FLTK thread
/// drains them, and one record per drop would flood the log with the very
/// overload it reports. The payload is still freed on every drop.
var queue_drop_count: usize = 0;

fn enqueue(cmd: Command) void {
    queue_mutex.lock();
    defer queue_mutex.unlock();
    const w = cmd_write.load(.acquire);
    const next = (w + 1) % QUEUE_SIZE;
    if (next == cmd_read.load(.acquire)) {
        // Queue full — drop command (and its payload, or it would leak).
        freeCommandPayload(&cmd);
        queue_drop_count +%= 1;
        if (queue_drop_count == 1 or queue_drop_count % 1024 == 0) {
            log.warn("fltk: command queue full, command dropped (total drops={d})", .{queue_drop_count});
        }
        return;
    }
    cmd_queue[w] = cmd;
    cmd_write.store(next, .release);

    // NOTE: no Fl::awake() here — it crashes when called from the guest thread
    // (host TLS is corrupted there because compat mode leaves FS pointing at
    // the guest TEB, and Fl::awake -> fl_open_display -> Xlib reads TLS).
    // The raw syscall touches no TLS and no errno. Only the command that makes
    // the queue non-empty needs it: drainQueue runs until the queue is empty.
    if (comptime builtin.os.tag == .linux) {
        if (wake_fd >= 0 and w == cmd_read.load(.acquire)) {
            const one: u64 = 1;
            _ = std.os.linux.write(wake_fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }
}

/// Enqueues a command whose whole payload is a copy of `text`: the caller's
/// buffer may be reused before the FLTK thread reads it.
fn enqueueCopy(comptime tag: std.meta.Tag(Command), comptime caller: []const u8, text: []const u8) void {
    const owned = g_allocator.dupe(u8, text) catch |e| {
        log.err("fltk: " ++ caller ++ " copy failed: {}", .{e});
        return;
    };
    enqueue(@unionInit(Command, @tagName(tag), owned));
}

fn drainQueue() void {
    while (true) {
        // Take the slot under `queue_mutex` (the same lock every enqueue
        // holds while writing `cmd_queue[w]` and publishing via
        // `cmd_write`), and copy the command out before releasing it.
        // Advancing `cmd_read` without the lock let a concurrent enqueue
        // reuse the slot after the copy but while `processCommand` /
        // `freeCommandPayload` still read the local copy — safe — except
        // the slot copy itself raced the writer's store to the same slot
        // when the ring wrapped: the drain could copy a half-written
        // command (torn slice ptr/len) and free the new command's payload
        // while the guest thread still owned it. Holding the lock only for
        // the copy keeps process/free outside the critical section.
        queue_mutex.lock();
        const r = cmd_read.load(.acquire);
        const w = cmd_write.load(.acquire);
        if (r == w) {
            queue_mutex.unlock();
            break;
        }
        const cmd = cmd_queue[r];
        cmd_read.store((r + 1) % QUEUE_SIZE, .release);
        queue_mutex.unlock();

        if (build_options.use_fltk) {
            processCommand(cmd);
        }
        freeCommandPayload(&cmd);
    }
}

/// Copies `text` into `buf`, cut at a UTF-8 boundary to fit, as the C string
/// the bridge takes.
fn cString(buf: []u8, text: []const u8) [*:0]const u8 {
    _ = text_utils.copyCString(buf, text);
    return @ptrCast(buf.ptr);
}

fn processCommand(cmd: Command) void {
    if (!build_options.use_fltk) return;

    switch (cmd) {
        .set_title => |title| {
            var buf: [512]u8 = undefined;
            c.fltk_set_title(cString(&buf, title));
        },
        .set_framebuf => |fb| {
            const total = fb.w * fb.h * 4;
            if (total > 0 and total <= renderer.global_framebuf.len) {
                c.fltk_set_framebuf(
                    renderer.global_framebuf.ptr,
                    @intCast(fb.w),
                    @intCast(fb.h),
                );
            }
        },
        .resize_window => |r| {
            c.fltk_resize_window(r.x, r.y, r.w, r.h);
        },
        .set_menu => |json| {
            c.fltk_set_menu_json(json.ptr, @intCast(json.len));
        },
        .show_message_box => |mb| {
            var title_buf: [256]u8 = undefined;
            var text_buf: [2048]u8 = undefined;
            c.fltk_alert(cString(&title_buf, mb.title), cString(&text_buf, mb.text));
        },
        .show_message_box_typed => |mb| {
            var title_buf: [256]u8 = undefined;
            var text_buf: [2048]u8 = undefined;
            const buttons = renderer.messageBoxButtons(mb.u_type);
            var bufs: [3][32]u8 = undefined;
            var labels: [3][*:0]const u8 = .{ "", "", "" };
            var cancel_index: c_int = 0;
            for (buttons, 0..) |b, i| {
                if (i < 3) {
                    _ = text_utils.copyCString(&bufs[i], b.label);
                    labels[i] = @ptrCast(&bufs[i]);
                }
                if (b.id == renderer.messageBoxCancelId(mb.u_type)) cancel_index = @intCast(i);
            }
            const chosen = c.fltk_message_box(cString(&title_buf, mb.title), cString(&text_buf, mb.text), labels[0], labels[1], labels[2], cancel_index);
            const idx: usize = if (chosen < 0 or chosen >= buttons.len) 0 else @intCast(chosen);
            renderer.message_box_result.store(buttons[idx].id, .release);
            renderer.message_box_chosen.store(true, .release);
        },
        .set_resolution => |res| {
            // Resolution change — update canvas size
            c.fltk_resize_window(0, 0, @intCast(res.w), @intCast(res.h));
        },
        .redraw => {
            c.fltk_redraw();
        },
        .add_control => |ac| {
            var cls: [64]u8 = undefined;
            var text: [512]u8 = undefined;
            c.fltk_add_control(cString(&cls, ac.class), @intCast(ac.id), ac.x, ac.y, ac.w, ac.h, ac.style, cString(&text, ac.text));
        },
        .update_control_text => |ut| {
            var text: [512]u8 = undefined;
            c.fltk_update_control_text(ut.id, cString(&text, ut.text));
        },
        .update_control_value => |uv| {
            c.fltk_update_control_value(uv.id, uv.value);
        },
        .update_control_range => |ur| {
            c.fltk_update_control_range(ur.id, ur.min, ur.max);
        },
        .update_control_checked => |uc| {
            c.fltk_set_control_checked(uc.id, @intFromBool(uc.checked));
        },
        .set_listbox_items => |sl| {
            c.fltk_set_listbox_items(sl.id, @ptrCast(sl.items.ptr));
        },
        .set_control_color => |sc| {
            c.fltk_set_control_color(sc.id, sc.color);
        },
        .open_color_dialog => |oc| {
            c.fltk_open_color_dialog(oc);
        },
        .show_context_menu => |cm| {
            var buf: [4096]u8 = undefined;
            const n = text_utils.copyCString(&buf, cm.json);
            c.fltk_show_context_menu(cm.x, cm.y, &buf, @intCast(n));
        },
        .show_dialog => |json| processDialogJson(json),
        .show_controls => |json| processControlsJson(json),
        .close_dialog => c.fltk_close_dialog(),
        .close_find_dialog => c.fltk_close_find_dialog(),
        .set_clipboard => |text| {
            var buf: [4096]u8 = undefined;
            c.fltk_set_clipboard(cString(&buf, text));
        },
        .set_icon => |json| processIconJson(json),
        .open_file_dialog => |fd| {
            var buf: [512]u8 = undefined;
            c.fltk_open_file_dialog(cString(&buf, fd.filters), @intFromBool(fd.is_save));
        },
        .open_font_dialog => |ff| {
            var buf: [64]u8 = undefined;
            c.fltk_open_font_dialog(cString(&buf, ff.face), ff.size, @intFromBool(ff.bold), @intFromBool(ff.italic));
        },
        .open_print_dialog => |pd| c.fltk_open_print_dialog(pd.from_page, pd.to_page, pd.min_page, pd.max_page, pd.copies),
        .open_find_dialog => |fd| {
            var fbuf: [512]u8 = undefined;
            var rbuf: [512]u8 = undefined;
            c.fltk_open_find_dialog(cString(&fbuf, fd.find_text), cString(&rbuf, fd.replace_text), @intFromBool(fd.is_replace));
        },
        .open_page_setup_dialog => |ps| {
            var ubuf: [128]u8 = undefined;
            c.fltk_open_page_setup_dialog(ps.left, ps.top, ps.right, ps.bottom, ps.paper_w, ps.paper_h, ps.orientation, cString(&ubuf, ps.units));
        },
        .edit_show => |es| c.fltk_edit_show(@intFromBool(es.multiline)),
        .edit_resize => |er| c.fltk_edit_resize(er.x, er.y, er.w, er.h),
        .edit_set_text => |t| {
            var buf: [4096]u8 = undefined;
            c.fltk_edit_set_text(cString(&buf, t));
        },
        .edit_set_sel => |es| c.fltk_edit_set_sel(es.start, es.end),
        .edit_replace_sel => |t| {
            var buf: [4096]u8 = undefined;
            c.fltk_edit_replace_sel(cString(&buf, t));
        },
        .edit_undo => c.fltk_edit_undo(),
        .edit_scroll_caret => c.fltk_edit_scroll_caret(),
        .edit_set_font => |ef| {
            var buf: [256]u8 = undefined;
            c.fltk_edit_set_font(cString(&buf, ef.face), ef.size, @intFromBool(ef.bold), @intFromBool(ef.italic));
        },
        .statusbar_set_parts => |count| c.fltk_statusbar_set_parts(@intCast(count)),
        .statusbar_set_text => |st| {
            var buf: [512]u8 = undefined;
            c.fltk_statusbar_set_text(@intCast(st.part), cString(&buf, st.text));
        },
    }
}

/// Parses one JSON record into its root object, or null when there is nothing
/// to apply. A record that does not parse is a producer/consumer mismatch, not
/// a guest choice: name the drop so it is distinguishable from the guest not
/// having asked for anything.
fn parseRecord(comptime kind: []const u8, json: []const u8) ?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, g_allocator, json, .{}) catch |e| {
        log.warn("fltk: " ++ kind ++ " record dropped, parse failed: {} (len={d})", .{ e, json.len });
        return null;
    };
    if (parsed.value == .object) return parsed;
    parsed.deinit();
    return null;
}

/// The integer at `key`, or `default` when it is absent, not an integer, or
/// out of range for `T`.
fn jsonInt(comptime T: type, object: std.json.ObjectMap, key: []const u8, default: T) T {
    const value = object.get(key) orelse return default;
    return if (value == .integer) std.math.cast(T, value.integer) orelse default else default;
}

/// The string at `key`, or "" when it is absent or not a string.
fn jsonString(object: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = object.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// The `items` array, or an empty slice when it is absent or not an array.
fn jsonItems(object: std.json.ObjectMap) []const std.json.Value {
    const value = object.get("items") orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

/// Dialog items built from one custom_dialog record; the rest are dropped.
const max_dialog_items = 64;

/// Parse a custom_dialog JSON and build the FLTK modal dialog.
fn processDialogJson(json: []const u8) void {
    const parsed = parseRecord("custom_dialog", json) orelse return;
    defer parsed.deinit();
    const root = parsed.value.object;

    var title: [256]u8 = undefined;
    c.fltk_show_dialog(cString(&title, jsonString(root, "title")), jsonInt(i32, root, "cx", 200), jsonInt(i32, root, "cy", 120));
    var item_count: usize = 0;
    for (jsonItems(root)) |item| {
        if (item != .object) continue;
        if (item_count == max_dialog_items) break;
        item_count += 1;
        const o = item.object;
        var class: [32]u8 = undefined;
        var text: [256]u8 = undefined;
        c.fltk_add_dialog_item(
            cString(&class, jsonString(o, "class")),
            jsonInt(i32, o, "id", 0),
            jsonInt(i32, o, "x", 0),
            jsonInt(i32, o, "y", 0),
            jsonInt(i32, o, "cx", 10),
            jsonInt(i32, o, "cy", 10),
            cString(&text, jsonString(o, "text")),
            jsonInt(u32, o, "style", 0),
        );
    }
    c.fltk_finish_dialog();
}

/// Parse a show_controls JSON and place the controls into the main window.
fn processControlsJson(json: []const u8) void {
    const parsed = parseRecord("show_controls", json) orelse return;
    defer parsed.deinit();
    for (jsonItems(parsed.value.object)) |item| {
        if (item != .object) continue;
        const o = item.object;
        var class: [64]u8 = undefined;
        var text: [512]u8 = undefined;
        c.fltk_add_control(
            cString(&class, jsonString(o, "class")),
            jsonInt(i32, o, "id", 0),
            jsonInt(i32, o, "x", 0),
            jsonInt(i32, o, "y", 0),
            jsonInt(i32, o, "cx", 40),
            jsonInt(i32, o, "cy", 14),
            jsonInt(u32, o, "style", 0),
            cString(&text, jsonString(o, "text")),
        );
    }
}

/// Parse a set_icon JSON {"type":"set_icon","base64":"..."} and apply it.
fn processIconJson(json: []const u8) void {
    const parsed = parseRecord("set_icon", json) orelse return;
    defer parsed.deinit();
    const b64 = parsed.value.object.get("base64") orelse return;
    if (b64 != .string) return;

    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64.string) catch |e| {
        log.warn("fltk: set_icon record dropped, base64 sizing failed: {} (len={d})", .{ e, b64.string.len });
        return;
    };
    const max_icon_bytes = @import("../loader/icon_parser.zig").max_icon_bytes;
    if (dec_len > max_icon_bytes) {
        log.warn("fltk: set_icon record dropped, decoded size {d} exceeds the {d}-byte icon limit", .{ dec_len, max_icon_bytes });
        return;
    }
    var dec_buf: [max_icon_bytes]u8 = undefined;
    std.base64.standard.Decoder.decode(dec_buf[0..dec_len], b64.string) catch |e| {
        log.warn("fltk: set_icon record dropped, base64 decode failed: {} (len={d})", .{ e, b64.string.len });
        return;
    };
    c.fltk_set_icon(&dec_buf, @intCast(dec_len));
}

// --- Event callback from FLTK → renderer ---

fn eventCallback(event_type: c_int, param1: c_int, param2: c_int) callconv(.c) void {
    if (!build_options.use_fltk) return;

    switch (event_type) {
        c.FLTK_EVT_KEY_DOWN, c.FLTK_EVT_KEY_UP => {
            const is_down = event_type == c.FLTK_EVT_KEY_DOWN;
            const vk: usize = @intCast(param1);
            if (renderer.on_key_event) |cb| cb(vk, is_down);
            if (vk < renderer.keyboard_state.len) {
                // This callback runs on the FLTK thread while the guest thread
                // reads the table under input_mutex, so the write takes the
                // same lock: an unsynchronized byte here is a half-updated
                // table for GetKeyboardState and the shift lookup in
                // charFromVk.
                renderer.input_mutex.lock();
                renderer.keyboard_state[vk] = if (is_down) 0x80 else 0;
                renderer.input_mutex.unlock();
            }
        },
        c.FLTK_EVT_CLOSE => {
            if (renderer.on_close) |cb| cb();
        },
        c.FLTK_EVT_RESIZE => {
            if (renderer.on_resize) |cb| cb(param1, param2, 0); // SIZE_RESTORED = 0
        },
        c.FLTK_EVT_LDOWN => mouseEvent(constants.WM_LBUTTONDOWN, param1, param2),
        c.FLTK_EVT_LUP => mouseEvent(constants.WM_LBUTTONUP, param1, param2),
        c.FLTK_EVT_RDOWN => mouseEvent(constants.WM_RBUTTONDOWN, param1, param2),
        c.FLTK_EVT_RUP => mouseEvent(constants.WM_RBUTTONUP, param1, param2),
        c.FLTK_EVT_MOVE => mouseEvent(constants.WM_MOUSEMOVE, param1, param2),
        c.FLTK_EVT_WHEEL => {
            if (renderer.on_wheel_event) |cb| cb(param1, 0, 0);
        },
        c.FLTK_EVT_COLOR_SEL => {
            // -1 is Cancel (the web color_selected twin routes it to
            // on_cancel_dialog): bitcasting it delivered white as a
            // chosen color, so a dismissed chooser silently picked
            // 0xFFFFFF. Key check, not a cast.
            if (param1 < 0) {
                if (renderer.on_cancel_dialog) |cb| cb();
            } else if (renderer.on_color_selected) |cb| {
                cb(@as(u32, @intCast(param1)));
            }
        },
        c.FLTK_EVT_MENU_CMD => {
            if (context_menu_open.load(.acquire)) {
                // A popup (TrackPopupMenu) is waiting — deliver the selection
                // the same way the web backend's context_menu_select does.
                // Result first: the guest only reads it after it observes
                // chosen==true via acquire.
                renderer.context_menu_result.store(@intCast(param1), .release);
                renderer.context_menu_chosen.store(true, .release);
                context_menu_open.store(false, .release);
            } else if (renderer.on_command) |cb| {
                cb(@intCast(param1));
            }
        },
        else => {},
    }
}

fn mouseEvent(msg: u32, x: c_int, y: c_int) void {
    if (renderer.on_mouse_event) |cb| cb(msg, x, y);
}

/// Called on the FLTK thread when the native file chooser closes.
fn fileCallback(path: [*c]const u8, cancelled: c_int) callconv(.c) void {
    if (cancelled != 0) {
        if (renderer.on_cancel_dialog) |cb| cb();
        return;
    }
    if (renderer.on_file_uploaded) |cb| cb(std.mem.span(path));
}

/// Called on the FLTK thread when the font chooser closes (OK or Cancel).
fn fontCallback(face: [*c]const u8, size: c_int, bold: c_int, italic: c_int, cancelled: c_int) callconv(.c) void {
    if (cancelled != 0) {
        if (renderer.on_cancel_dialog) |cb| cb();
        return;
    }
    // The callback copies synchronously: the comdlg stub stores the face in
    // its own buffer.
    if (renderer.on_font_chosen) |cb| cb(std.mem.span(face), size, bold != 0, italic != 0);
}

/// Called on the FLTK thread when the print dialog closes (Print or Cancel).
fn printCallback(from_page: c_int, to_page: c_int, copies: c_int, cancelled: c_int) callconv(.c) void {
    if (cancelled != 0) {
        if (renderer.on_cancel_dialog) |cb| cb();
        return;
    }
    if (renderer.on_print_chosen) |cb| cb(from_page, to_page, copies);
}

/// Called on the FLTK thread when the find/replace dialog acts.
fn findCallback(action: [*c]const u8, find_text: [*c]const u8, replace_text: [*c]const u8, match_case: c_int, search_down: c_int) callconv(.c) void {
    // The callback copies synchronously (findWriteBackAndNotify).
    if (renderer.on_find_action) |cb| {
        cb(std.mem.span(action), std.mem.span(find_text), std.mem.span(replace_text), match_case != 0, search_down != 0);
    }
}

/// Called on the FLTK thread when the page-setup dialog closes (OK or Cancel).
fn pagesetupCallback(left: c_int, top: c_int, right: c_int, bottom: c_int, paper_w: c_int, paper_h: c_int, orientation: c_int, cancelled: c_int) callconv(.c) void {
    if (cancelled != 0) {
        if (renderer.on_cancel_dialog) |cb| cb();
        return;
    }
    if (renderer.on_page_setup_chosen) |cb| cb(left, top, right, bottom, paper_w, paper_h, orientation);
}

fn fltkEventLoop() void {
    if (!build_options.use_fltk) return;

    // Window was created + shown by init() on the main thread (before setupFS
    // switches FS to the guest TEB, so host TLS is intact there). This thread
    // only pumps events and drains commands. It owns FLTK's lock from here on:
    // Fl::check() releases and retakes it around its poll.
    c.fltk_lock();

    while (true) {
        // Blocks until an X event, an FLTK timeout, or a queued command.
        c.fltk_wait(if (wake_fd >= 0) std.math.floatMax(f64) else 0.001);
        drainQueue();
    }
}

/// Pumps FLTK events and drains the command queue on the main thread until
/// `done` becomes true. Required on macOS where Cocoa/AppKit forbids
/// running the GUI event loop on a secondary thread.
pub fn runMainThreadLoop(done: *const std.atomic.Value(bool)) void {
    if (!build_options.use_fltk) return;
    while (!done.load(.acquire)) {
        c.fltk_run_check();
        drainQueue();
        platform.sleep(1 * std.time.ns_per_ms);
    }
    drainQueue();
}

/// Initializes the FLTK backend. On Linux, spawns the background FLTK event
/// loop thread; on macOS, the main thread must pump Cocoa events via
/// runMainThreadLoop() while the guest runs on a worker thread.
pub fn init(allocator: std.mem.Allocator) !void {
    g_allocator = allocator;

    if (!build_options.use_fltk) {
        log.warn("FLTK backend is a stub: this build was not compiled with -Dfltk", .{});
        return;
    }

    // Initialize and show the window on THIS (main) thread. renderer.init runs
    // BEFORE setupFS in main.zig, so the main thread's FS is still real host
    // TLS here — FLTK/fontconfig initialize correctly.
    c.fltk_init(640, 480, "Zine");
    c.fltk_set_event_callback(&eventCallback);
    c.fltk_set_file_callback(&fileCallback);
    c.fltk_set_font_callback(&fontCallback);
    c.fltk_set_print_callback(&printCallback);
    c.fltk_set_find_callback(&findCallback);
    c.fltk_set_pagesetup_callback(&pagesetupCallback);
    c.fltk_set_edit_text_callback(&editTextCallback);
    c.fltk_show_window();

    if (comptime platform.is_macos) {
        log.info("FLTK native GUI backend initialized (main-thread loop)", .{});
        return;
    }

    const linux = std.os.linux;
    const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(fd) == .SUCCESS) {
        wake_fd = @intCast(fd);
        c.fltk_watch_wake_fd(wake_fd);
    } else {
        log.warn("fltk: eventfd failed ({t}); the event loop polls every 1ms instead", .{linux.errno(fd)});
    }

    // fltk_init took FLTK's lock on this thread, and its mutex is recursive, so
    // only this thread can release it. Kept, the FLTK thread blocks forever in
    // its first Fl::check().
    c.fltk_unlock();
    const thread = try std.Thread.spawn(.{}, fltkEventLoop, .{});
    thread.detach();

    log.info("FLTK native GUI backend initialized", .{});
}

// --- Framebuffer ---

/// Notifies the FLTK thread to redraw the framebuffer.
pub fn pushFrame() void {
    enqueue(.{ .set_framebuf = .{
        .w = renderer.frameWidth(),
        .h = renderer.frameHeight(),
    } });
}

// --- Window Chrome ---

/// Sets the window title.
pub fn setTitle(title: []const u8) void {
    enqueueCopy(.set_title, "setTitle", title);
}

/// Sets the window position and size.
pub fn setWindowPos(cx: i32, cy: i32, clientW: i32, clientH: i32) void {
    _ = cx;
    _ = cy;
    enqueue(.{ .resize_window = .{ .x = 0, .y = 0, .w = clientW, .h = clientH } });
}

/// Sets the internal rendering resolution.
pub fn setResolution(w: u32, h: u32) void {
    enqueue(.{ .set_resolution = .{ .w = w, .h = h } });
}

/// Updates the window icon from a base64-encoded string.
pub fn setIcon(json: []const u8) void {
    enqueueCopy(.set_icon, "setIcon", json);
}

// --- Menu ---

/// Configures the window menu using a JSON definition.
pub fn setMenu(json: []const u8) void {
    enqueueCopy(.set_menu, "setMenu", json);
}

/// Enables or disables a menu item by ID.
pub fn enableMenuItem(id: u32, enabled: bool) void {
    if (build_options.use_fltk) {
        c.fltk_enable_menu_item(@intCast(id), @intFromBool(enabled));
    }
}

/// Checks or unchecks a menu item by ID.
pub fn checkMenuItem(id: u32, checked: bool) void {
    if (build_options.use_fltk) {
        c.fltk_check_menu_item(@intCast(id), @intFromBool(checked));
    }
}

// --- Edit Control ---

/// Shows or hides the native edit control.
pub fn showEditControl(multiline: bool) void {
    if (build_options.use_fltk) enqueue(.{ .edit_show = .{ .multiline = multiline } });
}

/// Resizes the native edit control.
pub fn resizeEditControl(x: i32, y: i32, w: i32, h: i32) void {
    if (build_options.use_fltk) enqueue(.{ .edit_resize = .{ .x = x, .y = y, .w = w, .h = h } });
}

/// Sets the font for the native edit control.
pub fn setEditFont(_: usize, face: []const u8, pt_size: i32, bold: bool, italic: bool) void {
    if (!build_options.use_fltk) return;
    const owned = g_allocator.dupe(u8, face) catch return;
    enqueue(.{ .edit_set_font = .{ .face = owned, .size = pt_size, .bold = bold, .italic = italic } });
}

/// Sets the text selection in the native edit control.
pub fn setEditSelection(start: i32, end: i32) void {
    if (build_options.use_fltk) enqueue(.{ .edit_set_sel = .{ .start = start, .end = end } });
}

/// Replaces the current selection in the native edit control.
pub fn replaceEditSelection(text: []const u8) void {
    if (!build_options.use_fltk) return;
    const owned = g_allocator.dupe(u8, text) catch return;
    enqueue(.{ .edit_replace_sel = owned });
}

/// Undoes the last operation in the native edit control.
pub fn editUndo() void {
    if (build_options.use_fltk) enqueue(.edit_undo);
}

/// Scrolls the native edit control to the caret position.
pub fn editScrollCaret() void {
    if (build_options.use_fltk) enqueue(.edit_scroll_caret);
}

/// Sets the complete text content of the native edit control.
pub fn setEditText(text: []const u8) void {
    if (!build_options.use_fltk) return;
    const owned = g_allocator.dupe(u8, text) catch return;
    enqueue(.{ .edit_set_text = owned });
}

/// Called on the FLTK thread when the user types in the edit control; syncs
/// the text back into the renderer's shared buffer (the bridge suppresses
/// this for guest-driven updates).
fn editTextCallback(text: [*c]const u8) callconv(.c) void {
    if (text == null) return;
    renderer.setEditTextFromSlice(std.mem.span(text));
}

// --- Status Bar ---

/// Sets the number of parts in the status bar.
pub fn setStatusBarParts(count: usize) void {
    if (build_options.use_fltk) enqueue(.{ .statusbar_set_parts = count });
}

/// Sets the text for a specific part of the status bar.
pub fn setStatusBarText(part: usize, text: []const u8) void {
    if (!build_options.use_fltk) return;
    const owned = g_allocator.dupe(u8, text) catch return;
    enqueue(.{ .statusbar_set_text = .{ .part = part, .text = owned } });
}

// --- Clipboard ---

/// Copies text to the system clipboard.
pub fn setClipboard(text: []const u8) void {
    enqueueCopy(.set_clipboard, "setClipboard", text);
}

// --- Context Menu ---
/// Written by the guest thread (showContextMenu), cleared by the FLTK thread
/// (eventCallback), so it must be atomic.
var context_menu_open: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Displays a context menu at the specified coordinates.
pub fn showContextMenu(x: i32, y: i32, items_json: []const u8) void {
    const owned = g_allocator.dupe(u8, items_json) catch return;
    context_menu_open.store(true, .release);
    enqueue(.{ .show_context_menu = .{ .x = x, .y = y, .json = owned } });
}

// --- Dialogs ---

/// Displays a standard message box.
pub fn showMessageBox(title: []const u8, text: []const u8) void {
    const owned_title = g_allocator.dupe(u8, title) catch |e| {
        log.err("fltk: showMessageBox title copy failed: {}", .{e});
        return;
    };
    const owned_text = g_allocator.dupe(u8, text) catch {
        g_allocator.free(owned_title);
        return;
    };
    enqueue(.{ .show_message_box = .{ .title = owned_title, .text = owned_text } });
}

/// Shows an interactive message box and returns the chosen Win32 id.
/// The choice runs on the FLTK thread via the blocking `fl_choice` in the
/// bridge, so the guest thread waits here on the shared atomic pair the
/// web path uses; the bridge result lands in the same slots.
pub fn showMessageBoxTyped(title: []const u8, text: []const u8, u_type: u32) i32 {
    const owned_title = g_allocator.dupe(u8, title) catch return renderer.messageBoxDefault(u_type);
    const owned_text = g_allocator.dupe(u8, text) catch {
        g_allocator.free(owned_title);
        return renderer.messageBoxDefault(u_type);
    };
    renderer.message_box_chosen.store(false, .release);
    enqueue(.{ .show_message_box_typed = .{ .title = owned_title, .text = owned_text, .u_type = u_type } });
    while (!renderer.message_box_chosen.load(.acquire)) {
        runtime.pauseOrAdvance(10 * std.time.ns_per_ms);
    }
    return renderer.message_box_result.load(.acquire);
}

/// Shows a modal dialog with the given JSON definition.
pub fn showDialog(json: []const u8) void {
    enqueueCopy(.show_dialog, "showDialog", json);
}

/// Displays a collection of controls in the main window.
pub fn showControls(json: []const u8) void {
    enqueueCopy(.show_controls, "showControls", json);
}

/// Adds a control (button/label/status bar/progress bar) to the window.
pub fn addControl(class: []const u8, hwnd_id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, text: []const u8) void {
    const owned_class = g_allocator.dupe(u8, class) catch return;
    const owned_text = g_allocator.dupe(u8, text) catch {
        g_allocator.free(owned_class);
        return;
    };
    enqueue(.{ .add_control = .{
        .class = owned_class,
        .id = hwnd_id,
        .x = x,
        .y = y,
        .w = w,
        .h = h,
        .style = style,
        .text = owned_text,
    } });
}

/// Updates the text of a specific control.
pub fn updateControlText(id: i32, text: []const u8) void {
    const owned = g_allocator.dupe(u8, text) catch return;
    enqueue(.{ .update_control_text = .{ .id = id, .text = owned } });
}

/// Updates the value (position) of a control, e.g. progress-bar fill.
pub fn updateControlValue(id: i32, value: i32) void {
    enqueue(.{ .update_control_value = .{ .id = id, .value = value } });
}

/// Updates the checked state of a checkbox/radio button control.
pub fn updateControlChecked(id: i32, checked: bool) void {
    enqueue(.{ .update_control_checked = .{ .id = id, .checked = checked } });
}

/// Opens the FLTK color chooser dialog.
pub fn openColorDialog(initial: u32) void {
    enqueue(.{ .open_color_dialog = initial });
}

/// Sets the background color of a control (0x00RRGGBB).
pub fn setControlColor(id: i32, color: u32) void {
    enqueue(.{ .set_control_color = .{ .id = id, .color = color } });
}

/// Sets the item list of a listbox control (newline-joined).
pub fn setListboxItems(id: i32, items: []const u8) void {
    const owned = g_allocator.dupe(u8, items) catch return;
    enqueue(.{ .set_listbox_items = .{ .id = id, .items = owned } });
}

/// Updates the range (min/max) of a control, e.g. progress-bar bounds.
pub fn updateControlRange(id: i32, min: i32, max: i32) void {
    enqueue(.{ .update_control_range = .{ .id = id, .min = min, .max = max } });
}

/// Opens a standard file selection dialog (FLTK native chooser).
pub fn openFileDialog(filters: ?[]const u8, is_save: bool) void {
    const owned = g_allocator.dupe(u8, filters orelse "") catch return;
    enqueue(.{ .open_file_dialog = .{ .filters = owned, .is_save = is_save } });
}

/// Opens a standard font selection dialog.
pub fn openFontDialog(face: []const u8, size: i32, bold: bool, italic: bool) void {
    const owned = g_allocator.dupe(u8, face) catch return;
    enqueue(.{ .open_font_dialog = .{ .face = owned, .size = size, .bold = bold, .italic = italic } });
}

/// Opens a host print dialog (PrintDlg).
pub fn openPrintDialog(from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32) void {
    if (build_options.use_fltk) {
        enqueue(.{ .open_print_dialog = .{ .from_page = from_page, .to_page = to_page, .min_page = min_page, .max_page = max_page, .copies = copies } });
    }
}

/// Opens a modeless Find/Replace dialog (FindTextA / ReplaceTextA).
pub fn openFindDialog(find_text: []const u8, replace_text: []const u8, is_replace: bool) void {
    if (!build_options.use_fltk) return;
    const owned_find = g_allocator.dupe(u8, find_text) catch return;
    const owned_repl = g_allocator.dupe(u8, replace_text) catch {
        g_allocator.free(owned_find);
        return;
    };
    enqueue(.{ .open_find_dialog = .{ .find_text = owned_find, .replace_text = owned_repl, .is_replace = is_replace } });
}

/// Opens a host page-setup dialog (PageSetupDlg).
pub fn openPageSetupDialog(left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units: []const u8) void {
    if (!build_options.use_fltk) return;
    const owned_units = g_allocator.dupe(u8, units) catch return;
    enqueue(.{ .open_page_setup_dialog = .{ .left = left, .top = top, .right = right, .bottom = bottom, .paper_w = paper_w, .paper_h = paper_h, .orientation = orientation, .units = owned_units } });
}

/// Closes the active modal dialog.
pub fn closeDialog() void {
    enqueue(.close_dialog);
}

/// Closes the modeless find dialog.
pub fn closeFindDialog() void {
    enqueue(.close_find_dialog);
}
