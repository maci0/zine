const std = @import("std");
const trace = @import("../../trace.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const renderer = if (@import("builtin").target.os.tag != .windows) @import("../../gui/renderer.zig") else struct {
    pub fn openFileDialog(_: anytype, _: bool) void {}
    pub fn openColorDialog(_: anytype) void {}
    pub fn openFontDialog(_: []const u8, _: i32, _: bool, _: bool) void {}
    pub fn openPrintDialog(_: i32, _: i32, _: i32, _: i32, _: i32) void {}
    pub fn openFindDialog(_: []const u8, _: []const u8, _: bool) void {}
    pub fn openPageSetupDialog(_: i32, _: i32, _: i32, _: i32, _: i32, _: i32, _: i32, _: []const u8) void {}
    pub fn closeCommonDialog() void {}
    pub fn closeFindDialog() void {}
    pub var on_file_uploaded: ?*const fn ([]const u8) void = null;
    pub var on_cancel_dialog: ?*const fn () void = null;
    pub var on_color_selected: ?*const fn (u32) void = null;
    pub var on_font_chosen: ?*const fn ([]const u8, i32, bool, bool) void = null;
    pub var on_print_chosen: ?*const fn (i32, i32, i32) void = null;
    pub var on_find_action: ?*const fn ([]const u8, []const u8, []const u8, bool, bool) void = null;
    pub var on_page_setup_chosen: ?*const fn (i32, i32, i32, i32, i32, i32, i32) void = null;
};
const kernel32 = @import("../kernel32.zig");
const json_escape = @import("../../json_escape.zig");
const runtime = @import("../../runtime.zig");
const user32_state = @import("../user32/state.zig");
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");

/// Guards every dialog result below (the `pending_*` slots and
/// dialog_cancelled). The guest thread resets and polls them while FLTK/web
/// backend threads store the outcomes from their own threads.
var dlg_result_mutex: runtime.Mutex = .{};

/// Woken after every store to those slots.
var dlg_result_event: runtime.Condition = .{};

var dialog_cancelled: bool = false;
var pending_file_path: ?[]const u8 = null;
var pending_color: ?u32 = null;
var pending_font: ?FontResult = null;
var pending_print: ?PrintResult = null;
var pending_page_setup: ?PageSetupResult = null;

const FontResult = struct { face: [33]u8, len: usize, size: i32, bold: bool, italic: bool };
const PrintResult = struct { from: i32, to: i32, copies: i32 };
const PageSetupResult = struct { left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32 };

const file_path_allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.page_allocator;

/// Clears `pending` and the cancel flag before a dialog opens.
fn resetResult(pending: anytype) void {
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    pending.* = null;
    dialog_cancelled = false;
}

fn storeResult(pending: anytype, result: anytype) void {
    defer dlg_result_event.broadcast();
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    pending.* = result;
}

/// Takes the result out under the lock, so the guest write-back never reads
/// fields a host-thread callback is storing.
fn takeResult(pending: anytype) @TypeOf(pending.*) {
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    defer pending.* = null;
    return pending.*;
}

fn dialogDone(pending: anytype) bool {
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    return pending.* != null or dialog_cancelled;
}

/// Blocks an open modal dialog's caller until `handler`, installed as the
/// renderer callback `callback_name`, fills `pending` or the user cancels.
fn waitForDialog(comptime callback_name: []const u8, handler: anytype, pending: anytype) void {
    const callback = &@field(renderer, callback_name);
    const prev_callback = callback.*;
    const prev_cancel = renderer.on_cancel_dialog;
    callback.* = handler;
    renderer.on_cancel_dialog = &handleCancelDialog;
    while (true) {
        const seen = dlg_result_event.current();
        if (dialogDone(pending)) break;
        _ = dlg_result_event.idle(seen, null, 10 * std.time.ns_per_ms);
    }
    callback.* = prev_callback;
    renderer.on_cancel_dialog = prev_cancel;
}

fn handleCancelDialog() void {
    defer dlg_result_event.broadcast();
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    dialog_cancelled = true;
}

fn handleFileUploaded(path: []const u8) void {
    defer dlg_result_event.broadcast();
    dlg_result_mutex.lock();
    defer dlg_result_mutex.unlock();
    const owned = file_path_allocator.dupe(u8, path) catch return;
    clearPendingFilePathLocked();
    pending_file_path = owned;
}

fn clearPendingFilePathLocked() void {
    if (pending_file_path) |p| file_path_allocator.free(p);
    pending_file_path = null;
}

test "page setup opens with the margins given under PSD_MARGINS, else an inch" {
    const given = [4]i32{ 0, 1, 2, 3 };
    try std.testing.expectEqual(given, initialMargins(PSD_MARGINS, given));
    try std.testing.expectEqual(@as([4]i32, @splat(1000)), initialMargins(0, given));
    try std.testing.expectEqual(@as([4]i32, @splat(2540)), initialMargins(PSD_INHUNDREDTHSOFMILLIMETERS, given));
}

test "file dialog paths own borrowed input and release replaced results" {
    defer clearPendingFilePathLocked();
    var input = "drive_c/first.txt".*;
    handleFileUploaded(&input);
    @memset(&input, 'x');
    try std.testing.expectEqualStrings("drive_c/first.txt", pending_file_path.?);

    for (0..128) |_| {
        handleFileUploaded("drive_c/replacement.txt");
    }
    const taken = takeResult(&pending_file_path).?;
    defer file_path_allocator.free(taken);
    try std.testing.expect(pending_file_path == null);
    try std.testing.expectEqualStrings("drive_c/replacement.txt", taken);

    handleFileUploaded("drive_c/next.txt");
    clearPendingFilePathLocked();
    try std.testing.expect(pending_file_path == null);
    try std.testing.expectEqualStrings("drive_c/replacement.txt", taken);
    try std.testing.expect(takeResult(&pending_file_path) == null);
}

