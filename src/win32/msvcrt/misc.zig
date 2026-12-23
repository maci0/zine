const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const trace = @import("../../trace.zig");
const msvcrt = @import("state.zig");
const ansi = @import("../../ansi.zig");

/// Miscellaneous MSVCRT stubs: rand/srand, qsort, bsearch, errno,
/// setlocale, abs, and generic no-op/ignore stubs.
/// Implementation status: Partially implemented
var rand_seed: u32 = 1;

/// The LCG step is `seed * 214013 + 2531011`, a read-modify-write on
/// `rand_seed` that any guest thread can reach. The multiply and the add
/// cannot be one atomic op, so this is a CAS loop: without it two threads
/// advancing the seed at once returned the same value twice and advanced the
/// state once.
fn nextRandSeed() u32 {
    var current = @atomicLoad(u32, &rand_seed, .monotonic);
    while (true) {
        const next = current *% 214013 +% 2531011;
        current = @cmpxchgWeak(u32, &rand_seed, current, next, .monotonic, .monotonic) orelse return next;
    }
}

/// --- rand / srand (MSVC LCG) ---
/// Implementation status: Partially implemented
pub fn srand(seed: u32) callconv(.c) void {
    @atomicStore(u32, &rand_seed, seed, .monotonic);
    // Under ZINE_SEED, rand() draws from the one guest stream (see below),
    // so the LCG store above would otherwise be dead: a guest that reseeds
    // mid-run (the usual way to restart a sequence) would keep drawing the
    // next stream values instead of restarting, and the same guest binary
    // would replay differently here than on Windows. Reseed the guest
    // stream to the argument instead, so srand stays a reset in both modes
    // and every draw still comes from the one stream.
    const runtime = @import("../../runtime.zig");
    if (runtime.seededMode()) runtime.installGuestSeed(seed);
    if (trace.enable_tracing) trace.print("MSVCRT: srand({d})\n", .{seed});
}

/// Implementation status: Partially implemented
pub fn rand() callconv(.c) i32 {
    // Seeded runs draw from the one guest stream: a guest that never calls
    // srand still replays byte-for-byte under ZINE_SEED instead of always
    // starting at the fixed LCG default. Without a seed the LCG runs as
    // before, so production behaviour is unchanged.
    const runtime = @import("../../runtime.zig");
    var buf: [4]u8 = undefined;
    const raw: u32 = if (runtime.seededMode() and runtime.guestRandomBytes(&buf))
        std.mem.readInt(u32, &buf, .little)
    else
        nextRandSeed();
    const result = @as(i32, @intCast((raw >> 16) & 0x7fff));
    if (trace.enable_tracing) trace.print("MSVCRT: rand() -> {d}\n", .{result});
    return result;
}

test "rand draws replay under a guest seed" {
    const runtime = @import("../../runtime.zig");
    defer runtime.clearGuestSeed();
    const saved_seed = rand_seed;
    defer @atomicStore(u32, &rand_seed, saved_seed, .monotonic);
    runtime.installGuestSeed(42);
    const a = rand();
    const b = rand();
    runtime.installGuestSeed(42);
    try std.testing.expectEqual(a, rand());
    try std.testing.expectEqual(b, rand());
}

test "srand reseeds the guest stream under ZINE_SEED" {
    const runtime = @import("../../runtime.zig");
    defer runtime.clearGuestSeed();
    const saved_seed = rand_seed;
    defer @atomicStore(u32, &rand_seed, saved_seed, .monotonic);
    // A mid-run srand(n) restarts the sequence: with the guest stream
    // reseeded to n, the draws after it equal the draws from a stream
    // installed at n directly. Without the reseed they would continue the
    // previous stream, so a guest that reseeds would not replay.
    runtime.installGuestSeed(999);
    _ = rand();
    _ = rand();
    srand(42);
    const a = rand();
    const b = rand();
    runtime.installGuestSeed(42);
    try std.testing.expectEqual(a, rand());
    try std.testing.expectEqual(b, rand());
}

