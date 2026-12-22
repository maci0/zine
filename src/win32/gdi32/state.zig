//! GDI object and device-context tables shared by the GDI32 submodules.
//!
//! Holds the types, tables, mutex and handle allocation that
//! `gdi32/object.zig`, `gdi32/dc.zig` and `gdi32/drawing.zig` all reach.
//! It lives here, not in the `gdi32.zig` facade, so those submodules need
//! not import the facade that registers them — that edge closed a cycle
//! (`gdi32 -> gdi32/dc -> gdi32`). The facade re-exports every name.

const std = @import("std");
const runtime = @import("../../runtime.zig");

/// Shared handle counter for GDI objects. Atomic: two guest threads
/// creating objects at once read-modify-wrote it and got the same handle.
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
    /// Brush style (0 = solid).
    style: i32,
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
    /// Face name (up to 31 chars + null).
    face_name: [32]u8 = @as([32]u8, @splat(0)),
    face_len: u8 = 0,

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
    data: union {
        bitmap: DibInfo,
        brush: BrushData,
        pen: PenData,
        font: FontData,
        none: void,
    },
};

pub var gdi_objects: [512]GdiObject = @as([512]GdiObject, @splat(.{ .handle = 0, .obj_type = .Bitmap, .data = .{ .none = {} } }));
pub var gdi_object_count: usize = 0;

/// Handle -> gdi_objects slot index, so the per-draw lookups below are one
/// probe instead of a scan of up to 512 entries under gdi_mutex. Kept in
/// step with the table by every mutator (register/unregister/upsert), the
/// same places that move entries with swap-remove. Tests restore
/// gdi_objects/gdi_object_count wholesale without snapshotting this index,
/// so lookups VERIFY the slot's handle before trusting it and fall back to
/// the scan on any mismatch: a stale index costs time, not correctness.
const GDI_INDEX_SLOTS: usize = 1024;
var gdi_index: [GDI_INDEX_SLOTS]?u16 = @splat(null);

inline fn gdiIndexSlot(handle: usize) usize {
    // Multiplicative hash: sequential handles (nextHandle) spread across
    // slots instead of clustering at the low end. The 64-bit constant
    // needs a u64 multiply so 32-bit targets truncate explicitly.
    return @as(usize, @truncate(@as(u64, @truncate(handle)) *% 0x9E3779B97F4A7C15)) & (GDI_INDEX_SLOTS - 1);
}

/// Slot of `handle` in gdi_objects, or null. Caller holds gdi_mutex.
fn findObjectSlotLocked(handle: usize) ?usize {
    if (handle != 0) {
        var probe: usize = gdiIndexSlot(handle);
        var steps: usize = 0;
        while (steps < GDI_INDEX_SLOTS) : (steps += 1) {
            const slot = gdi_index[probe] orelse break;
            const idx: usize = slot;
            if (idx < gdi_object_count and gdi_objects[idx].handle == handle) return idx;
            // Stale/displaced entry: keep probing. A swap-remove that a
            // wholesale table restore skipped can only make this slower.
            probe = (probe + 1) & (GDI_INDEX_SLOTS - 1);
        }
    }
    for (gdi_objects[0..gdi_object_count], 0..) |*obj, i| {
        if (obj.handle == handle) return i;
    }
    return null;
}

/// Publish `handle -> idx` in the index. Caller holds gdi_mutex.
fn indexObjectLocked(handle: usize, idx: usize) void {
    if (handle == 0 or idx > std.math.maxInt(u16)) return;
    var probe: usize = gdiIndexSlot(handle);
    var steps: usize = 0;
    while (steps < GDI_INDEX_SLOTS) : (steps += 1) {
        const cur = gdi_index[probe];
        if (cur == null or cur.? == @as(u16, @intCast(idx))) {
            gdi_index[probe] = @intCast(idx);
            return;
        }
        // Occupied by another handle's entry: linear-probe onward. The
        // table holds at most 512 entries in 1024 slots, so a free slot
        // on the chain exists absent stale pileup, which the verified
        // fallback in findObjectSlotLocked already tolerates.
        if (cur.? < gdi_object_count and gdi_objects[cur.?].handle == handle) {
            gdi_index[probe] = @intCast(idx);
            return;
        }
        probe = (probe + 1) & (GDI_INDEX_SLOTS - 1);
    }
}

