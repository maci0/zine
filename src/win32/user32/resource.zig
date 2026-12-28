const trace = @import("../../trace.zig");
const pe = @import("../../pe.zig");
const pe_resources = @import("../../pe_resources.zig");
const state = @import("../kernel32/state.zig");
const renderer = @import("../../gui/renderer.zig");
const user32 = @import("state.zig");
const w32cc = @import("../../calling_convention.zig");
const std = @import("std");
const w32 = @import("../constants.zig");
const log = @import("../../log.zig");

/// Partially implemented: the icon becomes the window's, and the handle stands for none.
pub fn LoadIconA(hInstance: usize, lpIconName: usize) callconv(w32cc.WINAPI) usize {
    return loadIcon(u8, hInstance, lpIconName);
}

/// Partially implemented: see `LoadIconA`.
pub fn LoadIconW(hInstance: usize, lpIconName: usize) callconv(w32cc.WINAPI) usize {
    return loadIcon(u16, hInstance, lpIconName);
}

fn loadIcon(comptime Char: type, hInstance: usize, name: usize) usize {
    if (trace.enable_tracing) trace.print("USER32: LoadIcon(0x{X}, 0x{X})\n", .{ hInstance, name });
    if (hInstance == 0) if (systemIcon(name, false)) |handle| return handle;
    if (state.moduleForInstance(if (hInstance != 0) hInstance else state.main_module_handle)) |m| {
        const json = @import("../../loader/icon_parser.zig").parseIconResource(m.allocator, m, @import("../kernel32/resource.zig").resourceKey(Char, name)) catch |err| blk: {
            log.warn("LoadIcon: parsing icon resource 0x{X} failed: {t} (no icon shown)", .{ name, err });
            break :blk null;
        };
        if (json) |record| renderer.setIcon(record);
    }
    return @import("icon.zig").load(hInstance, name, Char == u16, 32) orelse 0x12345678; // Dummy handle
}

/// The icon of Windows under an IDI_* name; null for another name.
fn systemIcon(name: usize, small: bool) ?usize {
    const icons = @import("../shell32/icons.zig");
    const which: icons.Icon = switch (name) {
        32512, 32517 => .program, // IDI_APPLICATION, IDI_WINLOGO
        32513 => .@"error",
        32514 => .question,
        32515 => .warning,
        32516 => .info,
        else => return null,
    };
    const handle = icons.handleOf(which, small);
    return if (handle != 0) handle else null;
}

/// Resource-directory entry count, or null when the directory header does not
/// fit in the image.
fn dirEntryCount(image: []const u8, dir_off: usize) ?u32 {
    if (dir_off > image.len or image.len - dir_off < @sizeOf(pe.IMAGE_RESOURCE_DIRECTORY)) return null;
    const named = std.mem.readInt(u16, image[dir_off + 12 ..][0..2], .little);
    const ids = std.mem.readInt(u16, image[dir_off + 14 ..][0..2], .little);
    return @as(u32, named) + ids;
}

/// Offset of entry `index` in the table at `entries_off`, or null when the
/// arithmetic would leave the address space.
fn nthEntry(entries_off: usize, index: usize) ?usize {
    const delta = std.math.mul(u64, index, @sizeOf(pe.IMAGE_RESOURCE_DIRECTORY_ENTRY)) catch return null;
    const off = std.math.add(u64, entries_off, delta) catch return null;
    return std.math.cast(usize, off) orelse null;
}

fn readEntry(image: []const u8, off: usize) ?pe.IMAGE_RESOURCE_DIRECTORY_ENTRY {
    if (off > image.len or image.len - off < @sizeOf(pe.IMAGE_RESOURCE_DIRECTORY_ENTRY)) return null;
    return .{
        .NameOrId = std.mem.readInt(u32, image[off..][0..4], .little),
        .OffsetToData = std.mem.readInt(u32, image[off + 4 ..][0..4], .little),
    };
}

fn readU16(image: []const u8, off: usize) ?u16 {
    if (off > image.len or image.len - off < 2) return null;
    return std.mem.readInt(u16, image[off..][0..2], .little);
}

fn readU32(image: []const u8, off: usize) ?u32 {
    if (off > image.len or image.len - off < 4) return null;
    return std.mem.readInt(u32, image[off..][0..4], .little);
}

