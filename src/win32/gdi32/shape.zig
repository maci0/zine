//! Lines, outlined and filled shapes: which pixels of a row each has, and the GDI32
//! calls that draw them.

const std = @import("std");
const trace = @import("../../trace.zig");
const renderer = @import("../../gui/renderer.zig");
const drawing = @import("drawing.zig");
const region = @import("region.zig");
const state = @import("state.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const Surface = @import("surface.zig").Surface;
const RECT = w32.RECT;
const POINT = w32.POINT;

/// What a shape is filled with.
pub const Paint = union(enum) {
    none,
    solid: u32,
    /// COLORREFs of a pattern, null where it leaves what is there, and where one of its
    /// corners is on the surface.
    tiles: struct { cells: [8][8]?u32, corner: POINT },

    /// How a brush paints on a DC.
    pub fn of(brush: *const state.BrushData, dc: *const state.DeviceContext) Paint {
        const BS_NULL = 1;
        const BS_HATCHED = 2;
        const BS_PATTERN = 3;
        const OPAQUE = 2;
        if (brush.style == BS_NULL) return .none;
        if (brush.style != BS_HATCHED and brush.style != BS_PATTERN) return .{ .solid = brush.color };
        const hatch = brush.style == BS_HATCHED;
        var cells: [8][8]?u32 = undefined;
        for (0..64) |i| cells[i / 8][i % 8] = if (brush.pixels) |pixels|
            pixels[i]
        else if (brush.bits[i / 8] << @intCast(i % 8) & 0x80 != 0)
            (if (hatch) brush.color else dc.bk_color)
        else if (!hatch) dc.text_color else if (dc.bk_mode == OPAQUE) dc.bk_color else null;
        const corner = dc.corner();
        return .{ .tiles = .{ .cells = cells, .corner = .{ .x = dc.brush_origin.x +% corner.x, .y = dc.brush_origin.y +% corner.y } } };
    }

    /// Fills columns `[left, right)` of rows `[top, bottom)`.
    pub fn fill(self: *const Paint, fb: *const Surface, left: i64, top: i64, right: i64, bottom: i64) void {
        const tiles = switch (self.*) {
            .none => return,
            .solid => |color| return fb.fillArea(left, top, right, bottom, color),
            .tiles => |*tiles| tiles,
        };
        const from = std.math.clamp(left, 0, fb.w);
        const to = std.math.clamp(right, 0, fb.w);
        var y = std.math.clamp(top, 0, fb.h);
        const end = std.math.clamp(bottom, 0, fb.h);
        while (y < end) : (y += 1) {
            const cells = &tiles.cells[@intCast(@mod(y - tiles.corner.y, 8))];
            const phase: usize = @intCast(@mod(from - tiles.corner.x, 8));
            var x = from;
            while (x < to) {
                const color = cells[(phase + @as(usize, @intCast(x - from))) % 8];
                const start = x;
                while (x < to and cells[(phase + @as(usize, @intCast(x - from))) % 8] == color) x += 1;
                if (color) |shown| fb.fillArea(start, y, x, y + 1, shown);
            }
        }
    }
};

/// Columns `[left, right)` of a row, from the left to the right, that do not touch.
pub const Spans = struct {
    items: [256][2]i32 = undefined,
    len: usize = 0,

    /// Adds a run to those there. One past the last place joins the last run.
    fn add(self: *Spans, left_in: i32, right_in: i32) void {
        var left = left_in;
        var right = right_in;
        if (left >= right) return;
        var first: usize = 0;
        while (first < self.len and self.items[first][1] < left) first += 1;
        var end = first;
        while (end < self.len and self.items[end][0] <= right) : (end += 1) {
            left = @min(left, self.items[end][0]);
            right = @max(right, self.items[end][1]);
        }
        if (end == first) {
            if (self.len == self.items.len) {
                const last = &self.items[self.len - 1];
                last.* = .{ @min(last[0], left), @max(last[1], right) };
                return;
            }
            @memmove(self.items[first + 1 .. self.len + 1], self.items[first..self.len]);
            self.len += 1;
        } else {
            @memmove(self.items[first + 1 .. self.len - (end - first) + 1], self.items[end..self.len]);
            self.len -= end - first - 1;
        }
        self.items[first] = .{ left, right };
    }
};

/// The columns whose centers are between two places of a row.
fn between(from: f64, to: f64) [2]i32 {
    return .{ pixelAt(from), pixelAt(to) };
}

/// The first pixel whose center is not before `x`.
fn pixelAt(x: f64) i32 {
    if (!std.math.isFinite(x)) return 0;
    return @intFromFloat(std.math.clamp(@ceil(x - 0.5), -0x4000_0000, 0x4000_0000));
}

/// A rectangle whose corners are quarters of an ellipse `width` by `height`.
pub const Round = struct {
    rect: RECT,
    width: i64,
    height: i64,

    pub fn top(self: *const Round) i32 {
        return self.rect.top;
    }

    pub fn bottom(self: *const Round) i32 {
        return self.rect.bottom;
    }

    pub fn row(self: *const Round, y: i32, out: *Spans) void {
        const rc = self.rect;
        if (y < rc.top or y >= rc.bottom or rc.right <= rc.left) return;
        const width = std.math.clamp(self.width, 0, @as(i64, rc.right) - rc.left);
        const height = std.math.clamp(self.height, 0, @as(i64, rc.bottom) - rc.top);
        const edge = @min(@as(i64, y) - rc.top, @as(i64, rc.bottom) - 1 - y);
        var inset: i64 = 0;
        if (2 * edge + 1 < height) {
            const from_middle = 1 - @as(f64, @floatFromInt(2 * edge + 1)) / @as(f64, @floatFromInt(height));
            inset = @intFromFloat(@round(@as(f64, @floatFromInt(width)) / 2 * (1 - @sqrt(1 - from_middle * from_middle))));
        }
        const left = rc.left + inset;
        const right = rc.right - inset;
        // The tip of an even width is two pixels, of an odd one a single one.
        if (left < right) out.add(@intCast(left), @intCast(right)) else out.add(@intCast(@divFloor(left + right, 2)), @intCast(@divFloor(left + right + 1, 2)));
    }
};

/// Guest points, moved by an origin.
const Points = struct {
    list: []align(1) const POINT,
    by: POINT = .{},

    fn at(self: *const Points, i: usize) [2]i64 {
        return .{ @as(i64, self.list[i].x) + self.by.x, @as(i64, self.list[i].y) + self.by.y };
    }
};

/// Closed outlines, one after another in `points`.
pub const Polygons = struct {
    points: Points,
    counts: []align(1) const i32,
    /// Whether what several outlines enclose is all inside, instead of every other part.
    winding: bool = false,

    fn limit(self: *const Polygons, comptime last: bool) i32 {
        var out: ?i64 = null;
        for (0..self.points.list.len) |i| {
            const y = self.points.at(i)[1];
            out = if (last) @max(out orelse y, y) else @min(out orelse y, y);
        }
        return std.math.lossyCast(i32, out orelse 0);
    }

    pub fn top(self: *const Polygons) i32 {
        return self.limit(false);
    }

    pub fn bottom(self: *const Polygons) i32 {
        return self.limit(true);
    }

    pub fn row(self: *const Polygons, y: i32, out: *Spans) void {
        const Crossing = struct { x: f64, up: bool };
        var crossings: [512]Crossing = undefined;
        var len: usize = 0;
        const middle = @as(f64, @floatFromInt(y)) + 0.5;
        var first: usize = 0;
        for (self.counts) |count| {
            const n: usize = @intCast(@max(count, 0));
            if (first + n > self.points.list.len) break;
            defer first += n;
            for (0..n) |i| {
                const from = self.points.at(first + i);
                const to = self.points.at(first + (i + 1) % n);
                if (@min(from[1], to[1]) > y or @max(from[1], to[1]) <= y or len == crossings.len) continue;
                const part = (middle - @as(f64, @floatFromInt(from[1]))) / @as(f64, @floatFromInt(to[1] - from[1]));
                const x = @as(f64, @floatFromInt(from[0])) + part * @as(f64, @floatFromInt(to[0] - from[0]));
                var place = len;
                while (place > 0 and crossings[place - 1].x > x) : (place -= 1) crossings[place] = crossings[place - 1];
                crossings[place] = .{ .x = x, .up = to[1] > from[1] };
                len += 1;
            }
        }
        var depth: i32 = 0;
        for (0..len -| 1) |i| {
            depth = if (self.winding) depth + @as(i32, if (crossings[i].up) 1 else -1) else 1 - depth;
            if (depth == 0) continue;
            const left, const right = between(crossings[i].x, crossings[i + 1].x);
            out.add(left, right);
        }
    }
};

/// A line more than one pixel wide, round at its ends and where it turns.
const Stroke = struct {
    points: Points,
    closed: bool,
    width: i32,

    pub fn top(self: *const Stroke) i32 {
        const all: Polygons = .{ .points = self.points, .counts = &.{} };
        return all.top() -| self.width;
    }

    pub fn bottom(self: *const Stroke) i32 {
        const all: Polygons = .{ .points = self.points, .counts = &.{} };
        return all.bottom() +| self.width;
    }

    pub fn row(self: *const Stroke, y: i32, out: *Spans) void {
        const n = self.points.list.len;
        const radius = @as(f64, @floatFromInt(self.width)) / 2;
        // A line of an even width lies between two pixels.
        const middle: f64 = if (@mod(self.width, 2) == 0) 0 else 0.5;
        const at = @as(f64, @floatFromInt(y)) + 0.5;
        for (0..n) |i| {
            const p = self.points.at(i);
            const x0 = @as(f64, @floatFromInt(p[0])) + middle;
            const y0 = @as(f64, @floatFromInt(p[1])) + middle;
            const beside = radius * radius - (at - y0) * (at - y0);
            if (beside > 0) {
                const left, const right = between(x0 - @sqrt(beside), x0 + @sqrt(beside));
                out.add(left, right);
            }
            if (i + 1 == n and !self.closed) break;
            const q = self.points.at((i + 1) % n);
            const x1 = @as(f64, @floatFromInt(q[0])) + middle;
            const y1 = @as(f64, @floatFromInt(q[1])) + middle;
            const length = std.math.hypot(x1 - x0, y1 - y0);
            if (length == 0) continue;
            const nx = -(y1 - y0) / length * radius;
            const ny = (x1 - x0) / length * radius;
            // The four sides of the band around it.
            const corners = [4][2]f64{ .{ x0 + nx, y0 + ny }, .{ x1 + nx, y1 + ny }, .{ x1 - nx, y1 - ny }, .{ x0 - nx, y0 - ny } };
            var low: f64 = std.math.inf(f64);
            var high: f64 = -std.math.inf(f64);
            for (corners, 0..) |a, k| {
                const b = corners[(k + 1) % 4];
                if (@min(a[1], b[1]) > at or @max(a[1], b[1]) <= at) continue;
                const x = a[0] + (at - a[1]) / (b[1] - a[1]) * (b[0] - a[0]);
                low = @min(low, x);
                high = @max(high, x);
            }
            if (low < high) {
                const left, const right = between(low, high);
                out.add(left, right);
            }
        }
    }
};

fn paintShape(fb: *const Surface, shape: anytype, paint: *const Paint) void {
    if (paint.* == .none) return;
    var y: i32 = @max(shape.top(), 0);
    const end = @min(@as(i64, shape.bottom()) + 1, fb.h);
    while (y < end) : (y += 1) {
        var spans: Spans = .{};
        shape.row(y, &spans);
        for (spans.items[0..spans.len]) |span| paint.fill(fb, span[0], y, span[1], y + 1);
    }
}

/// The pixels of a shape as a region, null when they take too many rectangles. A tall
/// one is taken every few rows.
pub fn regionOf(out: *region.Buffer, shape: anytype) ?[]RECT {
    var step: i32 = 1;
    while (step <= 64) : (step *= 2) {
        if (regionBy(out, shape, step)) |list| return list;
    }
    return null;
}

fn regionBy(out: *region.Buffer, shape: anytype, step: i32) ?[]RECT {
    var len: usize = 0;
    var above: usize = 0;
    var y = shape.top();
    const end = shape.bottom() +| 1;
    while (y < end) : (y +|= step) {
        var spans: Spans = .{};
        shape.row(y +| @divTrunc(step, 2), &spans);
        const start = len;
        const row = spans.items[0..spans.len];
        const same = start - above == row.len and row.len != 0 and out[above].bottom == y and for (out[above..start], row) |rect, span| {
            if (rect.left != span[0] or rect.right != span[1]) break false;
        } else true;
        if (same) {
            for (out[above..start]) |*rect| rect.bottom = y +| step;
            continue;
        }
        for (row) |span| {
            if (len == out.len) return null;
            out[len] = .{ .left = span[0], .top = y, .right = span[1], .bottom = y +| step };
            len += 1;
        }
        above = start;
    }
    return out[0..len];
}

const PS_NULL = 5;
const PS_INSIDEFRAME = 6;
const PS_ALTERNATE = 8;

fn draws(pen: *const state.PenData) bool {
    return pen.style != PS_NULL;
}

/// Width in pixels; none is one.
fn widthOf(pen: *const state.PenData) i32 {
    return std.math.clamp(pen.width, 1, 0x4000);
}

/// How a pen one pixel wide draws; a wider one is solid whatever its style.
fn dashesOf(pen: *const state.PenData, dc: *const state.DeviceContext) Surface.Dashes {
    const OPAQUE = 2;
    return .{
        .color = pen.color,
        .lengths = switch (pen.style) {
            1 => &.{ 18, 6 }, // PS_DASH
            2 => &.{ 3, 3 }, // PS_DOT
            3 => &.{ 9, 6, 3, 6 }, // PS_DASHDOT
            4 => &.{ 9, 3, 3, 3, 3, 3 }, // PS_DASHDOTDOT
            PS_ALTERNATE => &.{ 1, 1 },
            else => &.{},
        },
        .gap = if (dc.bk_mode == OPAQUE and pen.style != PS_ALTERNATE) dc.bk_color else null,
    };
}

/// Draws lines from point to point, without the last pixel of an open one.
fn stroke(fb: *const Surface, dc: *const state.DeviceContext, pen: *const state.PenData, points: Points, closed: bool) void {
    const n = points.list.len;
    if (!draws(pen) or n < 2) return;
    if (widthOf(pen) > 1) return paintShape(fb, &Stroke{ .points = points, .closed = closed, .width = widthOf(pen) }, &.{ .solid = pen.color });
    var dashes = dashesOf(pen, dc);
    for (0..if (closed) n else n - 1) |i| {
        const from = points.at(i);
        const to = points.at((i + 1) % n);
        const x0, const y0, const x1, const y1 = .{ std.math.lossyCast(i32, from[0]), std.math.lossyCast(i32, from[1]), std.math.lossyCast(i32, to[0]), std.math.lossyCast(i32, to[1]) };
        fb.drawDashed(x0, y0, x1, y1, false, &dashes);
        dashes.phase += @max(@abs(@as(i64, x1) - x0), @abs(@as(i64, y1) - y0));
    }
}

/// A DC with what draws on it.
const Canvas = struct {
    dc: state.DeviceContext,
    fb: Surface,
    pen: state.PenData,
    paint: Paint,
    origin: POINT,

    fn of(hdc: usize) Canvas {
        const dc = drawing.dcState(hdc);
        return .{
            .dc = dc,
            .fb = drawing.shapeSurface(hdc, &dc),
            .pen = drawing.selectedPen(dc),
            .paint = .of(&drawing.selectedBrush(dc), &dc),
            .origin = dc.effectiveOrigin(),
        };
    }

    fn done(self: *const Canvas) i32 {
        if (self.fb.is_screen) renderer.markScreenDirty();
        return 1;
    }

    fn placed(self: *const Canvas, left: i32, top: i32, right: i32, bottom: i32) RECT {
        return .{
            .left = @min(left, right) +| self.origin.x,
            .top = @min(top, bottom) +| self.origin.y,
            .right = @max(left, right) +| self.origin.x,
            .bottom = @max(top, bottom) +| self.origin.y,
        };
    }

    /// The outer and inner edge of the pen around a rectangle, whose last column and row
    /// it is centered on. Without a pen both leave those out.
    fn frame(self: *const Canvas, rc: RECT) [2]RECT {
        if (!draws(&self.pen)) {
            const inside: RECT = .{ .left = rc.left, .top = rc.top, .right = rc.right -| 1, .bottom = rc.bottom -| 1 };
            return .{ inside, inside };
        }
        const width = widthOf(&self.pen);
        const before = if (self.pen.style == PS_INSIDEFRAME) 0 else @divTrunc(width, 2);
        const after = if (self.pen.style == PS_INSIDEFRAME) 0 else width - 1 - before;
        const outer: RECT = .{ .left = rc.left -| before, .top = rc.top -| before, .right = rc.right +| after, .bottom = rc.bottom +| after };
        return .{ outer, .{ .left = outer.left +| width, .top = outer.top +| width, .right = outer.right -| width, .bottom = outer.bottom -| width } };
    }
};

/// Draws from the current position up to, but not including, (x, y).
/// Implementation status: Fully implemented
pub fn LineTo(hdc: usize, x: i32, y: i32) callconv(w32cc.WINAPI) i32 {
    const canvas: Canvas = .of(hdc);
    const line = [2]POINT{ drawing.movePosition(hdc, .{ .x = x, .y = y }), .{ .x = x, .y = y } };
    stroke(&canvas.fb, &canvas.dc, &canvas.pen, .{ .list = &line, .by = canvas.origin }, false);
    return canvas.done();
}

/// Implementation status: Fully implemented
pub fn Rectangle(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    const canvas: Canvas = .of(hdc);
    const fb = &canvas.fb;
    const rc = canvas.placed(left, top, right, bottom);
    if (rc.left == rc.right or rc.top == rc.bottom) return 1;
    const outer, const inner = canvas.frame(rc);
    canvas.paint.fill(fb, inner.left, inner.top, inner.right, inner.bottom);
    if (!draws(&canvas.pen)) return canvas.done();
    if (dashesOf(&canvas.pen, &canvas.dc).lengths.len != 0 and widthOf(&canvas.pen) == 1) {
        const corners = [4]POINT{
            .{ .x = rc.left, .y = rc.top },             .{ .x = rc.right - 1, .y = rc.top },
            .{ .x = rc.right - 1, .y = rc.bottom - 1 }, .{ .x = rc.left, .y = rc.bottom - 1 },
        };
        stroke(fb, &canvas.dc, &canvas.pen, .{ .list = &corners }, true);
        return canvas.done();
    }
    // Four sides that do not overlap, so that a mix mode applies once.
    const color = canvas.pen.color;
    const upper = @min(inner.top, outer.bottom);
    const lower = @max(inner.bottom, upper);
    fb.fillArea(outer.left, outer.top, outer.right, upper, color);
    fb.fillArea(outer.left, lower, outer.right, outer.bottom, color);
    const near = @min(inner.left, outer.right);
    fb.fillArea(outer.left, upper, near, lower, color);
    fb.fillArea(@max(inner.right, near), upper, outer.right, lower, color);
    return canvas.done();
}

/// Implementation status: Partially implemented (a dashed pen draws a solid outline)
pub fn RoundRect(hdc: usize, left: i32, top: i32, right: i32, bottom: i32, width: i32, height: i32) callconv(w32cc.WINAPI) i32 {
    const canvas: Canvas = .of(hdc);
    const outer, const inner = canvas.frame(canvas.placed(left, top, right, bottom));
    const across: i64 = @intCast(@abs(@as(i64, width)));
    const down: i64 = @intCast(@abs(@as(i64, height)));
    const grown = @as(i64, outer.right) - outer.left - (@as(i64, @max(left, right)) - @min(left, right));
    const shrunk = (@as(i64, @max(left, right)) - @min(left, right)) - (@as(i64, inner.right) - inner.left);
    const inside: Round = .{ .rect = inner, .width = across - shrunk, .height = down - shrunk };
    const outside: Round = .{ .rect = outer, .width = across + grown, .height = down + grown };
    paintShape(&canvas.fb, &inside, &canvas.paint);
    if (draws(&canvas.pen)) {
        // What the inside leaves of each row.
        var y: i32 = @max(outer.top, 0);
        const end = @min(@as(i64, outer.bottom), canvas.fb.h);
        while (y < end) : (y += 1) {
            var whole: Spans = .{};
            var hole: Spans = .{};
            outside.row(y, &whole);
            inside.row(y, &hole);
            if (whole.len == 0) continue;
            const from, const to = whole.items[0];
            const cut = if (hole.len != 0) hole.items[0] else [2]i32{ to, to };
            canvas.fb.fillArea(from, y, @min(cut[0], to), y + 1, canvas.pen.color);
            canvas.fb.fillArea(@max(cut[1], from), y, to, y + 1, canvas.pen.color);
        }
    }
    return canvas.done();
}

/// Implementation status: Partially implemented (as RoundRect)
pub fn Ellipse(hdc: usize, left: i32, top: i32, right: i32, bottom: i32) callconv(w32cc.WINAPI) i32 {
    // Corners as large as it gets.
    return RoundRect(hdc, left, top, right, bottom, std.math.maxInt(i32), std.math.maxInt(i32));
}

/// Points of a guest, null for none or a negative count.
fn guestPoints(apt: usize, count: i64) ?[]align(1) const POINT {
    if (apt == 0 or count < 0) return null;
    return @as([*]align(1) const POINT, @ptrFromInt(trace.addr(apt)))[0 .. std.math.cast(usize, count) orelse return null];
}

/// Implementation status: Fully implemented
pub fn Polygon(hdc: usize, apt: usize, cpt: i32) callconv(w32cc.WINAPI) i32 {
    return drawPolygons(hdc, guestPoints(apt, cpt) orelse return 0, &.{cpt});
}

/// Implementation status: Fully implemented
pub fn PolyPolygon(hdc: usize, apt: usize, asz: usize, csz: i32) callconv(w32cc.WINAPI) i32 {
    const counts = guestCounts(asz, csz) orelse return 0;
    return drawPolygons(hdc, guestPoints(apt, total(counts)) orelse return 0, counts);
}

pub fn guestCounts(asz: usize, csz: i32) ?[]align(1) const i32 {
    if (asz == 0 or csz <= 0) return null;
    return @as([*]align(1) const i32, @ptrFromInt(trace.addr(asz)))[0..@intCast(csz)];
}

pub fn total(counts: []align(1) const i32) i64 {
    var sum: i64 = 0;
    for (counts) |count| sum += @max(count, 0);
    return sum;
}

fn drawPolygons(hdc: usize, list: []align(1) const POINT, counts: []align(1) const i32) i32 {
    const WINDING = 2;
    if (list.len < 2) return 0;
    const canvas: Canvas = .of(hdc);
    paintShape(&canvas.fb, &Polygons{ .points = .{ .list = list, .by = canvas.origin }, .counts = counts, .winding = canvas.dc.poly_fill == WINDING }, &canvas.paint);
    var first: usize = 0;
    for (counts) |count| {
        const n: usize = @intCast(@max(count, 0));
        stroke(&canvas.fb, &canvas.dc, &canvas.pen, .{ .list = list[first..][0..n], .by = canvas.origin }, true);
        first += n;
    }
    return canvas.done();
}

/// Implementation status: Fully implemented
pub fn Polyline(hdc: usize, apt: usize, cpt: i32) callconv(w32cc.WINAPI) i32 {
    const list = guestPoints(apt, cpt) orelse return 0;
    if (list.len < 2) return 0;
    const canvas: Canvas = .of(hdc);
    stroke(&canvas.fb, &canvas.dc, &canvas.pen, .{ .list = list, .by = canvas.origin }, false);
    return canvas.done();
}

/// Implementation status: Fully implemented
pub fn PolylineTo(hdc: usize, apt: usize, cpt: u32) callconv(w32cc.WINAPI) i32 {
    const list = guestPoints(apt, cpt) orelse return 0;
    for (list) |point| _ = LineTo(hdc, point.x, point.y);
    return 1;
}

/// Implementation status: Fully implemented
pub fn PolyPolyline(hdc: usize, apt: usize, asz: usize, csz: u32) callconv(w32cc.WINAPI) i32 {
    const counts = guestCounts(asz, std.math.lossyCast(i32, csz)) orelse return 0;
    var at = apt;
    for (counts) |count| {
        _ = Polyline(hdc, at, count);
        at += @as(usize, @intCast(@max(count, 0))) * @sizeOf(POINT);
    }
    return 1;
}

/// Bézier curves, each from the end of the one before.
/// Implementation status: Fully implemented
pub fn PolyBezier(hdc: usize, apt: usize, cpt: u32) callconv(w32cc.WINAPI) i32 {
    const list = guestPoints(apt, cpt) orelse return 0;
    if (list.len < 4 or list.len % 3 != 1) return 0;
    const canvas: Canvas = .of(hdc);
    var from = list[0];
    for (0..list.len / 3) |i| {
        curve(&canvas, .{ from, list[i * 3 + 1], list[i * 3 + 2], list[i * 3 + 3] });
        from = list[i * 3 + 3];
    }
    return canvas.done();
}

/// Implementation status: Fully implemented
pub fn PolyBezierTo(hdc: usize, apt: usize, cpt: u32) callconv(w32cc.WINAPI) i32 {
    const list = guestPoints(apt, cpt) orelse return 0;
    if (list.len == 0 or list.len % 3 != 0) return 0;
    const canvas: Canvas = .of(hdc);
    for (0..list.len / 3) |i| {
        const end = list[i * 3 + 2];
        curve(&canvas, .{ drawing.movePosition(hdc, end), list[i * 3], list[i * 3 + 1], end });
    }
    return canvas.done();
}

fn curve(canvas: *const Canvas, controls: [4]POINT) void {
    var points: [33]POINT = undefined;
    for (&points, 0..) |*point, i| {
        const t = @as(f64, @floatFromInt(i)) / (points.len - 1);
        const s = 1 - t;
        const weights = [4]f64{ s * s * s, 3 * s * s * t, 3 * s * t * t, t * t * t };
        var x: f64 = 0;
        var y: f64 = 0;
        for (controls, weights) |control, weight| {
            x += weight * @as(f64, @floatFromInt(control.x));
            y += weight * @as(f64, @floatFromInt(control.y));
        }
        // A mean of the controls, so inside their range.
        point.* = .{ .x = std.math.lossyCast(i32, @round(x)), .y = std.math.lossyCast(i32, @round(y)) };
    }
    stroke(&canvas.fb, &canvas.dc, &canvas.pen, .{ .list = &points, .by = canvas.origin }, false);
}

/// Points of the part of an ellipse from the direction of one point to that of another,
/// against the clock or, by the DC, with it.
const Arcs = struct {
    points: [130]POINT = undefined,
    len: usize = 0,
    center: POINT,

    fn of(rc: RECT, from: POINT, to: POINT, clockwise: bool) Arcs {
        const cx = (@as(f64, @floatFromInt(rc.left)) + @as(f64, @floatFromInt(rc.right)) - 1) / 2;
        const cy = (@as(f64, @floatFromInt(rc.top)) + @as(f64, @floatFromInt(rc.bottom)) - 1) / 2;
        const rx = @max(@as(f64, @floatFromInt(@as(i64, rc.right) - rc.left - 1)) / 2, 0.5);
        const ry = @max(@as(f64, @floatFromInt(@as(i64, rc.bottom) - rc.top - 1)) / 2, 0.5);
        const direction = struct {
            fn f(p: POINT, x: f64, y: f64, w: f64, h: f64) f64 {
                return std.math.atan2((y - @as(f64, @floatFromInt(p.y))) / h, (@as(f64, @floatFromInt(p.x)) - x) / w);
            }
        }.f;
        const start = direction(from, cx, cy, rx, ry);
        var sweep = direction(to, cx, cy, rx, ry) - start;
        if (clockwise) {
            if (sweep >= 0) sweep -= 2 * std.math.pi;
        } else if (sweep <= 0) sweep += 2 * std.math.pi;
        var self: Arcs = .{ .center = .{ .x = std.math.lossyCast(i32, @round(cx)), .y = std.math.lossyCast(i32, @round(cy)) } };
        for (0..129) |i| {
            const angle = start + sweep * @as(f64, @floatFromInt(i)) / 128;
            const point: POINT = .{ .x = std.math.lossyCast(i32, @round(cx + rx * @cos(angle))), .y = std.math.lossyCast(i32, @round(cy - ry * @sin(angle))) };
            if (self.len != 0 and std.meta.eql(self.points[self.len - 1], point)) continue;
            self.points[self.len] = point;
            self.len += 1;
        }
        return self;
    }

    fn ofGuest(hdc: usize, box: [4]i32, ends: [4]i32) Arcs {
        const AD_CLOCKWISE = 2;
        return .of(
            .{ .left = @min(box[0], box[2]), .top = @min(box[1], box[3]), .right = @max(box[0], box[2]), .bottom = @max(box[1], box[3]) },
            .{ .x = ends[0], .y = ends[1] },
            .{ .x = ends[2], .y = ends[3] },
            drawing.dcState(hdc).arc_direction == AD_CLOCKWISE,
        );
    }

    fn slice(self: *const Arcs) []align(1) const POINT {
        return self.points[0..self.len];
    }
};

/// Implementation status: Fully implemented
pub fn Arc(hdc: usize, x1: i32, y1: i32, x2: i32, y2: i32, x3: i32, y3: i32, x4: i32, y4: i32) callconv(w32cc.WINAPI) i32 {
    const canvas: Canvas = .of(hdc);
    const arc: Arcs = .ofGuest(hdc, .{ x1, y1, x2, y2 }, .{ x3, y3, x4, y4 });
    stroke(&canvas.fb, &canvas.dc, &canvas.pen, .{ .list = arc.slice(), .by = canvas.origin }, false);
    return canvas.done();
}

/// Implementation status: Fully implemented
pub fn ArcTo(hdc: usize, left: i32, top: i32, right: i32, bottom: i32, xr1: i32, yr1: i32, xr2: i32, yr2: i32) callconv(w32cc.WINAPI) i32 {
    const arc: Arcs = .ofGuest(hdc, .{ left, top, right, bottom }, .{ xr1, yr1, xr2, yr2 });
    for (arc.slice()) |point| _ = LineTo(hdc, point.x, point.y);
    return 1;
}

/// Implementation status: Fully implemented
pub fn Chord(hdc: usize, x1: i32, y1: i32, x2: i32, y2: i32, x3: i32, y3: i32, x4: i32, y4: i32) callconv(w32cc.WINAPI) i32 {
    const arc: Arcs = .ofGuest(hdc, .{ x1, y1, x2, y2 }, .{ x3, y3, x4, y4 });
    return drawPolygons(hdc, arc.slice(), &.{@intCast(arc.len)});
}

/// Implementation status: Fully implemented
pub fn Pie(hdc: usize, left: i32, top: i32, right: i32, bottom: i32, xr1: i32, yr1: i32, xr2: i32, yr2: i32) callconv(w32cc.WINAPI) i32 {
    var arc: Arcs = .ofGuest(hdc, .{ left, top, right, bottom }, .{ xr1, yr1, xr2, yr2 });
    arc.points[arc.len] = arc.center;
    arc.len += 1;
    return drawPolygons(hdc, arc.slice(), &.{@intCast(arc.len)});
}

/// Fills a rectangle of a DC with a brush.
pub fn fillRect(hdc: usize, rect: RECT, brush: *const state.BrushData) void {
    const dc = drawing.dcState(hdc);
    const fb = drawing.surfaceForDc(hdc);
    const origin = dc.effectiveOrigin();
    const paint: Paint = .of(brush, &dc);
    paint.fill(&fb, @as(i64, rect.left) + origin.x, @as(i64, rect.top) + origin.y, @as(i64, rect.right) + origin.x, @as(i64, rect.bottom) + origin.y);
    if (fb.is_screen) renderer.markScreenDirty();
}

const testing = std.testing;

/// Draws with `call` on `w` columns of white and compares each row, `#` being black and
/// `o` gray.
fn expectDrawn(comptime w: usize, comptime want: []const *const [w]u8, pen: state.PenData, brush: state.BrushData, call: *const fn (usize) void) !void {
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    var px: [w * want.len]u32 = @splat(0xFFFFFFFF);
    const hdc = try drawing.testDc(&px, w);
    const pen_handle = state.nextHandle();
    const brush_handle = state.nextHandle();
    try testing.expect(state.registerObject(.{ .handle = pen_handle, .obj_type = .Pen, .data = .{ .pen = pen } }));
    try testing.expect(state.registerObject(.{ .handle = brush_handle, .obj_type = .Brush, .data = .{ .brush = brush } }));
    const dc = state.getDc(hdc).?;
    dc.pen = pen_handle;
    dc.brush = brush_handle;
    dc.bk_mode = 1; // TRANSPARENT
    call(hdc);
    var got: [want.len][w]u8 = undefined;
    for (px, 0..) |pixel, i| got[i / w][i % w] = switch (pixel & 0xFFFFFF) {
        0 => '#',
        0x808080 => 'o',
        else => '.',
    };
    for (want, got) |row, drawn| try testing.expectEqualStrings(row, &drawn);
}

const black_pen: state.PenData = .{ .color = 0, .width = 1, .style = 0 };
const gray_brush: state.BrushData = .{ .color = 0x808080, .style = 0 };

test "an ellipse is closed, symmetric and filled inside its outline" {
    try expectDrawn(10, &.{
        "..#####...",
        ".##ooo##..",
        "##ooooo##.",
        "#ooooooo#.",
        "#ooooooo#.",
        "#ooooooo#.",
        "##ooooo##.",
        ".##ooo##..",
        "..#####...",
        "..........",
    }, black_pen, gray_brush, struct {
        fn f(hdc: usize) void {
            _ = Ellipse(hdc, 0, 0, 9, 9);
        }
    }.f);
}

test "a rounded rectangle has its corners cut and its sides straight" {
    try expectDrawn(12, &.{
        ".#########..",
        "#ooooooooo#.",
        "#ooooooooo#.",
        "#ooooooooo#.",
        "#ooooooooo#.",
        ".#########..",
    }, black_pen, gray_brush, struct {
        fn f(hdc: usize) void {
            _ = RoundRect(hdc, 0, 0, 11, 6, 5, 5);
        }
    }.f);
}

test "wide and dotted pens" {
    try expectDrawn(12, &.{
        "............",
        ".########...",
        ".########...",
        ".########...",
        "............",
        "###...###...",
    }, .{ .color = 0, .width = 3, .style = 0 }, gray_brush, struct {
        fn f(hdc: usize) void {
            _ = drawing.MoveToEx(hdc, 2, 2, 0);
            _ = LineTo(hdc, 7, 2);
            const dotted = state.nextHandle();
            _ = state.registerObject(.{ .handle = dotted, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0, .width = 0, .style = 2 } } });
            state.getDc(hdc).?.pen = dotted;
            _ = drawing.MoveToEx(hdc, 0, 5, 0);
            _ = LineTo(hdc, 12, 5);
        }
    }.f);
}