/// Drop `idx` on `handle`'s probe chain using backward-shift deletion so
/// displaced entries later in the cluster stay reachable on O(1) probes.
/// Caller holds gdi_mutex.
fn unindexObjectLocked(handle: usize, idx: usize) void {
    const mask = GDI_INDEX_SLOTS - 1;
    var probe: usize = gdiIndexSlot(handle);
    var steps: usize = 0;
    while (steps < GDI_INDEX_SLOTS) : (steps += 1) {
        const cur = gdi_index[probe] orelse return;
        if (cur == @as(u16, @intCast(idx))) {
            var hole = probe;
            var scan = (hole + 1) & mask;
            var shift_steps: usize = 0;
            while (shift_steps < GDI_INDEX_SLOTS) : (shift_steps += 1) {
                const resident = gdi_index[scan] orelse break;
                if (resident >= gdi_object_count) {
                    // Stale slot from a wholesale test restore: clear and keep compacting.
                    gdi_index[scan] = null;
                    scan = (scan + 1) & mask;
                    continue;
                }
                const home = gdiIndexSlot(gdi_objects[resident].handle);
                // Move resident into hole iff hole lies cyclically in [home, scan).
                if (((scan -% home) & mask) >= ((scan -% hole) & mask)) {
                    gdi_index[hole] = resident;
                    hole = scan;
                }
                scan = (scan + 1) & mask;
            }
            gdi_index[hole] = null;
            return;
        }
        probe = (probe + 1) & mask;
    }
}

/// Aggregate cap on owned DIB pixel bytes across the whole table. The
/// per-bitmap `max_dib_bytes` bounds one allocation; without this sum a
/// guest creating 512 max-size bitmaps (the table size) reserves up to
/// 128 GiB of host memory, each allocation individually "in bounds".
/// Charged in registerDib, released in unregisterObjectCopy.
pub const max_total_dib_bytes: u64 = 256 * 1024 * 1024;
var owned_dib_bytes: u64 = 0;

/// Owned pixel bytes currently charged against `max_total_dib_bytes`.
pub fn totalOwnedDibBytes() u64 {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    return owned_dib_bytes;
}

/// Guards `gdi_objects`/`gdi_object_count` and the DC table below. Two guest
/// threads creating/deleting objects concurrently both claimed the same
/// slot (lost objects, duplicated handles); swap-remove racing a register
/// could also drop the last entry twice. Sections are table scans only —
/// no guest calls, no allocation frees inside.
pub var gdi_mutex: runtime.Mutex = .{};

/// Adds an object to the table. False when all 512 slots are live: the caller
/// must report the failure to the guest rather than hand out a handle no
/// lookup can resolve, which would leave FindObject and SelectObject disagreeing
/// about an object the guest was told exists.
/// The stock GDI object `fnObject` names (WHITE_BRUSH..DEFAULT_GUI_FONT),
/// or null for an unknown kind. Pure data: `object.GetStockObject`
/// registers it lazily and `registerDc` seeds a fresh DC's defaults from
/// it, so neither direction needs the other module.
pub fn stockObject(fnObject: i32, handle: usize) ?GdiObject {
    return switch (fnObject) {
        0 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x00FFFFFF, .style = 0 } } },
        1 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x00C0C0C0, .style = 0 } } },
        2 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x00808080, .style = 0 } } },
        3 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x00404040, .style = 0 } } },
        4 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0x00000000, .style = 0 } } },
        5 => .{ .handle = handle, .obj_type = .Brush, .data = .{ .brush = .{ .color = 0, .style = 1 } } },
        6 => .{ .handle = handle, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0x00FFFFFF, .width = 1, .style = 0 } } },
        7 => .{ .handle = handle, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0x00000000, .width = 1, .style = 0 } } },
        8 => .{ .handle = handle, .obj_type = .Pen, .data = .{ .pen = .{ .color = 0, .width = 0, .style = 5 } } },
        // 9 is unassigned in the wingdi.h GetStockObject numbering.
        10...14, 16...17 => .{ .handle = handle, .obj_type = .Font, .data = .{ .font = FontData{} } },
        // 15 (DEFAULT_PALETTE) is a palette, not a font: typing it Font
        // made GetObjectType return OBJ_FONT and SelectObject select it
        // as the DC font. The palette arm in SelectObject already no-ops.
        15 => .{ .handle = handle, .obj_type = .Palette, .data = .{ .none = {} } },
        else => null,
    };
}

