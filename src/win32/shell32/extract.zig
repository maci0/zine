//! The icons of a file, and the allocator of the shell.

const std = @import("std");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const com = @import("../com.zig");
const shared = @import("../shared.zig");
const icon = @import("../user32/icon.zig");
const process = @import("../kernel32/process.zig");
const ole32 = @import("../ole32/com.zig");

/// The icon at `nIconIndex` in a program or library that is loaded; -1 asks for
/// their number. 0 for any other file.
/// Implementation status: Partially implemented
pub fn ExtractIconA(_: usize, pszExeFileName: usize, nIconIndex: u32) callconv(w32cc.WINAPI) usize {
    return one(process.GetModuleHandleA(pszExeFileName), nIconIndex);
}

/// Implementation status: Partially implemented, see ExtractIconA.
pub fn ExtractIconW(_: usize, pszExeFileName: usize, nIconIndex: u32) callconv(w32cc.WINAPI) usize {
    return one(process.GetModuleHandleW(pszExeFileName), nIconIndex);
}

fn one(module: usize, index: u32) usize {
    if (index == std.math.maxInt(u32)) return icon.countOf(module);
    return icon.loadAt(module, index, 32) orelse 0;
}

/// Stores up to `nIcons` large and small icons from `nIconIndex` on. Returns how many
/// were stored, or without buffers how many there are.
/// Implementation status: Partially implemented: a negative index, a resource id, gives none,
/// and see ExtractIconA.
pub fn ExtractIconExA(lpszFile: usize, nIconIndex: i32, phiconLarge: usize, phiconSmall: usize, nIcons: u32) callconv(w32cc.WINAPI) u32 {
    return several(process.GetModuleHandleA(lpszFile), nIconIndex, phiconLarge, phiconSmall, nIcons);
}

/// Implementation status: Partially implemented, see ExtractIconExA.
pub fn ExtractIconExW(lpszFile: usize, nIconIndex: i32, phiconLarge: usize, phiconSmall: usize, nIcons: u32) callconv(w32cc.WINAPI) u32 {
    return several(process.GetModuleHandleW(lpszFile), nIconIndex, phiconLarge, phiconSmall, nIcons);
}

fn several(module: usize, index: i32, large: usize, small: usize, wanted: u32) u32 {
    const total: u32 = @intCast(icon.countOf(module));
    if (large == 0 and small == 0 or index == -1) return total;
    if (index < 0) return 0;
    const first: u32 = @intCast(index);
    const count = @min(total -| first, wanted);
    for ([_]usize{ large, small }, [_]u16{ 32, 16 }) |out, side| {
        if (out == 0) continue;
        const handles: [*]align(1) u32 = @ptrFromInt(trace.addr(out));
        for (handles[0..count], first..) |*handle, at| handle.* = @truncate(icon.loadAt(module, at, side) orelse 0);
    }
    return count;
}

const Allocator = extern struct { vtable: u32, methods: [9]u32 };
/// Where the IMalloc over the heap of CoTaskMemAlloc is; 0 before its first use.
var allocator: u32 = 0;

/// Implementation status: Fully implemented on hosts that run 32-bit code, E_NOTIMPL on others.
pub fn SHGetMalloc(ppMalloc: ?*align(1) u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("SHELL32: SHGetMalloc\n", .{});
    const out = ppMalloc orelse return @bitCast(@as(u32, 0x80004003)); // E_POINTER
    out.* = 0;
    if (comptime @import("../../platform.zig").uses_guest_memory) return @bitCast(@as(u32, 0x80004001)); // E_NOTIMPL
    if (allocator == 0) {
        const object: *Allocator = @ptrCast(@alignCast(shared.raw_alloc(@sizeOf(Allocator)) orelse return @bitCast(@as(u32, 0x8007000E)))); // E_OUTOFMEMORY
        object.methods = com.vtable(.{
            .QueryInterface = com.queryInterface("IMalloc", &.{2}),
            .AddRef = com.addRef(),
            .Release = com.noop(1, null),
            .Alloc = com.method(alloc),
            .Realloc = com.method(realloc),
            .Free = com.method(free),
            .GetSize = com.failing(2, std.math.maxInt(u32)),
            .DidAlloc = com.failing(2, std.math.maxInt(u32)),
            .HeapMinimize = com.noop(1, null),
        });
        object.vtable = @intCast(@intFromPtr(&object.methods));
        allocator = @intCast(@intFromPtr(object));
    }
    out.* = allocator;
    return 0;
}

fn alloc(_: usize, size: usize) callconv(w32cc.WINAPI) usize {
    return ole32.CoTaskMemAlloc(size);
}

fn realloc(_: usize, block: ?*anyopaque, size: usize) callconv(w32cc.WINAPI) usize {
    return @intFromPtr(shared.raw_realloc(block, size));
}

fn free(_: usize, block: usize) callconv(w32cc.WINAPI) void {
    ole32.stub_CoTaskMemFree(block);
}
