//! x86 thunking and Win32 API bridge.
//!
//! This module manages the registration and execution of "thunks", short x86
//! code sequences that transition from guest code to native host
//! functions (Win32 API stubs). It provides:
//!   - registerThunk(): registration of stub functions by thunk ID
//!   - dispatch(): called from execute.zig when INT 0xFE is hit
//!   - writeThunkCode(): generate thunk code in guest memory

const std = @import("std");
const cpu_mod = @import("cpu.zig");
const fpu = @import("fpu.zig");
const profiler = @import("../profiler.zig");
const log = @import("../log.zig");
const trace = @import("../trace.zig");
const runtime = @import("../runtime.zig");
const platform = @import("../platform.zig");
const math = @import("../win32/msvcrt/math.zig");
const Convention = @import("../calling_convention.zig").Convention;
const Cpu = cpu_mod.Cpu;

/// A registered thunk entry.
pub const ThunkEntry = struct {
    /// Name of the import (for logging).
    name: []const u8,
    /// Number of stdcall parameters (for ESP adjustment).
    /// If null, the stub manages ESP itself.
    param_count: ?u8,
    /// The stub function to call.  Receives a pointer to the CPU
    /// so it can read arguments from the guest stack and write
    /// the return value to EAX.
    handler: *const fn (*Cpu) void,
    /// Native function address (WASM function table index or host pointer).
    /// Used by dispatchNativeThunk to call the actual stub.
    native_addr: usize = 0,
    /// Stdcall param bytes (n_params * 4) for native dispatch.
    native_param_bytes: u32 = 0,
    /// How the native function takes its arguments and who pops them.
    native_conv: Convention = .stdcall,
    /// Number of fixed params for variadic functions (0 = not variadic).
    /// For variadic stubs like printf(fmt, ap), this is the number of
    /// guest-visible fixed params (e.g., 1 for printf). The dispatch
    /// passes a pointer to the remaining guest stack args as the last arg.
    native_va_fixed: u8 = 0,
    /// Set for a stub with 64-bit or floating-point arguments or result.
    typed_call: ?TypedCall = null,
    /// Set for an export the dispatcher serves itself.
    helper: ?RegisterHelper = null,
};

/// Bytes of guest code per thunk (`CD FE` + 4-byte ID, see `writeThunkCode`).
/// The reserved thunk area must hold `MAX_THUNKS * THUNK_CODE_BYTES`;
/// deriving it from the table size keeps the two from drifting apart (a
/// larger table with a fixed reserve would write past the area into the
/// guest heap). `0xCC` padding after the last slot is never executed.
pub const THUNK_CODE_BYTES: u32 = 6;

/// Maximum number of thunks. Canonical value lives in `runtime.zig`.
pub const MAX_THUNKS = runtime.MAX_THUNKS;

/// Guest bytes to reserve for thunk code: one slot per table entry,
/// rounded up to a page so the area aligns like the stack below it.
pub const THUNK_RESERVE_BYTES: u32 = blk: {
    const need = MAX_THUNKS * THUNK_CODE_BYTES;
    const page: u32 = 4096;
    break :blk @divCeil(need, page) * page;
};

/// Global thunk table (populated during PE loading).
var thunk_entries: [MAX_THUNKS]?ThunkEntry = @splat(null);
var thunk_count: u32 = 0;

/// Capacity of the _initterm callback queue. The queue holds whatever the
/// guest's .CRT init section lists, so its size scales with the number of
/// translation units in the PE, not with anything the emulator controls. A
/// dropped entry is a static constructor that never runs. An MSVC 6 CRT section
/// runs to a few hundred entries, so this leaves several times that headroom;
/// the trampoline that consumes the queue emits five bytes per entry, which the
/// guest heap absorbs.
const max_initterm_callbacks = 4096;

/// Shared _initterm callback queue (WASM only).
///
/// On WASM, _initterm collects guest x86 function addresses here.
/// After the stub returns, x86/execute.zig reads them to build a
/// trampoline.
pub var pending_initterm_callbacks: [max_initterm_callbacks]u32 = @as([max_initterm_callbacks]u32, @splat(0));
pub var pending_initterm_count: usize = 0;

pub fn queueInittermCallback(addr: u32) void {
    if (pending_initterm_count < pending_initterm_callbacks.len) {
        pending_initterm_callbacks[pending_initterm_count] = addr;
        pending_initterm_count += 1;
    } else {
        log.warn("x86 thunks: _initterm queue full, dropping callback 0x{X}", .{addr});
    }
}

/// Build an x86 trampoline in guest memory to execute pending _initterm callbacks.
/// Lives here, beside the callback queue it consumes, so thunks need not
/// import execute.zig (which imports thunks) to run the queue.
/// Each callback is a CALL rel32 to a guest function address, followed by a final RET.
/// The current EIP (CRT return address) is pushed onto the guest stack so the
/// trampoline's RET returns control to the CRT startup code.
pub fn buildInittermTrampoline(cpu: *Cpu) void {
    const count = pending_initterm_count;
    if (count == 0) return;

    // From the shared heap: a callback runs on a copy of it (`callGuest`), whose
    // blocks the stubs would hand out a second time.
    const heap = @import("memory.zig").guest_memory orelse &cpu.memory;
    const trampoline_va = heap.guestAlloc(@intCast(count * 5 + 1));
    if (trampoline_va == 0) return;

    var at = trampoline_va;
    for (pending_initterm_callbacks[0..count]) |func_va| {
        cpu.memory.write8(at, 0xE8); // CALL rel32, relative to its end
        cpu.memory.write32(at + 1, func_va -% (at + 5));
        if (trace.enable_tracing) trace.print("_initterm trampoline: CALL {x} at {x}\n", .{ func_va, at });
        at += 5;
    }
    cpu.memory.write8(at, 0xC3); // RET
    pending_initterm_count = 0;

    // Push the current return address (where CRT code resumes)
    // and redirect EIP to the trampoline
    cpu.push32(cpu.eip);
    cpu.eip = trampoline_va;

    if (trace.enable_tracing) {
        trace.print("_initterm trampoline: {d} funcs at {x}, return to {x}\n", .{ count, trampoline_va, cpu.memory.read32(cpu.esp) });
    }
}