/// Upper bound on the default-extension scan. The guest string is read as
/// plain bytes, so the walk stops at the bound if the NUL is missing.
const max_def_ext_chars: usize = 32;

fn defExtA(ptr: u32) ?[]const u8 {
    if (ptr == 0) return null;
    const ext = trace.c_span(ptr);
    return if (ext.len > 0) ext else null;
}

fn defExtW(ptr: u32) ?[]const u16 {
    if (ptr == 0) return null;
    const ext = @as([*]const u16, @ptrFromInt(trace.addr(ptr)));
    var len: usize = 0;
    while (len < max_def_ext_chars and ext[len] != 0) : (len += 1) {}
    return if (len > 0) ext[0..len] else null;
}

fn commonFileDialog(comptime C: type, lpofn_ptr: usize, is_save: bool) i32 {
    {
        dlg_result_mutex.lock();
        defer dlg_result_mutex.unlock();
        clearPendingFilePathLocked();
        dialog_cancelled = false;
    }

    const ofn: ?*align(1) w32.OPENFILENAMEA = @ptrFromInt(trace.addr(lpofn_ptr));
    const filters_json = if (ofn) |o| if (o.lpstrFilter != 0) parseFilterString(C, o.lpstrFilter) else null else null;
    defer if (filters_json) |f| std.heap.page_allocator.free(f);

    renderer.openFileDialog(filters_json, is_save);

    waitForDialog("on_file_uploaded", &handleFileUploaded, &pending_file_path);
    renderer.closeCommonDialog();

    const path = takeResult(&pending_file_path) orelse return 0;
    defer file_path_allocator.free(path);
    const o = ofn orelse return 0;
    if (!storeFileName(C, o, path)) return 0;
    if ((o.Flags & w32.OFN_ENABLEHOOK) != 0 and o.lpfnHook != 0) {
        // The structure's own address, so a hook that edits it is seen.
        _ = @import("../com.zig").callGuest(o.lpfnHook, .{ 0xBEEF, w32.WM_INITDIALOG, 0, lpofn_ptr });
    }
    return 1;
}

/// Writes the chosen host path (UTF-8) to the caller's file and title
/// buffers in the API's character set. False when the file buffer is too
/// small, leaving it untouched.
fn storeFileName(comptime C: type, ofn: *align(1) w32.OPENFILENAMEA, path: []const u8) bool {
    const text = file_path_allocator.alloc(C, path.len + 1 + max_def_ext_chars + 1) catch return false;
    defer file_path_allocator.free(text);
    var len = if (C == u8) ansi.fromUtf8(path, text[0..path.len]).len else text_utils.utf8ToWide(path, text[0..path.len]);
    std.mem.replaceScalar(C, text[0..len], '/', '\\');
    const file_offset = if (std.mem.findScalarLast(C, text[0..len], '\\')) |i| i + 1 else 0;

    const def_ext = if (C == u8) defExtA(ofn.lpstrDefExt) else defExtW(ofn.lpstrDefExt);
    if (def_ext) |ext| {
        const kept = ext[0..@min(ext.len, max_def_ext_chars)];
        if (std.mem.findScalar(C, text[file_offset..len], '.') == null and len + 1 + kept.len < ofn.nMaxFile) {
            text[len] = '.';
            @memcpy(text[len + 1 ..][0..kept.len], kept);
            len += 1 + kept.len;
        }
    }
    text[len] = 0;
    if (ofn.lpstrFile == 0 or len >= ofn.nMaxFile or len > std.math.maxInt(u16)) return false;
    @memcpy(@as([*]C, @ptrFromInt(trace.addr(ofn.lpstrFile))), text[0 .. len + 1]);

    const name = text[file_offset..len];
    ofn.nFileOffset = @intCast(file_offset);
    ofn.nFileExtension = @intCast(if (std.mem.findScalarLast(C, name, '.')) |i| file_offset + i + 1 else 0);
    if (ofn.lpstrFileTitle != 0 and name.len < ofn.nMaxFileTitle) {
        @memcpy(@as([*]C, @ptrFromInt(trace.addr(ofn.lpstrFileTitle))), text[file_offset .. len + 1]);
    }
    return true;
}

/// Creates an Open dialog box that lets the user specify the drive, directory, and the name of a file or set of files to be opened.
/// Implementation status: Partially implemented (delegates to the host browser's file dialog)
pub fn GetOpenFileNameA(lpofn_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMDLG32: GetOpenFileNameA({x})\n", .{lpofn_ptr});
    return commonFileDialog(u8, lpofn_ptr, false);
}

/// Creates a Save dialog box that lets the user specify the drive, directory, and name of a file to save.
/// Implementation status: Partially implemented (delegates to the host browser's file dialog)
pub fn GetSaveFileNameA(lpofn_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMDLG32: GetSaveFileNameA({x})\n", .{lpofn_ptr});
    return commonFileDialog(u8, lpofn_ptr, true);
}

/// Creates an Open dialog box that lets the user specify the drive, directory, and the name of a file or set of files to be opened (Unicode version).
/// Implementation status: Partially implemented (delegates to the host browser's file dialog)
pub fn GetOpenFileNameW(lpofn_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMDLG32: GetOpenFileNameW({x})\n", .{lpofn_ptr});
    return commonFileDialog(u16, lpofn_ptr, false);
}

/// Creates a Save dialog box that lets the user specify the drive, directory, and name of a file to save (Unicode version).
/// Implementation status: Partially implemented (delegates to the host browser's file dialog)
pub fn GetSaveFileNameW(lpofn_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("COMDLG32: GetSaveFileNameW({x})\n", .{lpofn_ptr});
    return commonFileDialog(u16, lpofn_ptr, true);
}

fn handleColorSelected(color: u32) void {
    storeResult(&pending_color, color);
}