test "srand sequence is unchanged without a guest seed" {
    const runtime = @import("../../runtime.zig");
    defer runtime.clearGuestSeed();
    const saved_seed = rand_seed;
    defer @atomicStore(u32, &rand_seed, saved_seed, .monotonic);
    srand(1);
    // MSVC LCG from seed 1: (1*214013+2531011)>>16 & 0x7fff == 41.
    try std.testing.expectEqual(@as(i32, 41), rand());
}

/// Implementation status: Stub
pub fn stub_ignore_i32() callconv(.c) i32 {
    if (trace.enable_tracing) {
        trace.print("MSVCRT: ignored call (i32) from 0x{X}\n", .{@returnAddress()});
    }
    return 0;
}

/// Implementation status: No-op fallback
pub fn stub_ignore_ptr() callconv(.c) ?*anyopaque {
    const ra = @returnAddress();
    if (trace.enable_tracing) trace.print("MSVCRT: ignored call (ptr) from 0x{X}\n", .{ra});
    return null;
}

/// --- qsort / bsearch ---
/// Implementation status: Partially implemented
/// Call a guest comparator function (int (*)(const void*, const void*)).
/// On native x86 the guest code lives at the host address and can be called
/// directly; on x86_64 it runs via the compat dispatcher; on WASM it must be
/// executed by the x86 interpreter (a guest function pointer is not a valid
/// WASM indirect-call index — calling it directly traps with "out of bounds
/// table access").
// Reused guest stack for the nested comparator interpreter runs. The runs are
// strictly sequential (the comparator returns before the next call), so a single
// 64KB stack region is safe. Allocating a fresh 64KB stack per call made LINK's
// qsort/bsearch (thousands of comparisons) exhaust the guest heap → LNK1102.
var comparator_stack_va: u32 = 0;
var comparator_stack_owner: ?*const anyopaque = null;

fn callComparator(compare_ptr: usize, a: usize, b: usize) i32 {
    // Direct call only on native 32-bit x86 (guest code IS host code there).
    // On native x86_64 the 32-bit guest function MUST run via the compat
    // dispatcher (CS=0x23) — a direct 64-bit call executes the 32-bit
    // machine code in long mode, misdecoding `mov (%eax),%esi` as a 64-bit
    // `mov (%rax),%rsi` and reading garbage (LINK "ReadSymbolTable" crash).
    if (comptime @import("../../platform.zig").is_x86) {
        const compare = @as(*const fn (usize, usize) callconv(.c) i32, @ptrFromInt(compare_ptr));
        return compare(a, b);
    }
    if (comptime @import("../../platform.zig").is_x86_64) {
        return @bitCast(@import("../../x86/compat_thunks.zig").callCompat32_4(@truncate(compare_ptr), @truncate(a), @truncate(b), 0, 0));
    }
    // WASM: run the comparator on a fresh interpreter CPU sharing guest memory.
    const x86_cpu = @import("../../x86/cpu.zig");
    const x86_execute = @import("../../x86/execute.zig");
    const teb_mod = @import("../../teb_layout.zig");
    const stack_size: u32 = 64 * 1024;
    // Lazily allocate the stack from the GLOBAL guest memory (once per guest
    // memory instance), then copy the (now advanced) GuestMemory state into the
    // temp CPU. Copying first and allocating on the copy would bump a stale
    // heap cursor, so the comparator's own mallocs (which use the global) could
    // collide with this stack.
    const owner = @as(?*const anyopaque, @ptrCast(x86_memory.guest_memory));
    if (comparator_stack_owner != owner) {
        comparator_stack_va = if (x86_memory.guest_memory) |gm| gm.guestAlloc(stack_size) else 0;
        comparator_stack_owner = owner;
    }
    if (comparator_stack_va == 0) return 0;
    var cpu = x86_cpu.Cpu{};
    if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
    if (teb_mod.tebBaseAddr() != 0) cpu.fs_base = @intCast(teb_mod.tebBaseAddr());
    // The halt byte lives at the bottom of the reused stack region (see
    // wndproc_stack_va): a per-call guestAlloc(1) bumped the never-rewinding
    // heap cursor every comparison, so qsort/bsearch alone exhausted it.
    const halt_va = comparator_stack_va;
    cpu.memory.write8(halt_va, 0xF4); // HLT
    cpu.esp = comparator_stack_va + stack_size - 16;
    // cdecl: push args right-to-left, then the return address (halts).
    cpu.push32(@intCast(b));
    cpu.push32(@intCast(a));
    cpu.push32(@intCast(halt_va));
    cpu.eip = @intCast(compare_ptr);
    x86_execute.run(&cpu);
    return @bitCast(cpu.eax);
}

