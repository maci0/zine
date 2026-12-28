//! GDI object and device-context tables shared by the GDI32 submodules.
//!
//! Holds the types, tables, mutex and handle allocation that
//! `gdi32/object.zig`, `gdi32/dc.zig` and `gdi32/drawing.zig` all reach.
//! It lives here, not in the `gdi32.zig` facade, so those submodules need not
//! import the facade that registers them, which would be a cycle (`gdi32 ->
//! gdi32/dc -> gdi32`). The facade re-exports every name.

const std = @import("std");
const FontKey = @import("../../gui/font_sheet.zig").Key;
const runtime = @import("../../runtime.zig");
const w32 = @import("../constants.zig");
const region = @import("region.zig");

/// Shared handle counter for GDI objects. Atomic, or two guest threads creating
/// objects at once could get the same handle.
var next_gdi_handle: std.atomic.Value(u32) = std.atomic.Value(u32).init(0xA0000001);

/// Allocates a new unique GDI handle.
pub fn nextHandle() usize {
    return next_gdi_handle.fetchAdd(1, .monotonic);
}

/// Tracks pixel buffers returned by CreateDIBSection so BitBlt can
/// look up the source bitmap's pixel data.
pub const DibInfo = struct {
    /// GDI bitmap handle.
    handle: usize,
    /// ppvBits pointer (pixel data) in host memory.
    buffer: usize,
    /// Width of the bitmap in pixels.
    width: u32,
    /// Height of the bitmap in pixels.
    height: u32,
    /// Bits per pixel (e.g., 24, 32).
    bpp: u16,
    /// Exact length of the allocation at `buffer`. Only meaningful together
    /// with `owned`; needed to free the right span.
    alloc_len: usize = 0,
    /// True when zine allocated the pixel buffer (CreateCompatibleBitmap /
    /// CreateDIBSection) and DeleteObject must release it. Registrations of
    /// caller-owned buffers (tests, stack scratch) leave this false.
    owned: bool = false,
    /// CreateDIBSection made it: `buffer` came from `shared.raw_alloc`, where
    /// the guest can reach it, not from the page allocator.
    section: bool = false,
    /// A positive biHeight: the first stored row is the bottom of the image.
    bottom_up: bool = false,
    /// Whether a 16bpp pixel is 5-6-5 instead of 5-5-5.
    rgb565: bool = false,
    /// Color table of an indexed DIB section, 256 RGBQUADs; 0 for none.
    palette: usize = 0,
};

/// Type identifiers for GDI objects.
pub const ObjectType = enum {
    Bitmap,
    Brush,
    Pen,
    Font,
    Palette,
    Region,
};

/// Data for solid or styled brushes.
pub const BrushData = struct {
    /// RGB color value.
    color: u32,
    /// BS_SOLID (0), BS_NULL (1), BS_HATCHED (2) or BS_PATTERN (3).
    style: i32,
    /// The rows of an 8x8 pattern of two colors, the first pixel in the high bit. A set
    /// bit of a hatch has `color`, one of a bitmap the background color of the DC.
    bits: [8]u8 = @splat(0),
    /// COLORREFs of a pattern of more colors, which DeleteObject frees.
    pixels: ?*const [64]u32 = null,
};

/// Data for solid or styled pens.
pub const PenData = struct {
    /// RGB color value.
    color: u32,
    /// Width of the pen in pixels.
    width: i32,
    /// Pen style (e.g., solid, dashed).
    style: i32,
};

