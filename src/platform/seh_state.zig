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

/// On WASM, the interpreter stashes the guest ESP/EBP here right before each
/// native import call, so RaiseException can run SEH handlers on the app's
/// own stack. Lives here, not in the MSVCRT stub that consumes them, so
/// the interpreter dispatchers reach the handoff through the platform layer
/// instead of importing a Win32 stub module upward.
pub var seh_current_guest_esp: u32 = 0;
pub var seh_current_guest_ebp: u32 = 0;

/// On WASM, when a host-side SEH stub (imported _except_handler3) accepts an
/// exception, it sets this redirect; the interpreter dispatchers apply it to
/// the suspended CPU instead of resuming at the import's return address.
pub var wasm_seh_redirect: ?struct { eip: u32, esp: u32, ebp: u32 } = null;