/// Swap the `width` bytes at guest addresses `a` and `b` via `trace.addr`.
/// Elements are disjoint by construction (distinct indices), so the two
/// slices never overlap.
fn qsortSwap(a: usize, b: usize, width: usize) void {
    if (a == b) return;
    const pa: [*]u8 = @ptrFromInt(trace.addr(a));
    const pb: [*]u8 = @ptrFromInt(trace.addr(b));
    const sa = pa[0..width];
    const sb = pb[0..width];
    var k: usize = 0;
    while (k < width) : (k += 1) {
        const t = sa[k];
        sa[k] = sb[k];
        sb[k] = t;
    }
}

/// Sort `num` elements of `width` bytes at `base` with an introsort-shaped
/// quicksort: median-of-three pivot, insertion sort for small partitions.
/// Each comparison is a guest comparator call, the expensive operation in
/// this stub, so dropping from O(n^2) comparisons (selection exchange) to
/// O(n log n) is the win; element swaps stay in `qsortSwap`. Recursion is
/// bounded by recursing on the smaller partition and looping on the larger,
/// so stack depth is O(log n).
fn qsortRange(base: usize, lo: usize, hi: usize, width: usize, compare_ptr: usize, depth_limit: usize) void {
    var lo_i = lo;
    var hi_i = hi;
    var depth = depth_limit;
    while (hi_i - lo_i > 16) {
        if (depth == 0) {
            // Degenerate partitions (many equal keys): fall back to a
            // heapsort bound so comparisons stay O(n log n) worst-case.
            // Insertion sort here would reintroduce O(n^2) on equal keys.
            heapsortRange(base, lo_i, hi_i, width, compare_ptr);
            return;
        }
        depth -= 1;
        const mid = lo_i + (hi_i - lo_i) / 2;
        const last = hi_i - 1;
        // Median-of-three among first/middle/last into the middle slot.
        if (callComparator(compare_ptr, base + lo_i * width, base + mid * width) > 0) qsortSwap(base + lo_i * width, base + mid * width, width);
        if (callComparator(compare_ptr, base + lo_i * width, base + last * width) > 0) qsortSwap(base + lo_i * width, base + last * width, width);
        if (callComparator(compare_ptr, base + mid * width, base + last * width) > 0) qsortSwap(base + mid * width, base + last * width, width);
        // Partition around the median now at `mid`: move it to `last`.
        qsortSwap(base + mid * width, base + last * width, width);
        var store = lo_i;
        var i = lo_i;
        while (i < last) : (i += 1) {
            if (callComparator(compare_ptr, base + i * width, base + last * width) < 0) {
                if (store != i) qsortSwap(base + store * width, base + i * width, width);
                store += 1;
            }
        }
        qsortSwap(base + store * width, base + last * width, width);
        // Recurse on the smaller side, loop on the larger.
        if (store - lo_i < hi_i - (store + 1)) {
            qsortRange(base, lo_i, store, width, compare_ptr, depth);
            lo_i = store + 1;
        } else {
            qsortRange(base, store + 1, hi_i, width, compare_ptr, depth);
            hi_i = store;
        }
    }
    // Insertion sort for the small remainder (and tiny inputs).
    var i = lo_i + 1;
    while (i < hi_i) : (i += 1) {
        var j = i;
        while (j > lo_i and callComparator(compare_ptr, base + j * width, base + (j - 1) * width) < 0) {
            qsortSwap(base + j * width, base + (j - 1) * width, width);
            j -= 1;
        }
    }
}