/// Data for logical fonts (from LOGFONT / CreateFont parameters).
pub const FontData = struct {
    /// Font height in logical units (negative = character height, positive = cell height).
    height: i32 = 13,
    /// Average character width (0 = system default derived from height).
    width: i32 = 0,
    /// Font weight (400 = FW_NORMAL, 700 = FW_BOLD).
    weight: i32 = 400,
    /// Character set (0 = ANSI_CHARSET).
    charset: u32 = 0,
    /// Italic flag.
    italic: bool = false,
    underline: bool = false,
    strike_out: bool = false,
    /// lfPitchAndFamily asks for FIXED_PITCH.
    fixed_pitch: bool = false,
    /// Face name (up to 31 chars + null).
    face_name: [32]u8 = @as([32]u8, @splat(0)),
    face_len: u8 = 0,

    /// What the frontend draws the font by.
    pub fn key(self: FontData) FontKey {
        return .{ .face = self.face_name, .height = self.height, .bold = self.weight >= 600, .italic = self.italic, .fixed_pitch = self.fixed_pitch };
    }

    /// Derive tmHeight from the font height parameter.
    /// Win32 convention: negative = character height, positive = cell height.
    pub fn tmHeight(self: FontData) i32 {
        // i64: lfHeight is a guest i32, and negating INT32_MIN has no i32
        // counterpart. The result feeds the height * 46 product in
        // aveCharWidth, so it is clamped to a range that keeps that in range
        // too rather than wrapping.
        const raw: i64 = if (self.height < 0) -@as(i64, self.height) else if (self.height > 0) self.height else 13;
        const h = @min(@max(raw, 1), 0x0100_0000);
        return @intCast(h);
    }

    /// Derive average character width proportional to height.
    /// MS Sans Serif at 13px height has aveCharWidth=6, roughly height * 0.46.
    pub fn aveCharWidth(self: FontData) i32 {
        if (self.width > 0) return self.width;
        // i64: tmHeight reaches 0x0100_0000, and 46x that overflows i32.
        const h: i64 = self.tmHeight();
        return @intCast(@max(@divTrunc(h * 46, 100), 1));
    }

    /// Total advance width for `count` characters at this font's average
    /// width, saturated to i32 range. The count is guest-controlled (string
    /// length or `cchString`), and the i32 product traps in safe builds (or
    /// wraps negative in ReleaseFast) once it passes INT32_MAX: a 6px-wide
    /// font over 400M characters, or any width over INT32_MAX characters.
    /// Saturating keeps the value a guest can reason about (a huge width,
    /// never a negative extent for a positive count).
    pub fn advanceWidth(self: FontData, count: i64) i32 {
        const n: i64 = @max(count, 0);
        const total: i64 = @as(i64, self.aveCharWidth()) * n;
        return @intCast(std.math.clamp(total, std.math.minInt(i32), std.math.maxInt(i32)));
    }
};

test "FontData advanceWidth saturates instead of overflowing i32" {
    const testing = std.testing;
    const font: FontData = .{ .height = 13 }; // aveCharWidth 5
    try testing.expectEqual(@as(i32, 0), font.advanceWidth(0));
    try testing.expectEqual(@as(i32, 0), font.advanceWidth(-3));
    try testing.expectEqual(@as(i32, 15), font.advanceWidth(3));
    // 5 * INT32_MAX overflows i32: saturate at INT32_MAX, never wrap/trap.
    try testing.expectEqual(std.math.maxInt(i32), font.advanceWidth(std.math.maxInt(i32)));
    // An explicit guest width is used verbatim, still saturating.
    const wide: FontData = .{ .width = std.math.maxInt(i32) };
    try testing.expectEqual(std.math.maxInt(i32), wide.advanceWidth(2));
    try testing.expectEqual(std.math.maxInt(i32), wide.advanceWidth(1));
}

/// A generic GDI object container.
pub const GdiObject = struct {
    /// Unique handle.
    handle: usize,
    /// Type of the object.
    obj_type: ObjectType,
    /// Object-specific data.
    data: union(enum) {
        bitmap: DibInfo,
        brush: BrushData,
        pen: PenData,
        font: FontData,
        /// Rectangles as `region.zig` keeps them, from `region.allocator`.
        region: []w32.RECT,
        none: void,
    },
};

pub var gdi_objects: [512]GdiObject = @as([512]GdiObject, @splat(.{ .handle = 0, .obj_type = .Bitmap, .data = .{ .none = {} } }));
pub var gdi_object_count: usize = 0;

