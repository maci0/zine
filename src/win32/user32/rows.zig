//! The rows behind a list box, combo box, tab control, list view, header or tree.

const std = @import("std");
const text_utils = @import("../../text_utils.zig");

pub const max_rows = 4096;
/// Of a row's UTF-8 text, terminator included.
pub const max_text = 256;
/// How many controls have rows at once.
pub const max_lists = 64;

pub const Row = struct {
    pub const capacity = max_text;

    text: [max_text]u8 = undefined,
    len: u8 = 0,
    /// Of a tree: whether its children show, and TVITEM.cChildren of an item that
    /// has none yet.
    open: bool = false,
    parental: bool = false,
    /// I_IMAGECALLBACK.
    asks_image: bool = false,
    /// Never 0 and never given again. A tree calls it HTREEITEM.
    handle: u32 = 0,
    /// The handle of the item above in a tree, 0 for none. It is the lower one.
    parent: u32 = 0,
    /// The guest's own value: lParam, or what LB_SETITEMDATA gave.
    param: u32 = 0,
    /// In the image list, -1 for none; the second is of a tree's selected item.
    images: [2]i16 = .{ -1, -1 },
    /// Of an entry of a ComboBoxEx32.
    indent: u8 = 0,
    /// INDEXTOSTATEIMAGEMASK, 0 for none: 1 is an empty check box and 2 a checked one.
    state_image: u4 = 0,
    /// The columns whose text is LPSTR_TEXTCALLBACK, by bit.
    asks_text: u32 = 0,
    /// In a list that takes several, see `message.takesSeveral`.
    selected: bool = false,
    /// What the parent of a list view knows: LVIS_FOCUSED and LVIS_SELECTED.
    told: u2 = 0,

    pub fn slice(row: *const Row) []const u8 {
        return row.text[0..row.len];
    }

    /// Stores UTF-8, cut on a boundary to what fits.
    pub fn store(row: *Row, text: []const u8) void {
        row.len = @intCast(text_utils.copyCString(&row.text, text));
    }
};

const Block = [max_rows]Row;
var spare: [max_lists]*Block = undefined;
var spare_count: usize = 0;

/// Room for the rows of one control, whose contents are undefined; none when memory
/// is out. The caller serializes this and `giveBack`. A block is neither freed nor
/// moved, since the frontend's thread may read a row of a control that the guest
/// destroys. Pages no row reaches are never touched.
pub fn take() []Row {
    if (spare_count > 0) {
        spare_count -= 1;
        return spare[spare_count];
    }
    const bytes = std.heap.page_allocator.rawAlloc(@sizeOf(Block), .of(Block), @returnAddress()) orelse return &.{};
    return @as(*Block, @ptrCast(@alignCast(bytes)));
}

pub fn giveBack(rows: []Row) void {
    if (rows.len != max_rows or spare_count == spare.len) return;
    spare[spare_count] = rows[0..max_rows];
    spare_count += 1;
}

test "a block given back is taken again" {
    const first = take();
    try std.testing.expectEqual(@as(usize, max_rows), first.len);
    const second = take();
    try std.testing.expect(first.ptr != second.ptr);
    giveBack(first);
    try std.testing.expectEqual(first.ptr, take().ptr);
    giveBack(first);
    giveBack(second);
    first[0].store("text");
    try std.testing.expectEqualStrings("text", first[0].slice());
}
