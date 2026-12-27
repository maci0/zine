const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const platform = @import("../../platform.zig");
const log = @import("../../log.zig");
const kernel32_error = @import("error.zig");
const builtin = @import("builtin");
const text_utils = @import("../../text_utils.zig");
const thread_limits = @import("../thread_limits.zig");

/// Reported when a named-object create opens an existing object instead of creating it.
const ERROR_ALREADY_EXISTS: u32 = 183;
const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_INVALID_HANDLE: u32 = 6;
const ERROR_INVALID_PARAMETER: u32 = 87;
const ERROR_NOT_OWNER: u32 = 288;
const ERROR_TOO_MANY_POSTS: u32 = 298;

/// Poll interval for cross-thread waits (charged to virtual clock when active).
const wait_poll_ns: u64 = std.time.ns_per_ms;

const INFINITE: u32 = 0xFFFFFFFF;
const WAIT_ABANDONED: u32 = 0x80;
const WAIT_TIMEOUT: u32 = 258;

/// When a guest wait gives up.
const Deadline = struct {
    /// Null for INFINITE (avoids ~49.7-day wrap from now + 0xFFFFFFFF).
    at_ns: ?i128,

    fn init(milliseconds: u32) Deadline {
        if (milliseconds == INFINITE) return .{ .at_ns = null };
        const now = runtime.monoNanoTimestamp();
        // Align simulated waits to whole ms so poll count depends only on timeout.
        const start = if (runtime.useVirtualClock()) now - @mod(now, std.time.ns_per_ms) else now;
        return .{ .at_ns = start + @as(i128, milliseconds) * std.time.ns_per_ms };
    }

    /// Time left to block, zero once expired, null for INFINITE.
    fn left(self: Deadline) ?u64 {
        const at = self.at_ns orelse return null;
        return @intCast(@max(0, at - runtime.monoNanoTimestamp()));
    }
};

/// --- Interlocked operations ---
/// Implementation status: Partially implemented
pub fn InterlockedIncrement(lpAddend: *i32) callconv(w32cc.WINAPI) i32 {
    return @atomicRmw(i32, lpAddend, .Add, 1, .seq_cst) + 1;
}

pub fn InterlockedDecrement(lpAddend: *i32) callconv(w32cc.WINAPI) i32 {
    return @atomicRmw(i32, lpAddend, .Sub, 1, .seq_cst) - 1;
}

// Critical Sections
// Win32 CRITICAL_SECTIONs are RECURSIVE: the same thread can enter
// multiple times without deadlocking. We track owner thread + recursion count.

const MAX_CRITICAL_SECTIONS = 256;
/// Sentinel stored in `CriticalSection.owner` when entered on the single-thread
/// fast path (avoids a `gettid` syscall). On transition to multithreaded mode,
/// matches `thread_limits.main_thread_id` so recursive enter/leave stays intact.
const SINGLE_THREAD_OWNER: std.Thread.Id = std.math.maxInt(std.Thread.Id);

const CriticalSection = struct {
    mutex: runtime.Mutex = .{},
    owner: std.atomic.Value(std.Thread.Id) = std.atomic.Value(std.Thread.Id).init(0),
    /// Atomic like `owner` (read/updated lock-free on recursive enter/leave;
    /// mirrors `MutexData.recursion`).
    recursion: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    addr: usize = 0,
    /// Threads blocked on `mutex`. They dropped `cs_table_mutex` with the
    /// slot pointer in hand, so DeleteCriticalSection must not `cs.* = .{}`
    /// while one of them still uses it: that would zero the slot mutex under a
    /// holder and let the next enter in beside it. Touched only under
    /// `cs_table_mutex`.
    users: u32 = 0,
    /// Set when a delete arrived while `users` was nonzero. The last user out
    /// resets the slot, so the address is not reusable until then.
    deleted: bool = false,

    /// Records `tid` as the owner. It holds `mutex`.
    fn own(self: *CriticalSection, tid: std.Thread.Id) void {
        self.owner.store(tid, .monotonic);
        self.recursion.store(1, .release);
    }
};

var cs_table: [MAX_CRITICAL_SECTIONS]CriticalSection = @splat(.{});
var cs_table_mutex: runtime.Mutex = .{};

/// Open-addressed hash index (`addr -> cs_table` slot, prompt §5.1, load <= 0.5,
/// multiplicative Fibonacci hash + backward-shift deletion, matching `gdi32/state.zig`).
/// Replaces O(256) scans over ~12 KiB of `cs_table` on every Enter/LeaveCriticalSection
/// with O(1) probes. Verifies `cs_table[idx].addr == addr and !deleted` before trusting
/// any slot so wholesale test table restores stay safe.
const CsIndex = struct {
    const slot_count = MAX_CRITICAL_SECTIONS * 2;
    const mask = slot_count - 1;
    var slots: [slot_count]?u16 = @splat(null);

    inline fn home(addr: usize) usize {
        const shift: u6 = @intCast(64 - @as(u32, @ctz(@as(u32, slot_count))));
        return @intCast((@as(u64, @truncate(addr)) *% 0x9E3779B97F4A7C15) >> shift);
    }

    inline fn names(idx: usize, addr: usize) bool {
        return idx < MAX_CRITICAL_SECTIONS and cs_table[idx].addr == addr and !cs_table[idx].deleted;
    }

    inline fn live(idx: usize) bool {
        return idx < MAX_CRITICAL_SECTIONS and cs_table[idx].addr != 0 and !cs_table[idx].deleted;
    }

    fn find(addr: usize) ?usize {
        var probe = home(addr);
        for (0..slot_count) |_| {
            const idx = slots[probe] orelse break;
            if (names(idx, addr)) return idx;
            probe = (probe + 1) & mask;
        }
        return null;
    }

    fn put(addr: usize, idx: usize) void {
        var probe = home(addr);
        for (0..slot_count) |_| {
            const cur = slots[probe];
            if (cur == null or cur.? == idx or !live(cur.?) or names(cur.?, addr)) {
                slots[probe] = @intCast(idx);
                return;
            }
            probe = (probe + 1) & mask;
        }
    }

    fn remove(addr: usize, idx: usize) void {
        var hole = home(addr);
        for (0..slot_count) |_| {
            if ((slots[hole] orelse return) == idx) break;
            hole = (hole + 1) & mask;
        } else return;

        var scan = (hole + 1) & mask;
        for (0..slot_count) |_| {
            const resident = slots[scan] orelse break;
            if (!live(resident)) {
                slots[scan] = null;
            } else if (((scan -% home(cs_table[resident].addr)) & mask) >= ((scan -% hole) & mask)) {
                slots[hole] = resident;
                hole = scan;
            }
            scan = (scan + 1) & mask;
        }
        slots[hole] = null;
    }
};

/// The slot of the section at `addr`, claimed on first use. Caller holds
/// `cs_table_mutex` (or is on the single-thread fast path).
fn findOrCreateCSLocked(addr: usize) ?*CriticalSection {
    if (CsIndex.find(addr)) |idx| return &cs_table[idx];
    // Fallback scan handles tests that wholesale-restore `cs_table` without
    // resetting `CsIndex`, and locates a free slot in the same pass.
    var free_idx: ?usize = null;
    for (&cs_table, 0..) |*cs, i| {
        if (cs.addr == addr and !cs.deleted) {
            CsIndex.put(addr, i);
            return cs;
        }
        if (free_idx == null and cs.addr == 0) free_idx = i;
    }
    const idx = free_idx orelse return null;
    cs_table[idx] = .{ .addr = addr };
    CsIndex.put(addr, idx);
    return &cs_table[idx];
}

/// Drops one pin (`users`). The last user of a slot that was deleted while in
/// use frees it, which is the reset `DeleteCriticalSection` deferred.
fn releaseCS(cs: *CriticalSection) void {
    cs_table_mutex.lock();
    defer cs_table_mutex.unlock();
    cs.users -= 1;
    if (cs.deleted and cs.users == 0) cs.* = .{};
}

/// Implementation status: Partially implemented
pub fn InitializeCriticalSection(lpCriticalSection: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: InitializeCriticalSection({x})\n", .{lpCriticalSection});
    if (lpCriticalSection == 0) return;
    if (thread_limits.isSingleThreaded()) {
        _ = findOrCreateCSLocked(lpCriticalSection);
        return;
    }
    cs_table_mutex.lock();
    defer cs_table_mutex.unlock();
    _ = findOrCreateCSLocked(lpCriticalSection);
}

/// Implementation status: Partially implemented
pub fn EnterCriticalSection(lpCriticalSection: usize) callconv(w32cc.WINAPI) void {
    if (lpCriticalSection == 0) return;
    if (thread_limits.isSingleThreaded()) {
        const cs = findOrCreateCSLocked(lpCriticalSection) orelse return;
        const rec = cs.recursion.load(.monotonic);
        if (rec == 0) {
            _ = cs.mutex.tryLock();
            cs.owner.store(SINGLE_THREAD_OWNER, .monotonic);
            cs.recursion.store(1, .release);
        } else {
            cs.recursion.store(rec + 1, .monotonic);
        }
        return;
    }
    const tid = runtime.currentThreadId();
    cs_table_mutex.lock();
    const cs = findOrCreateCSLocked(lpCriticalSection) orelse return cs_table_mutex.unlock();
    const owner = cs.owner.load(.monotonic);
    if (owner == tid or (owner == SINGLE_THREAD_OWNER and tid == thread_limits.main_thread_id.load(.acquire))) {
        if (owner == SINGLE_THREAD_OWNER) cs.owner.store(tid, .monotonic);
        // Recursive entry: same thread, just bump count. Only the owner
        // touches this counter on this path, but Leave's release path
        // stores 0 under no lock after the final decrement, so atomic
        // ops keep the pair race-free.
        _ = cs.recursion.fetchAdd(1, .acq_rel);
        return cs_table_mutex.unlock();
    }
    // A free section is taken without leaving the table lock; only a thread
    // that has to block pins the slot.
    if (cs.mutex.tryLock()) {
        cs.own(tid);
        return cs_table_mutex.unlock();
    }
    cs.users += 1;
    cs_table_mutex.unlock();
    cs.mutex.lock();
    cs.own(tid);
    releaseCS(cs);
}

/// Implementation status: Partially implemented
pub fn LeaveCriticalSection(lpCriticalSection: usize) callconv(w32cc.WINAPI) void {
    if (lpCriticalSection == 0) return;
    if (thread_limits.isSingleThreaded()) {
        const cs = findOrCreateCSLocked(lpCriticalSection) orelse return;
        const rec = cs.recursion.load(.monotonic);
        if (rec > 1) {
            cs.recursion.store(rec - 1, .monotonic);
        } else {
            cs.owner.store(0, .monotonic);
            cs.recursion.store(0, .release);
            _ = cs.mutex.release();
        }
        return;
    }
    cs_table_mutex.lock();
    const cs = findOrCreateCSLocked(lpCriticalSection) orelse return cs_table_mutex.unlock();
    if (cs.recursion.load(.acquire) > 1) {
        _ = cs.recursion.fetchSub(1, .acq_rel);
        return cs_table_mutex.unlock();
    }
    cs.owner.store(0, .monotonic);
    cs.recursion.store(0, .release);
    const parked = cs.mutex.release();
    cs_table_mutex.unlock();
    // Last: the woken thread takes the table lock to drop its pin. Slots are
    // never freed, so a stale wake is harmless.
    if (parked) cs.mutex.wake();
}

/// Implementation status: Partially implemented
pub fn DeleteCriticalSection(lpCriticalSection: usize) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: DeleteCriticalSection({x})\n", .{lpCriticalSection});
    if (lpCriticalSection == 0) return;
    const single = thread_limits.isSingleThreaded();
    if (!single) cs_table_mutex.lock();
    defer if (!single) cs_table_mutex.unlock();
    const idx = CsIndex.find(lpCriticalSection) orelse blk: {
        for (&cs_table, 0..) |*cs, i| {
            if (cs.addr == lpCriticalSection and !cs.deleted) break :blk i;
        }
        return;
    };
    const cs = &cs_table[idx];
    // Mark deleted/clear before `CsIndex.remove` so backward-shift sees the
    // slot as dead and keeps probes compact.
    if (cs.users > 0) {
        cs.deleted = true;
    } else {
        cs.* = .{};
    }
    CsIndex.remove(lpCriticalSection, idx);
}

// Slim reader/writer locks. The guest's word, which starts as 0, counts the
// readers, or is `srw_exclusive`.

const srw_exclusive = std.math.maxInt(u32);
var srw_mutex: runtime.Mutex = .{};
var srw_released: runtime.Condition = .{};

/// Implementation status: Fully implemented
pub fn InitializeSRWLock(lock: *align(1) u32) callconv(w32cc.WINAPI) void {
    lock.* = 0;
}

/// Implementation status: Fully implemented
pub fn AcquireSRWLockExclusive(lock: *align(1) u32) callconv(w32cc.WINAPI) void {
    acquireSrw(lock, 0, srw_exclusive);
}

/// Implementation status: Fully implemented
pub fn AcquireSRWLockShared(lock: *align(1) u32) callconv(w32cc.WINAPI) void {
    acquireSrw(lock, srw_exclusive - 2, 1);
}

/// Adds `change` once the lock is `most` or less.
fn acquireSrw(lock: *align(1) u32, most: u32, change: u32) void {
    srw_mutex.lock();
    defer srw_mutex.unlock();
    while (lock.* > most) {
        // A thread here runs to its end inside CreateThread, so no other can
        // release the lock.
        if (comptime builtin.os.tag == .wasi) return;
        srw_released.wait(&srw_mutex, null);
    }
    lock.* += change;
}

/// Releases a lock of either kind.
/// Implementation status: Fully implemented
pub fn ReleaseSRWLock(lock: *align(1) u32) callconv(w32cc.WINAPI) void {
    srw_mutex.lock();
    defer srw_mutex.unlock();
    lock.* = if (lock.* == srw_exclusive) 0 else lock.* -| 1;
    if (lock.* == 0) srw_released.broadcast();
}