/// Finds the entry with `id` in the resource directory at `dir_off`. Named
/// entries (bit 31 set) resolve through the UTF-16 name holding the numeric
/// id, as CVTRES under the emulator writes them, bounded by the resource
/// directory itself.
fn findResEntry(image: []const u8, res_base: usize, res_size: u32, dir_off: usize, id: u32) ?u32 {
    const count = dirEntryCount(image, dir_off) orelse return null;
    const limit = @as(u64, res_base) + res_size;
    const entries_off = std.math.add(usize, dir_off, @sizeOf(pe.IMAGE_RESOURCE_DIRECTORY)) catch return null;

    for (0..count) |i| {
        const entry = readEntry(image, nthEntry(entries_off, i) orelse return null) orelse return null;
        var resolved: ?u32 = null;
        if (entry.NameOrId & 0x80000000 != 0) {
            const s_off = @as(u64, res_base) + (entry.NameOrId & 0x7FFFFFFF);
            if (s_off + 4 <= limit) {
                const name_off: usize = @intCast(s_off);
                if (readU16(image, name_off) == 1) resolved = readU16(image, name_off + 2) orelse return null;
            }
        } else {
            resolved = entry.NameOrId;
        }
        if (resolved != null and resolved.? == id) return entry.OffsetToData;
    }
    return null;
}

/// Where the wide characters of one string live inside a mapped image.
const BlockString = struct {
    off: usize,
    len: u16,
    /// First byte past the string-table block, the hard bound on the walk.
    end: usize,
};

/// Resolves `uID` to its string in the RT_STRING block, walking only bytes
/// inside `image` and inside the block's declared size. Every offset on the
/// way comes from the PE file, so a malformed one returns null instead of
/// reading past the mapping.
fn findBlockString(image: []const u8, uID: u32) ?BlockString {
    if (readU16(image, @offsetOf(pe.IMAGE_DOS_HEADER, "e_magic")) != pe.IMAGE_DOS_SIGNATURE) return null;
    const lfanew = std.math.cast(usize, readU32(image, @offsetOf(pe.IMAGE_DOS_HEADER, "e_lfanew")) orelse return null) orelse return null;
    if (readU32(image, lfanew) != pe.IMAGE_NT_SIGNATURE) return null;

    const res_dir_off = std.math.add(usize, lfanew, @offsetOf(pe.IMAGE_NT_HEADERS32, "OptionalHeader")) catch return null;
    const data_dir_off = std.math.add(usize, res_dir_off, @offsetOf(pe.IMAGE_OPTIONAL_HEADER32, "DataDirectory")) catch return null;
    const res_entry_off = std.math.add(usize, data_dir_off, @as(usize, pe.IMAGE_DIRECTORY_ENTRY_RESOURCE) * @sizeOf(pe.IMAGE_DATA_DIRECTORY)) catch return null;
    if (res_entry_off > image.len or image.len - res_entry_off < 2 * @sizeOf(pe.IMAGE_DATA_DIRECTORY)) return null;
    const res_rva = std.mem.readInt(u32, image[res_entry_off..][0..4], .little);
    const res_size = std.mem.readInt(u32, image[res_entry_off + 4 ..][0..4], .little);
    if (res_rva == 0 or res_size == 0) {
        if (trace.enable_tracing) trace.print("USER32: No resource dir\n", .{});
        return null;
    }
    const res_base = std.math.cast(usize, res_rva) orelse return null;

    const type_offset = findResEntry(image, res_base, res_size, res_base, pe_resources.RT_STRING) orelse {
        if (trace.enable_tracing) trace.print("USER32: No RT_STRING\n", .{});
        return null;
    };
    if ((type_offset & 0x80000000) == 0) return null;
    const name_off = std.math.add(usize, res_base, type_offset & 0x7FFFFFFF) catch return null;

    const block_id = (uID >> 4) + 1;
    const lang_offset = findResEntry(image, res_base, res_size, name_off, block_id) orelse {
        if (trace.enable_tracing) trace.print("USER32: No block ID {d}\n", .{block_id});
        return null;
    };
    if ((lang_offset & 0x80000000) == 0) return null;
    const lang_off = std.math.add(usize, res_base, lang_offset & 0x7FFFFFFF) catch return null;

    const lang_count = dirEntryCount(image, lang_off) orelse return null;
    if (lang_count == 0) return null;
    const named = std.mem.readInt(u16, image[lang_off + 12 ..][0..2], .little);
    const lang_entries = std.math.add(usize, lang_off, @sizeOf(pe.IMAGE_RESOURCE_DIRECTORY)) catch return null;
    const first = readEntry(image, nthEntry(lang_entries, named) orelse return null) orelse return null;
    if ((first.OffsetToData & 0x80000000) != 0) return null;

    const data_off = std.math.add(usize, res_base, first.OffsetToData) catch return null;
    if (data_off > image.len or image.len - data_off < @sizeOf(pe.IMAGE_RESOURCE_DATA_ENTRY)) return null;
    var data_rva = std.mem.readInt(u32, image[data_off..][0..4], .little);
    const data_size = std.mem.readInt(u32, image[data_off + 4 ..][0..4], .little);
    // CVTRES byte-swaps the data RVA's 16-bit halves in stale builds.
    if (@as(u64, data_rva) > @as(u64, res_base) + res_size) {
        data_rva = ((data_rva & 0xFFFF) << 16) | (data_rva >> 16);
    }

    const str_off = std.math.cast(usize, data_rva) orelse return null;
    if (str_off > image.len) return null;
    const block_end = std.math.add(usize, str_off, data_size) catch return null;
    if (block_end > image.len) return null;

    var off = str_off;
    for (0..uID & 0xF) |i| {
        const len = readU16(image, off) orelse return null;
        if (trace.enable_tracing) {
            trace.print("USER32: loadString: block {d} string {d} at 0x{X} len 0x{X}\n", .{ block_id, i, off, len });
        }
        off = std.math.add(usize, off, 2 + @as(usize, len) * 2) catch return null;
        if (off > block_end) return null;
    }
    const target_len = readU16(image, off) orelse return null;
    if (trace.enable_tracing) {
        trace.print("USER32: loadString: block {d} target string at 0x{X} target_len 0x{X}\n", .{ block_id, off, target_len });
    }
    if (target_len == 0) return null;
    if (off + 2 > block_end) return null;
    return .{ .off = off + 2, .len = target_len, .end = block_end };
}

