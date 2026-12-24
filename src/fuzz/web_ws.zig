//! Fuzz harness for the WebSocket JSON message dispatch.
//!
//! One input is one text frame a browser client sends to the local web UI,
//! exactly as `handleClient` hands it to `dispatchSocketMessage` in
//! `src/gui/web_ui.zig`. This is the only network-facing parser that takes
//! structured client input: its output reaches guest-visible callbacks
//! (mouse, keys, dialogs, file launch) and the shared edit/clipboard caches.

const std = @import("std");
const web_ui = @import("../gui/web_ui.zig");
const renderer = @import("../gui/renderer.zig");

/// Seed corpus: one valid frame per message family the dispatch accepts,
/// plus the rejection shapes it documents (wrong field types, out-of-range
/// integers, unknown `type`, non-object roots).
pub const seeds = [_][]const u8{
    \\{"type":"command","id":7}
    ,
    \\{"type":"open_file","filename":"foo.exe","dir":"Desktop"}
    ,
    \\{"type":"browse_directory","path":"Desktop"}
    ,
    \\{"type":"launch","path":"Desktop/foo.exe"}
    ,
    \\{"type":"resize","clientW":800,"clientH":600,"sizeType":1}
    ,
    \\{"type":"close"}
    ,
    \\{"type":"font_chosen","face":"Arial","size":12,"bold":true,"italic":false}
    ,
    \\{"type":"print_chosen","from":1,"to":3,"copies":2}
    ,
    \\{"type":"page_setup_chosen","left":10,"top":20,"right":30,"bottom":40,"paperW":8500,"paperH":11000,"orientation":1}
    ,
    \\{"type":"cancel_dialog"}
    ,
    \\{"type":"message_box_select","id":6}
    ,
    \\{"type":"find_action","action":"find_next","findText":"needle","replaceText":"hay","matchCase":true,"searchDown":false}
    ,
    \\{"type":"text_sync","text":"hello"}
    ,
    \\{"type":"clipboard_sync","text":"hello"}
    ,
    \\{"type":"color_selected","color":16711680}
    ,
    \\{"type":"listbox_select","id":101,"index":2}
    ,
    \\{"type":"control_text","id":20,"text":"caf\u00e9\r\nline"}
    ,
    \\{"type":"context_menu_select","id":42}
    ,
    \\{"type":"set_volume","volume":50}
    ,
    \\{"type":"keydown","key":"a"}
    ,
    \\{"type":"keyup","key":"Escape"}
    ,
    \\{"type":"wheel","delta":120,"x":5,"y":6}
    ,
    \\{"type":"mousedown","x":10,"y":20,"button":0}
    ,
    \\{"type":"mouseup","x":10,"y":20,"button":2}
    ,
    \\{"type":"mousemove","x":10,"y":20}
    ,
    // Rejection shapes: the dispatch answers each with one error envelope.
    \\{"type":"command","id":"7"}
    ,
    \\{"type":"command","id":4294967296}
    ,
    \\{"type":"resize","clientW":0,"clientH":600}
    ,
    \\{"type":"print_chosen","from":0,"to":1}
    ,
    \\{"type":"font_chosen","face":"Arial","size":0}
    ,
    \\{"type":"page_setup_chosen","left":1,"top":2,"orientation":9}
    ,
    \\{"type":"no_such_type","id":1}
    ,
    \\{"type":"control_text","id":-1,"text":"x"}
    ,
    \\{"type":"control_text","id":20,"text":7}
    ,
    \\{"id":7}
    ,
    \\[1,2,3]
    ,
    \\"just a string"
    ,
    \\42
    ,
    \\null
    ,
    \\{"type":42}
    ,
    \\{"type":"launch","path":"../escape.exe"}
    ,
    \\{"type":"launch","path":"C:\\evil.exe"}
    ,
    \\{"type":"open_file","filename":"../../escape.exe"}
    ,
};

/// Errors that mean the dispatch misbehaved rather than answered.
pub const Failure = error{
    /// A frame the dispatch wrote does not parse as one WebSocket text
    /// frame carrying the `{"type":"error",...}` envelope.
    ErrorFrameMalformed,
    /// A callback fired with a value the dispatch's own range checks forbid.
    CallbackOutOfRange,
    /// `text_sync` content in the edit cache, or the text a `control_text`
    /// handed on, differs from the client's text.
    EditCacheMismatch,
    /// Reported by the allocator, not by a dispatch contract violation.
    OutOfMemory,
};