pub fn registerObject(obj: GdiObject) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    // Upsert by handle: re-registering the same handle (stock-object
    // setup re-run, retry after a partial create) must converge on one
    // entry, not stack duplicates that shadow each other in lookups and
    // survive a single unregister.
    if (obj.handle != 0) {
        if (findObjectSlotLocked(obj.handle)) |idx| {
            gdi_objects[idx] = obj;
            return true;
        }
    }
    return registerObjectAppendLocked(obj);
}

/// Append `obj` at the tail. Caller holds gdi_mutex.
fn registerObjectAppendLocked(obj: GdiObject) bool {
    if (gdi_object_count < gdi_objects.len) {
        gdi_objects[gdi_object_count] = obj;
        indexObjectLocked(obj.handle, gdi_object_count);
        gdi_object_count += 1;
        return true;
    }
    return false;
}

/// Copies the object for `handle` out under the lock. Callers must not hold
/// a pointer into the table: swap-remove moves entries, so a borrowed
/// pointer can name a different object after a concurrent unregister.
pub fn copyObject(handle: usize) ?GdiObject {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const idx = findObjectSlotLocked(handle) orelse return null;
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

/// Removes an object from the table (DeleteObject). Swap-remove keeps the
/// array compact so create/delete cycles don't exhaust the 512 slots.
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
    const i = findObjectSlotLocked(handle) orelse return null;
    const removed = gdi_objects[i];
    if (removed.obj_type == .Bitmap and removed.data.bitmap.owned) {
        owned_dib_bytes -= @min(@as(u64, @intCast(removed.data.bitmap.alloc_len)), owned_dib_bytes);
    }
    const last = gdi_object_count - 1;
    const moved_handle = gdi_objects[last].handle;
    unindexObjectLocked(handle, i);
    if (last != i) {
        gdi_objects[i] = gdi_objects[last];
        // The tail entry moved into slot i: its index entry must follow.
        unindexObjectLocked(moved_handle, last);
        indexObjectLocked(moved_handle, i);
    }
    gdi_objects[last] = .{ .handle = 0, .obj_type = .Bitmap, .data = .{ .none = {} } };
    gdi_object_count = last;
    return removed;
}

/// Registers a bitmap in the object table. `owned` marks pixel buffers that
/// DeleteObject must free (see DibInfo.owned). Returns false when the table
/// is full so callers can release their buffer instead of leaking it.
pub fn registerDib(handle: usize, buffer: usize, width: u32, height: u32, bpp: u16, alloc_len: usize, owned: bool) bool {
    // Charge owned bytes against the aggregate cap before publishing the
    // entry: callers allocate first and free on a false return, so
    // refusing here releases nothing extra. An upsert of an existing
    // handle releases its old charge first (same handle, new buffer).
    if (owned) {
        gdi_mutex.lock();
        defer gdi_mutex.unlock();
        var existing: u64 = 0;
        if (handle != 0) {
            if (findObjectSlotLocked(handle)) |idx| {
                const entry = &gdi_objects[idx];
                if (entry.obj_type == .Bitmap and entry.data.bitmap.owned) {
                    existing = @intCast(entry.data.bitmap.alloc_len);
                }
            }
        }
        const next = owned_dib_bytes - @min(existing, owned_dib_bytes) + @as(u64, @intCast(alloc_len));
        if (next > max_total_dib_bytes) return false;
        if (!registerObjectLocked(.{
            .handle = handle,
            .obj_type = .Bitmap,
            .data = .{ .bitmap = .{
                .handle = handle,
                .buffer = buffer,
                .width = width,
                .height = height,
                .bpp = bpp,
                .alloc_len = alloc_len,
                .owned = owned,
            } },
        })) return false;
        owned_dib_bytes = next;
        return true;
    }
    return registerObject(.{
        .handle = handle,
        .obj_type = .Bitmap,
        .data = .{ .bitmap = .{
            .handle = handle,
            .buffer = buffer,
            .width = width,
            .height = height,
            .bpp = bpp,
            .alloc_len = alloc_len,
            .owned = owned,
        } },
    });
}

