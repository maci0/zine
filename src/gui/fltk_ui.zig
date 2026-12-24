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

/// What the bridge does on the FLTK thread. `send` copies the strings, so a
/// caller's buffer may be reused at once; every `[]const u8` in a queued payload
/// is owned and NUL-terminated.
pub const Command = union(enum) {
    set_title: []const u8,
    set_framebuf: struct { w: u32, h: u32 },
    resize_window: struct { w: i32, h: i32 },
    /// The menu resource as JSON.
    set_menu: []const u8,
    /// Without a `u_type` it has an OK button and nobody waits for the answer.
    show_message_box: struct { title: []const u8, text: []const u8, u_type: ?u32 },
    add_control: struct { class: []const u8, id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, text: []const u8 },
    update_control_text: struct { id: i32, text: []const u8 },
    update_control_value: struct { id: i32, value: i32 },
    update_control_range: struct { id: i32, min: i32, max: i32 },
    update_control_checked: struct { id: i32, checked: bool },
    /// One item per line.
    set_listbox_items: struct { id: i32, items: []const u8 },
    /// 0x00RRGGBB, as the initial color of the chooser.
    set_control_color: struct { id: i32, color: u32 },
    open_color_dialog: u32,
    show_context_menu: struct { x: i32, y: i32, json: []const u8 },
    enable_menu_item: struct { id: u32, enabled: bool },
    check_menu_item: struct { id: u32, checked: bool },
    show_dialog: []const u8,
    show_controls: []const u8,
    close_dialog,
    close_find_dialog,
    set_clipboard: []const u8,
    /// `{"type":"set_icon","base64":"..."}`
    set_icon: []const u8,
    /// `filters` is a JSON array of descriptions, or empty.
    open_file_dialog: struct { filters: []const u8, is_save: bool },
    open_font_dialog: struct { face: []const u8, size: i32, bold: bool, italic: bool },
    open_print_dialog: struct { from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32 },
    open_find_dialog: struct { find_text: []const u8, replace_text: []const u8, is_replace: bool },
    open_page_setup_dialog: struct { left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units: []const u8 },
    edit_show: struct { multiline: bool },
    edit_resize: struct { x: i32, y: i32, w: i32, h: i32 },
    edit_set_text: []const u8,
    /// Byte offsets into the text as shown, which has no CR.
    edit_set_sel: struct { start: i32, end: i32 },
    edit_replace_sel: []const u8,
    statusbar_set_parts: usize,
    statusbar_set_text: struct { part: usize, text: []const u8 },
};

const QUEUE_SIZE = 256;
var cmd_queue: [QUEUE_SIZE]Command = undefined;
var cmd_write: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var cmd_read: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var queue_mutex: runtime.Mutex = .{};

/// The strings of a command's payload.
fn payloadStrings(cmd: *Command, buf: *[2]*[]const u8) []const *[]const u8 {
    var n: usize = 0;
    switch (cmd.*) {
        inline else => |*payload| {
            const Payload = @TypeOf(payload.*);
            if (Payload == []const u8) {
                buf[0] = payload;
                n = 1;
            } else if (@typeInfo(Payload) == .@"struct") {
                inline for (comptime std.meta.fieldNames(Payload)) |name| {
                    if (@FieldType(Payload, name) != []const u8) continue;
                    buf[n] = &@field(payload, name);
                    n += 1;
                }
            }
        },
    }
    return buf[0..n];
}

fn cString(owned: []const u8) [:0]const u8 {
    return owned.ptr[0..owned.len :0];
}

fn freeStrings(strings: []const *[]const u8) void {
    for (strings) |s| g_allocator.free(cString(s.*));
}

