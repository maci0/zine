//! FLTK Backend
//!
//! This module bridges Zig to native FLTK via the C bridge in fltk_bridge.cpp.
//!
//! Threading model:
//!   - Linux: Main thread creates the window before setupFS switches FS to
//!     the guest TEB, then spawns the FLTK thread (Fl::check() + drainQueue)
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
const font_sheet = @import("font_sheet.zig");
const FontSheet = font_sheet.FontSheet;
const renderer = @import("renderer.zig");
const constants = @import("../win32/constants.zig");
const build_options = @import("build_options");

/// The C bridge is available only when -Dfltk=true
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
    /// x, y, width and height of the guest's caret on its framebuffer; height 0: none.
    set_caret: [4]i32,
    draw_font: *FontSheet,
    set_framebuf: struct { w: u32, h: u32 },
    show_window: bool,
    resize_window: struct { w: i32, h: i32 },
    /// The menu of the guest dialog in front, or else of the main window.
    set_menu: struct { in_dialog: bool, json: []const u8 },
    /// Without a `u_type` it has an OK button and nobody waits for the answer.
    show_message_box: struct { title: []const u8, text: []const u8, u_type: ?u32, icon: u32 = 0 },
    /// In the guest dialog in front, or else in the main window.
    add_control: struct { in_dialog: bool, class: []const u8, id: usize, x: i32, y: i32, w: i32, h: i32, style: u32, exstyle: u32, text: []const u8 },
    place_control: struct { id: i32, x: i32, y: i32, w: i32, h: i32, visible: bool },
    remove_control: i32,
    set_control_style: struct { id: i32, style: u32 },
    set_scroll: struct { id: i32, min: i32, max: i32, page: i32, pos: i32, disabled: bool },
    set_track_steps: struct { id: i32, line: i32, page: i32, ticks: i32 },
    set_spin_buddy: struct { id: i32, buddy: i32 },
    set_window_margins: struct { beside: i32, below: i32 },
    /// See `renderer.setControlPictures`.
    set_control_pictures: struct { id: i32, w: i32, h: i32, rgb: []const u8, text: []const u8 },
    /// See `renderer.setMenuPicture`.
    set_menu_picture: struct { w: i32, h: i32, pixels: []const u8 },
    /// See `renderer.setCursor`.
    set_cursor: struct { id: i32, rgba: []const u8, w: i32, h: i32, hot_x: i32, hot_y: i32 },
    /// See `renderer.setMenuButtons`.
    set_menu_buttons: struct { icon: []const u8, shown: bool, can_close: bool, can_minimize: bool },
    /// The numbers of `renderer.setLayers`.
    set_layers: []const u8,
    /// See `renderer.setToolbar`.
    set_toolbar: struct { id: i32, height: i32, w: u32, h: u32, pictures: []const u8, buttons: []const u8, texts: []const u8, flat: bool, beside: bool },
    /// See `renderer.showTip`.
    show_tip: struct { x: i32, y: i32, w: i32, h: i32, text: []const u8 },
    set_control_selection: struct { id: i32, index: i32 },
    update_control_text: struct { id: i32, text: []const u8 },
    /// See `renderer.showDate`.
    set_date: struct { id: i32, day: []const u8, clock: []const u8, none: bool, format: []const u8 },
    update_control_value: struct { id: i32, value: i32 },
    update_control_range: struct { id: i32, min: i32, max: i32 },
    update_control_checked: struct { id: i32, checked: bool },
    enable_control: struct { id: i32, enabled: bool },
    focus_control: struct { id: i32, select: bool },
    /// See `renderer.setControlItems`.
    set_listbox_items: struct { id: i32, items: []const u8, shapes: []const u8, view: renderer.RowsView },
    set_list_pictures: struct { id: i32, states: bool, w: u32, h: u32, pictures: []const u8 },
    /// See `renderer.setTabs`.
    set_tabs: struct { id: i32, texts: []const u8, shapes: []const u8, selected: i32, tab_height: i32, height: i32 },
    reveal_row: struct { id: i32, index: i32 },
    /// See `renderer.setListColumns`; an i32 is four bytes of `shape`.
    set_list_columns: struct { id: i32, names: []const u8, shape: []const u8, looks: renderer.ListLooks },
    /// 0x00RRGGBB, as the initial color of the chooser.
    set_control_colors: struct { id: i32, colors: renderer.ControlColors },
    open_color_dialog: u32,
    show_context_menu: struct { x: i32, y: i32, alignment: u32, json: []const u8 },
    enable_menu_item: struct { id: u32, enabled: bool },
    check_menu_item: struct { id: u32, checked: bool, radio: bool },
    /// `behind` other guest dialogs stay under it.
    show_dialog: struct { json: []const u8, behind: i32 },
    show_controls: []const u8,
    size_dialog: struct { w: i32, h: i32 },
    /// How many guest dialogs are left.
    close_dialog: i32,
    close_find_dialog,
    set_clipboard: []const u8,
    read_clipboard,
    edit_command: struct { id: u32, command: renderer.EditCommand },
    /// `{"type":"set_icon","base64":"..."}`
    set_icon: []const u8,
    open_file_dialog: renderer.FileDialog,
    open_folder_dialog: renderer.FolderDialog,
    open_font_dialog: struct { face: []const u8, size: i32, bold: bool, italic: bool },
    open_print_dialog: struct { from_page: i32, to_page: i32, min_page: i32, max_page: i32, copies: i32 },
    open_find_dialog: struct { find_text: []const u8, replace_text: []const u8, is_replace: bool },
    open_page_setup_dialog: struct { left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, orientation: i32, units: []const u8 },
    edit_show: struct { style: u32, rich: bool },
    edit_resize: struct { x: i32, y: i32, w: i32, h: i32 },
    edit_set_text: []const u8,
    edit_focus,
    edit_font: font_sheet.Key,
    set_control_font: struct { id: i32, font: font_sheet.Key, underline: bool, strike_out: bool },
    /// Byte offsets into the text as shown, which has no CR.
    select_control_text: struct { id: i32, start: i32, end: i32 },
    set_control_limit: struct { id: i32, limit: u32 },
    /// Byte offsets into the text as shown, which has no CR.
    edit_set_sel: struct { start: i32, end: i32 },
    edit_replace_sel: []const u8,
    statusbar_set_parts: usize,
    /// An i32 for each part.
    statusbar_set_edges: []const u8,
    statusbar_set_text: struct { part: usize, text: []const u8 },
};

