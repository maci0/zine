//! Guest-thread capacity shared by the kernel32 thread registry and the
//! per-host-thread tables sized from it (TLS in `kernel32/sync.zig`, last
//! error in `kernel32/error.zig`).
//!
//! Dependency-free leaf on purpose: those tables are sized
//! `MAX_GUEST_THREADS + 1`, and importing the registry module
//! (`kernel32/process.zig`) for the constant made each of them part of a
//! cycle with it — the thread-exit path in the registry releases their
//! entries, so the edges ran both ways for one integer. Sibling stub modules
//! size from this leaf instead; the registry re-exports the constant as
//! `MAX_GUEST_THREADS` for its existing readers.

/// Maximum number of guest threads tracked by the kernel32 thread registry.
pub const MAX_GUEST_THREADS = 32;
