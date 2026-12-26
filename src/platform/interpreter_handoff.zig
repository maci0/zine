//! Interpreter handoff state shared by the x86 interpreter and the Win32
//! stub layer.
//!
//! Dependency-free on purpose: thread teardown reaches tables of stub modules
//! that import it, so the owners publish their release functions here, as
//! `platform/seh_state.zig` does for the SEH redirect stash.

/// Releases the calling host thread's entry in a per-host-thread kernel32
/// table, registered by the owning stub module (`kernel32/sync.zig` for TLS,
/// `kernel32/error.zig` for last error) via `registerThreadReleases` below.
/// The guest-thread exit path in `kernel32/process.zig` invokes these through
/// this leaf: the stub modules size their tables from the registry in
/// `process.zig`, so importing them there would close a cycle. Null until
/// registered (no-op).
pub var release_tls_entry: ?*const fn () void = null;
pub var release_last_error: ?*const fn () void = null;
pub var release_errno: ?*const fn () void = null;

/// True when the process was started with `--interpret` or `--jit`, so native
/// `CreateThread` spawns interpreted guest threads instead of native/compat64.
pub var interpret_mode: bool = false;

/// Publishes the TLS / last-error release callbacks. Each owning module
/// calls this from its own registration path; repeated stores of the same
/// pointers are harmless.
pub fn registerThreadReleases(tls_release: *const fn () void, last_error_release: *const fn () void, errno_release: *const fn () void) void {
    release_tls_entry = tls_release;
    release_last_error = last_error_release;
    release_errno = errno_release;
}