/// Hands a command to the FLTK thread.
pub fn send(command: Command) void {
    var cmd = command;
    var buf: [2]*[]const u8 = undefined;
    const strings = payloadStrings(&cmd, &buf);
    for (strings, 0..) |s, i| s.* = g_allocator.dupeSentinel(u8, s.*, 0) catch |e| {
        freeStrings(strings[0..i]);
        log.err("fltk: {t} dropped, its text could not be copied: {}", .{ cmd, e });
        return answerDropped(cmd);
    };
    if (enqueue(cmd)) return;
    freeStrings(strings);
    answerDropped(cmd);
}

/// The guest waits for the answer to a menu or a message box, so one that never
/// opens counts as dismissed.
fn answerDropped(cmd: Command) void {
    switch (cmd) {
        .show_context_menu => renderer.chooseContextMenu(0),
        .show_message_box => |mb| if (mb.u_type) |u_type| renderer.answerMessageBox(renderer.messageBoxDefault(u_type)),
        else => {},
    }
}

/// Drops at the full command queue, counted so the warn below can stay
/// rare: under load the guest issues commands faster than the FLTK thread
/// drains them, and one record per drop would flood the log with the very
/// overload it reports.
var queue_drop_count: usize = 0;

/// False when the queue is full.
fn enqueue(cmd: Command) bool {
    queue_mutex.lock();
    defer queue_mutex.unlock();
    const w = cmd_write.load(.acquire);
    const next = (w + 1) % QUEUE_SIZE;
    if (next == cmd_read.load(.acquire)) {
        queue_drop_count +%= 1;
        if (queue_drop_count == 1 or queue_drop_count % 1024 == 0) {
            log.warn("fltk: command queue full, command dropped (total drops={d})", .{queue_drop_count});
        }
        return false;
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
    return true;
}

fn drainQueue() void {
    while (true) {
        // The copy happens under the lock an enqueue holds while it writes a
        // slot, or a wrapped ring could hand out half of a new command.
        queue_mutex.lock();
        const r = cmd_read.load(.acquire);
        const w = cmd_write.load(.acquire);
        if (r == w) {
            queue_mutex.unlock();
            break;
        }
        var cmd = cmd_queue[r];
        cmd_read.store((r + 1) % QUEUE_SIZE, .release);
        queue_mutex.unlock();

        if (build_options.use_fltk) {
            processCommand(cmd);
        }
        var buf: [2]*[]const u8 = undefined;
        freeStrings(payloadStrings(&cmd, &buf));
    }
}

fn processCommand(cmd: Command) void {
    if (!build_options.use_fltk) return;

    switch (cmd) {
        .set_title => |title| c.fltk_set_title(cString(title)),
        .set_framebuf => |fb| {
            const total = fb.w * fb.h * 4;
            if (total > 0 and total <= renderer.global_framebuf.len) {
                c.fltk_set_framebuf(renderer.global_framebuf.ptr, @intCast(fb.w), @intCast(fb.h));
            }
        },
        .resize_window => |r| c.fltk_resize_window(r.w, r.h),
        .set_menu => |json| {
            const parsed = parseRecord("menu", json, .object) orelse return;
            defer parsed.deinit();
            addMenuEntries(parsed.arena.allocator(), jsonItems(parsed.value.object, "menu"));
            c.fltk_menu_show_bar();
        },
        .show_message_box => |mb| {
            const u_type = mb.u_type orelse 0;
            const buttons = renderer.messageBoxButtons(u_type);
            var labels: [3][*:0]const u8 = undefined;
            var default_index: c_int = 0;
            var cancel_index: c_int = 0;
            for (buttons, 0..) |b, i| {
                labels[i] = b.label;
                if (b.id == renderer.messageBoxDefault(u_type)) default_index = @intCast(i);
                if (b.id == renderer.messageBoxCancelId(u_type)) cancel_index = @intCast(i);
            }
            const chosen = c.fltk_message_box(cString(mb.title), cString(mb.text), @ptrCast(&labels), @intCast(buttons.len), default_index, cancel_index);
            if (mb.u_type != null) renderer.answerMessageBox(buttons[@intCast(chosen)].id);
        },
        .add_control => |ac| c.fltk_add_control(cString(ac.class), @intCast(ac.id), ac.x, ac.y, ac.w, ac.h, ac.style, cString(ac.text)),
        .update_control_text => |ut| c.fltk_update_control_text(ut.id, cString(ut.text)),
        .update_control_value => |uv| c.fltk_update_control_value(uv.id, uv.value),
        .update_control_range => |ur| c.fltk_update_control_range(ur.id, ur.min, ur.max),
        .update_control_checked => |uc| c.fltk_set_control_checked(uc.id, @intFromBool(uc.checked)),
        .set_listbox_items => |sl| c.fltk_set_listbox_items(sl.id, sl.items.ptr, @intCast(sl.items.len)),
        .set_control_color => |sc| c.fltk_set_control_color(sc.id, sc.color),
        .open_color_dialog => |initial| c.fltk_open_color_dialog(initial),
        .show_context_menu => |cm| {
            // The guest blocks in TrackPopupMenu until this is answered, so a
            // record that does not parse counts as a dismissed menu.
            var chosen: c_int = 0;
            if (parseRecord("context menu", cm.json, .array)) |parsed| {
                defer parsed.deinit();
                addMenuEntries(parsed.arena.allocator(), parsed.value.array.items);
                chosen = c.fltk_menu_popup(cm.x, cm.y);
            }
            renderer.chooseContextMenu(@bitCast(chosen));
        },
        .enable_menu_item => |em| c.fltk_enable_menu_item(@bitCast(em.id), @intFromBool(em.enabled)),
        .check_menu_item => |cm| c.fltk_check_menu_item(@bitCast(cm.id), @intFromBool(cm.checked)),
        .show_dialog => |json| processDialogJson(json, .modal),
        .show_controls => |json| processDialogJson(json, .window),
        .close_dialog => c.fltk_close_dialog(),
        .close_find_dialog => c.fltk_close_find_dialog(),
        .set_clipboard => |text| c.fltk_set_clipboard(cString(text)),
        .set_icon => |json| processIconJson(json),
        .open_file_dialog => |fd| {
            const filters = fileFilters(g_allocator, fd.filters) catch null;
            defer if (filters) |f| g_allocator.free(f);
            c.fltk_open_file_dialog(filters orelse "", @intFromBool(fd.is_save));
        },
        .open_font_dialog => |ff| c.fltk_open_font_dialog(cString(ff.face), ff.size, @intFromBool(ff.bold), @intFromBool(ff.italic)),
        .open_print_dialog => |pd| c.fltk_open_print_dialog(pd.from_page, pd.to_page, pd.min_page, pd.max_page, pd.copies),
        .open_find_dialog => |fd| c.fltk_open_find_dialog(cString(fd.find_text), cString(fd.replace_text), @intFromBool(fd.is_replace)),
        .open_page_setup_dialog => |ps| c.fltk_open_page_setup_dialog(ps.left, ps.top, ps.right, ps.bottom, ps.paper_w, ps.paper_h, ps.orientation, cString(ps.units)),
        .edit_show => |es| c.fltk_edit_show(@intFromBool(es.multiline)),
        .edit_resize => |er| c.fltk_edit_resize(er.x, er.y, er.w, er.h),
        .edit_set_text => |text| c.fltk_edit_set_text(cString(text)),
        .edit_set_sel => |es| c.fltk_edit_set_sel(es.start, es.end),
        .edit_replace_sel => |text| c.fltk_edit_replace_sel(cString(text)),
        .statusbar_set_parts => |count| c.fltk_statusbar_set_parts(@intCast(count)),
        .statusbar_set_text => |st| c.fltk_statusbar_set_text(@intCast(st.part), cString(st.text)),
    }
}

/// The file chooser's filter list, "name<TAB>pattern" per line. The record holds
/// only the descriptions, so the pattern is the one they name by convention,
/// "Text (*.txt;*.log)", and every file for a description without one.
fn fileFilters(allocator: std.mem.Allocator, json: []const u8) ![:0]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const parsed = if (json.len > 0) parseRecord("file filter", json, .array) else null;
    defer if (parsed) |p| p.deinit();
    for (if (parsed) |p| p.value.array.items else &.{}) |item| {
        if (item != .string) continue;
        var name = item.string;
        var pattern: []const u8 = "*";
        if (std.mem.endsWith(u8, name, ")")) if (std.mem.findScalarLast(u8, name, '(')) |open| {
            const inner = name[open + 1 .. name.len - 1];
            if (std.mem.findScalar(u8, inner, '*') != null) {
                name = std.mem.trimEnd(u8, name[0..open], " ");
                // "*.*" is every file, with a dot in its name or without.
                if (!std.mem.eql(u8, inner, "*.*")) pattern = inner;
            }
        };
        for (name) |ch| if (ch >= ' ') try out.writer.writeAll(if (ch == '\\') "\\\\" else &.{ch});
        // FLTK spells alternatives "{*.txt,*.log}".
        try out.writer.writeAll("\t{");
        for (pattern) |ch| if (ch > ' ') try out.writer.writeByte(if (ch == ';') ',' else ch);
        try out.writer.writeAll("}\n");
    }
    return out.toOwnedSliceSentinel(0);
}

