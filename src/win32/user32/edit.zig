//! The edit controls of dialogs and of forms with several fields. Their text is in
//! `hwnd_texts`; `message.zig` handles the one text editor of a window.

const std = @import("std");
const w32 = @import("../constants.zig");
const runtime = @import("../../runtime.zig");
const text_utils = @import("../../text_utils.zig");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const user32 = @import("state.zig");
const message = @import("message.zig");
const window = @import("window.zig");
const clipboard = @import("clipboard.zig");

const EM_GETSEL = 0x00B0;
const EM_SETSEL = 0x00B1;
const EM_SCROLLCARET = 0x00B7;
const EM_GETLINECOUNT = 0x00BA;
const EM_REPLACESEL = 0x00C2;
const EM_LIMITTEXT = 0x00C5;
const EM_SETPASSWORDCHAR = 0x00CC;
const EM_SETREADONLY = 0x00CF;
const EM_CANUNDO = 0x00C6;
const EM_UNDO = 0x00C7;
const WM_CUT = 0x0300;
const WM_COPY = 0x0301;
const WM_PASTE = 0x0302;
const WM_CLEAR = 0x0303;
const WM_UNDO = 0x0304;
const CB_SETEDITSEL = 0x0142;

const ES_PASSWORD = 0x0020;
const ES_READONLY = 0x0800;

/// Two positions in a text, counted in characters.
pub const Selection = struct { start: u32 = 0, end: u32 = 0 };

/// The answer of an edit control, or null for a message it does not handle here.
/// Partially implemented: the selection the user makes is not known, only that of the
/// program and where typing ends.
pub fn handle(hwnd: usize, msg: u32, wParam: usize, lParam: isize, wide: bool) ?isize {
    if ((msg < EM_GETSEL or msg > CB_SETEDITSEL) and (msg < WM_CUT or msg > WM_UNDO)) return null;
    var class_buf: [64]u8 = undefined;
    const class = message.copyControlClass(hwnd, &class_buf) orelse return null;
    const is_combo = message.isCombo(hwnd);
    if (is_combo and msg == CB_SETEDITSEL) {
        const ends: u32 = @truncate(@as(usize, @bitCast(lParam)));
        select(hwnd, @as(i16, @bitCast(@as(u16, @truncate(ends)))), @as(i16, @bitCast(@as(u16, @truncate(ends >> 16)))));
        return 1;
    }
    // One of these to a combo box was for the field inside it.
    if (!is_combo and !std.ascii.eqlIgnoreCase(class, "Edit")) return null;
    const info = user32.snapshotWindowInfo(hwnd) orelse return null;
    switch (msg) {
        EM_GETSEL => {
            const start, const end = .{ info.selection.start, info.selection.end };
            if (wParam != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(wParam))).* = start;
            if (lParam != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(@as(usize, @bitCast(lParam))))).* = end;
            return if (start | end > 0xFFFF) -1 else @as(i32, @bitCast(end << 16 | start));
        },
        EM_SETSEL => {
            select(hwnd, @bitCast(@as(u32, @truncate(wParam))), @bitCast(@as(u32, @truncate(@as(usize, @bitCast(lParam))))));
            return 1;
        },
        EM_SCROLLCARET => return 1, // `select` does it
        EM_GETLINECOUNT => {
            const text = user32.hwnd_texts.dupe(runtime.gpa(), hwnd);
            defer runtime.gpa().free(text);
            return @intCast(1 + std.mem.countScalar(u8, text, '\n'));
        },
        EM_REPLACESEL => {
            const text = user32.dupGuestText(runtime.gpa(), @bitCast(lParam), wide) orelse return 0;
            defer runtime.gpa().free(text);
            replaceSelection(hwnd, info.selection, text);
            return 0;
        },
        EM_LIMITTEXT => { // 0 is no limit, but the text store has one
            renderer.setControlLimit(info.id, if (wParam == 0) user32.max_text else @intCast(@min(wParam, user32.max_text)));
            return 1;
        },
        EM_SETPASSWORDCHAR => {
            _ = window.setStyleBit(hwnd, ES_PASSWORD, wParam != 0);
            return 1;
        },
        EM_CANUNDO => return @intFromBool(info.undoable),
        WM_CUT, WM_COPY, WM_PASTE, WM_CLEAR, WM_UNDO, EM_UNDO => {
            if (window.styleOf(hwnd) & user32.WS_VISIBLE == 0) {
                runHidden(hwnd, info.selection, msg);
                return 1;
            }
            renderer.editCommand(@bitCast(info.id), switch (msg) {
                WM_CUT => .cut,
                WM_COPY => .copy,
                WM_PASTE => .paste,
                WM_CLEAR => .delete,
                else => .undo,
            });
            return 1;
        },
        EM_SETREADONLY => {
            _ = window.setStyleBit(hwnd, ES_READONLY, wParam != 0);
            return 1;
        },
        else => return null,
    }
}

