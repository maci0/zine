//! Interpreter handoff state shared by the x86 interpreter and the Win32
//! stub layer.
//!
//! Dependency-free on purpose (only its own types): the `x86/execute.zig`
//! dispatcher must recognize two MSVCRT stubs whose calling conventions the
//! generic native-call path cannot serve (`_EH_prolog`, `_ftol`). Importing
//! the stubs closed a cycle, so the stub layer publishes their addresses here
//! at registration time, and the interpreter reads only this leaf — the same
//! role `platform/seh_state.zig` plays for the SEH redirect stash.

/// Host address of the registered MSVCRT `_EH_prolog` stub, or 0 until
/// `win32/msvcrt.zig` registers it. Matched against the native-call target
/// in `x86/execute.zig`'s dispatcher.
pub var eh_prolog_addr: usize = 0;

/// Host address of the registered MSVCRT `_ftol` stub, or 0 until
/// `win32/msvcrt.zig` registers it.
pub var ftol_addr: usize = 0;

/// Releases the calling host thread's entry in a per-host-thread kernel32
/// table, registered by the owning stub module (`kernel32/sync.zig` for TLS,
/// `kernel32/error.zig` for last error) via `registerThreadReleases` below.
/// The guest-thread exit path in `kernel32/process.zig` invokes these
/// through this leaf instead of importing the sibling stub modules, which
/// sized their tables from the registry in `process.zig` -- registry ->
/// sync/error and sync/error -> registry closed a cycle. Null until
/// registered (no-op).
pub var release_tls_entry: ?*const fn () void = null;
pub var release_last_error: ?*const fn () void = null;
pub var release_errno: ?*const fn () void = null;

/// Publishes the TLS / last-error release callbacks. Each owning module
/// calls this from its own registration path; repeated stores of the same
/// pointers are harmless.
pub fn registerThreadReleases(tls_release: *const fn () void, last_error_release: *const fn () void, errno_release: *const fn () void) void {
    release_tls_entry = tls_release;
    release_last_error = last_error_release;
    release_errno = errno_release;
}
