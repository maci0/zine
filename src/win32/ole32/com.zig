const std = @import("std");
const trace = @import("../../trace.zig");
const shared = @import("../shared.zig");
const runtime = @import("../../runtime.zig");
const w32cc = @import("../../calling_convention.zig");

/// Implementation status: Stub
pub fn stub_CoInitialize(pvReserved: usize) callconv(w32cc.WINAPI) i32 {
    _ = pvReserved;
    if (trace.enable_tracing) trace.print("OLE32: CoInitialize\n", .{});
    return 0; // S_OK
}

/// Implementation status: Stub
pub fn stub_CoInitializeEx(pvReserved: usize, dwCoInit: u32) callconv(w32cc.WINAPI) i32 {
    _ = pvReserved;
    _ = dwCoInit;
    if (trace.enable_tracing) trace.print("OLE32: CoInitializeEx\n", .{});
    return 0; // S_OK
}

/// CoCreateGuid: draw a fresh GUID from the one guest stream (see
/// `runtime.guestRandomBytes`), so `ZINE_SEED` replays it like `UuidCreate`.
/// Implementation status: Partially implemented
pub fn stub_CoCreateGuid(guid_ptr: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("OLE32: CoCreateGuid({x})\n", .{guid_ptr});
    if (guid_ptr == 0) return @as(i32, @bitCast(@as(u32, 0x80070057))); // E_INVALIDARG
    const out = @as([*]u8, @ptrFromInt(trace.addr(guid_ptr)));
    if (!runtime.guestRandomBytes(out[0..16])) {
        @memset(out[0..16], 0);
        return @as(i32, @bitCast(@as(u32, 0x8007000E))); // E_OUTOFMEMORY
    }
    return 0; // S_OK
}

/// Implementation status: No-op fallback
pub fn stub_CoUninitialize() callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("OLE32: CoUninitialize\n", .{});
}

/// Implementation status: No-op fallback
pub fn stub_CoCreateInstance(rclsid: usize, pUnkOuter: usize, dwClsContext: u32, riid: usize, ppv: usize) callconv(w32cc.WINAPI) i32 {
    _ = pUnkOuter;
    _ = dwClsContext;
    _ = riid;

    // Try WMI (WbemLocator) — needed by cpuidsdk.dll for CPU detection
    const wmi = @import("wmi.zig");
    if (wmi.tryCreateWbemLocator(rclsid, ppv)) {
        return 0; // S_OK
    }

    if (ppv != 0) trace.writeGuestPtr(ppv, 0);
    if (trace.enable_tracing) {
        if (rclsid != 0) {
            const clsid = @as([*]const u8, @ptrFromInt(trace.addr(rclsid)));
            trace.print("OLE32: CoCreateInstance({x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}) -> E_NOINTERFACE\n", .{
                clsid[3],  clsid[2],  clsid[1],  clsid[0],
                clsid[5],  clsid[4],  clsid[7],  clsid[6],
                clsid[8],  clsid[9],  clsid[10], clsid[11],
                clsid[12], clsid[13], clsid[14], clsid[15],
            });
        } else {
            trace.print("OLE32: CoCreateInstance(null) -> E_NOINTERFACE\n", .{});
        }
    }
    return @as(i32, @bitCast(@as(u32, 0x80004002))); // E_NOINTERFACE
}

/// Implementation status: Partially implemented
pub fn CoTaskMemAlloc(cb: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("OLE32: CoTaskMemAlloc({d})\n", .{cb});
    if (shared.raw_alloc(cb)) |ptr| {
        // usize return — hand back a guest VA, not the raw host pointer.
        return shared.hostToGuest(@intFromPtr(ptr));
    }
    return 0;
}

/// Frees a block from CoTaskMemAlloc back to the shared heap's free list.
/// The guest hands back the VA CoTaskMemAlloc returned (which the thunk
/// reverse-translated from the host pointer on WASM), so translate it with
/// trace.addr before raw_free reads its size header. Without this every
/// CoTaskMemAlloc/CoTaskMemFree cycle (shell/PIDl and string APIs do this
/// per call) advances the bump cursor by the block size forever. A null or
/// foreign pointer is ignored by raw_free's header bounds check.
/// Implementation status: Partially implemented
pub fn stub_CoTaskMemFree(pv: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("OLE32: CoTaskMemFree({x})\n", .{pv});
    if (pv == 0) return;
    shared.raw_free(@ptrFromInt(trace.addr(pv)));
}

/// Implementation status: No-op fallback
pub fn stub_DoDragDrop(pDataObj: usize, pDropSource: usize, dwOKEffects: u32, pdwEffect: usize) callconv(w32cc.WINAPI) i32 {
    _ = pDataObj;
    _ = pDropSource;
    _ = dwOKEffects;
    _ = pdwEffect;
    if (trace.enable_tracing) trace.print("OLE32: DoDragDrop -> E_NOTIMPL\n", .{});
    return @as(i32, @bitCast(@as(u32, 0x80004001))); // E_NOTIMPL
}

