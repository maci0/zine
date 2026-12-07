//! SEH handoff state shared by the signal handler and `RaiseException`.
//!
//! Dependency-free on purpose (only its own types): the native signal
//! handler (`platform/native.zig`) writes the faulting context here and
//! redirects to the registered `RaiseException` address, so it must not
//! import the Win32 stub layer in `win32/kernel32/error.zig`, which in turn
//! imports `platform.zig`. This module is the one-way leaf both sides share,
//! the same role `win32/teb_layout.zig` plays for the TEB globals.

/// Address of KERNEL32 `RaiseException`, registered at startup by the stub
/// layer (`win32/kernel32.zig`). 0 until registered; the signal handler
/// only redirects when a hardware fault reaches SEH dispatch, by which
/// time registration has run.
pub var raise_exception_addr: usize = 0;

/// Depth of nested `RaiseException` dispatch. The signal handler reads it
/// to detect a fault inside a handler; `RaiseException` guards re-entry.
pub var raise_exception_depth: u32 = 0;

/// Set when a nested exception occurs during handler execution.
/// The handler dispatch loop checks this to skip the faulting handler.
pub var handler_faulted: bool = false;

/// Saved signal context when dispatching SEH from a signal handler.
pub var signal_context: ?*@import("signal_context.zig").ucontext_t = null;

/// Saved CONTEXT from signal handler for hardware exceptions (SIGILL/SIGSEGV).
pub var saved_hw_context: ?*@import("../win32/teb_layout.zig").CONTEXT = null;