/// Narrow copy of string `uID` out of a mapped image. `image` is one loaded
/// module, so every byte read is inside its mapping. The string is UTF-16,
/// so each code point goes through CP1252 (`ansi.wideToAnsi`): truncating the
/// code unit to its low byte would turn U+2019 into 0x19 (a control) and split
/// a surrogate pair into two unrelated bytes. One CP1252 byte per
/// code point, so a surrogate pair is one byte ('?') and the narrow and
/// wide walks return counts in different units for astral text.
/// Stops when `out_buf` can no longer hold a whole code point.
pub fn loadStringFromImage(image: []const u8, uID: u32, out_buf: [*]u8, max_len: usize) usize {
    if (max_len == 0) return 0;
    const s = findBlockString(image, uID) orelse return 0;
    const avail = (s.end - s.off) / 2;
    const want = @min(@as(usize, s.len), avail);
    const ansi = @import("../../ansi.zig");
    var written: usize = 0;
    var i: usize = 0;
    while (i < want) {
        if (written >= max_len - 1) break;
        const unit = std.mem.readInt(u16, image[s.off + i * 2 ..][0..2], .little);
        i += 1;
        var cp: u21 = unit;
        if (unit >= 0xD800 and unit < 0xDC00) {
            // High surrogate: only a following low surrogate completes the
            // pair; a trailing or mismatched high surrogate is one U+FFFD.
            cp = 0xFFFD;
            if (i < want) {
                const lo = std.mem.readInt(u16, image[s.off + i * 2 ..][0..2], .little);
                if (lo >= 0xDC00 and lo < 0xE000) {
                    cp = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, lo) - 0xDC00);
                    i += 1;
                }
            }
        } else if (unit >= 0xDC00 and unit < 0xE000) {
            cp = 0xFFFD;
        }
        out_buf[written] = ansi.codepointToByte(cp) orelse ansi.default_char;
        written += 1;
    }
    out_buf[written] = 0;
    return written;
}

/// Wide copy of string `uID` out of a mapped image. Same walk as
/// `loadStringFromImage`, so both return the same length for the same image.
pub fn loadStringFromImageW(image: []const u8, uID: u32, out_buf: [*]u16, max_len: usize) usize {
    if (max_len == 0) return 0;
    const s = findBlockString(image, uID) orelse return 0;
    const avail = (s.end - s.off) / 2;
    const copy_len = @min(@as(usize, s.len), @min(max_len - 1, avail));
    for (0..copy_len) |i| {
        out_buf[i] = std.mem.readInt(u16, image[s.off + i * 2 ..][0..2], .little);
    }
    out_buf[copy_len] = 0;
    return copy_len;
}

/// The mapped image of the loaded module `handle` names, or null when it
/// names no mapping. A handle outside the registry has no known length, so
/// nothing inside it can be read within bounds.
fn imageForHandle(handle: usize) ?[]const u8 {
    if (handle == 0) return null;
    const mod = state.moduleForInstance(handle) orelse return null;
    return mod.mapped_memory;
}

