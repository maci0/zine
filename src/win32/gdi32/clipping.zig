//! Region objects and the clip region of a DC. Coordinates of a region are those the
//! guest gave; as a clip they are pixels from the DC's corner.

const std = @import("std");
const trace = @import("../../trace.zig");
const drawing = @import("drawing.zig");
const region = @import("region.zig");
const shape = @import("shape.zig");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const RECT = w32.RECT;

const ERROR = 0;

fn create(rects: []const RECT) usize {
    const kept = region.allocator.dupe(RECT, rects) catch return 0;
    const handle = state.nextHandle();
    if (state.registerObject(.{ .handle = handle, .obj_type = .Region, .data = .{ .region = kept } })) return handle;
    region.allocator.free(kept);
    return 0;
}

fn readRect(lprect: usize) ?RECT {
    if (lprect == 0) return null;
    return @as(*align(1) const RECT, @ptrFromInt(trace.addr(lprect))).*;
}

/// Implementation status: Fully implemented
pub fn CreateRectRgn(x1: i32, y1: i32, x2: i32, y2: i32) callconv(w32cc.WINAPI) usize {
    var one: [1]RECT = undefined;
    return create(region.ofRect(&one, .{ .left = x1, .top = y1, .right = x2, .bottom = y2 }));
}

/// Implementation status: Fully implemented
pub fn CreateRectRgnIndirect(lprect: usize) callconv(w32cc.WINAPI) usize {
    var one: [1]RECT = undefined;
    return create(region.ofRect(&one, readRect(lprect) orelse return 0));
}

/// Implementation status: Fully implemented
pub fn SetRectRgn(hrgn: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    var one: [1]RECT = undefined;
    return @intFromBool(state.storeRegion(hrgn, region.ofRect(&one, .{ .left = left, .top = top, .right = right, .bottom = bottom })));
}

fn createShape(of: anytype) usize {
    var out: region.Buffer = undefined;
    return create(shape.regionOf(&out, of) orelse return 0);
}

/// Implementation status: Fully implemented
pub fn CreateRoundRectRgn(x1: i32, y1: i32, x2: i32, y2: i32, w: i32, h: i32) callconv(w32cc.WINAPI) usize {
    var one: [1]RECT = undefined;
    _ = region.ofRect(&one, .{ .left = x1, .top = y1, .right = x2, .bottom = y2 });
    // Its last column and row are not in it.
    const rect: RECT = .{ .left = one[0].left, .top = one[0].top, .right = one[0].right -| 1, .bottom = one[0].bottom -| 1 };
    return createShape(&shape.Round{ .rect = rect, .width = @intCast(@abs(@as(i64, w))), .height = @intCast(@abs(@as(i64, h))) });
}

/// Implementation status: Fully implemented
pub fn CreateEllipticRgn(x1: i32, y1: i32, x2: i32, y2: i32) callconv(w32cc.WINAPI) usize {
    return CreateRoundRectRgn(x1, y1, x2, y2, std.math.maxInt(i32), std.math.maxInt(i32));
}

/// Implementation status: Fully implemented
pub fn CreateEllipticRgnIndirect(lprect: usize) callconv(w32cc.WINAPI) usize {
    const rect = readRect(lprect) orelse return 0;
    return CreateEllipticRgn(rect.left, rect.top, rect.right, rect.bottom);
}

/// Implementation status: Fully implemented
pub fn CreatePolygonRgn(pptl: usize, cPoint: i32, iMode: i32) callconv(w32cc.WINAPI) usize {
    return polygonRegion(pptl, &.{cPoint}, iMode);
}

/// Implementation status: Fully implemented
pub fn CreatePolyPolygonRgn(pptl: usize, pc: usize, cPoly: i32, iMode: i32) callconv(w32cc.WINAPI) usize {
    return polygonRegion(pptl, shape.guestCounts(pc, cPoly) orelse return 0, iMode);
}

fn polygonRegion(points: usize, counts: []align(1) const i32, mode: i32) usize {
    const WINDING = 2;
    const len = std.math.cast(usize, shape.total(counts)) orelse return 0;
    if (points == 0 or len == 0) return 0;
    const list = @as([*]align(1) const w32.POINT, @ptrFromInt(trace.addr(points)))[0..len];
    return createShape(&shape.Polygons{ .points = .{ .list = list }, .counts = counts, .winding = mode == WINDING });
}