/// Handle -> slot index over the live prefix of a handle table, so the per-draw
/// lookups are one probe instead of a table scan under gdi_mutex. Kept in step
/// with the table by every mutator (register/unregister/upsert), the same
/// places that move entries with swap-remove. Tests restore the tables
/// wholesale without snapshotting the index, so lookups VERIFY the slot's
/// handle before trusting it and fall back to the scan on any mismatch: a
/// stale index costs time, not correctness. Every caller holds gdi_mutex.
fn HandleIndex(comptime entries: anytype, comptime count: *usize) type {
    return struct {
        const slot_count = entries.len * 2;
        const mask = slot_count - 1;
        var slots: [slot_count]?u16 = @splat(null);

        inline fn home(handle: usize) usize {
            // Multiplicative hash: sequential handles (nextHandle) spread across
            // slots instead of clustering at the low end. The 64-bit constant
            // needs a u64 multiply so 32-bit targets truncate explicitly.
            return @as(usize, @truncate(@as(u64, @truncate(handle)) *% 0x9E3779B97F4A7C15)) & mask;
        }

        fn names(idx: usize, handle: usize) bool {
            return idx < count.* and entries[idx].handle == handle;
        }

        /// Slot of `handle` in the table, or null.
        fn find(handle: usize) ?usize {
            if (handle != 0) {
                var probe = home(handle);
                for (0..slot_count) |_| {
                    const idx = slots[probe] orelse break;
                    if (names(idx, handle)) return idx;
                    // Stale/displaced entry: keep probing. A swap-remove that a
                    // wholesale table restore skipped can only make this slower.
                    probe = (probe + 1) & mask;
                }
            }
            for (entries[0..count.*], 0..) |*entry, i| {
                if (entry.handle == handle) return i;
            }
            return null;
        }

        /// Publishes `handle -> idx`.
        fn put(handle: usize, idx: usize) void {
            if (handle == 0) return;
            var probe = home(handle);
            for (0..slot_count) |_| {
                const cur = slots[probe];
                if (cur == null or cur.? == idx or names(cur.?, handle)) {
                    slots[probe] = @intCast(idx);
                    return;
                }
                // Occupied by another handle's entry: linear-probe onward. The
                // index has twice the table's slots, so a free slot on the
                // chain exists absent stale pileup, which the verified
                // fallback in `find` already tolerates.
                probe = (probe + 1) & mask;
            }
        }

        /// Drops `idx` from `handle`'s probe chain using backward-shift
        /// deletion so displaced entries later in the cluster stay reachable
        /// on O(1) probes.
        fn remove(handle: usize, idx: usize) void {
            var hole = home(handle);
            for (0..slot_count) |_| {
                if ((slots[hole] orelse return) == idx) break;
                hole = (hole + 1) & mask;
            } else return;

            var scan = (hole + 1) & mask;
            for (0..slot_count) |_| {
                const resident = slots[scan] orelse break;
                if (resident >= count.*) {
                    // Stale slot from a wholesale test restore: clear and keep compacting.
                    slots[scan] = null;
                } else if (((scan -% home(entries[resident].handle)) & mask) >= ((scan -% hole) & mask)) {
                    // The hole lies cyclically in [home, scan): move the resident into it.
                    slots[hole] = resident;
                    hole = scan;
                }
                scan = (scan + 1) & mask;
            }
            slots[hole] = null;
        }

        /// Takes the entry at `idx` out of the table and moves the last one
        /// there, so that create/delete cycles do not exhaust the slots.
        fn swapRemove(idx: usize, empty: @TypeOf(entries[0])) void {
            const last = count.* - 1;
            remove(entries[idx].handle, idx);
            if (last != idx) {
                const moved = entries[last].handle;
                entries[idx] = entries[last];
                remove(moved, last);
                put(moved, idx);
            }
            entries[last] = empty;
            count.* = last;
        }
    };
}

const gdi_index = HandleIndex(&gdi_objects, &gdi_object_count);

/// Aggregate cap on owned DIB pixel bytes across the whole table. The
/// per-bitmap `max_dib_bytes` bounds one allocation; without this sum a
/// guest creating 512 max-size bitmaps (the table size) reserves up to
/// 128 GiB of host memory, with each allocation within its own bound.
/// Charged in registerDib, released in unregisterObjectCopy.
pub const max_total_dib_bytes: u64 = 256 * 1024 * 1024;
var owned_dib_bytes: u64 = 0;

/// Owned pixel bytes currently charged against `max_total_dib_bytes`.
pub fn totalOwnedDibBytes() u64 {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    return owned_dib_bytes;
}

/// Guards `gdi_objects`/`gdi_object_count` and the DC table below. Without it,
/// two guest threads creating/deleting objects could claim the same slot, and
/// swap-remove racing a register could drop the last entry twice. Sections are
/// table scans only: no guest calls, no allocation frees inside.
pub var gdi_mutex: runtime.Mutex = .{};

