const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");

const state = @import("state.zig");
const kernel32_error = @import("error.zig");
const ResourceKey = @import("../../loader/module.zig").ResourceKey;
const w32cc = @import("../../calling_convention.zig");

/// Direct-mapped cache of (resource data pointer -> byte size) populated by
/// `findResourceImpl` so `stub_SizeofResource` resolves in O(1) instead of
/// scanning the entire `.rsrc` directory at 4-byte stride.
const RES_SIZE_CACHE_SLOTS = 64;
const ResSizeEntry = struct {
    ptr: usize = 0,
    size: u32 = 0,
};
var res_size_cache: [RES_SIZE_CACHE_SLOTS]ResSizeEntry = @splat(.{});
var res_size_mutex: runtime.Mutex = .{};

fn resSizeCacheIndex(ptr: usize) usize {
    return ((ptr >> 2) *% 2654435761) & (RES_SIZE_CACHE_SLOTS - 1);
}

fn cacheResourceSize(data: []const u8) usize {
    const ptr = @intFromPtr(data.ptr);
    if (data.len <= 0xFFFF_FFFF) {
        res_size_mutex.lock();
        res_size_cache[resSizeCacheIndex(ptr)] = .{ .ptr = ptr, .size = @intCast(data.len) };
        res_size_mutex.unlock();
    }
    return ptr;
}

fn lookupResourceSize(ptr: usize) ?u32 {
    res_size_mutex.lock();
    defer res_size_mutex.unlock();
    const entry = res_size_cache[resSizeCacheIndex(ptr)];
    if (entry.ptr == ptr) return entry.size;
    return null;
}

/// Determines the location of a resource with the specified type and name in the specified module.
/// Implementation status: Partially implemented (returns the first language)
pub fn FindResourceA(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        const name_s = if (lpName > 0xFFFF) trace.c_span(lpName) else "INTRESOURCE";
        const type_s = if (lpType > 0xFFFF) trace.c_span(lpType) else "INTRESOURCE";
        trace.print("KERNEL32: FindResourceA(hMod={x}, name={s}({x}), type={s}({x}))\n", .{ hModule, name_s, lpName, type_s, lpType });
    }
    return findResourceImpl(u8, hModule, lpName, lpType);
}

/// Determines the location of a resource with the specified type and name in the specified module (Unicode version).
/// Implementation status: Partially implemented (returns the first language)
pub fn FindResourceW(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        trace.print("KERNEL32: FindResourceW(hMod={x}, name={x}, type={x})\n", .{ hModule, lpName, lpType });
    }
    return findResourceImpl(u16, hModule, lpName, lpType);
}

/// What `value` names: an id below 64K, else a string, where "#123" is the id
/// 123 too.
fn resourceKey(comptime Char: type, value: usize) ResourceKey {
    if (value <= 0xFFFF) return .{ .id = @intCast(value) };
    const name = if (Char == u8) trace.c_span(value) else trace.c_span_w(value);
    if (name.len > 1 and name.len <= 6 and name[0] == '#') {
        var id: u32 = 0;
        for (name[1..]) |c| {
            if (c < '0' or c > '9') break;
            id = id * 10 + (c - '0');
        } else return .{ .id = id };
    }
    return if (Char == u8) .{ .name = name } else .{ .wide_name = name };
}

fn findResourceImpl(comptime Char: type, hModule: usize, lpName: usize, lpType: usize) usize {
    const mod_handle = if (hModule == 0) state.main_module_handle else hModule;
    if (state.moduleForInstance(mod_handle)) |m| {
        if (m.getResourceByKeys(resourceKey(Char, lpType), resourceKey(Char, lpName))) |data| {
            if (trace.enable_tracing) trace.print("KERNEL32: FindResource -> {x} (size={d})\n", .{ @intFromPtr(data.ptr), data.len });
            return cacheResourceSize(data);
        }
    }
    if (trace.enable_tracing) trace.print("KERNEL32: FindResource -> 0 (not found)\n", .{});
    kernel32_error.SetLastError(1814); // ERROR_RESOURCE_NAME_NOT_FOUND
    return 0;
}