/// Creates a Color dialog box that lets the user select a color.
/// Implementation status: Host color chooser (FLTK Fl_Color_Chooser / web).
pub fn ChooseColorA(lpcc_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (lpcc_ptr == 0) return 0;
    const cc = @as([*]u8, @ptrFromInt(trace.addr(lpcc_ptr)));
    const initial = @as(*align(1) const u32, @ptrCast(cc + 12)).*; // rgbResult
    if (trace.enable_tracing) trace.print("COMDLG32: ChooseColorA(initial={x})\n", .{initial});

    resetResult(&pending_color);
    renderer.openColorDialog(initial & 0xFFFFFF);

    waitForDialog("on_color_selected", &handleColorSelected, &pending_color);
    // The color chooser's own cache, not the modal one: closeDialog would
    // leave the cache to replay the answered chooser.
    renderer.closeCommonDialog();

    if (takeResult(&pending_color)) |color| {
        @as(*align(1) u32, @ptrCast(cc + 12)).* = color & 0xFFFFFF; // rgbResult
        if (trace.enable_tracing) trace.print("COMDLG32: ChooseColorA -> {x} (ok)\n", .{color});
        return 1;
    }
    if (trace.enable_tracing) trace.print("COMDLG32: ChooseColorA -> 0 (cancelled)\n", .{});
    return 0;
}

// CHOOSEFONT Flags (CF_*) and nFontType bits used by ChooseFontA/W.
const CF_LIMITSIZE: u32 = 0x00002000;
const SCREEN_FONTTYPE: u16 = 0x0001;
const BOLD_FONTTYPE: u16 = 0x0100;
const ITALIC_FONTTYPE: u16 = 0x0200;
// PRINTDLG Flags (PD_*) used by PrintDlgA/W.
const PD_RETURNDEFAULT: u32 = 0x00000400;
const PD_RETURNDC: u32 = 0x00000100;

fn handleFontChosen(face: []const u8, size: i32, bold: bool, italic: bool) void {
    var result = FontResult{ .face = undefined, .len = @min(face.len, 32), .size = size, .bold = bold, .italic = italic };
    @memcpy(result.face[0..result.len], face[0..result.len]);
    storeResult(&pending_font, result);
}

/// Shared ChooseFont core. CHOOSEFONT layout (32-bit):
///   +0 lStructSize, +4 hwndOwner, +8 hDC, +12 lpLogFont, +16 iPointSize
///   (1/10 pt), +20 Flags, +24 rgbColors, +28 lCustData, +32 lpfnHook,
///   +36 lpTemplateName, +40 hInstance, +44 lpszStyle, +48 nFontType (u16),
///   +52 nSizeMin, +56 nSizeMax.
/// LOGFONT layout: +0 lfHeight, +4 lfWidth, +16 lfWeight, +20 lfItalic,
///   +28 lfFaceName (A: char[32], W: WCHAR[32]).
/// Point size shown by ChooseFont, in points. A positive iPointSize (tenths of
/// a point) wins; otherwise the size is derived from lfHeight at 96 dpi, where
/// a negative height is a character height and a positive one a cell height.
/// lfHeight is a guest i32, so the 72/96 conversion runs in i64: the i32
/// product wraps past about 29.8 million and reports a negative size, which the
/// clamp below then forces to 1 pt.
pub fn chooseFontPointSize(ipt_size: i32, lf_height: i32) i32 {
    if (ipt_size > 0) return @intCast(@divTrunc(@as(i64, ipt_size), 10));
    const px: i64 = if (lf_height < 0) -@as(i64, lf_height) else lf_height;
    return @intCast(std.math.clamp(@divTrunc(px * 72, 96), 1, std.math.maxInt(i32)));
}

/// Write-back conversions for a chosen point size, saturating to i32.
/// The host dialog hands back any positive i32 point size (the web client
/// is not bounded to the dialog's 72pt display clamp), so size*96 and
/// size*10 in i32 would wrap or trap for size past about 22M / 214M.
pub fn fontSizeToLfHeight(size_pt: i32) i32 {
    const px: i64 = std.math.clamp(-@divTrunc(@as(i64, size_pt) * 96, 72), std.math.minInt(i32), std.math.maxInt(i32));
    return @intCast(px);
}

pub fn fontSizeToIpt(size_pt: i32) i32 {
    const ipt: i64 = std.math.clamp(@as(i64, size_pt) * 10, std.math.minInt(i32), std.math.maxInt(i32));
    return @intCast(ipt);
}