/// The stock GDI object `fnObject` names (WHITE_BRUSH..DEFAULT_GUI_FONT),
/// or null for an unknown kind. Pure data: `object.GetStockObject`
/// registers it lazily.
pub fn stockObject(fnObject: i32, handle: usize) ?GdiObject {
    const obj_type: ObjectType, const data: @FieldType(GdiObject, "data") = switch (fnObject) {
        // WHITE_BRUSH, LTGRAY_BRUSH, GRAY_BRUSH, DKGRAY_BRUSH, BLACK_BRUSH and NULL_BRUSH.
        0...5 => .{ .Brush, .{ .brush = .{
            .color = ([_]u32{ 0x00FFFFFF, 0x00C0C0C0, 0x00808080, 0x00404040, 0, 0 })[@intCast(fnObject)],
            .style = @intFromBool(fnObject == 5),
        } } },
        6 => .{ .Pen, .{ .pen = .{ .color = 0x00FFFFFF, .width = 1, .style = 0 } } }, // WHITE_PEN
        7 => .{ .Pen, .{ .pen = .{ .color = 0, .width = 1, .style = 0 } } }, // BLACK_PEN
        8 => .{ .Pen, .{ .pen = .{ .color = 0, .width = 0, .style = 5 } } }, // NULL_PEN
        // 9 is unassigned in the wingdi.h GetStockObject numbering.
        10, 11, 16 => .{ .Font, .{ .font = .{ .fixed_pitch = true } } }, // OEM_, ANSI_ and SYSTEM_FIXED_FONT
        12...14 => .{ .Font, .{ .font = .{} } },
        17 => .{ .Font, .{ .font = .{ .face_name = "MS Shell Dlg".* ++ @as([20]u8, @splat(0)), .face_len = 12 } } }, // DEFAULT_GUI_FONT
        15 => .{ .Palette, .{ .none = {} } }, // DEFAULT_PALETTE
        else => return null,
    };
    return .{ .handle = handle, .obj_type = obj_type, .data = data };
}

/// Adds an object to the table. False when all 512 slots are live: the caller
/// must report the failure to the guest rather than hand out a handle no
/// lookup can resolve, which would leave FindObject and SelectObject disagreeing
/// about an object the guest was told exists.
pub fn registerObject(obj: GdiObject) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    return registerObjectLocked(obj);
}

fn registerObjectLocked(obj: GdiObject) bool {
    // Upsert by handle: re-registering the same handle (stock-object
    // setup re-run, retry after a partial create) must converge on one
    // entry, not stack duplicates that shadow each other in lookups and
    // survive a single unregister.
    if (obj.handle != 0) {
        if (gdi_index.find(obj.handle)) |idx| {
            gdi_objects[idx] = obj;
            return true;
        }
    }
    if (gdi_object_count >= gdi_objects.len) return false;
    gdi_objects[gdi_object_count] = obj;
    gdi_index.put(obj.handle, gdi_object_count);
    gdi_object_count += 1;
    return true;
}

/// Copies the object for `handle` out under the lock. Callers must not hold
/// a pointer into the table: swap-remove moves entries, so a borrowed
/// pointer can name a different object after a concurrent unregister.
pub fn copyObject(handle: usize) ?GdiObject {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const idx = gdi_index.find(handle) orelse return null;
    return gdi_objects[idx];
}

pub fn findObject(handle: usize) ?*const GdiObject {
    // Borrowed pointer into the table; safe only because old callers read
    // it immediately on the guest thread. Prefer copyObject/findDibCopy.
    for (gdi_objects[0..gdi_object_count]) |*obj| {
        if (obj.handle == handle) return obj;
    }
    return null;
}

/// Removes an object from the table (DeleteObject).
pub fn unregisterObject(handle: usize) bool {
    _ = unregisterObjectCopy(handle);
    return true;
}

/// Removes `handle` and copies its entry out under the same lock, so the
/// caller can free an owned buffer after the entry stops resolving (see
/// `stub_DeleteObject`): no window where a freed buffer still resolves.
pub fn unregisterObjectCopy(handle: usize) ?GdiObject {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const i = gdi_index.find(handle) orelse return null;
    const removed = gdi_objects[i];
    if (removed.obj_type == .Bitmap and removed.data.bitmap.owned) {
        owned_dib_bytes -|= removed.data.bitmap.alloc_len;
    }
    gdi_index.swapRemove(i, .{ .handle = 0, .obj_type = .Bitmap, .data = .{ .none = {} } });
    return removed;
}

/// Registers a bitmap in the object table. `owned` marks pixel buffers that
/// DeleteObject must free (see DibInfo.owned). Returns false when the table
/// is full so callers can release their buffer instead of leaking it.
pub fn registerDib(handle: usize, buffer: usize, width: u32, height: u32, bpp: u16, alloc_len: usize, owned: bool) bool {
    return registerBitmap(.{ .handle = handle, .buffer = buffer, .width = width, .height = height, .bpp = bpp, .alloc_len = alloc_len, .owned = owned });
}