test "SRW locks admit readers together and a writer alone" {
    const Guest = struct {
        lock: u32 = 0xAA,
        count: u32 = 0,
        fn write(guest: *@This()) void {
            for (0..2000) |_| {
                AcquireSRWLockExclusive(&guest.lock);
                defer ReleaseSRWLock(&guest.lock);
                const seen = @atomicLoad(u32, &guest.count, .monotonic);
                std.atomic.spinLoopHint();
                @atomicStore(u32, &guest.count, seen + 1, .monotonic);
            }
        }
    };
    var guest: Guest = .{};
    InitializeSRWLock(&guest.lock);
    AcquireSRWLockShared(&guest.lock);
    AcquireSRWLockShared(&guest.lock); // Another reader's.
    const writers = [_]std.Thread{ try .spawn(.{}, Guest.write, .{&guest}), try .spawn(.{}, Guest.write, .{&guest}) };
    ReleaseSRWLock(&guest.lock);
    try std.testing.expectEqual(0, @atomicLoad(u32, &guest.count, .monotonic));
    ReleaseSRWLock(&guest.lock);
    for (writers) |writer| writer.join();
    try std.testing.expectEqual(4000, guest.count);
    try std.testing.expectEqual(0, guest.lock);
}

// Kernel Object Registry
// Unified handle table for Events, Mutexes, and Semaphores.
// WaitForSingleObject/WaitForMultipleObjects dispatch on object type.

const MAX_KERNEL_OBJECTS = 128;

const KernelObjectType = enum { event, mutex, semaphore };

/// One wait on an event, listed in `EventData.waiters` from the first check
/// that failed until it returns.
const Waiter = struct {
    node: std.DoublyLinkedList.Node = .{},
    /// The place of the event among the handles of the wait.
    index: u32 = 0,
    pulse: *Pulse,
};

/// How PulseEvent releases a wait: it names the wait itself, so one that
/// starts later cannot take the release. A wait on several events shares it.
const Pulse = struct {
    /// Index of the event whose pulse released the wait, or one of these.
    state: std.atomic.Value(u32) = .init(none),
    const none = std.math.maxInt(u32);
    const over = none - 1;

    /// Whether this call released the wait.
    fn release(self: *Pulse, index: u32) bool {
        return self.state.cmpxchgStrong(none, index, .acq_rel, .acquire) == null;
    }
    /// Index of the event that released the wait, or null to end it so that
    /// no later pulse does.
    fn finish(self: *Pulse) ?u32 {
        return self.state.cmpxchgStrong(none, over, .acq_rel, .acquire);
    }
};

const EventData = struct {
    manual_reset: bool = false,
    signaled: bool = false,
    mutex: runtime.Mutex = .{},
    cond: runtime.Condition = .{},
    /// The waits on this event, oldest first. Guarded by `mutex`.
    waiters: std.DoublyLinkedList = .{},

    fn ready(self: *const EventData) bool {
        return self.signaled;
    }
    fn consume(self: *EventData) void {
        if (!self.manual_reset) self.signaled = false; // Auto-reset
    }
};

const MutexData = struct {
    inner: runtime.Mutex = .{},
    /// Ownership is read before `inner` is taken (the recursive-entry check)
    /// and written after it, so it carries its own atomicity rather than
    /// borrowing the lock the recursive path does not hold.
    owner: std.atomic.Value(std.Thread.Id) = std.atomic.Value(std.Thread.Id).init(0),
    recursion: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Set when the owning thread exited; the next owner is told and clears
    /// it. Guarded by `inner`.
    abandoned: bool = false,

    /// Bumps the recursion count when the calling thread already owns it.
    fn reenter(self: *MutexData) bool {
        if (self.owner.load(.acquire) != runtime.currentThreadId()) return false;
        _ = self.recursion.fetchAdd(1, .acq_rel);
        return true;
    }
    /// Records the calling thread as owner, after it took `inner`.
    fn own(self: *MutexData) void {
        self.owner.store(runtime.currentThreadId(), .release);
        self.recursion.store(1, .release);
    }
    /// Undoes one acquisition. Null while others remain, else whether a thread
    /// is parked on `inner`: the caller passes that to `wake`.
    fn release(self: *MutexData) ?bool {
        if (self.recursion.load(.acquire) > 1) {
            _ = self.recursion.fetchSub(1, .acq_rel);
            return null;
        }
        self.owner.store(0, .release);
        self.recursion.store(0, .release);
        return self.inner.release();
    }
    fn wake(self: *MutexData, released: ?bool) void {
        if (released orelse return) self.inner.wake();
        runtime.object_signaled.broadcast();
    }
};

const SemaphoreData = struct {
    mutex: runtime.Mutex = .{},
    cond: runtime.Condition = .{},
    count: i32 = 0,
    max_count: i32 = 1,

    fn ready(self: *const SemaphoreData) bool {
        return self.count > 0;
    }
    fn consume(self: *SemaphoreData) void {
        self.count -= 1;
    }
    /// Wakes waiters for `units` just added, once `mutex` is released.
    fn wake(self: *SemaphoreData, units: i32) void {
        if (units <= 0) return;
        if (units == 1) self.cond.signal() else self.cond.broadcast();
        runtime.object_signaled.broadcast();
    }
};

const KernelObject = struct {
    handle: usize = 0,
    obj_type: KernelObjectType = .event,
    /// In-flight users: every `getKernelObject` pins the slot, and the
    /// caller must `releaseKernelObject` when done. `closeKernelObject`
    /// only marks the slot closing (`handle` cleared, unreachable by new
    /// lookups); the `ko.* = .{}` reset that frees the slot for reuse
    /// waits until the last user drops. Without this a CloseHandle racing a
    /// wait would zero the live object, and a fresh create could land in the
    /// slot the waiter still blocks on. Plain `u32` under
    /// `kernel_objects_mutex`: inc/dec/reset all happen there.
    users: u32 = 0,
    /// Open handles naming this object. A named create/open of an existing
    /// object hands out another handle (here, the same handle value), so
    /// closing one handle must not free the object while another is still
    /// open: the second close is the one that releases it. Counted under
    /// `kernel_objects_mutex` like `users`.
    refs: u32 = 0,
    name: [128]u8 = @splat(0),
    name_len: u8 = 0,
    event: EventData = .{},
    mutex_obj: MutexData = .{},
    semaphore: SemaphoreData = .{},
};

var kernel_objects: [MAX_KERNEL_OBJECTS]KernelObject = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));
/// Sequence half of a slot-derived kernel handle. The low bits are the
/// slot index (see kernelHandleForSlot); this counter only keeps
/// successive occupants of one slot distinct, so CloseHandle on a stale
/// value cannot alias the slot's next object after a full wrap.
var next_kernel_handle: usize = 0xE0000001;

/// Handle for slot `i`: high sequence bits from the counter, low bits the
/// index. A bare counter handle wraps after 2^32 create/close cycles and
/// then names whichever live slot holds the recycled value; the slot
/// index keeps live handles distinct by construction.
fn kernelHandleForSlot(i: usize) usize {
    const seq = @atomicRmw(usize, &next_kernel_handle, .Add, 1, .monotonic);
    return (seq & ~@as(usize, 0xFFFF)) | @as(usize, @intCast(i + 1));
}

/// Serializes every scan and mutation of `kernel_objects`. A guest thread
/// creating events while another closes one would otherwise race the free-slot
/// scan: two creators can claim the same slot (one `ko.* = .{}` reset landing
/// inside the other's object) and both hand out the same synthetic handle.
var kernel_objects_mutex: runtime.Mutex = .{};

/// Creation parameters, applied under `kernel_objects_mutex`, so a concurrent
/// opener of the same name never sees a half-initialized object.
const KernelObjectInit = union(KernelObjectType) {
    event: struct { manual_reset: bool, signaled: bool },
    mutex: struct { owned: bool },
    semaphore: struct { count: i32, max_count: i32 },
};

/// Claims a free slot. The caller holds `kernel_objects_mutex`.
fn claimSlotLocked(params: KernelObjectInit) ?*KernelObject {
    for (&kernel_objects, 0..) |*ko, i| {
        // A closed slot (`handle == 0`) with users still pinned is not
        // free: resetting it would hand its storage to the new object
        // while the old waiter is still blocked on it.
        if (ko.handle != 0 or ko.users != 0) continue;
        ko.* = .{ .obj_type = params, .handle = kernelHandleForSlot(i), .refs = 1 };
        switch (params) {
            .event => |event| {
                ko.event.manual_reset = event.manual_reset;
                ko.event.signaled = event.signaled;
            },
            .mutex => |mutex| if (mutex.owned) {
                ko.mutex_obj.inner.lock();
                ko.mutex_obj.own();
            },
            .semaphore => |semaphore| {
                ko.semaphore.count = semaphore.count;
                ko.semaphore.max_count = semaphore.max_count;
            },
        }
        return ko;
    }
    return null;
}

/// Look up a kernel object by handle and pin its slot against reuse.
/// Every caller must pair a non-null result with `releaseKernelObject`
/// once it stops touching the object; the returned `*KernelObject` is
/// valid until then even if a concurrent thread closes the handle.
/// Used by WaitForSingleObject/WaitForMultipleObjects.
pub fn getKernelObject(handle: usize) ?*KernelObject {
    kernel_objects_mutex.lock();
    defer kernel_objects_mutex.unlock();
    const ko = findObjectLocked(handle) orelse return null;
    ko.users += 1;
    return ko;
}

/// The caller holds `kernel_objects_mutex`, and pins the object to use it
/// after unlocking.
fn findObjectLocked(handle: usize) ?*KernelObject {
    if (handle == 0) return null; // Free slots carry it.
    return for (&kernel_objects) |*ko| {
        if (ko.handle == handle) break ko;
    } else null;
}

/// Pins the object of `obj_type` that `handle` names. For any other handle the
/// calling API fails with ERROR_INVALID_HANDLE.
fn pinObject(handle: usize, obj_type: KernelObjectType) ?*KernelObject {
    if (getKernelObject(handle)) |ko| {
        if (ko.obj_type == obj_type) return ko;
        releaseKernelObject(ko);
    }
    kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
    return null;
}

/// Drops one pin taken by `getKernelObject`. When the last user of a
/// closed slot drops, the slot is reset and reusable.
pub fn releaseKernelObject(ko: *KernelObject) void {
    kernel_objects_mutex.lock();
    defer kernel_objects_mutex.unlock();
    ko.users -= 1;
    if (ko.users == 0 and ko.handle == 0) ko.* = .{};
}

/// Unpinned lookup for callers that only read the handle value itself and
/// touch nothing else (tests); never safe for dereferencing the object.
pub fn findKernelObject(handle: usize) ?*KernelObject {
    kernel_objects_mutex.lock();
    defer kernel_objects_mutex.unlock();
    return findObjectLocked(handle);
}

/// Release a kernel object handle via CloseHandle. Returns true when the
/// handle belonged to this registry. One close drops one reference: a
/// named object opened twice stays live (and findable by name) until its
/// last handle closes. The final close frees its name lookup immediately;
/// the slot reset waits for in-flight users (see `KernelObject.users`),
/// so a waiter blocked on the object is not operating on a slot a new
/// create has already recycled.
pub fn closeKernelObject(handle: usize) bool {
    if (handle == 0) return false;
    kernel_objects_mutex.lock();
    defer kernel_objects_mutex.unlock();
    for (&kernel_objects) |*ko| {
        if (ko.handle == handle) {
            if (ko.refs > 1) {
                ko.refs -= 1;
                return true;
            }
            ko.refs = 0;
            ko.handle = 0;
            if (ko.users == 0) ko.* = .{};
            return true;
        }
    }
    return false;
}

/// Object names share one namespace whatever the object type.
fn findByNameLocked(name: []const u8) ?*KernelObject {
    for (&kernel_objects) |*ko| {
        if (ko.handle == 0) continue;
        // Named-object identity is case-insensitive (like filenames and
        // file mappings): "GLOBAL\CAFÉ" and "global\cafe\u{0301}" name
        // one object. Byte equality would split NFC/NFD and upper/lower pairs.
        if (text_utils.eqlIgnoreCaseName(ko.name[0..ko.name_len], name)) return ko;
    }
    return null;
}

/// The part of `name` an object stores and lookups compare. A longer name
/// keeps only its truncated form, so a repeat of it still resolves to the
/// first object. Cut on a UTF-8 boundary: a raw byte cut can leave a lead byte
/// whose continuation bytes the next lookup never sees.
fn storedName(name: []const u8) []const u8 {
    return text_utils.truncateUtf8(name, 127);
}

const max_name_units = 260; // MAX_PATH

/// The name at `lpName`, a string of `Unit`s or null, as UTF-8.
fn objectName(comptime Unit: type, lpName: usize, buf: *[max_name_units * 3]u8) []const u8 {
    if (lpName == 0) return "";
    if (Unit == u8) return trace.c_span(lpName);
    const wide = trace.c_span_w(lpName);
    return buf[0..std.unicode.wtf16LeToWtf8(buf, wide[0..@min(wide.len, max_name_units)])];
}

/// Creates a kernel object and returns its handle, or 0 when the table is
/// full. A guest `lpName` that names a live object of this type opens that one
/// instead: it gains a reference, keeps its state, and the call reports
/// ERROR_ALREADY_EXISTS. A name another type holds fails with
/// ERROR_INVALID_HANDLE. Finding and creating share one lock, so two
/// concurrent creators cannot allocate two objects under one name.
fn createKernelObject(comptime Unit: type, lpName: usize, params: KernelObjectInit) usize {
    var name_buf: [max_name_units * 3]u8 = undefined;
    const name = storedName(objectName(Unit, lpName, &name_buf));
    if (trace.enable_tracing) trace.print("KERNEL32: create {t} '{s}'\n", .{ params, name });
    if (lpName != 0 and name.len == 0) return 0;
    const ko, const created = found: {
        kernel_objects_mutex.lock();
        defer kernel_objects_mutex.unlock();
        if (name.len != 0) if (findByNameLocked(name)) |existing| {
            if (existing.obj_type != params) {
                kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
                return 0;
            }
            existing.refs += 1;
            break :found .{ existing, false };
        };
        const ko = claimSlotLocked(params) orelse return 0;
        @memcpy(ko.name[0..name.len], name);
        ko.name_len = @intCast(name.len);
        break :found .{ ko, true };
    };
    // Cleared on a real create: guests detect a second instance by reading the
    // error of a create that succeeded.
    kernel32_error.SetLastError(if (created) 0 else ERROR_ALREADY_EXISTS);
    return ko.handle;
}

