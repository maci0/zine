const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const msvcrt = @import("state.zig");
const text_utils = @import("../../text_utils.zig");
const builtin = @import("builtin");

const ansi = @import("../../ansi.zig");
const io = @import("io.zig");
const shared = @import("../shared.zig");
const path_utils = @import("../../path_utils.zig");
const platform = @import("../../platform.zig");

// --- Guest-accessible MSVCRT globals (WASM) ---
// On WASM, the x86 interpreter can only read guest memory. The `__p_xxx`
// stubs return pointers to globals, which must be guest virtual addresses.
// We allocate a small block in guest memory and mirror the globals there.
const guest_globals_size: u32 = 2048 + 64;

// Offsets within the guest globals block
pub const g_argc: u32 = 0; // i32
pub const g_argv: u32 = 4; // u32 (pointer to argv array)
pub const g_envp: u32 = 8; // u32 (pointer to envp array)
pub const g_fmode: u32 = 12; // u32
pub const g_commode: u32 = 16; // u16 padded to u32
pub const g_initenv: u32 = 20; // u32
pub const g_pgmptr: u32 = 24; // u32
pub const g_acmdln: u32 = 28; // u32 (pointer to acmdln string)
// Static return value slots that x86 code dereferences
pub const g_errno: u32 = 32; // i32
pub const g_doserrno: u32 = 36; // u32
pub const g_setlocale: u32 = 40; // 2 bytes ("C\0") padded
pub const g_timezone: u32 = 44; // i32
pub const g_daylight: u32 = 48; // i32
pub const g_tzname: u32 = 52; // [2]u32
pub const g_adjust_fdiv: u32 = 60; // i32
pub const g_mb_cur_max: u32 = 64; // i32
pub const g_nhandle: u32 = 68; // i32
pub const g_pctype_ptr: u32 = 72; // u32
pub const g_mbctype_ptr: u32 = 76; // u32
pub const g_wcmdln: u32 = 80; // u32 (pointer to wcmdln string)

pub const g_pctype_array: u32 = 84; // 257 * 2 = 514 bytes
pub const g_mbctype_array: u32 = 600; // 257 bytes
pub const g_wargv: u32 = 860; // u32 (pointer to wide argv array)
pub const g_wenvp: u32 = 864; // u32 (pointer to wide envp array)
pub const g_lconv: u32 = 868; // struct lconv, then its strings
/// Strings whose length is only known at startup fill the rest of the block.
const g_strings: u32 = g_lconv + @sizeOf(Lconv) + lconv_strings.len;

/// The 32-bit guest's `struct lconv`: ten string pointers and eight chars.
/// CHAR_MAX in a char marks a value the "C" locale does not define.
pub const Lconv = extern struct {
    decimal_point: u32,
    undefined_strings: [9]u32,
    undefined_chars: [8]u8 = @splat(127),

    /// The "C" locale, with `lconv_strings` stored at guest address `strings`.
    pub fn init(strings: u32) Lconv {
        return .{ .decimal_point = strings, .undefined_strings = @splat(strings + 1) };
    }
};
/// "." and the empty string that follows its terminator.
pub const lconv_strings = ".\x00\x00".*;

pub var guest_globals_addr: u32 = 0; // guest virtual address of globals block

/// Units of `hostText` as UTF-16. The host hands arguments and environment
/// over as UTF-8; bytes that are not valid UTF-8 are read as CP1252.
fn wideLen(text: []const u8) usize {
    return if (std.unicode.utf8ValidateSlice(text)) text_utils.utf16Len(text) else text.len;
}

/// Stores host text as terminated UTF-16 at the start of `out`; false when it
/// does not fit.
fn widen(out: []u8, text: []const u8) bool {
    const len = wideLen(text);
    if (len >= out.len / @sizeOf(u16)) return false;
    const wide: [*]align(1) u16 = @ptrCast(out.ptr);
    if (len == text.len) {
        // ASCII, or CP1252 by the rule above.
        for (text, 0..) |b, i| wide[i] = @intCast(ansi.byteToCodepoint(b));
    } else {
        var n: usize = 0;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp < 0x10000) {
                wide[n] = @intCast(cp);
                n += 1;
            } else {
                const v = cp - 0x10000;
                wide[n] = @intCast(0xD800 + (v >> 10));
                wide[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
                n += 2;
            }
        }
    }
    wide[len] = 0;
    return true;
}

/// The preceding byte strings may end at an odd offset. Align the guest
/// wchar_t array before checking that the string and terminator fit.
fn copyWideCommandLine(block: []u8, cursor: u32, cmdline: usize) u32 {
    if (cmdline == 0) return 0;
    const dest = std.mem.alignForward(u32, cursor, @alignOf(u16));
    const narrow = std.mem.span(@as([*:0]const u8, @ptrFromInt(cmdline)));
    if (dest > block.len or !widen(block[dest..], narrow)) return 0;
    return dest;
}

pub fn ensureGuestGlobals() u32 {
    if (guest_globals_addr != 0) return guest_globals_addr;
    if (x86_memory.guest_memory) |gmem| {
        const addr = gmem.guestAlloc(guest_globals_size);
        if (addr == 0) return 0;
        guest_globals_addr = addr;

        const block = gmem.base[addr - gmem.base_addr ..][0..guest_globals_size];
        fillGuestGlobals(block.ptr, addr);
        // argv/envp will be filled by ensureGuestArgs → getmainargs
        gmem.write32(addr + g_argv, guest_argv_addr);
        gmem.write32(addr + g_envp, guest_envp_addr);
        gmem.write32(addr + g_pgmptr, 0); // null
        // _tzname[0..1] point at copies of the host strings in the tail of
        // the block that holds _pctype/_mbctype (from g_strings), the
        // same bytes initGuestIob's guestAlloc mirrors for the _iob buffers.
        // Fall back to null only when no slot fits — the two defaults are
        // 5 bytes each, so the first slot always has room in practice.
        const tzname_slot: u32 = g_strings;
        if (msvcrt.msvcrt_tzname[0]) |tz0| {
            if (msvcrt.msvcrt_tzname[1]) |tz1| {
                const s0 = std.mem.span(@as([*:0]const u8, @ptrCast(tz0)));
                const s1 = std.mem.span(@as([*:0]const u8, @ptrCast(tz1)));
                if (tzname_slot + s0.len + 1 + s1.len + 1 <= guest_globals_size) {
                    const base = addr - gmem.base_addr;
                    @memcpy(gmem.base[base + tzname_slot ..][0..s0.len], s0);
                    gmem.base[base + tzname_slot + s0.len] = 0;
                    @memcpy(gmem.base[base + tzname_slot + s0.len + 1 ..][0..s1.len], s1);
                    gmem.base[base + tzname_slot + s0.len + 1 + s1.len] = 0;
                    gmem.write32(addr + g_tzname, addr + tzname_slot);
                    gmem.write32(addr + g_tzname + 4, addr + tzname_slot + @as(u32, @intCast(s0.len)) + 1);
                }
            }
        }

        return addr;
    }
    // On x86_64 compat mode, __p_xxx stubs return pointers that 32-bit guest
    // code dereferences. Host globals are above 4GB, so allocate a low-4GB
    // block via platform.mmap (MAP_32BIT) and mirror the globals there.
    if (comptime platform.is_x86_64) {
        // Allocate a large low-4GB block for globals + copied strings
        const block_size: usize = 64 * 1024; // 64KB for globals + string copies
        const mem = platform.mmap(null, block_size, false, -1, 0, false, false) catch return 0;
        const addr: u32 = @intCast(@intFromPtr(mem.ptr));
        guest_globals_addr = addr;
        const ptr = mem.ptr;
        // String copy area starts after the globals header (256 bytes)
        var str_cursor: u32 = guest_globals_size;

        // Helper to copy a NUL-terminated string into the low-4GB block
        const copyStr = struct {
            fn f(base: [*]u8, cursor: *u32, src: usize, limit: u32) u32 {
                if (src == 0 or cursor.* >= limit) return 0;
                const s = @as([*]const u8, @ptrFromInt(src));
                var len: u32 = 0;
                while (len < limit - cursor.* - 1 and s[len] != 0) : (len += 1) {}
                const dest = cursor.*;
                @memcpy(base[dest .. dest + len], s[0..len]);
                base[dest + len] = 0;
                cursor.* += len + 1;
                return dest;
            }
        }.f;

        const limit: u32 = @intCast(block_size);
        const pgmptr_off = copyStr(ptr, &str_cursor, @intFromPtr(msvcrt.msvcrt_pgmptr), limit);
        const acmdln_off = copyStr(ptr, &str_cursor, msvcrt.msvcrt_acmdln, limit);
        // Host defaults are "UTC\0" — see state.zig.
        const tzname0_off = copyStr(ptr, &str_cursor, @intFromPtr(msvcrt.msvcrt_tzname[0]), limit);
        const tzname1_off = copyStr(ptr, &str_cursor, @intFromPtr(msvcrt.msvcrt_tzname[1]), limit);

        fillGuestGlobals(ptr, addr);
        // argv/envp: these are arrays of pointers. The pointers themselves
        // may be in low 4GB (from arena+mmap), just truncate for now.
        writeU32(ptr, g_argv, @truncate(@intFromPtr(msvcrt.global_argv)));
        writeU32(ptr, g_envp, @truncate(@intFromPtr(msvcrt.global_envp)));
        // pgmptr: pointer TO the string, stored as addr + pgmptr_off
        writeU32(ptr, g_pgmptr, if (pgmptr_off != 0) addr + pgmptr_off else 0);
        writeU32(ptr, g_acmdln, if (acmdln_off != 0) addr + acmdln_off else 0);
        // _wcmdln: widened copy of _acmdln, mirroring GetCommandLineW.
        const wcmdln_off = copyWideCommandLine(mem, str_cursor, msvcrt.msvcrt_acmdln);
        writeU32(ptr, g_wcmdln, if (wcmdln_off != 0) addr + wcmdln_off else 0);

        writeU32(ptr, g_tzname, if (tzname0_off != 0) addr + tzname0_off else 0);
        writeU32(ptr, g_tzname + 4, if (tzname1_off != 0) addr + tzname1_off else 0);

        return addr;
    }
    return 0;
}