pub fn LoadStringA(hInstance: usize, uID: u32, lpBuffer: [*]u8, nBufferMax: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        trace.print("USER32: LoadStringA(hInst=0x{x}, uID={d}, max={d})\n", .{ hInstance, uID, nBufferMax });
    }
    if (nBufferMax > 0) {
        const max_len = @as(usize, @intCast(nBufferMax));

        const hInst = if (hInstance != 0) hInstance else state.main_module_handle;

        if (imageForHandle(hInst)) |image| {
            const len = loadStringFromImage(image, uID, lpBuffer, max_len);
            if (len > 0) {
                if (trace.enable_tracing) {
                    trace.print("USER32: loaded from PE -> '{s}'\n", .{lpBuffer[0..len]});
                }
                return @intCast(len);
            }
        }

        lpBuffer[0] = 0;
    }
    return 0;
}

pub fn LoadStringW(hInstance: usize, uID: u32, lpBuffer_ptr: usize, nBufferMax: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) {
        trace.print("USER32: LoadStringW(hInst=0x{x}, uID={d}, buffer={x}, max={d})\n", .{ hInstance, uID, lpBuffer_ptr, nBufferMax });
    }
    if (nBufferMax > 0 and lpBuffer_ptr > 0x10000) {
        const lpBuffer = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer_ptr)));
        const max_len = @as(usize, @intCast(nBufferMax));

        const hInst = if (hInstance != 0) hInstance else state.main_module_handle;

        if (imageForHandle(hInst)) |image| {
            const len = loadStringFromImageW(image, uID, lpBuffer, max_len);
            if (len > 0) return @intCast(len);
        }

        lpBuffer[0] = 0;
    }
    return 0;
}

/// Partially implemented: see `loadImage`.
pub fn stub_LoadImageA(hInstance: usize, name: usize, img_type: u32, cx: i32, cy: i32, fuLoad: u32) callconv(w32cc.WINAPI) usize {
    return loadImage(hInstance, name, img_type, cx, cy, fuLoad, false);
}

/// Partially implemented: see `loadImage`.
pub fn stub_LoadImageW(hInstance: usize, name: usize, img_type: u32, cx: i32, cy: i32, fuLoad: u32) callconv(w32cc.WINAPI) usize {
    return loadImage(hInstance, name, img_type, cx, cy, fuLoad, true);
}

/// Loads a bitmap resource in its own size, the icon nearest to `cx`, or a cursor. A file
/// gets a handle that stands for none.
fn loadImage(hInstance: usize, name: usize, img_type: u32, cx: i32, cy: i32, flags: u32, wide: bool) usize {
    if (trace.enable_tracing) trace.print("USER32: LoadImage(0x{X}, type={d}, {d}x{d}, flags={x})\n", .{ name, img_type, cx, cy, flags });
    const IMAGE_BITMAP = 0;
    const LR_LOADFROMFILE = 0x0010;
    const LR_LOADMAP3DCOLORS = 0x1000;
    if (img_type == IMAGE_BITMAP and flags & LR_LOADFROMFILE == 0) {
        const GetSysColor = @import("display.zig").GetSysColor;
        const grays = [_]ColorMap{
            .{ 0x808080, GetSysColor(16) }, // COLOR_3DSHADOW
            .{ 0xC0C0C0, GetSysColor(15) }, // COLOR_3DFACE
            .{ 0xDFDFDF, GetSysColor(22) }, // COLOR_3DLIGHT
        };
        const bitmap = loadBitmapFromPE(hInstance, name, wide, if (flags & LR_LOADMAP3DCOLORS != 0) &grays else &.{});
        if (bitmap != 0) return bitmap;
    }
    const IMAGE_CURSOR = 2;
    if (img_type == IMAGE_CURSOR and flags & LR_LOADFROMFILE == 0) {
        const cursor = @import("cursor.zig");
        return if (wide) cursor.LoadCursorW(hInstance, name) else cursor.LoadCursorA(hInstance, name);
    }
    const IMAGE_ICON = 1;
    if (img_type == IMAGE_ICON and flags & LR_LOADFROMFILE == 0) {
        const size: u16 = if (cx > 0) std.math.lossyCast(u16, cx) else 32;
        if (hInstance == 0) if (systemIcon(name, size <= 16)) |handle| return handle;
        if (@import("icon.zig").load(hInstance, name, wide, size)) |handle| return handle;
    }
    return 0x11A6E001;
}

