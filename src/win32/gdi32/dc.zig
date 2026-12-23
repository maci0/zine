//! GDI Device Context (DC) management.
const std = @import("std");
const trace = @import("../../trace.zig");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const kernel32_error = @import("../kernel32/error.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");

const ERROR_NOT_ENOUGH_MEMORY = 8;

/// Retrieves device-specific information for the specified device.
/// Implementation status: Partially implemented (returns fixed values for a 1024x768 32bpp display)
pub fn GetDeviceCaps(hdc: usize, nIndex: i32) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    if (trace.enable_tracing) trace.print("GDI32: GetDeviceCaps({d})\n", .{nIndex});
    return switch (nIndex) {
        w32.TECHNOLOGY => 1, // DT_RASDISPLAY
        w32.HORZRES => 1024,
        w32.VERTRES => 768,
        w32.BITSPIXEL => 32,
        w32.PLANES => 1,
        w32.NUMCOLORS => 256,
        w32.LOGPIXELSX => 96,
        w32.LOGPIXELSY => 96,
        w32.SIZEPALETTE => 256,
        w32.DESKTOPVERTRES => 768,
        w32.DESKTOPHORZRES => 1024,
        else => 1,
    };
}

/// Creates a memory device context (DC) compatible with the specified device.
/// Implementation status: Fully implemented (registers a new DC in the global GDI object table)
pub fn CreateCompatibleDC(hdc: usize) callconv(w32cc.WINAPI) usize {
    _ = hdc;
    const handle = state.nextHandle();
    if (!state.registerDc(handle)) {
        log.err("GDI32: CreateCompatibleDC: cannot create the DC, the {d}-entry DC table is full", .{state.dc_entries.len});
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    }
    state.gdi_mutex.lock();
    state.getDc(handle).?.memory = true;
    state.gdi_mutex.unlock();
    if (trace.enable_tracing) trace.print("GDI32: CreateCompatibleDC -> 0x{x}\n", .{handle});
    return handle;
}

/// Deletes the specified device context (DC).
/// Implementation status: Fully implemented (removes the DC from the global table)
pub fn stub_DeleteDC(hdc: usize) callconv(w32cc.WINAPI) i32 {
    _ = state.unregisterDc(hdc);
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    _ = dropSaved(hdc, 1);
    return 1;
}

/// Saved states of every DC, oldest first; each names its DC by `handle`.
var saved_dcs: std.ArrayList(state.DeviceContext) = .empty;

/// Number of states saved for a DC. Caller holds `gdi_mutex`.
fn savedLevels(hdc: usize) i32 {
    var levels: i32 = 0;
    for (saved_dcs.items) |*saved| levels += @intFromBool(saved.handle == hdc);
    return levels;
}

/// Saves the current state of the specified device context (DC) by copying
/// its attributes to a stack. Returns how many states the DC now has saved.
/// Implementation status: Fully implemented
pub fn SaveDC(hdc: usize) callconv(w32cc.WINAPI) i32 {
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    const dc = state.getDc(hdc) orelse return 0;
    saved_dcs.append(std.heap.page_allocator, dc.*) catch return 0;
    return savedLevels(hdc);
}

/// Restores a DC to a state saved for it: the `nSavedDC`th, or counted back
/// from the latest (-1). That one and every later one are dropped.
/// Implementation status: Fully implemented
pub fn RestoreDC(hdc: usize, nSavedDC: i32) callconv(w32cc.WINAPI) i32 {
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    const dc = state.getDc(hdc) orelse return 0;
    const levels = savedLevels(hdc);
    const target = if (nSavedDC > 0) nSavedDC else levels +| 1 +| nSavedDC;
    if (target < 1 or target > levels) return 0;
    dc.* = dropSaved(hdc, target).?;
    return 1;
}

/// Drops the states saved for a DC from level `target` on, and returns that one.
fn dropSaved(hdc: usize, target: i32) ?state.DeviceContext {
    var found: ?state.DeviceContext = null;
    var level: i32 = 0;
    var kept: usize = 0;
    for (saved_dcs.items) |saved| {
        if (saved.handle == hdc) {
            level += 1;
            if (level == target) found = saved;
            if (level >= target) continue;
        }
        saved_dcs.items[kept] = saved;
        kept += 1;
    }
    saved_dcs.shrinkRetainingCapacity(kept);
    return found;
}