/// Implementation status: Fully implemented
pub fn CombineRgn(hrgnDst: usize, hrgnSrc1: usize, hrgnSrc2: usize, iMode: i32) callconv(w32cc.WINAPI) i32 {
    var lists: [3]region.Buffer = undefined;
    const op = std.enums.fromInt(region.Op, iMode) orelse return ERROR;
    const a = state.copyRegion(hrgnSrc1, &lists[0]) orelse return ERROR;
    const b = if (op == .copy) lists[1][0..0] else state.copyRegion(hrgnSrc2, &lists[1]) orelse return ERROR;
    const out = region.combine(&lists[2], a, b, op) orelse return ERROR;
    return if (state.storeRegion(hrgnDst, out)) region.kindOf(out) else ERROR;
}

/// Implementation status: Fully implemented
pub fn OffsetRgn(hrgn: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffer) orelse return ERROR;
    region.offset(list, x, y);
    return if (state.storeRegion(hrgn, list)) region.kindOf(list) else ERROR;
}

/// Implementation status: Fully implemented
pub fn EqualRgn(hrgn1: usize, hrgn2: usize) callconv(w32cc.WINAPI) i32 {
    var buffers: [2]region.Buffer = undefined;
    const a = state.copyRegion(hrgn1, &buffers[0]) orelse return ERROR;
    const b = state.copyRegion(hrgn2, &buffers[1]) orelse return ERROR;
    return @intFromBool(region.equal(a, b));
}

/// Implementation status: Fully implemented
pub fn GetRgnBox(hrgn: usize, lprc: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffer) orelse return ERROR;
    if (lprc == 0) return ERROR;
    @as(*align(1) RECT, @ptrFromInt(trace.addr(lprc))).* = region.bounds(list);
    return region.kindOf(list);
}

/// Implementation status: Fully implemented
pub fn PtInRegion(hrgn: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    return @intFromBool(region.contains(state.copyRegion(hrgn, &buffer) orelse return 0, x, y));
}

/// Implementation status: Fully implemented
pub fn RectInRegion(hrgn: usize, lprect: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffer) orelse return 0;
    return @intFromBool(region.touches(list, readRect(lprect) orelse return 0));
}

/// Implementation status: Fully implemented
pub fn FillRgn(hdc: usize, hrgn: usize, hbr: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffer) orelse return 0;
    const object = state.copyObject(hbr) orelse return 0;
    if (object.data != .brush) return 0;
    for (list) |rect| shape.fillRect(hdc, rect, &object.data.brush);
    return 1;
}

/// Implementation status: Fully implemented
pub fn PaintRgn(hdc: usize, hrgn: usize) callconv(w32cc.WINAPI) i32 {
    return FillRgn(hdc, hrgn, drawing.dcState(hdc).brush);
}

/// Implementation status: Fully implemented
pub fn InvertRgn(hdc: usize, hrgn: usize) callconv(w32cc.WINAPI) i32 {
    const DSTINVERT = 0x00550009;
    var buffer: region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffer) orelse return 0;
    for (list) |rect| _ = drawing.PatBlt(hdc, rect.left, rect.top, rect.right -| rect.left, rect.bottom -| rect.top, DSTINVERT);
    return 1;
}

/// Implementation status: Fully implemented
pub fn FrameRgn(hdc: usize, hrgn: usize, hbr: usize, w: i32, h: i32) callconv(w32cc.WINAPI) i32 {
    var buffers: [4]region.Buffer = undefined;
    const list = state.copyRegion(hrgn, &buffers[0]) orelse return 0;
    const object = state.copyObject(hbr) orelse return 0;
    if (object.data != .brush) return 0;
    // What is in it when it is moved each way is not on its edge.
    var inner: []const RECT = list;
    for ([4][2]i32{ .{ w, 0 }, .{ 0 -| w, 0 }, .{ 0, h }, .{ 0, 0 -| h } }, 0..) |by, i| {
        const moved = buffers[3][0..list.len];
        @memcpy(moved, list);
        region.offset(moved, by[0], by[1]);
        inner = region.combine(&buffers[1 + i % 2], inner, moved, .both) orelse return 0;
    }
    const edge = region.combine(&buffers[3], list, inner, .without) orelse return 0;
    for (edge) |rect| shape.fillRect(hdc, rect, &object.data.brush);
    return 1;
}

/// The whole of what a DC draws on, in pixels from its corner.
fn deviceArea(hdc: usize) RECT {
    const dc = drawing.dcState(hdc);
    if (dc.area) |area| return .{ .right = area.right -| area.left, .bottom = area.bottom -| area.top };
    const fb = drawing.deviceOf(hdc, &dc);
    return .{ .right = std.math.lossyCast(i32, fb.w), .bottom = std.math.lossyCast(i32, fb.h) };
}