/// The resource an instance, 0 for the program itself, has under an id or a name.
pub fn find(resource_type: u32, hInstance: usize, name: usize, wide: bool) ?[]const u8 {
    const module = state.moduleForInstance(if (hInstance != 0) hInstance else state.main_module_handle) orelse return null;
    const resourceKey = @import("../kernel32/resource.zig").resourceKey;
    return module.getResourceByKeys(.{ .id = resource_type }, if (wide) resourceKey(u16, name) else resourceKey(u8, name));
}

/// COLORMAP: a color of the bitmap and the one it becomes, both COLORREF.
const ColorMap = [2]u32;

/// Loads a bitmap with the system colors in place of the ones it was drawn with,
/// or with the `iNumMaps` colors of `lpColorMap`.
/// Implementation status: Partially implemented (CMB_MASKED makes no mask)
pub fn CreateMappedBitmap(hInstance: usize, idBitmap: usize, wFlags: u32, lpColorMap: usize, iNumMaps: i32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("COMCTL32: CreateMappedBitmap(ID={d}, flags={x}, maps={d})\n", .{ idBitmap, wFlags, iNumMaps });
    const GetSysColor = @import("display.zig").GetSysColor;
    const system = [_]ColorMap{
        .{ 0x000000, GetSysColor(18) }, // COLOR_BTNTEXT
        .{ 0x808080, GetSysColor(16) }, // COLOR_BTNSHADOW
        .{ 0xC0C0C0, GetSysColor(15) }, // COLOR_BTNFACE
        .{ 0xFFFFFF, GetSysColor(20) }, // COLOR_BTNHIGHLIGHT
    };
    const maps: []align(1) const ColorMap = if (lpColorMap != 0 and iNumMaps > 0)
        @as([*]align(1) const ColorMap, @ptrFromInt(trace.addr(lpColorMap)))[0..@min(@as(u32, @intCast(iNumMaps)), 256)]
    else
        &system;
    return loadBitmapFromPE(hInstance, idBitmap, false, maps);
}

fn loadBitmapFromPE(hInst: usize, name: usize, wide: bool, maps: []align(1) const ColorMap) usize {
    const RT_BITMAP = 2;
    if (find(RT_BITMAP, hInst, name, wide)) |bmp_data| {
        // The header is PE-file data and bmp_data may be shorter
        // than a BITMAPINFOHEADER; refuse before reading it, and
        // before sizing an allocation from its dimensions.
        if (bmp_data.len < @sizeOf(w32.BITMAPINFOHEADER)) return 0;
        const hdr = @as(*const w32.BITMAPINFOHEADER, @ptrCast(@alignCast(bmp_data.ptr)));
        // i64 abs: -INT32_MIN has no i32 counterpart.
        const w64: u64 = @intCast(@abs(@as(i64, hdr.biWidth)));
        const h64: u64 = @intCast(@abs(@as(i64, hdr.biHeight)));
        const bitcount = hdr.biBitCount;

        // u64 product checked against the same cap the GDI bitmap
        // constructors enforce, before allocating: in u32,
        // 32768*32768*4 wraps to 0.
        const gdi32_pre = @import("../gdi32.zig");
        const total: u64 = w64 * h64 * 4;
        if (total > gdi32_pre.max_dib_bytes) {
            if (trace.enable_tracing) trace.print("USER32: LoadBitmap refused {d}x{d} ({d} bytes, past max_dib_bytes)\n", .{ w64, h64, total });
            return 0;
        }
        const w: u32 = @intCast(w64);
        const h: u32 = @intCast(h64);
        const bytes: usize = @intCast(total);
        const buf = std.heap.page_allocator.alloc(u8, bytes) catch |err| {
            @import("../../log.zig").err("USER32: LoadBitmap: cannot allocate {d} bytes for {d}x{d} resource: {t}", .{ bytes, w, h, err });
            @import("../kernel32/error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
            return 0;
        };
        @memset(buf, 0);

        const palette_num_colors: u32 = if (hdr.biClrUsed > 0) hdr.biClrUsed else if (bitcount <= 8) @as(u32, 1) << @as(u5, @intCast(bitcount)) else 0;
        // biSize and the palette count are PE-supplied: the pixel
        // array must start inside the resource bytes, or a forged
        // header points the blit's source past the mapping.
        const bits_offset64: u64 = @as(u64, hdr.biSize) + @as(u64, palette_num_colors) * 4;
        if (bits_offset64 > bmp_data.len) {
            std.heap.page_allocator.free(buf);
            return 0;
        }
        const bits_offset: usize = @intCast(bits_offset64);
        const mapped: []align(4) u8 = if (maps.len > 0) std.heap.page_allocator.alignedAlloc(u8, .@"4", bmp_data.len) catch {
            std.heap.page_allocator.free(buf);
            @import("../kernel32/error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
            return 0;
        } else &.{};
        defer std.heap.page_allocator.free(mapped);
        if (maps.len > 0) {
            @memcpy(mapped, bmp_data);
            mapColors(mapped[hdr.biSize..bits_offset], maps);
        }
        const lpbmi = @intFromPtr(if (maps.len > 0) mapped.ptr else bmp_data.ptr);
        const lpvBits = lpbmi + bits_offset;

        const drawing = @import("../gdi32/drawing.zig");
        drawing.blitDIBToBufferAt(lpvBits, lpbmi, buf, w, h, 0, 0, 0, 0, w, h, null, 0x00CC0020); // SRCCOPY

        const gdi32 = @import("../gdi32.zig");
        const handle = gdi32.nextHandle();
        // Owned allocation: DeleteObject releases it, so reload
        // cycles (per-dialog, per-state icons) don't grow the heap.
        if (!gdi32.registerDib(handle, @intFromPtr(buf.ptr), w, h, 32, bytes, true)) {
            std.heap.page_allocator.free(buf);
            return 0;
        }
        if (trace.enable_tracing) trace.print("USER32: LoadBitmap loaded {d}x{d} bpp={d} from PE resource\n", .{ w, h, bitcount });
        return handle;
    }
    return 0;
}

/// Replaces colors of a table of RGBQUADs.
fn mapColors(table: []u8, maps: []align(1) const ColorMap) void {
    var at: usize = 0;
    while (at + 4 <= table.len) : (at += 4) {
        const quad = table[at..][0..3]; // blue, green, red
        const color = @as(u32, quad[0]) << 16 | @as(u32, quad[1]) << 8 | quad[2];
        for (maps) |map| if (map[0] == color) {
            quad.* = .{ @truncate(map[1] >> 16), @truncate(map[1] >> 8), @truncate(map[1]) };
            break;
        };
    }
}

test "mapColors replaces each color once" {
    var table = [_]u8{ 0xC0, 0xC0, 0xC0, 0, 0x00, 0x00, 0xFF, 7, 0x10, 0x20, 0x30, 0 };
    // The second entry would change the result of the first.
    mapColors(&table, &.{ .{ 0xC0C0C0, 0x0000FF }, .{ 0x0000FF, 0x302010 } });
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0xFF, 0, 0x30, 0x20, 0x10, 7, 0x10, 0x20, 0x30, 0 }, &table);
}

