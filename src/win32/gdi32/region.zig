//! Regions: sets of pixels as rectangles that do not overlap, in rows from the top
//! to the bottom and from left to right in each, with rows that hold the same
//! columns joined. A set has one such form, so equal ones have equal rectangles.

const std = @import("std");
const w32 = @import("../constants.zig");
const RECT = w32.RECT;

/// Of every list that outlives a call.
pub const allocator = std.heap.page_allocator;

/// Most rectangles of a region.
pub const max_rects = 512;
pub const Buffer = [max_rects]RECT;

/// What a combination keeps, by the RGN_* names.
pub const Op = enum(i32) {
    both = 1,
    either = 2,
    one = 3,
    without = 4,
    copy = 5,

    fn keeps(self: Op, a: bool, b: bool) bool {
        return switch (self) {
            .both => a and b,
            .either => a or b,
            .one => a != b,
            .without => a and !b,
            .copy => a,
        };
    }
};

/// The rectangles of `list` that cover row `y`. They are next to one another.
fn rowOf(list: []const RECT, y: i32) []const RECT {
    const first = for (list, 0..) |rect, i| {
        if (rect.bottom > y) break i;
    } else return &.{};
    var end = first;
    while (end < list.len and list[end].top <= y) end += 1;
    return list[first..end];
}

fn covers(row: []const RECT, x: i32) bool {
    for (row) |rect| if (x >= rect.left and x < rect.right) return true;
    return false;
}

/// Least edge past `at`, or the least one for null.
fn nextEdge(comptime low: []const u8, comptime high: []const u8, lists: [2][]const RECT, at: ?i32) ?i32 {
    var next: ?i32 = null;
    for (lists) |list| for (list) |rect| for ([2]i32{ @field(rect, low), @field(rect, high) }) |edge| {
        if (at) |passed| if (edge <= passed) continue;
        next = @min(next orelse edge, edge);
    };
    return next;
}

/// Stores the combination of two regions in `out`, which is neither of them. Null when
/// it takes more than `max_rects`.
pub fn combine(out: *Buffer, a: []const RECT, b: []const RECT, op: Op) ?[]RECT {
    var len: usize = 0;
    var last_row: usize = 0;
    var top = nextEdge("top", "bottom", .{ a, b }, null) orelse return out[0..0];
    while (nextEdge("top", "bottom", .{ a, b }, top)) |bottom| : (top = bottom) {
        const rows = [2][]const RECT{ rowOf(a, top), rowOf(b, top) };
        const start = len;
        var from: ?i32 = null;
        var x: ?i32 = null;
        while (nextEdge("left", "right", rows, x)) |edge| : (x = edge) {
            const kept = op.keeps(covers(rows[0], edge), covers(rows[1], edge));
            if (kept and from == null) from = edge;
            if (kept) continue;
            const left = from orelse continue;
            from = null;
            if (len == out.len) return null;
            out[len] = .{ .left = left, .top = top, .right = edge, .bottom = bottom };
            len += 1;
        }
        // The row above with the same columns takes this one in.
        const above = out[last_row..start];
        const same = above.len == len - start and above.len != 0 and above[0].bottom == top and for (above, out[start..len]) |p, q| {
            if (p.left != q.left or p.right != q.right) break false;
        } else true;
        if (same) {
            for (above) |*rect| rect.bottom = bottom;
            len = start;
        } else last_row = start;
    }
    return out[0..len];
}

/// The region of a rectangle whose corners may be swapped.
pub fn ofRect(out: *[1]RECT, rect: RECT) []RECT {
    out[0] = .{
        .left = @min(rect.left, rect.right),
        .top = @min(rect.top, rect.bottom),
        .right = @max(rect.left, rect.right),
        .bottom = @max(rect.top, rect.bottom),
    };
    return out[0..@intFromBool(out[0].left != out[0].right and out[0].top != out[0].bottom)];
}