test "a polygon that folds has the part its fill mode names" {
    const S = struct {
        // Two squares, one inside the other, both with the clock.
        const points = [_]POINT{ .{ .x = 0, .y = 0 }, .{ .x = 7, .y = 0 }, .{ .x = 7, .y = 7 }, .{ .x = 0, .y = 7 }, .{ .x = 2, .y = 2 }, .{ .x = 5, .y = 2 }, .{ .x = 5, .y = 5 }, .{ .x = 2, .y = 5 } };
        const counts = [_]i32{ 4, 4 };
        fn alternate(hdc: usize) void {
            _ = drawPolygons(hdc, &points, &counts);
        }
        fn winding(hdc: usize) void {
            state.getDc(hdc).?.poly_fill = 2;
            alternate(hdc);
        }
    };
    const none: state.PenData = .{ .color = 0, .width = 0, .style = PS_NULL };
    try expectDrawn(8, &.{ "ooooooo.", "ooooooo.", "oo...oo.", "oo...oo.", "oo...oo.", "ooooooo.", "ooooooo.", "........" }, none, gray_brush, S.alternate);
    try expectDrawn(8, &.{ "ooooooo.", "ooooooo.", "ooooooo.", "ooooooo.", "ooooooo.", "ooooooo.", "ooooooo.", "........" }, none, gray_brush, S.winding);
}

test "a hatched brush leaves what is between its lines" {
    try expectDrawn(10, &.{ "oo.....ooo", "o.......o." }, .{ .color = 0, .width = 0, .style = PS_NULL }, .{ .color = 0x808080, .style = 2, .bits = .{ 0xC1, 0x80, 0, 0, 0, 0, 0, 0 } }, struct {
        fn f(hdc: usize) void {
            _ = Rectangle(hdc, 0, 0, 11, 3);
        }
    }.f);
}

test "a pie is a quarter with its two sides" {
    var px: [40 * 40]u32 = @splat(0xFFFFFFFF);
    const saved: drawing.SavedTables = .take();
    defer saved.restore();
    const hdc = try drawing.testDc(&px, 40);
    // From the right against the clock to the top.
    try testing.expectEqual(@as(i32, 1), Pie(hdc, 0, 0, 41, 41, 40, 20, 20, 0));
    try testing.expectEqual(@as(u32, 0xFF000000), px[20 * 40 + 30]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[10 * 40 + 20]);
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), px[30 * 40 + 20]);
    try testing.expectEqual(@as(u32, 0xFF000000), px[20 * 40 + 20]);
}