pub fn getEntry(id: u32) ?*const ThunkEntry {
    if (id >= MAX_THUNKS) return null;
    return if (thunk_entries[id]) |*entry| entry else null;
}

/// Register a thunk and return its ID.
pub fn registerThunk(entry: ThunkEntry) u32 {
    if (thunk_count >= MAX_THUNKS) {
        // Returning an ID is mandatory, and 0 is a live thunk: a "full"
        // return of 0 would alias the first registration and dispatch every
        // later import to it. Abort instead.
        log.fatal("x86 thunks: thunk table full ({d} entries)", .{MAX_THUNKS});
        std.process.exit(1);
    }
    const id = thunk_count;
    thunk_entries[id] = entry;
    thunk_count += 1;
    profiler.registerThunkName(id, entry.name);
    return id;
}

/// Write thunk code into guest memory at `addr`.
/// Returns the address after the thunk (for chaining).
///
/// Thunk format (6 bytes):
///   CD FE     INT 0xFE
///   xx xx xx xx  (little-endian thunk_id)
pub fn writeThunkCode(memory: *cpu_mod.GuestMemory, addr: u32, thunk_id: u32) u32 {
    memory.write8(addr, 0xCD);
    memory.write8(addr +% 1, 0xFE);
    memory.write32(addr +% 2, thunk_id);
    return addr +% THUNK_CODE_BYTES;
}

/// Dispatch a thunk call from the interpreter.
/// Called when INT 0xFE is executed.  EIP points past the INT 0xFE
/// opcode (2 bytes) to the 4-byte thunk ID that follows it.
/// We read the thunk ID from EIP and advance past it.
pub fn dispatch(cpu: *Cpu) void {
    // Read thunk_id from code stream (4 bytes after INT 0xFE)
    const thunk_id = cpu.memory.read32(cpu.eip);
    cpu.eip +%= 4;

    if (thunk_id >= MAX_THUNKS) {
        log.err("x86 thunks: invalid thunk ID {d}", .{thunk_id});
        cpu.halted = true;
        return;
    }

    if (thunk_entries[thunk_id]) |*entry| {
        profiler.tickThunk(thunk_id);

        if (trace.enable_tracing) {
            trace.print("THUNK EXEC: {s}\n", .{entry.name});
        }

        // Stash the guest ESP/EBP so RaiseException can run WASM SEH handlers
        // on the app's own stack (this thunk path is how WASM imports dispatch).
        if (comptime platform.uses_guest_memory) {
            const seh_state = @import("../platform/seh_state.zig");
            seh_state.seh_current_guest_esp = cpu.esp;
            seh_state.seh_current_guest_ebp = cpu.ebp;
        }

        if (entry.handler == &dispatchNativeThunk) {
            dispatchNativeThunkEntry(cpu, thunk_id, entry);
        } else {
            entry.handler(cpu);
        }

        // On WASM, a host-side _except_handler3 that accepted sets a redirect:
        // apply it to this CPU instead of resuming at the import's return
        // address (the catch block continues the app from there).
        if (comptime platform.uses_guest_memory) {
            const seh_state = @import("../platform/seh_state.zig");
            if (seh_state.wasm_seh_redirect) |rd| {
                seh_state.wasm_seh_redirect = null;
                cpu.eip = rd.eip;
                cpu.esp = rd.esp;
                cpu.ebp = rd.ebp;
                return;
            }
        }

        // For stdcall: callee pops parameters
        if (entry.param_count) |n| {
            cpu.esp +%= @as(u32, n) * 4;
        }

        // On WASM, _initterm collects guest init function addresses.
        // Build an x86 trampoline to execute them before returning
        // to the guest CRT startup code.
        if (comptime platform.uses_guest_memory) {
            if (pending_initterm_count > 0) {
                buildInittermTrampoline(cpu);
            }
        }
    } else {
        log.err("x86 thunks: unregistered thunk ID {d}", .{thunk_id});
        cpu.halted = true;
    }
}

/// Convenience: read a stdcall parameter from the guest stack.
/// Parameter 0 is at [ESP+0] (after the return address has been consumed
/// by CALL → INT 0xFE sequence), parameter 1 at [ESP+4], etc.
pub fn readParam(cpu: *const Cpu, index: u32) u32 {
    return cpu.memory.read32(cpu.esp +% index * 4);
}

/// Reset the thunk tables (for testing). The import registry goes with the
/// thunk table: isNativeImport consults it on every interpreted instruction,
/// so entries a test registered would otherwise outlive it and answer for an
/// address the rest of the run never registered.
pub fn reset() void {
    thunk_entries = @splat(null);
    thunk_count = 0;
    import_count = 0;
    import_min_addr = std.math.maxInt(usize);
    import_max_addr = 0;
    imports_sorted = false;
    import_filter = @as([FILTER_WORDS]u64, @splat(0));
}

// Native thunk dispatch for WASM. We can't jump to native function pointers
// from guest x86 code. Instead, each import gets an INT 0xFE thunk in guest
// memory. When the thunk fires, dispatchNativeThunk reads args from the guest
// stack and calls the native function.

/// Register a native function as a thunk and return the thunk ID.
pub fn registerNativeThunk(name: []const u8, native_addr: usize, param_bytes: u32, conv: Convention) u32 {
    return registerNativeThunkVA(name, native_addr, param_bytes, conv, 0);
}

/// Register a variadic native function. va_fixed = number of fixed params
/// (e.g. 1 for printf, 2 for sprintf). 0 = not variadic.
pub fn registerNativeThunkVA(name: []const u8, native_addr: usize, param_bytes: u32, conv: Convention, va_fixed: u8) u32 {
    return registerNativeThunkTyped(name, native_addr, param_bytes, conv, va_fixed, null);
}