const QUEUE_SIZE = 256;
var cmd_queue: [QUEUE_SIZE]Command = undefined;
var cmd_write: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var cmd_read: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
var queue_mutex: runtime.Mutex = .{};

/// The strings of a command's payload.
fn payloadStrings(cmd: *Command, buf: *[3]*[]const u8) []const *[]const u8 {
    var n: usize = 0;
    switch (cmd.*) {
        inline else => |*payload| {
            const Payload = @TypeOf(payload.*);
            if (Payload == []const u8) {
                buf[0] = payload;
                n = 1;
            } else if (@typeInfo(Payload) == .@"struct") {
                inline for (comptime std.meta.fieldNames(Payload)) |name| {
                    const Field = @FieldType(Payload, name);
                    if (@typeInfo(Field) == .@"struct") inline for (comptime std.meta.fieldNames(Field)) |inner| {
                        if (@FieldType(Field, inner) == []const u8) @compileError("a nested string is not copied: " ++ name ++ "." ++ inner);
                    };
                    if (Field != []const u8) continue;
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
    var buf: [3]*[]const u8 = undefined;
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
        .draw_font => |sheet| sheet.finish(false),
        else => {},
    }
}

/// Drops at the full command queue, counted so the warn below can stay rare:
/// under load the guest issues commands faster than the FLTK thread drains
/// them, and one record per drop would flood the log.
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

    // NOTE: no Fl::awake() here: it crashes when called from the guest thread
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
        var buf: [3]*[]const u8 = undefined;
        freeStrings(payloadStrings(&cmd, &buf));
    }
}

fn askForFont(sheet: *FontSheet) void {
    send(.{ .draw_font = sheet });
}

/// The name of a face for FLTK, where a comma would start the next one of a list.
fn faceOf(key: *const font_sheet.Key) [key.face.len:0]u8 {
    var face: [key.face.len:0]u8 = undefined;
    for (&face, key.face) |*to, char| to.* = if (char == ',') ' ' else char;
    face[key.face.len] = 0;
    return face;
}

fn drawFont(sheet: *FontSheet) void {
    const key = &sheet.key;
    const face = faceOf(key);
    var drawn: c.fltk_font_sheet = undefined;
    if (c.fltk_draw_font(&face, key.height, @intFromBool(key.bold), @intFromBool(key.italic), @intFromBool(key.fixed_pitch), &drawn) == 0) return sheet.finish(false);
    sheet.ascent = drawn.ascent;
    sheet.descent = drawn.descent;
    sheet.average_width = drawn.average_width;
    sheet.widest = drawn.widest;
    sheet.cell_width = @intCast(drawn.cell_width);
    sheet.indent = drawn.indent;
    sheet.advances = drawn.advances;
    sheet.coverage = drawn.coverage[0 .. sheet.cell_width * FontSheet.columns * FontSheet.rows * @as(usize, @intCast(sheet.height()))];
    sheet.finish(true);
}

fn processCommand(cmd: Command) void {
    if (!build_options.use_fltk) return;

    switch (cmd) {
        .set_title => |title| c.fltk_set_title(cString(title)),
        .set_caret => |at| c.fltk_set_caret(at[0], at[1], at[2], at[3]),
        .draw_font => |sheet| drawFont(sheet),
        .set_framebuf => |fb| {
            const total = fb.w * fb.h * 4;
            if (total > 0 and total <= renderer.global_framebuf.len) {
                c.fltk_set_framebuf(renderer.global_framebuf.ptr, @intCast(fb.w), @intCast(fb.h));
            }
        },
        .show_window => |visible| c.fltk_show_window(@intFromBool(visible)),
        .resize_window => |r| c.fltk_resize_window(r.w, r.h),
        .set_menu => |sm| {
            const parsed = parseRecord("menu", sm.json, .object) orelse return;
            defer parsed.deinit();
            addMenuEntries(parsed.arena.allocator(), jsonItems(parsed.value.object, "menu"));
            c.fltk_menu_show_bar(@intFromBool(sm.in_dialog));
        },
        .show_message_box => |mb| {
            const u_type = mb.u_type orelse 0;
            const buttons = renderer.messageBoxButtons(u_type);
            var labels: [3][*:0]const u8 = undefined;
            var mnemonics: [3][16]u8 = undefined;
            var default_index: c_int = 0;
            var cancel_index: c_int = 0;
            for (buttons, 0..) |b, i| {
                // All but OK and Cancel answer to their first letter.
                labels[i] = if (b.id <= 2) b.label else std.fmt.bufPrintSentinel(&mnemonics[i], "&{s}", .{b.label}, 0) catch b.label;
                if (b.id == renderer.messageBoxDefault(u_type)) default_index = @intCast(i);
                if (b.id == renderer.messageBoxCancelId(u_type)) cancel_index = @intCast(i);
            }
            c.fltk_message_box_icon(@intCast((mb.u_type orelse mb.icon) & 0xF0)); // MB_ICONMASK
            const chosen = c.fltk_message_box(cString(mb.title), cString(mb.text), @ptrCast(&labels), @intCast(buttons.len), default_index, cancel_index);
            if (mb.u_type != null) renderer.answerMessageBox(buttons[@intCast(chosen)].id);
        },
        .add_control => |ac| c.fltk_add_control(@intFromBool(ac.in_dialog), cString(ac.class), @intCast(ac.id), ac.x, ac.y, ac.w, ac.h, ac.style, ac.exstyle, cString(ac.text)),
        .place_control => |pc| c.fltk_place_control(pc.id, pc.x, pc.y, pc.w, pc.h, @intFromBool(pc.visible)),
        .remove_control => |id| c.fltk_remove_control(id),
        .set_control_style => |cs| c.fltk_set_control_style(cs.id, cs.style),
        .set_scroll => |ss| c.fltk_set_scroll(ss.id, ss.min, ss.max, ss.page, ss.pos, @intFromBool(ss.disabled)),
        .set_track_steps => |ts| c.fltk_set_track_steps(ts.id, ts.line, ts.page, ts.ticks),
        .set_spin_buddy => |sb| c.fltk_set_spin_buddy(sb.id, sb.buddy),
        .set_window_margins => |wm| c.fltk_set_window_margins(wm.beside, wm.below),
        .set_control_pictures => |cp| c.fltk_set_control_pictures(cp.id, cp.w, cp.h, cp.rgb.ptr, @intCast(cp.rgb.len), cString(cp.text)),
        .set_cursor => |sc| c.fltk_set_cursor(sc.id, sc.rgba.ptr, @intCast(sc.rgba.len), sc.w, sc.h, sc.hot_x, sc.hot_y),
        .set_menu_picture => |mp| c.fltk_set_menu_picture(mp.w, mp.h, mp.pixels.ptr, @intCast(mp.pixels.len)),
        .set_menu_buttons => |mb| c.fltk_set_menu_buttons(@intFromBool(mb.shown), mb.icon.ptr, @intCast(mb.icon.len), @intFromBool(mb.can_close), @intFromBool(mb.can_minimize)),
        .set_layers => |layers| c.fltk_set_layers(layers.ptr, @intCast(layers.len / 4)),
        .set_toolbar => |st| c.fltk_set_toolbar(st.id, &.{
            .item_h = st.height,
            .w = @intCast(st.w),
            .h = @intCast(st.h),
            .pictures = st.pictures.ptr,
            .buttons = st.buttons.ptr,
            .count = @intCast(st.buttons.len / 16),
            .texts = cString(st.texts),
            .flat = @intFromBool(st.flat),
            .beside = @intFromBool(st.beside),
        }),
        .show_tip => |tip| c.fltk_show_tip(tip.x, tip.y, tip.w, tip.h, cString(tip.text)),
        .set_control_selection => |cs| c.fltk_set_control_selection(cs.id, cs.index),
        .update_control_text => |ut| c.fltk_update_control_text(ut.id, cString(ut.text)),
        .set_date => |sd| c.fltk_set_date(sd.id, cString(sd.day), cString(sd.clock), @intFromBool(sd.none), cString(sd.format)),
        .update_control_value => |uv| c.fltk_update_control_value(uv.id, uv.value),
        .update_control_range => |ur| c.fltk_update_control_range(ur.id, ur.min, ur.max),
        .update_control_checked => |uc| c.fltk_set_control_checked(uc.id, @intFromBool(uc.checked)),
        .enable_control => |ec| c.fltk_enable_control(ec.id, @intFromBool(ec.enabled)),
        .focus_control => |fc| c.fltk_focus_control(fc.id, @intFromBool(fc.select)),
        .set_list_columns => |lc| c.fltk_set_list_columns(lc.id, lc.names.ptr, @intCast(lc.names.len), lc.shape.ptr, @intCast(lc.shape.len / 8), @bitCast(lc.looks)),
        .set_listbox_items => |sl| c.fltk_set_listbox_items(sl.id, sl.items.ptr, @intCast(sl.items.len), sl.shapes.ptr, @intCast(sl.shapes.len / @sizeOf(renderer.RowShape)), sl.view.selected, @intFromBool(sl.view.keep), sl.view.reveal),
        .set_list_pictures => |lp| c.fltk_set_list_pictures(lp.id, @intFromBool(lp.states), @intCast(lp.w), @intCast(lp.h), lp.pictures.ptr, @intCast(lp.pictures.len)),
        .set_tabs => |st| c.fltk_set_tabs(st.id, cString(st.texts), st.shapes.ptr, @intCast(st.shapes.len / @sizeOf(renderer.TabShape)), st.selected, st.tab_height, st.height),
        .reveal_row => |rr| c.fltk_reveal_row(rr.id, rr.index),
        .set_control_colors => |sc| c.fltk_set_control_colors(sc.id, @backingInt(sc.colors.ground), if (sc.colors.ground == .color) sc.colors.ground.color else 0, sc.colors.text),
        .open_color_dialog => |initial| c.fltk_open_color_dialog(initial),
        .show_context_menu => |cm| {
            // The guest blocks in TrackPopupMenu until this is answered, so a
            // record that does not parse counts as a dismissed menu.
            var chosen: c_int = 0;
            if (parseRecord("context menu", cm.json, .array)) |parsed| {
                defer parsed.deinit();
                addMenuEntries(parsed.arena.allocator(), parsed.value.array.items);
                chosen = c.fltk_menu_popup(cm.x, cm.y, @bitCast(cm.alignment));
            }
            renderer.chooseContextMenu(@bitCast(chosen));
        },
        .enable_menu_item => |em| c.fltk_enable_menu_item(@bitCast(em.id), @intFromBool(em.enabled)),
        .check_menu_item => |cm| c.fltk_check_menu_item(@bitCast(cm.id), @intFromBool(cm.checked), @intFromBool(cm.radio)),
        .show_dialog => |sd| processDialogJson(sd.json, sd.behind),
        .show_controls => |json| processDialogJson(json, null),
        .size_dialog => |sd| c.fltk_size_dialog(sd.w, sd.h),
        .close_dialog => |left| c.fltk_close_dialog(left),
        .close_find_dialog => c.fltk_close_find_dialog(),
        .set_clipboard => |text| c.fltk_set_clipboard(cString(text)),
        .read_clipboard => c.fltk_read_clipboard(),
        .edit_command => |ec| c.fltk_edit_command(@bitCast(ec.id), @backingInt(ec.command)),
        .set_icon => |json| processIconJson(json),
        .open_file_dialog => |*dialog| openFileDialog(dialog),
        .open_folder_dialog => |*dialog| openFolderDialog(dialog),
        .open_font_dialog => |ff| c.fltk_open_font_dialog(cString(ff.face), ff.size, @intFromBool(ff.bold), @intFromBool(ff.italic)),
        .open_print_dialog => |pd| c.fltk_open_print_dialog(pd.from_page, pd.to_page, pd.min_page, pd.max_page, pd.copies),
        .open_find_dialog => |fd| c.fltk_open_find_dialog(cString(fd.find_text), cString(fd.replace_text), @intFromBool(fd.is_replace)),
        .open_page_setup_dialog => |ps| c.fltk_open_page_setup_dialog(ps.left, ps.top, ps.right, ps.bottom, ps.paper_w, ps.paper_h, ps.orientation, cString(ps.units)),
        .edit_show => |es| c.fltk_edit_show(es.style, @intFromBool(es.rich)),
        .edit_resize => |er| c.fltk_edit_resize(er.x, er.y, er.w, er.h),
        .edit_set_text => |text| c.fltk_edit_set_text(cString(text)),
        .edit_focus => c.fltk_edit_focus(),
        .edit_font => |*font| c.fltk_edit_font(&faceOf(font), font.height, @intFromBool(font.bold), @intFromBool(font.italic), @intFromBool(font.fixed_pitch)),
        .select_control_text => |sel| c.fltk_select_control_text(sel.id, sel.start, sel.end),
        .set_control_limit => |sl| c.fltk_set_control_limit(sl.id, @intCast(@min(sl.limit, std.math.maxInt(c_int)))),
        .set_control_font => |*sf| c.fltk_set_control_font(sf.id, &faceOf(&sf.font), sf.font.height, @intFromBool(sf.font.bold), @intFromBool(sf.font.italic), @intFromBool(sf.font.fixed_pitch), @intFromBool(sf.underline), @intFromBool(sf.strike_out)),
        .edit_set_sel => |es| c.fltk_edit_set_sel(es.start, es.end),
        .edit_replace_sel => |text| c.fltk_edit_replace_sel(cString(text)),
        .statusbar_set_parts => |count| c.fltk_statusbar_set_parts(@intCast(count)),
        .statusbar_set_edges => |edges| c.fltk_statusbar_set_edges(edges.ptr, @intCast(edges.len / @sizeOf(i32))),
        .statusbar_set_text => |st| c.fltk_statusbar_set_text(@intCast(st.part), cString(st.text)),
    }
}
/// Parses one JSON record whose root is of type `root`, or null when there is nothing
/// to apply. A record that does not parse is a producer/consumer mismatch, not
/// a guest choice, so the drop is logged.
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
const mft_radiocheck = 0x0200;
const mfs_default = 0x1000;

/// One menu entry, from either producer: the menu resource (`name`) or TrackPopupMenu
/// (`text`). Both have `flags`, and `popup` for a submenu.
const MenuEntry = struct {
    label: []const u8,
    id: u32,
    disabled: bool,
    checked: bool,
    radio: bool,
    default: bool,
    children: ?[]const std.json.Value,

    fn from(value: std.json.Value) MenuEntry {
        const o = if (value == .object) value.object else std.json.ObjectMap.empty;
        const flags = jsonInt(u32, o, "flags", 0);
        const name = jsonString(o, "name");
        return .{
            .label = if (name.len > 0) name else jsonString(o, "text"),
            .id = jsonInt(u32, o, "id", 0),
            .disabled = flags & (mf_grayed | mf_disabled) != 0,
            .checked = flags & mf_checked != 0,
            .radio = flags & mft_radiocheck != 0,
            .default = flags & mfs_default != 0,
            .children = if (o.contains("popup")) jsonItems(o, "popup") else null,
        };
    }

    /// Both producers write a separator as an entry without a label and an id. One that
    /// the program draws itself has an id.
    fn isSeparator(entry: MenuEntry) bool {
        return entry.label.len == 0 and entry.id == 0 and entry.children == null;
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
        if (entry.radio) flags |= c.FLTK_MENU_RADIO;
        if (entry.default) flags |= c.FLTK_MENU_DEFAULT;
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

/// Parse a custom_dialog JSON and build the FLTK modal dialog over `behind`
/// others, or, without that number, a show_controls JSON and place the controls
/// into the main window.
fn processDialogJson(json: []const u8, behind: ?i32) void {
    const parsed = parseRecord("dialog", json, .object) orelse return;
    defer parsed.deinit();
    const arena = parsed.arena.allocator();
    const root = parsed.value.object;

    const title = arena.dupeSentinel(u8, jsonString(root, "title"), 0) catch return;
    const cx = jsonInt(i32, root, "cx", 200);
    const cy = jsonInt(i32, root, "cy", 120);
    if (behind) |n| c.fltk_show_dialog(title, cx, cy, n) else c.fltk_begin_controls(title, cx, cy);
    const add = if (behind != null) &c.fltk_add_dialog_item else &c.fltk_add_dialog_control;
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
            jsonInt(u32, o, "exstyle", 0),
        );
    }
    if (behind != null) c.fltk_finish_dialog();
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
        c.FLTK_EVT_KEY_DOWN, c.FLTK_EVT_LDOWN, c.FLTK_EVT_RDOWN, c.FLTK_EVT_MENU_CMD, c.FLTK_EVT_CLICK, c.FLTK_EVT_TOOL => renderer.noteInput(),
        else => {},
    }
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
        c.FLTK_EVT_CLICK => {
            if (renderer.on_click) |cb| cb(@bitCast(param1));
        },
        c.FLTK_EVT_SELECT => {
            if (renderer.on_listbox_select) |cb| cb(@bitCast(param1), param2);
        },
        c.FLTK_EVT_BRANCH => {
            if (renderer.on_branch) |cb| cb(@bitCast(param1), param2 >> 1, param2 & 1 != 0);
        },
        c.FLTK_EVT_ROW_OPEN => {
            if (renderer.on_row_open) |cb| cb(@bitCast(param1));
        },
        c.FLTK_EVT_COLUMN_CLICK => {
            if (renderer.on_column) |cb| cb(@bitCast(param1), param2, null);
        },
        c.FLTK_EVT_COLUMN_WIDTH => {
            if (renderer.on_column) |cb| cb(@bitCast(param1), param2 >> 16, param2 & 0xFFFF);
        },
        c.FLTK_EVT_SCROLL...c.FLTK_EVT_SCROLL + 8 => {
            if (renderer.on_scroll) |cb| cb(@bitCast(param1), @intCast(event_type - c.FLTK_EVT_SCROLL), param2);
        },
        c.FLTK_EVT_TOOL => {
            if (renderer.on_tool) |cb| cb(@bitCast(param1), param2 >> 1, param2 & 1 != 0);
        },
        c.FLTK_EVT_ROW_CHECK => {
            if (renderer.on_row_check) |cb| cb(@bitCast(param1), param2);
        },
        c.FLTK_EVT_ROW_SELECT => {
            if (renderer.on_row_select) |cb| cb(@bitCast(param1), param2 >> 1, param2 & 1 != 0);
        },
        c.FLTK_EVT_ROW_HIT => {
            if (renderer.on_row_hit) |cb| cb(@bitCast(param1), (param2 >> 8) - 1, param2 & 0xFF);
        },
        c.FLTK_EVT_MENU_BUTTON => {
            if (renderer.on_menu_button) |cb| cb(@bitCast(param1));
        },
        c.FLTK_EVT_FOCUS => {
            if (renderer.on_focus) |cb| cb(@bitCast(param1));
        },
        c.FLTK_EVT_REST => {
            const x: i16, const y: i16 = .{ @truncate(param2), @truncate(param2 >> 16) };
            if (renderer.on_pointer_rest) |cb| cb(@bitCast(param1), x, y);
        },
        c.FLTK_EVT_CONTEXT => {
            const x: i16, const y: i16 = .{ @truncate(param2), @truncate(param2 >> 16) };
            if (renderer.on_right_click) |cb| cb(@bitCast(param1), x, y);
        },
        c.FLTK_EVT_MENU_OPEN => if (renderer.on_menu_open) |ask| waitForGuest(ask, .{}),
        c.FLTK_EVT_COMBO => if (renderer.on_combo) |act| waitForGuest(act, .{ @as(u32, @bitCast(param1)), @as(renderer.ComboAct, @fromBackingInt(@intCast(param2))) }),
        c.FLTK_EVT_CLIPBOARD => renderer.clipboard_has_text.store(param1 != 0, .release),
        c.FLTK_EVT_EDIT_SELECT => renderer.setEditSelectionFromUi(@intCast(@max(param1, 0)), @intCast(@max(param2, 0))),
        else => {},
    }
}