/// Returns a handle for obtaining a pointer to the specified resource's first byte in memory.
/// Implementation status: Partially implemented (returns the resource info handle directly)
pub fn LoadResource(hModule: usize, hResInfo: usize) callconv(w32cc.WINAPI) usize {
    _ = hModule;
    if (trace.enable_tracing) trace.print("KERNEL32: LoadResource({x}) -> {x}\n", .{ hResInfo, hResInfo });
    return hResInfo;
}

/// Retrieves the size, in bytes, of the specified resource.
/// Our FindResource returns a pointer to the PE's mapped resource data.
/// The resource data entry's Size field is at (data_entry_ptr - 8).Size,
/// but since we return the data pointer directly, we store the size just
/// before the data in the PE's resource data entry structure.
pub fn stub_SizeofResource(hModule: usize, hResInfo: usize) callconv(w32cc.WINAPI) u32 {
    if (hResInfo == 0) return 0;
    if (lookupResourceSize(hResInfo)) |cached_size| return cached_size;
    // Walk backwards from the data pointer to find the IMAGE_RESOURCE_DATA_ENTRY
    // that contains the Size field. Our FindResource returns the actual data start
    // (mapped_memory[OffsetToData]). The DATA_ENTRY is elsewhere in the resource
    // directory, so we can't easily find the size from just the pointer.
    // Pragmatic approach: scan backwards for the data entry that points to this offset.
    // The module comes from the caller's handle (0 = main module, as
    // FindResource treats it) via the same resolver, instead of scanning
    // every loaded module for the main image on each call.
    const mod_handle = if (hModule == 0) state.main_module_handle else hModule;
    if (state.moduleForInstance(mod_handle)) |m| {
        const base = @intFromPtr(m.mapped_memory.ptr);
        if (hResInfo >= base and hResInfo < base + m.mapped_memory.len) {
            const offset = hResInfo - base;
            // Search for a DATA_ENTRY with OffsetToData == offset
            const pe_res = @import("../../pe_resources.zig");
            const res_dir = m.parser.getNtHeaders().OptionalHeader.DataDirectory[@import("../../pe.zig").IMAGE_DIRECTORY_ENTRY_RESOURCE];
            if (res_dir.VirtualAddress == 0) return 0;
            // Scan all potential data entries in the resource directory.
            // The directory RVA and size come from the PE but are not
            // covered by any image-bound check, so both the end offset
            // and the cursor are widened to u64 and clamped to the
            // mapped image before the walk starts.
            const image_len: u64 = m.mapped_memory.len;
            const res_end: u64 = @min(@as(u64, res_dir.VirtualAddress) + res_dir.Size, image_len);
            var pos: u64 = res_dir.VirtualAddress;
            while (pos + @sizeOf(pe_res.IMAGE_RESOURCE_DATA_ENTRY) <= res_end) : (pos += 4) {
                const de = @as(*align(1) const pe_res.IMAGE_RESOURCE_DATA_ENTRY, @ptrCast(&m.mapped_memory[@intCast(pos)]));
                if (de.OffsetToData == offset and de.Size > 0 and de.Size < m.mapped_memory.len) {
                    return de.Size;
                }
            }
        }
    }
    return 0;
}

/// Retrieves a pointer to the specified resource in memory.
/// Implementation status: Partially implemented (returns the resource data handle directly)
pub fn LockResource(hResData: usize) callconv(w32cc.WINAPI) usize {
    // In Win32, LockResource just returns the pointer.
    return hResData;
}

/// Decrements (decreases by one) the reference count of a loaded resource.
/// In 32-bit Windows, this function is obsolete and returns TRUE.
/// Implementation status: Fully implemented
pub fn FreeResource(hResData: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FreeResource({x}) -> 1 (no-op)\n", .{hResData});
    return 1; // TRUE — always succeeds (obsolete in Win32)
}

test "FindResource keys: ids, #ids and names in both widths" {
    const std = @import("std");
    try std.testing.expectEqual(7, resourceKey(u8, 7).id);
    if (comptime @import("../../platform.zig").uses_guest_memory) return error.SkipZigTest;
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expectEqual(123, resourceKey(u8, @intFromPtr("#123")).id);
    try std.testing.expectEqual(123, resourceKey(u16, @intFromPtr(wide("#123"))).id);
    try std.testing.expectEqualStrings("#1x", resourceKey(u8, @intFromPtr("#1x")).name);
    try std.testing.expectEqualSlices(u16, wide("ICO"), resourceKey(u16, @intFromPtr(wide("ICO"))).wide_name);
}