/// A command to a field the user does not see, whose selection is that of the program.
fn runHidden(hwnd: usize, selection: Selection, msg: u32) void {
    const text = user32.hwnd_texts.dupe(runtime.gpa(), hwnd);
    defer runtime.gpa().free(text);
    const from = text_utils.byteOffsetOfCodepoint(text, @min(selection.start, selection.end));
    const to = text_utils.byteOffsetOfCodepoint(text, @max(selection.start, selection.end));
    if (msg == WM_PASTE) {
        const pasted = clipboard.copyText() orelse return;
        defer runtime.gpa().free(pasted);
        return replaceSelection(hwnd, selection, pasted);
    }
    if (from == to or msg == WM_UNDO or msg == EM_UNDO) return;
    if (msg != WM_CLEAR) clipboard.setText(text[from..to]);
    if (msg != WM_COPY) replaceSelection(hwnd, selection, "");
}

/// A negative end is that of the text, a negative start the end of the old selection.
fn select(hwnd: usize, start: i32, end: i32) void {
    const info = user32.snapshotWindowInfo(hwnd) orelse return;
    const text = user32.hwnd_texts.dupe(runtime.gpa(), hwnd);
    defer runtime.gpa().free(text);
    const length: u32 = @intCast(text_utils.utf8CodepointCount(text));
    const new: Selection = if (start < 0)
        .{ .start = @min(info.selection.end, length), .end = @min(info.selection.end, length) }
    else
        .{ .start = @min(@as(u32, @intCast(start)), length), .end = if (end < 0) length else @min(@as(u32, @intCast(end)), length) };
    user32.updateWindowInfo(hwnd, .selection, new);
    renderer.selectControlText(info.id, text, new.start, new.end);
}

fn replaceSelection(hwnd: usize, selection: Selection, text: []const u8) void {
    const old = user32.hwnd_texts.dupe(runtime.gpa(), hwnd);
    defer runtime.gpa().free(old);
    const from = text_utils.byteOffsetOfCodepoint(old, @min(selection.start, selection.end));
    const to = text_utils.byteOffsetOfCodepoint(old, @max(selection.start, selection.end));
    const joined = std.mem.concat(runtime.gpa(), u8, &.{ old[0..from], text, old[to..] }) catch return;
    defer runtime.gpa().free(joined);
    window.showText(hwnd, joined);
    const caret: i32 = @intCast(text_utils.utf8CodepointCount(joined[0 .. from + text.len]));
    select(hwnd, caret, caret);
    message.textChanged(hwnd);
}

/// Where the caret is after a new text: at its start when the program set it, else at
/// the end of what the user typed.
pub fn textReplaced(hwnd: usize, typed: bool) void {
    if (user32.findWindowInfo(hwnd) == null) return;
    const text = if (typed) user32.hwnd_texts.dupe(runtime.gpa(), hwnd) else "";
    defer runtime.gpa().free(text);
    const caret: u32 = @intCast(text_utils.utf8CodepointCount(text));
    user32.updateWindowInfo(hwnd, .selection, .{ .start = caret, .end = caret });
    user32.updateWindowInfo(hwnd, .undoable, typed);
}