/// Stores `value` in an attribute of the DC and returns the previous one, or
/// `absent` when the handle names no DC.
fn exchangeAttribute(hdc: usize, comptime field: []const u8, value: anytype, absent: @TypeOf(value)) @TypeOf(value) {
    state.gdi_mutex.lock();
    defer state.gdi_mutex.unlock();
    const dc = state.getDc(hdc) orelse return absent;
    defer @field(dc, field) = value;
    return @field(dc, field);
}

/// Sets the background mix mode of the specified device context.
/// Implementation status: Fully implemented (updates the DC's bk_mode attribute)
pub fn SetBkMode(hdc: usize, mode: i32) callconv(w32cc.WINAPI) i32 {
    return exchangeAttribute(hdc, "bk_mode", mode, 1); // TRANSPARENT
}

/// Sets the background color of the specified device context to the specified color.
/// Implementation status: Fully implemented
pub fn SetBkColor(hdc: usize, crColor: u32) callconv(w32cc.WINAPI) u32 {
    return exchangeAttribute(hdc, "bk_color", crColor, 0x00FFFFFF);
}

/// Sets the text color of the specified device context to the specified color.
/// Implementation status: Fully implemented
pub fn SetTextColor(hdc: usize, crColor: u32) callconv(w32cc.WINAPI) u32 {
    return exchangeAttribute(hdc, "text_color", crColor, 0);
}

/// Retrieves the text color of the specified device context.
/// Implementation status: Fully implemented
pub fn GetTextColor(hdc: usize) callconv(w32cc.WINAPI) u32 {
    return (state.copyDc(hdc) orelse state.empty_dc).text_color;
}

/// Sets the stretching mode for bitmaps in the specified device context.
/// Implementation status: Fully implemented
pub fn SetStretchBltMode(hdc: usize, mode: i32) callconv(w32cc.WINAPI) i32 {
    return exchangeAttribute(hdc, "stretch_mode", mode, 1); // BLACKONWHITE
}

/// Sets the mapping mode of the specified device context.
/// Implementation status: Fully implemented
pub fn SetMapMode(hdc: usize, iMode: i32) callconv(w32cc.WINAPI) i32 {
    return exchangeAttribute(hdc, "map_mode", iMode, 1); // MM_TEXT
}

/// Sets the current foreground mix mode of the specified device context.
/// Implementation status: Fully implemented
pub fn SetROP2(hdc: usize, rop2: i32) callconv(w32cc.WINAPI) i32 {
    return exchangeAttribute(hdc, "rop2", rop2, 13); // R2_COPYPEN
}

/// Font selected into the DC, defaulting to zeros (13px derived height) when none is.
fn getSelectedFont(hdc: usize) state.FontData {
    const dc = state.copyDc(hdc) orelse return .{};
    if (dc.font != 0) {
        if (state.copyObject(dc.font)) |obj| {
            if (obj.obj_type == .Font) return obj.data.font;
        }
    }
    return .{};
}

/// Retrieves the metrics for the selected font.
/// Implementation status: Partially implemented (derives metrics from stored font height)
pub fn GetTextMetricsA(hdc: usize, lptm: usize) callconv(w32cc.WINAPI) i32 {
    if (lptm != 0) {
        const fd = getSelectedFont(hdc);
        const h = fd.tmHeight();
        const aw = fd.aveCharWidth();
        const tm = @as(*align(1) w32.TEXTMETRICA, @ptrFromInt(trace.addr(lptm)));
        tm.* = .{}; // zero all fields
        tm.tmHeight = h;
        // i64: a guest width can make `aw` exceed the tmHeight range, so
        // `h * 85` and `aw * 2` in i32 overflow for the largest heights.
        tm.tmAscent = @intCast(@divTrunc(@as(i64, h) * 85, 100)); // ~85% ascent
        tm.tmDescent = h - tm.tmAscent;
        tm.tmInternalLeading = @max(@divTrunc(h, 6), 1);
        tm.tmExternalLeading = 0;
        tm.tmAveCharWidth = aw;
        tm.tmMaxCharWidth = @intCast(std.math.clamp(@as(i64, aw) * 2, std.math.minInt(i32), std.math.maxInt(i32)));
    }
    return 1;
}