/// `wide` selects UTF-16LE face names (LOGFONTW / CHOOSEFONTW); the numeric
/// fields are layout-identical.
fn commonChooseFont(lpcf_ptr: usize, wide: bool) i32 {
    if (lpcf_ptr == 0) return 0;
    const cf = @as([*]u8, @ptrFromInt(trace.addr(lpcf_ptr)));
    const lp_logfont = @as(*align(1) const u32, @ptrCast(cf + 12)).*;
    const ipt_size = @as(*align(1) const i32, @ptrCast(cf + 16)).*;
    const flags = @as(*align(1) const u32, @ptrCast(cf + 20)).*;
    const nsize_min = @as(*align(1) const i32, @ptrCast(cf + 52)).*;
    const nsize_max = @as(*align(1) const i32, @ptrCast(cf + 56)).*;

    var face_buf: [32]u8 = @as([32]u8, @splat(0));
    var face_len: usize = 0;
    var lf_height: i32 = 0;
    var lf_weight: i32 = 0;
    var lf_italic: u8 = 0;
    if (lp_logfont != 0) {
        const lf = @as([*]const u8, @ptrFromInt(trace.addr(lp_logfont)));
        lf_height = @as(*align(1) const i32, @ptrCast(lf + 0)).*;
        lf_weight = @as(*align(1) const i32, @ptrCast(lf + 16)).*;
        lf_italic = @as(*align(1) const u8, @ptrCast(lf + 20)).*;
        if (wide) {
            const wface: [*]const u16 = @ptrCast(@alignCast(lf + 28));
            while (face_len < 32 and wface[face_len] != 0) : (face_len += 1) {
                face_buf[face_len] = if (wface[face_len] < 128) @intCast(wface[face_len]) else '?';
            }
        } else {
            while (face_len < 32 and lf[28 + face_len] != 0) : (face_len += 1) {
                face_buf[face_len] = lf[28 + face_len];
            }
        }
    }
    if (face_len == 0) {
        @memcpy(face_buf[0.."MS Sans Serif".len], "MS Sans Serif");
        face_len = "MS Sans Serif".len;
    }
    if (trace.enable_tracing) trace.print("COMDLG32: ChooseFont(face='{s}')\n", .{face_buf[0..face_len]});

    // Point size: prefer iPointSize (1/10 pt), else derive from lfHeight at 96 dpi.
    var pt: i32 = std.math.clamp(chooseFontPointSize(ipt_size, lf_height), 1, 72);
    if ((flags & CF_LIMITSIZE) != 0 and nsize_max >= nsize_min and nsize_max > 0) {
        const lo = @divTrunc(nsize_min, 10);
        const hi = @divTrunc(nsize_max, 10);
        if (pt < lo) pt = lo;
        if (pt > hi) pt = hi;
        if (pt < 1) pt = 1;
    }

    resetResult(&pending_font);
    renderer.openFontDialog(face_buf[0..face_len], pt, lf_weight >= 600, lf_italic != 0);

    waitForDialog("on_font_chosen", &handleFontChosen, &pending_font);
    renderer.closeCommonDialog();

    if (takeResult(&pending_font)) |fr| {
        // Write the chosen font back into the caller's LOGFONT.
        if (lp_logfont != 0) {
            const lf = @as([*]u8, @ptrFromInt(trace.addr(lp_logfont)));
            // i64 like chooseFontPointSize: pending size reaches here from
            // the host dialog unclamped (the web client may send any
            // positive i32), and `pending * 96` in i32 wraps past ~22M pt.
            // Saturate to the i32 LOGFONT/CHOOSEFONT fields instead.
            @as(*align(1) i32, @ptrCast(lf + 0)).* = fontSizeToLfHeight(fr.size); // lfHeight
            @as(*align(1) i32, @ptrCast(lf + 4)).* = 0; // lfWidth
            @as(*align(1) i32, @ptrCast(lf + 16)).* = if (fr.bold) 700 else 400; // lfWeight
            @as(*align(1) u8, @ptrCast(lf + 20)).* = if (fr.italic) 1 else 0; // lfItalic
            const flen = @min(fr.len, 31);
            if (wide) {
                const wface: [*]u16 = @ptrCast(@alignCast(lf + 28));
                for (0..flen) |i| wface[i] = fr.face[i];
                @memset(wface[flen..32], 0);
            } else {
                @memcpy(lf[28..][0..flen], fr.face[0..flen]);
                @memset(lf[28 + flen .. 60], 0);
            }
        }
        @as(*align(1) i32, @ptrCast(cf + 16)).* = fontSizeToIpt(fr.size); // iPointSize
        var nft: u16 = SCREEN_FONTTYPE;
        if (fr.bold) nft |= BOLD_FONTTYPE;
        if (fr.italic) nft |= ITALIC_FONTTYPE;
        @as(*align(1) u16, @ptrCast(cf + 48)).* = nft; // nFontType
        if (trace.enable_tracing) trace.print("COMDLG32: ChooseFont -> '{s}' {d}pt (ok)\n", .{ fr.face[0..fr.len], fr.size });
        return 1;
    }
    if (trace.enable_tracing) trace.print("COMDLG32: ChooseFont -> 0 (cancelled)\n", .{});
    return 0;
}

/// Creates a Font dialog box that lets the user choose attributes for a logical font (ANSI).
/// Implementation status: Host font chooser (FLTK / web).
pub fn ChooseFontA(lpcf: usize) callconv(w32cc.WINAPI) i32 {
    return commonChooseFont(lpcf, false);
}

/// Creates a Font dialog box that lets the user choose attributes for a logical font (Unicode).
/// Implementation status: Host font chooser (FLTK / web).
pub fn ChooseFontW(lpcf: usize) callconv(w32cc.WINAPI) i32 {
    return commonChooseFont(lpcf, true);
}

fn handlePrintChosen(from_page: i32, to_page: i32, copies: i32) void {
    storeResult(&pending_print, PrintResult{ .from = from_page, .to = to_page, .copies = copies });
}

/// Shared PrintDlg core. PRINTDLGA layout (32-bit):
///   +0 lStructSize, +4 hwndOwner, +8 hDevMode, +12 hDevNames, +16 hDC,
///   +20 Flags, +24 nFromPage (u16), +26 nToPage, +28 nMinPage, +30 nMaxPage,
///   +32 nCopies, +36 hInstance, +40 lCustData, +44 lpfnPrintHook, ...
/// The A and W forms share one numeric layout; the template-name string
/// pointers differ but are never read.
fn commonPrintDlg(lppd_ptr: usize) i32 {
    if (lppd_ptr == 0) return 0;
    const pd = @as([*]u8, @ptrFromInt(trace.addr(lppd_ptr)));
    const flags = @as(*align(1) const u32, @ptrCast(pd + 20)).*;

    // PD_RETURNDEFAULT: report the default printer without showing the dialog.
    if ((flags & PD_RETURNDEFAULT) != 0) {
        if (trace.enable_tracing) trace.print("COMDLG32: PrintDlg -> 1 (default printer, no UI)\n", .{});
        return 1;
    }

    const from_page = @as(*align(1) const u16, @ptrCast(pd + 24)).*;
    const to_page = @as(*align(1) const u16, @ptrCast(pd + 26)).*;
    const min_page = @as(*align(1) const u16, @ptrCast(pd + 28)).*;
    const max_page = @as(*align(1) const u16, @ptrCast(pd + 30)).*;
    const copies = @as(*align(1) const u16, @ptrCast(pd + 32)).*;
    if (trace.enable_tracing) trace.print("COMDLG32: PrintDlg(pages={d}-{d}/{d}-{d}, copies={d})\n", .{ from_page, to_page, min_page, max_page, copies });

    resetResult(&pending_print);
    renderer.openPrintDialog(from_page, to_page, min_page, max_page, copies);

    waitForDialog("on_print_chosen", &handlePrintChosen, &pending_print);
    renderer.closeCommonDialog();

    if (takeResult(&pending_print)) |pr| {
        @as(*align(1) u16, @ptrCast(pd + 24)).* = std.math.lossyCast(u16, pr.from); // nFromPage
        @as(*align(1) u16, @ptrCast(pd + 26)).* = std.math.lossyCast(u16, pr.to); // nToPage
        @as(*align(1) u16, @ptrCast(pd + 32)).* = std.math.lossyCast(u16, pr.copies); // nCopies
        if ((flags & PD_RETURNDC) != 0) {
            // Return a dummy printer DC (nonzero handle).
            @as(*align(1) u32, @ptrCast(pd + 16)).* = 1; // hDC
        }
        if (trace.enable_tracing) trace.print("COMDLG32: PrintDlg -> pages={d}-{d} copies={d} (ok)\n", .{ pr.from, pr.to, pr.copies });
        return 1;
    }
    if (trace.enable_tracing) trace.print("COMDLG32: PrintDlg -> 0 (cancelled)\n", .{});
    return 0;
}