/// Opens the live object of `obj_type` named `name`, taking a reference.
/// Returns 0 with the last error set when there is none.
fn openNamed(comptime Unit: type, obj_type: KernelObjectType, lpName: usize) usize {
    var name_buf: [max_name_units * 3]u8 = undefined;
    const name = objectName(Unit, lpName, &name_buf);
    if (trace.enable_tracing) trace.print("KERNEL32: open {t} '{s}'\n", .{ obj_type, name });
    kernel_objects_mutex.lock();
    defer kernel_objects_mutex.unlock();
    const found = if (name.len != 0) findByNameLocked(storedName(name)) else null;
    if (found) |ko| if (ko.obj_type == obj_type) {
        ko.refs += 1;
        return ko.handle;
    };
    kernel32_error.SetLastError(if (found == null) ERROR_FILE_NOT_FOUND else ERROR_INVALID_HANDLE);
    return 0;
}

// Events

/// CreateEventA: Creates or opens a named or unnamed event object.
/// A second create of a live name opens the existing event: its manual-
/// reset and signaled state survive, and the call reports
/// ERROR_ALREADY_EXISTS so the caller can tell a retry from a fresh create.
/// Implementation status: Partially implemented
pub fn CreateEventA(lpEventAttributes: usize, bManualReset: i32, bInitialState: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpEventAttributes;
    return createEvent(u8, bManualReset, bInitialState, lpName);
}

/// Unicode twin of `CreateEventA`.
/// Implementation status: Partially implemented
pub fn CreateEventW(lpEventAttributes: usize, bManualReset: i32, bInitialState: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpEventAttributes;
    return createEvent(u16, bManualReset, bInitialState, lpName);
}

fn createEvent(comptime Unit: type, bManualReset: i32, bInitialState: i32, lpName: usize) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: CreateEvent(manual={d}, initial={d})\n", .{ bManualReset, bInitialState });

    return createKernelObject(Unit, lpName, .{ .event = .{ .manual_reset = bManualReset != 0, .signaled = bInitialState != 0 } });
}

/// SetEvent: Sets the specified event object to the signaled state.
/// Implementation status: Partially implemented
pub fn SetEvent(hEvent: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: SetEvent({x})\n", .{hEvent});
    const ko = pinObject(hEvent, .event) orelse return 0;
    defer releaseKernelObject(ko);
    signalEvent(&ko.event);
    return 1;
}

fn signalEvent(event: *EventData) void {
    event.mutex.lock();
    event.signaled = true;
    // Mark parked manual-reset waiters satisfied before unlocking, so a
    // subsequent ResetEvent cannot undo a wake that SetEvent already granted.
    if (event.manual_reset) {
        var next = event.waiters.first;
        while (next) |node| : (next = node.next) {
            const waiter: *Waiter = @fieldParentPtr("node", node);
            _ = waiter.pulse.release(waiter.index);
        }
    }
    event.mutex.unlock();
    // Wake after unlocking, so the woken thread does not block on the lock.
    if (event.manual_reset) event.cond.broadcast() else event.cond.signal();
    runtime.object_signaled.broadcast();
}

/// ResetEvent: Resets the specified event object to the nonsignaled state.
/// Implementation status: Partially implemented
pub fn ResetEvent(hEvent: usize) callconv(w32cc.WINAPI) i32 {
    const ko = pinObject(hEvent, .event) orelse return 0;
    defer releaseKernelObject(ko);
    ko.event.mutex.lock();
    defer ko.event.mutex.unlock();
    ko.event.signaled = false;
    return 1;
}

/// PulseEvent: Releases the waits on an event, all of them or for an auto-reset
/// event one, and leaves it nonsignaled.
/// Implementation status: Partially implemented (does not reach a wait for all
/// of several objects, nor MsgWaitForMultipleObjects)
pub fn PulseEvent(hEvent: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: PulseEvent({x})\n", .{hEvent});
    const ko = pinObject(hEvent, .event) orelse return 0;
    defer releaseKernelObject(ko);
    const event = &ko.event;
    {
        event.mutex.lock();
        defer event.mutex.unlock();
        // A wait that an earlier SetEvent released may not have run yet.
        var left: usize = if (event.manual_reset) std.math.maxInt(usize) else @as(usize, 1) + @intFromBool(event.signaled);
        event.signaled = false;
        var next = event.waiters.first;
        while (next) |node| : (next = node.next) {
            if (left == 0) break;
            const waiter: *Waiter = @fieldParentPtr("node", node);
            left -= @intFromBool(waiter.pulse.release(waiter.index));
        }
    }
    event.cond.broadcast();
    runtime.object_signaled.broadcast();
    return 1;
}

/// OpenEventA: Opens an existing named event object.
/// Implementation status: Partially implemented
pub fn OpenEventA(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u8, .event, lpName);
}

/// Unicode twin of `OpenEventA`.
/// Implementation status: Partially implemented
pub fn OpenEventW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u16, .event, lpName);
}

// WaitForSingleObject / WaitForMultipleObjects

/// WAIT_OBJECT_0 = 0, WAIT_TIMEOUT = 258
/// Implementation status: Partially implemented
pub fn WaitForSingleObject(hHandle: usize, dwMilliseconds: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: WaitForSingleObject({x}, {d})\n", .{ hHandle, dwMilliseconds });

    // First, as most waits name one: thread and process handles come from
    // other ranges, and looking those up takes two more locks.
    if (getKernelObject(hHandle)) |ko| {
        defer releaseKernelObject(ko);
        return waitOnKernelObject(ko, dwMilliseconds);
    }

    const process = @import("process.zig");
    if (hHandle == 0) return waitFailed(ERROR_INVALID_HANDLE); // Free process and thread slots carry it.
    if (process.getChildProc(hHandle)) |cp| {
        defer process.releaseChildProc(cp);
        if (comptime platform.is_native) {
            if (cp.child) |_| {
                if (cp.exitCode() == null) {
                    // Poll with the caller's timeout instead of blocking
                    // forever in child.wait: a guest polling a long-lived
                    // helper with WaitForSingleObject(h, 0) must get
                    // WAIT_TIMEOUT, not hang. Reap via the shared WNOHANG
                    // pass once the deadline passes with no exit.
                    const deadline = Deadline.init(dwMilliseconds);
                    // Poll path needs the WNOHANG reaper (Linux); elsewhere
                    // fall through to the blocking wait below.
                    if (comptime builtin.target.os.tag == .linux) {
                        while (cp.exitCode() == null) {
                            process.reapExitedChildren();
                            if (cp.exitCode() != null) break;
                            const left = deadline.left();
                            if (left == 0) return WAIT_TIMEOUT;
                            if (runtime.advanceVirtualClock(wait_poll_ns)) continue;
                            const pid = if (cp.child) |child| child.id else null;
                            parkOnChild(pid orelse -1, left orelse max_child_park_ns);
                        }
                    }
                    if (cp.exitCode() == null) {
                        // Another waiter may already hold the blocking reap;
                        // polling above already returned WAIT_TIMEOUT for a
                        // finite wait, so a lost claim here means the holder is
                        // finishing. Report the timeout rather than reap the
                        // same pid twice.
                        const claimed = process.takeChildForWait(cp) orelse return 258;
                        var owned = claimed;
                        const result = owned.wait(runtime.io()) catch |err| {
                            // The child may still be running unreaped. Report
                            // the failure and leave the exit code unset.
                            process.restoreChild(cp, owned);
                            log.err("WaitForSingleObject(child): reaping child failed: {t}", .{err});
                            @import("error.zig").SetLastError(6); // ERROR_INVALID_HANDLE
                            return 0xFFFFFFFF; // WAIT_FAILED
                        };
                        process.releaseChild(cp, owned.id, switch (result) {
                            .exited => |code| @as(u32, code),
                            else => 1,
                        });
                    }
                }
                return 0; // WAIT_OBJECT_0
            }
        }
    }

    if (process.getThreadInfo(hHandle)) |ti| {
        defer process.releaseThreadInfoRef(ti);
        if (comptime platform.is_native) {
            // Wait until the deadline instead of joining unconditionally:
            // WaitForSingleObject(thread, 0) must report WAIT_TIMEOUT for a
            // running thread, not block. The registry hands the thread over
            // under its lock; the join itself runs outside it so the joined
            // thread's exit path can still reach the registry.
            const deadline = Deadline.init(dwMilliseconds);
            while (true) {
                const seen = runtime.object_signaled.current();
                if (!ti.isRunning()) break;
                const left = deadline.left();
                if (left == 0) return WAIT_TIMEOUT;
                if (!runtime.advanceVirtualClock(wait_poll_ns)) runtime.object_signaled.park(seen, left);
            }
            if (process.takeThreadForJoin(ti)) |thread| thread.join();
        } else if (ti.isRunning()) {
            // On WASM a thread runs to its end synchronously, unless it is
            // still suspended.
            return WAIT_TIMEOUT;
        }
        return 0; // WAIT_OBJECT_0
    }

    // Not a child, thread, kernel object, or (above) a reaped child: the
    // handle names nothing waitable. Real Windows returns WAIT_FAILED
    // (0xFFFFFFFF) with ERROR_INVALID_HANDLE; WAIT_OBJECT_0 would mean that the
    // wait succeeded.
    log.err("WaitForSingleObject: unknown handle {x}", .{hHandle});
    return waitFailed(ERROR_INVALID_HANDLE);
}

fn waitFailed(last_error: u32) u32 {
    kernel32_error.SetLastError(last_error);
    return 0xFFFFFFFF; // WAIT_FAILED
}

/// Longest uninterrupted park on a child: the reaper runs again after it even
/// if the host never reports the exit.
const max_child_park_ns: u64 = std.time.ns_per_s;

/// Blocks until host process `pid` exits or `left_ns` passes, without reaping
/// it. A process the host cannot open (reaped meanwhile, or a kernel without
/// pidfd) falls back to one poll interval. Raw syscalls for the reason
/// `runtime.pauseOrAdvance` gives.
fn parkOnChild(pid: i32, left_ns: u64) void {
    const linux = std.os.linux;
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return runtime.pauseOrAdvance(wait_poll_ns);
    const pidfd: i32 = @intCast(rc);
    defer _ = linux.close(pidfd);
    var fds = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    const ms = @min(left_ns, max_child_park_ns) / std.time.ns_per_ms;
    // Round up, so the last slice does not degrade into zero-timeout polls.
    _ = linux.poll(&fds, fds.len, @intCast(ms + 1));
}

/// Wait on a kernel object with timeout.
fn waitOnKernelObject(ko: *KernelObject, dwMilliseconds: u32) u32 {
    const acquired = switch (ko.obj_type) {
        .event => waitUntilReady(&ko.event, dwMilliseconds),
        .semaphore => waitUntilReady(&ko.semaphore, dwMilliseconds),
        .mutex => waitForMutex(&ko.mutex_obj, dwMilliseconds),
    };
    if (!acquired) return WAIT_TIMEOUT;
    return if (takeAbandoned(ko)) WAIT_ABANDONED else 0; // WAIT_OBJECT_0
}

/// Whether `ko` is a mutex, just acquired by the calling thread, whose previous
/// owner exited without releasing it. Reported to one owner.
fn takeAbandoned(ko: *KernelObject) bool {
    if (ko.obj_type != .mutex or !ko.mutex_obj.abandoned) return false;
    ko.mutex_obj.abandoned = false;
    return true;
}

fn takeAbandonedHandle(handle: usize) bool {
    const ko = getKernelObject(handle) orelse return false;
    defer releaseKernelObject(ko);
    return takeAbandoned(ko);
}

/// Blocks until `obj` (an event or semaphore) is signalled, then consumes the
/// signal. False when the timeout expired first.
fn waitUntilReady(obj: anytype, dwMilliseconds: u32) bool {
    obj.mutex.lock();
    defer obj.mutex.unlock();
    return waitUntilReadyLocked(obj, dwMilliseconds);
}

/// Same as `waitUntilReady`, with `obj.mutex` already held by the caller.
fn waitUntilReadyLocked(obj: anytype, dwMilliseconds: u32) bool {
    if (!obj.ready()) {
        if (dwMilliseconds == 0) return false;
        const deadline = Deadline.init(dwMilliseconds);
        var pulse: Pulse = .{};
        var waiter: Waiter = .{ .pulse = &pulse };
        const is_event = @TypeOf(obj) == *EventData;
        if (is_event) obj.waiters.append(&waiter.node);
        defer if (is_event) obj.waiters.remove(&waiter.node);
        while (!obj.ready()) {
            if (dwMilliseconds != INFINITE and runtime.useVirtualClock()) {
                // The poll interval is charged to the virtual clock; the
                // spin count is then a function of the timeout, not of host
                // speed.
                obj.mutex.unlock();
                runtime.pauseOrAdvance(wait_poll_ns);
                obj.mutex.lock();
            } else {
                obj.cond.wait(&obj.mutex, deadline.left());
            }
            // First, so that a released wait leaves the signal to another.
            if (pulse.state.load(.acquire) != Pulse.none) return true;
            // Re-check under the lock before the deadline: a signal that
            // landed while this thread was off the lock must not race it into
            // a spurious WAIT_TIMEOUT.
            if (!obj.ready() and deadline.left() == 0) return false;
        }
    }
    obj.consume();
    return true;
}

