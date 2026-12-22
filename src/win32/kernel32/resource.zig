const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");

const state = @import("state.zig");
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
/// Implementation status: Partially implemented (supports integer IDs)
pub fn FindResourceA(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        const name_s = if (lpName > 0xFFFF) trace.c_span(lpName) else "INTRESOURCE";
        const type_s = if (lpType > 0xFFFF) trace.c_span(lpType) else "INTRESOURCE";
        trace.print("KERNEL32: FindResourceA(hMod={x}, name={s}({x}), type={s}({x}))\n", .{ hModule, name_s, lpName, type_s, lpType });
    }
    return findResourceImpl(hModule, lpName, lpType);
}

/// Determines the location of a resource with the specified type and name in the specified module (Unicode version).
/// Implementation status: Partially implemented (supports integer IDs)
pub fn FindResourceW(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) {
        trace.print("KERNEL32: FindResourceW(hMod={x}, name={x}, type={x})\n", .{ hModule, lpName, lpType });
    }
    return findResourceImpl(hModule, lpName, lpType);
}

fn findResourceImpl(hModule: usize, lpName: usize, lpType: usize) usize {
    // Find the module to get its resource data
    const mod_handle = if (hModule == 0) state.main_module_handle else hModule;
    if (state.moduleForInstance(mod_handle)) |m| {
        // lpType is an integer ID, an ANSI string, or (from FindResourceW) a
        // wide string. A string type resolves through the named-entry walk;
        // `getResourceByName` takes ASCII/lowercase bytes, so a wide type is
        // narrowed to its low bytes below (the W entry point reaches here
        // with a wide pointer).
        const type_ptr: ?[]const u8 = if (lpType > 0xFFFF) trace.c_span(lpType) else null;
        if (lpName <= 0xFFFF) {
            // Integer resource ID
            const resource_id: u32 = @intCast(lpName & 0xFFFF);
            if (type_ptr) |type_name| {
                if (m.getResourceByTypeName(resource_id, type_name)) |data| {
                    if (trace.enable_tracing) trace.print("KERNEL32: FindResource -> {x} (size={d})\n", .{ @intFromPtr(data.ptr), data.len });
                    return cacheResourceSize(data);
                }
            } else {
                const resource_type: u32 = @intCast(lpType & 0xFFFF);
                if (m.getResource(resource_type, resource_id)) |data| {
                    if (trace.enable_tracing) trace.print("KERNEL32: FindResource -> {x} (size={d})\n", .{ @intFromPtr(data.ptr), data.len });
                    return cacheResourceSize(data);
                }
            }
        } else {
            // String resource name — look up by name in the PE resource directory
            const name_str = trace.c_span(lpName);
            if (type_ptr) |type_name| {
                if (m.getResourceByTypeAndName(type_name, name_str)) |data| {
                    if (trace.enable_tracing) trace.print("KERNEL32: FindResource('{s}') -> {x} (size={d})\n", .{ name_str, @intFromPtr(data.ptr), data.len });
                    return cacheResourceSize(data);
                }
            } else {
                const resource_type: u32 = @intCast(lpType & 0xFFFF);
                if (m.getResourceByName(resource_type, name_str)) |data| {
                    if (trace.enable_tracing) trace.print("KERNEL32: FindResource('{s}') -> {x} (size={d})\n", .{ name_str, @intFromPtr(data.ptr), data.len });
                    return cacheResourceSize(data);
                }
            }
        }
    }
    if (trace.enable_tracing) trace.print("KERNEL32: FindResource -> 0 (not found)\n", .{});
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
            const opt_header = &m.parser.getNtHeaders().OptionalHeader;
            const res_dir_rva = opt_header.DataDirectory[@import("../../pe.zig").IMAGE_DIRECTORY_ENTRY_RESOURCE].VirtualAddress;
            if (res_dir_rva == 0) return 0;
            // Scan all potential data entries in the resource directory.
            // The directory RVA and size come from the PE but are not
            // covered by any image-bound check, so both the end offset
            // and the cursor are widened to u64 and clamped to the
            // mapped image before the walk starts.
            const res_dir = opt_header.DataDirectory[@import("../../pe.zig").IMAGE_DIRECTORY_ENTRY_RESOURCE];
            const image_len: u64 = m.mapped_memory.len;
            const res_end: u64 = @min(@as(u64, res_dir_rva) + res_dir.Size, image_len);
            var pos: u64 = res_dir_rva;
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
