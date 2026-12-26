//! Shared x86/x86_64 hardware signal fault handler for Linux and Intel macOS.
//!
//! Translates host signals (`SIGSEGV`/`SIGBUS`, `SIGILL`, `SIGFPE`) during
//! native or 32-bit compat guest execution into:
//!   - `INT 0xFE` thunk dispatch (`compat_handoff.dispatch_from_signal`)
//!   - `CPUID` Pentium Pro spoofing for MSVC6 heuristics
//!   - AppCompat recovery (privileged I/O skip, SIGFPE div-by-zero skip,
//!     NULL-deref skip, Delphi `@LStrCmp` skip, VirtualAlloc auto-commit,
//!     bad/null IP stack recovery)
//!   - SEH dispatch into `RaiseException` via `seh_state`

const std = @import("std");
const builtin = @import("builtin");
const log = @import("../log.zig");
const runtime = @import("../runtime.zig");
const teb = @import("../teb_layout.zig");
const trace = @import("../trace.zig");
const seh_state = @import("seh_state.zig");
const compat_handoff = @import("compat_handoff.zig");
const signal_context = @import("signal_context.zig");

const is_macos = builtin.target.os.tag == .macos;
const native_arch = builtin.target.cpu.arch;
const is_x86 = native_arch == .x86;
const is_x86_64 = native_arch == .x86_64;

const REG = signal_context.REG;
const ucontext_t = signal_context.ucontext_t;

const reg_ip = if (is_x86) REG.EIP else @as(usize, REG.RIP);
const reg_sp = if (is_x86) REG.ESP else @as(usize, REG.RSP);
const reg_ax = if (is_x86) REG.EAX else @as(usize, REG.RAX);
const reg_cx = if (is_x86) REG.ECX else @as(usize, REG.RCX);
const reg_dx = if (is_x86) REG.EDX else @as(usize, REG.RDX);
const reg_bx = if (is_x86) REG.EBX else @as(usize, REG.RBX);
const reg_si = if (is_x86) REG.ESI else @as(usize, REG.RSI);
const reg_di = if (is_x86) REG.EDI else @as(usize, REG.RDI);
const reg_bp = if (is_x86) REG.EBP else @as(usize, REG.RBP);
const reg_fl = if (is_x86) REG.EFL else @as(usize, REG.EFL);

/// Host binary base address: both Linux (x86/x86_64) and Intel macOS
/// (x86_64) place the host executable at `0x70000000`.
const host_code_base: usize = 0x7000_0000;

/// Callbacks supplying OS-specific primitives without importing `platform.zig`
/// (which imports `native.zig`/`macos.zig`).
pub const Hooks = struct {
    compat_cs: u16,
    host_cs: u16,
    read_exception_list: *const fn () u32,
    auto_commit_page: *const fn (page_addr: usize) bool,
    write_stderr: *const fn (msg: []const u8) void,
    exit_process: *const fn (code: u8) noreturn,
};

fn isMemFault(sig: std.posix.SIG) bool {
    if (sig == std.posix.SIG.SEGV) return true;
    if (comptime is_macos) {
        if (sig == std.posix.SIG.BUS) return true;
    }
    return false;
}