/// Combines the clip region of a DC with `list`.
fn clipBy(hdc: usize, list: []const RECT, op: region.Op) i32 {
    var buffers: [2]region.Buffer = undefined;
    var whole: [1]RECT = undefined;
    if (state.copyDc(hdc) == null) return ERROR;
    const old: []const RECT = state.copyDcClip(hdc, .clip, &buffers[0]) orelse region.ofRect(&whole, deviceArea(hdc));
    const new = if (op == .copy) list else region.combine(&buffers[1], old, list, op) orelse return ERROR;
    state.setDcClip(hdc, .clip, new);
    return region.kindOf(new);
}

/// Implementation status: Fully implemented
pub fn ExtSelectClipRgn(hdc: usize, hrgn: usize, mode: i32) callconv(w32cc.WINAPI) i32 {
    const op = std.enums.fromInt(region.Op, mode) orelse return ERROR;
    if (hrgn == 0) {
        if (op != .copy or state.copyDc(hdc) == null) return ERROR;
        state.setDcClip(hdc, .clip, null);
        return 2; // SIMPLEREGION
    }
    var buffer: region.Buffer = undefined;
    return clipBy(hdc, state.copyRegion(hrgn, &buffer) orelse return ERROR, op);
}

/// Implementation status: Fully implemented
pub fn SelectClipRgn(hdc: usize, hrgn: usize) callconv(w32cc.WINAPI) i32 {
    return ExtSelectClipRgn(hdc, hrgn, 5); // RGN_COPY
}

/// Implementation status: Fully implemented
pub fn IntersectClipRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    return clipByRect(hdc, .{ .left = left, .top = top, .right = right, .bottom = bottom }, .both);
}

/// Implementation status: Fully implemented
pub fn ExcludeClipRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    return clipByRect(hdc, .{ .left = left, .top = top, .right = right, .bottom = bottom }, .without);
}

fn clipByRect(hdc: usize, rect: RECT, op: region.Op) i32 {
    var one: [1]RECT = undefined;
    const list = region.ofRect(&one, rect);
    const origin = drawing.dcState(hdc).logicalOrigin();
    region.offset(list, origin.x, origin.y);
    return clipBy(hdc, list, op);
}

/// Implementation status: Fully implemented
pub fn OffsetClipRgn(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    if (state.copyDc(hdc) == null) return ERROR;
    const list = state.copyDcClip(hdc, .clip, &buffer) orelse return 2; // SIMPLEREGION
    region.offset(list, x, y);
    state.setDcClip(hdc, .clip, list);
    return region.kindOf(list);
}

/// Copies the clip region the guest chose: 1, or 0 when it chose none.
/// Implementation status: Fully implemented
pub fn GetClipRgn(hdc: usize, hrgn: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    if (state.copyDc(hdc) == null) return -1;
    const list = state.copyDcClip(hdc, .clip, &buffer) orelse return 0;
    return if (state.storeRegion(hrgn, list)) 1 else -1;
}

/// What a DC draws on, in pixels from its corner.
fn drawnArea(hdc: usize, out: *region.Buffer) []RECT {
    var buffer: region.Buffer = undefined;
    var one: [1]RECT = undefined;
    const whole = region.ofRect(&one, deviceArea(hdc));
    const list = state.copyDcClip(hdc, .drawn, &buffer) orelse whole;
    return region.combine(out, list, whole, .both) orelse out[0..0];
}

/// Implementation status: Fully implemented
pub fn GetClipBox(hdc: usize, lprect: usize) callconv(w32cc.WINAPI) i32 {
    if (lprect == 0 or state.copyDc(hdc) == null) return ERROR;
    var buffer: region.Buffer = undefined;
    const list = drawnArea(hdc, &buffer);
    var box = [1]RECT{region.bounds(list)};
    const origin = drawing.dcState(hdc).logicalOrigin();
    if (list.len != 0) region.offset(&box, 0 -| origin.x, 0 -| origin.y);
    @as(*align(1) RECT, @ptrFromInt(trace.addr(lprect))).* = box[0];
    return region.kindOf(list);
}

/// Implementation status: Fully implemented
pub fn PtVisible(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    const origin = drawing.dcState(hdc).logicalOrigin();
    return @intFromBool(region.contains(drawnArea(hdc, &buffer), x +| origin.x, y +| origin.y));
}

/// Implementation status: Fully implemented
pub fn RectVisible(hdc: usize, lprect: usize) callconv(w32cc.WINAPI) i32 {
    var buffer: region.Buffer = undefined;
    var one = [1]RECT{readRect(lprect) orelse return 0};
    const origin = drawing.dcState(hdc).logicalOrigin();
    region.offset(&one, origin.x, origin.y);
    return @intFromBool(region.touches(drawnArea(hdc, &buffer), one[0]));
}

const testing = std.testing;