/// Register a native function that `typed_call`, when given, calls.
pub fn registerNativeThunkTyped(name: []const u8, native_addr: usize, param_bytes: u32, conv: Convention, va_fixed: u8, typed_call: ?TypedCall) u32 {
    return registerThunk(.{
        .name = name,
        .param_count = null,
        .handler = &dispatchNativeThunk,
        .native_addr = native_addr,
        .native_param_bytes = param_bytes,
        .native_conv = conv,
        .native_va_fixed = va_fixed,
        .typed_call = typed_call,
        .helper = registerHelper(name),
    });
}

/// A stub's result, by the guest register it belongs in.
pub const StubValue = struct {
    eax: u32 = 0,
    /// High half of a 64-bit integer.
    edx: ?u32 = null,
    /// A floating-point result, to be pushed on the x87 stack.
    st0: ?f64 = null,

    /// Leaves EDX and the x87 stack alone unless the stub returned in them.
    pub inline fn store(self: StubValue, cpu: *Cpu) void {
        cpu.eax = self.eax;
        if (self.edx) |edx| cpu.edx = edx;
        if (self.st0) |st0| cpu.fpu.push(st0);
    }
};

/// Calls a stub with the exact signature that generic dispatch, which passes
/// each guest dword as one integer, cannot (see `GuestCall` in loader/env.zig).
pub const TypedCall = *const fn (args: *const [16]u32) StubValue;

/// The result of calling a native stub on the guest's behalf.
pub const StubResult = struct {
    value: StubValue,
    /// Bytes the callee pops off the guest stack after the return address.
    pop: u32,
};

/// Calls the native stub at `addr`, through `typed_call` when it has one, the
/// way `conv` passes guest arguments: `stack` holds the dwords above the
/// guest's return address and `ecx` is the guest's ECX, which a thiscall stub
/// takes as its first parameter.
/// `param_bytes` counts every stub parameter, `this` included.
pub fn callStub(addr: usize, typed_call: ?TypedCall, conv: Convention, param_bytes: u32, stack: *const [16]u32, ecx: u32) StubResult {
    return switch (conv) {
        .cdecl => .{ .value = if (typed_call) |call| call(stack) else .{ .eax = callNative(16, .c, addr, stack) }, .pop = 0 },
        .stdcall => .{ .value = if (typed_call) |call| call(stack) else .{ .eax = callNativeByArityPtr(addr, param_bytes, stack) }, .pop = param_bytes },
        .thiscall => blk: {
            var args: [16]u32 = undefined;
            args[0] = ecx;
            @memcpy(args[1..], stack[0..15]);
            break :blk .{ .value = if (typed_call) |call| call(&args) else .{ .eax = callNativeByArityPtr(addr, param_bytes, &args) }, .pop = param_bytes -| 4 };
        },
    };
}

/// Fills `out` with the stub's arguments and zeros any trailing slots.
/// Reads only `param_bytes` because the guest stack may end right after them.
pub fn readArgumentsInto(cpu: *const Cpu, param_bytes: u32, out: *[16]u32) void {
    const count = @min(param_bytes / 4, 16);
    if (count > 0) _ = cpu.memory.readDwords(cpu.esp, out[0..count]);
    if (count < 16) @memset(out[count..], 0);
}

/// The stub's arguments, zeros above them. The guest's stack may end right
/// after the last one.
pub fn readArguments(cpu: *const Cpu, param_bytes: u32) [16]u32 {
    var args: [16]u32 = undefined;
    readArgumentsInto(cpu, param_bytes, &args);
    return args;
}

/// Exports that read or change registers a C call cannot, such as ESP. No host
/// stub can serve them unless the guest runs natively, so the dispatchers do.
pub const RegisterHelper = enum {
    _ftol,
    _chkstk,
    _alloca_probe,
    _EH_prolog,
    _setjmp3,
    longjmp,
    _CIpow,
    _CIfmod,
    _CIatan2,
    _CIsqrt,
    _CIsin,
    _CIcos,
    _CItan,
    _CIasin,
    _CIacos,
    _CIatan,
    _CIexp,
    _CIlog,
    _CIlog10,
    _CIsinh,
    _CIcosh,
    _CItanh,

    /// The operands it takes from the x87 stack.
    pub fn x87Operands(helper: RegisterHelper) u2 {
        return switch (helper) {
            ._ftol => 1,
            ._chkstk, ._alloca_probe, ._EH_prolog, ._setjmp3, .longjmp => 0,
            inline else => |intrinsic| if (math.isBinary(@field(math.intrinsics, @tagName(intrinsic)))) 2 else 1,
        };
    }

    /// Runs the helper as called from `ret_addr`, with that address popped.
    pub fn run(helper: RegisterHelper, cpu: *Cpu, ret_addr: u32) void {
        cpu.eip = ret_addr;
        switch (helper) {
            // A C cast: drops the fraction whatever the control word says.
            ._ftol => {
                const value: u64 = @bitCast(fpu.toInt(i64, 0b11, cpu.fpu.pop()));
                cpu.eax = @truncate(value);
                cpu.edx = @truncate(value >> 32);
            },
            // The guest meets a missing page itself, when it uses it.
            ._chkstk, ._alloca_probe => cpu.esp -%= cpu.eax,
            // Pushes try level -1, the handler that EAX names and the SEH chain
            // head, which it replaces; EBP takes the return address's slot.
            ._EH_prolog => {
                const saved_ebp = cpu.ebp;
                cpu.push32(saved_ebp);
                cpu.ebp = cpu.esp;
                cpu.push32(0xFFFFFFFF);
                cpu.push32(cpu.eax);
                cpu.push32(cpu.memory.read32(cpu.fs_base));
                cpu.memory.write32(cpu.fs_base, cpu.esp);
            },
            // The jmp_buf of the native x86 stubs in win32/msvcrt/except.zig,
            // except that ESP is kept as it is after the return.
            ._setjmp3 => {
                const env = readParam(cpu, 0);
                for ([_]u32{ cpu.ebp, cpu.ebx, cpu.edi, cpu.esi, cpu.esp, ret_addr }, 0..) |value, i| {
                    cpu.memory.write32(env +% @as(u32, @intCast(i)) * 4, value);
                }
                cpu.eax = 0;
            },
            .longjmp => {
                const env = readParam(cpu, 0);
                cpu.eax = @max(readParam(cpu, 1), 1);
                cpu.ebp = cpu.memory.read32(env);
                cpu.ebx = cpu.memory.read32(env +% 4);
                cpu.edi = cpu.memory.read32(env +% 8);
                cpu.esi = cpu.memory.read32(env +% 12);
                cpu.esp = cpu.memory.read32(env +% 16);
                cpu.eip = cpu.memory.read32(env +% 20);
            },
            // MSVC's intrinsics: arguments and result on the x87 stack, the
            // last argument in ST(0).
            inline else => |intrinsic| {
                const function = @field(math.intrinsics, @tagName(intrinsic));
                const last: f64 = @floatCast(cpu.fpu.pop());
                cpu.fpu.push(if (comptime math.isBinary(function)) function(@floatCast(cpu.fpu.pop()), last) else function(last));
            },
        }
    }
};