/// Frees a BSTR from SysAllocStringLen back to the shared heap: the block
/// starts 4 bytes before the string (its byte-length prefix) behind
/// raw_alloc's 8-byte size header, so free from there. The guest passes the
/// VA SysAllocStringLen returned; trace.addr maps it to the host pointer
/// raw_alloc handed out. Without this every SysAllocString/SysFreeString
/// cycle (per-call in COM/VARIANT churn) leaks the string forever.
/// Implementation status: Partially implemented
pub fn SysFreeString(bstrString: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("OLEAUT32: SysFreeString(0x{X})\n", .{bstrString});
    if (bstrString == 0) return;
    freeBstr(trace.addr(bstrString));
}

fn freeBstr(host: usize) void {
    if (host >= 12) shared.raw_free(@ptrFromInt(host - 4));
}

/// SysAllocStringLen — allocate a BSTR (length-prefixed wide string)
/// Layout: [u32 byte_length][wide chars...][u16 null]
/// Implementation status: Partially implemented
pub fn SysAllocStringLen(strIn: usize, ui: u32) callconv(w32cc.WINAPI) usize {
    const result = allocateBstr(if (strIn == 0) null else @ptrFromInt(trace.addr(strIn)), ui) orelse return 0;
    return shared.hostToGuest(@intFromPtr(result));
}

/// A BSTR of `len` bytes, copied from `psz` unless it is null.
/// Implementation status: Fully implemented
pub fn SysAllocStringByteLen(psz: usize, len: u32) callconv(w32cc.WINAPI) usize {
    const units = allocateBstr(null, len / 2 + len % 2) orelse return 0;
    const bytes: [*]u8 = @ptrCast(units);
    std.mem.writeInt(u32, (bytes - 4)[0..4], len, .little);
    if (psz != 0) @memcpy(bytes[0..len], @as([*]const u8, @ptrFromInt(trace.addr(psz))));
    return shared.hostToGuest(@intFromPtr(units));
}

/// A zero-filled BSTR of `len` units when `source` is null.
pub fn allocateBstr(source: ?[*]const u16, len: u32) ?[*]u16 {
    const byte_len = std.math.mul(u32, len, 2) catch return null;
    const allocation = std.math.add(u32, byte_len, 6) catch return null;
    _ = std.math.add(u32, allocation, 8) catch return null; // Shared allocator header.
    const memory = shared.raw_alloc(allocation) orelse return null;
    const bytes: [*]u8 = @ptrCast(memory);
    std.mem.writeInt(u32, bytes[0..4], byte_len, .little);
    const result: [*]u16 = @ptrCast(@alignCast(bytes + 4));
    if (source) |src| @memcpy(result[0..len], src[0..len]) else @memset(result[0..len], 0);
    result[len] = 0;
    return result;
}

/// Implementation status: Partially implemented (reallocates, freeing the replaced string)
pub fn SysReAllocStringLen(destination: *?[*]u16, source: ?[*]const u16, len: u32) callconv(w32cc.WINAPI) i32 {
    trace.print("OLEAUT32: SysReAllocStringLen(len={d})\n", .{len});
    const replacement = allocateBstr(source, len) orelse return 0;
    const old = destination.*;
    destination.* = replacement;
    // The old BSTR is replaced even when the new content aliases it (the
    // copy above already ran, from the old block, into the new one). Free
    // its block — length prefix at -4 behind raw_alloc's header — or every
    // realloc leaks one string. Heap pointers here are host pointers
    // (typed-pointer dispatch), so no guest translation applies.
    if (old) |old_ptr| freeBstr(@intFromPtr(old_ptr));
    return 1;
}

const Variant = extern struct { vt: u16 = 0, reserved: [3]u16 = @splat(0), data: [2]u32 = @splat(0) };

/// VariantClear — release any resources in a VARIANT and zero it
/// Implementation status: Partially implemented
pub fn VariantClear(pvariant: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("OLEAUT32: VariantClear({x})\n", .{pvariant});
    if (pvariant != 0) {
        const variant = @as(*align(1) Variant, @ptrFromInt(trace.addr(pvariant)));
        if (variant.vt == 8) SysFreeString(variant.data[0]); // VT_BSTR
        variant.* = .{};
    }
    return 0; // S_OK
}

/// VariantInit — initialize a VARIANT to VT_EMPTY
/// Implementation status: Fully implemented
pub fn VariantInit(pvariant: usize) callconv(w32cc.WINAPI) void {
    if (pvariant != 0) @as(*align(1) Variant, @ptrFromInt(trace.addr(pvariant))).* = .{};
}