/// Atomically signals `hObjectToSignal` and waits on `hObjectToWaitOn`.
/// Holding the target event/semaphore lock across a mutex release prevents a
/// racing thread from setting and resetting the event before this thread enters
/// the wait queue (lost wakeup on Win32 condition-variable barriers).
/// Implementation status: Partially implemented (never alertable)
pub fn SignalObjectAndWait(hObjectToSignal: usize, hObjectToWaitOn: usize, dwMilliseconds: u32, bAlertable: i32) callconv(w32cc.WINAPI) u32 {
    _ = bAlertable;
    if (hObjectToSignal != hObjectToWaitOn) {
        if (getKernelObject(hObjectToSignal)) |sig_ko| {
            defer releaseKernelObject(sig_ko);
            if (sig_ko.obj_type == .mutex) {
                if (getKernelObject(hObjectToWaitOn)) |wait_ko| {
                    defer releaseKernelObject(wait_ko);
                    if (wait_ko.obj_type == .event or wait_ko.obj_type == .semaphore) {
                        if (sig_ko.mutex_obj.owner.load(.acquire) != runtime.currentThreadId()) {
                            return waitFailed(ERROR_NOT_OWNER);
                        }
                        if (wait_ko.obj_type == .event) {
                            wait_ko.event.mutex.lock();
                            defer wait_ko.event.mutex.unlock();
                            const released = sig_ko.mutex_obj.release();
                            sig_ko.mutex_obj.wake(released);
                            return if (waitUntilReadyLocked(&wait_ko.event, dwMilliseconds)) 0 else WAIT_TIMEOUT;
                        } else {
                            wait_ko.semaphore.mutex.lock();
                            defer wait_ko.semaphore.mutex.unlock();
                            const released = sig_ko.mutex_obj.release();
                            sig_ko.mutex_obj.wake(released);
                            return if (waitUntilReadyLocked(&wait_ko.semaphore, dwMilliseconds)) 0 else WAIT_TIMEOUT;
                        }
                    }
                }
            }
        }
    }
    if (SetEvent(hObjectToSignal) == 0 and
        ReleaseMutex(hObjectToSignal) == 0 and
        ReleaseSemaphore(hObjectToSignal, 1, 0) == 0) return 0xFFFFFFFF; // WAIT_FAILED
    return WaitForSingleObject(hObjectToWaitOn, dwMilliseconds);
}

/// Blocks until the calling thread owns `mutex`. A finite timeout is a deadline
/// on the monotonic clock: a mutex held elsewhere must report WAIT_TIMEOUT
/// rather than block the guest forever.
fn waitForMutex(mutex: *MutexData, dwMilliseconds: u32) bool {
    if (mutex.reenter()) return true;
    if (dwMilliseconds == INFINITE) {
        mutex.inner.lock();
    } else {
        const deadline = Deadline.init(dwMilliseconds);
        while (!mutex.inner.tryLock()) {
            if (dwMilliseconds == 0) return false; // Polls once.
            const left = deadline.left().?;
            if (left == 0) return false;
            if (runtime.advanceVirtualClock(wait_poll_ns)) continue;
            if (mutex.inner.lockTimeout(left)) break;
        }
    }
    mutex.own();
    return true;
}

/// Whether the process or thread `handle` names has ended, which signals it
/// for good. Null when it names neither.
fn hasExited(handle: usize) ?bool {
    const process = @import("process.zig");
    if (handle == 0) return null; // Free slots carry it.
    if (process.getThreadInfo(handle)) |ti| {
        defer process.releaseThreadInfoRef(ti);
        return !ti.isRunning();
    }
    const cp = process.getChildProc(handle) orelse return null;
    defer process.releaseChildProc(cp);
    if (cp.exitCode() == null) process.reapExitedChildren();
    return cp.exitCode() != null;
}

/// Non-blocking attempt to acquire a sync object. Returns true if acquired.
fn tryAcquire(handle: usize) bool {
    const ko = getKernelObject(handle) orelse return hasExited(handle) orelse false; // Unknown handle is not signaled
    defer releaseKernelObject(ko);
    // Not waitOnKernelObject for a mutex: a zero wait there reads the guest
    // clock, which steps a virtual one.
    if (ko.obj_type != .mutex) return waitOnKernelObject(ko, 0) == 0;
    if (ko.mutex_obj.reenter()) return true;
    if (!ko.mutex_obj.inner.tryLock()) return false;
    ko.mutex_obj.own();
    return true;
}

/// Check if a sync object is signaled without acquiring it.
fn isSignaled(handle: usize) bool {
    const ko = getKernelObject(handle) orelse return hasExited(handle) orelse false;
    defer releaseKernelObject(ko);
    // Each flag is written under its own object lock by the setter, so the
    // poll has to read it under that lock too.
    return switch (ko.obj_type) {
        inline .event, .semaphore => |tag| blk: {
            const obj = &@field(ko, @tagName(tag));
            obj.mutex.lock();
            defer obj.mutex.unlock();
            break :blk obj.ready();
        },
        .mutex => blk: {
            const owner = ko.mutex_obj.owner.load(.acquire);
            break :blk owner == 0 or owner == runtime.currentThreadId();
        },
    };
}

/// Undo one successful `tryAcquire` from a failed WAIT_ALL pass: give the
/// taken unit back (semaphore count, mutex recursion/ownership, auto-reset
/// event signal) so the caller can retry the whole set. Manual-reset events,
/// process and thread handles consumed nothing, so they need no undo. Without
/// the rollback a failed WAIT_ALL would keep part of its set, which breaks
/// Win32's all-or-nothing wait and takes semaphore units / mutex ownership from
/// other waiters.
fn undoAcquire(handle: usize) void {
    const ko = getKernelObject(handle) orelse return;
    defer releaseKernelObject(ko);
    switch (ko.obj_type) {
        // Signals again: a waiter that looked while the unit was taken is
        // parked and would otherwise sleep through its return.
        .event => if (!ko.event.manual_reset) signalEvent(&ko.event),
        .mutex => ko.mutex_obj.wake(ko.mutex_obj.release()),
        .semaphore => {
            ko.semaphore.mutex.lock();
            ko.semaphore.count += 1;
            ko.semaphore.mutex.unlock();
            ko.semaphore.wake(1);
        },
    }
}

/// WaitForMultipleObjects: Waits until one or all of the specified objects are signaled.
/// Implementation status: Partially implemented (a wait for all does not see
/// PulseEvent)
pub fn WaitForMultipleObjects(nCount: u32, lpHandles: usize, bWaitAll: i32, dwMilliseconds: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: WaitForMultipleObjects(n={d}, all={d}, ms={d})\n", .{ nCount, bWaitAll, dwMilliseconds });

    if (nCount == 0 or nCount > 64 or lpHandles == 0) return waitFailed(ERROR_INVALID_PARAMETER); // MAXIMUM_WAIT_OBJECTS
    const handles = @as([*]align(1) const u32, @ptrFromInt(trace.addr(lpHandles)))[0..nCount];

    // Timeout is a monotonic-clock deadline (same as WaitForSingleObject),
    // not an iteration count.
    const deadline = Deadline.init(dwMilliseconds);

    // Every change of an object to signaled reaches `object_signaled`, but for
    // the exit of a process that the host cannot watch: a set naming one is
    // re-checked every poll interval.
    const process = @import("process.zig");
    var poll = false;
    for (handles) |h| {
        if (hasExited(h) != null) {
            poll = process.exitNeedsPolling(h) or poll;
        } else if (findKernelObject(h) == null) {
            return waitFailed(ERROR_INVALID_HANDLE);
        }
    }

    // Listed for PulseEvent once the first look found nothing signaled.
    var pulse: Pulse = .{};
    var listed = false;
    var waiters: [64]Waiter = undefined;
    var events: [64]?*KernelObject = undefined;
    defer if (listed) for (events[0..nCount], waiters[0..nCount]) |pinned, *waiter| {
        const ko = pinned orelse continue;
        ko.event.mutex.lock();
        ko.event.waiters.remove(&waiter.node);
        ko.event.mutex.unlock();
        releaseKernelObject(ko);
    };

    while (true) {
        const seen = runtime.object_signaled.current();
        var raced = false;
        if (bWaitAll == 0 or nCount == 1) {
            // Wait for ANY: poll each handle, return first signaled
            if (pulse.state.load(.acquire) != Pulse.none) return pulse.finish().?;
            for (handles, 0..) |h, i| {
                if (!tryAcquire(h)) continue;
                if (pulse.finish()) |released_by| {
                    undoAcquire(h);
                    return released_by;
                }
                return @as(u32, @intCast(i)) + if (takeAbandonedHandle(h)) WAIT_ABANDONED else 0;
            }
            if (!listed and dwMilliseconds != 0) {
                listed = true;
                for (handles, events[0..nCount], waiters[0..nCount], 0..) |h, *pinned, *waiter, i| {
                    pinned.* = null;
                    const ko = getKernelObject(h) orelse continue;
                    if (ko.obj_type != .event) {
                        releaseKernelObject(ko);
                        continue;
                    }
                    pinned.* = ko;
                    waiter.* = .{ .index = @intCast(i), .pulse = &pulse };
                    ko.event.mutex.lock();
                    defer ko.event.mutex.unlock();
                    ko.event.waiters.append(&waiter.node);
                }
            }
        } else if (for (handles) |h| {
            if (!isSignaled(h)) break false;
        } else true) {
            // Wait for ALL: acquire-or-rollback, once every object looks
            // signaled. A competitor can still take one between check and
            // acquire. Acquiring in order and undoing the prefix on failure
            // keeps the wait all-or-nothing.
            const acquired = for (handles, 0..) |h, i| {
                if (!tryAcquire(h)) break i;
            } else {
                var abandoned = false;
                for (handles) |h| abandoned = takeAbandonedHandle(h) or abandoned;
                return if (abandoned) WAIT_ABANDONED else 0;
            };
            for (handles[0..acquired]) |h| undoAcquire(h);
            raced = true;
        }
        if (dwMilliseconds == 0) return WAIT_TIMEOUT;
        const left = deadline.left();
        if (left == 0) return pulse.finish() orelse WAIT_TIMEOUT;
        if (raced or poll) {
            // A rollback itself signaled, so parking would return at once.
            runtime.pauseOrAdvance(wait_poll_ns);
        } else if (!runtime.advanceVirtualClock(wait_poll_ns)) {
            runtime.object_signaled.park(seen, left);
        }
    }
}

// Thread Local Storage
// Per-thread TLS using thread ID as key

var tls_mutex: runtime.Mutex = .{};
var tls_next: u32 = 0;
const MAX_TLS_SLOTS = 64;
/// Slots handed out by TlsAlloc and not yet returned by TlsFree. Without reuse
/// a guest cycling alloc/free would exhaust all 64 slots.
var tls_in_use: [MAX_TLS_SLOTS]bool = @as([MAX_TLS_SLOTS]bool, @splat(false));
/// One entry per host thread that runs guest code: every slot in
/// process.zig's guest thread registry, plus the main thread the guest
/// starts on. The two tables describe the same population, so with a smaller
/// one a guest with enough live threads would find this table full.
const MAX_TLS_THREADS = thread_limits.MAX_GUEST_THREADS + 1;

const TlsThreadEntry = struct {
    thread_id: u64 = 0,
    slots: [MAX_TLS_SLOTS]usize = @splat(0),
};

var tls_threads: [MAX_TLS_THREADS]TlsThreadEntry = @splat(.{});
/// Set while slot 0 holds values written on the single-thread fast path.
var tls_single_used: bool = false;

/// The entry handed to a thread the table has no room for. Reads see zero and
/// writes are dropped, as for a thread without TLS storage. Another thread's
/// entry would give one guest thread the values of another.
var tls_overflow_entry: TlsThreadEntry = .{};

fn migrateSingleTlsLocked() void {
    if (tls_single_used) {
        if (tls_threads[0].thread_id == 0) {
            tls_threads[0].thread_id = thread_limits.main_thread_id.load(.acquire);
        }
        tls_single_used = false;
    }
}

fn getOrCreateTlsEntry() *TlsThreadEntry {
    migrateSingleTlsLocked();
    const tid = runtime.currentThreadId();
    // Find existing entry for this thread
    for (&tls_threads) |*entry| {
        if (entry.thread_id == tid) return entry;
    }
    // Find a free slot
    for (&tls_threads) |*entry| {
        if (entry.thread_id == 0) {
            entry.thread_id = tid;
            return entry;
        }
    }
    log.err("KERNEL32: TLS table full ({d} threads), this thread's values are dropped", .{MAX_TLS_THREADS});
    return &tls_overflow_entry;
}

/// Runs as the calling guest thread ends: releases the mutexes it still owns,
/// marked abandoned, and its TLS entry, so the next thread to be
/// given this id starts with zeroed slots instead of inheriting them. Host
/// thread ids are reused once a thread exits, and the entries are keyed by
/// exactly that id.
pub fn releaseTlsEntryForCurrentThread() void {
    const tid = runtime.currentThreadId();
    kernel_objects_mutex.lock();
    for (&kernel_objects) |*ko| {
        if (ko.mutex_obj.owner.load(.acquire) != tid) continue;
        ko.mutex_obj.abandoned = true;
        ko.mutex_obj.recursion.store(1, .release);
        ko.mutex_obj.wake(ko.mutex_obj.release());
    }
    kernel_objects_mutex.unlock();
    if (thread_limits.isSingleThreaded() and tls_threads[0].thread_id == 0) {
        tls_threads[0] = .{};
        tls_single_used = false;
        return;
    }
    tls_mutex.lock();
    defer tls_mutex.unlock();
    migrateSingleTlsLocked();
    for (&tls_threads) |*entry| {
        if (entry.thread_id == tid) {
            entry.* = .{};
            return;
        }
    }
}

/// Implementation status: Partially implemented
pub fn TlsAlloc() callconv(w32cc.WINAPI) u32 {
    tls_mutex.lock();
    defer tls_mutex.unlock();
    // Reuse a slot TlsFree returned before advancing past never-used ones,
    // so alloc/free cycles do not exhaust the table.
    for (&tls_in_use, 0..) |*used, i| {
        if (!used.*) {
            used.* = true;
            if (i >= tls_next) tls_next = @intCast(i + 1);
            return @intCast(i);
        }
    }
    return 0xFFFFFFFF; // TLS_OUT_OF_INDEXES
}