/// Parses one JSON record whose root is of type `root`, or null when there is nothing
/// to apply. A record that does not parse is a producer/consumer mismatch, not
/// a guest choice: name the drop so it is distinguishable from the guest not
/// having asked for anything.
fn parseRecord(comptime kind: []const u8, json: []const u8, root: enum { object, array }) ?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, g_allocator, json, .{}) catch |e| {
        log.warn("fltk: " ++ kind ++ " record dropped, parse failed: {} (len={d})", .{ e, json.len });
        return null;
    };
    if (switch (root) {
        .object => parsed.value == .object,
        .array => parsed.value == .array,
    }) return parsed;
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

/// The array at `key`, or an empty slice when it is absent or not an array.
fn jsonItems(object: std.json.ObjectMap, key: []const u8) []const std.json.Value {
    const value = object.get(key) orelse return &.{};
    return if (value == .array) value.array.items else &.{};
}

fn jsonFlag(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

const mf_grayed = 0x0001;
const mf_disabled = 0x0002;
const mf_checked = 0x0008;

/// One menu entry, from either producer: the menu resource (`name`, MF_*
/// `flags`, `popup`) or TrackPopupMenu (`text`, `disabled`, `checked`).
const MenuEntry = struct {
    label: []const u8,
    id: u32,
    disabled: bool,
    checked: bool,
    children: ?[]const std.json.Value,

    fn from(value: std.json.Value) MenuEntry {
        const o = if (value == .object) value.object else std.json.ObjectMap.empty;
        const flags = jsonInt(u32, o, "flags", 0);
        const name = jsonString(o, "name");
        return .{
            .label = if (name.len > 0) name else jsonString(o, "text"),
            .id = jsonInt(u32, o, "id", 0),
            .disabled = flags & (mf_grayed | mf_disabled) != 0 or jsonFlag(o, "disabled"),
            .checked = flags & mf_checked != 0 or jsonFlag(o, "checked"),
            .children = if (o.contains("popup")) jsonItems(o, "popup") else null,
        };
    }

    /// Both producers write a separator as an entry without a label.
    fn isSeparator(entry: MenuEntry) bool {
        return entry.label.len == 0;
    }
};

/// Hands the entries, submenus included, to the bridge.
fn addMenuEntries(arena: std.mem.Allocator, items: []const std.json.Value) void {
    for (items, 0..) |item, i| {
        const entry: MenuEntry = .from(item);
        if (entry.isSeparator()) continue;
        var flags: c_int = 0;
        if (entry.disabled) flags |= c.FLTK_MENU_DISABLED;
        if (entry.checked) flags |= c.FLTK_MENU_CHECKED;
        if (i + 1 < items.len and MenuEntry.from(items[i + 1]).isSeparator()) flags |= c.FLTK_MENU_DIVIDER;
        const label = arena.dupeSentinel(u8, entry.label, 0) catch return;
        if (entry.children) |children| {
            c.fltk_menu_submenu(label, flags);
            addMenuEntries(arena, children);
            c.fltk_menu_end_submenu();
        } else {
            c.fltk_menu_item(label, @bitCast(entry.id), flags);
        }
    }
}

/// Parse a custom_dialog JSON and build the FLTK modal dialog, or a
/// show_controls JSON and place the controls into the main window.
fn processDialogJson(json: []const u8, where: enum { modal, window }) void {
    const parsed = parseRecord("dialog", json, .object) orelse return;
    defer parsed.deinit();
    const arena = parsed.arena.allocator();
    const root = parsed.value.object;

    const title = arena.dupeSentinel(u8, jsonString(root, "title"), 0) catch return;
    const cx = jsonInt(i32, root, "cx", 200);
    const cy = jsonInt(i32, root, "cy", 120);
    switch (where) {
        .modal => c.fltk_show_dialog(title, cx, cy),
        .window => c.fltk_begin_controls(title, cx, cy),
    }
    const add = switch (where) {
        .modal => &c.fltk_add_dialog_item,
        .window => &c.fltk_add_dialog_control,
    };
    for (jsonItems(root, "items")) |item| {
        if (item != .object) continue;
        const o = item.object;
        add(
            arena.dupeSentinel(u8, renderer.controlClass(jsonString(o, "class")), 0) catch return,
            jsonInt(i32, o, "id", 0),
            jsonInt(i32, o, "x", 0),
            jsonInt(i32, o, "y", 0),
            jsonInt(i32, o, "cx", 10),
            jsonInt(i32, o, "cy", 10),
            arena.dupeSentinel(u8, jsonString(o, "text"), 0) catch return,
            jsonInt(u32, o, "style", 0),
        );
    }
    if (where == .modal) c.fltk_finish_dialog();
}

/// Applies a set_icon record.
fn processIconJson(json: []const u8) void {
    const parsed = parseRecord("set_icon", json, .object) orelse return;
    defer parsed.deinit();
    const b64 = jsonString(parsed.value.object, "base64");
    const ico = decode: {
        const decoder = std.base64.standard.Decoder;
        const ico = parsed.arena.allocator().alloc(u8, decoder.calcSizeForSlice(b64) catch |e| break :decode e) catch |e| break :decode e;
        decoder.decode(ico, b64) catch |e| break :decode e;
        break :decode ico;
    } catch |e| {
        log.warn("fltk: set_icon record dropped: {} (len={d})", .{ e, b64.len });
        return;
    };
    c.fltk_set_icon(ico.ptr, @intCast(ico.len));
}

// --- Event callback from FLTK → renderer ---

fn eventCallback(event_type: c_int, param1: c_int, param2: c_int) callconv(.c) void {
    if (!build_options.use_fltk) return;

    switch (event_type) {
        c.FLTK_EVT_KEY_DOWN, c.FLTK_EVT_KEY_UP => {
            if (renderer.on_key_event) |cb| cb(@intCast(param1), event_type == c.FLTK_EVT_KEY_DOWN);
        },
        c.FLTK_EVT_CLOSE => {
            if (renderer.on_close) |cb| cb();
        },
        c.FLTK_EVT_RESIZE => {
            if (renderer.on_resize) |cb| cb(param1, param2, 0); // SIZE_RESTORED = 0
        },
        c.FLTK_EVT_LDOWN => mouseEvent(constants.WM_LBUTTONDOWN, param1, param2),
        c.FLTK_EVT_LUP => mouseEvent(constants.WM_LBUTTONUP, param1, param2),
        c.FLTK_EVT_MDOWN => mouseEvent(constants.WM_MBUTTONDOWN, param1, param2),
        c.FLTK_EVT_MUP => mouseEvent(constants.WM_MBUTTONUP, param1, param2),
        c.FLTK_EVT_RDOWN => mouseEvent(constants.WM_RBUTTONDOWN, param1, param2),
        c.FLTK_EVT_RUP => mouseEvent(constants.WM_RBUTTONUP, param1, param2),
        c.FLTK_EVT_MOVE => mouseEvent(constants.WM_MOUSEMOVE, param1, param2),
        c.FLTK_EVT_WHEEL => {
            // At the pointer, which the last FLTK_EVT_MOVE reported.
            renderer.input_mutex.lock();
            const x, const y = .{ renderer.last_mouse_x, renderer.last_mouse_y };
            renderer.input_mutex.unlock();
            if (renderer.on_wheel_event) |cb| cb(param1, x, y);
        },
        c.FLTK_EVT_COLOR_SEL => {
            if (renderer.on_color_selected) |cb| cb(@intCast(param1));
        },
        c.FLTK_EVT_CANCEL => {
            if (renderer.on_cancel_dialog) |cb| cb();
        },
        c.FLTK_EVT_MENU_CMD => {
            if (renderer.on_command) |cb| cb(@bitCast(param1));
        },
        else => {},
    }
}

fn mouseEvent(msg: u32, x: c_int, y: c_int) void {
    if (renderer.on_mouse_event) |cb| cb(msg, x, y);
}

// The callbacks below run on the FLTK thread. Their receivers copy the strings.

fn fileCallback(path: [*c]const u8) callconv(.c) void {
    if (renderer.on_file_uploaded) |cb| cb(std.mem.span(path));
}

fn fontCallback(face: [*c]const u8, size: c_int, bold: c_int, italic: c_int) callconv(.c) void {
    if (renderer.on_font_chosen) |cb| cb(std.mem.span(face), size, bold != 0, italic != 0);
}

fn printCallback(from_page: c_int, to_page: c_int, copies: c_int) callconv(.c) void {
    if (renderer.on_print_chosen) |cb| cb(from_page, to_page, copies);
}

fn findCallback(action: [*c]const u8, find_text: [*c]const u8, replace_text: [*c]const u8, match_case: c_int, search_down: c_int) callconv(.c) void {
    if (renderer.on_find_action) |cb| {
        cb(std.mem.span(action), std.mem.span(find_text), std.mem.span(replace_text), match_case != 0, search_down != 0);
    }
}

fn pageSetupCallback(left: c_int, top: c_int, right: c_int, bottom: c_int, paper_w: c_int, paper_h: c_int, orientation: c_int) callconv(.c) void {
    if (renderer.on_page_setup_chosen) |cb| cb(left, top, right, bottom, paper_w, paper_h, orientation);
}

/// The user changed the edit control.
fn editTextCallback(text: [*c]const u8) callconv(.c) void {
    renderer.setEditTextFromUi(std.mem.span(text));
}

/// The user changed an edit control of a dialog. The guest reads line ends as CR LF.
fn controlTextCallback(id: c_int, text: [*c]const u8) callconv(.c) void {
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    for (std.mem.span(text)) |char| {
        out.writeAll(if (char == '\n') "\r\n" else &.{char}) catch break;
    }
    if (renderer.on_control_text) |cb| cb(@bitCast(id), out.buffered());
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
        c.fltk_wait(0);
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
    c.fltk_init(640, 480, "Zine", &.{
        .event = &eventCallback,
        .file = &fileCallback,
        .font = &fontCallback,
        .print = &printCallback,
        .find = &findCallback,
        .page_setup = &pageSetupCallback,
        .edit_text = &editTextCallback,
        .control_text = &controlTextCallback,
    });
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

test "a menu state change waits in the queue for the FLTK thread" {
    // Called straight from the guest thread, FLTK would find the guest TEB
    // where its thread-local storage belongs.
    const start = cmd_read.load(.acquire);
    try std.testing.expectEqual(start, cmd_write.load(.acquire));
    defer cmd_write.store(start, .release);
    send(.{ .enable_menu_item = .{ .id = 40001, .enabled = false } });
    send(.{ .check_menu_item = .{ .id = 40002, .checked = true } });
    try std.testing.expectEqual(start + 2, cmd_write.load(.acquire));
    try std.testing.expectEqual(Command{ .enable_menu_item = .{ .id = 40001, .enabled = false } }, cmd_queue[start]);
    try std.testing.expectEqual(Command{ .check_menu_item = .{ .id = 40002, .checked = true } }, cmd_queue[start + 1]);
}

test "menu entries read alike from a menu resource and from TrackPopupMenu" {
    const json =
        \\[{"id":7,"name":"&Open/Close","flags":9},{"id":0,"name":"","flags":0},
        \\ {"id":0,"name":"Sub","flags":16,"popup":[{"id":8,"name":"x","flags":0}]},
        \\ {"id":9,"text":"Copy","disabled":true,"checked":false},{"id":0,"text":"","separator":true},7]
    ;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;

    const open: MenuEntry = .from(items[0]);
    try std.testing.expectEqualStrings("&Open/Close", open.label);
    try std.testing.expect(open.id == 7 and open.disabled and open.checked and open.children == null);
    try std.testing.expect(MenuEntry.from(items[1]).isSeparator());
    try std.testing.expectEqual(@as(usize, 1), MenuEntry.from(items[2]).children.?.len);
    const copy: MenuEntry = .from(items[3]);
    try std.testing.expectEqualStrings("Copy", copy.label);
    try std.testing.expect(copy.id == 9 and copy.disabled and !copy.checked and !copy.isSeparator());
    try std.testing.expect(MenuEntry.from(items[4]).isSeparator());
    try std.testing.expect(MenuEntry.from(items[5]).isSeparator());
}

test "the queue owns its strings and answers for a box it cannot show" {
    const saved = g_allocator;
    defer g_allocator = saved;
    g_allocator = std.testing.allocator;
    const start = cmd_read.load(.acquire);

    // Longer than any buffer the text used to be cut to.
    const text: [5000]u8 = @splat('x');
    send(.{ .update_control_text = .{ .id = 1, .text = &text } });
    const queued = cString(cmd_queue[start].update_control_text.text);
    try std.testing.expect(queued.ptr != &text);
    try std.testing.expectEqualStrings(&text, queued);

    while (enqueue(.close_dialog)) {}
    renderer.message_box_chosen.store(false, .release);
    defer renderer.message_box_chosen.store(false, .release);
    send(.{ .show_message_box = .{ .title = "t", .text = "q", .u_type = 4 | 0x100 } });
    try std.testing.expect(renderer.message_box_chosen.load(.acquire));
    try std.testing.expectEqual(@as(i32, 7), renderer.message_box_result.load(.acquire)); // IDNO

    drainQueue();
    try std.testing.expectEqual(cmd_write.load(.acquire), cmd_read.load(.acquire));
}

test "file filters match the patterns their descriptions name" {
    const saved = g_allocator;
    defer g_allocator = saved;
    g_allocator = std.testing.allocator;
    const filters = try fileFilters(std.testing.allocator,
        \\["Text (*.txt; *.log)","All Files (*.*)","Saves\\A","Odd (2)"]
    );
    defer std.testing.allocator.free(filters);
    try std.testing.expectEqualStrings("Text\t{*.txt,*.log}\nAll Files\t{*}\nSaves\\\\A\t{*}\nOdd (2)\t{*}\n", filters);
}