pub fn bounds(list: []const RECT) RECT {
    if (list.len == 0) return .{};
    var all = list[0];
    for (list[1..]) |rect| all = .{
        .left = @min(all.left, rect.left),
        .top = @min(all.top, rect.top),
        .right = @max(all.right, rect.right),
        .bottom = @max(all.bottom, rect.bottom),
    };
    return all;
}

pub fn offset(list: []RECT, dx: i32, dy: i32) void {
    for (list) |*rect| rect.* = .{ .left = rect.left +| dx, .top = rect.top +| dy, .right = rect.right +| dx, .bottom = rect.bottom +| dy };
}

pub fn contains(list: []const RECT, x: i32, y: i32) bool {
    return covers(rowOf(list, y), x);
}

pub fn touches(list: []const RECT, area: RECT) bool {
    for (list) |rect| {
        if (@max(rect.left, area.left) < @min(rect.right, area.right) and @max(rect.top, area.top) < @min(rect.bottom, area.bottom)) return true;
    }
    return false;
}

pub fn equal(a: []const RECT, b: []const RECT) bool {
    return a.len == b.len and std.mem.eql(u8, std.mem.sliceAsBytes(a), std.mem.sliceAsBytes(b));
}

/// NULLREGION, SIMPLEREGION or COMPLEXREGION.
pub fn kindOf(list: []const RECT) i32 {
    return @intCast(@min(list.len, 2) + 1);
}

test "a combination has the pixels of its operation, whatever the shapes" {
    var random: std.Random.DefaultPrng = .init(7);
    const draw = random.random();
    const side = 12;
    for (0..400) |_| {
        var lists: [2]Buffer = undefined;
        var regions: [2][]const RECT = .{ &.{}, &.{} };
        var pixels: [2][side * side]bool = @splat(@splat(false));
        for (0..2) |which| for (0..draw.uintLessThan(usize, 5)) |_| {
            const l, const t = .{ draw.uintLessThan(u8, side), draw.uintLessThan(u8, side) };
            const rect: RECT = .{ .left = l, .top = t, .right = draw.intRangeAtMost(u8, l, side), .bottom = draw.intRangeAtMost(u8, t, side) };
            var one: [1]RECT = undefined;
            var joined: Buffer = undefined;
            const sum = combine(&joined, regions[which], ofRect(&one, rect), .either).?;
            @memcpy(lists[which][0..sum.len], sum);
            regions[which] = lists[which][0..sum.len];
            for (0..side * side) |i| {
                if (i % side >= l and i % side < rect.right and i / side >= t and i / side < rect.bottom) pixels[which][i] = true;
            }
        };
        for ([_]Op{ .both, .either, .one, .without, .copy }) |op| {
            var out: Buffer = undefined;
            const got = combine(&out, regions[0], regions[1], op).?;
            var area: i64 = 0;
            for (got) |rect| area += @as(i64, rect.right - rect.left) * (rect.bottom - rect.top);
            var want: i64 = 0;
            for (0..side * side) |i| {
                const kept = op.keeps(pixels[0][i], pixels[1][i]);
                want += @intFromBool(kept);
                try std.testing.expectEqual(kept, contains(got, @intCast(i % side), @intCast(i / side)));
            }
            // No pixel is in two of them.
            try std.testing.expectEqual(want, area);
            var again: Buffer = undefined;
            try std.testing.expect(equal(got, combine(&again, got, got, .either).?));
        }
    }
}

test "a region that would take too many rectangles is refused" {
    var bars: Buffer = undefined;
    for (&bars, 0..) |*bar, i| {
        const y: i32 = @intCast(i * 2);
        bar.* = .{ .left = 0, .top = y, .right = 9, .bottom = y + 1 };
    }
    const cut = [_]RECT{.{ .left = 4, .top = 0, .right = 5, .bottom = 9999 }};
    var out: Buffer = undefined;
    try std.testing.expectEqual(null, combine(&out, &bars, &cut, .without));
    try std.testing.expectEqual(@as(usize, max_rects), combine(&out, &bars, &cut, .both).?.len);
}