fn registerObjectLocked(obj: GdiObject) bool {
    if (obj.handle != 0) {
        if (findObjectSlotLocked(obj.handle)) |idx| {
            gdi_objects[idx] = obj;
            return true;
        }
    }
    return registerObjectAppendLocked(obj);
}

/// Largest pixel buffer GDI allocates for a bitmap, in bytes. Win32 documents
/// no cap, but the request must fit the size arithmetic below, and a guest
/// asking for more than this has no allocation that could be served anyway.
pub const max_dib_bytes: u64 = 256 * 1024 * 1024;

/// Bytes in one scan line of a DIB, padded up to a 4-byte boundary:
/// `(((width * bit_count) + 31) / 32) * 4`. Dividing the bit count by 8 first
/// drops the remainder, so a 1bpp or 4bpp row came out as 0 bytes and
/// CreateDIBSection handed the guest an empty buffer. A bit count of 0 is the
/// 32bpp default the callers already assumed.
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
pub var dc_entries: [128]DeviceContext = @as([128]DeviceContext, @splat(empty_dc));
/// Current number of registered DCs.
pub var dc_count: usize = 0;

/// Handle -> dc_entries slot index, same verified-probe contract as
/// gdi_index above: every DC lookup on a draw probed this table under
/// gdi_mutex, now in one probe. Mutators keep it in step across
/// swap-remove; a slot whose handle disagrees falls back to the scan.
const DC_INDEX_SLOTS: usize = 256;
var dc_index: [DC_INDEX_SLOTS]?u16 = @splat(null);

inline fn dcIndexSlot(handle: usize) usize {
    return @as(usize, @truncate(@as(u64, @truncate(handle)) *% 0x9E3779B97F4A7C15)) & (DC_INDEX_SLOTS - 1);
}

fn findDcSlotLocked(handle: usize) ?usize {
    if (handle != 0) {
        var probe: usize = dcIndexSlot(handle);
        var steps: usize = 0;
        while (steps < DC_INDEX_SLOTS) : (steps += 1) {
            const slot = dc_index[probe] orelse break;
            const idx: usize = slot;
            if (idx < dc_count and dc_entries[idx].handle == handle) return idx;
            probe = (probe + 1) & (DC_INDEX_SLOTS - 1);
        }
    }
    for (dc_entries[0..dc_count], 0..) |*dc_entry, i| {
        if (dc_entry.handle == handle) return i;
    }
    return null;
}

fn indexDcLocked(handle: usize, idx: usize) void {
    if (handle == 0 or idx > std.math.maxInt(u16)) return;
    var probe: usize = dcIndexSlot(handle);
    var steps: usize = 0;
    while (steps < DC_INDEX_SLOTS) : (steps += 1) {
        const cur = dc_index[probe];
        if (cur == null or cur.? == @as(u16, @intCast(idx))) {
            dc_index[probe] = @intCast(idx);
            return;
        }
        if (cur.? < dc_count and dc_entries[cur.?].handle == handle) {
            dc_index[probe] = @intCast(idx);
            return;
        }
        probe = (probe + 1) & (DC_INDEX_SLOTS - 1);
    }
}