/// Implementation status: Partially implemented
pub fn TlsGetValue(dwTlsIndex: u32) callconv(w32cc.WINAPI) usize {
    if (dwTlsIndex >= MAX_TLS_SLOTS) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    if (thread_limits.isSingleThreaded() and tls_threads[0].thread_id == 0) {
        return tls_threads[0].slots[dwTlsIndex];
    }
    tls_mutex.lock();
    defer tls_mutex.unlock();
    const entry = getOrCreateTlsEntry();
    return entry.slots[dwTlsIndex];
}

/// Implementation status: Partially implemented
pub fn TlsSetValue(dwTlsIndex: u32, lpTlsValue: usize) callconv(w32cc.WINAPI) i32 {
    // A bad index and an index with no entry both fail, or the guest would read
    // zero after a write that reported TRUE. The overflow entry
    // is the shared dummy getOrCreateTlsEntry returns when the thread table
    // is full, so success there would only alias every unregistered thread.
    if (dwTlsIndex >= MAX_TLS_SLOTS) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    if (thread_limits.isSingleThreaded() and tls_threads[0].thread_id == 0) {
        tls_threads[0].slots[dwTlsIndex] = lpTlsValue;
        tls_single_used = true;
        return 1;
    }
    tls_mutex.lock();
    defer tls_mutex.unlock();
    const entry = getOrCreateTlsEntry();
    if (entry == &tls_overflow_entry) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    entry.slots[dwTlsIndex] = lpTlsValue;
    return 1;
}

/// Implementation status: Partially implemented
pub fn TlsFree(dwTlsIndex: u32) callconv(w32cc.WINAPI) i32 {
    if (dwTlsIndex >= MAX_TLS_SLOTS) return 0;
    if (thread_limits.isSingleThreaded() and tls_threads[0].thread_id == 0) {
        tls_in_use[dwTlsIndex] = false;
        tls_threads[0].slots[dwTlsIndex] = 0;
        return 1;
    }
    tls_mutex.lock();
    defer tls_mutex.unlock();
    tls_in_use[dwTlsIndex] = false;
    tls_threads[0].slots[dwTlsIndex] = 0;
    // Clear the value in all thread entries
    for (&tls_threads) |*entry| {
        if (entry.thread_id != 0) {
            entry.slots[dwTlsIndex] = 0;
        }
    }
    return 1; // TRUE
}

// Mutexes

/// CreateMutexA: Creates or opens a named or unnamed mutex object.
/// A second create of a live name opens the existing mutex (including
/// its owner and recursion count) and reports ERROR_ALREADY_EXISTS, so
/// a guest retry cannot seize a second, unlocked mutex under one name.
/// Implementation status: Partially implemented
pub fn CreateMutexA(lpMutexAttributes: usize, bInitialOwner: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpMutexAttributes;
    return createMutex(u8, bInitialOwner, lpName);
}

/// Unicode twin of `CreateMutexA`.
/// Implementation status: Partially implemented
pub fn CreateMutexW(lpMutexAttributes: usize, bInitialOwner: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpMutexAttributes;
    return createMutex(u16, bInitialOwner, lpName);
}

fn createMutex(comptime Unit: type, bInitialOwner: i32, lpName: usize) usize {
    return createKernelObject(Unit, lpName, .{ .mutex = .{ .owned = bInitialOwner != 0 } });
}

/// OpenMutexA: Opens an existing named mutex object.
/// Implementation status: Partially implemented
pub fn OpenMutexA(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u8, .mutex, lpName);
}

/// Unicode twin of `OpenMutexA`.
/// Implementation status: Partially implemented
pub fn OpenMutexW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u16, .mutex, lpName);
}

/// ReleaseMutex: Releases ownership of the specified mutex object.
/// Implementation status: Partially implemented
pub fn ReleaseMutex(hMutex: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: ReleaseMutex({x})\n", .{hMutex});
    kernel_objects_mutex.lock();
    const ko = findObjectLocked(hMutex);
    const last_error = if (ko == null or ko.?.obj_type != .mutex)
        ERROR_INVALID_HANDLE
    else if (ko.?.mutex_obj.owner.load(.acquire) != runtime.currentThreadId())
        ERROR_NOT_OWNER
    else {
        const mutex = &ko.?.mutex_obj;
        const released = mutex.release();
        kernel_objects_mutex.unlock();
        // Last: the woken thread takes the table lock next. Slots are never
        // freed, so a stale wake is harmless.
        mutex.wake(released);
        return 1; // TRUE = success
    };
    kernel_objects_mutex.unlock();
    kernel32_error.SetLastError(last_error);
    return 0;
}

// Semaphores

/// CreateSemaphoreA: Creates or opens a named or unnamed semaphore object.
/// A second create of a live name opens the existing semaphore: its count
/// survives instead of resetting to the retry's initial count, and the
/// call reports ERROR_ALREADY_EXISTS.
/// Implementation status: Partially implemented
pub fn CreateSemaphoreA(lpSemaphoreAttributes: usize, lInitialCount: i32, lMaximumCount: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpSemaphoreAttributes;
    return createSemaphore(u8, lInitialCount, lMaximumCount, lpName);
}

/// Unicode twin of `CreateSemaphoreA`.
/// Implementation status: Partially implemented
pub fn CreateSemaphoreW(lpSemaphoreAttributes: usize, lInitialCount: i32, lMaximumCount: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = lpSemaphoreAttributes;
    return createSemaphore(u16, lInitialCount, lMaximumCount, lpName);
}

fn createSemaphore(comptime Unit: type, lInitialCount: i32, lMaximumCount: i32, lpName: usize) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: CreateSemaphore(init={d}, max={d})\n", .{ lInitialCount, lMaximumCount });
    if (lMaximumCount <= 0 or lInitialCount < 0 or lInitialCount > lMaximumCount) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    return createKernelObject(Unit, lpName, .{ .semaphore = .{ .count = lInitialCount, .max_count = lMaximumCount } });
}

/// OpenSemaphoreA: Opens an existing named semaphore object.
/// Implementation status: Partially implemented
pub fn OpenSemaphoreA(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u8, .semaphore, lpName);
}

/// Unicode twin of `OpenSemaphoreA`.
/// Implementation status: Partially implemented
pub fn OpenSemaphoreW(dwDesiredAccess: u32, bInheritHandle: i32, lpName: usize) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    if (lpName == 0) return 0;
    return openNamed(u16, .semaphore, lpName);
}

/// ReleaseSemaphore: Increases the count of the specified semaphore object.
/// Implementation status: Partially implemented
pub fn ReleaseSemaphore(hSemaphore: usize, lReleaseCount: i32, lpPreviousCount: usize) callconv(w32cc.WINAPI) i32 {
    const ko = pinObject(hSemaphore, .semaphore) orelse return 0;
    defer releaseKernelObject(ko);
    const semaphore = &ko.semaphore;
    if (lReleaseCount <= 0) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    {
        semaphore.mutex.lock();
        defer semaphore.mutex.unlock();
        if (lReleaseCount > semaphore.max_count - semaphore.count) {
            kernel32_error.SetLastError(ERROR_TOO_MANY_POSTS);
            return 0;
        }
        if (lpPreviousCount != 0) @as(*align(1) i32, @ptrFromInt(lpPreviousCount)).* = semaphore.count;
        semaphore.count += lReleaseCount;
    }
    semaphore.wake(lReleaseCount);
    return 1;
}

// DuplicateHandle

/// Fake DuplicateHandle results name no host object, so they need no
/// slot: a wrapping u32 counter is the bound (it cycles through the
/// whole 0xD0000000 range before repeating, and a stale duplicate value
/// matches nothing the emulator resolves by value).
var next_dup_handle: u32 = 0xD0000001;

/// Implementation status: Partially implemented
pub fn DuplicateHandle(
    hSourceProcessHandle: usize,
    hSourceHandle: usize,
    hTargetProcessHandle: usize,
    lpTargetHandle: usize,
    dwDesiredAccess: u32,
    bInheritHandle: i32,
    dwOptions: u32,
) callconv(w32cc.WINAPI) i32 {
    _ = hSourceProcessHandle;
    _ = hTargetProcessHandle;
    _ = dwDesiredAccess;
    if (trace.enable_tracing) trace.print("KERNEL32: DuplicateHandle(src={x})\n", .{hSourceHandle});
    if (lpTargetHandle == 0) return 1;

    // For real file descriptors (small values), use dup()
    if (comptime platform.is_native) {
        if (hSourceHandle < 0x10000) {
            const src_fd = @as(i32, @bitCast(@as(u32, @truncate(hSourceHandle))));
            const new_fd = platform.dup(src_fd) catch |dup_err| {
                // A failed dup must fail the call: with a synthetic value and
                // TRUE the guest would read/write a handle that aliases no fd
                // and lose the data.
                log.warn("DuplicateHandle(src_fd={d}): dup failed: {t}", .{ src_fd, dup_err });
                kernel32_error.SetLastError(ERROR_INVALID_HANDLE);
                return 0;
            };
            if (trace.enable_tracing) trace.print("KERNEL32: DuplicateHandle fd {d} -> {d}\n", .{ src_fd, new_fd });
            @as(*u32, @ptrFromInt(lpTargetHandle)).* = @as(u32, @bitCast(new_fd));
            const file = @import("file.zig");
            file.setInheritable(@as(u32, @bitCast(new_fd)), bInheritHandle != 0);
            if (dwOptions & 1 != 0) _ = file.CloseHandle(hSourceHandle); // DUPLICATE_CLOSE_SOURCE
            return 1;
        }
    }

    // Synthetic handle: return a new fake one
    @as(*u32, @ptrFromInt(lpTargetHandle)).* = @atomicRmw(u32, &next_dup_handle, .Add, 1, .monotonic);
    return 1; // TRUE = success
}

// InterlockedCompareExchange / InterlockedExchange

/// LONG InterlockedCompareExchange(LONG volatile *Destination, LONG Exchange, LONG Comperand)
/// Implementation status: Partially implemented
pub fn InterlockedCompareExchange(dest: usize, exchange: i32, comperand: i32) callconv(w32cc.WINAPI) i32 {
    if (dest == 0) return 0;
    const ptr = @as(*i32, @ptrFromInt(dest));
    return @cmpxchgStrong(i32, ptr, comperand, exchange, .seq_cst, .seq_cst) orelse comperand;
}

/// Implementation status: Partially implemented
pub fn InterlockedExchange(target: usize, value: i32) callconv(w32cc.WINAPI) i32 {
    if (target == 0) return 0;
    const ptr = @as(*i32, @ptrFromInt(target));
    return @atomicRmw(i32, ptr, .Xchg, value, .seq_cst);
}

// File Change Notifications (stub)

var next_change_handle: usize = 0xCE000001;

/// Implementation status: No-op fallback
pub fn stub_FindFirstChangeNotificationW(path_ptr: usize, watch_subtree: i32, filter: u32) callconv(w32cc.WINAPI) usize {
    _ = path_ptr;
    _ = watch_subtree;
    _ = filter;
    const h = @atomicRmw(usize, &next_change_handle, .Add, 1, .monotonic);
    if (trace.enable_tracing) trace.print("KERNEL32: FindFirstChangeNotificationW -> {x}\n", .{h});
    return h;
}

/// Implementation status: No-op fallback
pub fn stub_FindNextChangeNotification(hChangeHandle: usize) callconv(w32cc.WINAPI) i32 {
    _ = hChangeHandle;
    return 1; // TRUE
}

// SList (Interlocked Singly Linked Lists)

/// Implementation status: Partially implemented
pub fn InitializeSListHead(ListHead: usize) callconv(w32cc.WINAPI) void {
    // SLIST_HEADER is 8 bytes on x86: zero it out
    if (ListHead != 0) {
        @memset(@as([*]u8, @ptrFromInt(ListHead))[0..8], 0);
    }
}

/// Implementation status: Partially implemented
pub fn InterlockedFlushSList(ListHead: usize) callconv(w32cc.WINAPI) usize {
    if (ListHead != 0) {
        // Read the first pointer (first 4 bytes of SLIST_HEADER)
        const first: usize = @as(*u32, @ptrFromInt(ListHead)).*;
        @as(*u32, @ptrFromInt(ListHead)).* = 0; // Clear the list
        return first;
    }
    return 0; // Empty list
}

// Extended Critical Sections

/// Implementation status: Partially implemented
pub fn InitializeCriticalSectionEx(lpCriticalSection: usize, dwSpinCount: u32, flags: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: InitializeCriticalSectionEx(cs={X}, spin={d}, flags={X})\n", .{ lpCriticalSection, dwSpinCount, flags });
    InitializeCriticalSection(lpCriticalSection);
    return 1; // TRUE = success
}

/// Implementation status: Partially implemented
pub fn InitializeCriticalSectionAndSpinCount(lpCriticalSection: usize, dwSpinCount: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: InitializeCriticalSectionAndSpinCount(cs={X}, spin={d})\n", .{ lpCriticalSection, dwSpinCount });
    InitializeCriticalSection(lpCriticalSection);
    return 1; // TRUE = success
}

// Pointer Encoding (identity transform in emulation)

/// Implementation status: Partially implemented
pub fn EncodePointer(ptr: usize) callconv(w32cc.WINAPI) usize {
    return ptr; // No encoding needed
}

/// Implementation status: Partially implemented
pub fn DecodePointer(ptr: usize) callconv(w32cc.WINAPI) usize {
    return ptr; // No decoding needed
}

// Fiber Local Storage (FLS)