fn loadBitmap(hInstance: usize, lpBitmapName: usize, wide: bool) usize {
    const bmp = loadBitmapFromPE(hInstance, lpBitmapName, wide, &.{});
    return if (bmp != 0) bmp else 0xB17B0001; // Dummy bitmap handle
}

pub fn LoadBitmapA(hInstance: usize, lpBitmapName: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        if (lpBitmapName <= 0xFFFF) {
            trace.print("USER32: LoadBitmapA(ID={d})\n", .{lpBitmapName});
        } else {
            trace.print("USER32: LoadBitmapA(Name={s})\n", .{trace.c_span(lpBitmapName)});
        }
    }
    return loadBitmap(hInstance, lpBitmapName, false);
}

pub fn LoadBitmapW(hInstance: usize, lpBitmapName: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        if (lpBitmapName <= 0xFFFF) {
            trace.print("USER32: LoadBitmapW(ID={d})\n", .{lpBitmapName});
        } else {
            const window = @import("window.zig");
            trace.print("USER32: LoadBitmapW(Name={s})\n", .{window.wideToUtf8(lpBitmapName)});
        }
    }
    return loadBitmap(hInstance, lpBitmapName, true);
}

// Tests

test "a handle that names no mapping resolves to no image" {
    // A guest can pass any hInstance. Only a mapping the registry knows has a
    // length, so an address one byte past the mapped base, or a readable host
    // address the registry never saw, must resolve to nothing rather than to
    // an image whose offsets are unchecked.
    const env_mod = @import("../../loader/env.zig");
    const Module = @import("../../loader/module.zig").Module;
    const testing = std.testing;

    const saved_env = state.global_env;
    const saved_main = state.main_module_handle;
    defer {
        state.global_env = saved_env;
        state.main_module_handle = saved_main;
    }

    var environment = env_mod.Environment.init(testing.allocator);
    defer {
        _ = environment.registry.modules.fetchRemove("game.dll");
        environment.deinit();
    }

    const image = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 4096);
    defer testing.allocator.free(image);
    @memset(image, 0);

    var stand_in: Module = undefined;
    stand_in.path = "bin/game.dll";
    stand_in.mapped_memory = image;
    try environment.registry.modules.put("game.dll", &stand_in);
    state.global_env = &environment;
    state.main_module_handle = 0;

    const base = @intFromPtr(image.ptr);
    try testing.expectEqual(@as(usize, image.len), imageForHandle(base).?.len);

    for ([_]usize{ 0, base + 1, base - 1, @intFromPtr(&stand_in), std.math.maxInt(usize) }) |handle| {
        try testing.expect(imageForHandle(handle) == null);
    }

    // The stubs must clear the caller's buffer and report zero for an
    // unregistered handle, rather than walking a length they never learned.
    var decoy: [64]u8 = @splat('A');
    try testing.expectEqual(@as(i32, 0), LoadStringA(base + 1, 1, &decoy, decoy.len));
    try testing.expectEqual(@as(u8, 0), decoy[0]);
    // The rest of the buffer is the caller's to reuse; the stub writes only
    // the terminator it promises.
    try testing.expectEqual(@as(u8, 'A'), decoy[1]);

    var wide: [64]u16 = @splat(0x0041);
    try testing.expectEqual(@as(i32, 0), LoadStringW(base + 1, 1, @intFromPtr(&wide), wide.len));
    try testing.expectEqual(@as(u16, 0), wide[0]);
    try testing.expectEqual(@as(u16, 0x0041), wide[1]);
}

