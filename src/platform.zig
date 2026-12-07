//! Platform abstraction layer for native (Linux x86/x86_64) and WASM targets.
//!
//! At comptime the correct backend (native or wasm) is chosen based on the
//! target architecture. All platform-specific code should go through this module.

const builtin = @import("builtin");

const backend = if (builtin.target.cpu.arch.isWasm())
    @import("platform/wasm.zig")
else
    @import("platform/native.zig");

pub const is_wasm = backend.is_wasm;
pub const is_native = backend.is_native;
pub const is_x86 = backend.is_x86;
pub const is_x86_64 = backend.is_x86_64;

/// True when the host pointer is wider than the guest's fixed 32-bit address
/// space: x86_64 and wasm64. Guest pointers read out of guest memory (an argv
/// array, a callback table) are u32 on these targets and must not be read as
/// host-sized `usize`, which on wasm64 would straddle array elements. A 32-bit
/// host (x86, wasm32) stores them as `usize` directly.
///
/// This is deliberately not `is_x86_64`: wasm64 is a 64-bit host without an
/// x86_64 compat backend.
pub const wide_host = @sizeOf(usize) == 8;

pub const mmap = backend.mmap;
pub const munmap = backend.munmap;
pub const mprotect = backend.mprotect;
pub const mprotectExec = backend.mprotectExec;

pub const yield = backend.yield;
pub const sleep = backend.sleep;
pub const Mutex = backend.Mutex;
pub const spawnThread = backend.spawnThread;

/// Process ID the guest sees, from `GetCurrentProcessId`. The guest runs
/// inside the emulator process, so there is no host pid to report: the host's
/// differs on every run, so a guest writing it to a file or a log could not be
/// replayed from a seed. Every backend reports the same value, so a native and
/// a wasm run of the same guest agree.
pub const guest_process_id = backend.guest_process_id;
pub const exitProcess = backend.exitProcess;
pub const timestamp = backend.timestamp;
pub const lseek = backend.lseek;

pub const StackBounds = backend.StackBounds;
pub const getStackBounds = backend.getStackBounds;

pub const setupFS = backend.setupFS;
pub const saveHostFsBase = backend.saveHostFsBase;
pub const useHostFs = backend.useHostFs;
pub const restoreFs = backend.restoreFs;

pub const readExceptionList = backend.readExceptionList;

pub const installSegfaultHandler = backend.installSegfaultHandler;
pub const mapNullPage = backend.mapNullPage;
pub const raiseStackLimit = backend.raiseStackLimit;

pub const pipe = backend.pipe;
pub const dup = backend.dup;
