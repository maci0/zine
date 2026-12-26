//! Platform abstraction layer for native (Linux x86/x86_64/aarch64), macOS
//! and WASM targets.
//! At comptime the backend (native, macos or wasm) is chosen based on the
//! target. All platform-specific code should go through this module.

const builtin = @import("builtin");

/// Native backend targets: Linux x86/x86_64/aarch64 hosts, plus x86-windows
/// for the stub DLL builds (`zig build -Ddll=all`), which compile the same
/// win32 modules through this dispatcher. WASM and macOS have their own
/// backends. Everything else (BSD, freestanding) has none: `native.zig` is
/// Linux syscalls, so fail at compile time.
const native_supported = (builtin.target.os.tag == .linux and
    (builtin.target.cpu.arch == .x86 or builtin.target.cpu.arch == .x86_64 or builtin.target.cpu.arch == .aarch64)) or
    (builtin.target.os.tag == .windows and builtin.target.cpu.arch == .x86);

const backend = blk: {
    if (builtin.target.cpu.arch.isWasm()) break :blk @import("platform/wasm.zig");
    if (builtin.target.os.tag == .macos) break :blk @import("platform/macos.zig");
    if (!native_supported) {
        @compileError("unsupported target for zine platform backend: " ++ @tagName(builtin.target.cpu.arch) ++ "-" ++ @tagName(builtin.target.os.tag) ++ "; supported hosts are x86/x86_64/aarch64 Linux, macOS, WASI (wasm32/wasm64), and x86-windows (stub DLLs only)");
    }
    break :blk @import("platform/native.zig");
};

pub const is_wasm = backend.is_wasm;
pub const is_native = backend.is_native;
pub const is_macos = builtin.target.os.tag == .macos;
pub const is_x86 = backend.is_x86;
pub const is_x86_64 = backend.is_x86_64;

/// True when the target runs all guest x86 code through the software
/// interpreter with a translated GuestMemory buffer (WASM, macOS, and non-x86
/// Linux such as aarch64).
pub const uses_guest_memory = is_wasm or (!is_x86 and !is_x86_64);

/// True when host pointers fit in 32 bits (32-bit hosts and Linux x86_64 via
/// MAP_32BIT). False on 64-bit guest-memory hosts (macOS, wasm64) where host
/// addresses exceed 4 GB and guest pointers must go through GuestMemory.
pub const host_pointers_fit_u32 = !uses_guest_memory or !wide_host;

/// True when the host filesystem is case-insensitive by default (macOS APFS).
pub const case_insensitive_fs = is_macos;

/// Device and inode identity of a host file, used to detect aliases of the
/// same mapped image regardless of path spelling.
pub const FileId = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
};

pub const FsyncError = error{
    BadFile,
    InvalidArg,
    DiskFull,
    IoError,
};

/// True when the host pointer is wider than the guest's fixed 32-bit address
/// space: x86_64 and wasm64. Guest pointers read out of guest memory (an argv
/// array, a callback table) are u32 on these targets and must not be read as
/// host-sized `usize`, which on wasm64 would straddle array elements. A 32-bit
/// host (x86, wasm32) stores them as `usize` directly.
///
/// This is not `is_x86_64`: wasm64 is a 64-bit host without an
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

/// Process ID the guest sees, from `GetCurrentProcessId`. Not the host's pid,
/// which differs on every run: a guest writing it to a file or a log could not
/// be replayed from a seed. Every backend reports the same value, so a native
/// and a wasm run of the same guest agree.
pub const guest_process_id = backend.guest_process_id;
pub const exitProcess = backend.exitProcess;
pub const timestamp = backend.timestamp;
pub const lseek = backend.lseek;

pub const StackBounds = backend.StackBounds;
pub const getStackBounds = backend.getStackBounds;

pub const setupFS = backend.setupFS;
pub const releaseFs = backend.releaseFs;
/// FS selector to load where host code enters 32-bit guest code.
pub const guestFs = if (is_x86_64) backend.guestFs else {};
/// 32-bit compat CS/DS and 64-bit host CS selectors (`0x23`/`0x2B`/`0x33` on
/// Linux; LDT-allocated 32-bit CS/DS and `0x2B` on Intel macOS).
pub const compatCs = if (is_x86_64) backend.compatCs else {};
pub const compatDs = if (is_x86_64) backend.compatDs else {};
pub const hostCs = if (is_x86_64) backend.hostCs else {};
/// Host thread identifier for compat call-slot ownership.
pub const threadId = if (is_x86_64) backend.threadId else {};

pub const readExceptionList = backend.readExceptionList;

pub const installSegfaultHandler = backend.installSegfaultHandler;
pub const mapNullPage = backend.mapNullPage;
pub const raiseStackLimit = backend.raiseStackLimit;

pub const pipe = backend.pipe;
pub const dup = backend.dup;
pub const fileId = backend.fileId;
pub const fsync = backend.fsync;