test "the main module's handle resolves even when it is not the host mapping" {
    // WASM hands the guest its ImageBase as the main module's HINSTANCE, so
    // LoadStringA(GetModuleHandleA(NULL), ...) must find the image by that
    // value rather than by the host address of the mapping.
    const Module = @import("../../loader/module.zig").Module;
    const testing = std.testing;

    const saved_handle = state.main_module_handle;
    const saved_module = state.main_module;
    defer {
        state.main_module_handle = saved_handle;
        state.main_module = saved_module;
    }

    var image: [4096]u8 align(4096) = @splat(0);
    var stand_in: Module = undefined;
    stand_in.mapped_memory = &image;
    state.main_module = &stand_in;
    state.main_module_handle = 0x400000;

    try testing.expectEqual(@as([*]const u8, &image), imageForHandle(0x400000).?.ptr);
    try testing.expect(imageForHandle(0x400001) == null);
}

test "LoadBitmapA refuses an RT_BITMAP whose header claims past max_dib_bytes" {
    // The RT_BITMAP header is PE-file data: biWidth/biHeight are not bounded
    // by the resource size. LoadBitmap must check max_dib_bytes in u64 before
    // allocating, as the GDI constructors do (in u32, 32768*32768*4 wraps to
    // 0).
    const Module = @import("../../loader/module.zig").Module;
    const testing = std.testing;

    const saved_handle = state.main_module_handle;
    const saved_module = state.main_module;
    const saved_env = state.global_env;
    defer {
        state.main_module_handle = saved_handle;
        state.main_module = saved_module;
        state.global_env = saved_env;
    }
    state.global_env = null;

    // Minimal image: NT headers point the resource dir at 0x100; the tree
    // resolves RT_BITMAP(2) id 1 to a 40-byte BITMAPINFOHEADER at 0x300
    // claiming 32768x32768 32bpp (4 GiB at 4 bytes/pixel, past the cap).
    var image: [4096]u8 align(4096) = @splat(0);
    std.mem.writeInt(u32, image[60..][0..4], 64, .little);
    std.mem.writeInt(u32, image[64..][0..4], pe.IMAGE_NT_SIGNATURE, .little);
    std.mem.writeInt(u16, image[68..][0..2], 0x14c, .little);
    const opt_off: usize = 64 + 4 + 20;
    std.mem.writeInt(u32, image[opt_off + 96 + 2 * 8 ..][0..4], 0x100, .little);
    std.mem.writeInt(u16, image[0x100 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x100 + 16 ..][0..4], 2, .little);
    std.mem.writeInt(u32, image[0x100 + 20 ..][0..4], 0x80000080, .little);
    std.mem.writeInt(u16, image[0x180 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x180 + 16 ..][0..4], 1, .little);
    std.mem.writeInt(u32, image[0x180 + 20 ..][0..4], 0x800000C0, .little);
    std.mem.writeInt(u16, image[0x1C0 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x1C0 + 16 ..][0..4], 0x409, .little);
    std.mem.writeInt(u32, image[0x1C0 + 20 ..][0..4], 0x100, .little);
    std.mem.writeInt(u32, image[0x200..][0..4], 0x300, .little);
    std.mem.writeInt(u32, image[0x204..][0..4], 40, .little);
    std.mem.writeInt(u32, image[0x300..][0..4], 40, .little);
    std.mem.writeInt(u32, image[0x304..][0..4], 32768, .little);
    std.mem.writeInt(u32, image[0x308..][0..4], 32768, .little);
    std.mem.writeInt(u16, image[0x30C..][0..2], 1, .little);
    std.mem.writeInt(u16, image[0x30E..][0..2], 32, .little);

    var stand_in: Module = undefined;
    stand_in.mapped_memory = &image;
    stand_in.parser.data = &image;
    stand_in.parser.nt_headers_offset = 64;
    stand_in.parser.sections = &.{};
    state.main_module = &stand_in;
    state.main_module_handle = 0x400000;

    try testing.expectEqual(@as(usize, 0xB17B0001), LoadBitmapA(0, 1));
}