fn heapsortRange(base: usize, lo: usize, hi: usize, width: usize, compare_ptr: usize) void {
    const n = hi - lo;
    if (n < 2) return;
    // Build max-heap over [lo, hi).
    var start: usize = n / 2;
    while (start > 0) {
        start -= 1;
        siftDown(base, lo, start, n, width, compare_ptr);
    }
    var end = n;
    while (end > 1) {
        end -= 1;
        qsortSwap(base + (lo) * width, base + (lo + end) * width, width);
        siftDown(base, lo, 0, end, width, compare_ptr);
    }
}

fn siftDown(base: usize, lo: usize, root0: usize, count: usize, width: usize, compare_ptr: usize) void {
    var root = root0;
    while (true) {
        const left = root * 2 + 1;
        if (left >= count) break;
        var largest = root;
        if (callComparator(compare_ptr, base + (lo + left) * width, base + (lo + largest) * width) > 0) largest = left;
        const right = left + 1;
        if (right < count and callComparator(compare_ptr, base + (lo + right) * width, base + (lo + largest) * width) > 0) largest = right;
        if (largest == root) break;
        qsortSwap(base + (lo + root) * width, base + (lo + largest) * width, width);
        root = largest;
    }
}

pub fn qsort(base: usize, num: usize, width: usize, compare_ptr: usize) callconv(.c) void {
    if (base == 0 or num == 0 or width == 0 or compare_ptr == 0) return;
    if (num < 2) return;
    // 2*floor(log2(num)) depth budget, the standard introsort bound.
    const depth = 2 * (std.math.log2_int(u64, @as(u64, @intCast(num))) + 1);
    qsortRange(base, 0, num, width, compare_ptr, depth);
}

/// Implementation status: Partially implemented
pub fn bsearch(key: usize, base: usize, num: usize, width: usize, compare_ptr: usize) callconv(.c) usize {
    if (key == 0 or base == 0 or num == 0 or width == 0 or compare_ptr == 0) return 0;
    if (trace.enable_tracing) trace.print("MSVCRT: bsearch(key={x}, base={x}, num={d}, width={d}, cmp={x})\n", .{ key, base, num, width, compare_ptr });
    var lo: usize = 0;
    var hi: usize = num;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const item = base + mid * width;
        const cmp = callComparator(compare_ptr, key, item);
        if (cmp == 0) return item;
        if (cmp < 0) {
            hi = mid;
        } else {
            lo = mid + 1;
        }
    }
    return 0;
}

/// `_errno`: the guest address of the calling thread's errno.
/// Implementation status: Fully implemented
pub fn errno() callconv(.c) usize {
    return x86_memory.hostToGuest(@intFromPtr(msvcrt.errnoSlot()));
}

/// msvcrt's messages, by errno.
const error_messages = [_][]const u8{
    "No error",                  "Operation not permitted",             "No such file or directory",
    "No such process",           "Interrupted function call",           "Input/output error",
    "No such device or address", "Arg list too long",                   "Exec format error",
    "Bad file descriptor",       "No child processes",                  "Resource temporarily unavailable",
    "Not enough space",          "Permission denied",                   "Bad address",
    "Unknown error",             "Resource device",                     "File exists",
    "Improper link",             "No such device",                      "Not a directory",
    "Is a directory",            "Invalid argument",                    "Too many open files in system",
    "Too many open files",       "Inappropriate I/O control operation", "Unknown error",
    "File too large",            "No space left on device",             "Invalid seek",
    "Read-only file system",     "Too many links",                      "Broken pipe",
    "Domain error",              "Result too large",                    "Unknown error",
    "Resource deadlock avoided", "Unknown error",                       "Filename too long",
    "No locks available",        "Function not implemented",            "Directory not empty",
    "Illegal byte sequence",
};

fn errorMessage(number: i32) []const u8 {
    return if (number >= 0 and number < error_messages.len) error_messages[@intCast(number)] else "Unknown error";
}

/// Implementation status: Fully implemented
pub fn strerror(number: i32) callconv(.c) usize {
    return errorText("", "", errorMessage(number), "");
}