/// Mirrors the globals both backends store alike into the block at host
/// address `ptr`, which the guest sees at `addr`.
fn fillGuestGlobals(ptr: [*]u8, addr: u32) void {
    writeU32(ptr, g_argc, @bitCast(msvcrt.global_argc));
    writeU32(ptr, g_fmode, msvcrt.msvcrt_fmode);
    writeU32(ptr, g_commode, msvcrt.msvcrt_commode);
    writeU32(ptr, g_initenv, 0);
    // Static return value slots
    writeU32(ptr, g_errno, 0);
    writeU32(ptr, g_doserrno, 0);
    ptr[g_setlocale] = 'C';
    ptr[g_setlocale + 1] = 0;
    writeU32(ptr, g_timezone, @bitCast(msvcrt.msvcrt_timezone));
    writeU32(ptr, g_daylight, @bitCast(msvcrt.msvcrt_daylight));
    writeU32(ptr, g_adjust_fdiv, @bitCast(msvcrt.msvcrt_adjust_fdiv));
    writeU32(ptr, g_mb_cur_max, @bitCast(msvcrt.msvcrt_mb_cur_max));
    writeU32(ptr, g_nhandle, @bitCast(io.nhandle));
    writeU32(ptr, g_pctype_ptr, addr + g_pctype_array + 2); // points to [1]
    writeU32(ptr, g_mbctype_ptr, addr + g_mbctype_array + 1); // points to [1]
    @memcpy(ptr[g_pctype_array..][0..514], std.mem.sliceAsBytes(&msvcrt.msvcrt_pctype));
    @memcpy(ptr[g_mbctype_array..][0..257], &msvcrt.msvcrt_mbctype);
    // argv/envp in wide form are built when first asked for.
    writeU32(ptr, g_wargv, 0);
    writeU32(ptr, g_wenvp, 0);
    const lconv: Lconv = .init(addr + g_lconv + @sizeOf(Lconv));
    @memcpy(ptr[g_lconv..][0..@sizeOf(Lconv)], std.mem.asBytes(&lconv));
    @memcpy(ptr[g_lconv + @sizeOf(Lconv) ..][0..lconv_strings.len], &lconv_strings);
}

fn writeU32(base: [*]u8, offset: u32, value: u32) void {
    @as(*align(1) u32, @ptrCast(base + offset)).* = value;
}

/// Stores the command line behind `_acmdln` and `_wcmdln`. Both exports are
/// registered before the command line exists, so without this a guest whose
/// WinMain startup parses them sees an empty one.
pub fn publishCommandLine() void {
    if (command_line_published or msvcrt.msvcrt_acmdln == 0) return;
    var block = ArgBlock.init(null, 16 * 1024) orelse return;
    const text = std.mem.span(@as([*:0]const u8, @ptrFromInt(msvcrt.msvcrt_acmdln)));
    const narrow = block.putStr(u8, text) orelse return;
    const wide = block.putStr(u16, text) orelse return;
    if (x86_memory.guest_memory) |gmem| {
        for (command_line_exports, [_]u32{ narrow, wide }) |slot, line| {
            if (slot != 0) gmem.write32(slot, line);
        }
    } else if (guest_globals_addr != 0) {
        const globals: [*]u8 = @ptrFromInt(guest_globals_addr);
        writeU32(globals, g_acmdln, narrow);
        writeU32(globals, g_wcmdln, wide);
    } else {
        // Native x86 reads the host variables, and `_acmdln` is set already.
        msvcrt.msvcrt_wcmdln = wide;
    }
    command_line_published = true;
}

/// Guest addresses of `_acmdln` and `_wcmdln` once relocation has copied both
/// exports into guest memory, where writes to the host variables do not reach.
pub var command_line_exports: [2]u32 = .{ 0, 0 };

/// Finds the copies `publishCommandLine` fills. Call after
/// `Environment.relocateDataExports`.
pub fn locateCommandLineExports(environment: anytype) void {
    for (&command_line_exports, [_][]const u8{ "_acmdln", "_wcmdln" }) |*slot, name| {
        slot.* = if (environment.resolveExport("MSVCRT.dll", name)) |exp| @intCast(exp.addr) else 0;
    }
}

/// Update guest globals after argv/envp are built
/// Implementation status: Partially implemented
pub fn updateGuestGlobals() void {
    publishCommandLine();
    if (guest_globals_addr == 0) return;
    if (x86_memory.guest_memory) |gmem| {
        gmem.write32(guest_globals_addr + g_argc, @bitCast(msvcrt.global_argc));
        gmem.write32(guest_globals_addr + g_argv, guest_argv_addr);
        gmem.write32(guest_globals_addr + g_envp, guest_envp_addr);
        gmem.write32(guest_globals_addr + g_pgmptr, guest_pgmptr_addr);
    } else if (comptime platform.is_x86_64) {
        const ptr = @as([*]u8, @ptrFromInt(guest_globals_addr));
        writeU32(ptr, g_argc, @bitCast(msvcrt.global_argc));
        writeU32(ptr, g_argv, guest_argv_addr);
        writeU32(ptr, g_envp, guest_envp_addr);
        writeU32(ptr, g_pgmptr, guest_pgmptr_addr);
    }
}

/// Guest address of one mirrored global, or null when the guest reads the
/// host variable directly (native x86).
pub fn guestGlobal(offset: u32) ?usize {
    const g = ensureGuestGlobals();
    return if (g != 0) g + offset else null;
}

/// Implementation status: Partially implemented
pub fn p_argc() callconv(.c) usize {
    return guestGlobal(g_argc) orelse @intFromPtr(&msvcrt.global_argc);
}

/// Implementation status: Partially implemented
pub fn p_argv() callconv(.c) usize {
    const g = ensureGuestGlobals();
    if (g != 0) {
        // Guest args must be built first.
        ensureGuestArgs();
        updateGuestGlobals();
        return g + g_argv;
    }
    return @intFromPtr(&msvcrt.global_argv);
}

/// Implementation status: Partially implemented
pub fn p_environ() callconv(.c) usize {
    const g = ensureGuestGlobals();
    if (g != 0) {
        ensureGuestArgs();
        updateGuestGlobals();
        return g + g_envp;
    }
    const static_p = struct {
        var p: [*]const ?[*:0]const u8 = undefined;
    };
    static_p.p = msvcrt.global_envp;
    return @intFromPtr(&static_p.p);
}

/// Implementation status: Partially implemented
pub fn p_wargv() callconv(.c) usize {
    return wideArgsPointer(g_wargv, &guest_wargv_addr);
}

/// Implementation status: Partially implemented
pub fn p_wenviron() callconv(.c) usize {
    return wideArgsPointer(g_wenvp, &guest_wenvp_addr);
}

/// Guest address of a variable holding `array.*`: its mirror at `offset`, or
/// on native x86 the host variable itself.
fn wideArgsPointer(offset: u32, array: *u32) usize {
    ensureWideGuestArgs();
    const slot = guestGlobal(offset) orelse return @intFromPtr(array);
    @as(*align(1) u32, @ptrFromInt(trace.addr(slot))).* = array.*;
    return slot;
}

// Guest-accessible buffer for interpreter mode argv/envp data.
// Allocated once at low address via platform.mmap so x86 guest code
// can read the 32-bit pointers.  Lazily initialized.
var guest_args_buf: ?[]u8 = null;
pub var guest_argv_addr: u32 = 0;
pub var guest_envp_addr: u32 = 0;
pub var guest_pgmptr_addr: u32 = 0;
var guest_wargv_addr: u32 = 0;
var guest_wenvp_addr: u32 = 0;
var command_line_published = false;

/// Reset cached guest argv/envp state. Called by the WASM spawn handler
/// so the child PE's CRT rebuilds argv from the new global_argv.
pub fn resetGuestArgs() void {
    guest_args_buf = null;
    guest_argv_addr = 0;
    guest_envp_addr = 0;
    guest_pgmptr_addr = 0;
    guest_wargv_addr = 0;
    guest_wenvp_addr = 0;
    guest_globals_addr = 0;
    command_line_published = false;
}
const guest_args_base: u32 = 0x04000000;