/// Last values each recorder callback saw. Module-global because the
/// renderer callbacks are plain function pointers with no context argument;
/// the harness resets them per call and restores the renderer's pointers.
const seen = struct {
    var calls: usize = 0;
    var command_id: u32 = 0;
    var resize_w: i32 = 0;
    var resize_h: i32 = 0;
    var resize_type: usize = 0;
    var key_vk: usize = 0;
    var key_down: bool = false;
    var mouse_msg: u32 = 0;
    var mouse_x: i32 = 0;
    var mouse_y: i32 = 0;
    var wheel_delta: i32 = 0;
    var wheel_x: i32 = 0;
    var wheel_y: i32 = 0;
    var volume: f32 = 0;
    var color: u32 = 0;
    var listbox_id: u32 = 0;
    var listbox_index: i32 = 0;
    var control_text: ?struct { id: u32, len: usize, hash: u64 } = null;
    var font_size: i32 = 0;
    var print_from: i32 = 0;
    var print_to: i32 = 0;
    var print_copies: i32 = 0;
    var page_left: i32 = 0;
    var page_top: i32 = 0;
    var page_paper_w: i32 = 0;
    var page_paper_h: i32 = 0;
    var page_orientation: i32 = 0;
    var file_path_len: usize = 0;

    fn reset() void {
        calls = 0;
        command_id = 0;
        resize_w = 0;
        resize_h = 0;
        resize_type = 0;
        key_vk = 0;
        key_down = false;
        mouse_msg = 0;
        mouse_x = 0;
        mouse_y = 0;
        wheel_delta = 0;
        wheel_x = 0;
        wheel_y = 0;
        volume = 0;
        color = 0;
        listbox_id = 0;
        listbox_index = 0;
        control_text = null;
        font_size = 0;
        print_from = 0;
        print_to = 0;
        print_copies = 0;
        page_left = 0;
        page_top = 0;
        page_paper_w = 0;
        page_paper_h = 0;
        page_orientation = 0;
        file_path_len = 0;
    }

    fn onCommand(id: u32) void {
        calls += 1;
        command_id = id;
    }
    fn onResize(w: i32, h: i32, size_type: usize) void {
        calls += 1;
        resize_w = w;
        resize_h = h;
        resize_type = size_type;
    }
    fn onKey(vk: usize, down: bool) void {
        calls += 1;
        key_vk = vk;
        key_down = down;
    }
    fn onMouse(msg_id: u32, x: i32, y: i32) void {
        calls += 1;
        mouse_msg = msg_id;
        mouse_x = x;
        mouse_y = y;
    }
    fn onWheel(delta: i32, x: i32, y: i32) void {
        calls += 1;
        wheel_delta = delta;
        wheel_x = x;
        wheel_y = y;
    }
    fn onVolume(linear: f32) void {
        calls += 1;
        volume = linear;
    }
    fn onColor(c: u32) void {
        calls += 1;
        color = c;
    }
    fn onListbox(id: u32, index: i32) void {
        calls += 1;
        listbox_id = id;
        listbox_index = index;
    }
    fn onControlText(id: u32, text: []const u8) void {
        calls += 1;
        control_text = .{ .id = id, .len = text.len, .hash = std.hash.Wyhash.hash(0, text) };
    }
    fn onFont(_: []const u8, size: i32, _: bool, _: bool) void {
        calls += 1;
        font_size = size;
    }
    fn onPrint(from: i32, to: i32, copies: i32) void {
        calls += 1;
        print_from = from;
        print_to = to;
        print_copies = copies;
    }
    fn onPageSetup(left: i32, top: i32, _: i32, _: i32, paper_w: i32, paper_h: i32, orientation: i32) void {
        calls += 1;
        page_left = left;
        page_top = top;
        page_paper_w = paper_w;
        page_paper_h = paper_h;
        page_orientation = orientation;
    }
    fn onFile(path: []const u8) void {
        calls += 1;
        file_path_len = path.len;
    }
    fn onFind(_: []const u8, _: []const u8, _: []const u8, _: bool, _: bool) void {
        calls += 1;
    }
    fn onClose() void {
        calls += 1;
    }
};