/// Gives the guest up to 100 ms to bring a menu or a list up to date before it shows,
/// where `ask` says that it was asked to.
fn waitForGuest(ask: anytype, args: anytype) void {
    renderer.menu_ready.store(false, .release);
    if (!@call(.auto, ask, args)) return;
    for (0..100) |_| {
        const ready = renderer.menu_ready.load(.acquire);
        drainQueue();
        if (ready) return;
        platform.sleep(std.time.ns_per_ms);
    }
}

fn mouseEvent(msg: u32, x: c_int, y: c_int) void {
    if (renderer.on_mouse_event) |cb| cb(msg, x, y);
}

// The callbacks below run on the FLTK thread. Their receivers copy the strings.

fn fileCallback(path: [*c]const u8, filter: c_int, read_only: c_int) callconv(.c) void {
    if (renderer.on_file_chosen) |cb| cb(std.mem.span(path), @intCast(@max(filter, 0)), read_only != 0);
}

/// Of the open file dialog. Only the FLTK thread uses it.
var file_browser: ?*const renderer.FileBrowser = null;

fn useFileBrowser(browser: *const renderer.FileBrowser) void {
    file_browser = browser;
    const small = browser.icons(true);
    const large = browser.icons(false);
    if (small != null and large != null) c.fltk_set_file_icons(small.?.ptr, large.?.ptr);
}