/// `registerDib` for a bitmap that needs the other fields too.
pub fn registerBitmap(dib: DibInfo) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    // Charge owned bytes against the aggregate cap before publishing the
    // entry: callers allocate first and free on a false return, so
    // refusing here releases nothing extra. An upsert of an existing
    // handle releases its old charge first (same handle, new buffer).
    var charged = owned_dib_bytes;
    if (dib.owned) {
        if (dib.handle != 0) {
            if (gdi_index.find(dib.handle)) |idx| {
                const entry = &gdi_objects[idx];
                if (entry.obj_type == .Bitmap and entry.data.bitmap.owned) charged -|= entry.data.bitmap.alloc_len;
            }
        }
        charged += dib.alloc_len;
        if (charged > max_total_dib_bytes) return false;
    }
    if (!registerObjectLocked(.{ .handle = dib.handle, .obj_type = .Bitmap, .data = .{ .bitmap = dib } })) return false;
    owned_dib_bytes = charged;
    return true;
}

/// Largest pixel buffer GDI allocates for a bitmap, in bytes. Win32 documents
/// no cap, but the request must fit the size arithmetic below, and a guest
/// asking for more than this has no allocation that could be served anyway.
pub const max_dib_bytes: u64 = 256 * 1024 * 1024;

/// Bytes in one scan line of a DIB, padded up to a 4-byte boundary:
/// `(((width * bit_count) + 31) / 32) * 4`. Dividing the bit count by 8 first
/// drops the remainder, so a 1bpp or 4bpp row could come out as 0 bytes. A bit
/// count of 0 is the 32bpp default the callers assume.
pub fn dibRowStride(width: u32, bit_count: u16) u64 {
    const bits: u64 = if (bit_count == 0) @as(u64, width) * 32 else @as(u64, width) * bit_count;
    return ((bits + 31) / 32) * 4;
}

/// Pixel slice for a registered DIB.
///
/// The length comes from the recorded allocation, not from
/// `width * height * 4`: CreateDIBSection honours the guest's `biBitCount`,
/// so a 1/2/4-bpp DIB is allocated with fewer than 4 bytes per pixel and
/// slicing it at 4 would hand callers a span past the allocation. An
/// `alloc_len` of 0 means the registration is untracked (caller-owned
/// scratch, as tests use), and only then does the nominal size stand.
pub fn dibSurface(dib: *const DibInfo) []u8 {
    return @as([*]u8, @ptrFromInt(dib.buffer))[0..dibPixelLen(dib)];
}

/// Copies the DibInfo for `handle` out under the lock (see copyObject).
pub fn findDibCopy(handle: usize) ?DibInfo {
    const obj = copyObject(handle) orelse return null;
    if (obj.obj_type != .Bitmap) return null;
    return obj.data.bitmap;
}

/// Bytes a blit may touch in this DIB's pixel buffer. A registered bitmap
/// allocated by zine carries its exact length, and a DIB narrower than 32 bits
/// per pixel stores fewer bytes than `width * height * 4` claims, so the
/// allocation is the bound. A caller-registered buffer (no recorded length) is
/// a 32bpp scratch of the declared size.
pub fn dibPixelLen(dib: *const DibInfo) usize {
    // u128 for the product: guest dimensions close to u32 max would wrap u64.
    const declared: u128 = @as(u128, dib.width) * dib.height * 4;
    const ceiling: u128 = std.math.maxInt(usize);
    const by_allocation: u128 = if (dib.alloc_len == 0) declared else @min(declared, @as(u128, dib.alloc_len));
    return @intCast(@min(by_allocation, ceiling));
}

