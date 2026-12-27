//! Guest-thread capacity shared by the kernel32 thread registry and the
//! per-host-thread tables sized from it (TLS in `kernel32/sync.zig`, last
//! error in `kernel32/error.zig`).
//!
//! Keep it free of imports: those tables are sized `MAX_GUEST_THREADS + 1`, and
//! importing the registry module (`kernel32/process.zig`) for the constant
//! would be a cycle, since the thread-exit path in the registry releases their
//! entries. The registry re-exports the constant as `MAX_GUEST_THREADS`.

const std = @import("std");

/// Maximum number of guest threads tracked by the kernel32 thread registry.
pub const MAX_GUEST_THREADS = 32;

/// Host thread ID that transitioned the process out of single-threaded mode
/// (captured once before spawning the first worker thread). Per-thread tables
/// stamp slot 0 with this ID on first multithreaded access so values written
/// while single-threaded stay owned by the main thread.
/// Uses `std.Thread.Id` (32-bit on x86/Linux/WASI, 64-bit on 64-bit macOS) so
/// pentium x86 builds never require 64-bit atomics.
pub var main_thread_id: std.atomic.Value(std.Thread.Id) = .init(0);

/// Set monotonically before spawning any secondary thread that can run guest
/// code (CreateThread, winmm timer thread, DirectSound mixer callbacks). While
/// false, per-thread Win32 tables serve slot 0 directly with zero `gettid`
/// syscalls, mutexes, or table scans.
pub var threads_ever_spawned: std.atomic.Value(bool) = .init(false);

pub inline fn isSingleThreaded() bool {
    return !threads_ever_spawned.load(.acquire);
}

pub fn markMultithreaded() void {
    if (!threads_ever_spawned.load(.acquire)) {
        _ = main_thread_id.cmpxchgStrong(0, std.Thread.getCurrentId(), .release, .monotonic);
        threads_ever_spawned.store(true, .release);
    }
}
