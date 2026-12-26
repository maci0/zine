//! Host CPU register file and signal context as Linux (x86/x86_64) or Darwin
//! (x86_64) kernels deliver them to `SA_SIGINFO` signal handlers.
//!
//! Plain type definitions and thin accessors: the shared fault handler
//! (`platform/fault_handler.zig`) and x86-64 compat thunks
//! (`x86/compat_thunks.zig`) both inspect and modify a host `ucontext_t` to
//! resume execution without branching on OS-specific struct layouts.

const std = @import("std");
const builtin = @import("builtin");

const native_arch = builtin.target.cpu.arch;
const is_darwin = builtin.target.os.tag == .macos;

// Register indices into the general-purpose register array returned by
// `gregs(uctx)`. Linux x86/x86_64 follow glibc `sys/ucontext.h`; Darwin
// x86_64 follows `__darwin_x86_thread_state64`.
pub const REG = if (is_darwin) struct {
    pub const RAX = 0;
    pub const RBX = 1;
    pub const RCX = 2;
    pub const RDX = 3;
    pub const RDI = 4;
    pub const RSI = 5;
    pub const RBP = 6;
    pub const RSP = 7;
    pub const R8 = 8;
    pub const R9 = 9;
    pub const RIP = 16;
    pub const EFL = 17;
    pub const CS = 18;
    pub const FS = 19;
    pub const GS = 20;
} else if (native_arch == .x86) struct {
    pub const GS = 0;
    pub const FS = 1;
    pub const ES = 2;
    pub const DS = 3;
    pub const EDI = 4;
    pub const ESI = 5;
    pub const EBP = 6;
    pub const ESP = 7;
    pub const EBX = 8;
    pub const EDX = 9;
    pub const ECX = 10;
    pub const EAX = 11;
    pub const TRAPNO = 12;
    pub const ERR = 13;
    pub const EIP = 14;
    pub const CS = 15;
    pub const EFL = 16;
    pub const SS = 18;
} else struct {
    pub const R8 = 0;
    pub const R9 = 1;
    pub const RDI = 8;
    pub const RSI = 9;
    pub const RBP = 10;
    pub const RBX = 11;
    pub const RDX = 12;
    pub const RAX = 13;
    pub const RCX = 14;
    pub const RSP = 15;
    pub const RIP = 16;
    pub const EFL = 17;
    pub const CSGSFS = 18;
    pub const ERR = 19;
    pub const TRAPNO = 20;
};

const greg_t = if (native_arch == .x86) u32 else usize;
pub const gregset_t = if (is_darwin) [21]greg_t else if (native_arch == .x86) [19]greg_t else [23]greg_t;

const fpregset_t_x86 = extern struct {
    cw: u32,
    sw: u32,
    tag: u32,
    ipoff: u32,
    cssel: u32,
    dataoff: u32,
    datasel: u32,
    st: [8]extern struct { significand: [4]u16, exponent: u16 },
    status: u32,
};

/// FXSAVE-shaped x87/SSE register block shared by Linux `fpregset_t_x86_64`
/// (starting at offset 0 of `fpregs`) and Darwin `__darwin_x86_float_state64`
/// (starting at offset 8, after `__fpu_reserved[2]`).
pub const fpregset_t_x86_64 = extern struct {
    cwd: u16 align(1),
    swd: u16 align(1),
    ftw: u16 align(1),
    fop: u16 align(1),
    rip: u64 align(1),
    rdp: u64 align(1),
    mxcsr: u32 align(1),
    mxcr_mask: u32 align(1),
    st: [8]extern struct { significand: [4]u16 align(1), exponent: u16 align(1), padding: [3]u16 align(1) } align(1),
    xmm: [16]extern struct { element: [4]u32 align(1) } align(1),
    padding: [24]u32 align(1),
};

const darwin_float_state64_t = extern struct {
    reserved: [2]u32 align(1),
    fxsave: fpregset_t_x86_64 align(1),
};