fn registerHelper(name: []const u8) ?RegisterHelper {
    return std.meta.stringToEnum(RegisterHelper, name);
}

/// Generic handler for native thunks on WASM.
/// Called when INT 0xFE fires for a thunk registered via registerNativeThunk.
fn dispatchNativeThunk(cpu: *Cpu) void {
    const thunk_id = cpu.memory.read32(cpu.eip -% 4);
    if (thunk_id >= MAX_THUNKS) return;
    if (thunk_entries[thunk_id]) |*entry| {
        dispatchNativeThunkEntry(cpu, thunk_id, entry);
    }
}

fn dispatchNativeThunkEntry(cpu: *Cpu, thunk_id: u32, entry: *const ThunkEntry) void {
    const target_addr = entry.native_addr;

    // The CALL instruction pushed a return address.
    const ret_addr = cpu.pop32();

    if (target_addr == 0) {
        log.warn("x86 thunks: null native address for thunk {d} ({s})", .{ thunk_id, entry.name });
        cpu.eax = 0;
        cpu.eip = ret_addr;
        return;
    }

    if (entry.helper) |helper| return helper.run(cpu, ret_addr);

    if (comptime platform.is_native) {
        var args: [16]u32 = undefined;
        readArgumentsInto(cpu, entry.native_param_bytes, &args);

        if (entry.native_va_fixed > 0) {
            const va_idx = entry.native_va_fixed;
            args[va_idx] = cpu.esp +% @as(u32, va_idx * 4);
        }

        const result = callStub(target_addr, entry.typed_call, entry.native_conv, entry.native_param_bytes, &args, cpu.ecx);
        result.value.store(cpu);
        cpu.esp +%= result.pop;
    } else {
        // On WASM, we cannot use indirect function calls through computed
        // pointers (WASM enforces type-checked indirect calls). Stubs that
        // need to work on WASM should use addBuiltinExportComptime which
        // generates a proper thunk handler. This fallback just returns 0.
        log.warn("x86 thunks: native dispatch unsupported on WASM for {s} (addr=0x{X})", .{ entry.name, target_addr });
        cpu.eax = 0;
        // Callee-cleanup conventions still pop their stack arguments even
        // when the call itself is stubbed out; `this` (ECX) is not on the
        // stack, so thiscall pops param_bytes - 4 (see `callStub`).
        switch (entry.native_conv) {
            .stdcall => cpu.esp +%= entry.native_param_bytes,
            .thiscall => cpu.esp +%= entry.native_param_bytes -| 4,
            .cdecl => {},
        }
    }

    cpu.eip = ret_addr;
}

// Comptime native call dispatch, instead of hand-written N-arg switches

/// The integer a native stub takes for each guest dword, zero-extended on
/// x86_64, where the stubs declare usize.
const NativeWord = if (platform.is_x86_64) usize else u32;

/// Calls the WINAPI function at `addr` with `param_bytes` (0, 4, 8, ... 64) of
/// arguments passed by pointer.
pub fn callNativeByArityPtr(addr: usize, param_bytes: u32, args: *const [16]u32) u32 {
    inline for (0..17) |n| {
        if (param_bytes == n * 4) return callNative(n, @import("../calling_convention.zig").WINAPI, addr, args);
    }
    // Unexpected param_bytes: call as cdecl with 16 args
    log.warn("x86: native call unsupported param_bytes={d}", .{param_bytes});
    return callNative(16, .c, addr, args);
}

/// Calls the WINAPI function at `addr` with `param_bytes` (0, 4, 8, ... 64) of
/// arguments.
pub fn callNativeByArity(addr: usize, param_bytes: u32, args: [16]u32) u32 {
    return callNativeByArityPtr(addr, param_bytes, &args);
}

/// Calls the function at `addr` with the first `n` arguments. A cdecl function
/// may be given more than it takes.
fn callNative(comptime n: usize, comptime cc: std.lang.CallingConvention, addr: usize, args: *const [16]u32) u32 {
    const Fn = @Fn(&@as([n]type, @splat(NativeWord)), &@as([n]std.lang.Type.Fn.ParamAttributes, @splat(.{})), NativeWord, .{ .@"callconv" = cc });
    var call_args: std.meta.ArgsTuple(Fn) = undefined;
    inline for (0..n) |i| call_args[i] = args[i];
    return @truncate(@call(.auto, @as(*const Fn, @ptrFromInt(addr)), call_args));
}

