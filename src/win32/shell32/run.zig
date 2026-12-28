//! The Run dialog of the shell.
const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const x86_memory = @import("../../x86/memory.zig");
const w32 = @import("../constants.zig");
const shared = @import("../shared.zig");
const process = @import("../kernel32/process.zig");
const dialogs = @import("../comdlg32/dialogs.zig");
const user32 = @import("../user32/state.zig");
const dialog = @import("../user32/dialog.zig");
const message = @import("../user32/message.zig");
const window = @import("../user32/window.zig");
const template = @import("../user32/template.zig");
const icons = @import("icons.zig");
const renderer = @import("../../gui/renderer.zig");

const id_ok = 1;
const id_cancel = 2;
const id_icon = 12297;
const id_text = 12289;
const id_line = 12298;
const id_browse = 12288;
const RFF_NOBROWSE = 1;
const max_text = 260;

const Request = struct { icon: usize, directory: usize };

/// Asks for a command line and starts it. The texts are wide, as in Windows NT.
/// Implementation status: Partially implemented (no list of earlier commands, documents and
/// folders do not open, and the owner is not asked)
pub fn RunFileDlg(hwndOwner: usize, hIcon: usize, lpstrDirectory: usize, lpstrTitle: usize, lpstrDescription: usize, uFlags: u32) callconv(w32cc.WINAPI) void {
    var title_buf: [256]u8 = undefined;
    var text_buf: [600]u8 = undefined;
    const title = if (lpstrTitle != 0) user32.guestText(lpstrTitle, true, &title_buf) else "Run";
    const text = if (lpstrDescription != 0) user32.guestText(lpstrDescription, true, &text_buf) else "Type the name of a program, folder, document, or Internet resource, and Windows will open it for you.";
    var buf: [2048]u8 = undefined;
    const data = layOut(&buf, title, text, uFlags & RFF_NOBROWSE == 0) catch return;
    const icon = if (hIcon != 0) hIcon else icons.handleOf(.program, false);
    _ = dialog.runHosted(0, data, hwndOwner, Request{ .icon = icon, .directory = lpstrDirectory }, opened, &command);
}

fn layOut(buf: []u8, title: []const u8, text: []const u8, can_browse: bool) ![]const u8 {
    const SS_ICON = 3;
    const SS_NOPREFIX = 0x80;
    const WS_VSCROLL = 0x0020_0000;
    const CBS_DROPDOWN = 2;
    const CBS_AUTOHSCROLL = 0x40;
    const shown = user32.WS_VISIBLE;
    const pressed = shown | template.WS_TABSTOP;
    var out: std.Io.Writer = .fixed(buf);
    try template.begin(&out, .{ 227, 95 }, if (can_browse) 7 else 6, title);
    try template.item(&out, shown | SS_ICON, .{ 7, 11, 18, 20 }, id_icon, "Static", "");
    try template.item(&out, shown | SS_NOPREFIX, .{ 36, 11, 182, 18 }, id_text, "Static", text);
    try template.item(&out, shown, .{ 7, 39, 24, 10 }, 0xFFFF, "Static", "&Open:");
    try template.item(&out, pressed | WS_VSCROLL | CBS_DROPDOWN | CBS_AUTOHSCROLL, .{ 36, 37, 183, 100 }, id_line, "ComboBox", "");
    try template.item(&out, pressed | 1, .{ if (can_browse) 62 else 116, 74, 50, 14 }, id_ok, "Button", "OK");
    try template.item(&out, pressed, .{ if (can_browse) 116 else 170, 74, 50, 14 }, id_cancel, "Button", "Cancel");
    if (can_browse) try template.item(&out, pressed, .{ 170, 74, 50, 14 }, id_browse, "Button", "&Browse...");
    return out.buffered();
}

/// Where the command that runs starts, until its dialog has gone.
var directory: usize = 0;

fn opened(request: Request, hwnd: usize) void {
    directory = request.directory;
    _ = message.SendMessageA(user32.childWithId(hwnd, id_icon), 0x0170, request.icon, 0); // STM_SETICON
    dialog.focusFirst(hwnd);
}

fn command(hwnd: usize, id: usize) void {
    switch (id) {
        id_ok => if (start(hwnd)) {
            _ = dialog.EndDialog(hwnd, 1);
        },
        id_cancel => _ = dialog.EndDialog(hwnd, 0),
        id_browse => browse(hwnd),
        else => {},
    }
}

/// Starts what the line says. False, after telling why, when it does not.
fn start(hwnd: usize) bool {
    const line_size = max_text * 2;
    const STARTUPINFO_size = 68;
    const size = line_size + STARTUPINFO_size + 16; // and PROCESS_INFORMATION
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(size) orelse return false);
    defer shared.raw_free(memory);
    @memset(memory[0..size], 0);
    const address = x86_memory.hostToGuest(@intFromPtr(memory));
    if (message.getWindowText(user32.childWithId(hwnd, id_line), address, max_text, true) <= 0) return false;
    var line_buf: [512]u8 = undefined;
    const line = user32.guestText(address, true, &line_buf);
    std.mem.writeInt(u32, memory[line_size..][0..4], STARTUPINFO_size, .little);
    if (process.CreateProcessW(0, address, 0, 0, 0, 0, 0, directory, @ptrCast(memory + line_size), @ptrCast(memory + line_size + STARTUPINFO_size)) != 0) return true;
    var text: [1024]u8 = undefined;
    const said = std.mem.print(&text, "Cannot find the file '{s}' (or one of its components). Make sure the path and filename are correct and that all required libraries are available.", .{line}) catch return false;
    _ = renderer.showMessageBoxTyped(line, said, 0x10); // MB_ICONSTOP
    return false;
}

/// Puts a program the user picks on the line.
fn browse(hwnd: usize) void {
    const filter = "Programs\x00*.exe;*.com;*.bat;*.cmd\x00All Files\x00*.*\x00\x00";
    const size = @sizeOf(w32.OPENFILENAMEA);
    const memory: [*]u8 = @ptrCast(shared.raw_alloc(size + filter.len + max_text) orelse return);
    defer shared.raw_free(memory);
    @memset(memory[0 .. size + filter.len + max_text], 0);
    @memcpy(memory[size..][0..filter.len], filter);
    const address = x86_memory.hostToGuest(@intFromPtr(memory));
    const request: *align(1) w32.OPENFILENAMEA = @ptrCast(memory);
    request.lStructSize = size;
    request.hwndOwner = @intCast(hwnd);
    request.lpstrFilter = @intCast(address + size);
    request.lpstrFile = @intCast(address + size + filter.len);
    request.nMaxFile = max_text;
    request.Flags = 0x1000 | 0x4; // OFN_FILEMUSTEXIST, OFN_HIDEREADONLY
    if (dialogs.GetOpenFileNameA(address) == 0) return;
    var buf: [max_text]u8 = undefined;
    window.showText(user32.childWithId(hwnd, id_line), user32.guestText(address + size + filter.len, false, &buf));
}

test "the Run dialog has its Browse button only when asked for" {
    const testing = std.testing;
    var buf: [2048]u8 = undefined;
    for ([_]bool{ true, false }) |with| {
        const json = (try @import("../../loader/dialog_parser.zig").parseDialogData(testing.allocator, try layOut(&buf, "Create New Task", "Type it.", with))).?;
        defer testing.allocator.free(json);
        try testing.expect(std.mem.find(u8, json, "Create New Task") != null);
        try testing.expectEqual(with, std.mem.find(u8, json, "&Browse") != null);
    }
}
