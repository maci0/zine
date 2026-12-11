//! KERNEL32 process-global state shared by the stub submodules.
//!
//! Dependency-light on purpose: only the loader env/module types, so
//! `kernel32/*.zig` stubs can read the registered environment and main
//! module without importing the `kernel32.zig` facade — which imports
//! them for registration. That edge closed a cycle
//! (`kernel32 -> kernel32/file -> kernel32/sync -> kernel32/process ->
//! kernel32`). The facade's `register()` writes `global_env` here and
//! entry points publish the main module here; everyone else reads.

const env = @import("../../loader/env.zig");
const module = @import("../../loader/module.zig");

pub var global_env: ?*env.Environment = null;
pub var main_module_handle: usize = 0;
/// The module `main_module_handle` names. On WASM that handle is the guest
/// ImageBase rather than the host mapping, so the registry cannot find it.
pub var main_module: ?*module.Module = null;

/// Resolves a guest HINSTANCE/HMODULE to the module mapped there. A null
/// handle names nothing: callers that allow it to mean the running
/// executable substitute `main_module_handle` first.
pub fn moduleForInstance(handle: usize) ?*module.Module {
    if (handle != 0 and handle == main_module_handle) {
        if (main_module) |m| return m;
    }
    const genv = global_env orelse return null;
    return genv.registry.moduleForHandle(handle);
}