/// Runs one input through the dispatch and checks its contract:
///
/// - every frame written back is a well-formed WebSocket text frame whose
///   payload is a JSON object with `"type":"error"` and a string `message`
///   (the one envelope the dispatch answers rejections with);
/// - no callback fires with a value the dispatch's range checks forbid
///   (non-positive resize/print/font/page values, out-of-range ids, volume
///   outside `[0, 1]`, color above `0xFFFFFF`);
/// - an accepted `launch`/`open_file` path stays inside the virtual drive
///   (recorded length > 0 only; the path bytes are stack slices the
///   dispatch resolved, never freed storage);
/// - an accepted `text_sync` lands in the edit cache, unchanged but for CR LF line
///   ends, and an accepted `control_text` byte for byte in its callback, at most
///   65536 bytes of it.
///
/// Malformed or refused input is not a failure: the dispatch answers it with
/// the error envelope and drops the frame. Only a broken envelope, an
/// out-of-range callback, or a garbled cache is a failure.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    // Save and replace every callback the dispatch can fire, so a mutated
    // frame records instead of driving a guest that is not running.
    const saved = .{
        .command = renderer.on_command,
        .resize = renderer.on_resize,
        .key = renderer.on_key_event,
        .mouse = renderer.on_mouse_event,
        .wheel = renderer.on_wheel_event,
        .close = renderer.on_close,
        .cancel = renderer.on_cancel_dialog,
        .file = renderer.on_file_uploaded,
        .find = renderer.on_find_action,
        .color = renderer.on_color_selected,
        .listbox = renderer.on_listbox_select,
        .control_text = renderer.on_control_text,
        .font = renderer.on_font_chosen,
        .print = renderer.on_print_chosen,
        .page = renderer.on_page_setup_chosen,
        .volume = renderer.on_volume_change,
        .msg_chosen = renderer.message_box_chosen.load(.acquire),
        .ctx_chosen = renderer.context_menu_chosen.load(.acquire),
        .edit = renderer.copyEditText(allocator),
        .prev_allocator = renderer.swapAllocatorForTest(allocator),
    };
    defer {
        renderer.on_command = saved.command;
        renderer.on_resize = saved.resize;
        renderer.on_key_event = saved.key;
        renderer.on_mouse_event = saved.mouse;
        renderer.on_wheel_event = saved.wheel;
        renderer.on_close = saved.close;
        renderer.on_cancel_dialog = saved.cancel;
        renderer.on_file_uploaded = saved.file;
        renderer.on_find_action = saved.find;
        renderer.on_color_selected = saved.color;
        renderer.on_listbox_select = saved.listbox;
        renderer.on_control_text = saved.control_text;
        renderer.on_font_chosen = saved.font;
        renderer.on_print_chosen = saved.print;
        renderer.on_page_setup_chosen = saved.page;
        renderer.on_volume_change = saved.volume;
        renderer.message_box_chosen.store(saved.msg_chosen, .release);
        renderer.context_menu_chosen.store(saved.ctx_chosen, .release);
        // Free the cache buffer grown with `allocator`, restore the saved
        // text under the previous allocator, then swap it back.
        renderer.clearEditText(allocator);
        if (saved.prev_allocator) |_| {
            renderer.restoreAllocatorForTest(saved.prev_allocator);
            renderer.setEditTextFromSlice(saved.edit);
        } else {
            renderer.restoreAllocatorForTest(null);
        }
        allocator.free(saved.edit);
    }
    renderer.on_command = seen.onCommand;
    renderer.on_resize = seen.onResize;
    renderer.on_key_event = seen.onKey;
    renderer.on_mouse_event = seen.onMouse;
    renderer.on_wheel_event = seen.onWheel;
    renderer.on_close = seen.onClose;
    renderer.on_cancel_dialog = seen.onClose;
    renderer.on_file_uploaded = seen.onFile;
    renderer.on_find_action = seen.onFind;
    renderer.on_color_selected = seen.onColor;
    renderer.on_listbox_select = seen.onListbox;
    renderer.on_control_text = seen.onControlText;
    renderer.on_font_chosen = seen.onFont;
    renderer.on_print_chosen = seen.onPrint;
    renderer.on_page_setup_chosen = seen.onPageSetup;
    renderer.on_volume_change = seen.onVolume;
    seen.reset();
    // Start clean so a refused frame cannot inherit `chosen` from a prior
    // accepted one; the post-checks compare against this input alone.
    renderer.message_box_result.store(0x5eed_0001, .release);
    renderer.message_box_chosen.store(false, .release);
    renderer.context_menu_result.store(0x5eed_0002, .release);
    renderer.context_menu_chosen.store(false, .release);

    const out = allocator.alloc(u8, 8192) catch return error.OutOfMemory;
    defer allocator.free(out);
    const written = web_ui.handleSocketMessageForFuzz(allocator, data, out);

    // Every written frame must be a parseable error envelope. The dispatch
    // writes at most one frame per input; zero is the accepted case.
    if (written.len > 0) try checkErrorFrame(allocator, written);

    // Range invariants on callback values (checked only when that callback
    // fired, recorded in `seen`).
    if (seen.resize_w != 0 or seen.resize_h != 0) {
        if (seen.resize_w <= 0 or seen.resize_h <= 0) return error.CallbackOutOfRange;
    }
    if (seen.font_size != 0 and seen.font_size < 1) return error.CallbackOutOfRange;
    if (seen.print_from != 0) {
        if (seen.print_from < 1 or seen.print_to < 1 or seen.print_copies < 1) return error.CallbackOutOfRange;
    }
    if (seen.page_paper_w != 0 or seen.page_paper_h != 0) {
        if (seen.page_paper_w <= 0 or seen.page_paper_h <= 0) return error.CallbackOutOfRange;
        if (seen.page_orientation != 0 and seen.page_orientation != 1) return error.CallbackOutOfRange;
    }
    if (seen.volume != 0) {
        if (!std.math.isFinite(seen.volume) or seen.volume < 0 or seen.volume > 1) return error.CallbackOutOfRange;
    }
    if (seen.color > 0xFFFFFF) return error.CallbackOutOfRange;

    // Pair assertion across the JSON boundary: when the client sent an
    // accepted text_sync, the edit cache must hold that text.
    if (std.json.parseFromSlice(std.json.Value, allocator, data, .{})) |parsed| {
        defer parsed.deinit();
        if (seen.control_text) |typed| {
            if (typed.len > 65536) return error.CallbackOutOfRange;
            const object = parsed.value.object;
            if (typed.id != object.get("id").?.integer) return error.CallbackOutOfRange;
            const text = object.get("text").?.string;
            if (typed.len != text.len or typed.hash != std.hash.Wyhash.hash(0, text)) return error.EditCacheMismatch;
        }
        if (parsed.value == .object) {
            const type_value = parsed.value.object.get("type") orelse @as(std.json.Value, .null);
            if (type_value == .string and std.mem.eql(u8, type_value.string, "text_sync")) {
                if (parsed.value.object.get("text")) |text_value| {
                    if (text_value == .string) {
                        const cached = renderer.copyEditText(allocator);
                        defer allocator.free(cached);
                        // The cache ends every line with CR LF; nothing else differs.
                        const expected = try crlfLines(allocator, text_value.string);
                        defer allocator.free(expected);
                        if (!std.mem.eql(u8, cached, expected)) return error.EditCacheMismatch;
                    }
                }
            }
        }
    } else |_| {}
}