/// Tracks active GDI Device Contexts (DCs).
pub const DeviceContext = struct {
    /// Unique DC handle.
    handle: usize,
    /// Selected bitmap handle.
    bitmap: usize,
    /// Selected brush handle.
    brush: usize,
    /// Selected pen handle.
    pen: usize,
    /// Selected font handle.
    font: usize,
    /// Background mode (1 = TRANSPARENT, 2 = OPAQUE).
    bk_mode: i32,
    /// Background color (RGB).
    bk_color: u32,
    /// Text color (RGB).
    text_color: u32,
    /// Raster operation mode (R2_COPYPEN = 13 default).
    rop2: i32,
    /// Bitmap stretching mode (BLACKONWHITE = 1 default).
    stretch_mode: i32,
    /// Text alignment flags (TA_LEFT | TA_TOP = 0 default).
    text_align: u32,
    /// Mapping mode (MM_TEXT = 1 default).
    map_mode: i32,
    /// Where LineTo starts.
    position: w32.POINT = .{},
    /// Viewport origin (SetViewportOrgEx), added to drawing coordinates.
    origin_x: i32 = 0,
    origin_y: i32 = 0,
    /// Window origin offset (SetWindowOrgEx / OffsetWindowOrgEx); subtracted from drawing coords.
    win_origin_x: i32 = 0,
    win_origin_y: i32 = 0,
    /// Whether it draws on the selected bitmap only, never on the screen.
    memory: bool = false,
    /// The part of the screen a child window's DC draws on.
    area: ?w32.RECT = null,
    /// What the guest clips drawing to, in pixels from the DC's corner, null for
    /// nothing. This and the next two come from `region.allocator`.
    clip: ?[]w32.RECT = null,
    /// What of the window neither its children nor windows before it cover, or null.
    visible: ?[]w32.RECT = null,
    /// What is drawn on: the two together, or null for everything.
    drawn: ?[]w32.RECT = null,
    /// Where patterns start (SetBrushOrgEx).
    brush_origin: w32.POINT = .{},
    /// ALTERNATE (1) or WINDING (2).
    poly_fill: i32 = 1,
    /// AD_COUNTERCLOCKWISE (1) or AD_CLOCKWISE (2).
    arc_direction: i32 = 1,
    /// It belongs to a control whose text the frontend draws, in its own font.
    ui_text: bool = false,
    /// Takes the text drawn into it, which then is not in the bitmap.
    text_log: ?*TextLog = null,

    /// Where the guest's (0, 0) is on the surface, which starts at the screen's
    /// corner for a child window that lies partly beyond it.
    pub fn effectiveOrigin(self: DeviceContext) w32.POINT {
        const from = self.corner();
        const logical = self.logicalOrigin();
        return .{ .x = logical.x +% from.x, .y = logical.y +% from.y };
    }

    /// Where the guest's (0, 0) is from the DC's corner.
    pub fn logicalOrigin(self: DeviceContext) w32.POINT {
        return .{ .x = self.origin_x -% self.win_origin_x, .y = self.origin_y -% self.win_origin_y };
    }

    /// Where the DC's corner is on the surface.
    pub fn corner(self: DeviceContext) w32.POINT {
        const area = self.area orelse return .{};
        return .{ .x = @min(area.left, 0), .y = @min(area.top, 0) };
    }
};

/// Text of an owner-drawn control for the frontend to draw, one run per line: the
/// number of the look, the box (x, y, width, height) in pixels, the COLORREF, and
/// the text in UTF-8.
pub const TextLog = struct {
    writer: std.Io.Writer,
    look: usize = 0,

    /// Leaves out a run that does not fit.
    pub fn add(self: *TextLog, x: i32, y: i32, width: i32, height: i32, color: u32, text: []const u8) void {
        var utf8: [512]u8 = undefined;
        const before = self.writer.end;
        self.writer.print("{d} {d} {d} {d} {d} {d} ", .{ self.look, x, y, width, height, color }) catch return self.cut(before);
        for (@import("../../ansi.zig").toUtf8(text, &utf8)) |byte| if (byte >= ' ') self.writer.writeByte(byte) catch return self.cut(before);
        self.writer.writeByte('\n') catch return self.cut(before);
    }

    fn cut(self: *TextLog, end: usize) void {
        self.writer.end = end;
    }
};

/// A DC slot that belongs to no handle: handle 0 with the Win32 defaults for
/// every selection and mode. Registering a DC overwrites this, and freeing one
/// puts it back.
pub const empty_dc: DeviceContext = .{
    .handle = 0,
    .bitmap = 0,
    .brush = 0,
    .pen = 0,
    .font = 0,
    .bk_mode = 2,
    .bk_color = 0x00FFFFFF,
    .text_color = 0x00000000,
    .rop2 = 13,
    .stretch_mode = 1,
    .text_align = 0,
    .map_mode = 1,
};

/// Global table of active Device Contexts.
pub var dc_entries: [256]DeviceContext = @splat(empty_dc);
/// Current number of registered DCs.
pub var dc_count: usize = 0;

const dc_index = HandleIndex(&dc_entries, &dc_count);

/// Retrieves a pointer to the DeviceContext for the given handle.
/// Borrowed: swap-remove moves entries, so prefer copyDc for reads that
/// must survive a concurrent unregisterDc.
pub fn getDc(handle: usize) ?*DeviceContext {
    const idx = dc_index.find(handle) orelse return null;
    return &dc_entries[idx];
}

/// Copies the DeviceContext for `handle` out under `gdi_mutex`.
pub fn copyDc(handle: usize) ?DeviceContext {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const idx = dc_index.find(handle) orelse return null;
    return dc_entries[idx];
}