/// The strings of `joined`, each with a NUL after it; "" for one it lacks.
fn splitTexts(comptime count: usize, joined: []const u8) [count][*:0]const u8 {
    var texts = std.mem.splitScalar(u8, joined, 0);
    var text: [count][*:0]const u8 = undefined;
    for (&text) |*t| t.* = if (texts.next()) |part| @ptrCast(part.ptr) else "";
    return text;
}

fn openFolderDialog(dialog: *const renderer.FolderDialog) void {
    useFileBrowser(dialog.browser);
    const text = splitTexts(3, dialog.texts);
    c.fltk_open_folder_dialog(&.{ .text = text[0], .root = text[1], .folder = text[2], .on_disk = @intFromBool(dialog.on_disk) });
}

fn openFileDialog(dialog: *const renderer.FileDialog) void {
    useFileBrowser(dialog.browser);
    const text = splitTexts(4, dialog.texts);
    c.fltk_open_file_dialog(&.{
        .title = text[0],
        .folder = text[1],
        .name = text[2],
        .extension = text[3],
        .filters = cString(dialog.filters),
        .filter = @bitCast(dialog.filter),
        .flags = dialog.flags,
        .is_save = @intFromBool(dialog.is_save),
    });
}

fn listFolderCallback(folder: [*c]const u8, patterns: [*c]const u8) callconv(.c) c_int {
    const browser = file_browser orelse return 0;
    return @intFromBool(browser.list(std.mem.span(folder), std.mem.span(patterns), &struct {
        fn add(entry: *const renderer.FileEntry) void {
            c.fltk_add_file(&.{
                .name = entry.name,
                .path = entry.path,
                .type = entry.type_name,
                .icon = entry.icon,
                .is_folder = @intFromBool(entry.is_folder),
                .size = entry.size,
                .modified = @intCast(std.math.clamp(entry.modified, std.math.minInt(i64), std.math.maxInt(i64))),
            });
        }
    }.add));
}