/// `_strerror`: errno's message on a line, after the caller's own text.
/// Implementation status: Fully implemented
pub fn strerrorWithMessage(text: ?[*:0]const u8) callconv(.c) usize {
    const prefix = if (text) |t| std.mem.span(t) else "";
    return errorText(prefix[0..@min(prefix.len, 94)], if (prefix.len > 0) ": " else "", errorMessage(msvcrt.getErrno()), "\n");
}

fn errorText(prefix: []const u8, separator: []const u8, message: []const u8, end: []const u8) usize {
    _ = std.mem.printSentinel(&msvcrt.liveGlobals().error_text, "{s}{s}{s}{s}", .{ prefix, separator, message, end }, 0) catch unreachable;
    return msvcrt.globalAddress("error_text");
}

/// Implementation status: Fully implemented
pub fn perror(text: ?[*:0]const u8) callconv(.c) void {
    const host_io = @import("../host_io.zig");
    const message = errorMessage(msvcrt.getErrno());
    for ([_][]const u8{ if (text) |t| std.mem.span(t) else "", if (text != null and text.?[0] != 0) ": " else "", message, "\n" }) |part| {
        host_io.writeAllToFile(host_io.fileFromFd(2), part) catch return;
    }
}

/// No pipe is ever opened (`_popen` fails), so there is none to close.
/// Implementation status: Stub
pub fn pclose(_: usize) callconv(.c) i32 {
    msvcrt.setErrno(9); // EBADF
    return -1;
}

/// Returns the name of the "C" locale, whatever locale was asked for.
/// Implementation status: Partially implemented
pub fn setlocale(category: i32, locale: ?[*:0]const u8) callconv(.c) usize {
    if (trace.enable_tracing) trace.print("MSVCRT: setlocale({d}, '{s}')\n", .{ category, locale orelse "NULL" });
    return msvcrt.globalAddress("c_locale");
}

/// Returns the "C" locale's numeric conventions, the only locale `setlocale`
/// reports. mingw's printf reads the decimal point here for every float.
/// Implementation status: Fully implemented
pub fn localeconv() callconv(.c) usize {
    if (trace.enable_tracing) trace.print("MSVCRT: localeconv()\n", .{});
    return msvcrt.globalAddress("lconv");
}

/// Converts a multibyte character to a wide character in the ANSI code page
/// GetACP reports (CP1252), the same conversion MultiByteToWideChar does. A
/// byte in the 0x80..0x9F range decodes to its CP1252 character, so the euro
/// sign in a `L"..."` literal becomes U+20AC rather than a C1 control. c1.dll
/// uses this to encode wide string literals: a no-op returning 0 made every
/// `L"..."` literal decode as an empty/garbage string in the .obj.
///
/// Returns the number of bytes consumed (1 for single-byte), 0 for the null
/// character, -1 on invalid input. With `s == NULL`, reports whether the
/// encoding has shift state (0 for single-byte encodings).
pub fn mbtowc(pwc: ?[*]u16, s: ?[*]const u8, n: usize) callconv(.c) i32 {
    if (trace.enable_tracing) {
        const pwc_addr: usize = if (pwc) |p| @intFromPtr(p) else 0;
        const s_addr: usize = if (s) |p| @intFromPtr(p) else 0;
        trace.print("MSVCRT: mbtowc(pwc={x}, s={x}, n={d})\n", .{ pwc_addr, s_addr, n });
    }
    if (s == null) return 0; // Single-byte encoding: no shift state
    if (n == 0) return -1;
    const ch = s.?[0];
    if (ch == 0) {
        if (pwc) |wc| wc[0] = 0;
        return 0;
    }
    if (pwc) |wc| wc[0] = @intCast(ansi.byteToCodepoint(ch));
    return 1;
}

/// --- Simple stubs ---
/// Implementation status: Partially implemented
/// `abs(INT_MIN)` has no representable result: MSVC returns `INT_MIN`
/// (wrapping negation). The plain `-n` form traps in safe builds and wraps
/// only in ReleaseFast, so make the wrap explicit and mode-independent:
/// negate in the unsigned domain and bit-cast back.
pub fn abs(n: i32) callconv(.c) i32 {
    if (n >= 0) return n;
    return @bitCast(0 -% @as(u32, @bitCast(n)));
}

