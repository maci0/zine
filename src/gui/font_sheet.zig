//! Fonts as the frontend draws them, for the text GDI puts into bitmaps. A font is
//! drawn once, on the frontend's thread, and kept.

const std = @import("std");
const runtime = @import("../runtime.zig");
const platform = @import("../platform.zig");
const log = @import("../log.zig");

/// What tells fonts apart, as a LOGFONT has it: a negative height is that of the
/// letters, a positive one that of a line.
pub const Key = struct {
    face: [32]u8 = @splat(0),
    height: i32,
    bold: bool,
    italic: bool,
    fixed_pitch: bool,
};

/// The CP1252 characters from `first` on, `columns` in a row, each in a cell of
/// `cell_width` by `height()` pixels that hold their coverage.
pub const FontSheet = struct {
    pub const first = 32;
    pub const columns = 16;
    pub const rows = (256 - first) / columns;

    const State = enum(u8) { drawing, late, ready, failed };

    key: Key,
    state: std.atomic.Value(State) = .init(.drawing),
    ascent: i32 = 0,
    descent: i32 = 0,
    average_width: i32 = 0,
    widest: i32 = 0,
    cell_width: u32 = 0,
    /// Where a character starts in its cell; an italic one reaches to its left.
    indent: i32 = 0,
    advances: [256]u16 = @splat(0),
    coverage: []const u8 = &.{},

    pub fn height(self: *const FontSheet) i32 {
        return self.ascent + self.descent;
    }

    /// Row `y` of the cell of a character, empty for one the sheet does not have.
    pub fn row(self: *const FontSheet, char: u8, y: usize) []const u8 {
        if (char < first) return &.{};
        const cell: usize = char - first;
        const line = cell / columns * @as(usize, @intCast(self.height())) + y;
        return self.coverage[(line * columns + cell % columns) * self.cell_width ..][0..self.cell_width];
    }

    /// Reports the sheet as drawn, or not.
    pub fn finish(self: *FontSheet, drawn: bool) void {
        self.state.store(if (drawn) .ready else .failed, .release);
    }
};

/// Has the frontend draw a sheet and `finish` it; null in one that draws none.
pub var draw: ?*const fn (*FontSheet) void = null;

var sheets: [128]FontSheet = undefined;
var sheet_count: usize = 0;
var sheets_mutex: runtime.Mutex = .{};
/// How long the first use of a font may hold up the guest.
const patience_ms = 2000;

/// The sheet of a font, or null while there is none.
pub fn find(key: Key) ?*const FontSheet {
    const ask = draw orelse return null;
    sheets_mutex.lock();
    const sheet = for (sheets[0..sheet_count]) |*known| {
        if (std.meta.eql(known.key, key)) break known;
    } else null;
    if (sheet) |known| {
        sheets_mutex.unlock();
        return settled(known);
    }
    if (sheet_count == sheets.len) {
        sheets_mutex.unlock();
        return null;
    }
    const added = &sheets[sheet_count];
    added.* = .{ .key = key };
    sheet_count += 1;
    sheets_mutex.unlock();
    ask(added);
    return settled(added);
}

fn settled(sheet: *FontSheet) ?*const FontSheet {
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        switch (sheet.state.load(.acquire)) {
            .ready => return sheet,
            .failed, .late => return null,
            .drawing => {},
        }
        if (waited == patience_ms) break;
        platform.sleep(std.time.ns_per_ms);
    }
    // Whoever draws next does not wait again, but uses the sheet once it is there.
    if (sheet.state.cmpxchgStrong(.drawing, .late, .acq_rel, .acquire) == null) log.warn("gui: no font '{s}' from the frontend after {d} ms", .{ std.mem.sliceTo(&sheet.key.face, 0), patience_ms });
    return null;
}

/// Forgets the sheets; for tests, which make their own.
pub fn reset() void {
    sheets_mutex.lock();
    defer sheets_mutex.unlock();
    sheet_count = 0;
}

test "a font is drawn once, and one that cannot be drawn is left to the caller" {
    const Fake = struct {
        var asked: u32 = 0;
        fn drawSheet(sheet: *FontSheet) void {
            asked += 1;
            sheet.ascent = 2;
            sheet.cell_width = 1;
            sheet.finish(sheet.key.height > 0);
        }
    };
    const saved = draw;
    defer {
        draw = saved;
        reset();
    }
    const key: Key = .{ .height = 12, .bold = false, .italic = false, .fixed_pitch = false };
    var small = key;
    small.height = 0;
    try std.testing.expectEqual(null, find(key));
    draw = &Fake.drawSheet;
    const sheet = find(key).?;
    try std.testing.expectEqual(sheet, find(key).?);
    try std.testing.expectEqual(null, find(small));
    try std.testing.expectEqual(null, find(small));
    try std.testing.expectEqual(2, Fake.asked);
}