/// Displays a Print dialog box or a Print Setup dialog box (ANSI).
/// Implementation status: Host print dialog (FLTK / web).
pub fn PrintDlgA(lppd: usize) callconv(w32cc.WINAPI) i32 {
    return commonPrintDlg(lppd);
}

/// Displays a Print dialog box or a Print Setup dialog box (Unicode).
/// Implementation status: Host print dialog (FLTK / web).
pub fn PrintDlgW(lppd: usize) callconv(w32cc.WINAPI) i32 {
    return commonPrintDlg(lppd);
}

/// The JSON output is ASCII, so a wide code unit above 127 is reported as '?'.
fn filterChar(comptime C: type, wc: C) u8 {
    if (C == u16) return if (wc < 128) @intCast(wc) else '?';
    return wc;
}

/// Parse a Win32 lpstrFilter (double-null-terminated pairs: "desc\0pattern\0...\0\0")
/// Returns a JSON array string like: ["Text Documents (*.txt)","All Files (*.*)"]
fn parseFilterString(comptime C: type, filter_ptr: usize) ?[]const u8 {
    const ptr: [*]const C = @ptrFromInt(trace.addr(filter_ptr));
    var result: std.ArrayList(u8) = .empty;
    const alloc = std.heap.page_allocator;

    result.appendSlice(alloc, "[") catch return null;
    var pos: usize = 0;
    var first = true;
    const max_len: usize = 4096; // safety limit

    while (pos < max_len) {
        // Read description (null-terminated)
        const desc_start = pos;
        while (pos < max_len and ptr[pos] != 0) : (pos += 1) {}
        if (pos == desc_start) break; // empty string = end of list
        const desc = ptr[desc_start..pos];
        pos += 1;

        // Read pattern (null-terminated)
        while (pos < max_len and ptr[pos] != 0) : (pos += 1) {}
        pos += 1;

        if (!first) result.appendSlice(alloc, ",") catch return null;
        first = false;
        result.appendSlice(alloc, "\"") catch return null;
        // JSON-escape the description. A failed append used to leave the
        // description half-written and still hand the dialog a filter list
        // that parsed as valid JSON, so a name the guest set disappeared.
        var folded: [4096]u8 = undefined;
        for (desc, 0..) |wc, i| folded[i] = filterChar(C, wc);
        json_escape.jsonEscapeAppend(alloc, &result, folded[0..desc.len]) catch return null;
        result.appendSlice(alloc, "\"") catch return null;
    }

    result.appendSlice(alloc, "]") catch return null;
    return result.items;
}

// --- FindTextA / ReplaceTextA (modeless find/replace dialog) ---
// FINDREPLACEA layout (32-bit): +0 lStructSize, +4 hwndOwner, +8 hInstance,
// +12 Flags, +16 lpstrFindWhat, +20 lpstrReplaceWith, +24 wFindWhatLen (u16),
// +26 wReplaceWithLen (u16), +28 lCustData, +32 lpfnHook, +36 lpTemplateName.
// The dialog is MODELESS: FindTextA/ReplaceTextA return a dialog hwnd and the
// app keeps pumping messages. When the user acts, we fill the caller's
// FINDREPLACEA and post the registered FINDMSGSTRING message to the owner.
const FR_DOWN: u32 = 0x00000001;
const FR_MATCHCASE: u32 = 0x00000004;
const FR_FINDNEXT: u32 = 0x00000008;
const FR_REPLACE: u32 = 0x00000010;
const FR_REPLACEALL: u32 = 0x00000020;
const FR_DIALOGTERM: u32 = 0x00000040;

var find_pfr: usize = 0; // guest FINDREPLACEA pointer (kept alive by the app)
var find_owner: usize = 0;
var find_is_replace: bool = false;
var find_msg: u32 = 0; // registered FINDMSGSTRING id
var find_hwnd: usize = 0;

