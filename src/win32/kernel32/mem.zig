//! KERNEL32 memory management functions.

const std = @import("std");
const trace = @import("../../trace.zig");
const runtime = @import("../../runtime.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const x86_memory = @import("../../x86/memory.zig");
const log = @import("../../log.zig");
const stub_common = @import("../shared.zig");
const state = @import("state.zig");

/// Access the shared guest memory global.
/// Implementation status: Fully implemented
pub inline fn guest_memory() ?*x86_memory.GuestMemory {
    return x86_memory.guest_memory;
}

// Re-export shared allocator functions from stub_common.
pub const raw_alloc = stub_common.raw_alloc;
pub const raw_realloc = stub_common.raw_realloc;
pub const raw_free = stub_common.raw_free;
pub const get_aligned_hint = stub_common.get_aligned_hint;

/// Reserves, commits, or changes the state of a region of pages in the virtual address space of the calling process.
/// Implementation status: Partially implemented (On WASM uses guest heap; on native uses mmap)
pub fn VirtualAlloc(lpAddress: usize, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(w32cc.WINAPI) usize {
    if (dwSize == 0x10000) {
        if (trace.enable_tracing) trace.print("\n\n>>> CAUGHT 64KB VIRTUALALLOC REQUEST <<<\n", .{});
        if (trace.enable_tracing) trace.print("Caller address: {x}\n\n", .{@returnAddress()});
    }

    // VirtualAlloc implementation starts here...
    if (trace.enable_tracing) trace.print("KERNEL32: VirtualAlloc(addr={x}, size={x}, type={x}, prot={x}) (caller={X})\n", .{ lpAddress, dwSize, flAllocationType, flProtect, @returnAddress() });

    const MEM_COMMIT = 0x1000;
    // PAGE_EXECUTE_* protections need executable memory mapping
    const needs_exec = (flProtect & 0xF0) != 0; // PAGE_EXECUTE (0x10), PAGE_EXECUTE_READ (0x20), PAGE_EXECUTE_READWRITE (0x40)

    if (lpAddress != 0) {
        if ((flAllocationType & MEM_COMMIT) != 0) {
            // Committing pages at an existing address: apply the requested protection.
            // MEM_RESERVE maps with PROT_NONE; MEM_COMMIT must enable read/write/exec.
            const platform = @import("../../platform.zig");
            const writable = (flProtect & 0x04) != 0 or (flProtect & 0x08) != 0 or
                (flProtect & 0x40) != 0 or (flProtect & 0x80) != 0;
            if (writable or needs_exec) {
                platform.mprotect(lpAddress, dwSize, true, writable, needs_exec) catch |err| {
                    log.err("VirtualAlloc(COMMIT): mprotect(addr=0x{X}, size={d}, writable={}, exec={}) failed: {t}", .{ lpAddress, dwSize, writable, needs_exec, err });
                    @import("error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
                    return 0;
                };
            }
            if (trace.enable_tracing) trace.print("KERNEL32: VirtualAlloc(COMMIT) -> {x}\n", .{lpAddress});
            return lpAddress;
        }
    }

    if (dwSize == 0) return 0;

    // On WASM: use guest heap allocator
    if (guest_memory()) |gmem| {
        // MSVC allocators require 64KB alignment on VirtualAlloc chunks
        const cursor = gmem.heap_cursor;
        const aligned_cursor = (cursor + 0xFFFF) & ~@as(u32, 0xFFFF);
        if (aligned_cursor > cursor) {
            gmem.heap_cursor = aligned_cursor;
        }

        const alloc_size: u32 = @intCast(@min(dwSize, 0xFFFFFFFF));
        // Round up to 64KB in 64-bit math: a guest dwSize near u32 max must
        // fail the allocation (guestAlloc returns 0), not overflow.
        const aligned_alloc_size: u32 = @intCast((@as(u64, alloc_size) + 0xFFFF) & ~@as(u64, 0xFFFF));
        const addr = gmem.guestAlloc(aligned_alloc_size);
        if (trace.enable_tracing) trace.print("KERNEL32: VirtualAlloc -> {x}\n", .{addr});
        return addr;
    }

    const platform = @import("../../platform.zig");
    const hint = get_aligned_hint(dwSize);

    const MEM_RESERVE = 0x2000;
    const is_reserve_only = (flAllocationType & MEM_RESERVE) != 0 and (flAllocationType & MEM_COMMIT) == 0;

    if (is_reserve_only) {
        // MEM_RESERVE without MEM_COMMIT: allocate the region as RW.
        // Windows would use PROT_NONE but that breaks apps that don't properly
        // commit pages (their writes fault). Using RW is safer for compatibility.
        const ptr = platform.mmap(@ptrFromInt(hint), dwSize, false, -1, 0, false, false) catch |err| {
            log.err("VirtualAlloc(reserve): mmap(size={d}) failed: {t}", .{ dwSize, err });
            return 0;
        };
        if (comptime platform.is_wasm) @memset(ptr, 0);
        vallocTrack(@intFromPtr(ptr.ptr), dwSize);
        if (trace.enable_tracing) trace.print("KERNEL32: VirtualAlloc -> {x} (reserved)\n", .{@intFromPtr(ptr.ptr)});
        return @intFromPtr(ptr.ptr);
    }

    // Allocate with extra padding: apps like Delphi's MakeObjectInstance
    // fill pages with trampoline stubs and may read metadata past the page
    // boundary into the next page. Providing an extra page prevents faults.
    const alloc_size = @max(dwSize, 0x2000); // at least 8KB
    const ptr = platform.mmap(@ptrFromInt(hint), alloc_size, needs_exec, -1, 0, false, false) catch |err| {
        log.err("VirtualAlloc: mmap(size={d}, exec={}) failed: {t}", .{ alloc_size, needs_exec, err });
        return 0;
    };
    if (comptime platform.is_wasm) @memset(ptr, 0);
    vallocTrack(@intFromPtr(ptr.ptr), alloc_size);

    if (trace.enable_tracing) trace.print("KERNEL32: VirtualAlloc -> {x}\n", .{@intFromPtr(ptr.ptr)});
    return @intFromPtr(ptr.ptr);
}

/// Releases, decommits, or releases and decommits a region of pages within the virtual address space of the calling process.
/// Implementation status: Partially implemented (On WASM zeroes translated guest memory; on native zeroes host memory)
pub fn VirtualFree(lpAddress: usize, dwSize: usize, dwFreeType: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: VirtualFree(addr={x}, size={x}, type={x})\n", .{ lpAddress, dwSize, dwFreeType });

    const MEM_DECOMMIT: u32 = 0x4000;
    const MEM_RELEASE: u32 = 0x8000;

    if (lpAddress == 0) return 0;

    if (guest_memory()) |gmem| {
        // On WASM, lpAddress is a guest virtual address, not a host pointer.
        // Wasmtime maps the whole process memory linearly, so casting a guest
        // VA to a host pointer and zeroing it would overwrite Zine's own
        // runtime memory. Translate through the guest memory instead.
        const guest_va: u32 = @truncate(lpAddress);

        if ((dwFreeType & MEM_DECOMMIT) != 0 and dwSize > 0) {
            // MEM_DECOMMIT: zero the pages to prevent stale data from being
            // reused when the region is recommitted. Delphi's FastMM relies on
            // decommitted pages being zeroed when recommitted.
            const page_start = guest_va & ~@as(u32, 0xFFF);
            const aligned_size = (dwSize + 0xFFF) & ~@as(usize, 0xFFF);
            const offset = page_start -% gmem.base_addr;
            if (offset < gmem.base.len) {
                const end: usize = @min(@as(usize, offset) + aligned_size, gmem.base.len);
                @memset(gmem.base[offset..end], 0);
            }
        } else if ((dwFreeType & MEM_RELEASE) != 0) {
            // MEM_RELEASE: zero the region. We can't easily return the pages
            // because we don't track allocation sizes, but zeroing prevents
            // stale data from being reused.
            if (dwSize > 0) {
                const offset = guest_va -% gmem.base_addr;
                if (offset < gmem.base.len) {
                    const end: usize = @min(@as(usize, offset) + dwSize, gmem.base.len);
                    @memset(gmem.base[offset..end], 0);
                }
            }
        }

        return 1;
    }

    // Native path: lpAddress is a real host pointer.
    if ((dwFreeType & MEM_DECOMMIT) != 0 and dwSize > 0) {
        // MEM_DECOMMIT: zero the pages to prevent stale data from being
        // reused when the region is recommitted. Delphi's FastMM relies on
        // decommitted pages being zeroed when recommitted.
        const page_start = lpAddress & ~@as(usize, 0xFFF);
        const aligned_size = (dwSize + 0xFFF) & ~@as(usize, 0xFFF);
        const ptr = @as([*]u8, @ptrFromInt(page_start));
        @memset(ptr[0..aligned_size], 0);
    } else if ((dwFreeType & MEM_RELEASE) != 0) {
        // MEM_RELEASE with dwSize==0 (the documented form) frees the
        // whole region: unmap it so VirtualAlloc's rolling hint and the
        // kernel mapping space stop growing. The hint never rewinds
        // (it must not hand back an address FastMM still models as the
        // old block), so freed ranges are a one-way leak of address
        // space only, bounded by actual VirtualAlloc churn.
        if (dwSize == 0) {
            vallocUnmapNative(lpAddress);
        } else {
            const ptr = @as([*]u8, @ptrFromInt(lpAddress));
            @memset(ptr[0..dwSize], 0);
        }
    }

    return 1;
}

/// Native VirtualAlloc regions, so MEM_RELEASE can unmap exactly what
/// VirtualAlloc mapped. Capped: past the cap, release only zeroes the region
/// (the mapping leaks, the table does not grow). Only the two heap-mapped forms
/// are recorded; hint ranges for other mmaps never enter this table.
const valloc_max_tracked = 1024;
const VallocRegion = struct { base: usize, len: usize };
var valloc_regions: [valloc_max_tracked]VallocRegion = @as([valloc_max_tracked]VallocRegion, @splat(.{ .base = 0, .len = 0 }));
var valloc_region_count: usize = 0;
var valloc_regions_mutex: runtime.Mutex = .{};

fn vallocTrack(base: usize, len: usize) void {
    valloc_regions_mutex.lock();
    defer valloc_regions_mutex.unlock();
    for (valloc_regions[0..valloc_region_count]) |r| {
        if (r.base == base) return; // already tracked; a duplicate would strand the first entry
    }
    if (valloc_region_count < valloc_max_tracked) {
        valloc_regions[valloc_region_count] = .{ .base = base, .len = len };
        valloc_region_count += 1;
        return;
    }
    // Table full: evict the oldest entry, or every later region would go
    // untracked and never be unmapped. The evicted region leaks its mapping,
    // but the table stays usable.
    const drop = valloc_max_tracked / 4;
    std.mem.copyForwards(VallocRegion, valloc_regions[0 .. valloc_max_tracked - drop], valloc_regions[drop..]);
    valloc_region_count -= drop;
    valloc_regions[valloc_region_count] = .{ .base = base, .len = len };
    valloc_region_count += 1;
}

fn vallocUnmapNative(lpAddress: usize) void {
    valloc_regions_mutex.lock();
    defer valloc_regions_mutex.unlock();
    for (valloc_regions[0..valloc_region_count], 0..) |r, i| {
        if (r.base == lpAddress and r.len > 0) {
            const last = valloc_region_count - 1;
            valloc_regions[i] = valloc_regions[last];
            valloc_regions[last] = .{ .base = 0, .len = 0 };
            valloc_region_count -= 1;
            const slice: []align(4096) u8 = @as([*]align(4096) u8, @ptrFromInt(r.base))[0..r.len];
            @import("../../platform.zig").munmap(slice);
            return;
        }
    }
}

/// Retrieves information about a range of pages in the virtual address space of the calling process.
/// Implementation status: Partially implemented (Returns hardcoded MEMORY_BASIC_INFORMATION)
pub fn VirtualQuery(lpAddress: usize, lpBuffer_ptr: usize, dwLength: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: VirtualQuery(addr={x})\n", .{lpAddress});

    if (lpBuffer_ptr != 0 and dwLength >= 28) {
        const mbi = @as(*align(1) w32.MEMORY_BASIC_INFORMATION, @ptrFromInt(trace.addr(lpBuffer_ptr)));
        const page_base = lpAddress & ~@as(usize, 0xFFF);
        var alloc_base: usize = page_base;
        var region_size: usize = 4096;
        var mem_type: u32 = w32.MEM_MAPPED;
        if (state.main_module) |mm| {
            const mm_base = if (state.main_module_handle != 0) state.main_module_handle else mm.image_base;
            if (lpAddress >= mm_base and lpAddress < mm_base + mm.mapped_memory.len) {
                alloc_base = mm_base;
                region_size = (mm_base + mm.mapped_memory.len) - page_base;
                mem_type = 0x1000000; // MEM_IMAGE
            }
        }
        if (mem_type != 0x1000000) {
            if (state.global_env) |genv| {
                if (genv.registry.moduleContaining(lpAddress)) |mod| {
                    const mod_base = if (mod.image_base != 0) mod.image_base else @intFromPtr(mod.mapped_memory.ptr);
                    alloc_base = mod_base;
                    region_size = (mod_base + mod.mapped_memory.len) - page_base;
                    mem_type = 0x1000000; // MEM_IMAGE
                }
            }
        }
        mbi.BaseAddress = @intCast(page_base);
        mbi.AllocationBase = @intCast(alloc_base);
        mbi.AllocationProtect = w32.PAGE_READWRITE;
        mbi.RegionSize = @intCast(region_size);
        mbi.State = w32.MEM_COMMIT;
        mbi.Protect = w32.PAGE_READWRITE;
        mbi.Type = mem_type;
        return 28;
    }
    return 0;
}

/// Creates a private heap object that can be used by the calling process.
/// Implementation status: Stub (Returns sentinel 0xDEADBEEF; allocation handled by shared allocator)
pub fn HeapCreate(flOptions: u32, dwInitialSize: usize, dwMaximumSize: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    _ = flOptions;
    _ = dwInitialSize;
    _ = dwMaximumSize;
    // Sentinel value; HeapAlloc uses win32HeapAlloc regardless of handle.
    return @ptrFromInt(0xDEADBEEF);
}

/// Destroys the specified heap object.
/// Implementation status: Stub
pub fn HeapDestroy(hHeap: ?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = hHeap;
    return 1;
}

/// Retrieves a handle to the default heap of the calling process.
/// Implementation status: Stub (Returns sentinel 0xDEADC0DE)
pub fn GetProcessHeap() callconv(w32cc.WINAPI) ?*anyopaque {
    if (trace.enable_tracing) trace.print("KERNEL32: GetProcessHeap()\n", .{});
    return @ptrFromInt(0xDEADC0DE);
}

/// Allocates a block of memory from a heap.
/// Implementation status: Partially implemented (Uses VirtualAlloc-backed win32HeapAlloc)
pub fn HeapAlloc(hHeap: ?*anyopaque, dwFlags: u32, dwBytes: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    _ = hHeap;
    _ = dwFlags;
    const result = win32HeapAlloc(dwBytes);
    if (trace.enable_tracing) trace.print("KERNEL32: HeapAlloc(size={d}) -> {x}\n", .{ dwBytes, if (result) |p| @intFromPtr(p) else 0 });
    return result;
}

/// Allocate from a VirtualAlloc-backed heap, separate from the zine internal
/// heap. This prevents Delphi's FastMM from confusing LocalAlloc/HeapAlloc
/// memory with its own VirtualAlloc pools.
var win32_heap_base: ?[*]u8 = null;
var win32_heap_pos: usize = 0;
var win32_heap_cap: usize = 0;

/// Guards the cursor above. HeapAlloc/LocalAlloc/GlobalAlloc are reachable
/// from every guest thread (Delphi's FastMM calls them per allocation), and
/// `win32_heap_pos += total` is a read-modify-write: two threads allocating
/// at once are handed the same block, and the 16-byte size header one writes
/// lands in memory the other is already using. Held across the new-chunk
/// mapping too, so two threads cannot pick the same hint range.
var win32_heap_mutex: runtime.Mutex = .{};

/// Freed win32-heap blocks (header+payload), capped so the free lists
/// stay bounded. Without reuse, a guest cycling HeapAlloc/HeapFree (Delphi
/// FastMM does this constantly) would advance the bump cursor forever. Ring
/// eviction when a class fills: evicted blocks stay mapped in their chunk, only
/// their reuse claim is lost.
const win32_free_cap: usize = 4096;
/// Per-class free stacks: classes 0..11 pop/push in O(1) at their own
/// cursor; class 12 (overflow) holds exact-size entries scanned linearly.
var win32_free_ptrs: [win32_free_cap]?[*]u8 = @as([win32_free_cap]?[*]u8, @splat(null));
var win32_free_totals: [win32_free_cap]usize = @as([win32_free_cap]usize, @splat(0));
var win32_free_counts: [win32_free_class_count]usize = @splat(0);
var win32_free_pos: usize = 0;
/// Overflow entries start here; classes 0..11 occupy `cap/13` slots each
/// (315 * 13 = 4095, one spare) so the per-class bound is structural.
const win32_free_per_class: usize = win32_free_cap / 13;
fn win32FreeClassBase(cls: usize) usize {
    return cls * win32_free_per_class;
}

/// Size classes over the pooled blocks above (same scheme as the guest
/// heap in `shared.zig`): class `c < 12` covers `(16 << c, 16 << (c+1)]`
/// total bytes (header included); class 12 is exact-size overflow.
/// Blocks are pooled and carved at their class size, and one stack per
/// class means a lookup pops its own class in O(1). `total` here is already
/// 16-byte aligned plus the 16-byte header, so the smallest class (16 B) still
/// covers it.
const win32_free_class_count: usize = 13;

inline fn win32FreeClass(total: usize) usize {
    if (total <= 16) return 0;
    const bit = @bitSizeOf(usize) - 1 - @clz(total -% 1);
    const cls = bit -% 3;
    return if (cls >= win32_free_class_count) win32_free_class_count - 1 else @intCast(cls);
}

inline fn win32ClassSize(cls: usize) usize {
    return @as(usize, 16) << @intCast(cls);
}

fn win32FreeToList(base: [*]u8, total: usize) void {
    const cls = win32FreeClass(total);
    const stored = if (cls < win32_free_class_count - 1) win32ClassSize(cls) else total;
    win32_heap_mutex.lock();
    defer win32_heap_mutex.unlock();
    var slot = win32_free_counts[cls];
    if (slot < win32_free_per_class) {
        win32_free_counts[cls] += 1;
    } else {
        slot = win32_free_pos % win32_free_per_class;
        win32_free_pos += 1;
    }
    win32_free_ptrs[win32FreeClassBase(cls) + slot] = base;
    win32_free_totals[win32FreeClassBase(cls) + slot] = stored;
}

/// Pops a freed block of exactly `want` bytes, or null. The caller holds
/// `win32_heap_mutex`.
fn win32PopFree(cls: usize, want: usize) ?[*]u8 {
    const count = win32_free_counts[cls];
    if (count == 0) return null;
    const ptrs = win32_free_ptrs[win32FreeClassBase(cls)..][0..count];
    const totals = win32_free_totals[win32FreeClassBase(cls)..][0..count];
    // Every entry of a size class matches; overflow blocks keep their size.
    const i = if (cls < win32_free_class_count - 1) count - 1 else std.mem.findScalar(usize, totals, want) orelse return null;
    const block = ptrs[i];
    ptrs[i] = ptrs[count - 1];
    totals[i] = totals[count - 1];
    win32_free_counts[cls] -= 1;
    return block;
}

/// Every block is zeroed, HEAP_ZERO_MEMORY or not: fresh chunks come zeroed
/// from the host and recycled blocks are cleared.
fn win32HeapAlloc(size: usize) ?*anyopaque {
    const actual = if (size == 0) @as(usize, 16) else size;
    const aligned = (std.math.add(usize, actual, 15) catch return null) & ~@as(usize, 15);
    const total = std.math.add(usize, aligned, 16) catch return null;

    if (guest_memory()) |_| {
        // On WASM, default to the shared guest heap (avoids out of bounds VM escapes).
        const ptr = raw_alloc(total) orelse return null;
        const header = @as(*usize, @ptrCast(@alignCast(ptr)));
        header.* = actual;
        const result = @as([*]u8, @ptrCast(ptr)) + 16;
        // guestAlloc automatically zeros memory
        return @ptrCast(result);
    }

    const cls = win32FreeClass(total);
    const want = if (cls < win32_free_class_count - 1) win32ClassSize(cls) else total;
    win32_heap_mutex.lock();
    defer win32_heap_mutex.unlock();
    if (win32PopFree(cls, want)) |block| {
        @memset(block[0..want], 0);
        const header = @as(*usize, @ptrCast(@alignCast(block)));
        header.* = actual;
        return @ptrCast(block + 16);
    }
    if (win32_heap_base == null or win32_heap_pos + want > win32_heap_cap) {
        // Allocate a new chunk via VirtualAlloc (MEM_COMMIT | MEM_RESERVE)
        // Uses the guest VirtualAlloc hint range so addresses are in the
        // same space as VirtualAlloc'd memory (expected by FastMM).
        const chunk = @max(want + 4096, 256 * 1024); // at least 256KB
        const hint = stub_common.get_aligned_hint(chunk);
        const platform = @import("../../platform.zig");
        const mem = platform.mmap(@ptrFromInt(hint), chunk, false, -1, 0, false, false) catch return null;
        if (comptime platform.is_wasm) @memset(mem, 0);
        win32_heap_base = mem.ptr;
        win32_heap_pos = 0;
        win32_heap_cap = chunk;
    }

    const ptr = win32_heap_base.? + win32_heap_pos;
    const header = @as(*usize, @ptrCast(@alignCast(ptr)));
    header.* = actual;
    win32_heap_pos += want;
    return @ptrCast(ptr + 16);
}

/// Reallocates a block of memory from a heap.
/// Implementation status: Partially implemented (copies from the Win32 heap header and frees the old block)
pub fn HeapReAlloc(hHeap: ?*anyopaque, dwFlags: u32, lpMem: ?*anyopaque, dwBytes: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    const old = lpMem orelse return null;
    // HeapAlloc has a 16-byte header; raw_realloc's 8-byte header belongs to malloc.
    const header: *usize = @ptrFromInt(@intFromPtr(old) - 16);
    const old_size = header.*;
    if (dwBytes <= old_size) {
        header.* = dwBytes;
        return old;
    }
    if (dwFlags & 0x10 != 0) return null; // HEAP_REALLOC_IN_PLACE_ONLY
    const result = win32HeapAlloc(dwBytes) orelse return null;
    const src: [*]const u8 = @ptrCast(old);
    const dst: [*]u8 = @ptrCast(result);
    @memcpy(dst[0..old_size], src[0..old_size]);
    _ = HeapFree(hHeap, 0, old);
    return result;
}

/// Frees a memory block allocated from a heap.
/// Implementation status: Partially implemented (exact-size reuse; see win32_free_*)
pub fn HeapFree(hHeap: ?*anyopaque, dwFlags: u32, lpMem: ?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = hHeap;
    _ = dwFlags;
    const old = lpMem orelse return 1;
    const addr = @intFromPtr(old);
    if (addr < 16) return 0;
    if (guest_memory()) |gmem| {
        // WASM: win32HeapAlloc's guest branch layers a 16-byte header on
        // raw_alloc(total), so the payload sits 24 bytes past the
        // 16-aligned guestAlloc block (raw_alloc's 8-byte header, then
        // this header, whose size field is at payload-16). Freeing must
        // start at the block (payload-24) with the guestAlloc size
        // (aligned + 16 win32 header + 16 raw_alloc reservation):
        // guestFreeSized ignores non-16-aligned offsets, so freeing at
        // payload-16 would leak every block on wasm32/wasm64.
        const header = @as(*const usize, @ptrCast(@alignCast(@as([*]const u8, @ptrFromInt(addr - 16)))));
        const actual = header.*;
        const aligned = (actual + 15) & ~@as(usize, 15);
        const base_ptr = @intFromPtr(gmem.base.ptr);
        const block_host = addr - 24;
        if (block_host >= base_ptr and block_host < base_ptr + gmem.base.len) {
            const guest_va = gmem.base_addr +% @as(u32, @intCast(block_host - base_ptr));
            const tot: usize = aligned + 32;
            gmem.guestFreeSized(guest_va, @intCast(@min(tot, 0xFFFFFFFF)));
        }
        return 1;
    }
    const header = @as(*const usize, @ptrCast(@alignCast(@as([*]const u8, @ptrFromInt(addr - 16)))));
    const actual = header.*;
    const aligned = (actual + 15) & ~@as(usize, 15);
    win32FreeToList(@ptrFromInt(addr - 16), aligned + 16);
    return 1;
}

/// Allocates the specified number of bytes from the local heap.
/// Implementation status: Partially implemented (Uses VirtualAlloc-backed win32HeapAlloc)
pub fn LocalAlloc(uFlags: u32, uBytes: usize) callconv(w32cc.WINAPI) ?*anyopaque {
    _ = uFlags;
    const result = win32HeapAlloc(uBytes);
    if (trace.enable_tracing) trace.print("KERNEL32: LocalAlloc(size={d}) -> {x}\n", .{ uBytes, if (result) |p| @intFromPtr(p) else 0 });
    return result;
}

/// Frees the specified local memory object and invalidates its handle.
/// Implementation status: Partially implemented (recycles via HeapFree)
pub fn LocalFree(hMem: ?*anyopaque) callconv(w32cc.WINAPI) ?*anyopaque {
    if (hMem) |p| _ = HeapFree(null, 0, p);
    return null;
}

/// Locks a local memory object and returns a pointer to the first byte.
/// Implementation status: Stub (Returns handle; assumes LMEM_FIXED)
pub fn LocalLock(hMem: usize) callconv(w32cc.WINAPI) usize {
    // For LMEM_FIXED, the handle IS the pointer
    return hMem;
}

/// Decrements the lock count associated with a memory object.
/// Implementation status: Stub
pub fn LocalUnlock(hMem: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMem;
    return 0;
}

/// Retrieves the current size of the specified local memory object.
/// Implementation status: Partially implemented (Reads size from win32HeapAlloc header)
pub fn LocalSize(hMem: usize) callconv(w32cc.WINAPI) usize {
    if (hMem < 16) return 0;
    // hMem is a guest VA; win32HeapAlloc stores the size in the 16 bytes
    // before the returned pointer.
    const header = @as(*const usize, @ptrFromInt(trace.addr(hMem - 16)));
    return header.*;
}

/// Changes the size or the attributes of a specified local memory object.
/// Implementation status: Partially implemented (uses the same header as LocalAlloc)
pub fn LocalReAlloc(hMem: usize, uBytes: usize, uFlags: u32) callconv(w32cc.WINAPI) usize {
    const ptr = if (hMem == 0)
        LocalAlloc(uFlags, uBytes)
    else
        HeapReAlloc(null, if (uFlags & 0x40 != 0) 0x08 else 0, @ptrFromInt(trace.addr(hMem)), uBytes);
    const result = ptr orelse {
        @import("error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0;
    };
    return stub_common.hostToGuest(@intFromPtr(result));
}

/// Retrieves information about the system's current usage of both physical and virtual memory.
/// Implementation status: Partially implemented (Returns hardcoded MEMORYSTATUS)
pub fn GlobalMemoryStatus(lpBuffer: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: GlobalMemoryStatus()\n", .{});
    if (lpBuffer != 0) {
        // lpBuffer is a guest VA (usize param, not auto-translated). An
        // untranslated write would leave the guest's struct uninitialized, and
        // LINK computes its heap limit from it (LNK1102 "out of memory").
        const status = @as(*w32.MEMORYSTATUS, @ptrFromInt(trace.addr(lpBuffer)));
        status.* = .{
            .dwMemoryLoad = 50,
            .dwTotalPhys = 1024 * 1024 * 1024,
            .dwAvailPhys = 512 * 1024 * 1024,
            .dwTotalPageFile = 1024 * 1024 * 1024,
            .dwAvailPageFile = 512 * 1024 * 1024,
            .dwTotalVirtual = 2048 * 1024 * 1024,
            .dwAvailVirtual = 1024 * 1024 * 1024,
        };
    }
}

/// Allocates the specified number of bytes from the global heap.
/// Implementation status: Partially implemented (Uses shared raw_alloc)
pub fn GlobalAlloc(uFlags: u32, dwBytes: usize) callconv(w32cc.WINAPI) usize {
    _ = uFlags;
    const ret_addr = @returnAddress();
    const ptr = raw_alloc(dwBytes) orelse return 0;
    // usize return: hand back a guest VA, not the raw host pointer, so the
    // guest dereferences its own address space (HeapAlloc gets this via the
    // thunk's pointer reverse-translation; GlobalAlloc's usize return does not).
    const guest_va = stub_common.hostToGuest(@intFromPtr(ptr));
    if (trace.enable_tracing) trace.print("KERNEL32: GlobalAlloc(size={d}) = {x} (guest {x}, from {x})\n", .{ dwBytes, @intFromPtr(ptr), guest_va, ret_addr });
    return guest_va;
}

/// Frees the specified global memory object and invalidates its handle.
/// Implementation status: Partially implemented (recycles via raw_free)
pub fn GlobalFree(hMem: usize) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: GlobalFree({x})\n", .{hMem});
    if (hMem != 0) raw_free(@ptrFromInt(trace.addr(hMem)));
    return 0; // Success (NULL handle)
}

/// Locks a global memory object and returns a pointer to the first byte.
/// Implementation status: Stub (Returns handle; assumes GMEM_FIXED)
pub fn GlobalLock(hMem: usize) callconv(w32cc.WINAPI) usize {
    // For GMEM_FIXED, the handle IS the pointer
    return hMem;
}

/// The lock count and the flags of a memory object, also LocalFlags: none of a fixed one.
/// Implementation status: Fully implemented
pub fn GlobalFlags(hMem: usize) callconv(w32cc.WINAPI) u32 {
    return if (hMem == 0) 0x8000 else 0; // GMEM_INVALID_HANDLE
}

/// Implementation status: Stub (the size of a free block that is always there)
pub fn HeapCompact(hHeap: usize, dwFlags: u32) callconv(w32cc.WINAPI) u32 {
    _ = .{ hHeap, dwFlags };
    return 0x10_0000;
}

/// Decrements the lock count associated with a memory object.
/// Implementation status: Stub
pub fn GlobalUnlock(hMem: usize) callconv(w32cc.WINAPI) i32 {
    _ = hMem;
    return 0;
}

/// Retrieves the current size of the specified global memory object.
/// Implementation status: Partially implemented (Reads size from shared allocator header)
pub fn GlobalSize(hMem: usize) callconv(w32cc.WINAPI) usize {
    if (hMem < 8) return 0;
    // raw_alloc stores size in the 8 bytes before the returned pointer; hMem
    // is a guest VA, so translate before reading.
    const header = @as(*const usize, @ptrFromInt(trace.addr(hMem - 8)));
    return header.*;
}

/// Changes the size or attributes of a specified global memory object.
/// Implementation status: Partially implemented (Uses shared raw_realloc)
pub fn GlobalReAlloc(hMem: usize, dwBytes: usize, uFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = uFlags;
    if (hMem == 0) {
        const ptr = raw_alloc(dwBytes) orelse return 0;
        return stub_common.hostToGuest(@intFromPtr(ptr));
    }
    // hMem is a guest VA; raw_realloc expects a host pointer.
    const ptr = raw_realloc(@ptrFromInt(trace.addr(hMem)), dwBytes) orelse return 0;
    return stub_common.hostToGuest(@intFromPtr(ptr));
}

/// Changes the protection on a region of committed pages.
/// Implementation status: Stub (Pretends old protection was PAGE_READWRITE)
pub fn VirtualProtect(lpAddress: usize, dwSize: usize, flNewProtect: u32, lpflOldProtect: usize) callconv(w32cc.WINAPI) i32 {
    _ = dwSize;
    if (trace.enable_tracing) trace.print("KERNEL32: VirtualProtect(addr={x}, prot={x})\n", .{ lpAddress, flNewProtect });

    // SMC Check: Detect elevation to EXECUTE protection tiers mimicking hardware trapping
    const needs_exec = (flNewProtect & 0xF0) != 0;
    if (needs_exec) {
        if (stub_common.smc_invalidate_cache) |cb| cb();
    }

    // Write old protection value (pretend everything was PAGE_READWRITE)
    if (lpflOldProtect != 0) {
        // lpflOldProtect is a guest VA (usize param, not auto-translated).
        @as(*u32, @ptrFromInt(trace.addr(lpflOldProtect))).* = w32.PAGE_READWRITE;
    }
    return 1; // TRUE
}

/// Flushes the instruction cache for the specified process.
pub fn FlushInstructionCache(hProcess: usize, lpBaseAddress: usize, dwSize: usize) callconv(w32cc.WINAPI) i32 {
    _ = hProcess;
    _ = lpBaseAddress;
    _ = dwSize;
    if (trace.enable_tracing) trace.print("KERNEL32: FlushInstructionCache()\n", .{});
    if (stub_common.smc_invalidate_cache) |cb| cb();
    return 1; // TRUE
}

/// Retrieves the handle associated with the specified pointer to a global memory block.
/// Implementation status: Stub (Returns pointer; assumes GMEM_FIXED)
pub fn GlobalHandle(pMem: usize) callconv(w32cc.WINAPI) usize {
    // For GMEM_FIXED allocations (which we always use), the handle IS the pointer
    return pMem;
}

test "heap and local reallocations preserve data and their allocation headers" {
    const testing = std.testing;
    // This test drives last-error to a sentinel; restore it so a later test
    // that reads last-error without setting it first is not order-coupled.
    const saved_error = @import("error.zig").GetLastError();
    defer @import("error.zig").SetLastError(saved_error);
    const old = HeapAlloc(null, 0, 4) orelse return error.OutOfMemory;
    @memcpy(@as([*]u8, @ptrCast(old))[0..4], "data");
    const grown = HeapReAlloc(null, 0x08, old, 32) orelse return error.OutOfMemory;
    try testing.expectEqualStrings("data", @as([*]const u8, @ptrCast(grown))[0..4]);
    try testing.expectEqual(@as(usize, 32), LocalSize(stub_common.hostToGuest(@intFromPtr(grown))));
    try testing.expectEqualSlices(u8, &(@as([28]u8, @splat(0))), @as([*]const u8, @ptrCast(grown))[4..32]);
    @import("error.zig").SetLastError(0x1234);
    try testing.expect(HeapReAlloc(null, 0x10, grown, 64) == null);
    try testing.expectEqual(@as(u32, 0x1234), @import("error.zig").GetLastError());
    try testing.expectEqualStrings("data", @as([*]const u8, @ptrCast(grown))[0..4]);
    const local = LocalAlloc(0, 4) orelse return error.OutOfMemory;
    @memcpy(@as([*]u8, @ptrCast(local))[0..4], "test");
    const resized = LocalReAlloc(stub_common.hostToGuest(@intFromPtr(local)), 16, 0x40);
    try testing.expect(resized != 0);
    try testing.expectEqual(@as(usize, 16), LocalSize(resized));
    try testing.expectEqualStrings("test", @as([*]const u8, @ptrFromInt(trace.addr(resized)))[0..4]);
}

test "HeapFree recycles the block for the next same-size HeapAlloc" {
    const testing = std.testing;
    const a = HeapAlloc(null, 0, 24) orelse return error.OutOfMemory;
    @memset(@as([*]u8, @ptrCast(a))[0..24], 0xAB);
    try testing.expectEqual(@as(i32, 1), HeapFree(null, 0, a));
    const b = HeapAlloc(null, 0, 24) orelse return error.OutOfMemory;
    try testing.expectEqual(@intFromPtr(a), @intFromPtr(b));
    try testing.expectEqualSlices(u8, &(@as([24]u8, @splat(0))), @as([*]const u8, @ptrCast(b))[0..24]);
    _ = HeapFree(null, 0, b);
    const c = HeapAlloc(null, 0, 8) orelse return error.OutOfMemory;
    const d = HeapReAlloc(null, 0, c, 64) orelse return error.OutOfMemory;
    const e = HeapAlloc(null, 0, 8) orelse return error.OutOfMemory;
    try testing.expectEqual(@intFromPtr(c), @intFromPtr(e));
    _ = HeapFree(null, 0, d);
    _ = HeapFree(null, 0, e);
    try testing.expectEqual(@as(i32, 1), HeapFree(null, 0, null));
    try testing.expectEqual(@as(i32, 0), HeapFree(null, 0, @ptrFromInt(8)));
}

test "HeapFree on guest memory returns the block to the guest heap" {
    // Pin the wasm guest-heap layout: win32HeapAlloc layers its 16-byte
    // header on raw_alloc, so the payload is 24 bytes past the
    // 16-aligned guestAlloc block. HeapFree must free that block (not
    // payload-16, which guestFreeSized rejects as misaligned) or every
    // guest heap block leaks on wasm32/wasm64.
    const testing = std.testing;
    const backing = try std.testing.allocator.alloc(u8, 8192);
    defer std.testing.allocator.free(backing);
    const base_off = @intFromPtr(backing.ptr) & 4095;
    const buf = backing[4096 -| base_off..][0..4096];
    var gmem = x86_memory.GuestMemory{ .base = buf, .base_addr = 0x10000, .heap_start = 64, .heap_cursor = 64 };
    const saved = x86_memory.guest_memory;
    defer x86_memory.guest_memory = saved;
    x86_memory.guest_memory = &gmem;

    const a = HeapAlloc(null, 0, 24) orelse return error.OutOfMemory;
    const block_off = @intFromPtr(a) - @intFromPtr(buf.ptr) - 24;
    try testing.expectEqual(@as(usize, 64), block_off);
    @memset(@as([*]u8, @ptrCast(a))[0..24], 0xAB);
    try testing.expectEqual(@as(i32, 1), HeapFree(null, 0, a));
    const cursor_after_free = gmem.heap_cursor;
    const b = HeapAlloc(null, 0, 24) orelse return error.OutOfMemory;
    try testing.expectEqual(@intFromPtr(a), @intFromPtr(b));
    try testing.expectEqual(cursor_after_free, gmem.heap_cursor);
    _ = HeapFree(null, 0, b);
}