// Native import registry: maps resolved native addresses to stdcall
// parameter byte counts.  Used by execute.zig's dispatchNativeCall to
// adjust guest ESP after calling native stubs.
//
// Sorted by addr on first lookup for O(log n) binary search.

const MAX_IMPORTS = 2048;

const ImportEntry = struct {
    /// The address the guest calls (the IAT value).
    addr: usize,
    /// The stub the interpreter calls in its place: `addr` itself, except for
    /// a native x86 thiscall export, whose IAT holds the ECX shim.
    call_addr: usize,
    /// Every stub parameter in bytes (n_params * 4), `this` included.
    param_bytes: u32,
    conv: Convention,
    typed_call: ?TypedCall = null,
    helper: ?RegisterHelper = null,
};

var import_registry: [MAX_IMPORTS]ImportEntry = undefined;
var import_count: u32 = 0;
var import_min_addr: usize = std.math.maxInt(usize);
var import_max_addr: usize = 0;
var imports_sorted: bool = false;

/// One bit per registered import address, set when the address is registered
/// and never cleared (the registry only grows, see registerNativeImport).
/// `isNativeImport` runs on every interpreted instruction, where the address
/// is almost never an import, so a clear bit saves a binary search over the
/// registry. A set bit only means the address might be registered: findImport
/// still does the real lookup, so a collision costs only an extra binary
/// search.
const FILTER_WORDS = 1 << 10; // 8 KiB of filter, one bit per slot
/// Address bits below the shift are ignored, so neighbouring stubs (a vtable
/// of them lands in one page) share a bit instead of each taking their own.
const FILTER_ADDR_SHIFT = 8;
var import_filter = @as([FILTER_WORDS]u64, @splat(0));

/// The filter slot an address lands in: a word index and the bit within it.
const FilterSlot = struct { word: usize, bit: u64 };

inline fn filterSlot(addr: usize) FilterSlot {
    const h = (addr >> FILTER_ADDR_SHIFT) ^ (addr >> 19);
    return .{ .word = (h >> 6) & (FILTER_WORDS - 1), .bit = @as(u64, 1) << @intCast(h & 63) };
}

/// Register a COM vtable method with param count derived from the function type.
/// Returns the truncated 32-bit address for use in COM vtable u32 fields.
/// Deduplicates: shared stubs (Dummy, noop) are only registered once.
pub fn comPtr(comptime func: anytype, comptime name: []const u8) u32 {
    const full_addr: usize = @intFromPtr(&func);
    const addr: u32 = @truncate(full_addr);
    if (comptime !platform.uses_guest_memory) {
        const param_count: u32 = comptime blk: {
            const info = @typeInfo(@TypeOf(func));
            break :blk if (info == .@"fn") @intCast(info.@"fn".param_types.len) else 4;
        };
        if (!isNativeImport(addr)) {
            registerNativeImport(full_addr, "COM", name, param_count * 4);
        }
    }
    return addr;
}

/// Register a resolved import address with its stdcall parameter byte count.
/// Called from loader.zig during import resolution.
pub fn registerNativeImport(addr: usize, dll_name: []const u8, func_name: []const u8, param_bytes: u32) void {
    registerNativeImportTyped(addr, dll_name, func_name, param_bytes, null);
}

/// The same for a stub that `typed_call`, when given, calls.
pub fn registerNativeImportTyped(addr: usize, dll_name: []const u8, func_name: []const u8, param_bytes: u32, typed_call: ?TypedCall) void {
    const is_cdecl = @import("../calling_convention.zig").isCdeclExport(dll_name, func_name);

    // Check for @N suffix (decorated stdcall names)
    var resolved_bytes = param_bytes;
    if (std.mem.findScalarLast(u8, func_name, '@')) |at_pos| {
        if (at_pos > 0) {
            const suffix = func_name[at_pos + 1 ..];
            if (std.fmt.parseInt(u32, suffix, 10)) |n| resolved_bytes = n else |_| {}
        }
    }

    addImport(.{
        .addr = addr,
        .call_addr = addr,
        .param_bytes = resolved_bytes,
        .conv = if (is_cdecl) .cdecl else .stdcall,
        .typed_call = typed_call,
        .helper = registerHelper(func_name),
    });
}

/// Register a thiscall export: the guest calls `entry_addr`, and the
/// interpreter calls `call_addr` with ECX as the first argument. They differ
/// on native x86, where `entry_addr` is the ECX shim.
pub fn registerThiscallImport(entry_addr: usize, call_addr: usize, param_bytes: u32, typed_call: ?TypedCall) void {
    addImport(.{ .addr = entry_addr, .call_addr = call_addr, .param_bytes = param_bytes, .conv = .thiscall, .typed_call = typed_call });
}

fn addImport(entry: ImportEntry) void {
    const addr = entry.addr;
    const slot = filterSlot(addr);
    // Dedupe: skip the O(n) scan whenever the filter bit is clear (guaranteed absent).
    if (import_filter[slot.word] & slot.bit != 0) {
        for (import_registry[0..import_count]) |*existing| {
            if (existing.addr == addr) return;
        }
    }

    if (import_count >= MAX_IMPORTS) {
        // A dropped entry leaves the IAT pointing at host code that
        // isNativeImport() no longer recognizes, so step() would decode host
        // machine bytes as guest x86. Abort instead.
        log.fatal("x86 thunks: native import registry full ({d} entries)", .{MAX_IMPORTS});
        std.process.exit(1);
    }

    import_registry[import_count] = entry;
    import_count += 1;
    if (addr < import_min_addr) import_min_addr = addr;
    if (addr > import_max_addr) import_max_addr = addr;
    imports_sorted = false; // invalidate sort
    import_filter[slot.word] |= slot.bit;
}