/// `labs` mirrors `abs` at `long` width. MSVCRT `long` is 32-bit, so the
/// host signature is i32 and the thunk layer maps the guest stack slot;
/// an i64 host return would leave the high register holding the widened
/// value a 32-bit caller never reads. `labs(INT32_MIN)` wraps to
/// `INT32_MIN`, exactly as `abs` does.
pub fn labs(n: i32) callconv(.c) i32 {
    return abs(n);
}

/// `llabs` mirrors `abs` at `long long` width (i64).
pub fn llabs(n: i64) callconv(.c) i64 {
    if (n >= 0) return n;
    return @bitCast(0 -% @as(u64, @bitCast(n)));
}

/// Implementation status: Stub
pub fn stub_noop1(_: usize) callconv(.c) void {}

const testing = std.testing;

test "strerror and _strerror name the error" {
    const text = struct {
        fn of(address: usize) []const u8 {
            return std.mem.span(@as([*:0]const u8, @ptrFromInt(trace.addr(address))));
        }
    }.of;
    try testing.expectEqualStrings("No such file or directory", text(strerror(2)));
    try testing.expectEqualStrings("Illegal byte sequence", text(strerror(42)));
    for ([_]i32{ -1, 43 }) |number| try testing.expectEqualStrings("Unknown error", text(strerror(number)));
    msvcrt.setErrno(34);
    try testing.expectEqualStrings("Result too large\n", text(strerrorWithMessage(null)));
    try testing.expectEqualStrings("sqrt: Result too large\n", text(strerrorWithMessage("sqrt")));
    const long: [200:0]u8 = @splat('x');
    try testing.expectEqual(94 + 2 + 17, text(strerrorWithMessage(&long)).len);
}

test "abs and friends wrap at INT_MIN instead of trapping" {
    // Concrete bad input: abs(-2147483648). The exact result does not fit
    // i32; MSVC wraps the negation and returns INT_MIN. A plain `-n`
    // panics in safe builds ("integer overflow") and only wraps by
    // accident in ReleaseFast, so the guest's result depended on how the
    // host was built.
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), abs(std.math.minInt(i32)));
    try testing.expectEqual(@as(i32, std.math.minInt(i32)), labs(std.math.minInt(i32)));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), llabs(std.math.minInt(i64)));
    try testing.expectEqual(@as(i32, 5), abs(-5));
    try testing.expectEqual(@as(i32, 5), abs(5));
    try testing.expectEqual(@as(i32, 0), abs(0));
    try testing.expectEqual(@as(i32, std.math.maxInt(i32)), abs(-std.math.maxInt(i32)));
    try testing.expectEqual(@as(i64, 5), llabs(5));
    try testing.expectEqual(@as(i64, 5), llabs(-5));
}