/// On Darwin x86_64, signals delivered from 32-bit compat mode may place
/// `ucontext_t` and `__darwin_mcontext64` on a 4-byte aligned guest stack,
/// so all fields use `align(1)` to avoid safe-mode alignment panics.
pub const mcontext_t = if (is_darwin) extern struct {
    es: [2]u64 align(1), // __darwin_x86_exception_state64 (16 bytes)
    gregs: gregset_t align(1), // __darwin_x86_thread_state64 (168 bytes, offset 16)
    fs: darwin_float_state64_t align(1), // __darwin_x86_float_state64 (offset 184)
} else if (native_arch == .x86) extern struct {
    gregs: gregset_t,
    fpregs: *fpregset_t_x86,
    oldmask: u32,
    cr2: u32,
} else extern struct {
    gregs: gregset_t,
    fpregs: *fpregset_t_x86_64,
    __reserved1: [8]u64,
};

pub const ucontext_t = if (is_darwin) extern struct {
    onstack: c_int align(1),
    sigmask: u32 align(1),
    stack: [3]u64 align(1), // stack_t (24 bytes)
    link: ?*ucontext_t align(1),
    mcsize: u64 align(1),
    mcontext: *mcontext_t align(1), // offset 48
} else extern struct {
    flags: usize,
    link: ?*ucontext_t,
    stack: std.posix.stack_t,
    mcontext: mcontext_t,
    sigmask: std.posix.sigset_t,
    fpregs_mem: if (native_arch == .x86) fpregset_t_x86 else fpregset_t_x86_64,
};

pub const FpRegs64 = fpregset_t_x86_64;

comptime {
    if (is_darwin and native_arch == .x86_64) {
        std.debug.assert(@alignOf(ucontext_t) == 1);
        std.debug.assert(@alignOf(mcontext_t) == 1);
        std.debug.assert(@offsetOf(ucontext_t, "mcontext") == 48);
        std.debug.assert(@offsetOf(mcontext_t, "gregs") == 16);
        std.debug.assert(@offsetOf(mcontext_t, "fs") == 184);
        std.debug.assert(@offsetOf(darwin_float_state64_t, "fxsave") == 8);
        std.debug.assert(@offsetOf(fpregset_t_x86_64, "st") == 32);
    }
}

pub inline fn gregs(uctx: *ucontext_t) *align(1) gregset_t {
    return if (is_darwin) &uctx.mcontext.gregs else &uctx.mcontext.gregs;
}

pub inline fn fpregs64(uctx: *ucontext_t) *align(1) FpRegs64 {
    if (is_darwin) {
        // In 32-bit compat/LDT mode XNU delivers `__darwin_mcontext*_full`,
        // whose thread state adds 32 bytes (`__ds`, `__es`, `__ss`, `__gsbase`),
        // shifting `__fs` from offset 184 to 216 (`mcsize` is 744/1064/2088,
        // 40 mod 64, vs 712/1032/2056 which are 8 mod 64).
        const fs_off: usize = if (uctx.mcsize % 64 == 40) 216 else 184;
        return @ptrFromInt(@intFromPtr(uctx.mcontext) + fs_off + 8);
    }
    return uctx.mcontext.fpregs;
}

pub inline fn getCs(uctx: *const ucontext_t) u16 {
    if (is_darwin) {
        return @truncate(uctx.mcontext.gregs[REG.CS]);
    } else if (native_arch == .x86) {
        return @truncate(uctx.mcontext.gregs[REG.CS]);
    } else {
        return @truncate(uctx.mcontext.gregs[REG.CSGSFS]);
    }
}

pub inline fn setCs(uctx: *ucontext_t, cs: u16) void {
    if (is_darwin) {
        uctx.mcontext.gregs[REG.CS] = cs;
    } else if (native_arch == .x86) {
        uctx.mcontext.gregs[REG.CS] = cs;
    } else {
        const csgsfs: usize = uctx.mcontext.gregs[REG.CSGSFS];
        uctx.mcontext.gregs[REG.CSGSFS] = (csgsfs & ~@as(usize, 0xFFFF)) | cs;
    }
}

pub inline fn setFs(uctx: *ucontext_t, fs: u16) void {
    if (is_darwin) {
        uctx.mcontext.gregs[REG.FS] = fs;
    }
}

pub inline fn faultAddr(info: *const std.posix.siginfo_t) usize {
    if (is_darwin) {
        // Avoid assuming 8-byte alignment for siginfo_t delivered on a 32-bit stack.
        const addr_ptr: *align(1) const usize = @ptrFromInt(@intFromPtr(info) + @offsetOf(std.posix.siginfo_t, "addr"));
        return addr_ptr.*;
    }
    return @intFromPtr(info.fields.sigfault.addr);
}