var fls_next: u32 = 0;
const MAX_FLS_SLOTS = 128;
var fls_values: [MAX_FLS_SLOTS]usize = @as([MAX_FLS_SLOTS]usize, @splat(0));
var fls_callbacks: [MAX_FLS_SLOTS]usize = @as([MAX_FLS_SLOTS]usize, @splat(0));
/// Slots handed out by FlsAlloc and not yet returned by FlsFree. Without reuse
/// a guest cycling alloc/free would exhaust all 128 slots (see tls_in_use).
var fls_in_use: [MAX_FLS_SLOTS]bool = @as([MAX_FLS_SLOTS]bool, @splat(false));
/// The tables above are shared by every guest thread, so allocation (a
/// check-then-claim over `fls_next`) and value access take the same lock the
/// TLS stubs use. Without it two threads calling FlsAlloc could get one index.
var fls_mutex: runtime.Mutex = .{};

/// FLS is like TLS but per-fiber; single-fiber here, so simple slots suffice.
/// Implementation status: Partially implemented
pub fn FlsAlloc(lpCallback: usize) callconv(w32cc.WINAPI) u32 {
    fls_mutex.lock();
    defer fls_mutex.unlock();
    // Reuse a slot FlsFree returned before advancing past never-used ones,
    // so alloc/free cycles do not exhaust the table (mirrors TlsAlloc).
    for (&fls_in_use, 0..) |*used, i| {
        if (!used.*) {
            used.* = true;
            if (i >= fls_next) fls_next = @intCast(i + 1);
            fls_callbacks[i] = lpCallback;
            fls_values[i] = 0;
            if (trace.enable_tracing) trace.print("KERNEL32: FlsAlloc -> {d}\n", .{i});
            return @intCast(i);
        }
    }
    return 0xFFFFFFFF; // FLS_OUT_OF_INDEXES
}

/// Implementation status: Partially implemented
pub fn FlsGetValue(dwFlsIndex: u32) callconv(w32cc.WINAPI) usize {
    // Lock before the bounds check below: the value read would race a
    // concurrent FlsSetValue/FlsFree on another thread. SetLastError takes
    // last_error_mutex, so taking fls_mutex first also keeps the lock order
    // one-way.
    fls_mutex.lock();
    defer fls_mutex.unlock();
    if (dwFlsIndex >= MAX_FLS_SLOTS) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    return fls_values[dwFlsIndex];
}

/// Implementation status: Partially implemented
pub fn FlsSetValue(dwFlsIndex: u32, lpFlsData: usize) callconv(w32cc.WINAPI) i32 {
    fls_mutex.lock();
    defer fls_mutex.unlock();
    if (dwFlsIndex >= MAX_FLS_SLOTS) {
        kernel32_error.SetLastError(ERROR_INVALID_PARAMETER);
        return 0;
    }
    fls_values[dwFlsIndex] = lpFlsData;
    return 1; // TRUE
}

/// Implementation status: Partially implemented
pub fn FlsFree(dwFlsIndex: u32) callconv(w32cc.WINAPI) i32 {
    if (dwFlsIndex >= MAX_FLS_SLOTS) return 0;
    fls_mutex.lock();
    defer fls_mutex.unlock();
    fls_values[dwFlsIndex] = 0;
    fls_callbacks[dwFlsIndex] = 0;
    fls_in_use[dwFlsIndex] = false;
    return 1; // TRUE
}

test "FlsAlloc recycles slots freed by FlsFree across cycles" {
    const saved_next = fls_next;
    const saved_values = fls_values;
    const saved_callbacks = fls_callbacks;
    const saved_in_use = fls_in_use;
    defer {
        fls_next = saved_next;
        fls_values = saved_values;
        fls_callbacks = saved_callbacks;
        fls_in_use = saved_in_use;
    }
    fls_next = 0;
    fls_in_use = @as([MAX_FLS_SLOTS]bool, @splat(false));

    // More cycles than slots: without recycling this fails at slot 128.
    var i: usize = 0;
    while (i < MAX_FLS_SLOTS + 64) : (i += 1) {
        const idx = FlsAlloc(0x1234);
        try std.testing.expect(idx != 0xFFFFFFFF);
        try std.testing.expectEqual(@as(i32, 1), FlsSetValue(idx, 0xBEEF));
        try std.testing.expectEqual(@as(usize, 0xBEEF), FlsGetValue(idx));
        try std.testing.expectEqual(@as(i32, 1), FlsFree(idx));
        // A recycled slot must start zeroed for its next owner.
        try std.testing.expectEqual(@as(usize, 0), FlsGetValue(idx));
    }
}

// Tests

test "critical sections serialize recursive access during concurrent registration" {
    const saved_sections = cs_table;
    const saved_index = CsIndex.slots;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        cs_table = saved_sections;
        CsIndex.slots = saved_index;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }
    cs_table = @as([MAX_CRITICAL_SECTIONS]CriticalSection, @splat(.{}));
    CsIndex.slots = @splat(null);
    thread_limits.markMultithreaded();

    const Context = struct {
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        count: usize = 0,

        fn run(ctx: *@This(), addr: usize) void {
            while (!ctx.start.load(.acquire)) std.atomic.spinLoopHint();
            for (0..1000) |_| {
                InitializeCriticalSection(addr);
                EnterCriticalSection(addr);
                EnterCriticalSection(1);
                EnterCriticalSection(1);
                ctx.count += 1;
                LeaveCriticalSection(1);
                LeaveCriticalSection(1);
                LeaveCriticalSection(addr);
                DeleteCriticalSection(addr);
            }
        }
    };
    var ctx: Context = .{};
    InitializeCriticalSection(1);
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer {
            ctx.start.store(true, .release);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, i| {
            thread.* = try std.Thread.spawn(.{}, Context.run, .{ &ctx, i + 2 });
            spawned += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 8000), ctx.count);
    const cs = findOrCreateCSLocked(1).?;
    cs.users += 1;
    try std.testing.expectEqual(@as(std.Thread.Id, 0), cs.owner.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), cs.recursion.load(.acquire));
    try std.testing.expect(cs.mutex.tryLock());
    cs.mutex.unlock();
    releaseCS(cs);
    DeleteCriticalSection(1);
    for (&cs_table) |*entry| try std.testing.expectEqual(@as(usize, 0), entry.addr);
}

test "TLS allocation and values remain isolated across concurrent threads" {
    const saved_next = tls_next;
    const saved_in_use = tls_in_use;
    const saved_threads = tls_threads;
    const saved_used = tls_single_used;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        tls_next = saved_next;
        tls_in_use = saved_in_use;
        tls_threads = saved_threads;
        tls_single_used = saved_used;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }
    tls_next = 0;
    tls_in_use = @as([MAX_TLS_SLOTS]bool, @splat(false));
    tls_single_used = false;
    for (&tls_threads) |*entry| entry.* = .{ .thread_id = 0, .slots = @as([MAX_TLS_SLOTS]usize, @splat(0)) };
    thread_limits.markMultithreaded();

    const Context = struct {
        start: std.atomic.Value(bool) = .init(false),
        indices: [8][8]u32 = undefined,
        valid: [8]bool = @as([8]bool, @splat(true)),

        fn run(ctx: *@This(), worker: usize) void {
            while (!ctx.start.load(.acquire)) std.atomic.spinLoopHint();
            for (&ctx.indices[worker]) |*index| index.* = TlsAlloc();
            for (0..1000) |iteration| {
                const value = (worker + 1) * 1000 + iteration;
                if (TlsSetValue(0, value) != 1 or TlsGetValue(0) != value) ctx.valid[worker] = false;
            }
        }
    };
    var ctx: Context = .{};
    var threads: [8]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer {
            ctx.start.store(true, .release);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, worker| {
            thread.* = try std.Thread.spawn(.{}, Context.run, .{ &ctx, worker });
            spawned += 1;
        }
    }
    var seen: [MAX_TLS_SLOTS]bool = @as([MAX_TLS_SLOTS]bool, @splat(false));
    for (ctx.indices, ctx.valid) |indices, valid| {
        try std.testing.expect(valid);
        for (indices) |index| {
            try std.testing.expect(index < MAX_TLS_SLOTS);
            try std.testing.expect(!seen[index]);
            seen[index] = true;
        }
    }
    try std.testing.expectEqual(@as(u32, MAX_TLS_SLOTS), tls_next);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), TlsAlloc());
    // A freed slot is reusable: alloc/free cycles must not exhaust the table.
    try std.testing.expectEqual(@as(i32, 1), TlsFree(ctx.indices[0][0]));
    try std.testing.expectEqual(ctx.indices[0][0], TlsAlloc());
}

test "CloseHandle frees kernel object slots" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    const h = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(h != 0);
    try std.testing.expect(findKernelObject(h) != null);

    // Closing must free the slot: a fresh create succeeds and the old handle
    // is gone from the registry.
    try std.testing.expect(closeKernelObject(h));
    try std.testing.expect(findKernelObject(h) == null);

    // A close racing an in-flight user frees the slot only after the last
    // pin drops: the pinned slot still holds the old object, and a new
    // create must not land in it.
    const h2 = CreateEventA(0, 1, 1, 0); // manual-reset, signaled
    try std.testing.expect(h2 != 0);
    const pinned = getKernelObject(h2) orelse return error.TestUnexpectedResult;
    try std.testing.expect(closeKernelObject(h2));
    try std.testing.expect(findKernelObject(h2) == null);
    try std.testing.expect(pinned.event.signaled); // old object intact
    const h3 = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(h3 != 0 and h3 != h2);
    try std.testing.expect(@intFromPtr(pinned) != @intFromPtr(findKernelObject(h3).?));
    releaseKernelObject(pinned); // last user: slot resets and is reusable
    try std.testing.expectEqual(@as(u32, 0), pinned.users);
    try std.testing.expect(CreateEventA(0, 0, 0, 0) != 0);
}

test "named kernel objects: a repeat create opens, never resets" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Event: signaled state and manual-reset survive a duplicate create
    // that asks for the opposite.
    const ev_name = "IdemEvent";
    const ev1 = CreateEventA(0, 1, 1, @intFromPtr(ev_name.ptr));
    try std.testing.expect(ev1 != 0);
    kernel32_error.SetLastError(0);
    const ev2 = CreateEventA(0, 0, 0, @intFromPtr(ev_name.ptr));
    try std.testing.expectEqual(ev1, ev2);
    try std.testing.expectEqual(@as(u32, ERROR_ALREADY_EXISTS), kernel32_error.GetLastError());
    const ev_ko = getKernelObject(ev1) orelse return error.TestUnexpectedResult;
    defer releaseKernelObject(ev_ko);
    try std.testing.expect(ev_ko.event.manual_reset);
    try std.testing.expect(ev_ko.event.signaled);
    // One close drops one reference; the object stays findable by name.
    try std.testing.expect(closeKernelObject(ev1));
    try std.testing.expect(openNamed(u8, .event, @intFromPtr(ev_name.ptr)) != 0);
    try std.testing.expect(closeKernelObject(ev1));
    try std.testing.expect(closeKernelObject(ev1));
    try std.testing.expect(openNamed(u8, .event, @intFromPtr(ev_name.ptr)) == 0);

    // Semaphore: the duplicate's initial count never resets the first.
    const sem_name = "IdemSem";
    const sem1 = CreateSemaphoreA(0, 1, 4, @intFromPtr(sem_name.ptr));
    try std.testing.expect(sem1 != 0);
    const sem_ko = getKernelObject(sem1) orelse return error.TestUnexpectedResult;
    sem_ko.semaphore.count = 3;
    releaseKernelObject(sem_ko);
    try std.testing.expectEqual(sem1, CreateSemaphoreA(0, 0, 4, @intFromPtr(sem_name.ptr)));
    const sem_ko2 = getKernelObject(sem1) orelse return error.TestUnexpectedResult;
    defer releaseKernelObject(sem_ko2);
    try std.testing.expectEqual(@as(i32, 3), sem_ko2.semaphore.count);

    // Open of a missing name fails with ERROR_FILE_NOT_FOUND (2).
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(usize, 0), OpenSemaphoreA(0, 0, @intFromPtr("NoSuchSem".ptr)));
    try std.testing.expectEqual(@as(u32, 2), kernel32_error.GetLastError());
}

test "closeKernelObject ignores unknown handles" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));
    try std.testing.expect(!closeKernelObject(0xE0000001));
}

test "PulseEvent releases the waits that had started and no other" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const Wait = struct {
        fn run(handles: []const u32, result: *u32) void {
            result.* = if (handles.len == 1)
                WaitForSingleObject(handles[0], 10_000)
            else
                WaitForMultipleObjects(@intCast(handles.len), @intFromPtr(handles.ptr), 0, 10_000);
        }
        fn untilListed(event: *EventData, count: usize) !void {
            for (0..5000) |_| {
                event.mutex.lock();
                const listed = event.waiters.len();
                event.mutex.unlock();
                if (listed == count) return;
                platform.sleep(std.time.ns_per_ms);
            }
            return error.TestUnexpectedResult;
        }
    };
    const other: u32 = @truncate(CreateEventA(0, 1, 0, 0));
    defer _ = closeKernelObject(other);
    for ([_]i32{ 1, 0 }) |manual_reset| {
        const handle: u32 = @truncate(CreateEventA(0, manual_reset, 1, 0));
        defer _ = closeKernelObject(handle);
        const event = &findKernelObject(handle).?.event;
        // Nobody waits: the pulse only takes the signal back.
        try std.testing.expectEqual(1, PulseEvent(handle));
        try std.testing.expectEqual(WAIT_TIMEOUT, WaitForSingleObject(handle, 0));

        var results: [3]u32 = @splat(77);
        var threads: [3]std.Thread = undefined;
        const alone = [_]u32{handle};
        const second = [_]u32{ other, handle };
        // The auto-reset event serves the waits in the order they came.
        for (&threads, &results, [_][]const u32{ &alone, &second, &alone }, 1..) |*thread, *result, handles, count| {
            thread.* = try std.Thread.spawn(.{}, Wait.run, .{ handles, result });
            try Wait.untilListed(event, count);
        }
        if (manual_reset == 1) {
            _ = PulseEvent(handle);
            for (threads) |thread| thread.join();
        } else for (threads, 0..) |thread, i| {
            _ = PulseEvent(handle);
            thread.join();
            try Wait.untilListed(event, threads.len - 1 - i);
        }
        try std.testing.expectEqualSlices(u32, &.{ 0, 1, 0 }, &results);
        try std.testing.expectEqual(WAIT_TIMEOUT, WaitForSingleObject(handle, 0));
    }
    try std.testing.expectEqual(0, PulseEvent(0xDEAD));
    try std.testing.expectEqual(ERROR_INVALID_HANDLE, kernel32_error.GetLastError());
}

