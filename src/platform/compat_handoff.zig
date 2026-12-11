//! Compat-thunk handoff state shared by the signal handler and the
//! x86_64 compat thunk pool.
//!
//! Dependency-free on purpose (only its own types): the native signal
//! handler (`platform/native.zig`) must recognise INT 0xFE faults in the
//! compat thunk pool and dispatch them, but importing
//! `x86/compat_thunks.zig` there closed a cycle
//! (`native -> compat_thunks -> platform.zig -> platform/native`).
//! So the pool publishes its range and dispatcher here at `init()`, and
//! the signal handler reads only this leaf — the same role
//! `platform/seh_state.zig` and `platform/interpreter_handoff.zig` play
//! for their cross-layer callbacks.

const signal_context = @import("signal_context.zig");

/// Compat thunk pool address range `[start, end)`, published by
/// `x86/compat_thunks.zig` `init()`. Null until the pool exists; the
/// signal handler then skips the pool-range check.
pub var pool_range: ?[2]usize = null;

/// Services an INT 0xFE fault in the compat pool, registered by
/// `x86/compat_thunks.zig` at `init()`. Null until registered; the
/// signal handler only reaches it for faults inside the pool range,
/// by which time registration has run.
pub var dispatch_from_signal: ?*const fn (uctx: *signal_context.ucontext_t, thunk_id: u32) void = null;