/// Removes a DC from the table (DeleteDC). Returns true when found.
pub fn unregisterDc(handle: usize) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const i = dc_index.find(handle) orelse return false;
    const dc = &dc_entries[i];
    for ([_]*?[]w32.RECT{ &dc.clip, &dc.visible, &dc.drawn }) |list| replaceList(list, null);
    dc_index.swapRemove(i, empty_dc);
    return true;
}

/// Puts a copy of `rects` in place of a list; nothing when there is no memory for it.
fn replaceList(list: *?[]w32.RECT, rects: ?[]const w32.RECT) void {
    if (list.*) |old| region.allocator.free(old);
    list.* = if (rects) |new| region.allocator.dupe(w32.RECT, new) catch null else null;
}

/// Replaces what of a DC is drawn on, by the guest's choice or by that of the window.
pub fn setDcClip(handle: usize, comptime which: enum { clip, visible }, rects: ?[]const w32.RECT) void {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return;
    const list = &@field(dc, @tagName(which));
    if (if (list.*) |old| rects != null and region.equal(old, rects.?) else rects == null) return;
    replaceList(list, rects);
    refreshDrawn(dc);
}

/// Works out `drawn` again. Caller holds `gdi_mutex`.
pub fn refreshDrawn(dc: *DeviceContext) void {
    var both: region.Buffer = undefined;
    const clip = dc.clip orelse return replaceList(&dc.drawn, dc.visible);
    const visible = dc.visible orelse return replaceList(&dc.drawn, clip);
    replaceList(&dc.drawn, region.combine(&both, clip, visible, .both) orelse clip);
}

/// Copies a list of a DC, or null when it has none.
pub fn copyDcClip(handle: usize, comptime which: enum { clip, drawn }, out: *region.Buffer) ?[]w32.RECT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return null;
    const list = @field(dc, @tagName(which)) orelse return null;
    @memcpy(out[0..list.len], list);
    return out[0..list.len];
}

/// Copies the rectangles of a region object, or null for another handle.
pub fn copyRegion(handle: usize, out: *region.Buffer) ?[]w32.RECT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const object = &gdi_objects[gdi_index.find(handle) orelse return null];
    if (object.data != .region) return null;
    const list = object.data.region;
    @memcpy(out[0..list.len], list);
    return out[0..list.len];
}

/// Replaces the rectangles of a region object. False for another handle or no memory.
pub fn storeRegion(handle: usize, rects: []const w32.RECT) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const object = &gdi_objects[gdi_index.find(handle) orelse return false];
    if (object.data != .region) return false;
    const new = region.allocator.dupe(w32.RECT, rects) catch return false;
    region.allocator.free(object.data.region);
    object.data.region = new;
    return true;
}

/// Registers a new DeviceContext handle in the global table. False when all
/// slots are live: the caller must return NULL rather than a handle that
/// names no entry, or SelectObject and TextOut would do nothing while reporting
/// success.
pub fn registerDc(handle: usize) bool {
    // A new DC starts with the BLACK_PEN and WHITE_BRUSH selected (like
    // real Windows). These stock handles must be registered objects so
    // SelectObject can restore them: with 0 here, `SelectObject(dc, old)` with
    // old==0 would do nothing and the DC would keep the previously selected
    // object (e.g. a blue pen across paint calls).
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    // Upsert by handle: registering the same DC twice (retry/replay of
    // GetDC) must not stack a second entry that shadows the first and
    // survives one unregisterDc.
    if (dc_index.find(handle) != null) return true;
    if (dc_count >= dc_entries.len) return false;
    if (gdi_index.find(0x0B0B0015) == null) {
        _ = registerObjectLocked(.{
            .handle = 0x0B0B0015,
            .obj_type = .Bitmap,
            .data = .{ .bitmap = .{ .handle = 0x0B0B0015, .buffer = 0, .width = 1, .height = 1, .bpp = 1 } },
        });
    }
    const dc = &dc_entries[dc_count];
    dc.* = empty_dc;
    dc.handle = handle;
    dc.bitmap = 0x0B0B0015; // default 1x1 stock bitmap (Windows returns non-NULL on first SelectObject)
    dc.brush = 0x0B0B0000; // WHITE_BRUSH
    dc.pen = 0x0B0B0007; // BLACK_PEN
    dc.font = 0x0B0B0011; // DEFAULT_GUI_FONT
    dc_index.put(handle, dc_count);
    dc_count += 1;
    return true;
}

/// Reads the effective drawing origin offset (viewport - window origin) for a DC.
pub fn getDcOrigin(handle: usize) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    return dc.effectiveOrigin();
}