fn unindexDcLocked(handle: usize, idx: usize) void {
    const mask = DC_INDEX_SLOTS - 1;
    var probe: usize = dcIndexSlot(handle);
    var steps: usize = 0;
    while (steps < DC_INDEX_SLOTS) : (steps += 1) {
        const cur = dc_index[probe] orelse return;
        if (cur == @as(u16, @intCast(idx))) {
            var hole = probe;
            var scan = (hole + 1) & mask;
            var shift_steps: usize = 0;
            while (shift_steps < DC_INDEX_SLOTS) : (shift_steps += 1) {
                const resident = dc_index[scan] orelse break;
                if (resident >= dc_count) {
                    dc_index[scan] = null;
                    scan = (scan + 1) & mask;
                    continue;
                }
                const home = dcIndexSlot(dc_entries[resident].handle);
                if (((scan -% home) & mask) >= ((scan -% hole) & mask)) {
                    dc_index[hole] = resident;
                    hole = scan;
                }
                scan = (scan + 1) & mask;
            }
            dc_index[hole] = null;
            return;
        }
        probe = (probe + 1) & mask;
    }
}

/// Retrieves a pointer to the DeviceContext for the given handle.
/// Borrowed: swap-remove moves entries, so prefer copyDc for reads that
/// must survive a concurrent unregisterDc.
pub fn getDc(handle: usize) ?*DeviceContext {
    const idx = findDcSlotLocked(handle) orelse return null;
    return &dc_entries[idx];
}

/// Copies the DeviceContext for `handle` out under `gdi_mutex`.
pub fn copyDc(handle: usize) ?DeviceContext {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const idx = findDcSlotLocked(handle) orelse return null;
    return dc_entries[idx];
}

/// Removes a DC from the table (DeleteDC). Returns true when found.
pub fn unregisterDc(handle: usize) bool {
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    const i = findDcSlotLocked(handle) orelse return false;
    const last = dc_count - 1;
    const moved_handle = dc_entries[last].handle;
    unindexDcLocked(handle, i);
    if (last != i) {
        dc_entries[i] = dc_entries[last];
        unindexDcLocked(moved_handle, last);
        indexDcLocked(moved_handle, i);
    }
    dc_entries[last] = empty_dc;
    dc_count = last;
    return true;
}

/// Registers a new DeviceContext handle in the global table. False when all
/// 128 slots are live: the caller must return NULL rather than a handle that
/// names no entry, or SelectObject and TextOut would silently do nothing while
/// reporting success.
pub fn registerDc(handle: usize) bool {
    // A new DC starts with the BLACK_PEN and WHITE_BRUSH selected (like
    // real Windows). These stock handles must be registered objects so
    // SelectObject can restore them: with 0 here, `SelectObject(dc, old)`
    // with old==0 silently no-oped and the DC kept leaking the previously
    // selected object (e.g. a blue pen across paint calls). Resolved before
    // the lock: GetStockObject takes gdi_mutex via registerObject, and the
    // runtime mutex is not reentrant.
    const stock_black_pen = stockObject(7, 0x0B0B0007).?.handle; // BLACK_PEN
    const stock_white_brush = stockObject(0, 0x0B0B0000).?.handle; // WHITE_BRUSH
    const stock_gui_font = stockObject(17, 0x0B0B0011).?.handle; // DEFAULT_GUI_FONT
    gdi_mutex.lock();
    defer gdi_mutex.unlock();
    // Upsert by handle: registering the same DC twice (retry/replay of
    // GetDC) must not stack a second entry that shadows the first and
    // survives one unregisterDc.
    if (findDcSlotLocked(handle) != null) return true;
    if (dc_count >= dc_entries.len) return false;
    dc_entries[dc_count] = .{
        .handle = handle,
        .bitmap = 0,
        .brush = stock_white_brush,
        .pen = stock_black_pen,
        .font = stock_gui_font,
        .bk_mode = 2,
        .bk_color = 0x00FFFFFF,
        .text_color = 0x00000000,
        .rop2 = 13,
        .stretch_mode = 1,
        .text_align = 0,
        .map_mode = 1,
    };
    indexDcLocked(handle, dc_count);
    dc_count += 1;
    return true;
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
    const dc_idx = findDcSlotLocked(dc_handle) orelse return null;
    const bmp_handle = dc_entries[dc_idx].bitmap;
    if (bmp_handle == 0) return null;
    const obj_idx = findObjectSlotLocked(bmp_handle) orelse return null;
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