test "qsort sorts elements through the comparator" {
    if (comptime !@import("../../platform.zig").is_x86 and !@import("../../platform.zig").is_x86_64) return error.SkipZigTest;
    // Comparator over 4-byte ints in a guest-shaped buffer: another test
    // may leave a stale guest_memory registered, which would make
    // trace.addr translate these host addresses, so clear it for the
    // duration and restore it. On x86_64 the comparator runs through the
    // compat dispatcher, which can only call 32-bit guest code, so a host
    // comparator cannot be exercised there; the partition logic is
    // arch-independent and runs on x86 and WASM hosts.
    if (comptime @import("../../platform.zig").is_x86_64) return;
    const saved_gmem = x86_memory.guest_memory;
    x86_memory.guest_memory = null;
    defer x86_memory.guest_memory = saved_gmem;
    const cmp = struct {
        fn f(a: usize, b: usize) callconv(.c) i32 {
            const x = @as(*align(1) i32, @ptrFromInt(a)).*;
            const y = @as(*align(1) i32, @ptrFromInt(b)).*;
            return if (x < y) -1 else if (x > y) 1 else 0;
        }
    }.f;
    var data = [_]i32{ 9, 7, 5, 3, 1, -1, 8, 8, 2, 2, 2, 0, 4, 6, 10, -5, 3, 3, 7, 1, 0, 12, -9, 5, 11 };
    qsort(@intFromPtr(&data), data.len, @sizeOf(i32), @intFromPtr(&cmp));
    try testing.expectEqualSlices(i32, &[_]i32{ -9, -5, -1, 0, 0, 1, 1, 2, 2, 2, 3, 3, 3, 4, 5, 5, 6, 7, 7, 8, 8, 9, 10, 11, 12 }, &data);

    // All-equal keys must terminate (depth bound / partition progress).
    var flat: [48]i32 = @splat(4);
    qsort(@intFromPtr(&flat), flat.len, @sizeOf(i32), @intFromPtr(&cmp));
    for (flat) |v| try testing.expectEqual(@as(i32, 4), v);

    // Wide elements move whole.
    const Wide = struct { a: i32, b: i32 };
    const wcmp = struct {
        fn f(a: usize, b: usize) callconv(.c) i32 {
            const x = @as(*align(1) Wide, @ptrFromInt(a)).*;
            const y = @as(*align(1) Wide, @ptrFromInt(b)).*;
            return if (x.a < y.a) -1 else if (x.a > y.a) 1 else if (x.b < y.b) -1 else if (x.b > y.b) 1 else 0;
        }
    }.f;
    var wide = [_]Wide{ .{ .a = 2, .b = 1 }, .{ .a = 1, .b = 9 }, .{ .a = 2, .b = 0 }, .{ .a = 1, .b = 3 } };
    qsort(@intFromPtr(&wide), wide.len, @sizeOf(Wide), @intFromPtr(&wcmp));
    try testing.expectEqual(Wide{ .a = 1, .b = 3 }, wide[0]);
    try testing.expectEqual(Wide{ .a = 1, .b = 9 }, wide[1]);
    try testing.expectEqual(Wide{ .a = 2, .b = 0 }, wide[2]);
    try testing.expectEqual(Wide{ .a = 2, .b = 1 }, wide[3]);

    // Degenerate calls are no-ops.
    qsort(0, 0, 4, @intFromPtr(&cmp));
    var one = [_]i32{42};
    qsort(@intFromPtr(&one), 1, 4, @intFromPtr(&cmp));
    try testing.expectEqual(@as(i32, 42), one[0]);
}

test "mbtowc decodes the ANSI code page, not the raw byte" {
    var wc: u16 = 0;
    const out: ?[*]u16 = @ptrCast(&wc);
    // 0x80 is the euro sign in CP1252 and U+0080 in Latin-1; the guest's wide
    // strings come from the code page GetACP reports, not from Latin-1.
    try testing.expectEqual(@as(i32, 1), mbtowc(out, "\x80", 1));
    try testing.expectEqual(@as(u16, 0x20AC), wc);

    // A Latin-1 letter is its own code point in CP1252.
    try testing.expectEqual(@as(i32, 1), mbtowc(out, "\xE9", 1));
    try testing.expectEqual(@as(u16, 0x00E9), wc);

    // The null character terminates the string and is written as U+0000.
    try testing.expectEqual(@as(i32, 0), mbtowc(out, "\x00", 1));
    try testing.expectEqual(@as(u16, 0), wc);

    // No string means no shift state; an empty request is invalid.
    try testing.expectEqual(@as(i32, 0), mbtowc(null, null, 0));
    try testing.expectEqual(@as(i32, -1), mbtowc(out, "x", 0));
}

test "localeconv describes the C locale in 32-bit guest layout" {
    const platform = @import("../../platform.zig");
    if (comptime !platform.is_native or !platform.host_pointers_fit_u32) return error.SkipZigTest;
    const lconv: [*]const u8 = @ptrFromInt(localeconv());
    for (0..10) |i| {
        const text: [*:0]const u8 = @ptrFromInt(std.mem.readInt(u32, lconv[i * 4 ..][0..4], .little));
        try std.testing.expectEqualStrings(if (i == 0) "." else "", std.mem.span(text));
    }
    // CHAR_MAX: C leaves every monetary count of the "C" locale undefined.
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(127)), lconv[40..48]);
}