/// Upper bounds on the entries copied into the guest argv/envp block. The
/// block is a fixed 256 KB, so both the pointer tables and the strings they
/// point at have to stop somewhere the block cannot overrun.
const MAX_GUEST_ARGV: usize = 128;
const MAX_GUEST_ENVP: usize = 4096;

/// A guest-visible block filled front to back with strings and pointer arrays.
const ArgBlock = struct {
    buf: []u8,
    base: u32,
    pos: usize = 0,

    /// `hint` is where a native host maps the block. On WASM it comes from
    /// the guest heap, so that its addresses lie inside guest memory.
    fn init(hint: ?[*]align(std.heap.page_size_min) u8, size: usize) ?ArgBlock {
        if (x86_memory.guest_memory) |gmem| {
            const addr = gmem.guestAlloc(@intCast(size));
            if (addr == 0) return null;
            return .{ .buf = gmem.base[addr - gmem.base_addr ..][0..size], .base = addr };
        }
        const buf = platform.mmap(hint, size, false, -1, 0, false, false) catch return null;
        return .{ .buf = buf, .base = @truncate(@intFromPtr(buf.ptr)) };
    }

    /// Copies a string in, as UTF-16 when `Unit` is u16, and returns its guest
    /// address. Null when the block is full: the strings come from the host
    /// environment and the command line, so their total size is not bounded by
    /// anything this module controls, and writing past the block would
    /// corrupt whatever the guest heap placed after it.
    fn putStr(self: *ArgBlock, comptime Unit: type, src: []const u8) ?u32 {
        const units = if (Unit == u16) wideLen(src) else src.len;
        const end = std.mem.alignForward(usize, self.pos + (units + 1) * @sizeOf(Unit), 4);
        if (end > self.buf.len) return null;
        const addr = self.here();
        const out = self.buf[self.pos..end];
        if (Unit == u16) {
            std.debug.assert(widen(out, src));
        } else {
            @memcpy(out[0..src.len], src);
            out[src.len] = 0;
        }
        self.pos = end;
        return addr;
    }

    /// Appends a null-terminated array of guest pointers, as much of it as
    /// fits, and returns its guest address.
    fn putPtrs(self: *ArgBlock, values: []const u32) u32 {
        const addr = self.here();
        for (0..values.len + 1) |i| {
            if (self.pos + 4 > self.buf.len) break;
            const value = if (i < values.len) values[i] else 0;
            std.mem.writeInt(u32, self.buf[self.pos..][0..4], value, .little);
            self.pos += 4;
        }
        return addr;
    }

    fn here(self: *const ArgBlock) u32 {
        return self.base +% @as(u32, @intCast(self.pos));
    }

    /// Copies argv and the guest-visible environment and returns the guest
    /// addresses of their pointer arrays.
    fn putArgs(self: *ArgBlock, comptime Unit: type) struct { argv: u32, envp: u32 } {
        // 1) Copy argv strings, record 32-bit addresses
        const argc_val: usize = @intCast(msvcrt.global_argc);
        var argv_addrs: [MAX_GUEST_ARGV]u32 = undefined;
        var argv_count: usize = 0;
        for (0..@min(argc_val, MAX_GUEST_ARGV)) |i| {
            const arg_ptr = msvcrt.global_argv[i] orelse continue;
            argv_addrs[argv_count] = self.putStr(Unit, std.mem.span(arg_ptr)) orelse {
                // Stop at the first one that does not fit: a later string would
                // only be reachable through a hole in the argv array.
                log.err("MSVCRT: guest argv block holds {d} of {d} arguments", .{ argv_count, argc_val });
                break;
            };
            argv_count += 1;
        }

        // 2) Build argv array of u32 pointers, null-terminated
        const argv = self.putPtrs(argv_addrs[0..argv_count]);

        // 3) Copy envp strings and build envp array. Operator ZINE_* entries
        // configure the emulator, not the guest: getenv already refuses the
        // inherited copy, so the block the guest actually enumerates (and the
        // CRT hands to main) must skip them too.
        var envp_addrs: [MAX_GUEST_ENVP]u32 = undefined;
        var envp_count: usize = 0;
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            if (envp_count >= MAX_GUEST_ENVP) break;
            const src = std.mem.span(env_ptr);
            if (msvcrt.guestEnvEntryHidden(src)) continue;
            envp_addrs[envp_count] = self.putStr(Unit, src) orelse {
                // A truncated environment ends where the block ends; the
                // array below is null-terminated, so the guest reads a shorter
                // environment rather than a hole.
                log.err("MSVCRT: guest argv block is full, environment truncated after {d} entries", .{envp_count});
                break;
            };
            envp_count += 1;
        }
        return .{ .argv = argv, .envp = self.putPtrs(envp_addrs[0..envp_count]) };
    }
};

pub fn ensureGuestArgs() void {
    if (guest_args_buf != null) return;
    var block = ArgBlock.init(@ptrFromInt(guest_args_base), 256 * 1024) orelse return;
    guest_args_buf = block.buf;
    const args = block.putArgs(u8);
    guest_argv_addr = args.argv;
    guest_envp_addr = args.envp;
    // argv[0], or the array's null terminator
    guest_pgmptr_addr = std.mem.readInt(u32, block.buf[args.argv - block.base ..][0..4], .little);
    if (trace.enable_tracing) trace.print("MSVCRT: built guest args at 0x{X} ({d} bytes)\n", .{ block.base, block.pos });
}

/// The UTF-16 twins of the arrays above, for the CRTs that start in wmain.
fn ensureWideGuestArgs() void {
    if (guest_wargv_addr != 0) return;
    var block = ArgBlock.init(null, 512 * 1024) orelse return;
    const args = block.putArgs(u16);
    guest_wargv_addr = args.argv;
    guest_wenvp_addr = args.envp;
    if (trace.enable_tracing) trace.print("MSVCRT: built wide guest args at 0x{X} ({d} bytes)\n", .{ block.base, block.pos });
}

