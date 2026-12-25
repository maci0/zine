//! Guest-thread capacity shared by the kernel32 thread registry and the
//! per-host-thread tables sized from it (TLS in `kernel32/sync.zig`, last
//! error in `kernel32/error.zig`).
//!
//! Keep it free of imports: those tables are sized `MAX_GUEST_THREADS + 1`, and
//! importing the registry module (`kernel32/process.zig`) for the constant
//! would be a cycle, since the thread-exit path in the registry releases their
//! entries. The registry re-exports the constant as `MAX_GUEST_THREADS`.

/// Maximum number of guest threads tracked by the kernel32 thread registry.
pub const MAX_GUEST_THREADS = 32;