/// Retrieves the metrics for the selected font (Unicode).
/// Implementation status: Partially implemented (the ANSI metrics; TEXTMETRICW is 4 bytes longer and the fields that differ are 0)
pub fn GetTextMetricsW(hdc: usize, lptm: usize) callconv(w32cc.WINAPI) i32 {
    if (lptm != 0) @as(*align(1) u32, @ptrFromInt(trace.addr(lptm + @sizeOf(w32.TEXTMETRICA)))).* = 0;
    return GetTextMetricsA(hdc, lptm);
}

/// Computes the width and height of the specified string of text.
/// Implementation status: Partially implemented (derives from selected font height)
pub fn GetTextExtentPoint32A(hdc: usize, lpString: usize, c: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpString;
    if (lpSize != 0) {
        const fd = getSelectedFont(hdc);
        const size = @as(*align(1) w32.SIZE, @ptrFromInt(trace.addr(lpSize)));
        size.cx = fd.advanceWidth(c);
        size.cy = fd.tmHeight();
    }
    return 1;
}

/// Computes the width and height of the specified string of text (Unicode).
/// Implementation status: Partially implemented (alias to ANSI)
pub fn GetTextExtentPoint32W(hdc: usize, lpString: usize, c: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    return GetTextExtentPoint32A(hdc, lpString, c, lpSize);
}

/// Sets the text-alignment flags for the specified device context.
/// Implementation status: Fully implemented
pub fn SetTextAlign(hdc: usize, fMode: u32) callconv(w32cc.WINAPI) u32 {
    return exchangeAttribute(hdc, "text_align", fMode, 0);
}

pub fn GetTextAlign(hdc: usize) callconv(w32cc.WINAPI) u32 {
    return (state.copyDc(hdc) orelse state.empty_dc).text_align;
}

/// Creates a device context (DC) for a device using the specified name.
/// Implementation status: Partially implemented (registers a generic DC)
pub fn CreateDCA(lpszDriver: usize, lpszDevice: usize, lpszOutput: usize, lpInitData: usize) callconv(w32cc.WINAPI) usize {
    _ = lpszDriver;
    _ = lpszDevice;
    _ = lpszOutput;
    _ = lpInitData;
    if (trace.enable_tracing) trace.print("GDI32: CreateDCA\n", .{});
    const handle = state.nextHandle();
    if (!state.registerDc(handle)) {
        log.err("GDI32: CreateDCA: cannot create the DC, the {d}-entry DC table is full", .{state.dc_entries.len});
        kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return 0;
    }
    return handle;
}

/// Retrieves the color that most closely matches the specified color.
/// Implementation status: Stub
pub fn stub_GetNearestColor(_: usize, color: u32) callconv(w32cc.WINAPI) u32 {
    return color;
}

/// Updates the colors in the client area of the specified DC.
/// Implementation status: Stub
pub fn stub_UpdateColors(_: usize) callconv(w32cc.WINAPI) i32 {
    return 0;
}

/// Retrieves the number of characters in a string that will fit within a specified space.
/// Implementation status: Partially implemented (derives from selected font)
pub fn GetTextExtentExPointA(hdc: usize, _: usize, cchString: i32, _: i32, lpnFit: usize, lpnDx: usize, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    const fd = getSelectedFont(hdc);
    if (lpnFit != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(lpnFit))).* = cchString;
    if (lpSize != 0) {
        const size = @as(*align(1) w32.SIZE, @ptrFromInt(trace.addr(lpSize)));
        // Negative count is a guest error Windows reports as an empty
        // extent; advanceWidth clamps it to 0 and saturates huge products.
        size.cx = fd.advanceWidth(cchString);
        size.cy = fd.tmHeight();
    }
    if (lpnDx != 0) {
        const dx = @as([*]align(1) i32, @ptrFromInt(trace.addr(lpnDx)));
        const count: usize = @intCast(@max(cchString, 0));
        for (0..@min(count, 1024)) |i| {
            dx[i] = fd.advanceWidth(@intCast(i + 1));
        }
    }
    return 1;
}

