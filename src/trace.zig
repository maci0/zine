//! API-call tracing (`trace.print`) and guest-memory peek helpers.
//!
//! `print` is the hot path every Win32 stub traces through: it formats into
//! a shared static buffer under a mutex (never stack, never TLS — it runs
//! inside the compat-mode SIGSEGV dispatch on the guest stack) and emits at
//! log.trace level. `c_span`/`addr` translate guest addresses for display
//! only; stubs doing real work use the typed host-pointer path in
//! `loader/env.zig`, not this module.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig");
const runtime = @import("runtime.zig");
const x86_memory = @import("x86/memory.zig");

/// Enables globally visible trace messages.
pub var enable_tracing: bool = false;
/// Enables printing every x86 instruction as it is executed (very verbose).
/// Instruction lines go through `print`, so this flag alone emits nothing:
/// setting it without `enable_tracing` is a silent no-op. Entry points that
/// honor `--trace-insn`/`ZINE_TRACE_INSN` set both flags together.
pub var enable_instructions: bool = false;

var trace_buf: [16384]u8 = undefined;
/// Serializes `trace_buf`: every guest thread traces through `print`, and
/// formatting into the shared buffer then emitting it without a lock let one
/// thread's record overwrite (or tear) another's between the format and the
/// emit. The lock is held across the emit (lock order: trace, then log's
/// emit mutex — log never traces back), so the record stays intact; a
/// thread-local would dodge the lock but faults when FS points at the guest
/// TEB inside the compat dispatch handler.
var trace_mutex: runtime.Mutex = .{};

/// Emits a trace-level message if tracing is enabled.
pub fn print(comptime fmt: []const u8, args: anytype) void {
    if (!enable_tracing) return;
    // Format into the shared buffer to strip trailing newlines before
    // emitting through log (which appends its own). Static, not stack:
    // this runs inside the compat-mode signal dispatch on the guest stack.
    trace_mutex.lock();
    defer trace_mutex.unlock();
    var w: std.Io.Writer = .fixed(&trace_buf);
    const overflowed = if (w.print(fmt, args)) false else |_| true;
    emitRecord(&w, overflowed);
}

/// The part of `print` that does not depend on the format, out of line so it
/// is compiled once instead of per traced call. The caller holds `trace_mutex`.
noinline fn emitRecord(w: *std.Io.Writer, overflowed: bool) void {
    const trimmed = std.mem.trimEnd(u8, w.buffered(), "\n");
    if (overflowed) {
        // A record that overflows the buffer keeps the prefix that fit and
        // names the claimed length, instead of vanishing behind a bare
        // "TOO SMALL" line that says neither what was lost nor how much:
        // a guest string longer than the buffer is exactly the record an
        // operator tracing a failing call needs.
        // `w.end` is the claimed length: the fixed writer counts every
        // byte it was asked to write, beyond the buffer it holds.
        log.emit(.trace, "{s} …[truncated: record is {d} bytes, buffer holds {d}]", .{
            trimmed, w.end, trace_buf.len,
        });
        return;
    }
    log.emit(.trace, "{s}", .{trimmed});
}

/// Records that a response file was read, and how much of it was read, without
/// recording what it holds. A response file carries whatever the caller's
/// toolchain put in it, usually absolute paths naming the local account, and
/// the arguments it expands are traced on their own.
pub fn responseFile(path: []const u8, bytes: usize) void {
    print("RESPONSE FILE: '{s}' ({d} bytes)\n", .{ path, bytes });
}

/// Returns a slice of the guest memory containing a null-terminated C string.
/// Scans up to 64KB for the null terminator — sufficient for any Win32 string
/// (MAX_PATH=260, longest realistic strings are well under 64KB).
pub fn c_span(ptr: usize) []const u8 {
    if (ptr < 0x10000) return ""; // NULL or near-NULL pointer guard
    const p = @as([*]const u8, @ptrFromInt(addr(ptr)));
    return boundedSpan(u8, p, 65536);
}

/// Returns a slice of HOST memory containing a null-terminated C string.
/// Unlike c_span, the pointer is NOT translated through GuestMemory — use
/// this for host-allocated buffers such as the global_argv/global_envp
/// string entries, which on WASM live in linear memory but must not be
/// re-mapped through the guest VA range.
pub fn host_c_span(ptr: usize) []const u8 {
    if (ptr == 0) return "";
    const p = @as([*]const u8, @ptrFromInt(ptr));
    return boundedSpan(u8, p, 65536);
}