/// Sort the import registry by addr for binary search, if not already sorted.
fn ensureImportsSorted() void {
    if (imports_sorted) return;
    const slice = import_registry[0..import_count];
    std.mem.sortUnstable(ImportEntry, slice, {}, struct {
        fn cmp(_: void, a: ImportEntry, b: ImportEntry) bool {
            return a.addr < b.addr;
        }
    }.cmp);
    imports_sorted = true;
}

/// Looks an import entry up by address. Inline because `isNativeImport` asks
/// on every interpreted instruction.
inline fn findImport(addr: usize) ?*const ImportEntry {
    // An empty registry has min > max, so the range test covers it.
    if (addr < import_min_addr or addr > import_max_addr) return null;
    // A clear filter bit means no registered address hashes there, so the
    // search below cannot match and is skipped.
    const slot = filterSlot(addr);
    if (import_filter[slot.word] & slot.bit == 0) return null;
    return findImportSlow(addr);
}

noinline fn findImportSlow(addr: usize) ?*const ImportEntry {
    ensureImportsSorted();
    const slice = import_registry[0..import_count];
    const idx = std.sort.binarySearch(ImportEntry, slice, addr, struct {
        fn cmp(key: usize, entry: ImportEntry) std.math.Order {
            return std.math.order(key, entry.addr);
        }
    }.cmp);
    return if (idx) |i| &slice[i] else null;
}

/// Returns true if the address corresponds to a registered native import.
pub inline fn isNativeImport(addr: u32) bool {
    return findImport(addr) != null;
}

/// The one address whose call means "unresolved import": every unresolved
/// IAT slot is patched to `not_implemented_stub`, so native-call dispatch
/// can gate its call-site scan on a single compare instead of decoding the
/// guest's CALL for every API call.
pub fn isNotImplementedCall(addr: u32) bool {
    return @as(usize, addr) == @intFromPtr(&not_implemented_stub);
}

/// Combined lookup in a single binary search, for dispatchNativeCall. An
/// unregistered address reads as a stdcall stub with no parameters, called
/// where the guest called.
pub fn getImportInfo(addr: u32) ImportEntry {
    if (findImport(addr)) |entry| return entry.*;
    return .{ .addr = addr, .call_addr = addr, .param_bytes = 0, .conv = .stdcall };
}

// Unresolved Import Name Table
// Maps IAT slot addresses to "DLL::FuncName" strings for diagnostics.
// Populated by loader.zig when patching unresolved imports to not_implemented.

const MAX_UNRESOLVED = 512;

const UnresolvedEntry = struct {
    iat_slot_addr: u32,
    name: [128]u8,
    name_len: u8,
};

var unresolved_registry: [MAX_UNRESOLVED]UnresolvedEntry = undefined;
var unresolved_count: u32 = 0;

/// Registers an unresolved import for diagnostic purposes.
pub fn registerUnresolvedImport(iat_slot_addr: u32, dll_name: []const u8, func_name: []const u8) void {
    if (unresolved_count >= MAX_UNRESOLVED) return;
    const entry = &unresolved_registry[unresolved_count];
    entry.iat_slot_addr = iat_slot_addr;
    // "DLL::FuncName", cut to what fits.
    var name: std.Io.Writer = .fixed(&entry.name);
    name.print("{s}::{s}", .{ dll_name, func_name }) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    entry.name_len = @intCast(name.end);
    unresolved_count += 1;
}

/// Look up an unresolved import name by examining the caller's CALL instruction.
/// The return address points just after `FF 15 [addr32]` (6 bytes), so the
/// IAT slot address is at `ret_addr - 4`.
pub fn lookupUnresolvedName(ret_addr: usize) ?[]const u8 {
    if (ret_addr < 6) return null;
    const call_site: [*]const u8 = @ptrFromInt(ret_addr - 6);
    // Check for FF 15 (CALL dword ptr [addr32])
    if (call_site[0] == 0xFF and call_site[1] == 0x15) {
        const iat_slot = @as(*align(1) const u32, @ptrCast(call_site + 2)).*;
        return lookupUnresolvedName_bySlot(iat_slot);
    }
    return null;
}

/// Look up an unresolved import name by IAT slot address directly.
pub fn lookupUnresolvedName_bySlot(iat_slot: u32) ?[]const u8 {
    for (unresolved_registry[0..unresolved_count]) |*entry| {
        if (entry.iat_slot_addr == iat_slot) return entry.name[0..entry.name_len];
    }
    return null;
}

/// The same for a caller that reached the IAT through an import thunk: an
/// `E8 rel32` call to `FF 25 [addr32]`.
fn lookupThunkedName(ret_addr: usize) ?[]const u8 {
    if (ret_addr < 5) return null;
    const call_site: [*]const u8 = @ptrFromInt(ret_addr - 5);
    if (call_site[0] != 0xE8) return null;
    const rel = @as(*align(1) const i32, @ptrCast(call_site + 1)).*;
    const thunk: [*]const u8 = @ptrFromInt(@as(usize, @intCast(@as(isize, @intCast(ret_addr)) + rel)));
    if (thunk[0] != 0xFF or thunk[1] != 0x25) return null;
    return lookupUnresolvedName_bySlot(@as(*align(1) const u32, @ptrCast(thunk + 2)).*);
}

/// Fallback function for unimplemented Win32 APIs, moved from main.zig.
/// It attempts to resolve the name of the missing API and logs a fatal error.
pub fn not_implemented_stub() callconv(.c) void {
    exitUnimplemented(@returnAddress());
}

/// Names the missing API that the guest called right before `ra`, and ends the process.
pub fn exitUnimplemented(ra: usize) noreturn {
    if (lookupUnresolvedName(ra) orelse lookupThunkedName(ra)) |func_name| {
        log.fatal("Unimplemented Win32 API: {s} (called from 0x{X})", .{ func_name, ra });
    } else {
        log.fatal("Unimplemented Win32 API called from 0x{X}", .{ra});
        const esp: usize = @frameAddress();
        if (esp > 0x1000) {
            const stack = @as([*]const u32, @ptrFromInt(esp));
            log.fatal("  Stack context:", .{});
            for (0..8) |i| {
                log.fatal("    [{d}] = 0x{X}", .{ i, stack[i] });
            }
        }
    }
    std.process.exit(1);
}