fn findWriteBackAndNotify(action: []const u8, find_text: []const u8, replace_text: []const u8, match_case: bool, search_down: bool) void {
    if (find_pfr == 0) return;
    const guest_pfr = find_pfr;
    const pfr = @as([*]u8, @ptrFromInt(trace.addr(guest_pfr)));
    const flags = @as(*align(1) const u32, @ptrCast(pfr + 12)).*;
    const lpstr_find = @as(*align(1) const u32, @ptrCast(pfr + 16)).*;
    const lpstr_repl = @as(*align(1) const u32, @ptrCast(pfr + 20)).*;
    const find_cap = @as(*align(1) const u16, @ptrCast(pfr + 24)).*;
    const repl_cap = @as(*align(1) const u16, @ptrCast(pfr + 26)).*;

    var new_flags: u32 = undefined;
    if (std.mem.eql(u8, action, "close")) {
        // The find dialog's own close, not the modal one: renderer.closeDialog
        // would drop whatever modal dialog is cached behind it.
        renderer.closeFindDialog();
        // The owner drops its dialog handle and may free the structure.
        find_pfr = 0;
        new_flags = flags & (FR_DOWN | FR_MATCHCASE) | FR_DIALOGTERM;
    } else {
        writeFindField(lpstr_find, find_cap, find_text);
        // FindText ignores lpstrReplaceWith, which may then be garbage.
        if (find_is_replace) writeFindField(lpstr_repl, repl_cap, replace_text);
        new_flags = if (search_down) FR_DOWN else 0;
        if (match_case) new_flags |= FR_MATCHCASE;
        new_flags |= if (std.mem.eql(u8, action, "replace"))
            FR_REPLACE
        else if (std.mem.eql(u8, action, "replace_all"))
            FR_REPLACEALL
        else
            FR_FINDNEXT;
    }
    // Preserve the app's option flags (FR_NOUPDOWN etc.) outside the action bits.
    new_flags |= flags & ~(FR_FINDNEXT | FR_REPLACE | FR_REPLACEALL | FR_DIALOGTERM | FR_MATCHCASE | FR_DOWN);
    @as(*align(1) u32, @ptrCast(pfr + 12)).* = new_flags;

    if (find_owner != 0 and find_msg != 0) {
        const msg_mod = @import("../user32/message.zig");
        _ = msg_mod.PostMessageA(find_owner, find_msg, 0, @as(isize, @bitCast(guest_pfr)));
        if (trace.enable_tracing) trace.print("COMDLG32: Find/Replace -> FINDMSG to owner {x} ('{s}')\n", .{ find_owner, find_text });
    }
}

/// `text` (UTF-8) as the ANSI string at `ptr`, cut to `capacity` bytes with
/// its NUL.
fn writeFindField(ptr: u32, capacity: u16, text: []const u8) void {
    if (ptr == 0 or capacity == 0) return;
    const dst = @as([*]u8, @ptrFromInt(trace.addr(ptr)))[0..capacity];
    dst[ansi.fromUtf8(text, dst[0 .. capacity - 1]).len] = 0;
}

/// The guest's ANSI string at `ptr` (null reads as empty) as UTF-8, cut to `buf`.
fn readFindField(ptr: u32, buf: []u8) []const u8 {
    return ansi.toUtf8(trace.c_span(ptr), buf);
}

fn commonFindText(lpfr_ptr: usize, is_replace: bool) usize {
    if (lpfr_ptr == 0) return 0;
    const pfr = @as([*]u8, @ptrFromInt(trace.addr(lpfr_ptr)));
    const owner = @as(*align(1) const u32, @ptrCast(pfr + 4)).*;
    const lpstr_find = @as(*align(1) const u32, @ptrCast(pfr + 16)).*;
    const lpstr_repl = @as(*align(1) const u32, @ptrCast(pfr + 20)).*;

    // Initial values from the caller's struct (guest strings).
    var find_buf: [255]u8 = undefined;
    const find_text = readFindField(lpstr_find, &find_buf);
    var repl_buf: [255]u8 = undefined;
    const repl_text = if (is_replace) readFindField(lpstr_repl, &repl_buf) else "";

    find_pfr = lpfr_ptr;
    find_owner = owner;
    find_is_replace = is_replace;
    if (@atomicLoad(u32, &find_msg, .monotonic) == 0) {
        const class = @import("../user32/class.zig");
        const id = class.RegisterWindowMessageA(@intFromPtr("commdlg_FindReplace"));
        // Same name maps to same id under reg_msg_mutex, so a racing
        // store writes the identical value; store only if still unset.
        _ = @cmpxchgStrong(u32, &find_msg, 0, id, .monotonic, .monotonic);
    }
    // Atomic: two guest threads opening find dialogs at once took the
    // same hwnd from the plain read-modify-write.
    var hwnd = @atomicRmw(usize, &find_hwnd, .Add, 1, .monotonic);
    if (hwnd == 0) {
        // First call wraps 0 -> skip it (0 is not a valid hwnd), CAS so a
        // racing second call that also reads 0 does not double-skip.
        if (@cmpxchgStrong(usize, &find_hwnd, 0, 1, .monotonic, .monotonic) == null) {
            hwnd = 1;
        } else {
            hwnd = @atomicLoad(usize, &find_hwnd, .monotonic);
        }
        if (hwnd == 0) hwnd = @atomicRmw(usize, &find_hwnd, .Add, 1, .monotonic);
    }
    renderer.on_find_action = &findWriteBackAndNotify;
    renderer.openFindDialog(find_text, repl_text, is_replace);
    if (trace.enable_tracing) trace.print("COMDLG32: {s} -> hwnd={x} owner={x}\n", .{ if (is_replace) "ReplaceTextA" else "FindTextA", hwnd, owner });
    return hwnd;
}

/// Creates a modeless Find dialog (FindTextA).
/// Implementation status: Host find dialog (web / FLTK) + FINDMSG delivery.
pub fn FindTextA(lpfr: usize) callconv(w32cc.WINAPI) usize {
    return commonFindText(lpfr, false);
}

/// Creates a modeless Replace dialog (ReplaceTextA).
/// Implementation status: Host find dialog (web / FLTK) + FINDMSG delivery.
pub fn ReplaceTextA(lpfr: usize) callconv(w32cc.WINAPI) usize {
    return commonFindText(lpfr, true);
}

