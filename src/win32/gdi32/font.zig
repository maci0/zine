//! The font a DC measures and draws text with.

const std = @import("std");
const state = @import("state.zig");
const renderer = @import("../../gui/renderer.zig");
const font_sheet = @import("../../gui/font_sheet.zig");
const ansi = @import("../../ansi.zig");
const bitmap_font = @import("font5x7.zig");

pub const Font = struct {
    data: state.FontData = .{},
    /// How the frontend draws the font. Without it the text is drawn in the one
    /// bitmap face, but measured by the height of the font.
    sheet: ?*const font_sheet.FontSheet = null,
    /// The frontend draws the text itself, in the font of its UI.
    by_frontend: bool = false,
    /// The frontend draws the text of the control the DC belongs to.
    of_control: bool = false,

    /// The font selected into the DC, or the default one.
    pub fn of(hdc: usize) Font {
        const dc = state.copyDc(hdc) orelse state.empty_dc;
        var font: Font = .{ .by_frontend = dc.text_log != null, .of_control = dc.ui_text };
        if (state.copyObject(dc.font)) |object| {
            if (object.obj_type == .Font) font.data = object.data.font;
        }
        if (!font.by_frontend) font.sheet = font_sheet.find(font.data.key());
        return font;
    }

    /// The CP1252 character for a guest's character; '?' for one without.
    pub fn byteOf(unit: anytype) u8 {
        return if (@TypeOf(unit) == u8) unit else ansi.codepointToByte(unit) orelse '?';
    }

    /// From the top of a line of text to that of the next.
    pub fn lineHeight(self: Font) i32 {
        return if (self.sheet) |sheet| sheet.height() else self.data.tmHeight();
    }

    /// The height the text takes up as it is drawn.
    pub fn drawnHeight(self: Font) i32 {
        return if (self.sheet == null and !self.by_frontend) bitmap_font.glyph_height else self.lineHeight();
    }

    pub fn averageWidth(self: Font) i32 {
        return if (self.sheet) |sheet| sheet.average_width else self.data.aveCharWidth();
    }

    /// How far a character moves the text after it.
    pub fn advance(self: Font, char: u8) i32 {
        return if (self.sheet) |sheet| sheet.advances[char] else self.data.aveCharWidth();
    }

    /// The width the guest is told.
    pub fn measure(self: Font, comptime Unit: type, text: []align(1) const Unit) i32 {
        if (self.by_frontend or self.of_control) if (renderer.uiTextWidth(Unit, text)) |width| return width;
        const sheet = self.sheet orelse return self.data.advanceWidth(@intCast(text.len));
        var width: i64 = 0;
        for (text) |unit| width += sheet.advances[byteOf(unit)];
        return std.math.lossyCast(i32, width);
    }

    /// The width the text takes up as it is drawn.
    pub fn drawnWidth(self: Font, comptime Unit: type, text: []align(1) const Unit) i32 {
        if (self.sheet == null and !self.by_frontend and !self.of_control) return std.math.lossyCast(i32, text.len) *| bitmap_font.glyph_width;
        return self.measure(Unit, text);
    }
};