/// SysStringLen — return length of BSTR in wide characters
/// Implementation status: Fully implemented
pub fn SysStringLen(bstr: usize) callconv(w32cc.WINAPI) u32 {
    return SysStringByteLen(bstr) / 2;
}

/// SysStringByteLen — return length of BSTR in bytes
/// Implementation status: Fully implemented
pub fn SysStringByteLen(bstr: usize) callconv(w32cc.WINAPI) u32 {
    if (bstr == 0) return 0;
    // BSTR layout: [u32 byte_length at bstr-4][wide chars at bstr]
    return @as(*align(1) const u32, @ptrFromInt(trace.addr(bstr) - 4)).*;
}

/// Implementation status: Partially implemented
pub fn SysAllocString(strIn: usize) callconv(w32cc.WINAPI) usize {
    if (strIn == 0) return 0;
    // Count wide chars to the terminator, bounded like trace.c_span_w
    // (32768 units = 64 KiB): an unterminated guest buffer must not scan
    // to an unmapped page. SysAllocStringLen re-translates via trace.addr,
    // so only the count is computed here.
    const src = @as([*]const u16, @ptrFromInt(trace.addr(strIn)));
    const len: u32 = @intCast(std.mem.findScalarPos(u16, src[0..32768], 0, 0) orelse 32768);
    return SysAllocStringLen(strIn, len);
}

test "BSTR reallocation supports aliases and embedded NULs and preserves the old string on failure" {
    const input = [_]u16{ 'a', 0, 'b' };
    var string: ?[*]u16 = null;
    try std.testing.expectEqual(@as(i32, 1), SysReAllocStringLen(&string, &input, input.len));
    try std.testing.expectEqualSlices(u16, &.{ 'a', 0, 'b', 0 }, string.?[0..4]);
    try std.testing.expectEqual(@as(u32, 6), @as(*align(1) const u32, @ptrFromInt(@intFromPtr(string.?) - 4)).*);
    try std.testing.expectEqual(@as(i32, 1), SysReAllocStringLen(&string, string.? + 2, 1));
    try std.testing.expectEqualSlices(u16, &.{ 'b', 0 }, string.?[0..2]);
    const previous = string;
    try std.testing.expectEqual(@as(i32, 0), SysReAllocStringLen(&string, null, std.math.maxInt(u32)));
    try std.testing.expectEqual(previous, string);
    try std.testing.expectEqual(@as(i32, 1), SysReAllocStringLen(&string, null, 0));
    try std.testing.expectEqual(@as(u16, 0), string.?[0]);
}

test "CoCreateGuid draws from the seeded guest stream" {
    const testing = std.testing;
    defer runtime.clearGuestSeed();

    var first_buf: [16]u8 = undefined;
    var second_buf: [16]u8 = undefined;
    runtime.installGuestSeed(0xC0FFEE);
    try testing.expectEqual(@as(i32, 0), stub_CoCreateGuid(@intFromPtr(&first_buf)));
    try testing.expectEqual(@as(i32, 0), stub_CoCreateGuid(@intFromPtr(&second_buf)));
    const first = first_buf;

    var replay_buf: [16]u8 = undefined;
    runtime.installGuestSeed(0xC0FFEE);
    try testing.expectEqual(@as(i32, 0), stub_CoCreateGuid(@intFromPtr(&replay_buf)));
    try testing.expectEqualSlices(u8, &first, &replay_buf);
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x80070057))), stub_CoCreateGuid(0));
}

test "CoTaskMemFree and SysFreeString return blocks for reuse" {
    if (@import("../../x86/memory.zig").guest_memory != null) return error.SkipZigTest;
    const a = CoTaskMemAlloc(24);
    if (a == 0) return error.OutOfMemory;
    @memcpy(@as([*]u8, @ptrFromInt(a))[0..4], "data");
    stub_CoTaskMemFree(a);
    const b = CoTaskMemAlloc(24);
    if (b == 0) return error.OutOfMemory;
    try std.testing.expectEqual(a, b);
    stub_CoTaskMemFree(b);

    var input = [_]u16{ 'h', 'i', 0 };
    const first = SysAllocStringLen(@intFromPtr(&input), 2);
    try std.testing.expect(first != 0);
    SysFreeString(first);
    const second = SysAllocStringLen(@intFromPtr(&input), 2);
    try std.testing.expectEqual(first, second);
    SysFreeString(second);
}

test "SysAllocStringByteLen keeps an odd byte length and terminates the string" {
    const bstr = SysAllocStringByteLen(@intFromPtr("abc"), 3);
    try std.testing.expect(bstr != 0);
    defer SysFreeString(bstr);
    try std.testing.expectEqual(@as(u32, 3), SysStringByteLen(bstr));
    try std.testing.expectEqual(@as(u32, 1), SysStringLen(bstr));
    try std.testing.expectEqualStrings("abc\x00\x00\x00", @as([*]const u8, @ptrFromInt(bstr))[0..6]);
}