test "drawing keeps to the clip region of its DC" {
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    var px: [8 * 6]u32 = @splat(0);
    const hdc = try drawing.testDc(&px, 8);
    defer _ = state.unregisterDc(hdc);
    try testing.expectEqual(@as(i32, 2), IntersectClipRect(hdc, 1, 1, 7, 5));
    try testing.expectEqual(@as(i32, 3), ExcludeClipRect(hdc, 3, 2, 5, 4));
    try testing.expectEqual(@as(i32, 1), drawing.PatBlt(hdc, 0, 0, 8, 6, 0x00FF0062)); // WHITENESS
    const want = [6]*const [8]u8{
        "........",
        ".######.",
        ".##..##.",
        ".##..##.",
        ".######.",
        "........",
    };
    for (px, 0..) |got, i| try testing.expectEqual(@as(u32, if (want[i / 8][i % 8] == '#') 0xFFFFFFFF else 0), got);

    var box: RECT = undefined;
    try testing.expectEqual(@as(i32, 3), GetClipBox(hdc, @intFromPtr(&box)));
    try testing.expectEqual(RECT{ .left = 1, .top = 1, .right = 7, .bottom = 5 }, box);
    try testing.expectEqual([2]i32{ 1, 0 }, [2]i32{ PtVisible(hdc, 1, 1), PtVisible(hdc, 3, 2) });
    const hole: RECT = .{ .left = 3, .top = 2, .right = 5, .bottom = 4 };
    try testing.expectEqual(@as(i32, 0), RectVisible(hdc, @intFromPtr(&hole)));

    // A bitmap moved over itself keeps what its other parts had.
    for (&px, 0..) |*pixel, i| pixel.* = @intCast(i);
    const from = px;
    try testing.expectEqual(@as(i32, 1), drawing.BitBlt(hdc, 1, 1, 7, 5, hdc, 0, 0, 0x00CC0020));
    for (px, 0..) |got, i| try testing.expectEqual(if (want[i / 8][i % 8] == '#') from[i - 9] else from[i], got);

    try testing.expectEqual(@as(i32, 2), SelectClipRgn(hdc, 0));
    try testing.expectEqual(@as(i32, 0), GetClipRgn(hdc, 0));
    try testing.expectEqual(@as(i32, 1), PtVisible(hdc, 3, 2));
}

test "a saved DC gets its clip region back" {
    const dcs = @import("dc.zig");
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    var px: [4 * 4]u32 = @splat(0);
    const hdc = try drawing.testDc(&px, 4);
    defer _ = state.unregisterDc(hdc);
    _ = IntersectClipRect(hdc, 0, 0, 2, 4);
    try testing.expectEqual(@as(i32, 1), dcs.SaveDC(hdc));
    _ = IntersectClipRect(hdc, 1, 0, 2, 4);
    try testing.expectEqual(@as(i32, 0), PtVisible(hdc, 0, 0));
    try testing.expectEqual(@as(i32, 1), dcs.RestoreDC(hdc, -1));
    try testing.expectEqual([2]i32{ 1, 0 }, [2]i32{ PtVisible(hdc, 0, 0), PtVisible(hdc, 2, 0) });
}

test "regions of shapes, and what they are combined to" {
    const objects = @import("object.zig");
    const round = CreateEllipticRgn(0, 0, 2001, 2001);
    defer _ = objects.stub_DeleteObject(round);
    try testing.expectEqual([3]i32{ 1, 0, 1 }, [3]i32{ PtInRegion(round, 1000, 1000), PtInRegion(round, 10, 10), PtInRegion(round, 1000, 5) });
    const a = CreateRectRgn(4, 4, 0, 0);
    defer _ = objects.stub_DeleteObject(a);
    const b = CreateRectRgn(2, 0, 6, 4);
    defer _ = objects.stub_DeleteObject(b);
    const out = CreateRectRgn(0, 0, 0, 0);
    defer _ = objects.stub_DeleteObject(out);
    var box: RECT = undefined;
    try testing.expectEqual(@as(i32, 1), GetRgnBox(out, @intFromPtr(&box))); // NULLREGION
    try testing.expectEqual(@as(i32, 2), CombineRgn(out, a, b, 2)); // one rectangle again
    try testing.expectEqual(@as(i32, 2), GetRgnBox(out, @intFromPtr(&box)));
    try testing.expectEqual(RECT{ .right = 6, .bottom = 4 }, box);
    try testing.expectEqual(@as(i32, 3), CombineRgn(out, a, b, 3)); // two of them
    try testing.expectEqual(@as(i32, 0), PtInRegion(out, 3, 1));
    try testing.expectEqual([2]i32{ 0, 0 }, [2]i32{ CombineRgn(out, a, 0, 1), CombineRgn(out, a, b, 9) });
}