fn findFileCallback(folder: [*c]const u8, typed: [*c]const u8, path: [*c]u8) callconv(.c) c_int {
    const browser = file_browser orelse return c.FLTK_FILE_NO_FOLDER;
    return switch (browser.find(std.mem.span(folder), std.mem.span(typed), path[0..c.FLTK_PATH_SIZE])) {
        .missing => c.FLTK_FILE_MISSING,
        .no_folder => c.FLTK_FILE_NO_FOLDER,
        .file => c.FLTK_FILE_FILE,
        .folder => c.FLTK_FILE_FOLDER,
    };
}

fn putFileCallback(folder: [*c]const u8, old_name: [*c]const u8, name: [*c]const u8) callconv(.c) c_int {
    const browser = file_browser orelse return 0;
    return @intFromBool(browser.put(std.mem.span(folder), std.mem.span(old_name), std.mem.span(name)));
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
    var out: std.Io.Writer.Allocating = .init(g_allocator);
    defer out.deinit();
    for (std.mem.span(text)) |char| {
        out.writer.writeAll(if (char == '\n') "\r\n" else &.{char}) catch break; // no memory
    }
    if (renderer.on_control_text) |cb| cb(@bitCast(id), out.written());
}

/// What `fltk_read_clipboard` asked for.
fn clipboardCallback(text: [*c]const u8) callconv(.c) void {
    renderer.clipboardRead(std.mem.span(text));
}