// --- PageSetupDlgA/W ---
// PAGESETUPDLG layout (32-bit): +0 lStructSize, +4 hwndOwner, +8 hDevMode,
// +12 hDevNames, +16 Flags, +20 ptPaperSize (POINT), +28 rtMinMargin (RECT),
// +44 rtMargin (RECT), +60 hInstance, +64 lCustData, ...
// Margins/paper are in thousandths of an inch (default) or 1/100 mm
// (PSD_INHUNDREDTHSOFMILLIMETERS).
const PSD_MARGINS: u32 = 0x00000002;
const PSD_INHUNDREDTHSOFMILLIMETERS: u32 = 0x00000008;
const PSD_RETURNDEFAULT: u32 = 0x00000400;

/// The orientation is dropped: PAGESETUPDLG carries it only in the DEVMODE,
/// which we don't track.
fn handlePageSetupChosen(left: i32, top: i32, right: i32, bottom: i32, paper_w: i32, paper_h: i32, _: i32) void {
    storeResult(&pending_page_setup, PageSetupResult{ .left = left, .top = top, .right = right, .bottom = bottom, .paper_w = paper_w, .paper_h = paper_h });
}

fn unitsPerInch(flags: u32) i32 {
    return if ((flags & PSD_INHUNDREDTHSOFMILLIMETERS) != 0) 2540 else 1000;
}

/// rtMargin holds the first margins only with PSD_MARGINS: else they are an inch.
fn initialMargins(flags: u32, given: [4]i32) [4]i32 {
    return if ((flags & PSD_MARGINS) != 0) given else @splat(unitsPerInch(flags));
}

/// Shared PageSetupDlg core.
fn commonPageSetupDlg(lppsd_ptr: usize) i32 {
    if (lppsd_ptr == 0) return 0;
    const psd = @as([*]u8, @ptrFromInt(trace.addr(lppsd_ptr)));
    const flags = @as(*align(1) const u32, @ptrCast(psd + 16)).*;

    if ((flags & PSD_RETURNDEFAULT) != 0) {
        if (trace.enable_tracing) trace.print("COMDLG32: PageSetupDlg -> 1 (default, no UI)\n", .{});
        return 1;
    }

    const init_left, const init_top, const init_right, const init_bottom = initialMargins(flags, @as(*align(1) const [4]i32, @ptrCast(psd + 44)).*);
    // The paper size is a result; without a printer it starts as Letter.
    const inch = unitsPerInch(flags);
    const paper_w = @divExact(inch * 17, 2);
    const paper_h = inch * 11;
    // Orientation: from the DEVMODE dmOrientation, which we don't track — the
    // host dialog defaults to portrait (0); landscape = 1.
    const units_label: []const u8 = if ((flags & PSD_INHUNDREDTHSOFMILLIMETERS) != 0) "0.01 mm" else "0.001 in";
    if (trace.enable_tracing) trace.print("COMDLG32: PageSetupDlg(margins={d},{d},{d},{d} paper={d}x{d})\n", .{ init_left, init_top, init_right, init_bottom, paper_w, paper_h });

    resetResult(&pending_page_setup);
    renderer.openPageSetupDialog(init_left, init_top, init_right, init_bottom, paper_w, paper_h, 0, units_label);

    waitForDialog("on_page_setup_chosen", &handlePageSetupChosen, &pending_page_setup);
    renderer.closeCommonDialog();

    if (takeResult(&pending_page_setup)) |sr| {
        @as(*align(1) i32, @ptrCast(psd + 44)).* = sr.left;
        @as(*align(1) i32, @ptrCast(psd + 48)).* = sr.top;
        @as(*align(1) i32, @ptrCast(psd + 52)).* = sr.right;
        @as(*align(1) i32, @ptrCast(psd + 56)).* = sr.bottom;
        @as(*align(1) i32, @ptrCast(psd + 20)).* = sr.paper_w;
        @as(*align(1) i32, @ptrCast(psd + 24)).* = sr.paper_h;
        @as(*align(1) u32, @ptrCast(psd + 16)).* = flags | PSD_MARGINS;
        if (trace.enable_tracing) trace.print("COMDLG32: PageSetupDlg -> margins={d},{d},{d},{d} (ok)\n", .{ sr.left, sr.top, sr.right, sr.bottom });
        return 1;
    }
    if (trace.enable_tracing) trace.print("COMDLG32: PageSetupDlg -> 0 (cancelled)\n", .{});
    return 0;
}

/// Creates a Page Setup dialog box (ANSI).
/// Implementation status: Host page-setup dialog (FLTK / web).
pub fn PageSetupDlgA(lppsd: usize) callconv(w32cc.WINAPI) i32 {
    return commonPageSetupDlg(lppsd);
}

/// Creates a Page Setup dialog box (Unicode).
/// Implementation status: Host page-setup dialog (FLTK / web).
pub fn PageSetupDlgW(lppsd: usize) callconv(w32cc.WINAPI) i32 {
    return commonPageSetupDlg(lppsd);
}

test "parseFilterString escapes control bytes so the frame stays valid JSON" {
    // Guest-controlled description carrying LF/ESC/quote/backslash: a raw
    // control byte would make the whole open_file_dialog frame unparseable
    // by every client it is broadcast to.
    const raw = "Bad\x01\n\x1b\"desc\\name\x00*.txt\x00\x00";
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..raw.len], raw);
    const json = parseFilterString(u8, @intFromPtr(&buf)).?;
    defer std.heap.page_allocator.free(json);
    // LF now takes the shared escaper's short \n form (was \u000a); decoded
    // value below is unchanged.
    try std.testing.expectEqualStrings("[\"Bad\\u0001\\n\\u001b\\\"desc\\\\name\"]", json);
    const parsed = try std.json.parseFromSlice([]const []const u8, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Bad\x01\n\x1b\"desc\\name", parsed.value[0]);
}