test "LoadBitmapA loads a small valid RT_BITMAP and refuses a short one" {
    // Pin the happy path beside the oversized refusal: a 2x1 32bpp bitmap
    // loads as a registered DIB (not the dummy handle), and a resource
    // shorter than a BITMAPINFOHEADER refuses instead of reading past it.
    const Module = @import("../../loader/module.zig").Module;
    const gdi32_state = @import("../gdi32/state.zig");
    const object = @import("../gdi32/object.zig");
    const testing = std.testing;

    const saved_handle = state.main_module_handle;
    const saved_module = state.main_module;
    const saved_env = state.global_env;
    const saved_objects = gdi32_state.gdi_objects;
    const saved_count = gdi32_state.gdi_object_count;
    defer {
        state.main_module_handle = saved_handle;
        state.main_module = saved_module;
        state.global_env = saved_env;
        gdi32_state.gdi_objects = saved_objects;
        gdi32_state.gdi_object_count = saved_count;
    }
    state.global_env = null;
    gdi32_state.gdi_object_count = 0;

    var image: [4096]u8 align(4096) = @splat(0);
    std.mem.writeInt(u32, image[60..][0..4], 64, .little);
    std.mem.writeInt(u32, image[64..][0..4], pe.IMAGE_NT_SIGNATURE, .little);
    std.mem.writeInt(u16, image[68..][0..2], 0x14c, .little);
    const opt_off: usize = 64 + 4 + 20;
    std.mem.writeInt(u32, image[opt_off + 96 + 2 * 8 ..][0..4], 0x100, .little);
    std.mem.writeInt(u16, image[0x100 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x100 + 16 ..][0..4], 2, .little);
    std.mem.writeInt(u32, image[0x100 + 20 ..][0..4], 0x80000080, .little);
    std.mem.writeInt(u16, image[0x180 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x180 + 16 ..][0..4], 1, .little);
    std.mem.writeInt(u32, image[0x180 + 20 ..][0..4], 0x800000C0, .little);
    std.mem.writeInt(u16, image[0x1C0 + 14 ..][0..2], 1, .little);
    std.mem.writeInt(u32, image[0x1C0 + 16 ..][0..4], 0x409, .little);
    std.mem.writeInt(u32, image[0x1C0 + 20 ..][0..4], 0x100, .little);
    std.mem.writeInt(u32, image[0x200..][0..4], 0x300, .little);
    std.mem.writeInt(u32, image[0x300..][0..4], 40, .little);
    std.mem.writeInt(u32, image[0x304..][0..4], 2, .little);
    std.mem.writeInt(u32, image[0x308..][0..4], 1, .little);
    std.mem.writeInt(u16, image[0x30C..][0..2], 1, .little);
    std.mem.writeInt(u16, image[0x30E..][0..2], 32, .little);
    const px = [_]u8{ 1, 2, 3, 255, 4, 5, 6, 255 };
    @memcpy(image[0x300 + 40 ..][0..8], &px);

    var stand_in: Module = undefined;
    stand_in.mapped_memory = &image;
    stand_in.parser.data = &image;
    stand_in.parser.nt_headers_offset = 64;
    stand_in.parser.sections = &.{};
    state.main_module = &stand_in;
    state.main_module_handle = 0x400000;

    std.mem.writeInt(u32, image[0x204..][0..4], 48, .little);
    const h = LoadBitmapA(0, 1);
    try testing.expect(h != 0 and h != 0xB17B0001);
    _ = object.stub_DeleteObject(h);

    const before = gdi32_state.gdi_object_count;
    std.mem.writeInt(u32, image[0x204..][0..4], 4, .little);
    try testing.expectEqual(@as(usize, 0xB17B0001), LoadBitmapA(0, 1));
    try testing.expectEqual(before, gdi32_state.gdi_object_count);
}