fn fltkEventLoop() void {
    if (!build_options.use_fltk) return;

    // The window was created by init() on the main thread, before setupFS
    // switches FS to the guest TEB, so host TLS is intact there. This thread
    // shows it, pumps events and drains commands. It owns FLTK's lock from here on:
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

    // Initialize FLTK on THIS (main) thread. renderer.init runs
    // BEFORE setupFS in main.zig, so the main thread's FS is still host TLS
    // here, which FLTK/fontconfig need to initialize.
    c.fltk_init(640, 480, "Zine", &.{
        .event = &eventCallback,
        .file = &fileCallback,
        .list_folder = &listFolderCallback,
        .find_file = &findFileCallback,
        .put_file = &putFileCallback,
        .font = &fontCallback,
        .print = &printCallback,
        .find = &findCallback,
        .page_setup = &pageSetupCallback,
        .edit_text = &editTextCallback,
        .control_text = &controlTextCallback,
        .clipboard = &clipboardCallback,
    });
    var widths: [256]u16 = undefined;
    c.fltk_char_widths(&widths);
    renderer.ui_char_widths = widths;
    font_sheet.draw = &askForFont;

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
    // only this thread can release it. If this thread kept it, the FLTK thread
    // would block forever in its first Fl::check().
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
    send(.{ .check_menu_item = .{ .id = 40002, .checked = true, .radio = false } });
    try std.testing.expectEqual(start + 2, cmd_write.load(.acquire));
    try std.testing.expectEqual(Command{ .enable_menu_item = .{ .id = 40001, .enabled = false } }, cmd_queue[start]);
    try std.testing.expectEqual(Command{ .check_menu_item = .{ .id = 40002, .checked = true, .radio = false } }, cmd_queue[start + 1]);
}