// Tests

const testing = std.testing;

fn testHandler(cpu: *Cpu) void {
    // Simple stub: return param0 + param1
    const a = readParam(cpu, 0);
    const b = readParam(cpu, 1);
    cpu.eax = a + b;
}

test "thunks: register and dispatch" {
    reset();
    defer reset();
    const id = registerThunk(.{
        .name = "test_add",
        .param_count = 2,
        .handler = &testHandler,
    });
    try testing.expectEqual(@as(u32, 0), id);

    var mem: [256]u8 = @splat(0);
    var cpu = Cpu{ .memory = cpu_mod.GuestMemory{ .base = &mem } };
    cpu.esp = 200;

    // Push two params (stdcall: right to left)
    cpu.push32(7); // param1
    cpu.push32(3); // param0

    // Write thunk code at EIP
    cpu.eip = 100;
    // The dispatch function reads thunk_id from EIP
    cpu.memory.write32(100, id);
    cpu.eip = 100;

    dispatch(&cpu);

    try testing.expectEqual(@as(u32, 10), cpu.eax); // 3 + 7
    // ESP should be adjusted by 2*4 = 8 for stdcall
    try testing.expectEqual(@as(u32, 200), cpu.esp);
}

test "thunks: _ftol returns EDX:EAX and preserves the caller stack" {
    reset();
    defer reset();
    const id = registerNativeThunk("_ftol", @intFromPtr(&testHandler), 0, .cdecl);
    // control_word 0x0B7F below is RC=up (0b10), which a C cast ignores.
    const cases = [_]struct { value: f64, expected: i64 }{
        .{ .value = 4294967297.75, .expected = 4294967297 },
        .{ .value = -1.75, .expected = -1 },
        .{ .value = 3.5, .expected = 3 },
        .{ .value = std.math.nan(f64), .expected = std.math.minInt(i64) },
        .{ .value = 9223372036854775808.0, .expected = std.math.minInt(i64) },
    };
    for (cases) |case| {
        var mem: [256]u8 = @splat(0);
        var cpu = Cpu{ .memory = cpu_mod.GuestMemory{ .base = &mem } };
        cpu.esp = 200;
        cpu.push32(0x12345678);
        cpu.fpu.control_word = 0x0B7F;
        cpu.fpu.push(42.0);
        cpu.fpu.push(case.value);
        cpu.memory.write32(100, id);
        cpu.eip = 100;

        dispatch(&cpu);

        const result = (@as(u64, cpu.edx) << 32) | cpu.eax;
        try testing.expectEqual(case.expected, @as(i64, @bitCast(result)));
        try testing.expectEqual(@as(u32, 0x12345678), cpu.eip);
        try testing.expectEqual(@as(u32, 200), cpu.esp);
        try testing.expectEqual(@as(u3, 7), cpu.fpu.top);
        try testing.expectEqual(@as(f80, 42.0), cpu.fpu.st(0));
    }
}

test "thunks: _EH_prolog links a frame where the return address was" {
    reset();
    defer reset();
    const id = registerNativeThunk("_EH_prolog", @intFromPtr(&testHandler), 0, .cdecl);
    var mem: [256]u8 = @splat(0);
    var cpu = Cpu{ .memory = cpu_mod.GuestMemory{ .base = &mem } };
    cpu.memory.write32(16, 0xAAAA); // FS:[0]
    cpu.memory.write32(200, 0xCCCC); // belongs to the caller
    cpu.fs_base = 16;
    cpu.eax = 0x401000;
    cpu.ebp = 0xBBBB;
    cpu.esp = 200;
    cpu.push32(0x12345678);
    cpu.memory.write32(100, id);
    cpu.eip = 100;

    dispatch(&cpu);

    try testing.expectEqual(0x12345678, cpu.eip);
    try testing.expectEqual(196, cpu.ebp);
    try testing.expectEqual(184, cpu.esp);
    try testing.expectEqual(184, cpu.memory.read32(16));
    for ([_]u32{ 0xAAAA, 0x401000, 0xFFFFFFFF, 0xBBBB, 0xCCCC }, 0..) |value, i| {
        try testing.expectEqual(value, cpu.memory.read32(184 + @as(u32, @intCast(i)) * 4));
    }
}

fn testThiscall(this: u32, a: u32, b: u32) callconv(@import("../calling_convention.zig").WINAPI) u32 {
    return this * 100 + a * 10 + b;
}

test "thunks: thiscall passes ECX as this and pops only the stack args" {
    reset();
    defer reset();
    const id = registerNativeThunk("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@K@Z", @intFromPtr(&testThiscall), 12, .thiscall);
    var mem: [256]u8 = @splat(0);
    var cpu = Cpu{ .memory = cpu_mod.GuestMemory{ .base = &mem } };
    cpu.esp = 200;
    cpu.push32(3);
    cpu.push32(2);
    cpu.push32(0x12345678);
    cpu.ecx = 1;
    cpu.memory.write32(100, id);
    cpu.eip = 100;

    dispatch(&cpu);

    try testing.expectEqual(@as(u32, 123), cpu.eax);
    try testing.expectEqual(@as(u32, 0x12345678), cpu.eip);
    try testing.expectEqual(@as(u32, 200), cpu.esp);
}
test "thunks: duplicate native import registration keeps first entry" {
    reset();
    defer reset();
    registerNativeImport(0x12345000, "KERNEL32.dll", "FakeA", 12);
    registerNativeImport(0x12345000, "KERNEL32.dll", "FakeB", 20);
    // The second registration of the same address must be ignored.
    try testing.expectEqual(@as(u32, 12), getImportInfo(0x12345000).param_bytes);
}