/// Retrieves character placement information (Unicode).
/// Implementation status: Stub
pub fn stub_GetCharacterPlacementW(_: usize, _: usize, _: i32, _: i32, _: usize, _: u32) callconv(w32cc.WINAPI) u32 {
    return 0;
}

/// Translates charset information.
/// Implementation status: Stub
pub fn stub_TranslateCharsetInfo(_: usize, _: usize, _: u32) callconv(w32cc.WINAPI) i32 {
    return 0;
}

/// Retrieves the widths of consecutive characters in a specified range.
/// Implementation status: Partially implemented (uses selected font's aveCharWidth)
pub fn GetCharWidthA(hdc: usize, iFirst: u32, iLast: u32, lpBuffer: usize) callconv(w32cc.WINAPI) i32 {
    const fd = getSelectedFont(hdc);
    const aw = fd.aveCharWidth();
    if (lpBuffer != 0 and iLast >= iFirst) {
        const count = iLast - iFirst + 1;
        const buf = @as([*]align(1) i32, @ptrFromInt(trace.addr(lpBuffer)));
        for (0..@min(count, 256)) |i| {
            buf[i] = aw;
        }
    }
    return 1;
}

/// Sets the window extent for the specified DC.
/// Implementation status: Partially implemented
pub fn SetWindowExtEx(hdc: usize, x: i32, y: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    _ = x;
    _ = y;
    if (lpSize != 0) {
        const size = @as(*align(1) w32.SIZE, @ptrFromInt(trace.addr(lpSize)));
        size.cx = 1;
        size.cy = 1;
    }
    return 1;
}

/// Sets the viewport extent for the specified DC.
/// Implementation status: Partially implemented
pub fn SetViewportExtEx(hdc: usize, x: i32, y: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    return SetWindowExtEx(hdc, x, y, lpSize);
}

/// Determines whether any part of the specified rectangle is within the clipping region of a DC.
/// Implementation status: Stub (always returns 1)
pub fn stub_RectVisible(hdc: usize, lprc: usize) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    _ = lprc;
    return 1; // TRUE — rect is visible
}

/// Retrieves the background mix mode of the specified DC.
/// Implementation status: Fully implemented
pub fn GetBkMode(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return (state.copyDc(hdc) orelse state.empty_dc).bk_mode;
}

/// Retrieves the background color of the specified DC.
/// Implementation status: Fully implemented
pub fn GetBkColor(hdc: usize) callconv(w32cc.WINAPI) u32 {
    return (state.copyDc(hdc) orelse state.empty_dc).bk_color;
}

/// Retrieves the current position in logical coordinates for the specified DC.
/// Implementation status: Fully implemented
pub fn GetCurrentPositionEx(hdc: usize, lppt: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: GetCurrentPositionEx\n", .{});
    if (lppt != 0) @as(*align(1) w32.POINT, @ptrFromInt(trace.addr(lppt))).* = (state.copyDc(hdc) orelse state.empty_dc).position;
    return 1;
}

/// Sets the viewport origin of the specified DC.
/// Implementation status: Stub (stores no state, returns previous origin as 0,0)
pub fn SetViewportOrgEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    _ = hdc;
    if (trace.enable_tracing) trace.print("GDI32: SetViewportOrgEx(x={d}, y={d})\n", .{ x, y });
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = 0; // previous x
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = 0; // previous y
    }
    return 1;
}

/// Retrieves the face name of the font selected into the DC.
pub fn GetTextFaceA(hdc: usize, c: i32, lpName: usize) callconv(w32cc.WINAPI) i32 {
    const fd = getSelectedFont(hdc);
    const face = if (fd.face_len > 0) fd.face_name[0..fd.face_len] else "MS Sans Serif";
    if (lpName != 0 and c > 0) {
        const buf = @as([*]u8, @ptrFromInt(trace.addr(lpName)));
        const copy_len = @min(face.len, @as(usize, @intCast(c)) -| 1);
        @memcpy(buf[0..copy_len], face[0..copy_len]);
        buf[copy_len] = 0;
        return @intCast(copy_len);
    }
    return @intCast(face.len);
}