/// Never inlined, so on Linux x86_64 no thread-local access moves ahead of the
/// caller's `loadHostFs` switch.
pub noinline fn handleFault(sig: std.posix.SIG, info: *const std.posix.siginfo_t, uctx: *ucontext_t, hooks: Hooks) void {
    const regs = signal_context.gregs(uctx);
    const fault_addr = signal_context.faultAddr(info);
    const ip: usize = @bitCast(regs[reg_ip]);

    // x86_64: check CS to determine if the fault is in guest (32-bit) or host (64-bit) code.
    if (comptime is_x86_64) {
        const cs = signal_context.getCs(uctx);

        // INT 0xFE thunk detection or CPUID trap; works in both compat and 64-bit mode
        if (isMemFault(sig) and ip != 0) {
            const in_pool = if (compat_handoff.pool_range) |r|
                (ip >= r[0] and ip < r[1])
            else
                false;
            if (in_pool or cs == hooks.compat_cs) {
                const code = @as([*]const u8, @ptrFromInt(ip));
                if (code[0] == 0xCD and code[1] == 0xFE) {
                    const thunk_id = @as(*align(1) const u32, @ptrCast(code + 2)).*;
                    if (compat_handoff.dispatch_from_signal) |dispatch|
                        dispatch(uctx, thunk_id);
                    return;
                } else if (code[0] == 0x0F and code[1] == 0xA2) {
                    if (trace.enable_tracing) trace.print("CPUID trapped\n", .{});
                    // CPUID trapped: report a basic Pentium Pro, which satisfies MSVC6 heuristics
                    const leaf = @as(u32, @truncate(@as(usize, @bitCast(regs[reg_ax]))));
                    var eax: u32 = 0;
                    var ebx: u32 = 0;
                    var ecx: u32 = 0;
                    var edx: u32 = 0;
                    switch (leaf) {
                        0 => {
                            eax = 2;
                            ebx = 0x756E6547;
                            edx = 0x49656E69;
                            ecx = 0x6C65746E;
                        },
                        1 => {
                            eax = 0x00000633;
                            ebx = 0x00010800;
                            ecx = 0;
                            edx = (1 << 0) | (1 << 4) | (1 << 5) | (1 << 8) | (1 << 11) | (1 << 15) | (1 << 23) | (1 << 24) | (1 << 25) | (1 << 26);
                        },
                        else => {},
                    }
                    regs[reg_ax] = @bitCast(@as(usize, eax));
                    regs[reg_bx] = @bitCast(@as(usize, ebx));
                    regs[reg_cx] = @bitCast(@as(usize, ecx));
                    regs[reg_dx] = @bitCast(@as(usize, edx));
                    regs[reg_ip] = @bitCast(ip + 2);
                    return;
                }
            }
        }

        // 64-bit host code fault, not guest code.
        if (cs != hooks.compat_cs and ip >= host_code_base) {
            log.fatal("Segfault in host code at IP=0x{X}, fault_addr=0x{X}", .{ ip, fault_addr });
            hooks.exit_process(1);
        }
    }

    // Handle SIGILL: dispatch through SEH like Wine does.
    if (sig == std.posix.SIG.ILL) {
        var has_seh = false;
        if (teb.currentTebAddr() != 0) {
            const seh_head = @as(*const u32, @ptrFromInt(teb.currentTebAddr())).*;
            if (seh_head != 0 and seh_head != 0xFFFFFFFF) has_seh = true;
        }
        if (!has_seh) {
            const seh_fs = hooks.read_exception_list();
            if (seh_fs != 0 and seh_fs != 0xFFFFFFFF) has_seh = true;
        }
        if (has_seh) {
            log.info("AppCompat: SIGILL at 0x{X}, dispatching to SEH", .{ip});
        } else {
            const code = @as([*]const u8, @ptrFromInt(ip));
            var inst_len: usize = 2;
            if (code[0] == 0x0F) {
                if (code[1] == 0x3F) inst_len = 4 else if (code[1] == 0x37) inst_len = 2 else if (code[1] == 0x01) inst_len = 3;
            }
            log.info("AppCompat: SIGILL at 0x{X}, no SEH, skipping {d} bytes", .{ ip, inst_len });
            regs[reg_ip] = @bitCast(ip + inst_len);
            regs[reg_ax] = 0;
            regs[reg_dx] = 0;
            return;
        }
    }

    // Handle SIGFPE (divide by zero) in game or native DLL code: skip the instruction
    if (sig == std.posix.SIG.FPE) {
        const code = @as([*]const u8, @ptrFromInt(ip));
        var inst_len: usize = 2;
        if (code[0] == 0xF7) {
            const modrm = code[1];
            const mod = (modrm >> 6) & 3;
            const rm = modrm & 7;
            if (mod == 0 and rm == 5) inst_len += 4 else if (mod == 1) inst_len += 1 else if (mod == 2) inst_len += 4;
            if (rm == 4 and mod != 3) inst_len += 1;
        }
        log.info("AppCompat: SIGFPE at 0x{X}, skipping {d} bytes", .{ ip, inst_len });
        regs[reg_ip] = @bitCast(ip + inst_len);
        regs[reg_ax] = 0;
        regs[reg_dx] = 0;
        return;
    }

    const is_app_code = (ip >= runtime.app_code_start and ip < runtime.app_code_end);
    const is_pe_data = (ip >= runtime.app_code_end and ip < runtime.app_code_end + 0x200000 and ip >= 0x400000);
    const is_guest_alloc = (ip >= 0x10000 and ip < 0x70000000 and !is_app_code and !is_pe_data);
    const is_native_dll = (ip >= 0x10000000 and ip < 0x30000000) or (ip >= 0xF0000000);

    const ip_in_known_range = (ip >= 0x400000 and ip < 0x900000) or
        (ip >= 0x20140000 and ip < 0x20200000) or
        (ip >= 0x70000000 and ip < 0x80000000) or
        is_native_dll;
    if (isMemFault(sig) and ip != 0 and ip_in_known_range) {
        const code = @as([*]const u8, @ptrFromInt(ip));
        const is_io = switch (code[0]) {
            0xEC, 0xED, 0xEE, 0xEF => true,
            0xE4, 0xE5, 0xE6, 0xE7 => true,
            else => false,
        };
        if (is_io) {
            const ilen: usize = switch (code[0]) {
                0xE4, 0xE5, 0xE6, 0xE7 => 2,
                else => 1,
            };
            log.info("AppCompat: I/O port at 0x{X}, skipping {d} bytes", .{ ip, ilen });
            regs[reg_ip] = @bitCast(ip + ilen);
            regs[reg_ax] = 0;
            return;
        }
    }

    const zine_code_ref = @intFromPtr(&handleFault);
    const is_zine_code = (ip >= zine_code_ref -| (64 * 1024 * 1024)) and
        (ip < zine_code_ref + (64 * 1024 * 1024));

    if (!ip_in_known_range and isMemFault(sig)) {
        const InvalidIPState = struct {
            var recover_count: u32 = 0;
        };
        InvalidIPState.recover_count += 1;

        if (trace.enable_tracing) {
            const esp_dbg: usize = @bitCast(regs[reg_sp]);
            trace.print("AppCompat: Invalid IP=0x{X} (attempt {d})\n", .{ ip, InvalidIPState.recover_count });
            trace.print("  EAX=0x{X} EBX=0x{X} ECX=0x{X} EDX=0x{X}\n", .{
                @as(usize, @bitCast(regs[reg_ax])),
                @as(usize, @bitCast(regs[reg_bx])),
                @as(usize, @bitCast(regs[reg_cx])),
                @as(usize, @bitCast(regs[reg_dx])),
            });
            trace.print("  ESP=0x{X} EBP=0x{X} ESI=0x{X} EDI=0x{X}\n", .{
                esp_dbg,
                @as(usize, @bitCast(regs[reg_bp])),
                @as(usize, @bitCast(regs[reg_si])),
                @as(usize, @bitCast(regs[reg_di])),
            });
            if (esp_dbg > 0x10000 and esp_dbg < 0xFFFFF000) {
                var si: usize = 0;
                while (si < 16) : (si += 1) {
                    const sv = @as(*align(1) const u32, @ptrFromInt(esp_dbg + si * 4)).*;
                    trace.print("  stack[{d}] = 0x{X}\n", .{ si, sv });
                }
            }
        }

        if (InvalidIPState.recover_count <= 3) {
            const esp_r: usize = @bitCast(regs[reg_sp]);
            if (esp_r > 0x10000 and esp_r < 0xFFFFF000) {
                const ret_addr = @as(*align(1) const u32, @ptrFromInt(esp_r)).*;
                if (trace.enable_tracing) trace.print("  [ESP] = 0x{X}, app_code={d}\n", .{ ret_addr, @as(u8, if (ret_addr >= runtime.app_code_start and ret_addr < runtime.app_code_end) 1 else 0) });
                if (ret_addr >= runtime.app_code_start and ret_addr < runtime.app_code_end) {
                    regs[reg_sp] = @bitCast(esp_r + 4);
                    regs[reg_ax] = 0;
                    regs[reg_bx] = 0;
                    regs[reg_ip] = ret_addr;
                    if (trace.enable_tracing) trace.print("AppCompat: Invalid IP=0x{X}, returning to caller 0x{X}\n", .{ ip, ret_addr });
                    return;
                }
            }
        }
        log.fatal("Guest crashed: invalid instruction address 0x{X}, fault_addr=0x{X}", .{ ip, fault_addr });
        hooks.exit_process(1);
    }

    if (ip != 0 and !is_app_code and !is_guest_alloc and !is_native_dll and !is_zine_code and sig != std.posix.SIG.ILL) {
        const BadIPState = struct {
            var last_recover_addr: u32 = 0;
            var recover_count: u32 = 0;
        };
        const esp: usize = @bitCast(regs[reg_sp]);
        if (esp > 0x1000) {
            const stack = @as([*]const u32, @ptrFromInt(esp & ~@as(usize, 3)));
            var found_ret: ?u32 = null;
            var found_idx: usize = 0;
            for (0..200) |si| {
                const val = stack[si];
                if (val >= runtime.app_code_start and val < runtime.app_code_end) {
                    if (BadIPState.last_recover_addr != 0 and BadIPState.recover_count > 3) {
                        const last = BadIPState.last_recover_addr;
                        if (val >= last -| 1024 and val <= last + 1024) continue;
                    }
                    if (found_ret == null) {
                        found_ret = val;
                        found_idx = si;
                    }
                    break;
                }
            }
            if (found_ret) |ret| {
                if (ret == BadIPState.last_recover_addr) {
                    BadIPState.recover_count += 1;
                } else {
                    BadIPState.last_recover_addr = ret;
                    BadIPState.recover_count = 1;
                }
                if (BadIPState.recover_count <= 20) {
                    if (trace.enable_tracing) trace.print("AppCompat: Bad IP=0x{X}, recovering to 0x{X} (count={d})\n", .{ ip, ret, BadIPState.recover_count });
                    regs[reg_ip] = ret;
                    regs[reg_sp] = @bitCast(esp + (found_idx + 1) * 4);
                    regs[reg_ax] = 0;
                    return;
                }
                if (trace.enable_tracing) trace.print("AppCompat: Too many recoveries, giving up\n", .{});
            }
        }
        log.fatal("Segfault in emulator code at IP=0x{X}, fault_addr=0x{X}", .{ ip, fault_addr });
        log.fatal("  EAX=0x{X} ECX=0x{X} EDX=0x{X} EBX=0x{X}", .{
            @as(usize, @bitCast(regs[reg_ax])),
            @as(usize, @bitCast(regs[reg_cx])),
            @as(usize, @bitCast(regs[reg_dx])),
            @as(usize, @bitCast(regs[reg_bx])),
        });
        log.fatal("  ESP=0x{X} EBP=0x{X} ESI=0x{X} EDI=0x{X}", .{
            @as(usize, @bitCast(regs[reg_sp])),
            @as(usize, @bitCast(regs[reg_bp])),
            @as(usize, @bitCast(regs[reg_si])),
            @as(usize, @bitCast(regs[reg_di])),
        });
        const fatal_esp: usize = @bitCast(regs[reg_sp]);
        if (fatal_esp > 0x1000) {
            const stack = @as([*]const u32, @ptrFromInt(fatal_esp));
            log.fatal("  Stack (first 16):", .{});
            for (0..16) |si| {
                log.fatal("    [{d}] = 0x{X}", .{ si, stack[si] });
            }
        }
        hooks.exit_process(1);
    }

    // AppCompat: Handle EIP=0 (null function pointer call or corrupted ret)
    if (ip == 0) {
        const esp: usize = @bitCast(regs[reg_sp]);
        if (esp > 0x1000) {
            const stack = @as([*]const u32, @ptrFromInt(esp & ~@as(usize, 3)));
            log.warn("AppCompat: EIP=0 fault. Stack walk:", .{});
            var found_ret: ?u32 = null;
            var found_idx: usize = 0;
            for (0..200) |si| {
                const val = stack[si];
                if (val >= runtime.app_code_start and val < runtime.app_code_end) {
                    if (found_ret == null) {
                        found_ret = val;
                        found_idx = si;
                    }
                    if (si < 10 or found_ret != null) {
                        log.warn("  stack[{d}] = 0x{X} <app>", .{ si, val });
                    }
                } else if (si < 10) {
                    log.warn("  stack[{d}] = 0x{X}", .{ si, val });
                }
            }
            if (found_ret) |ret| {
                log.info("AppCompat: Recovering to app code 0x{X} (stack[{d}])", .{ ret, found_idx });
                regs[reg_ip] = ret;
                regs[reg_sp] = @bitCast(esp + (found_idx + 1) * 4);
                regs[reg_ax] = 0;
                return;
            }
        }
    }

    // Early re-entrancy check inside RaiseException's SEH dispatch
    if (seh_state.raise_exception_depth > 0) {
        seh_state.handler_faulted = true;
        if (ip != 0 and ip < 0x70000000) {
            const ptr2 = @as([*]const u8, @ptrFromInt(ip));
            const skip2: usize = if (ptr2[0] == 0x89 or ptr2[0] == 0x8B) blk2: {
                const modrm2 = ptr2[1];
                const mod2 = (modrm2 >> 6) & 3;
                const rm2 = modrm2 & 7;
                var s: usize = 2;
                if (rm2 == 4 and mod2 != 3) s += 1;
                if (mod2 == 1) s += 1 else if (mod2 == 2 or (mod2 == 0 and rm2 == 5)) s += 4;
                break :blk2 s;
            } else 2;
            regs[reg_ip] += @intCast(skip2);
            if (ptr2[0] == 0x8B) {
                const dest_idx: usize = switch ((ptr2[1] >> 3) & 7) {
                    0 => reg_ax,
                    1 => reg_cx,
                    2 => reg_dx,
                    3 => reg_bx,
                    4 => reg_sp,
                    5 => reg_bp,
                    6 => reg_si,
                    7 => reg_di,
                    else => unreachable,
                };
                regs[dest_idx] = 0;
            }
        }
        return;
    }

    // AppCompat: skip Delphi @LStrCmp reads and auto-commit VirtualAlloc pages
    if (fault_addr >= 0x1000 and is_app_code and isMemFault(sig)) {
        const ptr3 = @as([*]const u8, @ptrFromInt(ip));
        if (ptr3[0] == 0x8B and (ptr3[2] == 0xFC) and ((ptr3[1] == 0x46) or (ptr3[1] == 0x57))) {
            const reg3 = (ptr3[1] >> 3) & 7;
            const dest: usize = switch (reg3) {
                0 => reg_ax,
                2 => reg_dx,
                else => reg_ax,
            };
            regs[dest] = 0;
            regs[reg_ip] += 3;
            return;
        }

        if (fault_addr >= 0x20000000 and fault_addr < 0x50000000) {
            const page_addr = fault_addr & ~@as(usize, 0xFFF);
            if (hooks.auto_commit_page(page_addr)) {
                if (trace.enable_tracing) trace.print("AppCompat: Auto-committed page at 0x{X} for fault at IP=0x{X}\n", .{ page_addr, ip });
                return;
            }
        }
    }

    // Track repeated faults at the same IP to detect infinite loops.
    const S = struct {
        var last_null_ip: usize = 0;
        var null_repeat_count: u32 = 0;
    };

    const skip_appcompat_null = blk: {
        if (fault_addr < 0x1000 and ip != 0 and is_app_code) {
            if (fault_addr > 0) break :blk false;
            if (ip == S.last_null_ip) {
                S.null_repeat_count += 1;
                if (S.null_repeat_count > 3) break :blk false;
            } else {
                S.last_null_ip = ip;
                S.null_repeat_count = 1;
            }
            const seh_check = hooks.read_exception_list();
            break :blk (seh_check != 0 and seh_check != 0xFFFFFFFF);
        }
        break :blk false;
    };

    if (!skip_appcompat_null) {
        if (fault_addr < 0x1000 and ip != 0) {
            if (S.null_repeat_count > 50) {
                hooks.write_stderr("NULL read loop, aborting.\n");
                hooks.exit_process(1);
            }
        }
        if (fault_addr < 0x1000 and ip != 0) {
            const ptr = @as([*]u8, @ptrFromInt(ip));

            if (ptr[0] == 0xF2 and ptr[1] == 0xAE) {
                log.info("AppCompat: Skipped NULL repnz scasb at 0x{X} (edi=0x{X})", .{ ip, @as(usize, @bitCast(regs[reg_di])) });
                regs[reg_cx] = @bitCast(@as(isize, -2));
                regs[reg_di] = 1;
                regs[reg_ip] += 2;
                return;
            }

            if (ptr[0] == 0xFF and (ptr[1] & 0xF8) == 0x50) {
                log.info("AppCompat: Skipped NULL pointer call at 0x{X} ({X} {X} {X})", .{ ip, ptr[0], ptr[1], ptr[2] });
                regs[reg_ip] += 3;
                regs[reg_sp] += if (is_x86) 4 else 8;
                return;
            }

            const maybe_opcode = ptr[0];
            const is_read = switch (maybe_opcode) {
                0x8A, 0x8B, 0x3B => true,
                else => false,
            };
            const is_store = switch (maybe_opcode) {
                0x88, 0x89, 0xC6, 0xC7, 0x01, 0x29, 0x09, 0x21, 0x31 => true,
                else => false,
            };

            if ((is_read or is_store) and ptr[1] & 0xC0 != 0xC0) {
                const modrm = ptr[1];
                const mod_field = (modrm >> 6) & 3;
                const rm_field = modrm & 7;
                const reg_field = (modrm >> 3) & 7;
                var skip: usize = 2;
                if (rm_field == 4 and mod_field != 3) skip += 1;
                if (mod_field == 0 and rm_field == 5) {
                    skip += 4;
                } else if (mod_field == 1) {
                    skip += 1;
                } else if (mod_field == 2) {
                    skip += 4;
                }
                if (maybe_opcode == 0xC6) skip += 1;
                if (maybe_opcode == 0xC7) skip += 4;

                if (is_read) {
                    const dest_reg_idx: usize = switch (reg_field) {
                        0 => reg_ax,
                        1 => reg_cx,
                        2 => reg_dx,
                        3 => reg_bx,
                        4 => reg_sp,
                        5 => reg_bp,
                        6 => reg_si,
                        7 => reg_di,
                        else => unreachable,
                    };
                    regs[dest_reg_idx] = 0;
                    log.info("AppCompat: Skipped NULL pointer read at 0x{X} (reg={d})", .{ ip, reg_field });
                } else {
                    log.info("AppCompat: Skipped NULL pointer write at 0x{X}", .{ip});
                }
                regs[reg_ip] += @intCast(skip);
                return;
            }
        }
    }

    const exc_code: u32 = if (sig == std.posix.SIG.ILL)
        0xC000001D // EXCEPTION_ILLEGAL_INSTRUCTION
    else
        0xC0000005; // EXCEPTION_ACCESS_VIOLATION

    const raise_addr = seh_state.raise_exception_addr;

    const hw_ctx = &(struct {
        threadlocal var ctx: teb.CONTEXT = undefined;
    }).ctx;
    @memset(std.mem.asBytes(hw_ctx), 0);
    hw_ctx.ContextFlags = 0x10007;
    hw_ctx.Eax = @truncate(@as(usize, @bitCast(regs[reg_ax])));
    hw_ctx.Ecx = @truncate(@as(usize, @bitCast(regs[reg_cx])));
    hw_ctx.Edx = @truncate(@as(usize, @bitCast(regs[reg_dx])));
    hw_ctx.Ebx = @truncate(@as(usize, @bitCast(regs[reg_bx])));
    hw_ctx.Esi = @truncate(@as(usize, @bitCast(regs[reg_si])));
    hw_ctx.Edi = @truncate(@as(usize, @bitCast(regs[reg_di])));
    hw_ctx.Ebp = @truncate(@as(usize, @bitCast(regs[reg_bp])));
    hw_ctx.Esp = @truncate(@as(usize, @bitCast(regs[reg_sp])));
    hw_ctx.Eip = @truncate(ip);
    hw_ctx.EFlags = @truncate(@as(usize, @bitCast(regs[reg_fl])));
    seh_state.saved_hw_context = hw_ctx;

    var esp: u32 = @truncate(@as(usize, @bitCast(regs[reg_sp])));
    if (esp < 0x10000) {
        log.fatal("SEH dispatch: ESP=0x{X} out of range at IP=0x{X}", .{ esp, ip });
        hooks.exit_process(1);
    }
    esp &= ~@as(u32, 3);
    if (comptime is_x86_64) {
        // RaiseException is 64-bit Win64 WINAPI: RSP must be 16n+8 at function
        // entry (for movaps in the prologue) with 32 bytes of shadow space, and
        // the four arguments go in RCX, RDX, R8, R9.
        esp = (esp & ~@as(u32, 15)) - 40;
        @as(*align(1) u64, @ptrFromInt(esp)).* = ip;
        regs[reg_cx] = exc_code;
        regs[reg_dx] = 0;
        regs[REG.R8] = 0;
        regs[REG.R9] = 0;
    } else {
        esp -= 4;
        @as(*align(1) u32, @ptrFromInt(esp)).* = 0;
        esp -= 4;
        @as(*align(1) u32, @ptrFromInt(esp)).* = 0;
        esp -= 4;
        @as(*align(1) u32, @ptrFromInt(esp)).* = 0;
        esp -= 4;
        @as(*align(1) u32, @ptrFromInt(esp)).* = exc_code;
        esp -= 4;
        @as(*align(1) u32, @ptrFromInt(esp)).* = @truncate(ip);
    }

    regs[reg_sp] = esp;
    regs[reg_ip] = @truncate(raise_addr);
    if (comptime is_x86_64) {
        signal_context.setCs(uctx, hooks.host_cs);
    }

    if (trace.enable_tracing) trace.print("SEH: Redirecting to RaiseException(code={x}) for exception at 0x{X}, fault_addr=0x{X}, EAX=0x{X} EBX=0x{X} ECX=0x{X} EDX=0x{X} ESI=0x{X} EDI=0x{X} ESP=0x{X} EBP=0x{X}\n", .{
        exc_code,                           ip,                                 fault_addr,
        @as(usize, @bitCast(regs[reg_ax])), @as(usize, @bitCast(regs[reg_bx])), @as(usize, @bitCast(regs[reg_cx])),
        @as(usize, @bitCast(regs[reg_dx])), @as(usize, @bitCast(regs[reg_si])), @as(usize, @bitCast(regs[reg_di])),
        @as(usize, @bitCast(regs[reg_sp])), @as(usize, @bitCast(regs[reg_bp])),
    });
}