/// Reads the viewport origin of a DC.
pub fn getViewportOrg(handle: usize) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    return .{ .x = dc.origin_x, .y = dc.origin_y };
}

/// Reads the window origin of a DC.
pub fn getWindowOrg(handle: usize) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    return .{ .x = dc.win_origin_x, .y = dc.win_origin_y };
}

/// Updates the window origin offset (SetWindowOrgEx) for a DC.
pub fn setWindowOrg(handle: usize, x: i32, y: i32) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    const old: w32.POINT = .{ .x = dc.win_origin_x, .y = dc.win_origin_y };
    dc.win_origin_x = x;
    dc.win_origin_y = y;
    return old;
}

/// Offsets the window origin (OffsetWindowOrgEx) for a DC.
pub fn offsetWindowOrg(handle: usize, dx: i32, dy: i32) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    const old: w32.POINT = .{ .x = dc.win_origin_x, .y = dc.win_origin_y };
    dc.win_origin_x +%= dx;
    dc.win_origin_y +%= dy;
    return old;
}

/// Offsets the viewport origin (OffsetViewportOrgEx) for a DC.
pub fn offsetViewportOrg(handle: usize, dx: i32, dy: i32) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    const old: w32.POINT = .{ .x = dc.origin_x, .y = dc.origin_y };
    dc.origin_x +%= dx;
    dc.origin_y +%= dy;
    return old;
}

/// Makes a DC that of a child window: see `area` and `ui_text`.
pub fn setDcArea(handle: usize, area: ?w32.RECT, ui_text: bool) void {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return;
    dc.area = area;
    dc.ui_text = ui_text;
}

/// Sets the viewport origin of a DC.
pub fn setDcOrigin(handle: usize, x: i32, y: i32) w32.POINT {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc = getDc(handle) orelse return .{};
    const old: w32.POINT = .{ .x = dc.origin_x, .y = dc.origin_y };
    dc.origin_x = x;
    dc.origin_y = y;
    return old;
}

/// Binds a bitmap to a device context.
pub fn bindDcBitmap(dc_handle: usize, bmp_handle: usize) void {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    if (getDc(dc_handle)) |dc_entry| {
        dc_entry.bitmap = bmp_handle;
    }
}

/// Copies the DIB info selected into a DC out under a single lock acquisition.
pub fn getDcDibCopy(dc_handle: usize) ?DibInfo {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const dc_idx = dc_index.find(dc_handle) orelse return null;
    const bmp_handle = dc_entries[dc_idx].bitmap;
    if (bmp_handle == 0) return null;
    const obj_idx = gdi_index.find(bmp_handle) orelse return null;
    if (gdi_objects[obj_idx].obj_type != .Bitmap) return null;
    return gdi_objects[obj_idx].data.bitmap;
}

test "owned DIB bytes are charged against the aggregate cap and released on unregister" {
    const saved_objects = gdi_objects;
    const saved_count = gdi_object_count;
    const saved_bytes = owned_dib_bytes;
    defer {
        gdi_objects = saved_objects;
        gdi_object_count = saved_count;
        owned_dib_bytes = saved_bytes;
    }
    gdi_object_count = 0;
    owned_dib_bytes = 0;
    var px: [16]u8 = @splat(1);
    const h1 = nextHandle();
    try std.testing.expect(registerDib(h1, @intFromPtr(&px), 2, 2, 32, 16, true));
    try std.testing.expectEqual(@as(u64, 16), totalOwnedDibBytes());
    // A second max-size registration would pass the per-bitmap cap but
    // must fail the aggregate one before publishing an entry.
    const h2 = nextHandle();
    try std.testing.expect(!registerDib(h2, @intFromPtr(&px), 8192, 8192, 32, @intCast(max_total_dib_bytes), true));
    try std.testing.expectEqual(@as(u64, 16), totalOwnedDibBytes());
    try std.testing.expect(findObject(h2) == null);
    // Caller-owned scratch charges nothing, even at a huge nominal size.
    const h3 = nextHandle();
    _ = registerDib(h3, @intFromPtr(&px), 8192, 8192, 32, 0, false);
    try std.testing.expectEqual(@as(u64, 16), totalOwnedDibBytes());
    _ = unregisterObjectCopy(h1);
    try std.testing.expectEqual(@as(u64, 0), totalOwnedDibBytes());
    _ = unregisterObjectCopy(h3);
    try std.testing.expectEqual(@as(u64, 0), totalOwnedDibBytes());
}