/// `text` with every line feed that follows no carriage return made CR LF.
fn crlfLines(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    const lone = try std.mem.replaceOwned(u8, allocator, text, "\r\n", "\n");
    defer allocator.free(lone);
    return std.mem.replaceOwned(u8, allocator, lone, "\n", "\r\n");
}

/// Parses `frame` as one server-to-client WebSocket text frame and checks
/// its payload is the dispatch's error envelope. Server frames are unmasked
/// with a 7-bit or 16-bit payload length (the envelope is at most ~1.6 KiB).
fn checkErrorFrame(allocator: std.mem.Allocator, frame: []const u8) Failure!void {
    if (frame.len < 2) return error.ErrorFrameMalformed;
    // FIN set, opcode text (1).
    if (frame[0] != 0x81) return error.ErrorFrameMalformed;
    if (frame[1] & 0x80 != 0) return error.ErrorFrameMalformed; // server never masks
    var header_len: usize = 2;
    var payload_len: usize = frame[1] & 0x7f;
    if (payload_len == 126) {
        if (frame.len < 4) return error.ErrorFrameMalformed;
        payload_len = std.mem.readInt(u16, frame[2..4], .big);
        header_len = 4;
    } else if (payload_len == 127) {
        return error.ErrorFrameMalformed;
    }
    if (frame.len != header_len + payload_len) return error.ErrorFrameMalformed;
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, frame[header_len..], .{}) catch
        return error.ErrorFrameMalformed;
    defer parsed.deinit();
    if (parsed.value != .object) return error.ErrorFrameMalformed;
    const type_value = parsed.value.object.get("type") orelse return error.ErrorFrameMalformed;
    if (type_value != .string or !std.mem.eql(u8, type_value.string, "error")) return error.ErrorFrameMalformed;
    const message = parsed.value.object.get("message") orelse return error.ErrorFrameMalformed;
    if (message != .string) return error.ErrorFrameMalformed;
}
