//! Interpreter handoff state shared by the x86 interpreter and the Win32
//! stub layer.
//!
//! Dependency-free on purpose (only its own types): the `x86/execute.zig`
//! dispatcher must recognize two MSVCRT stubs whose calling conventions the
//! generic native-call path cannot serve (`_EH_prolog`, `_ftol`), and the
//! MSVCRT SEH filter runner must invoke guest filters through the
//! interpreter. Either side importing the other closed a cycle
//! (`x86/execute -> win32/msvcrt/except -> x86/execute`). So the stub layer
//! publishes, at registration time, the stub addresses and a filter-runner
//! callback here, and the interpreter reads only this leaf — the same role
//! `platform/seh_state.zig` plays for the SEH redirect stash.

/// Host address of the registered MSVCRT `_EH_prolog` stub, or 0 until
/// `win32/msvcrt.zig` registers it. Matched against the native-call target
/// in `x86/execute.zig`'s dispatcher.
pub var eh_prolog_addr: usize = 0;

/// Host address of the registered MSVCRT `_ftol` stub, or 0 until
/// `win32/msvcrt.zig` registers it.
pub var ftol_addr: usize = 0;

/// Runs a guest SEH filter (x86 code at a guest VA) through the interpreter
/// and returns its disposition in EAX, registered by the interpreter side at
/// startup. Null until registered; the MSVCRT filter runner only takes this
/// path on WASM, where the interpreter is always the caller.
pub var run_guest_filter: ?*const fn (filter_addr: u32, frame_ebp: u32, fs_base: u32, stack: []u8) i32 = null;

/// Allocates `size` bytes from the guest heap through the process-wide
/// guest-memory instance, registered by the x86 layer at startup. Null
/// until registered. Returns a guest VA, or 0 on failure — the same
/// contract `GuestMemory.guestAlloc` gives the SEH buffer allocator in
/// `win32/msvcrt/except.zig`, which must not import `x86/execute.zig` (or
/// reach through it to guest memory) to size its reused buffers.
pub var guest_alloc: ?*const fn (size: u32) u32 = null;

/// Owner token for the reused SEH record/context buffers: the guest-memory
/// instance the current buffers were allocated from, or null before the
/// first allocation. Compared by pointer identity against the token the
/// registered `guest_alloc` was bound to; reset together with the buffers
/// when the instance changes.
pub var seh_buffers_owner: ?*const anyopaque = null;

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
pub fn registerThreadReleases(tls_release: *const fn () void, last_error_release: *const fn () void) void {
    release_tls_entry = tls_release;
    release_last_error = last_error_release;
}
pub fn registerErrnoRelease(errno_release: *const fn () void) void {
    release_errno = errno_release;
}