test "chooseFontPointSize converts a huge lfHeight without wrapping" {
    // -13px at 96 dpi is 9.75pt, truncated to 9; a positive height is a cell
    // height and converts the same way.
    try std.testing.expectEqual(@as(i32, 9), chooseFontPointSize(0, -13));
    try std.testing.expectEqual(@as(i32, 9), chooseFontPointSize(0, 13));
    // iPointSize is tenths of a point and wins over lfHeight.
    try std.testing.expectEqual(@as(i32, 12), chooseFontPointSize(120, -13));
    // Past ~29.8 million the i32 product -lfHeight*72 wraps negative, and the
    // clamp then reports 1pt. The wide conversion stays positive.
    try std.testing.expectEqual(@as(i32, 22369621), chooseFontPointSize(0, -29826162));
    try std.testing.expectEqual(@as(i32, 1610612736), chooseFontPointSize(0, std.math.minInt(i32)));
    // A zero lfHeight with no iPointSize is the 1pt floor.
    try std.testing.expectEqual(@as(i32, 1), chooseFontPointSize(0, 0));
}

test "font write-back saturates instead of wrapping a huge chosen size" {
    try std.testing.expectEqual(@as(i32, -40000000), fontSizeToLfHeight(30000000));
    try std.testing.expectEqual(@as(i32, 300000000), fontSizeToIpt(30000000));
    try std.testing.expectEqual(@as(i32, std.math.minInt(i32)), fontSizeToLfHeight(std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(i32, std.math.maxInt(i32)), fontSizeToIpt(std.math.maxInt(i32)));
    try std.testing.expectEqual(@as(i32, -16), fontSizeToLfHeight(12));
    try std.testing.expectEqual(@as(i32, 120), fontSizeToIpt(12));
}

fn guestBuffer(comptime T: type, len: usize) ![]T {
    const memory = @import("../shared.zig").raw_alloc(len * @sizeOf(T)) orelse return error.OutOfMemory;
    const slice = @as([*]T, @ptrCast(@alignCast(memory)))[0..len];
    @memset(std.mem.sliceAsBytes(slice), 0xAA);
    return slice;
}

fn guestAddress(slice: anytype) u32 {
    return @intCast(@intFromPtr(slice.ptr));
}

test "find text is cut to the caller's buffer, which may be empty" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const buf = try guestBuffer(u8, 8);
    writeFindField(guestAddress(buf), 0, "needle");
    try std.testing.expectEqual(@as(u8, 0xAA), buf[0]);
    writeFindField(guestAddress(buf), 4, "needle");
    try std.testing.expectEqualStrings("nee\x00\xAA", buf[0..5]);
    writeFindField(guestAddress(buf), 8, "caf\u{E9}");
    try std.testing.expectEqualStrings("caf\xE9", std.mem.sliceTo(buf, 0));
    writeFindField(guestAddress(buf), 8, "");
    try std.testing.expectEqual(@as(u8, 0), buf[0]);
}

test "closing the find dialog reports FR_DIALOGTERM and leaves the strings alone" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const saved_pfr = find_pfr;
    const saved_owner = find_owner;
    defer {
        find_pfr = saved_pfr;
        find_owner = saved_owner;
    }
    const text = try guestBuffer(u8, 8);
    const pfr = try guestBuffer(u32, 10);
    @memset(pfr, 0);
    pfr[3] = FR_FINDNEXT | FR_DOWN | 0x400; // FR_NOUPDOWN
    pfr[4] = guestAddress(text);
    pfr[6] = 8;
    find_pfr = @intFromPtr(pfr.ptr);
    find_owner = 0;
    findWriteBackAndNotify("find_next", "a", "", false, true);
    try std.testing.expectEqual(FR_FINDNEXT | FR_DOWN | 0x400, pfr[3]);
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(text, 0));
    findWriteBackAndNotify("close", "", "", false, false);
    try std.testing.expectEqual(FR_DIALOGTERM | FR_DOWN | 0x400, pfr[3]);
    try std.testing.expectEqualStrings("a", std.mem.sliceTo(text, 0));
}

test "a chosen file name arrives in the API's character set" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    inline for (.{ u8, u16 }) |C| {
        const file = try guestBuffer(C, 32);
        const title = try guestBuffer(C, 16);
        const ext = try guestBuffer(C, 4);
        ext[0..4].* = .{ 't', 'x', 't', 0 };
        var ofn: w32.OPENFILENAMEA = .{ .lpstrFile = guestAddress(file), .nMaxFile = 32, .lpstrFileTitle = guestAddress(title), .nMaxFileTitle = 16, .lpstrDefExt = guestAddress(ext) };
        try std.testing.expect(storeFileName(C, &ofn, "v1.0/caf\u{E9}"));
        try std.testing.expectEqualSlices(C, &.{ 'v', '1', '.', '0', '\\', 'c', 'a', 'f', 0xE9, '.', 't', 'x', 't', 0 }, file[0..14]);
        try std.testing.expectEqualSlices(C, &.{ 'c', 'a', 'f', 0xE9, '.', 't', 'x', 't', 0 }, title[0..9]);
        try std.testing.expectEqual(@as(u16, 5), ofn.nFileOffset);
        try std.testing.expectEqual(@as(u16, 10), ofn.nFileExtension);
        ofn.nMaxFile = 9;
        ofn.lpstrDefExt = 0;
        file[0] = 'k';
        try std.testing.expect(!storeFileName(C, &ofn, "v1.0/caf\u{E9}"));
        try std.testing.expectEqual(@as(C, 'k'), file[0]);
        ofn.nMaxFile = 32;
        try std.testing.expect(storeFileName(C, &ofn, "v1.0/plain"));
        try std.testing.expectEqual(@as(u16, 0), ofn.nFileExtension);
    }
}

test "a modal dialog wait ends when another thread stores the result" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    resetResult(&pending_color);
    const thread = try std.Thread.spawn(.{}, struct {
        fn choose() void {
            runtime.pauseOrAdvance(20 * std.time.ns_per_ms);
            handleColorSelected(0x123456);
        }
    }.choose, .{});
    waitForDialog("on_color_selected", &handleColorSelected, &pending_color);
    thread.join();
    try std.testing.expectEqual(@as(?u32, 0x123456), takeResult(&pending_color));
}