/// Implementation status: Partially implemented
pub fn getmainargs(
    argc_ptr: usize,
    argv_ptr: usize,
    envp_ptr: usize,
    dowildcard: i32,
    startinfo: usize,
) callconv(.c) i32 {
    _ = dowildcard;
    _ = startinfo;

    // Build guest-accessible argv/envp (rebuilds after resetGuestArgs)
    ensureGuestArgs();
    // Write argc (4 bytes — same width on both 32/64-bit)
    if (argc_ptr != 0) {
        @as(*i32, @ptrFromInt(trace.addr(argc_ptr))).* = msvcrt.global_argc;
    }

    // Write argv/envp as 32-bit pointers into guest memory
    if (argv_ptr != 0) {
        @as(*u32, @ptrFromInt(trace.addr(argv_ptr))).* = guest_argv_addr;
    }
    if (envp_ptr != 0) {
        @as(*u32, @ptrFromInt(trace.addr(envp_ptr))).* = guest_envp_addr;
    }

    updateGuestGlobals();

    if (trace.enable_tracing) {
        trace.print("MSVCRT: __getmainargs argc={d} argv=0x{X} envp=0x{X}\n", .{
            msvcrt.global_argc, guest_argv_addr, guest_envp_addr,
        });
        const argc_val: usize = @intCast(msvcrt.global_argc);
        for (0..argc_val) |i| {
            if (msvcrt.global_argv[i]) |arg| {
                trace.print("  argv[{d}] = '{s}'\n", .{ i, std.mem.span(arg) });
            }
        }
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn exit(status: i32) callconv(.c) void {
    if (trace.enable_tracing) trace.print("MSVCRT: exit({d}) called from 0x{X}\n", .{ status, @returnAddress() });
    // Outcome record, as in ExitProcess: visible without the trace gate.
    log.info("guest exited: exit({d})", .{status});
    @import("../../profiler.zig").dump();
    // In child-process mode, store exit code and halt the child CPU.
    // exit() returns to the thunk handler → interpreter step() → run() loop
    // which checks cpu.halted and breaks.
    if (shared.child_exit_code) |ptr| {
        ptr.* = status;
        if (shared.child_cpu) |cpu| {
            cpu.halted = true;
        }
        return;
    }
    @import("../kernel32/process.zig").reapAllChildrenOnExit();
    platform.exitProcess(@intCast(@as(u32, @bitCast(status)) & 0xFF));
}

/// _beginthreadex: MSVC CRT thread creation (wraps CreateThread)
/// Implementation status: Partially implemented
pub fn beginthreadex(
    security: usize,
    stack_size: u32,
    start_address: usize,
    arglist: usize,
    initflag: u32,
    thrdaddr: usize,
) callconv(.c) usize {
    _ = security;
    _ = initflag;
    if (trace.enable_tracing) trace.print("MSVCRT: _beginthreadex(start={x}, arg={x})\n", .{ start_address, arglist });

    // CreateThread via the shared.zig slot kernel32.zig publishes at
    // registration, not by importing kernel32/process.zig from this stub.
    const create_thread = shared.create_thread_handler orelse return 0;
    return create_thread(stack_size, start_address, arglist, 0, thrdaddr);
}

/// Splits `cmdline` into arguments by the VC6 CRT's `parse_cmdline` rules and
/// appends them to `args`. Windows `_spawnvp` joins argv with single spaces and
/// the child's CRT splits that line again, so quotes inside an argument (LINK's
/// `@".\t_1.tmp"`) are consumed rather than delivered.
///
/// Rules: space or tab outside quotes ends an argument. 2n backslashes before a
/// `"` give n backslashes and a quote toggle; 2n+1 give n backslashes and a
/// literal `"`. Inside quotes, `""` gives a literal `"` and ends the quoted span.
/// Other backslashes are literal.
pub fn appendCrtArgs(alloc: std.mem.Allocator, args: *std.ArrayList([]const u8), cmdline: []const u8) error{OutOfMemory}!void {
    var i: usize = 0;
    while (true) {
        while (i < cmdline.len and (cmdline[i] == ' ' or cmdline[i] == '\t')) i += 1;
        if (i == cmdline.len) return;

        var arg: std.ArrayList(u8) = .empty;
        var in_quote = false;
        while (i < cmdline.len) {
            const c = cmdline[i];
            if (!in_quote and (c == ' ' or c == '\t')) break;
            if (c == '\\') {
                const start = i;
                while (i < cmdline.len and cmdline[i] == '\\') i += 1;
                const slashes = i - start;
                if (i < cmdline.len and cmdline[i] == '"') {
                    try arg.appendNTimes(alloc, '\\', slashes / 2);
                    if (slashes % 2 == 1) {
                        try arg.append(alloc, '"');
                        i += 1;
                    }
                } else {
                    try arg.appendNTimes(alloc, '\\', slashes);
                }
                continue;
            }
            if (c == '"') {
                if (in_quote and i + 1 < cmdline.len and cmdline[i + 1] == '"') {
                    try arg.append(alloc, '"');
                    i += 1;
                }
                in_quote = !in_quote;
                i += 1;
                continue;
            }
            try arg.append(alloc, c);
            i += 1;
        }
        try args.append(alloc, try arg.toOwnedSlice(alloc));
    }
}

/// Join a bare command name onto the directory of a guest argv[0].
/// dirname on the host path API only splits on '/', so a guest path
/// with backslash separators must be folded first or the sibling lookup
/// silently misses and falls back to PATH. Null when argv[0] has no
/// directory component; the joined path keeps guest spelling for
/// toHostPath to translate (arena-owned by the caller).
fn siblingJoin(alloc: std.mem.Allocator, exe_path: []const u8, cmdname: []const u8) ?[]u8 {
    const clean = alloc.dupe(u8, exe_path) catch return null;
    std.mem.replaceScalar(u8, clean, '\\', '/');
    const dir = std.fs.path.dirname(clean) orelse return null;
    return std.fs.path.join(alloc, &.{ dir, cmdname }) catch null;
}

/// Implementation status: Partially implemented
pub fn spawnvp(mode: i32, cmdname_ptr: usize, argv_ptr: usize) callconv(.c) i32 {
    if (comptime !platform.is_native) {
        // WASM mode: use the spawn handler to load and run the child PE in-process
        if (shared.spawn_handler) |handler| {
            if (cmdname_ptr == 0) return -1;
            const cmdname = trace.c_span(cmdname_ptr);
            if (trace.enable_tracing) trace.print("MSVCRT: _spawnvp(mode={d}, cmd='{s}') [WASM in-process]\n", .{ mode, cmdname });
            return handler(cmdname, argv_ptr);
        }
        _ = .{ mode, cmdname_ptr, argv_ptr };
        if (trace.enable_tracing) trace.print("MSVCRT: _spawnvp not supported on this platform\n", .{});
        return -1;
    }
    // Every string below is built for the child's argv/envp and dies with the
    // call: the slices are re-sliced (quote and drive-letter stripping), so a
    // per-string free cannot name the right pointer. One arena releases them
    // together once the child has been reaped, instead of leaking a page per
    // spawn for the life of the emulator.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(alloc);

    if (cmdname_ptr == 0) return -1;
    const cmdname = trace.c_span(cmdname_ptr);
    if (trace.enable_tracing) trace.print("spawnvp cmd: {s}\n", .{cmdname});

    if (comptime builtin.target.os.tag == .linux) {
        // Raw readlink: std.process.executablePathAlloc goes through std.Io
        // (TLS), which faults inside the compat-mode SIGSEGV dispatch handler.
        var exe_buf: [4096]u8 = undefined;
        const rl = std.os.linux.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
        const rl_signed: isize = @bitCast(rl);
        if (rl_signed > 0) {
            args.append(alloc, alloc.dupe(u8, exe_buf[0..rl]) catch return -1) catch return -1;
        } else {
            args.append(alloc, "zine") catch return -1;
        }
    } else {
        args.append(alloc, std.process.executablePathAlloc(runtime.io(), alloc) catch "zine") catch return -1;
    }
    if (trace.enable_tracing) {
        args.append(alloc, "--trace") catch return -1;
    }

    // A 64-bit host (x86_64 or wasm64) holds guest argv entries as u32.
    const guest_argv: ?[*]const u32 = @ptrFromInt(argv_ptr);
    if (guest_argv) |argv| {
        if (argv[0] != 0) {
            const arg0 = trace.c_span(argv[0]);
            var clean_arg0 = alloc.dupe(u8, arg0) catch return -1;
            std.mem.replaceScalar(u8, clean_arg0, '/', '\\');
            // Strip surrounding quotes (the CRT/tool may pass argv[0] quoted).
            if (clean_arg0.len >= 2 and clean_arg0[0] == '"' and clean_arg0[clean_arg0.len - 1] == '"') {
                clean_arg0 = clean_arg0[1 .. clean_arg0.len - 1];
            }
            if (std.mem.findScalarLast(u8, clean_arg0, '\\')) |idx| {
                clean_arg0 = clean_arg0[idx + 1 ..];
            }
            _ = std.ascii.lowerString(clean_arg0, clean_arg0);
            if (std.ascii.endsWithIgnoreCase(clean_arg0, ".exe")) {
                clean_arg0 = clean_arg0[0 .. clean_arg0.len - 4];
            }

            args.append(alloc, "--argv0") catch return -1;
            args.append(alloc, clean_arg0) catch return -1;
        }
    }

    // Everything from here is guest-supplied (the PE path and its argv). End
    // host-option parsing first: the child is a fresh zine, and its parser
    // treats every leading "--*" as its own flag (--trace, --jit, --output,
    // ...). A spawned program whose path or argv begins with one of those
    // would otherwise reconfigure or abort the emulator instead of receiving
    // the argument. "--argv0" above stays before the separator because it is a
    // host option.
    args.append(alloc, "--") catch return -1;

    var resolved = false;
    const has_sep = std.mem.findAny(u8, cmdname, "/\\") != null;

    if (!has_sep and msvcrt.global_argc > 0 and msvcrt.global_argv[0] != null) {
        const exe_path = trace.c_span(@intFromPtr(msvcrt.global_argv[0].?));
        if (siblingJoin(alloc, exe_path, cmdname)) |fc| {
            // `fc` is still a guest path: drive letters, `.`/`..`
            // and backslashes in cmdname survive the join above
            // (cmdname is bare but the directory came from guest
            // argv[0]). Run it through the one translation every
            // other loader uses, so `C:\app\..\evil.exe` anchors
            // in drive_c/ the same way CreateProcessA does instead
            // of handing the host a raw relative path.
            var host_buf: [1024]u8 = undefined;
            const host_len = path_utils.toHostPath(fc, &host_buf);
            if (host_len > 0) {
                const hosted = alloc.dupe(u8, host_buf[0..host_len]) catch return -1;
                args.append(alloc, hosted) catch return -1;
                resolved = true;
            }
        }
    }

    // Let standard PATH resolution handle it if it wasn't a relative sibling.
    // The fallback still translates through toHostPath: handing the child a
    // lightly-stripped guest path would let `..\\..\\evil.exe` or an
    // absolute host path resolve against the host working directory instead
    // of anchoring in drive_c/ like every other loader path. A bare name is
    // searched by the child under the virtual CWD, matching spawnvp's PATH
    // step without exposing host directories.
    if (!resolved) {
        var host_buf: [1024]u8 = undefined;
        const host_len = path_utils.toHostPath(cmdname, &host_buf);
        if (host_len == 0) return -1;
        const hosted = alloc.dupe(u8, host_buf[0..host_len]) catch return -1;
        if (trace.enable_tracing) trace.print("spawnvp resolved: {s}\n", .{hosted});
        args.append(alloc, hosted) catch return -1;
    }

    if (guest_argv) |argv| {
        // Rebuild the command line Windows would hand the child, then split it
        // into host-owned copies: the guest strings live in the parent's heap.
        var cmdline: std.ArrayList(u8) = .empty;
        if (argv[0] != 0) {
            var i: usize = 1;
            while (argv[i] != 0) : (i += 1) {
                if (i > 1) cmdline.append(alloc, ' ') catch return -1;
                cmdline.appendSlice(alloc, trace.c_span(argv[i])) catch return -1;
            }
        }
        appendCrtArgs(alloc, &args, cmdline.items) catch return -1;
    }

    // Prepare argv array for execvpe
    var c_args: std.ArrayList(?[*:0]const u8) = .empty;
    defer c_args.deinit(alloc);
    for (args.items) |arg| {
        // execve reads C strings; the slices in `args` carry no terminator.
        c_args.append(alloc, (alloc.dupeSentinel(u8, arg, 0) catch return -1).ptr) catch return -1;

        if (trace.enable_tracing and arg.len > 1 and arg[0] == '@') {
            // A guest-chosen response-file name goes through toHostPath
            // like every other guest path: `C:\\x\\@rsp` and relative
            // names anchor in drive_c/ (or at the virtual CWD) instead of
            // resolving verbatim against the host working directory, so
            // `@..\\..\\secret` cannot walk out unresolved. The bytes are
            // read only to be traced by size; nothing reaches the child.
            var rsp_host_buf: [1024]u8 = undefined;
            const rsp_host_len = path_utils.toHostPath(arg[1..], &rsp_host_buf);
            if (rsp_host_len == 0) continue;
            const rsp_file = rsp_host_buf[0..rsp_host_len];
            if (comptime builtin.target.os.tag == .linux) {
                // Raw open/read/close (std.Io touches TLS in the signal context).
                rsp_host_buf[rsp_host_len] = 0;
                const orc = std.os.linux.open(@ptrCast(&rsp_host_buf), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                const ofd: isize = @bitCast(orc);
                if (ofd >= 0) {
                    var buf: [4096]u8 = undefined;
                    const rr: isize = @bitCast(std.os.linux.read(@intCast(ofd), &buf, buf.len));
                    if (rr > 0) trace.responseFile(rsp_file, @intCast(rr));
                    _ = std.os.linux.close(@intCast(ofd));
                }
            } else if (std.Io.Dir.cwd().openFile(runtime.io(), rsp_file, .{})) |file| {
                var buf: [4096]u8 = undefined;
                const rb = file.readPositionalAll(runtime.io(), &buf, 0) catch 0;
                trace.responseFile(rsp_file, rb);
                file.close(runtime.io());
            } else |_| {}
        }
    }

    const rt_io = runtime.io();
    var new_env_map = std.process.Environ.Map.init(alloc);
    defer new_env_map.deinit();

    // Host loader variables must not reach a spawned child either: a guest
    // putenv("LD_PRELOAD=...") forwarded into execve would load the guest's
    // library into the fresh emit's host process before it starts, escaping
    // the guest/host boundary the ZINE_* filter below exists to keep. The
    // child of a CreateProcess is a new emit, so these names are its own
    // loader surface, not guest configuration.
    const isHostLoaderVar = shared.isHostLoaderVar;

    // Snapshot the override table under its lock: another guest thread may
    // putenv (update in place / append) while this spawn reads it. The copy
    // is arena-owned, so the lock is dropped before any use of the slices.
    const override_snapshot: []msvcrt.EnvVar = blk: {
        msvcrt.env_vars_mutex.lock();
        defer msvcrt.env_vars_mutex.unlock();
        const snap = alloc.dupe(msvcrt.EnvVar, msvcrt.msvcrt_env_vars.items) catch return -1;
        for (snap) |*v| {
            v.key = alloc.dupe(u8, v.key) catch return -1;
            v.val = alloc.dupe(u8, v.val) catch return -1;
        }
        break :blk snap;
    };
    // An override with different letter-case than the inherited entry must
    // replace it for children: env lookup in the child is first-match, so
    // keeping both entries would hand the child the stale inherited value.
    const overrideShadows = struct {
        fn f(vars: []const msvcrt.EnvVar, key: []const u8) bool {
            for (vars) |v| {
                // Fold like the env lookup itself, or an accented
                // override fails to shadow its inherited twin and the
                // child sees both, first-match stale.
                if (text_utils.eqlIgnoreCaseName(v.key, key)) return true;
            }
            return false;
        }
    }.f;

    var env_i: usize = 0;
    while (msvcrt.global_envp[env_i]) |e_ptr| : (env_i += 1) {
        const e_str = trace.c_span(@intFromPtr(e_ptr));
        if (std.mem.findScalar(u8, e_str, '=')) |eq_idx| {
            const key = e_str[0..eq_idx];
            const val = e_str[eq_idx + 1 ..];
            // ZINE_* configures the emulator, not the guest: the child is a
            // fresh zine that reads these at startup (ZINE_CWD relocates its
            // filesystem root, ZINE_TRACE dumps guest memory to stderr). The
            // guest can set them with putenv, so forwarding one would hand it
            // the host's own settings. The child inherits the operator's
            // environment from the process it was forked out of.
            // Fold case like the guest-visible filter (getEnvValue): the
            // child reads its block case-insensitively as a guest, so a
            // differently-cased guest `ZINE_` name must not ride along.
            if (std.ascii.startsWithIgnoreCase(key, "ZINE_")) continue;
            if (isHostLoaderVar(key)) continue;
            if (overrideShadows(override_snapshot, key)) continue;
            // Dropping the entry would hand the child an environment missing
            // a variable the parent set, with no error the caller can see.
            new_env_map.put(key, val) catch return -1;
        }
    }

    for (override_snapshot) |v| {
        if (v.deleted) continue;
        // See the inherited-environment loop: a guest-set ZINE_* variable
        // configures the child emulator, so it is not an environment variable
        // the child program may receive.
        if (std.ascii.startsWithIgnoreCase(v.key, "ZINE_")) continue;
        if (isHostLoaderVar(v.key)) continue;
        new_env_map.put(v.key, v.val) catch return -1;
    }
    // Both loops above drop every ZINE_* variable, so the child emulator
    // would run on defaults the operator never chose for it: wrong log
    // level, no tracing, a different web bind, or (WASI) a different guest
    // root. Re-add the parent's *effective* settings from the live globals
    // (which already fold in --quiet/--trace/--profile), never the raw
    // inherited strings: a guest putenv of any of these names is dropped
    // above, so only the operator's own values can reach the child.
    // Diagnostics and the web bind are presence/value settings the child
    // re-validates at startup; trace/profile ride as presence-only, the
    // form main already accepts (`ZINE_TRACE=` enables). Child process
    // env only; the guest-visible filters above still strip ZINE_*.
    new_env_map.put("ZINE_LOG_LEVEL", @tagName(log.getMinLevel())) catch return -1;
    {
        const cfg = @import("../../config.zig");
        const prof = @import("../../profiler.zig");
        if (trace.enable_tracing) new_env_map.put("ZINE_TRACE", "") catch return -1;
        if (trace.enable_instructions) new_env_map.put("ZINE_TRACE_INSN", "") catch return -1;
        if (prof.enabled.load(.acquire)) new_env_map.put("ZINE_PROFILE", "") catch return -1;
        if (cfg.guest.cwd()) |cwd| {
            new_env_map.put("ZINE_CWD", cwd) catch return -1;
        }
        // Only a non-default bind needs telling: the child defaults to
        // loopback:1995 itself, and re-sending the default would look
        // configured on a run that happens to bind elsewhere by default.
        const web = cfg.web_server;
        if (!std.mem.eql(u8, web.host(), cfg.default_host) or web.port != cfg.default_port) {
            new_env_map.put("ZINE_WEB_HOST", web.host()) catch return -1;
            const port_text = alloc.print("{d}", .{web.port}) catch return -1;
            new_env_map.put("ZINE_WEB_PORT", port_text) catch return -1;
        }
        // Deterministic-run settings propagate like the log level: without
        // them the child emulator replays host time/random while the parent
        // is seeded/virtual, so one seed cannot replay the whole run.
        if (runtime.nextChildGuestSeed()) |seed| {
            const text = alloc.print("{d}", .{seed}) catch return -1;
            new_env_map.put("ZINE_SEED", text) catch return -1;
        }
        if (cfg.clock.start_ns) |start_ns| {
            const text = alloc.print("{d}", .{start_ns}) catch return -1;
            new_env_map.put("ZINE_VIRTUAL_CLOCK_NS", text) catch return -1;
            const step_text = alloc.print("{d}", .{cfg.clock.step_ns}) catch return -1;
            new_env_map.put("ZINE_CLOCK_STEP_NS", step_text) catch return -1;
        }
    }

    if (comptime builtin.target.os.tag == .linux) {
        // Raw fork/execve/waitpid: std.process.spawn goes through std.Io
        // (TLS), which faults inside the compat-mode SIGSEGV dispatch handler.
        // All allocations happen before fork; the child only calls execve.
        var envp_items: std.ArrayList(?[*:0]const u8) = .empty;
        defer envp_items.deinit(alloc);
        var env_it = new_env_map.iterator();
        while (env_it.next()) |entry| {
            const kv = alloc.printSentinel("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }, 0) catch return -1;
            envp_items.append(alloc, kv.ptr) catch return -1;
        }
        // Windows expects a sorted environment block (see main.zig); sort the
        // shadow copy so a guest reading its own environment replays in
        // ZINE_SEED runs instead of hash order. The ZINE_* entries sort with
        // the rest: a child emulator reads them by name, so order is inert.
        std.mem.sort(?[*:0]const u8, envp_items.items, {}, struct {
            fn lessThan(_: void, lhs: ?[*:0]const u8, rhs: ?[*:0]const u8) bool {
                return std.ascii.orderIgnoreCase(std.mem.span(lhs.?), std.mem.span(rhs.?)) == .lt;
            }
        }.lessThan);
        envp_items.append(alloc, null) catch return -1;
        c_args.append(alloc, null) catch return -1;

        const pid = std.os.linux.fork();
        const pid_signed: isize = @bitCast(pid);
        if (pid_signed < 0) return -1;
        if (pid_signed == 0) {
            // Child: exec the loader (no allocation, no locks).
            const argv_z: [*:null]const ?[*:0]const u8 = @ptrCast(c_args.items.ptr);
            const envp_z: [*:null]const ?[*:0]const u8 = @ptrCast(envp_items.items.ptr);
            _ = std.os.linux.execve(c_args.items[0].?, argv_z, envp_z);
            _ = std.os.linux.exit(127);
        }
        var wait_status: i32 = 0;
        // Retry on EINTR: an interrupted wait dropped here abandons the
        // child unreaped (zombie) while reporting failure to the guest.
        while (true) {
            const wrc = std.os.linux.waitpid(@intCast(pid), &wait_status, 0);
            if (std.os.linux.errno(wrc) == .INTR) continue;
            if (@as(isize, @bitCast(wrc)) < 0) return -1;
            break;
        }
        const status: u32 = @bitCast(wait_status);
        if (std.posix.W.IFEXITED(status)) return std.posix.W.EXITSTATUS(status);
        return -1;
    }

    var child = std.process.spawn(rt_io, .{ .argv = args.items, .environ_map = &new_env_map }) catch return -1;
    const term = child.wait(rt_io) catch |err| {
        // A failed wait must not abandon a live child: kill it, then reap
        // best-effort so no zombie outlives this call.
        child.kill(rt_io);
        _ = child.wait(rt_io) catch |reap_err| {
            log.err("MSVCRT spawn: child {d} could not be reaped after kill (wait: {t}; reap: {t})", .{ child.id orelse -1, err, reap_err });
        };
        return -1;
    };
    switch (term) {
        .exited => |code| return @intCast(code),
        else => return -1,
    }
}

/// Implementation status: Partially implemented
pub fn getenv(name_ptr: usize) callconv(.c) ?*anyopaque {
    if (name_ptr == 0) return null;
    const name = trace.c_span(name_ptr);

    if (trace.enable_tracing) trace.print("MSVCRT: getenv('{s}')\n", .{name});

    if (shared.cachedEnv(name)) |cached| return @ptrCast(cached);

    var deleted_shadow = false;
    // Hold the lock across the cache insert: cacheEnv copies the value and
    // stores the key slice, and the table owns that key until a delete frees
    // it — but every delete invalidates the cache before taking this lock
    // (putenv/SetEnvironmentVariableA order), so the stored slice cannot be
    // freed under the entry. Lock order env_vars -> env_cache -> heap is
    // the only nesting; no path inverts it.
    {
        msvcrt.env_vars_mutex.lock();
        for (msvcrt.msvcrt_env_vars.items) |v| {
            // CP1252-fold, not ASCII-only: a guest-set accented name
            // ("CAF\xE9") must answer for its other-case spelling,
            // matching kernel32 getEnvValue on the same store.
            if (!text_utils.eqlIgnoreCaseName(v.key, name)) continue;
            if (v.deleted) {
                deleted_shadow = true;
            } else {
                if (trace.enable_tracing) trace.print("MSVCRT: getenv '{s}' -> '{s}'\n", .{ name, log.redactEnvValue(name, v.val) });
                const result = shared.cacheEnv(v.key, v.val);
                msvcrt.env_vars_mutex.unlock();
                return @ptrCast(result);
            }
            break;
        }
        msvcrt.env_vars_mutex.unlock();
    }

    if (deleted_shadow) {
        if (trace.enable_tracing) trace.print("MSVCRT: getenv '{s}' -> null (deleted)\n", .{name});
        return null;
    }

    // Fallback to global_envp for inherited environment variables.
    // Operator ZINE_* in the inherited host block are emulator settings:
    // a guest-set override above still wins, the inherited copy never does.
    if (std.ascii.startsWithIgnoreCase(name, "ZINE_")) return null;
    if (msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const env_str = trace.c_span(@intFromPtr(env_ptr));
            // Split at '=' and fold-compare the name, as getEnvValue
            // does: the host block is UTF-8 and the guest name CP1252,
            // so a byte-prefix test misses an accented name entirely
            // and could match a longer name sharing the prefix bytes.
            const eq = std.mem.indexOfScalar(u8, env_str, '=') orelse continue;
            if (text_utils.eqlIgnoreCaseName(env_str[0..eq], name)) {
                const val = env_str[eq + 1 ..];
                if (trace.enable_tracing) trace.print("MSVCRT: getenv '{s}' -> '{s}' (inherited)\n", .{ name, log.redactEnvValue(name, val) });
                // The inherited block is process-lifetime, so the name slice
                // inside it is a stable cache key.
                return @ptrCast(shared.cacheEnv(env_str[0..eq], val));
            }
        }
    }

    if (trace.enable_tracing) trace.print("MSVCRT: getenv '{s}' -> null\n", .{name});

    // Windows usually expects TMP or TEMP to exist, but if it's missing in the native
    // environment, we'll provide a generic fallback since CLI tools frequently require it.
    if (std.ascii.eqlIgnoreCase(name, "TMP") or std.ascii.eqlIgnoreCase(name, "TEMP")) {
        return @ptrCast(shared.cacheEnv(if (std.ascii.eqlIgnoreCase(name, "TMP")) "TMP" else "TEMP", "."));
    }

    return null;
}

/// Implementation status: Partially implemented
pub fn putenv(envstring_ptr: usize) callconv(.c) i32 {
    if (envstring_ptr == 0) return -1;
    const envstring = trace.c_span(envstring_ptr);

    const idx = std.mem.findScalar(u8, envstring, '=') orelse {
        if (trace.enable_tracing) trace.print("MSVCRT: _putenv('{s}')\n", .{envstring});
        return -1;
    };
    const key = envstring[0..idx];
    const val = envstring[idx + 1 ..];
    if (trace.enable_tracing) trace.print("MSVCRT: _putenv('{s}={s}')\n", .{ key, log.redactEnvValue(key, val) });

    // The name may live only in the inherited block, whose cached copy this
    // write must replace even though no override entry matches it yet.
    shared.invalidateEnvCache(key);

    // MSVC _putenv contract: "varname=" (empty value) removes varname from
    // the environment.
    return if (msvcrt.setEnvVar(key, if (val.len == 0) null else val)) 0 else -1;
}

/// Implementation status: Partially implemented
pub fn p_pgmptr() callconv(.c) usize {
    const g = ensureGuestGlobals();
    if (g != 0) {
        // argv[0] must be in guest memory for pgmptr.
        ensureGuestArgs();
        // pgmptr = argv[0]
        if (x86_memory.guest_memory) |gmem| {
            if (guest_argv_addr != 0) {
                const first_arg = gmem.read32(guest_argv_addr);
                gmem.write32(g + g_pgmptr, first_arg);
                if (trace.enable_tracing) trace.print("MSVCRT: __p__pgmptr -> 0x{X} (points to string: '{s}')\n", .{ g + g_pgmptr, trace.c_span(first_arg) });
            }
        } else if (guest_argv_addr != 0) {
            // Native x86_64: guest_argv_addr points to the low-4GB argv array.
            // Read argv[0] directly from it.
            const first_arg = @as(*const u32, @ptrFromInt(@as(usize, guest_argv_addr))).*;
            @as(*align(1) u32, @ptrFromInt(@as(usize, g + g_pgmptr))).* = first_arg;
        }
        return g + g_pgmptr;
    }
    if (msvcrt.msvcrt_pgmptr == null and msvcrt.global_argc > 0) {
        if (msvcrt.global_argv[0]) |first| {
            msvcrt.msvcrt_pgmptr = @ptrCast(@constCast(first));
        }
    }
    return @intFromPtr(&msvcrt.msvcrt_pgmptr);
}

/// Implementation status: Stub
pub fn stub_XcptFilter(xcptnum: u32, pxcptinfoptrs: *anyopaque) callconv(.c) i32 {
    _ = xcptnum;
    _ = pxcptinfoptrs;
    return 0;
}

/// Implementation status: Partially implemented
pub fn initterm(pfbegin: [*]const ?*const fn () callconv(.c) void, pfend: [*]const ?*const fn () callconv(.c) void) callconv(.c) void {
    if (comptime !platform.is_native) {
        // On WASM, the function pointers are guest x86 addresses stored as
        // u32 values in the PE's .CRT section. We read them and enqueue for
        // the interpreter to execute after this stub returns.
        const begin_addr = @intFromPtr(pfbegin);
        const end_addr = @intFromPtr(pfend);
        if (trace.enable_tracing) trace.print("MSVCRT: _initterm({x}, {x}) [WASM collect]\n", .{ begin_addr, end_addr });
        queueInitCallbacks(begin_addr, end_addr);
        return;
    }
    if (comptime platform.is_x86_64) {
        _ = callCompatInits(@intFromPtr(pfbegin), @intFromPtr(pfend), false);
        return;
    }
    var p = pfbegin;
    while (@intFromPtr(p) < @intFromPtr(pfend)) : (p += 1) {
        if (p[0]) |func| func();
    }
}

/// Calls every non-null 4-byte guest function pointer in `begin..end`. With
/// `stop_on_error` the first nonzero result ends the walk and is returned.
fn callCompatInits(begin: usize, end: usize, stop_on_error: bool) i32 {
    const compat_thunks = @import("../../x86/compat_thunks.zig");
    var current = begin;
    while (current < end) : (current += 4) {
        const func_addr = @as(*const u32, @ptrFromInt(current)).*;
        if (func_addr == 0) continue;
        const result = compat_thunks.callCompat32(func_addr, 0, 0, 0);
        if (stop_on_error and result != 0) return @bitCast(result);
    }
    return 0;
}

/// Enqueues every non-null 4-byte guest function pointer in `begin..end`.
fn queueInitCallbacks(begin: usize, end: usize) void {
    var current = begin;
    while (current < end) : (current += 4) {
        const func_ptr = @as(*const u32, @ptrFromInt(current)).*;
        if (func_ptr == 0) continue;
        if (trace.enable_tracing) trace.print("  -> enqueuing init func at guest {x}\n", .{func_ptr});
        @import("../../x86/thunks.zig").queueInittermCallback(func_ptr);
    }
}

/// Bytes `emitCheckedInit` writes per callback.
const checked_init_size = 10;

/// `_initterm_e` returns before the interpreter can run any callback, so its
/// result has to come from guest code: queues one routine that calls each
/// non-null address in `funcs`, returning the first nonzero EAX. The `_initterm`
/// trampoline leaves that EAX for the caller. Nonzero without guest memory.
fn queueCheckedInits(funcs: []const u32) i32 {
    const count = funcs.len - std.mem.countScalar(u32, funcs, 0);
    if (count == 0) return 0;
    const gmem = x86_memory.guest_memory orelse return -1;
    const size: u32 = @intCast(count * checked_init_size + 1);
    const base = gmem.guestAlloc(size);
    if (base == 0) return -1;
    const code = gmem.base[base - gmem.base_addr ..][0..size];
    var at: u32 = 0;
    for (funcs) |func| {
        if (func == 0) continue;
        emitCheckedInit(code[at..][0..checked_init_size], base + at, func);
        at += checked_init_size;
    }
    code[at] = 0xC3; // RET, with EAX still zero
    @import("../../x86/thunks.zig").queueInittermCallback(base);
    return 0;
}

/// CALL func; TEST EAX, EAX; JZ past the RET; RET, for guest address `at`.
fn emitCheckedInit(code: *[checked_init_size]u8, at: u32, func: u32) void {
    code[0] = 0xE8;
    std.mem.writeInt(u32, code[1..5], func -% (at + 5), .little);
    code[5..].* = .{ 0x85, 0xC0, 0x74, 0x01, 0xC3 };
}

/// _initterm_e — like _initterm but callbacks return int (0 = success)
/// Implementation status: Partially implemented
pub fn initterm_e(pfbegin: [*]const ?*const fn () callconv(.c) i32, pfend: [*]const ?*const fn () callconv(.c) i32) callconv(.c) i32 {
    if (comptime !platform.is_native) {
        const begin_addr = @intFromPtr(pfbegin);
        const end_addr = @intFromPtr(pfend);
        if (trace.enable_tracing) trace.print("MSVCRT: _initterm_e({x}, {x}) [WASM collect]\n", .{ begin_addr, end_addr });
        return queueCheckedInits(@as([*]const u32, @ptrFromInt(begin_addr))[0 .. (end_addr -| begin_addr) / 4]);
    }
    if (comptime platform.is_x86_64) return callCompatInits(@intFromPtr(pfbegin), @intFromPtr(pfend), true);
    var p = pfbegin;
    while (@intFromPtr(p) < @intFromPtr(pfend)) : (p += 1) {
        if (p[0]) |func| {
            const ret = func();
            if (ret != 0) return ret;
        }
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn p_fmode() callconv(.c) usize {
    return guestGlobal(g_fmode) orelse @intFromPtr(&msvcrt.msvcrt_fmode);
}

/// Implementation status: Partially implemented
pub fn p_commode() callconv(.c) usize {
    return guestGlobal(g_commode) orelse @intFromPtr(&msvcrt.msvcrt_commode);
}

/// Implementation status: Partially implemented
pub fn p_initenv() callconv(.c) usize {
    if (guestGlobal(g_initenv)) |addr| return addr;
    msvcrt.msvcrt_initenv = @intFromPtr(msvcrt.global_envp);
    return @intFromPtr(&msvcrt.msvcrt_initenv);
}

/// Implementation status: Partially implemented
pub fn p_timezone() callconv(.c) *i32 {
    return if (guestGlobal(g_timezone)) |addr| @ptrFromInt(addr) else &msvcrt.msvcrt_timezone;
}

/// Implementation status: Partially implemented
pub fn p_daylight() callconv(.c) *i32 {
    return if (guestGlobal(g_daylight)) |addr| @ptrFromInt(addr) else &msvcrt.msvcrt_daylight;
}

/// Implementation status: Partially implemented
pub fn p_tzname() callconv(.c) *[2]?*anyopaque {
    return if (guestGlobal(g_tzname)) |addr| @ptrFromInt(addr) else &msvcrt.msvcrt_tzname;
}

/// Implementation status: Stub
pub fn stub_set_app_type(app_type: i32) callconv(.c) void {
    _ = app_type;
}

/// Wide version of __getmainargs for Unicode CRT apps
/// Implementation status: Partially implemented
pub fn wgetmainargs(
    argc: *align(1) i32,
    argv: *align(1) u32,
    envp: *align(1) u32,
    dowildcard: i32,
    startinfo: ?*anyopaque,
) callconv(.c) i32 {
    _ = dowildcard;
    _ = startinfo;
    ensureWideGuestArgs();
    updateGuestGlobals();
    argc.* = msvcrt.global_argc;
    argv.* = guest_wargv_addr;
    envp.* = guest_wenvp_addr;
    if (trace.enable_tracing) trace.print("MSVCRT: __wgetmainargs argc={d}\n", .{msvcrt.global_argc});
    return 0;
}

pub fn abort() callconv(.c) void {
    platform.exitProcess(3);
}

pub fn stub_crt_atexit(func: usize) callconv(.c) i32 {
    _ = func;
    return 0; // success
}

test "wide command line accounts for alignment padding and the terminator" {
    var block: [8]u8 = @splat(0xaa);
    const cmdline = @intFromPtr("A\x80");
    try std.testing.expectEqual(0, copyWideCommandLine(block[0..7], 1, cmdline));
    try std.testing.expectEqual(2, copyWideCommandLine(&block, 1, cmdline));
    try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xaa, 'A', 0, 0xac, 0x20, 0, 0 }, &block);
    try std.testing.expectEqual(2, copyWideCommandLine(&block, 2, cmdline));
}

test "putenv empty value deletes; getenv sees deletion" {
    const msvcrt_mod = msvcrt;
    const saved_vars = msvcrt_mod.msvcrt_env_vars;
    const saved_env_init = msvcrt_mod.global_env_initialized;
    const saved_envp = msvcrt_mod.global_envp;
    const stub_common = @import("../shared.zig");
    const saved_cache = stub_common.saveEnvCacheForTest();
    stub_common.restoreEnvCacheForTest(.{ .entries = saved_cache.entries, .len = 0, .next = saved_cache.next });
    msvcrt_mod.msvcrt_env_vars = .empty;
    msvcrt_mod.global_env_initialized = false;
    defer {
        stub_common.restoreEnvCacheForTest(saved_cache);
        for (msvcrt_mod.msvcrt_env_vars.items) |v| {
            if (!v.deleted) {
                std.heap.page_allocator.free(v.key);
                std.heap.page_allocator.free(v.val);
            } else if (v.key.len > 0) {
                std.heap.page_allocator.free(v.key);
            }
        }
        msvcrt_mod.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt_mod.msvcrt_env_vars = saved_vars;
        msvcrt_mod.global_env_initialized = saved_env_init;
        msvcrt_mod.global_envp = saved_envp;
    }

    // Set, then delete via "NAME=" (MSVC _putenv contract).
    var set_buf: [16]u8 = undefined;
    @memcpy(set_buf[0..8], "MYVAR=1\x00");
    set_buf[8] = 0;
    try std.testing.expectEqual(@as(i32, 0), putenv(@intFromPtr(&set_buf)));

    var name_buf: [8]u8 = undefined;
    @memcpy(name_buf[0..5], "MYVAR");
    name_buf[5] = 0;
    // The insert has to be observable, or a putenv that drops the write
    // passes on the return code alone.
    const found = getenv(@intFromPtr(&name_buf)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("1", std.mem.span(@as([*:0]const u8, @ptrCast(@alignCast(found)))));
    const again = getenv(@intFromPtr(&name_buf)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(found), @intFromPtr(again));

    var del_buf: [8]u8 = undefined;
    @memcpy(del_buf[0..6], "MYVAR=");
    del_buf[6] = 0;
    try std.testing.expectEqual(@as(i32, 0), putenv(@intFromPtr(&del_buf)));

    try std.testing.expect(getenv(@intFromPtr(&name_buf)) == null);

    var reset_buf: [16]u8 = undefined;
    @memcpy(reset_buf[0..8], "MYVAR=2\x00");
    reset_buf[8] = 0;
    try std.testing.expectEqual(@as(i32, 0), putenv(@intFromPtr(&reset_buf)));
    const replaced = getenv(@intFromPtr(&name_buf)) orelse return error.TestUnexpectedResult;
    // The stale "1" copy was freed on delete and its block recycled, so the
    // new "2" copy may legitimately land at the same address; the values are
    // what must differ.
    try std.testing.expectEqualStrings("2", std.mem.span(@as([*:0]const u8, @ptrCast(@alignCast(replaced)))));
}

test "spawn arguments split the way the child's CRT parses its command line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var args: std.ArrayList([]const u8) = .empty;
    // LINK /EXPORT spawns `LINK -lib @".\t_1.tmp"`; the response-file name
    // must reach the child without its quotes.
    try appendCrtArgs(alloc, &args, "-lib @\".\\t_1.tmp\"  \"a b\" c\\\\\"d e\" f\\\"g \"h\"\"i j\\k \"\"");
    const want = [_][]const u8{ "-lib", "@.\\t_1.tmp", "a b", "c\\d e", "f\"g", "h\"i", "j\\k", "" };
    try std.testing.expectEqual(want.len, args.items.len);
    for (want, args.items) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "siblingJoin folds guest backslashes before dirname" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const joined = siblingJoin(alloc, "C:\\tools\\CL.EXE", "LINK.EXE").?;
    try std.testing.expectEqualStrings("C:/tools/LINK.EXE", joined);
    try std.testing.expect(siblingJoin(alloc, "CL.EXE", "LINK.EXE") == null);
}

test "__wgetmainargs hands out UTF-16 behind 32-bit pointers" {
    if (comptime !platform.is_native or !platform.host_pointers_fit_u32) return error.SkipZigTest;
    const saved = .{ msvcrt.global_argc, msvcrt.global_argv, msvcrt.global_envp, guest_wargv_addr, guest_wenvp_addr };
    defer {
        msvcrt.global_argc, msvcrt.global_argv, msvcrt.global_envp, guest_wargv_addr, guest_wenvp_addr = saved;
    }
    // Longer than the 511 characters and 63 arguments the old copy kept.
    var long: [600:0]u8 = @splat('q');
    var euro = "\u{20ac}\u{1f600}".*;
    var latin = "caf\xe9".*;
    var argv: [71]?[*:0]u8 = @splat(&long);
    argv[0] = &euro;
    argv[1] = &latin;
    argv[70] = null;
    const envp = [_]?[*:0]const u8{ "ZINE_SEED=1", "PATH=\u{e9}", null };
    msvcrt.global_argc = 70;
    msvcrt.global_argv = &argv;
    msvcrt.global_envp = &envp;
    guest_wargv_addr = 0;

    var argc: i32 = undefined;
    // Neighbours a host-width pointer store would overwrite.
    var out: [4]u32 = .{ 0, 0xEEEE_EEEE, 0, 0xEEEE_EEEE };
    try std.testing.expectEqual(@as(i32, 0), wgetmainargs(&argc, &out[0], &out[2], 0, null));
    try std.testing.expectEqual(@as(i32, 70), argc);
    try std.testing.expectEqual(@as(u32, 0xEEEE_EEEE), out[1]);
    try std.testing.expectEqual(@as(u32, 0xEEEE_EEEE), out[3]);

    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const args: [*]const u32 = @ptrFromInt(out[0]);
    try std.testing.expectEqualSlices(u16, wide("\u{20ac}\u{1f600}"), std.mem.span(@as([*:0]const u16, @ptrFromInt(args[0]))));
    try std.testing.expectEqualSlices(u16, wide("caf\u{e9}"), std.mem.span(@as([*:0]const u16, @ptrFromInt(args[1]))));
    try std.testing.expectEqual(@as(usize, 600), std.mem.span(@as([*:0]const u16, @ptrFromInt(args[69]))).len);
    try std.testing.expectEqual(@as(u32, 0), args[70]);
    // Operator settings stay out of the wide environment as well.
    const env: [*]const u32 = @ptrFromInt(out[2]);
    try std.testing.expectEqualSlices(u16, wide("PATH=\u{e9}"), std.mem.span(@as([*:0]const u16, @ptrFromInt(env[0]))));
    try std.testing.expectEqual(@as(u32, 0), env[1]);
    // __p___wargv and __p__wenviron name variables holding the same arrays.
    try std.testing.expectEqual(out[0], @as(*align(1) const u32, @ptrFromInt(p_wargv())).*);
    try std.testing.expectEqual(out[2], @as(*align(1) const u32, @ptrFromInt(p_wenviron())).*);
}

test "wide command line decodes the host's UTF-8" {
    var block: [16]u8 = @splat(0xaa);
    try std.testing.expectEqual(0, copyWideCommandLine(block[0..6], 0, @intFromPtr("\u{e9}\u{20ac}b")));
    try std.testing.expectEqual(2, copyWideCommandLine(&block, 1, @intFromPtr("\u{e9}\u{20ac}b")));
    try std.testing.expectEqualSlices(u8, &.{ 0xE9, 0, 0xAC, 0x20, 'b', 0, 0, 0 }, block[2..10]);
}

test "_acmdln and _wcmdln carry the command line once startup asks for argv" {
    if (comptime !platform.is_x86_64) return error.SkipZigTest;
    const saved = .{ msvcrt.msvcrt_acmdln, command_line_published };
    defer msvcrt.msvcrt_acmdln, command_line_published = saved;
    const globals: [*]u8 = @ptrFromInt(ensureGuestGlobals());
    msvcrt.msvcrt_acmdln = @intFromPtr("a.exe \u{e9}");
    command_line_published = false;
    publishCommandLine();
    const narrow: [*:0]const u8 = @ptrFromInt(std.mem.readInt(u32, globals[g_acmdln..][0..4], .little));
    try std.testing.expectEqualStrings("a.exe \u{e9}", std.mem.span(narrow));
    const wide: [*:0]const u16 = @ptrFromInt(std.mem.readInt(u32, globals[g_wcmdln..][0..4], .little));
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("a.exe \u{e9}"), std.mem.span(wide));
}

test "both command line exports are filled in guest memory" {
    var mem: [32 * 1024]u8 = @splat(0);
    var gmem: x86_memory.GuestMemory = .{ .base = &mem, .base_addr = 0x40_0000, .heap_start = 1024, .heap_cursor = 1024 };
    const saved = .{ x86_memory.guest_memory, msvcrt.msvcrt_acmdln, command_line_published, command_line_exports };
    defer x86_memory.guest_memory, msvcrt.msvcrt_acmdln, command_line_published, command_line_exports = saved;
    x86_memory.guest_memory = &gmem;
    msvcrt.msvcrt_acmdln = @intFromPtr("a.exe \u{e9}");
    command_line_published = false;

    const Exports = struct {
        fn resolveExport(_: @This(), _: []const u8, name: []const u8) ?struct { addr: usize } {
            return .{ .addr = if (name[1] == 'a') 0x40_0010 else 0x40_0020 };
        }
    };
    locateCommandLineExports(Exports{});
    publishCommandLine();
    const narrow = mem[gmem.read32(0x40_0010) - gmem.base_addr ..];
    try std.testing.expectEqualStrings("a.exe \u{e9}\x00", narrow[0..9]);
    const wide = mem[gmem.read32(0x40_0020) - gmem.base_addr ..];
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(std.unicode.utf8ToUtf16LeStringLiteral("a.exe \u{e9}\x00")), wide[0..16]);
}

test "_initterm_e under the interpreter returns the first nonzero result" {
    const thunks = @import("../../x86/thunks.zig");
    var mem: [4096]u8 = @splat(0xF4); // HLT
    // INC ECX; MOV EAX, imm32; RET
    mem[0x10..][0..7].* = .{ 0x41, 0xB8, 0, 0, 0, 0, 0xC3 };
    mem[0x20..][0..7].* = .{ 0x41, 0xB8, 7, 0, 0, 0, 0xC3 };
    var gmem: x86_memory.GuestMemory = .{ .base = &mem, .heap_start = 1024, .heap_cursor = 1024 };
    const saved = x86_memory.guest_memory;
    defer x86_memory.guest_memory = saved;
    x86_memory.guest_memory = &gmem;
    for ([_][4]u32{ .{ 0x10, 0, 0x20, 0x10 }, .{ 0, 0x10, 0x10, 0 } }, [_]u32{ 7, 0 }) |funcs, want| {
        try std.testing.expectEqual(0, queueCheckedInits(&funcs));
        var cpu: @import("../../x86/cpu.zig").Cpu = .{ .memory = gmem, .eip = 0, .esp = 512, .ecx = 0 };
        thunks.buildInittermTrampoline(&cpu);
        gmem = cpu.memory;
        @import("../../x86/execute.zig").run(&cpu);
        try std.testing.expectEqual(want, cpu.eax);
        try std.testing.expectEqual(2, cpu.ecx);
        try std.testing.expectEqual(1, cpu.eip); // back at the caller's HLT
    }
}
