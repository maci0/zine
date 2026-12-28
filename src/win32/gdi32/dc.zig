//! GDI Device Context (DC) management.
const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const state = @import("state.zig");
const display_surface = @import("../display_surface.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const kernel32_error = @import("../kernel32/error.zig");
const log = @import("../../log.zig");
const ansi = @import("../../ansi.zig");
const Font = @import("font.zig").Font;
const region = @import("region.zig");

const ERROR_NOT_ENOUGH_MEMORY = 8;

/// Retrieves device-specific information for the specified device.
/// Implementation status: Partially implemented (returns fixed values for a 1024x768 32bpp display)
pub fn GetDeviceCaps(_: usize, nIndex: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: GetDeviceCaps({d})\n", .{nIndex});
    const bpp: i32 = @intCast(display_surface.bpp);
    const RASTERCAPS = 38;
    const RC_BITBLT = 1;
    const RC_PALETTE = 0x100;
    return switch (nIndex) {
        w32.TECHNOLOGY => 1, // DT_RASDISPLAY
        w32.HORZRES => 1024,
        w32.VERTRES => 768,
        w32.BITSPIXEL => bpp,
        w32.PLANES => 1,
        // -1 for a device that has more than 8 bits per pixel.
        w32.NUMCOLORS => if (bpp == 8) 256 else -1,
        RASTERCAPS => if (bpp == 8) RC_BITBLT | RC_PALETTE else RC_BITBLT,
        w32.LOGPIXELSX => 96,
        w32.LOGPIXELSY => 96,
        w32.SIZEPALETTE => if (bpp == 8) 256 else 0,
        w32.DESKTOPVERTRES => 768,
        w32.DESKTOPHORZRES => 1024,
        else => 1,
    };
}

/// Registers a DC. Returns 0 on a full table.
fn createDc(api: []const u8) usize {
    const handle = state.nextHandle();
    if (state.registerDc(handle)) return handle;
    log.err("GDI32: {s}: cannot create the DC, the {d}-entry DC table is full", .{ api, state.dc_entries.len });
    kernel32_error.SetLastError(ERROR_NOT_ENOUGH_MEMORY);
    return 0;
}

/// Creates a memory device context (DC) compatible with the specified device.
/// Implementation status: Fully implemented (registers a new DC in the global GDI object table)
pub fn CreateCompatibleDC(_: usize) callconv(w32cc.WINAPI) usize {
    const handle = createDc("CreateCompatibleDC");
    if (handle == 0) return 0;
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
    if (dropSaved(hdc, 1)) |saved| if (saved.clip) |clip| region.allocator.free(clip);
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
    var saved = (state.getDc(hdc) orelse return 0).*;
    saved.visible = null;
    saved.drawn = null;
    if (saved.clip) |clip| saved.clip = region.allocator.dupe(w32.RECT, clip) catch return 0;
    saved_dcs.append(std.heap.page_allocator, saved) catch {
        if (saved.clip) |clip| region.allocator.free(clip);
        return 0;
    };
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
    const visible = dc.visible;
    const area = dc.area;
    if (dc.clip) |clip| region.allocator.free(clip);
    const drawn = dc.drawn;
    dc.* = dropSaved(hdc, target).?;
    // What the window shows is not the guest's to save.
    dc.visible = visible;
    dc.area = area;
    dc.drawn = drawn;
    state.refreshDrawn(dc);
    return 1;
}

/// Drops the states saved for a DC from level `target` on, and returns that one,
/// whose clip list is the caller's then.
fn dropSaved(hdc: usize, target: i32) ?state.DeviceContext {
    var found: ?state.DeviceContext = null;
    var level: i32 = 0;
    var kept: usize = 0;
    for (saved_dcs.items) |saved| {
        if (saved.handle == hdc) {
            level += 1;
            if (level == target) found = saved;
            if (level > target) if (saved.clip) |clip| region.allocator.free(clip);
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

/// Retrieves the final translation origin for a specified device context.
/// Implementation status: Partially implemented (origin is always 0, 0)
pub fn GetDCOrgEx(_: usize, lpPoint: ?*align(1) w32.POINT) callconv(w32cc.WINAPI) i32 {
    if (lpPoint) |pt| pt.* = .{ .x = 0, .y = 0 };
    return 1;
}

/// Retrieves the current brush origin for the specified device context.
/// Implementation status: Partially implemented (origin is always 0, 0)
pub fn GetBrushOrgEx(hdc: usize, lpPoint: ?*align(1) w32.POINT) callconv(w32cc.WINAPI) i32 {
    if (lpPoint) |pt| pt.* = (state.copyDc(hdc) orelse state.empty_dc).brush_origin;
    return 1;
}

/// Sets where the patterns of brushes start.
/// Implementation status: Fully implemented
pub fn SetBrushOrgEx(hdc: usize, x: i32, y: i32, lppt: ?*align(1) w32.POINT) callconv(w32cc.WINAPI) i32 {
    const old = exchangeAttribute(hdc, "brush_origin", w32.POINT{ .x = x, .y = y }, .{});
    if (lppt) |pt| pt.* = old;
    return 1;
}

/// Implementation status: Fully implemented
pub fn SetPolyFillMode(hdc: usize, mode: i32) callconv(w32cc.WINAPI) i32 {
    if (mode != 1 and mode != 2) return 0;
    return exchangeAttribute(hdc, "poly_fill", mode, 0);
}

/// Implementation status: Fully implemented
pub fn GetPolyFillMode(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return if (state.copyDc(hdc)) |dc| dc.poly_fill else 0;
}

/// Implementation status: Fully implemented
pub fn SetArcDirection(hdc: usize, dir: i32) callconv(w32cc.WINAPI) i32 {
    if (dir != 1 and dir != 2) return 0;
    return exchangeAttribute(hdc, "arc_direction", dir, 0);
}

/// Implementation status: Fully implemented
pub fn GetArcDirection(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return if (state.copyDc(hdc)) |dc| dc.arc_direction else 0;
}

/// Implementation status: Fully implemented
pub fn GetROP2(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return if (state.copyDc(hdc)) |dc| dc.rop2 else 0;
}

/// Implementation status: Fully implemented
pub fn GetStretchBltMode(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return if (state.copyDc(hdc)) |dc| dc.stretch_mode else 0;
}

/// Implementation status: Fully implemented
pub fn GetMapMode(hdc: usize) callconv(w32cc.WINAPI) i32 {
    return if (state.copyDc(hdc)) |dc| dc.map_mode else 0;
}

/// Implementation status: Partially implemented (the extents of MM_TEXT, whatever the mode)
pub fn GetWindowExtEx(hdc: usize, lpsize: ?*align(1) w32.SIZE) callconv(w32cc.WINAPI) i32 {
    const size = lpsize orelse return 0;
    if (state.copyDc(hdc) == null) return 0;
    size.* = .{ .cx = 1, .cy = 1 };
    return 1;
}

/// Moves points of a DC to pixels from its corner.
/// Implementation status: Partially implemented (MM_TEXT, whatever the mode)
pub fn LPtoDP(hdc: usize, lppt: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    return movePoints(hdc, lppt, c, 1);
}

/// Implementation status: Partially implemented (as LPtoDP)
pub fn DPtoLP(hdc: usize, lppt: usize, c: i32) callconv(w32cc.WINAPI) i32 {
    return movePoints(hdc, lppt, c, -1);
}

fn movePoints(hdc: usize, lppt: usize, count: i32, sign: i32) i32 {
    if (lppt == 0 or count < 0) return 0;
    const origin = (state.copyDc(hdc) orelse return 0).logicalOrigin();
    for (@as([*]align(1) w32.POINT, @ptrFromInt(trace.addr(lppt)))[0..@intCast(count)]) |*point| {
        point.* = .{ .x = point.x +% sign *% origin.x, .y = point.y +% sign *% origin.y };
    }
    return 1;
}

/// Sets the current foreground mix mode of the specified device context.
/// Implementation status: Fully implemented
pub fn SetROP2(hdc: usize, rop2: i32) callconv(w32cc.WINAPI) i32 {
    return exchangeAttribute(hdc, "rop2", rop2, 13); // R2_COPYPEN
}

/// Retrieves the metrics for the selected font.
/// Implementation status: Partially implemented (derived from the height where the
/// frontend does not draw the font)
pub fn GetTextMetricsA(hdc: usize, lptm: usize) callconv(w32cc.WINAPI) i32 {
    return textMetrics(u8, hdc, lptm);
}

/// Retrieves the metrics for the selected font (Unicode).
/// Implementation status: Partially implemented (as GetTextMetricsA)
pub fn GetTextMetricsW(hdc: usize, lptm: usize) callconv(w32cc.WINAPI) i32 {
    return textMetrics(u16, hdc, lptm);
}

/// A TEXTMETRICW differs from the ANSI one in the width of its four characters.
fn textMetrics(comptime Unit: type, hdc: usize, lptm: usize) i32 {
    if (lptm == 0) return 1;
    const font: Font = .of(hdc);
    const height = font.lineHeight();
    // i64: a guest height or width near the range of i32 overflows the products.
    const ascent: i32 = if (font.sheet) |sheet| sheet.ascent else @intCast(@divTrunc(@as(i64, height) * 85, 100));
    const average = font.averageWidth();
    const letters = if (font.data.height < 0) font.data.tmHeight() else height - @max(@divTrunc(height, 6), 1);
    const fixed = if (font.sheet) |sheet| sheet.widest == sheet.average_width else font.data.fixed_pitch;
    const metrics = [11]i32{
        height,
        ascent,
        height - ascent,
        @max(height - letters, if (font.sheet == null) @max(@divTrunc(height, 6), 1) else 0), // tmInternalLeading
        0, // tmExternalLeading
        average,
        if (font.sheet) |sheet| sheet.widest else if (fixed) average else average *| 2, // tmMaxCharWidth
        if (font.data.weight == 0) 400 else font.data.weight,
        0, // tmOverhang
        96, // tmDigitizedAspectX
        96, // tmDigitizedAspectY
    };
    const characters = [4]Unit{ ' ', 0xFF, '?', ' ' }; // the first, the last, the default and the one between words
    const TMPF_FIXED_PITCH = 1; // set for a font of variable pitch
    const styles = [5]u8{
        @intFromBool(font.data.italic),
        @intFromBool(font.data.underline),
        @intFromBool(font.data.strike_out),
        if (fixed) 0x30 else 0x20 | TMPF_FIXED_PITCH, // FF_MODERN, FF_SWISS
        @truncate(font.data.charset),
    };
    const out = trace.addr(lptm);
    @as(*align(1) [11]i32, @ptrFromInt(out)).* = metrics;
    @as(*align(1) [4]Unit, @ptrFromInt(out + 44)).* = characters;
    @as(*[5]u8, @ptrFromInt(out + 44 + 4 * @sizeOf(Unit))).* = styles;
    return 1;
}

fn textExtent(comptime Unit: type, hdc: usize, string: usize, count: i32, lpSize: usize) i32 {
    if (lpSize == 0) return 1;
    const font: Font = .of(hdc);
    // GDI takes strings of up to 8192 characters.
    const width = if (string != 0 and count > 0 and count <= 8192)
        font.measure(Unit, @as([*]align(1) const Unit, @ptrFromInt(trace.addr(string)))[0..@intCast(count)])
    else
        font.data.advanceWidth(count);
    @as(*align(1) w32.SIZE, @ptrFromInt(trace.addr(lpSize))).* = .{ .cx = width, .cy = font.lineHeight() };
    return 1;
}

/// Computes the width and height of the specified string of text.
/// Implementation status: Partially implemented (from the height of the selected
/// font where the frontend does not draw it)
pub fn GetTextExtentPoint32A(hdc: usize, lpString: usize, c: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    return textExtent(u8, hdc, lpString, c, lpSize);
}

/// Computes the width and height of the specified string of text (Unicode).
/// Implementation status: Partially implemented (as GetTextExtentPoint32A)
pub fn GetTextExtentPoint32W(hdc: usize, lpString: usize, c: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
    return textExtent(u16, hdc, lpString, c, lpSize);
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
pub fn CreateDCA(_: usize, _: usize, _: usize, _: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("GDI32: CreateDCA\n", .{});
    return createDc("CreateDCA");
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

/// Retrieves the extent of a string, how many of its characters fit in `max_extent`
/// (`fit`), and the extent up to each of those (`dx`). Without `fit` the limit does
/// not apply.
/// Implementation status: Partially implemented (as GetTextExtentPoint32A)
pub fn GetTextExtentExPointA(hdc: usize, string: usize, count: i32, max_extent: i32, fit: usize, dx: usize, size: usize) callconv(w32cc.WINAPI) i32 {
    return textExtents(u8, hdc, string, count, max_extent, fit, dx, size);
}

/// Wide twin of GetTextExtentExPointA.
pub fn GetTextExtentExPointW(hdc: usize, string: usize, count: i32, max_extent: i32, fit: usize, dx: usize, size: usize) callconv(w32cc.WINAPI) i32 {
    return textExtents(u16, hdc, string, count, max_extent, fit, dx, size);
}

fn textExtents(comptime Unit: type, hdc: usize, string: usize, count: i32, max_extent: i32, fit: usize, dx: usize, size: usize) i32 {
    const font: Font = .of(hdc);
    const text: ?[*]align(1) const Unit = if (string != 0) @ptrFromInt(trace.addr(string)) else null;
    const extents: ?[*]align(1) i32 = if (dx != 0) @ptrFromInt(trace.addr(dx)) else null;
    var extent: i32 = 0;
    var fitting: i32 = 0;
    // GDI takes strings of up to 8192 characters.
    for (0..@intCast(std.math.clamp(count, 0, 8192))) |i| {
        extent +|= font.advance(if (text) |units| Font.byteOf(units[i]) else ' ');
        if (fit != 0 and extent > max_extent) break;
        if (extents) |to| to[i] = extent;
        fitting += 1;
    }
    if (fit != 0) @as(*align(1) i32, @ptrFromInt(trace.addr(fit))).* = fitting;
    // A negative count is an error that Windows reports as an empty extent.
    return textExtent(Unit, hdc, string, count, size);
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
/// Implementation status: Partially implemented (as GetTextExtentPoint32A)
pub fn GetCharWidthA(hdc: usize, iFirst: u32, iLast: u32, lpBuffer: usize) callconv(w32cc.WINAPI) i32 {
    return charWidths(u8, hdc, iFirst, iLast, lpBuffer);
}

/// Wide twin of GetCharWidthA.
pub fn GetCharWidthW(hdc: usize, iFirst: u32, iLast: u32, lpBuffer: usize) callconv(w32cc.WINAPI) i32 {
    return charWidths(u16, hdc, iFirst, iLast, lpBuffer);
}

fn charWidths(comptime Unit: type, hdc: usize, first: u32, last: u32, buffer: usize) i32 {
    const known = std.math.maxInt(Unit);
    if (buffer == 0 or last < first or first > known) return 1;
    const font: Font = .of(hdc);
    const widths = @as([*]align(1) i32, @ptrFromInt(trace.addr(buffer)));
    for (first..@as(usize, @min(last, known)) + 1, 0..) |char, i| widths[i] = font.advance(Font.byteOf(@as(Unit, @intCast(char))));
    return 1;
}

/// Sets the window extent for the specified DC.
/// Implementation status: Partially implemented
pub fn SetWindowExtEx(_: usize, _: i32, _: i32, lpSize: usize) callconv(w32cc.WINAPI) i32 {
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
/// Implementation status: Partially implemented
pub fn SetViewportOrgEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: SetViewportOrgEx(x={d}, y={d})\n", .{ x, y });
    const old = state.setDcOrigin(hdc, x, y);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = old.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = old.y;
    }
    return 1;
}

/// Retrieves the viewport origin of the specified DC.
/// Implementation status: Partially implemented
pub fn GetViewportOrgEx(hdc: usize, lppt: usize) callconv(w32cc.WINAPI) i32 {
    const cur = state.getViewportOrg(hdc);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = cur.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = cur.y;
    }
    return 1;
}

/// Modifies the viewport origin for a DC using the specified horizontal and vertical offsets.
/// Implementation status: Partially implemented
pub fn OffsetViewportOrgEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    const old = state.offsetViewportOrg(hdc, x, y);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = old.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = old.y;
    }
    return 1;
}

/// Sets the window origin of the specified DC.
/// Implementation status: Partially implemented
pub fn SetWindowOrgEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("GDI32: SetWindowOrgEx(x={d}, y={d})\n", .{ x, y });
    const old = state.setWindowOrg(hdc, x, y);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = old.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = old.y;
    }
    return 1;
}

/// Retrieves the window origin of the specified DC.
/// Implementation status: Partially implemented
pub fn GetWindowOrgEx(hdc: usize, lppt: usize) callconv(w32cc.WINAPI) i32 {
    const cur = state.getWindowOrg(hdc);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = cur.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = cur.y;
    }
    return 1;
}

