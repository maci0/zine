const std = @import("std");
const trace = @import("../../trace.zig");
const ansi = @import("../../ansi.zig");
const hostToGuest = @import("../../x86/memory.zig").hostToGuest;
const runtime = @import("../../runtime.zig");

const state = @import("state.zig");
const w32cc = @import("../../calling_convention.zig");
const fail = @import("error.zig").fail;

const ERROR_RESOURCE_NAME_NOT_FOUND = 1814;

/// Direct-mapped cache of (resource data pointer -> byte size) populated by
/// `findResource` so `stub_SizeofResource` resolves in O(1) instead of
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
    const ptr = hostToGuest(@intFromPtr(data.ptr));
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

/// A resource name or type: a number, or a string in the resource directory.
const ResourceName = union(enum) {
    id: u32,
    text: []const u8,

    /// `from` reads the string at a guest address that is no number.
    fn from(value: usize, comptime Unit: type, buf: []u8) ResourceName {
        if (value <= 0xFFFF) return .{ .id = @intCast(value) };
        const text = if (Unit == u8) trace.c_span(value) else ansi.narrowWide(trace.c_span_w(value), buf);
        if (std.mem.cutPrefix(u8, text, "#")) |number| {
            if (std.fmt.parseInt(u16, number, 10)) |id| return .{ .id = id } else |_| {}
        }
        return .{ .text = text };
    }
};

/// Determines the location of a resource with the specified type and name in the specified module.
/// Implementation status: Fully implemented
pub fn FindResourceA(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    return findResource(u8, hModule, lpName, lpType);
}

/// Determines the location of a resource with the specified type and name in the specified module (Unicode version).
/// Implementation status: Fully implemented
pub fn FindResourceW(hModule: usize, lpName: usize, lpType: usize) callconv(w32cc.WINAPI) usize {
    return findResource(u16, hModule, lpName, lpType);
}

fn findResource(comptime Unit: type, hModule: usize, lpName: usize, lpType: usize) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: FindResource(hMod={x}, name={x}, type={x})\n", .{ hModule, lpName, lpType });
    var name_buf: [256]u8 = undefined;
    var type_buf: [256]u8 = undefined;
    const name = ResourceName.from(lpName, Unit, &name_buf);
    const m = state.moduleForInstance(if (hModule == 0) state.main_module_handle else hModule) orelse return fail(ERROR_RESOURCE_NAME_NOT_FOUND);
    const found = switch (ResourceName.from(lpType, Unit, &type_buf)) {
        .id => |type_id| switch (name) {
            .id => |id| m.getResource(type_id, id),
            .text => |text| m.getResourceByName(type_id, text),
        },
        .text => |type_name| switch (name) {
            .id => |id| m.getResourceByTypeName(id, type_name),
            .text => |text| m.getResourceByTypeAndName(type_name, text),
        },
    };
    const data = found orelse return fail(ERROR_RESOURCE_NAME_NOT_FOUND);
    if (trace.enable_tracing) trace.print("  -> {x} (size={d})\n", .{ @intFromPtr(data.ptr), data.len });
    return cacheResourceSize(data);
}

/// Returns a handle for obtaining a pointer to the specified resource's first byte in memory.
/// Implementation status: Partially implemented (returns the resource info handle directly)
pub fn LoadResource(hModule: usize, hResInfo: usize) callconv(w32cc.WINAPI) usize {
    _ = hModule;
    if (trace.enable_tracing) trace.print("KERNEL32: LoadResource({x}) -> {x}\n", .{ hResInfo, hResInfo });
    return hResInfo;
}

/// Retrieves the size, in bytes, of the specified resource. FindResource gives
/// out the address of the data itself, whose size it remembers; when a later
/// resource took its place, the data entry that points there has it.
/// Implementation status: Fully implemented
pub fn stub_SizeofResource(hModule: usize, hResInfo: usize) callconv(w32cc.WINAPI) u32 {
    if (hResInfo == 0) return 0;
    if (lookupResourceSize(hResInfo)) |cached_size| return cached_size;
    const m = state.moduleForInstance(if (hModule == 0) state.main_module_handle else hModule) orelse return 0;
    const offset = trace.addr(hResInfo) -% @intFromPtr(m.mapped_memory.ptr);
    if (offset >= m.mapped_memory.len) return 0;
    const pe_res = @import("../../pe_resources.zig");
    const res_dir = m.parser.getNtHeaders().OptionalHeader.DataDirectory[@import("../../pe.zig").IMAGE_DIRECTORY_ENTRY_RESOURCE];
    if (res_dir.VirtualAddress == 0) return 0;
    // The directory RVA and size come from the PE but are not covered by any
    // image-bound check, so both the end offset and the cursor are widened to
    // u64 and clamped to the mapped image before the walk starts.
    const res_end: u64 = @min(@as(u64, res_dir.VirtualAddress) + res_dir.Size, m.mapped_memory.len);
    var pos: u64 = res_dir.VirtualAddress;
    while (pos + @sizeOf(pe_res.IMAGE_RESOURCE_DATA_ENTRY) <= res_end) : (pos += 4) {
        const de = @as(*align(1) const pe_res.IMAGE_RESOURCE_DATA_ENTRY, @ptrCast(&m.mapped_memory[@intCast(pos)]));
        if (de.OffsetToData == offset and de.Size > 0 and de.Size < m.mapped_memory.len) return de.Size;
    }
    return 0;
}

/// Retrieves a pointer to the specified resource in memory.
/// Implementation status: Partially implemented (returns the resource data handle directly)
pub fn LockResource(hResData: usize) callconv(w32cc.WINAPI) usize {
    // In Win32, LockResource just returns the pointer.
    return hResData;
}

/// Obsolete: resources go with their module. FALSE is the success value.
/// Implementation status: Fully implemented
pub fn FreeResource(hResData: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FreeResource({x}) -> 0 (no-op)\n", .{hResData});
    return 0;
}

test "a resource name is a number, text of either width, or a number as text" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(7, ResourceName.from(7, u16, &buf).id);
    try std.testing.expectEqual(12, ResourceName.from(@intFromPtr("#12"), u8, &buf).id);
    try std.testing.expectEqual(12, ResourceName.from(@intFromPtr(wide("#12")), u16, &buf).id);
    try std.testing.expectEqualStrings("MAIN", ResourceName.from(@intFromPtr("MAIN"), u8, &buf).text);
    try std.testing.expectEqualStrings("MAIN", ResourceName.from(@intFromPtr(wide("MAIN")), u16, &buf).text);
    @import("error.zig").SetLastError(0);
    try std.testing.expectEqual(0, FindResourceW(0x999, 1, 2));
    try std.testing.expectEqual(ERROR_RESOURCE_NAME_NOT_FOUND, @import("error.zig").GetLastError());
}