test "menu entries read alike from a menu resource and from TrackPopupMenu" {
    const json =
        \\[{"id":7,"name":"&Open/Close","flags":9},{"id":0,"name":"","flags":0},
        \\ {"id":0,"name":"Sub","flags":16,"popup":[{"id":8,"name":"x","flags":0}]},
        \\ {"id":9,"text":"Copy","disabled":true,"checked":true,"flags":4617},{"id":0,"text":"","separator":true},7]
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
    try std.testing.expect(copy.id == 9 and copy.disabled and copy.checked and copy.radio and copy.default and !copy.isSeparator());
    try std.testing.expect(MenuEntry.from(items[4]).isSeparator());
    try std.testing.expect(MenuEntry.from(items[5]).isSeparator());
}

test "the queue owns its strings and answers for a box it cannot show" {
    const saved = g_allocator;
    defer g_allocator = saved;
    g_allocator = std.testing.allocator;
    const start = cmd_read.load(.acquire);

    // Long text must arrive uncut.
    const text: [5000]u8 = @splat('x');
    send(.{ .update_control_text = .{ .id = 1, .text = &text } });
    const queued = cString(cmd_queue[start].update_control_text.text);
    try std.testing.expect(queued.ptr != &text);
    try std.testing.expectEqualStrings(&text, queued);

    while (enqueue(.close_find_dialog)) {}
    renderer.message_box_chosen.store(false, .release);
    defer renderer.message_box_chosen.store(false, .release);
    send(.{ .show_message_box = .{ .title = "t", .text = "q", .u_type = 4 | 0x100 } });
    try std.testing.expect(renderer.message_box_chosen.load(.acquire));
    try std.testing.expectEqual(@as(i32, 7), renderer.message_box_result.load(.acquire)); // IDNO

    drainQueue();
    try std.testing.expectEqual(cmd_write.load(.acquire), cmd_read.load(.acquire));
}