/// Modifies the window origin for a DC using the specified horizontal and vertical offsets.
/// Implementation status: Partially implemented
pub fn OffsetWindowOrgEx(hdc: usize, x: i32, y: i32, lppt: usize) callconv(w32cc.WINAPI) i32 {
    const old = state.offsetWindowOrg(hdc, x, y);
    if (lppt != 0) {
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt))).* = old.x;
        @as(*align(1) i32, @ptrFromInt(trace.addr(lppt + 4))).* = old.y;
    }
    return 1;
}

/// Copies the face name of the font selected into the DC, as CP1252 or widened from
/// it. Returns the characters copied with the NUL, or without a buffer how many
/// there are.
fn textFace(comptime Unit: type, hdc: usize, count: i32, buffer: usize) i32 {
    const fd = Font.of(hdc).data;
    const face = if (fd.face_len > 0) fd.face_name[0..fd.face_len] else "MS Sans Serif";
    if (buffer == 0) return @intCast(face.len + 1);
    if (count <= 0) return 0;
    const out = @as([*]align(1) Unit, @ptrFromInt(trace.addr(buffer)));
    const len = @min(face.len, @as(usize, @intCast(count)) - 1);
    for (face[0..len], out) |byte, *unit| unit.* = if (Unit == u8) byte else @intCast(ansi.byteToCodepoint(byte));
    out[len] = 0;
    return @intCast(len + 1);
}