/// Wide twin of `GetTextFaceA`. Sibling: `GetTextMetricsW` and
/// `GetTextExtentPoint32W` in this file delegate to their ANSI forms as
/// aliases; `GetTextFaceW` instead returns the generic 0 stub, so a
/// Unicode caller gets no face name and no length.
pub fn GetTextFaceW(hdc: usize, c: i32, lpName: usize) callconv(w32cc.WINAPI) i32 {
    const fd = getSelectedFont(hdc);
    const face = if (fd.face_len > 0) fd.face_name[0..fd.face_len] else "MS Sans Serif";
    if (lpName != 0 and c > 0) {
        const buf = @as([*]align(1) u16, @ptrFromInt(trace.addr(lpName)));
        const copy_len = @min(face.len, @as(usize, @intCast(c)) -| 1);
        // face is CP1252 guest bytes: widen through the code page, not
        // byte identity, or 0x80 reaches a wide caller as U+0080.
        for (0..copy_len) |i| buf[i] = @intCast(ansi.byteToCodepoint(face[i]));
        buf[copy_len] = 0;
        return @intCast(copy_len);
    }
    return @intCast(face.len);
}

test "SaveDC and RestoreDC keep the states of each DC apart" {
    const saved_dcs_table = state.dc_entries;
    const saved_count = state.dc_count;
    defer {
        state.dc_entries = saved_dcs_table;
        state.dc_count = saved_count;
    }
    const testing = std.testing;
    const a = CreateCompatibleDC(0);
    const b = CreateCompatibleDC(0);
    _ = SetTextColor(a, 1);
    try testing.expectEqual(@as(i32, 1), SaveDC(a));
    _ = SetTextColor(a, 2);
    try testing.expectEqual(@as(i32, 2), SaveDC(a));
    _ = SetTextColor(b, 9);
    try testing.expectEqual(@as(i32, 1), SaveDC(b));
    _ = SetTextColor(a, 3);
    try testing.expectEqual(@as(i32, 1), RestoreDC(a, -1));
    try testing.expectEqual(@as(u32, 2), GetTextColor(a));
    try testing.expectEqual(@as(i32, 0), RestoreDC(a, 2));
    try testing.expectEqual(@as(i32, 0), RestoreDC(a, 0));
    try testing.expectEqual(@as(i32, 2), SaveDC(a));
    try testing.expectEqual(@as(i32, 1), RestoreDC(a, 1));
    try testing.expectEqual(@as(u32, 1), GetTextColor(a));
    try testing.expectEqual(@as(i32, 0), RestoreDC(a, -1));
    _ = SetTextColor(b, 8);
    try testing.expectEqual(@as(i32, 1), RestoreDC(b, -1));
    try testing.expectEqual(@as(u32, 9), GetTextColor(b));
    // Nesting is bounded by memory alone.
    for (1..201) |level| {
        _ = SetTextColor(b, @intCast(level));
        try testing.expectEqual(@as(i32, @intCast(level)), SaveDC(b));
    }
    try testing.expectEqual(@as(i32, 1), RestoreDC(b, 40));
    try testing.expectEqual(@as(u32, 40), GetTextColor(b));
    // A deleted DC leaves nothing saved.
    _ = SaveDC(b);
    _ = stub_DeleteDC(b);
    try testing.expectEqual(@as(usize, 0), saved_dcs.items.len);
    _ = stub_DeleteDC(a);
}

test "DeleteDC removes DC entries so create/delete cycles stay bounded" {
    const saved_entries = state.dc_entries;
    const saved_count = state.dc_count;
    defer {
        state.dc_entries = saved_entries;
        state.dc_count = saved_count;
    }

    state.dc_entries = @as([state.dc_entries.len]state.DeviceContext, @splat(state.empty_dc));
    state.dc_count = 0;

    var first_hdc: usize = 0;
    for (0..state.dc_entries.len) |i| {
        _ = CreateCompatibleDC(0);
        if (i == 0) first_hdc = state.dc_entries[0].handle;
    }
    try std.testing.expectEqual(state.dc_entries.len, state.dc_count);

    // Delete the DCs; each delete must free a slot.
    while (state.dc_count > 0) {
        const h = state.dc_entries[0].handle;
        _ = stub_DeleteDC(h);
    }
    try std.testing.expectEqual(@as(usize, 0), state.dc_count);
}