test "WaitForSingleObject times out on unsignaled event" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Freeze the guest monotonic clock (step 0): each 1ms poll charges
    // exactly 1ms, so a 40ms wait times out after exactly 40 polls and the
    // virtual reading has moved by exactly 40ms: no host-clock sampling,
    // no wall-clock window that a broken deadline also satisfies.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    // Auto-reset event created nonsignaled: a finite wait must return
    // WAIT_TIMEOUT instead of blocking forever.
    const h = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(h != 0);
    const started = runtime.monoMilliTimestamp();
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(h, 40));
    try std.testing.expectEqual(@as(i64, 40), runtime.monoMilliTimestamp() - started);
    // A zero timeout polls once and charges nothing.
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(h, 0));
    try std.testing.expectEqual(@as(i64, 40), runtime.monoMilliTimestamp() - started);
}

test "event signaled during timed wait returns WAIT_OBJECT_0" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    const h = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(h != 0);
    const waiter = try std.Thread.spawn(.{}, struct {
        fn run(handle: usize) void {
            platform.sleep(20 * std.time.ns_per_ms);
            _ = SetEvent(handle);
        }
    }.run, .{h});
    defer waiter.join();
    try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(h, 10_000));
}

test "semaphore timed wait returns WAIT_TIMEOUT when empty" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Frozen virtual clock (see the event timeout test): a 30ms wait on an
    // empty semaphore charges exactly 30ms of virtual time, and a zero
    // poll charges nothing. The return code alone would not catch a wait that
    // returns instantly or polls the host clock.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    const ko = findKernelObject(CreateSemaphoreA(0, 0, 4, 0)) orelse return error.NoSlots;
    const started = runtime.monoMilliTimestamp();
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(ko.handle, 30));
    try std.testing.expectEqual(@as(i64, 30), runtime.monoMilliTimestamp() - started);
    try std.testing.expectEqual(@as(i32, 0), ko.semaphore.count);
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(ko.handle, 0));
    try std.testing.expectEqual(@as(i64, 30), runtime.monoMilliTimestamp() - started);
}

test "WaitForSingleObject times out on a mutex held by another thread" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Frozen virtual clock, as in the event timeout test: the contended
    // path polls in 1ms charges against a monotonic deadline, so a 40ms
    // wait moves the virtual reading by exactly 40ms.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    const ko = findKernelObject(CreateMutexA(0, 0, 0)) orelse return error.NoSlots;
    // Held without recording an owner, so the waiter takes the contended path
    // rather than the recursive one.
    ko.mutex_obj.inner.lock();
    defer ko.mutex_obj.inner.unlock();

    const started = runtime.monoMilliTimestamp();
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(ko.handle, 40));
    try std.testing.expectEqual(@as(i64, 40), runtime.monoMilliTimestamp() - started);

    // A zero timeout polls once and charges nothing.
    try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(ko.handle, 0));
    try std.testing.expectEqual(@as(i64, 40), runtime.monoMilliTimestamp() - started);
}

test "WaitForMultipleObjects times out on unsignaled objects" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Frozen virtual clock: every poll charges exactly 1ms, so each timed
    // wait below moves the virtual reading by exactly its timeout and the
    // zero poll moves nothing.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    const h = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(h != 0);
    var handles = [_]u32{@intCast(h)};
    const started = runtime.monoMilliTimestamp();
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(1, @intFromPtr(&handles), 0, 40));
    try std.testing.expectEqual(@as(i64, 40), runtime.monoMilliTimestamp() - started);
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(1, @intFromPtr(&handles), 1, 30));
    try std.testing.expectEqual(@as(i64, 70), runtime.monoMilliTimestamp() - started);
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(1, @intFromPtr(&handles), 0, 0));
    try std.testing.expectEqual(@as(i64, 70), runtime.monoMilliTimestamp() - started);
}

test "WaitForMultipleObjects reports the signaled index and wait-all acquires" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Frozen clock: every call below resolves on the first poll or is a zero
    // poll.
    var clock = runtime.VirtualClock{ .now_ns = 1_700_000_000_000_000_000, .step_ns = 0 };
    runtime.installVirtualClock(&clock);
    defer runtime.useHostClock();

    // h0 unsignaled, h1 signaled (manual-reset so it stays signaled),
    // h2 unsignaled. WAIT_ANY must return WAIT_OBJECT_0 + 1 exactly: a loop
    // returning the first handle, or 0 unconditionally, would pass every
    // timeout-only test above.
    const h0 = CreateEventA(0, 1, 0, 0);
    const h1 = CreateEventA(0, 1, 0, 0);
    const h2 = CreateEventA(0, 1, 0, 0);
    try std.testing.expect(h0 != 0 and h1 != 0 and h2 != 0);
    try std.testing.expectEqual(@as(i32, 1), SetEvent(h1));
    var handles = [_]u32{ @intCast(h0), @intCast(h1), @intCast(h2) };
    try std.testing.expectEqual(@as(u32, 1), WaitForMultipleObjects(3, @intFromPtr(&handles), 0, 0));
    // Manual-reset stays signaled across waits; a reversed order puts it at 1.
    var reversed = [_]u32{ @intCast(h2), @intCast(h1), @intCast(h0) };
    try std.testing.expectEqual(@as(u32, 1), WaitForMultipleObjects(3, @intFromPtr(&reversed), 0, 0));
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), runtime.monoMilliTimestamp());

    // WAIT_ALL with only h1 signaled times out (zero poll) and acquires
    // nothing: h1 is still signaled afterwards.
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(3, @intFromPtr(&handles), 1, 0));
    try std.testing.expectEqual(@as(u32, 1), WaitForMultipleObjects(3, @intFromPtr(&handles), 0, 0));

    // WAIT_ALL once all signaled returns WAIT_OBJECT_0 and acquires each
    // auto-reset event (clearing its signal). Auto-reset: manual=0,
    // initial=0 (third arg is bInitialState, not manual-reset).
    const a0 = CreateEventA(0, 0, 0, 0);
    const a1 = CreateEventA(0, 0, 0, 0);
    try std.testing.expect(a0 != 0 and a1 != 0);
    var autos = [_]u32{ @intCast(a0), @intCast(a1) };
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(2, @intFromPtr(&autos), 1, 0));
    try std.testing.expectEqual(@as(i32, 1), SetEvent(a0));
    try std.testing.expectEqual(@as(i32, 1), SetEvent(a1));
    try std.testing.expectEqual(@as(u32, 0), WaitForMultipleObjects(2, @intFromPtr(&autos), 1, 0));
    // Acquired: both auto-reset events are cleared now.
    try std.testing.expectEqual(@as(u32, 258), WaitForMultipleObjects(2, @intFromPtr(&autos), 0, 0));
    for ([_]usize{ a0, a1 }) |ah| {
        try std.testing.expectEqual(@as(u32, 258), WaitForSingleObject(ah, 0));
    }
}

test "invalid sync handles fail instead of reporting success" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // An unknown handle must not read as signaled/success: that hid closed
    // or never-created handles behind a wait or set that never happened.
    const bogus: usize = 0xE0009999;
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForSingleObject(bogus, 0));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForSingleObject(bogus, 1000));
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), SetEvent(bogus));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(i32, 0), ResetEvent(bogus));
    try std.testing.expectEqual(@as(i32, 0), ReleaseMutex(bogus));
    var handles = [_]u32{@intCast(bogus)};
    const started = runtime.monoMilliTimestamp();
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForMultipleObjects(1, @intFromPtr(&handles), 0, INFINITE));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
    try std.testing.expect(runtime.monoMilliTimestamp() - started < 1000);
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForMultipleObjects(0, @intFromPtr(&handles), 0, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForMultipleObjects(65, @intFromPtr(&handles), 0, 0));
    try std.testing.expectEqual(@as(i32, 0), ReleaseSemaphore(bogus, 1, 0));

    // Free slots carry handle 0, which names no object.
    try std.testing.expectEqual(@as(u32, 0xFFFFFFFF), WaitForSingleObject(0, 0));
    try std.testing.expectEqual(@as(i32, 0), SetEvent(0));
    try std.testing.expect(!closeKernelObject(0));

    // A live handle of another type is as invalid.
    const event = CreateEventA(0, 0, 0, 0);
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(i32, 0), ReleaseMutex(event));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
}

test "semaphore counts stay within the limits given at creation" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @splat(.{});

    for ([_][2]i32{ .{ 0, 0 }, .{ -1, 4 }, .{ 5, 4 } }) |c| {
        kernel32_error.SetLastError(0);
        try std.testing.expectEqual(@as(usize, 0), CreateSemaphoreA(0, c[0], c[1], 0));
        try std.testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());
    }
    const sem = CreateSemaphoreA(0, 1, std.math.maxInt(i32), 0);
    var previous: i32 = -7;
    // One past the maximum: the count must stay, not clamp or overflow.
    try std.testing.expectEqual(@as(i32, 0), ReleaseSemaphore(sem, std.math.maxInt(i32), @intFromPtr(&previous)));
    try std.testing.expectEqual(@as(u32, ERROR_TOO_MANY_POSTS), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(i32, 0), ReleaseSemaphore(sem, 0, 0));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_PARAMETER), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(i32, -7), previous);
    try std.testing.expectEqual(@as(i32, 1), ReleaseSemaphore(sem, 2, @intFromPtr(&previous)));
    try std.testing.expectEqual(@as(i32, 1), previous);
}

test "an object name belongs to one type and a fresh create clears the last error" {
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @splat(.{});

    const name = @intFromPtr("OneNamespace".ptr);
    kernel32_error.SetLastError(ERROR_ALREADY_EXISTS);
    try std.testing.expect(CreateMutexA(0, 0, name) != 0);
    try std.testing.expectEqual(@as(u32, 0), kernel32_error.GetLastError());
    try std.testing.expectEqual(@as(usize, 0), CreateEventA(0, 0, 0, name));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(@as(usize, 0), OpenSemaphoreA(0, 0, name));
    try std.testing.expectEqual(@as(u32, ERROR_INVALID_HANDLE), kernel32_error.GetLastError());
}

test "a wide object name counts whole and names what its ANSI form does" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const mutex = CreateMutexW(0, 0, @intFromPtr(wide("zine-wide-1")));
    defer _ = closeKernelObject(mutex);
    // It shares the first letter only.
    const event = CreateEventW(0, 0, 0, @intFromPtr(wide("zine-wide-2")));
    defer _ = closeKernelObject(event);
    try std.testing.expect(event != 0);
    try std.testing.expectEqual(0, kernel32_error.GetLastError());
    try std.testing.expectEqual(mutex, OpenMutexA(0, 0, @intFromPtr("zine-wide-1")));
    try std.testing.expect(closeKernelObject(mutex));
    try std.testing.expectEqual(0, OpenSemaphoreW(0, 0, @intFromPtr(wide("zine-wide-3"))));
    try std.testing.expectEqual(ERROR_FILE_NOT_FOUND, kernel32_error.GetLastError());
}

test "only the owner releases a mutex and an exiting owner abandons it" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_objects = kernel_objects;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        kernel_objects = saved_objects;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }
    kernel_objects = @splat(.{});
    thread_limits.markMultithreaded();

    const mutex = CreateMutexA(0, 1, 0);
    const Other = struct {
        released: i32 = 1,
        last_error: u32 = 0,

        fn intrude(self: *@This(), handle: usize) void {
            self.released = ReleaseMutex(handle);
            self.last_error = kernel32_error.GetLastError();
        }
        fn exitOwning(handle: usize) void {
            _ = WaitForSingleObject(handle, INFINITE);
            _ = WaitForSingleObject(handle, INFINITE);
            releaseTlsEntryForCurrentThread();
        }
    };
    var other: Other = .{};
    (try std.Thread.spawn(.{}, Other.intrude, .{ &other, mutex })).join();
    try std.testing.expectEqual(@as(i32, 0), other.released);
    try std.testing.expectEqual(@as(u32, ERROR_NOT_OWNER), other.last_error);
    try std.testing.expectEqual(@as(i32, 1), ReleaseMutex(mutex));
    try std.testing.expectEqual(@as(i32, 0), ReleaseMutex(mutex));

    var set = [_]u32{@intCast(mutex)};
    for (0..3) |kind| {
        (try std.Thread.spawn(.{}, Other.exitOwning, .{mutex})).join();
        try std.testing.expectEqual(WAIT_ABANDONED, if (kind == 0) WaitForSingleObject(mutex, INFINITE) else WaitForMultipleObjects(1, @intFromPtr(&set), @intFromBool(kind == 1), INFINITE));
        try std.testing.expectEqual(@as(i32, 1), ReleaseMutex(mutex));
        // Reported once.
        try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(mutex, 0));
        try std.testing.expectEqual(@as(i32, 1), ReleaseMutex(mutex));
    }
}