pub fn GetTextFaceA(hdc: usize, c: i32, lpName: usize) callconv(w32cc.WINAPI) i32 {
    return textFace(u8, hdc, c, lpName);
}

pub fn GetTextFaceW(hdc: usize, c: i32, lpName: usize) callconv(w32cc.WINAPI) i32 {
    return textFace(u16, hdc, c, lpName);
}

test "text queries follow their counts and limits" {
    const testing = std.testing;
    // The default font is 13 pixels high, and so 5 wide.
    var fit: i32 = -1;
    var dx: [5]i32 = @splat(-1);
    var size: w32.SIZE = .{};
    try testing.expectEqual(@as(i32, 1), GetTextExtentExPointA(0, 0, 5, 17, @intFromPtr(&fit), @intFromPtr(&dx), @intFromPtr(&size)));
    try testing.expectEqual(@as(i32, 3), fit);
    try testing.expectEqual([5]i32{ 5, 10, 15, -1, -1 }, dx);
    try testing.expectEqual(@as(i32, 25), size.cx);
    // The limit counts only for a guest that asks what fits.
    try testing.expectEqual(@as(i32, 1), GetTextExtentExPointA(0, 0, 5, 17, 0, @intFromPtr(&dx), @intFromPtr(&size)));
    try testing.expectEqual(@as(i32, 25), dx[4]);

    // The NUL counts: a guest allocates what the first call returns.
    try testing.expectEqual(@as(i32, 14), GetTextFaceA(0, 0, 0));
    var name: [14]u8 = @splat('x');
    try testing.expectEqual(@as(i32, 14), GetTextFaceA(0, 14, @intFromPtr(&name)));
    try testing.expectEqualStrings("MS Sans Serif\x00", &name);
    var wide: [4]u16 = @splat('x');
    try testing.expectEqual(@as(i32, 3), GetTextFaceW(0, 3, @intFromPtr(&wide)));
    try testing.expectEqual([4]u16{ 'M', 'S', 0, 'x' }, wide);
}

test "GetDeviceCaps describes the color depth of the display mode" {
    const saved = display_surface.bpp;
    defer display_surface.bpp = saved;
    for ([_]struct { u32, i32, i32 }{ .{ 8, 256, 0x100 }, .{ 16, -1, 0 }, .{ 32, -1, 0 } }) |case| {
        display_surface.bpp = case[0];
        try std.testing.expectEqual(@as(i32, @intCast(case[0])), GetDeviceCaps(0, w32.BITSPIXEL));
        try std.testing.expectEqual(case[1], GetDeviceCaps(0, w32.NUMCOLORS));
        try std.testing.expectEqual(case[2], GetDeviceCaps(0, 38) & 0x100); // RASTERCAPS, RC_PALETTE
    }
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