test "thunks: import address filter never hides a registered address" {
    if (comptime !platform.host_pointers_fit_u32) return error.SkipZigTest;
    reset();
    defer reset();
    // Addresses chosen to differ only in the bits the filter hashes, plus one
    // that shares a filter word with an earlier entry: the filter may collide,
    // but it must never clear a bit that a registered address needs.
    const addrs = [_]u32{
        0x1000_0000,
        0x1000_0100,
        0x1000_1000,
        0x2000_0001,
        0x0804_1234,
        @intCast(@intFromPtr(&testHandler)),
    };
    for (addrs, 0..) |addr, i| {
        registerNativeImport(addr, "KERNEL32.dll", "Filtered", @intCast(i + 1));
    }
    for (addrs, 0..) |addr, i| {
        try testing.expect(isNativeImport(addr));
        try testing.expectEqual(@as(u32, @intCast(i + 1)), getImportInfo(addr).param_bytes);
    }
    // An unregistered address whose filter bits are all clear is a miss, and
    // one whose bits happen to be set still resolves to nothing.
    try testing.expect(!isNativeImport(0x7000_0000));
    try testing.expectEqual(@as(u32, 0), getImportInfo(0).param_bytes);
}

test "thunks: _initterm queue holds a full CRT init section" {
    // 512 entries: an MSVC 6 .CRT section of a few hundred static
    // initializers. Dropping one would skip a static constructor.
    const queued = 512;
    pending_initterm_count = 0;
    defer pending_initterm_count = 0;

    for (0..queued) |i| {
        const addr: u32 = 0x0040_0000 + @as(u32, @intCast(i));
        queueInittermCallback(addr);
        try testing.expectEqual(addr, pending_initterm_callbacks[i]);
    }

    try testing.expectEqual(@as(usize, queued), pending_initterm_count);
    // Capacity tests follow at end of file.
}

test "thunks: reserved guest area holds one code slot per table entry" {
    try testing.expect(THUNK_RESERVE_BYTES >= MAX_THUNKS * THUNK_CODE_BYTES);
    try testing.expectEqual(@as(u32, 0), THUNK_RESERVE_BYTES % 4096);
}

test "thunks: writeThunkCode advances by THUNK_CODE_BYTES and round-trips" {
    var buf: [16]u8 = @splat(0xCC);
    var mem = cpu_mod.GuestMemory{ .base = &buf, .base_addr = 0x1000 };
    const next = writeThunkCode(&mem, 0x1000, 0x00AB_CDEF);
    try testing.expectEqual(@as(u32, 0x1000 + THUNK_CODE_BYTES), next);
    try testing.expectEqual(@as(u8, 0xCD), buf[0]);
    try testing.expectEqual(@as(u8, 0xFE), buf[1]);
    try testing.expectEqual(@as(u32, 0x00AB_CDEF), std.mem.readInt(u32, buf[2..6], .little));
}

test "thunks: a stub takes its arguments from the very top of the stack" {
    if (comptime !platform.is_x86_64 or platform.uses_guest_memory) return error.SkipZigTest;
    reset();
    defer reset();
    const id = registerNativeThunk("one argument", @intFromPtr(&struct {
        fn stub(value: usize) callconv(@import("../calling_convention.zig").WINAPI) usize {
            return value + 1;
        }
    }.stub), 4, .stdcall);
    const pages = try platform.mmap(null, 8192, false, -1, 0, false, false);
    defer platform.munmap(pages);
    const base: u32 = @intCast(@intFromPtr(pages.ptr));
    try platform.mprotect(base + 4096, 4096, false, false, false);
    var cpu = Cpu{ .memory = .{ .base = &.{}, .native_linear = true } };
    _ = writeThunkCode(&cpu.memory, base, id);
    cpu.eip = base + 2;
    cpu.esp = base + 4096;
    cpu.push32(41);
    cpu.push32(0x401000);
    dispatch(&cpu);
    try testing.expectEqual(@as(u32, 42), cpu.eax);
    try testing.expectEqual(base + 4096, cpu.esp);
}

test "thunks: readArgumentsInto and pointer-based callStub zero-pad tail and preserve conventions" {
    var mem: [256]u8 = @splat(0);
    var cpu = Cpu{ .memory = cpu_mod.GuestMemory{ .base = &mem }, .esp = 128 };
    cpu.memory.write32(128, 11);
    cpu.memory.write32(132, 22);

    var args: [16]u32 = @splat(0xDEAD_BEEF);
    readArgumentsInto(&cpu, 8, &args);
    try testing.expectEqual(@as(u32, 11), args[0]);
    try testing.expectEqual(@as(u32, 22), args[1]);
    for (args[2..]) |v| try testing.expectEqual(@as(u32, 0), v);

    if (comptime !platform.is_native) return;
    const stdcall_fn = struct {
        fn f(a: u32, b: u32) callconv(@import("../calling_convention.zig").WINAPI) u32 {
            return a * 100 + b;
        }
    }.f;
    const cdecl_fn = struct {
        fn f(a: u32, b: u32) callconv(.c) u32 {
            return a + b * 10;
        }
    }.f;

    const r_std = callStub(@intFromPtr(&stdcall_fn), null, .stdcall, 8, &args, 0);
    try testing.expectEqual(@as(u32, 1122), r_std.value.eax);
    try testing.expectEqual(@as(u32, 8), r_std.pop);

    const r_cdecl = callStub(@intFromPtr(&cdecl_fn), null, .cdecl, 8, &args, 0);
    try testing.expectEqual(@as(u32, 231), r_cdecl.value.eax);
    try testing.expectEqual(@as(u32, 0), r_cdecl.pop);

    const r_this = callStub(@intFromPtr(&testThiscall), null, .thiscall, 12, &args, 7);
    try testing.expectEqual(@as(u32, 7 * 100 + 11 * 10 + 22), r_this.value.eax);
    try testing.expectEqual(@as(u32, 8), r_this.pop);
}