test "TLS values belong to the thread that set them and end with the thread" {
    if (comptime builtin.target.os.tag == .wasi) return error.SkipZigTest;

    // TlsAlloc advances the module-global slot counter and each spawned thread
    // takes an entry from the shared thread table; both outlive the test unless
    // they are put back, so a later test that counts slots or expects a given
    // index would see whatever this one left behind.
    const saved_next = tls_next;
    const saved_in_use = tls_in_use;
    const saved_threads = tls_threads;
    const saved_used = tls_single_used;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        tls_next = saved_next;
        tls_in_use = saved_in_use;
        tls_threads = saved_threads;
        tls_single_used = saved_used;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }
    tls_next = 0;
    tls_in_use = @as([MAX_TLS_SLOTS]bool, @splat(false));
    tls_single_used = false;
    for (&tls_threads) |*entry| entry.* = .{ .thread_id = 0, .slots = @as([MAX_TLS_SLOTS]usize, @splat(0)) };
    thread_limits.markMultithreaded();

    const idx = TlsAlloc();
    try std.testing.expect(idx < MAX_TLS_SLOTS);

    // Every live guest thread gets its own entry, so a value set on one host
    // thread never reads back on another.
    const Ctx = struct {
        idx: u32,
        marker: usize,
        read_back: usize = 0,
        fn run(ctx: *@This()) void {
            _ = TlsSetValue(ctx.idx, ctx.marker);
            ctx.read_back = TlsGetValue(ctx.idx);
            releaseTlsEntryForCurrentThread();
        }
    };

    var ctxs: [MAX_TLS_THREADS]Ctx = undefined;
    var threads: [MAX_TLS_THREADS]std.Thread = undefined;
    for (&ctxs, 0..) |*ctx, i| {
        ctx.* = .{ .idx = idx, .marker = @as(usize, i) + 1 };
    }
    for (&ctxs, &threads) |*ctx, *t| t.* = try std.Thread.spawn(.{}, Ctx.run, .{ctx});
    for (&threads) |*t| t.join();
    for (ctxs, 0..) |ctx, i| {
        try std.testing.expectEqual(@as(usize, i) + 1, ctx.read_back);
    }

    // A finished thread's entry is released, so the thread that inherits its
    // host id starts from zero rather than reading the dead thread's value.
    _ = TlsSetValue(idx, 0xBEEF);
    releaseTlsEntryForCurrentThread();
    try std.testing.expectEqual(@as(usize, 0), TlsGetValue(idx));
    _ = TlsFree(idx);
}

test "named kernel objects match case-insensitively across NFC and NFD" {
    // Create under one spelling, reopen under the folded twin: Windows
    // object names are case-insensitive, so NFC upper-case and NFD
    // lower-case spellings are one mutex, not two.
    var name_buf: [64]u8 = undefined;
    const nfc = "ZineTestCaf\u{00C9}Mutex";
    @memcpy(name_buf[0..nfc.len], nfc);
    name_buf[nfc.len] = 0;
    const created = CreateMutexA(0, 0, @intFromPtr(name_buf[0..].ptr));
    try std.testing.expect(created != 0);
    defer _ = closeKernelObject(created);

    var twin_buf: [64]u8 = undefined;
    const twin = "zinetestcafe\u{0301}mutex";
    @memcpy(twin_buf[0..twin.len], twin);
    twin_buf[twin.len] = 0;
    const opened = OpenMutexA(0, 0, @intFromPtr(twin_buf[0..].ptr));
    try std.testing.expectEqual(created, opened);
    if (opened == created) _ = closeKernelObject(opened);
}

test "TlsSetValue fails loudly on a bad index and on a full thread table" {
    const saved_threads = tls_threads;
    const saved_overflow = tls_overflow_entry;
    defer {
        tls_threads = saved_threads;
        tls_overflow_entry = saved_overflow;
    }
    try std.testing.expectEqual(@as(i32, 0), TlsSetValue(MAX_TLS_SLOTS, 1));
    const tid = std.Thread.getCurrentId();
    for (&tls_threads) |*entry| entry.thread_id = tid +% 1;
    try std.testing.expectEqual(@as(i32, 0), TlsSetValue(0, 0xBEEF));
    try std.testing.expectEqual(@as(usize, 0), tls_overflow_entry.slots[0]);
}

test "a contended pool of event, semaphore and multi-object waiters drains without a lost wakeup" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    // Every unit is waited for with INFINITE by one of four kinds of waiter,
    // so a missed wake hangs the test instead of costing one poll interval.
    const per_worker = 2_000;
    const Ctx = struct {
        sem: u32,
        turn: u32,
        ack: u32,
        mutex: u32,
        guarded: usize = 0,
        bad: std.atomic.Value(u32) = .init(0),

        fn expect(ctx: *@This(), got: u32) void {
            if (got != 0) _ = ctx.bad.fetchAdd(1, .monotonic);
        }
        fn single(ctx: *@This()) void {
            for (0..per_worker) |_| ctx.expect(WaitForSingleObject(ctx.sem, INFINITE));
        }
        fn multi(ctx: *@This()) void {
            var set = [_]u32{ctx.sem};
            for (0..per_worker) |_| ctx.expect(WaitForMultipleObjects(1, @intFromPtr(&set), 0, INFINITE));
        }
        /// Takes unit and mutex together, so it also rolls back partial sets.
        fn all(ctx: *@This()) void {
            var set = [_]u32{ ctx.sem, ctx.mutex };
            for (0..per_worker) |_| {
                ctx.expect(WaitForMultipleObjects(2, @intFromPtr(&set), 1, INFINITE));
                ctx.guarded += 1;
                ctx.expect(@intFromBool(ReleaseMutex(ctx.mutex) == 0));
            }
        }
        fn owner(ctx: *@This()) void {
            for (0..per_worker) |_| {
                ctx.expect(WaitForSingleObject(ctx.mutex, INFINITE));
                ctx.guarded += 1;
                ctx.expect(@intFromBool(ReleaseMutex(ctx.mutex) == 0));
            }
        }
        fn echo(ctx: *@This()) void {
            for (0..per_worker) |_| {
                ctx.expect(WaitForSingleObject(ctx.turn, INFINITE));
                _ = SetEvent(ctx.ack);
            }
        }
    };
    var ctx: Ctx = .{
        .sem = @intCast(CreateSemaphoreA(0, 0, 1 << 20, 0)),
        .turn = @intCast(CreateEventA(0, 0, 0, 0)),
        .ack = @intCast(CreateEventA(0, 0, 0, 0)),
        .mutex = @intCast(CreateMutexA(0, 0, 0)),
    };
    const threads = [_]std.Thread{
        try std.Thread.spawn(.{}, Ctx.single, .{&ctx}),
        try std.Thread.spawn(.{}, Ctx.multi, .{&ctx}),
        try std.Thread.spawn(.{}, Ctx.all, .{&ctx}),
        try std.Thread.spawn(.{}, Ctx.owner, .{&ctx}),
        try std.Thread.spawn(.{}, Ctx.echo, .{&ctx}),
    };
    for (0..per_worker) |_| {
        _ = ReleaseSemaphore(ctx.sem, 1, 0);
        _ = SetEvent(ctx.turn);
        ctx.expect(WaitForSingleObject(ctx.ack, 60_000));
        _ = ReleaseSemaphore(ctx.sem, 2, 0);
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), ctx.bad.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2 * per_worker), ctx.guarded);
    try std.testing.expectEqual(@as(u32, WAIT_TIMEOUT), WaitForSingleObject(ctx.sem, 0));
}

test "finite waits block for at least the timeout on the host clock" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    const event = CreateEventA(0, 0, 0, 0);
    const mutex = findKernelObject(CreateMutexA(0, 0, 0)) orelse return error.NoSlots;
    mutex.mutex_obj.inner.lock(); // Held by no recorded owner: contended.
    defer mutex.mutex_obj.inner.unlock();
    var set = [_]u32{@intCast(event)};
    for (0..3) |kind| {
        const start = runtime.hostMonoNanoTimestamp();
        try std.testing.expectEqual(@as(u32, WAIT_TIMEOUT), switch (kind) {
            0 => WaitForSingleObject(event, 15),
            1 => WaitForSingleObject(mutex.handle, 15),
            else => WaitForMultipleObjects(1, @intFromPtr(&set), 0, 15),
        });
        try std.testing.expect(runtime.hostMonoNanoTimestamp() - start >= 15 * std.time.ns_per_ms);
    }
}

test "SignalObjectAndWait barrier does not lose wakeups on manual-reset SetEvent+ResetEvent" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    const saved_objects = kernel_objects;
    defer kernel_objects = saved_objects;
    kernel_objects = @as([MAX_KERNEL_OBJECTS]KernelObject, @splat(.{}));

    const rounds = 200;
    const Ctx = struct {
        mutex: usize,
        ev: [2]usize,
        arrived: u32 = 0,
        bad: std.atomic.Value(u32) = .init(0),
        fn worker(ctx: *@This()) void {
            for (0..rounds) |r| {
                if (WaitForSingleObject(ctx.mutex, INFINITE) != 0) _ = ctx.bad.fetchAdd(1, .monotonic);
                ctx.arrived += 1;
                if (SignalObjectAndWait(ctx.mutex, ctx.ev[r & 1], 5_000, 0) != 0) {
                    _ = ctx.bad.fetchAdd(1, .monotonic);
                }
            }
        }
    };
    var ctx: Ctx = .{
        .mutex = CreateMutexA(0, 0, 0),
        .ev = .{ CreateEventA(0, 1, 0, 0), CreateEventA(0, 1, 0, 0) }, // two alternating manual-reset events
    };
    const t = try std.Thread.spawn(.{}, Ctx.worker, .{&ctx});
    for (0..rounds) |r| {
        while (true) {
            try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(ctx.mutex, INFINITE));
            const ready = ctx.arrived == r + 1;
            _ = ReleaseMutex(ctx.mutex);
            if (ready) break;
            std.Thread.yield() catch |err| switch (err) {
                error.SystemCannotYield => {},
            };
        }
        // Immediately SetEvent + ResetEvent while worker is parked on ev[r & 1].
        _ = SetEvent(ctx.ev[r & 1]);
        try std.testing.expectEqual(@as(u32, 0), WaitForSingleObject(ctx.mutex, INFINITE));
        _ = ResetEvent(ctx.ev[r & 1]);
        _ = ReleaseMutex(ctx.mutex);
    }
    t.join();
    try std.testing.expectEqual(@as(u32, 0), ctx.bad.load(.monotonic));
    try std.testing.expectEqual(@as(u32, rounds), ctx.arrived);
}

test "single-thread fast path transitions cleanly to multithreaded for CS and TLS" {
    const saved_sections = cs_table;
    const saved_index = CsIndex.slots;
    const saved_next = tls_next;
    const saved_in_use = tls_in_use;
    const saved_threads = tls_threads;
    const saved_tls_used = tls_single_used;
    const saved_spawned = thread_limits.threads_ever_spawned.load(.acquire);
    const saved_main = thread_limits.main_thread_id.load(.acquire);
    defer {
        cs_table = saved_sections;
        CsIndex.slots = saved_index;
        tls_next = saved_next;
        tls_in_use = saved_in_use;
        tls_threads = saved_threads;
        tls_single_used = saved_tls_used;
        thread_limits.threads_ever_spawned.store(saved_spawned, .release);
        thread_limits.main_thread_id.store(saved_main, .release);
    }

    cs_table = @splat(.{});
    CsIndex.slots = @splat(null);
    tls_next = 0;
    tls_in_use = @splat(false);
    tls_threads = @splat(.{});
    tls_single_used = false;
    thread_limits.threads_ever_spawned.store(false, .release);
    thread_limits.main_thread_id.store(0, .release);

    // Populate and exercise CsIndex collision + backward-shift delete in single-thread mode.
    for (1..129) |a| {
        InitializeCriticalSection(a * 16);
        EnterCriticalSection(a * 16);
        EnterCriticalSection(a * 16);
        LeaveCriticalSection(a * 16);
        LeaveCriticalSection(a * 16);
    }
    for (1..65) |a| DeleteCriticalSection(a * 32);
    for (1..65) |a| {
        const surviving = a * 32 - 16;
        try std.testing.expect(CsIndex.find(surviving) != null);
    }

    // Hold a CS and set TLS while single-threaded, then transition to multithreaded.
    const held_cs: usize = 0xCAFE_0000;
    InitializeCriticalSection(held_cs);
    EnterCriticalSection(held_cs);
    const tls_idx = TlsAlloc();
    try std.testing.expectEqual(@as(i32, 1), TlsSetValue(tls_idx, 0x12345));
    try std.testing.expectEqual(@as(usize, 0x12345), TlsGetValue(tls_idx));
    try std.testing.expectEqual(@as(u64, 0), tls_threads[0].thread_id);

    thread_limits.markMultithreaded();
    // Recursive enter by main thread must still succeed after transition.
    EnterCriticalSection(held_cs);
    try std.testing.expectEqual(@as(usize, 0x12345), TlsGetValue(tls_idx));

    if (comptime platform.is_native) {
        const Ctx = struct {
            cs: usize,
            tls_idx: u32,
            worker_entered: std.atomic.Value(bool) = .init(false),
            worker_tls_before: usize = 999,
            worker_tls_after: usize = 0,
            fn run(self: *@This()) void {
                self.worker_tls_before = TlsGetValue(self.tls_idx);
                _ = TlsSetValue(self.tls_idx, 0x99999);
                self.worker_tls_after = TlsGetValue(self.tls_idx);
                EnterCriticalSection(self.cs);
                self.worker_entered.store(true, .release);
                LeaveCriticalSection(self.cs);
                releaseTlsEntryForCurrentThread();
            }
        };
        var ctx: Ctx = .{ .cs = held_cs, .tls_idx = tls_idx };
        const worker = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
        // Release one recursion level: worker must still be blocked.
        LeaveCriticalSection(held_cs);
        std.Thread.yield() catch |err| switch (err) {
            error.SystemCannotYield => {},
        };
        try std.testing.expect(!ctx.worker_entered.load(.acquire));
        // Release final recursion level: worker enters and completes.
        LeaveCriticalSection(held_cs);
        worker.join();
        try std.testing.expect(ctx.worker_entered.load(.acquire));
        try std.testing.expectEqual(@as(usize, 0), ctx.worker_tls_before);
        try std.testing.expectEqual(@as(usize, 0x99999), ctx.worker_tls_after);
        try std.testing.expectEqual(@as(usize, 0x12345), TlsGetValue(tls_idx));
    } else {
        LeaveCriticalSection(held_cs);
        LeaveCriticalSection(held_cs);
    }
    DeleteCriticalSection(held_cs);
}