const testing = std.testing;

test "a hidden field cuts and pastes what the program selected" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const hwnd: usize = 0x1009B;
    user32.updateWindowInfo(hwnd, .id, 78);
    message.setControlClass(hwnd, "Edit");
    defer {
        message.releaseControlState(hwnd);
        user32.hwnd_texts.remove(hwnd);
        user32.removeWindowInfo(hwnd);
    }
    window.showText(hwnd, "3.14");
    _ = handle(hwnd, EM_SETSEL, 0, -1, true);
    try testing.expectEqual(@as(?isize, 1), handle(hwnd, WM_CUT, 0, 0, true));
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", user32.hwnd_texts.copy(hwnd, &buf));
    try testing.expectEqual(1, clipboard.IsClipboardFormatAvailable(1)); // CF_TEXT
    _ = handle(hwnd, WM_PASTE, 0, 0, true);
    _ = handle(hwnd, WM_PASTE, 0, 0, true);
    try testing.expectEqualStrings("3.143.14", user32.hwnd_texts.copy(hwnd, &buf));
}

test "a field selects, replaces and appends text" {
    const hwnd: usize = 0x1009A;
    user32.updateWindowInfo(hwnd, .id, 77);
    message.setControlClass(hwnd, "Edit");
    defer {
        message.releaseControlState(hwnd);
        user32.hwnd_texts.remove(hwnd);
        user32.removeWindowInfo(hwnd);
    }
    window.showText(hwnd, "<tag>");
    var buf: [64]u8 = undefined;
    try testing.expectEqual(@as(?isize, 0), handle(hwnd, EM_GETSEL, 0, 0, false));
    try testing.expectEqual(@as(?isize, 1), handle(hwnd, EM_SETSEL, 1, 4, false));
    try testing.expectEqual(@as(?isize, 0x0004_0001), handle(hwnd, EM_GETSEL, 0, 0, false));
    replaceSelection(hwnd, user32.snapshotWindowInfo(hwnd).?.selection, "b\u{e9}");
    try testing.expectEqualStrings("<b\u{e9}>", user32.hwnd_texts.copy(hwnd, &buf));
    try testing.expectEqual(@as(?isize, 0x0003_0003), handle(hwnd, EM_GETSEL, 0, 0, false));
    // All of it, then its end.
    _ = handle(hwnd, EM_SETSEL, 0, -1, false);
    try testing.expectEqual(@as(?isize, 0x0004_0000), handle(hwnd, EM_GETSEL, 0, 0, false));
    _ = handle(hwnd, EM_SETSEL, @bitCast(@as(isize, -1)), -1, false);
    replaceSelection(hwnd, user32.snapshotWindowInfo(hwnd).?.selection, "\r\nmore");
    try testing.expectEqualStrings("<b\u{e9}>\r\nmore", user32.hwnd_texts.copy(hwnd, &buf));
    try testing.expectEqual(@as(?isize, 2), handle(hwnd, EM_GETLINECOUNT, 0, 0, false));
    // More than the short slot of the store, and back.
    var long: [3000]u8 = @splat('x');
    long[2999] = '\n';
    replaceSelection(hwnd, .{ .start = 0, .end = 99 }, &long);
    try testing.expectEqual(@as(?isize, 3000 << 16 | 3000), handle(hwnd, EM_GETSEL, 0, 0, false));
    try testing.expectEqual(@as(i32, 3000), window.stub_GetWindowTextLengthA(hwnd));
    try testing.expectEqual(@as(?isize, 2), handle(hwnd, EM_GETLINECOUNT, 0, 0, false));
    replaceSelection(hwnd, .{ .start = 1, .end = 3000 }, "");
    try testing.expectEqualStrings("x", user32.hwnd_texts.copy(hwnd, &buf));
    _ = handle(hwnd, EM_SETREADONLY, 1, 0, false);
    try testing.expectEqual(@as(u32, ES_READONLY), window.styleOf(hwnd) & ES_READONLY);
}