/// Returns a slice of the guest memory containing a null-terminated UTF-16 C string.
pub fn c_span_w(ptr: usize) []const u16 {
    if (ptr < 0x10000) return &[_]u16{};
    const p = @as([*]const u16, @ptrFromInt(addr(ptr)));
    // 32768 wide units = 64 KiB, the same byte ceiling as c_span: the
    // previous 65536-element slice named a 128 KiB window.
    return boundedSpan(u16, p, 32768);
}

/// The elements of `p` before the first zero, at most `max`. Reads no page past
/// the one holding the zero: a string may end where the guest's mapping does,
/// and a vector load across that end faults.
fn boundedSpan(comptime T: type, p: [*]const T, max: usize) []const T {
    const page_size = 4096;
    var start: usize = 0;
    var end = (page_size - @intFromPtr(p) % page_size) / @sizeOf(T);
    while (start < max) {
        end = @min(end, max);
        if (std.mem.findScalarPos(T, p[0..end], start, 0)) |len| return p[0..len];
        start = end;
        end += page_size / @sizeOf(T);
    }
    return p[0..max];
}

test "guest strings may end at the last byte of a mapping" {
    const platform = @import("platform.zig");
    if (comptime !platform.is_native or builtin.os.tag != .linux) return error.SkipZigTest;
    const pages = try platform.mmap(null, 3 * 4096, false, -1, 0, false, false);
    defer platform.munmap(pages);
    try std.testing.expectEqual(0, std.os.linux.mprotect(pages.ptr + 2 * 4096, 4096, .{}));
    const mapped = pages[0 .. 2 * 4096];
    for ([_]usize{ 0, 1, 2, 15, 31, 33, 63, 4095, 5000 }) |len| {
        @memset(mapped, 'x');
        mapped[mapped.len - 1] = 0;
        try std.testing.expectEqual(len, c_span(@intFromPtr(mapped.ptr) + mapped.len - 1 - len).len);
        try std.testing.expectEqual(len, host_c_span(@intFromPtr(mapped.ptr) + mapped.len - 1 - len).len);
        if (len > 4000) continue;
        mapped[mapped.len - 2] = 0;
        try std.testing.expectEqual(len, c_span_w(@intFromPtr(mapped.ptr) + mapped.len - 2 * (len + 1)).len);
    }
}

/// Translate a guest virtual address to a host address.
/// On native x86, this is a no-op (guest addresses ARE host addresses).
/// On WASM, translates through the GuestMemory buffer.
pub fn addr(guest_addr: usize) usize {
    // `builtin` target check, not platform.is_native: this low-level bridge
    // is itself imported by platform backends (via compat_thunks), so
    // importing platform.zig here would close a cycle. The two predicates
    // agree: is_native is false exactly on WASM targets.
    if (comptime builtin.target.cpu.arch.isWasm()) {
        return x86_memory.guestToHost(guest_addr);
    }
    return guest_addr;
}

/// Store one guest pointer-sized value through a guest out-pointer slot:
/// 4 bytes at the translated address, truncated. A Win32 guest slot is
/// always 4 bytes, whatever the host word size: writing `usize` (8 bytes
/// on x86_64/wasm64) zeroed or filled the neighbouring slot too, and
/// writing at the raw guest VA missed the buffer entirely on WASM.
pub fn writeGuestPtr(slot_guest_addr: usize, value: usize) void {
    @as(*align(1) u32, @ptrFromInt(addr(slot_guest_addr))).* = @truncate(value);
}

test "writeGuestPtr stores 4 bytes and leaves the neighbouring slot" {
    var pair: [2]u32 = .{ 0xDEADBEEF, 0x11223344 };
    writeGuestPtr(@intFromPtr(&pair[0]), @as(usize, 0xDDCCBBAA) | (@as(usize, 0xEE) << 32));
    try std.testing.expectEqual(@as(u32, 0xDDCCBBAA), pair[0]);
    try std.testing.expectEqual(@as(u32, 0x11223344), pair[1]);
}
