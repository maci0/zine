//! Win32 environment and module management.
//!
//! This module defines the Win32 environment, which handles module registration,
//! built-in export management, and import resolution for both native and WASM
//! execution.

const std = @import("std");
const pe = @import("../pe.zig");
const Registry = @import("registry.zig").Registry;
const x86_cpu = @import("../x86/cpu.zig");
const x86_thunks = @import("../x86/thunks.zig");
const platform = @import("../platform.zig");
const runtime = @import("../runtime.zig");
const log = @import("../log.zig");

fn ErrorSetOf(comptime func: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(func)).@"fn".return_type.?).error_union.error_set;
}

const Cpu = x86_cpu.Cpu;
const GuestMemory = x86_cpu.GuestMemory;
const StubValue = x86_thunks.StubValue;

/// Represents a built-in export from a stub DLL.
pub const BuiltinExport = struct {
    /// The registered name, which outlives any thunk. Empty for a PE export.
    name: []const u8 = "",
    /// Host address of the stub function, or guest VA of the relocated data.
    addr: usize,
    /// Number of bytes to pop from the guest stack (for stdcall).
    param_bytes: u32,
    /// On WASM, a comptime-generated handler that reads args from the guest
    /// stack and calls the actual stub function with the correct signature.
    /// Null on native (where we can use @ptrFromInt to call directly).
    thunk_handler: ?*const fn (*Cpu) void = null,
    /// Whether this export is a host native stub (true) or a guest PE export (false).
    is_native: bool = true,
    /// True if this is a data export (e.g., _iob, _adjust_fdiv) as opposed to
    /// a function export. On WASM, data exports are written directly to the IAT
    /// as data addresses, while function exports get thunk code.
    is_data: bool = false,
    /// Size in bytes of the data export (only meaningful when is_data == true).
    data_size: u32 = 0,
    /// Native dispatch: calls a stub whose arguments or result are 64-bit or
    /// floating-point. Null for the others, which take their dwords as they are.
    typed_call: ?x86_thunks.TypedCall = null,
    /// Number of fixed params for variadic functions (0 = not variadic).
    /// Used on x86_64 compat mode to pass a guest stack pointer as the va_list arg.
    va_fixed: u8 = 0,
    /// Calling convention (cdecl / stdcall / thiscall), decided at
    /// registration. Dispatch reads it from here instead of deriving it from
    /// DLL+name. Raw/data exports carry no typed signature; dispatch
    /// falls back to naming for those. A C++ member (`.thiscall`) passes
    /// `this` in ECX and the callee pops the stack arguments; the stub
    /// takes `this` as its first parameter.
    conv: ?Convention = null,
    /// On native x86, the address the guest calls for a thiscall export: a
    /// shim that moves ECX onto the stack before jumping to `addr`. Zero
    /// elsewhere, where the dispatcher passes ECX itself.
    thiscall_entry: usize = 0,
};

pub const Convention = @import("../calling_convention.zig").Convention;

/// A native x86 entry point for a thiscall stub declared as stdcall with
/// `this` first: inserts ECX below the return address, so the stub's stdcall
/// pop also removes it.
fn thiscallShim(comptime func: anytype) usize {
    return @intFromPtr(&struct {
        fn shim() callconv(.naked) void {
            asm volatile (
                \\pop %%eax
                \\push %%ecx
                \\push %%eax
                \\jmp *%[target:P]
                :
                : [target] "X" (&func),
            );
        }
    }.shim);
}

/// Represents a built-in module (DLL) with its registered exports.
pub const BuiltinModule = struct {
    /// Handle to the fake PE header page for this module.
    handle: usize,
    /// The same page as `handle`, retained so deinit can release it.
    header: []align(4096) u8,
    /// True when `header` came from platform.mmap and must be munmap'd
    /// rather than freed through the allocator.
    handle_is_mapped: bool,
    /// Mapping from function name to export metadata.
    exports: std.StringHashMap(BuiltinExport),

    fn deinit(self: *BuiltinModule, allocator: std.mem.Allocator) void {
        self.exports.deinit();
        if (self.handle_is_mapped) {
            platform.munmap(self.header);
        } else {
            allocator.free(self.header);
        }
    }
};

/// The function type behind a stub given as a function or a pointer to one.
fn FnType(comptime func: anytype) type {
    const T = @TypeOf(func);
    if (@typeInfo(T) == .@"fn") return T;
    if (@typeInfo(T) == .pointer and @typeInfo(@typeInfo(T).pointer.child) == .@"fn") return @typeInfo(T).pointer.child;
    @compileError("a builtin export requires a function or function pointer");
}

// WASM thunk conversions between guest register/stack values and stub types.

// Convert any return value to u32 for EAX.
// For pointer return types on WASM, reverse-translate
// host address back to guest VA so the x86 code gets
// a valid guest-space pointer.
fn toU32(val: anytype, memory: ?*const GuestMemory) u32 {
    const T = @TypeOf(val);
    const ti = @typeInfo(T);
    return switch (ti) {
        .void, .noreturn => 0,
        .pointer => blk: {
            const host_addr = @intFromPtr(val);
            if (host_addr == 0) break :blk 0;
            // Reverse translate: host addr → guest VA
            if (memory) |mem| {
                const offset = host_addr -% @intFromPtr(mem.base.ptr);
                if (offset < mem.base.len) break :blk mem.base_addr +% @as(u32, @intCast(offset));
            }
            break :blk @as(u32, @truncate(host_addr));
        },
        .optional => if (val) |v| toU32(v, memory) else 0,
        .int => |int_info| if (int_info.signedness == .signed)
            @truncate(@as(u64, @bitCast(@as(i64, val))))
        else
            @truncate(@as(u64, val)),
        .bool => @intFromBool(val),
        else => 0,
    };
}

/// Whether a value fills two guest stack slots, or EDX:EAX. `usize` stays one
/// slot on every host.
fn isTwoDwords(comptime T: type) bool {
    return T == f64 or T == i64 or T == u64;
}

/// The guest stack slots the parameters of `Fn` fill.
fn argDwords(comptime Fn: type) comptime_int {
    comptime {
        var count = 0;
        for (@typeInfo(Fn).@"fn".param_types) |param| count += if (isTwoDwords(param.?)) 2 else 1;
        return count;
    }
}

/// Whether the dwords of a guest call do not fit `Fn` as they are: 64-bit
/// arguments and results fill two, floating-point ones live in the x87 stack.
fn needsGuestCall(comptime Fn: type) bool {
    comptime {
        const info = @typeInfo(Fn).@"fn";
        const isWide = struct {
            fn f(T: type) bool {
                return isTwoDwords(T) or T == f32;
            }
        }.f;
        for (info.param_types) |param| if (isWide(param.?)) return true;
        return isWide(info.return_type.?);
    }
}

/// Calls the stub `func` with dwords read from the guest stack and names the
/// register its result belongs in.
fn GuestCall(comptime func: anytype, comptime conv: Convention) type {
    const compat_abi = @import("../x86/compat_abi.zig");
    const Fn = FnType(func);
    const params = @typeInfo(Fn).@"fn".param_types;
    const dword_count = argDwords(Fn);
    return struct {
        /// `memory` is null on hosts where a guest address is a host address.
        inline fn call(args: *const [dword_count]u32, memory: ?*GuestMemory) StubValue {
            var call_args: std.meta.ArgsTuple(Fn) = undefined;
            var pointer_slots: [params.len]usize = @splat(0);
            comptime var slot = 0;
            inline for (params, 0..) |param, i| {
                const T = param.?;
                if (comptime isTwoDwords(T)) {
                    call_args[i] = @bitCast(@as(u64, args[slot + 1]) << 32 | args[slot]);
                    slot += 2;
                    continue;
                }
                if (comptime compat_abi.isPointerSlot(T)) {
                    // Pointer outputs need host-to-guest translation as well as four-byte slots.
                    pointer_slots[i] = translateGuestAddr(if (memory) |mem| mem.read32(args[slot]) else @as(*align(1) const u32, @ptrFromInt(args[slot])).*, memory);
                    call_args[i] = @ptrCast(&pointer_slots[i]);
                } else call_args[i] = castArg(T, args[slot], memory);
                slot += 1;
            }

            const result = @call(.auto, func, call_args);
            comptime slot = 0;
            inline for (params, 0..) |param, i| {
                if (comptime compat_abi.isPointerSlot(param.?)) {
                    const value = pointer_slots[i];
                    const guest_value = if (value == 0) 0 else toU32(@as(*anyopaque, @ptrFromInt(value)), memory);
                    if (memory) |mem| mem.write32(args[slot], guest_value) else @as(*align(1) u32, @ptrFromInt(args[slot])).* = guest_value;
                }
                slot += comptime if (isTwoDwords(param.?)) 2 else 1;
            }
            const Result = @TypeOf(result);
            if (comptime Result == f64 or Result == f32) return .{ .st0 = result };
            if (comptime isTwoDwords(Result)) {
                const bits: u64 = @bitCast(result);
                return .{ .eax = @truncate(bits), .edx = @truncate(bits >> 32) };
            }
            return .{ .eax = toU32(result, memory) };
        }

        /// `call` for a dispatcher that has read the arguments already.
        fn native(args: *const [16]u32) StubValue {
            return call(args[0..dword_count], null);
        }

        fn thunkHandler(cpu: *Cpu) void {
            // Pop return address (pushed by the CALL instruction)
            const ret_addr = cpu.pop32();

            // Read only the stub's actual parameters from the guest stack
            // instead of all 16 slots; a thiscall stub takes ECX as arg 0.
            const first_stack_arg: usize = if (conv == .thiscall) 1 else 0;
            var args: [dword_count]u32 = undefined;
            if (conv == .thiscall) args[0] = cpu.ecx;
            inline for (first_stack_arg..dword_count) |i| {
                args[i] = cpu.memory.read32(cpu.esp +% @as(u32, @intCast((i - first_stack_arg) * 4)));
            }

            call(&args, &cpu.memory).store(cpu);

            // stdcall and thiscall: the callee pops its stack
            // parameters. cdecl (MSVCRT): the caller pops them.
            switch (conv) {
                .cdecl => {},
                .stdcall => cpu.esp +%= dword_count * 4,
                .thiscall => cpu.esp +%= (dword_count - 1) * 4,
            }

            cpu.eip = ret_addr;
        }
    };
}

/// Guest addresses go through the GuestMemory mapping.
fn translateGuestAddr(val: u32, memory: ?*const GuestMemory) usize {
    const mem = memory orelse return val;
    if (val == 0) return 0;
    const offset = val -% mem.base_addr;
    if (offset >= mem.base.len) {
        // Address outside the combined buffer: might be a host-returned pointer
        // from a previous stub call (e.g. malloc). Pass it through as-is.
        return val;
    }
    return @intFromPtr(mem.base.ptr) + offset;
}

fn castArg(comptime T: type, val: u32, memory: ?*const GuestMemory) T {
    const ti = @typeInfo(T);
    return switch (ti) {
        .pointer => @ptrFromInt(translateGuestAddr(val, memory)),
        .optional => |opt| blk: {
            if (@typeInfo(opt.child) == .pointer) {
                break :blk if (val == 0) null else @as(T, @ptrFromInt(translateGuestAddr(val, memory)));
            }
            break :blk @bitCast(val);
        },
        .int => |int_info| blk: {
            // Do NOT auto-translate usize params here: stub
            // functions call trace.addr() themselves, so
            // auto-translating would cause double-translation
            // when the host buffer address overlaps the guest
            // VA range.
            if (int_info.signedness == .signed) {
                if (int_info.bits <= 32) {
                    break :blk @truncate(@as(i32, @bitCast(val)));
                }
                break :blk @as(T, @as(i32, @bitCast(val)));
            } else {
                if (int_info.bits <= 32) {
                    break :blk @truncate(val);
                }
                break :blk @as(T, val);
            }
        },
        .bool => val != 0,
        .@"enum" => @fromBackingInt(@intCast(val)),
        else => blk: {
            // Only @bitCast when sizes match (both 32 bits)
            if (@sizeOf(T) == @sizeOf(u32)) {
                break :blk @bitCast(val);
            } else if (T == f32) {
                break :blk @bitCast(val);
            } else {
                // Unsupported type: return zero-initialized
                break :blk std.mem.zeroes(T);
            }
        },
    };
}

/// A builtin module reached by guest handle: the module plus the
/// lowercased DLL name the `builtins` map keys it by (borrowed key).
pub const BuiltinByHandle = struct { module: *BuiltinModule, dll_name: []const u8 };

/// The Win32 environment, managing module registration and import resolution.
pub const Environment = struct {
    /// Explicit error set for lazy builtin DLL registrars (avoids `anyerror` in
    /// the loader trust boundary; avoids forcing Linux `mmap`/`mprotect` analysis
    /// in `x86-windows` stub DLL builds).
    pub const RegisterError = if (@import("builtin").target.os.tag == .windows)
        std.mem.Allocator.Error || error{ExportTableTooLarge}
    else
        std.mem.Allocator.Error || ErrorSetOf(platform.mmap) || ErrorSetOf(platform.mprotect) || error{ExportTableTooLarge};

    /// Deferred builtin DLL entry: `dll_name` MUST be lowercase and sorted
    /// lexicographically across the slice passed to `setLazyRegistrars`.
    pub const LazyRegistrar = struct {
        dll_name: []const u8,
        register_fn: *const fn (*Environment) RegisterError!void,
    };

    /// The allocator used for environment metadata.
    allocator: std.mem.Allocator,
    /// The module registry for loading PEs from disk.
    registry: Registry,
    /// Owns the modules. Their addresses must survive rehashing because
    /// builtins_by_handle borrows each pointer during registration.
    builtins: std.StringHashMap(*BuiltinModule),
    /// The same modules keyed by guest handle, so `GetProcAddress` resolves
    /// its module in O(1) instead of scanning every builtin per call.
    /// `dll_name` borrows the `builtins` map key (freed with it in deinit).
    builtins_by_handle: std.AutoHashMap(usize, BuiltinByHandle),
    /// Comptime-sorted table of deferred builtin DLL registrars materialized on
    /// first `resolveExport`/`getBuiltinHandle`/`resolveBuiltinModule`.
    lazy_registrars: []const LazyRegistrar = &.{},
    /// Serializes lazy builtin materialization against concurrent LoadLibrary
    /// or GetModuleHandle calls from guest threads.
    lazy_mutex: runtime.Mutex = .{},

    /// Initializes a new Win32 environment.
    pub fn init(allocator: std.mem.Allocator) Environment {
        return .{
            .allocator = allocator,
            .registry = Registry.init(allocator),
            .builtins = std.StringHashMap(*BuiltinModule).init(allocator),
            .builtins_by_handle = std.AutoHashMap(usize, BuiltinByHandle).init(allocator),
        };
    }

    /// Installs a sorted table of lazy builtin DLL registrars. Pre-reserves
    /// room in `builtins` and `builtins_by_handle` so later lazy inserts do
    /// not rehash under concurrent readers.
    pub fn setLazyRegistrars(self: *Environment, registrars: []const LazyRegistrar) std.mem.Allocator.Error!void {
        self.lazy_registrars = registrars;
        const reserve: u32 = @intCast(@min(registrars.len + 8, 256));
        try self.builtins.ensureTotalCapacity(reserve);
        try self.builtins_by_handle.ensureTotalCapacity(reserve);
    }

    /// Frees all resources associated with the environment.
    pub fn deinit(self: *Environment) void {
        var it = self.builtins.iterator();
        while (it.next()) |entry| {
            const module = entry.value_ptr.*;
            module.deinit(self.allocator);
            self.allocator.destroy(module);
            self.allocator.free(entry.key_ptr.*);
        }
        self.builtins.deinit();
        self.builtins_by_handle.deinit();
        self.registry.deinit();
    }

    /// Ensure a BuiltinModule exists for the given DLL name (case-insensitive).
    /// Creates a fake PE header for the module if it doesn't exist yet.
    /// A module without exports: LoadLibrary finds it.
    pub fn addBuiltinModule(self: *Environment, name: []const u8) !void {
        _ = try self.getOrCreateModule(name);
    }

    fn getOrCreateModule(self: *Environment, dll: []const u8) !*BuiltinModule {
        var stack_buf: [128]u8 = undefined;
        var heap_buf: ?[]u8 = null;
        defer if (heap_buf) |b| self.allocator.free(b);

        const lower_dll: []u8 = if (dll.len <= stack_buf.len)
            stack_buf[0..dll.len]
        else blk: {
            const b = try self.allocator.alloc(u8, dll.len);
            heap_buf = b;
            break :blk b;
        };
        _ = std.ascii.lowerString(lower_dll, dll);

        if (self.builtins.get(lower_dll)) |existing| {
            return existing;
        }

        const created = try self.allocator.create(BuiltinModule);
        errdefer self.allocator.destroy(created);
        // Allocate a page for the fake PE header.
        // On x86_64, this must be in the low 4GB because guest code receives
        // the address as a module handle (HMODULE) in 32-bit registers.
        const header: []align(4096) u8 = if (comptime platform.is_x86_64)
            try platform.mmap(null, 4096, false, -1, 0, false, false)
        else
            try self.allocator.alignedAlloc(u8, .fromByteUnits(4096), 4096);
        @memset(header, 0);

        // Minimal MZ/PE header
        const mz = @as(*align(1) u16, @ptrCast(&header[0]));
        mz.* = 0x5A4D;
        const e_lfanew = @as(*align(1) u32, @ptrCast(&header[0x3C]));
        e_lfanew.* = 0x40;
        const pe_sig = @as(*align(1) u32, @ptrCast(&header[0x40]));
        pe_sig.* = 0x00004550;

        created.* = .{
            .handle = @intFromPtr(header.ptr),
            .header = header,
            .handle_is_mapped = comptime platform.is_x86_64,
            .exports = std.StringHashMap(BuiltinExport).init(self.allocator),
        };
        errdefer created.deinit(self.allocator);
        const stored_name = try self.allocator.dupe(u8, lower_dll);
        errdefer self.allocator.free(stored_name);
        try self.builtins.put(stored_name, created);
        errdefer _ = self.builtins.remove(stored_name);
        try self.builtins_by_handle.put(created.handle, .{ .module = created, .dll_name = stored_name });
        return created;
    }

    /// Register a raw pointer as a built-in export.
    /// This bypasses comptime type checking and thunk generation.
    pub fn addBuiltinExport(self: *Environment, dll: []const u8, name: []const u8, addr: usize) !void {
        const builtin = try self.getOrCreateModule(dll);
        try builtin.exports.put(name, .{ .name = name, .addr = addr, .param_bytes = 0 });
    }

    /// Register a data export (e.g., _iob, _adjust_fdiv). On WASM, these are
    /// written directly to the IAT as data addresses, not wrapped in thunks.
    pub fn addBuiltinDataExport(self: *Environment, dll: []const u8, name: []const u8, addr: usize, size: u32) !void {
        const builtin = try self.getOrCreateModule(dll);
        try builtin.exports.put(name, .{ .name = name, .addr = addr, .param_bytes = 0, .is_data = true, .data_size = size });
    }

    /// One data export waiting to be relocated, tagged with the module and
    /// export name that order it.
    const PendingDataExport = struct {
        dll_name: []const u8,
        export_name: []const u8,
        exp: *BuiltinExport,
    };

    /// Relocate all data exports into guest memory. Call this on WASM before
    /// import resolution so IAT entries point to guest-addressable data.
    /// Finds is_data exports in every builtin module, allocates guest memory,
    /// copies the host data, and updates the export address.
    ///
    /// Allocation follows (module name, export name) order, not hash order: the
    /// guest can see these addresses, so the layout must be the same on every
    /// run, and hash order changes with the export set.
    pub fn relocateDataExports(self: *Environment, gmem: anytype, combined_buf: []u8, base_addr: u32) !void {
        var pending: std.ArrayList(PendingDataExport) = .empty;
        defer pending.deinit(self.allocator);

        var mod_it = self.builtins.iterator();
        while (mod_it.next()) |mod_entry| {
            var exp_it = mod_entry.value_ptr.*.exports.iterator();
            while (exp_it.next()) |exp_entry| {
                const exp = exp_entry.value_ptr;
                if (!exp.is_data or exp.data_size == 0) continue;
                try pending.append(self.allocator, .{
                    .dll_name = mod_entry.key_ptr.*,
                    .export_name = exp_entry.key_ptr.*,
                    .exp = exp,
                });
            }
        }

        std.mem.sort(PendingDataExport, pending.items, {}, struct {
            fn lessThan(_: void, lhs: PendingDataExport, rhs: PendingDataExport) bool {
                return switch (std.mem.order(u8, lhs.dll_name, rhs.dll_name)) {
                    .lt => true,
                    .gt => false,
                    .eq => std.mem.order(u8, lhs.export_name, rhs.export_name) == .lt,
                };
            }
        }.lessThan);

        for (pending.items) |item| {
            const exp = item.exp;
            const guest_va = gmem.guestAlloc(exp.data_size);
            if (guest_va == 0) continue;

            const off = guest_va - base_addr;
            const src = @as([*]const u8, @ptrFromInt(exp.addr))[0..exp.data_size];
            @memcpy(combined_buf[off .. off + exp.data_size], src);
            exp.addr = guest_va;
        }
    }

    /// Register a typed Zig function as a built-in export.
    /// On WASM, this generates a thunk handler that converts guest arguments to
    /// the native function signature.
    pub fn addBuiltinExportComptime(self: *Environment, comptime dll: []const u8, name: []const u8, comptime func: anytype) !void {
        // The convention split lives in `isCdeclExport`, the single source
        // naming the caller-pops exports (MSVCRT, MSVCP, USER32 wsprintf*).
        // `name` is runtime here (ordinal registrations print it), so this
        // cannot be a comptime branch; the recorded value is what matters.
        // On WASM the generated handler needs the convention at comptime;
        // name is comptime-known at every WASM registration site except
        // printed ordinal names (MFC42, native-only dummy, stdcall), where
        // the runtime branch below is taken on native builds.
        if (comptime platform.uses_guest_memory) {
            // `dll` is comptime; of `isCdeclExport`'s tests only the USER32
            // name test needs `name`. USER32 variadics register via VA, so
            // on WASM the generic path is cdecl iff the DLL is CRT.
            const conv: Convention = comptime if (std.ascii.eqlIgnoreCase(dll, "MSVCRT.dll") or std.ascii.startsWithIgnoreCase(dll, "MSVCP")) .cdecl else .stdcall;
            return self.addBuiltinExportComptimeCC(dll, name, func, conv);
        }
        const conv: Convention = if (@import("../calling_convention.zig").isCdeclExport(dll, name)) .cdecl else .stdcall;
        return self.putTypedExport(dll, name, func, conv, null);
    }

    /// Registers an `exports` table: tuples of a name and its function, which
    /// the standalone DLL in src/dll exports too.
    pub fn addBuiltinExports(self: *Environment, comptime dll: []const u8, comptime exports: anytype) !void {
        inline for (exports) |e| try self.addBuiltinExportComptime(dll, e[0], e[1]);
    }

    fn putTypedExport(self: *Environment, dll: []const u8, name: []const u8, comptime func: anytype, conv: Convention, handler: ?*const fn (*Cpu) void) !void {
        const builtin = try self.getOrCreateModule(dll);
        try builtin.exports.put(name, .{
            .name = name,
            .addr = @import("../x86/compat_abi.zig").nativeAddress(func),
            .param_bytes = argDwords(FnType(func)) * 4,
            .thunk_handler = handler,
            .typed_call = if (comptime !platform.uses_guest_memory and needsGuestCall(FnType(func))) &GuestCall(func, .cdecl).native else null,
            .conv = conv,
            .thiscall_entry = if (conv == .thiscall and comptime platform.is_x86) thiscallShim(func) else 0,
        });
    }

    /// Register a typed Zig function as a built-in export with explicit calling convention.
    pub fn addBuiltinExportComptimeCC(self: *Environment, dll: []const u8, name: []const u8, comptime func: anytype, comptime conv: Convention) !void {
        if (conv == .thiscall) std.debug.assert(@import("../calling_convention.zig").isThiscallName(name));
        const fn_info = @typeInfo(FnType(func)).@"fn";

        // On WASM, generate a comptime thunk handler that reads args from the
        // guest stack and calls the function with the exact correct signature.
        // On native, the thunk_handler is null (dispatchNativeCall handles it).
        // Variadic functions can't have ArgsTuple created, so skip thunk generation for them.
        const handler: ?*const fn (*Cpu) void = if (comptime platform.uses_guest_memory and !fn_info.attrs.varargs)
            &GuestCall(func, conv).thunkHandler
        else
            null;

        try self.putTypedExport(dll, name, func, conv, handler);
    }

    /// Register a variadic C function (printf, sprintf, etc.) as a built-in
    /// export.
    ///
    /// Except on native x86, the stub takes its fixed parameters followed by a
    /// final `ap: usize`, the host address of the variadic arguments on the
    /// guest x86 stack. On native x86 guest code calls the stub directly, so it
    /// is a C variadic (`...`) that uses @cVaStart. `Variadic` in
    /// win32/msvcrt/fmt.zig picks the form.
    ///
    /// Example: in `fn printf(format: [*:0]const u8, ap: usize)`, `ap` is the
    /// host address of the first variadic argument. Fixed parameters must be
    /// pointers or sized ints, never `usize`: guest-memory builds reject it at
    /// compile time (see below).
    ///
    /// `fixed_params` is the number of guest-visible parameters BEFORE the
    /// varargs (e.g., 1 for printf, 2 for sprintf, 3 for snprintf).
    pub fn addBuiltinExportComptimeVA(
        self: *Environment,
        comptime dll: []const u8,
        name: []const u8,
        comptime func: anytype,
        comptime fixed_params: usize,
    ) !void {
        const fn_info = @typeInfo(FnType(func)).@"fn";

        // On WASM, the stub must have fixed_params + 1 params (last is va_list).
        // On native x86 the stub is a C variadic, so its param count differs.
        if (comptime platform.uses_guest_memory and fn_info.param_types.len != fixed_params + 1) {
            @compileError("Variadic stub must have exactly fixed_params + 1 parameters (last is va_list)");
        }

        // This path has no per-parameter flag: it translates every usize fixed
        // parameter as a guest address, so a usize count or handle that lands
        // in the guest VA window would be rewritten. Pointers
        // must be declared as pointers, and integers as a sized int type.
        if (comptime platform.uses_guest_memory) {
            inline for (0..fixed_params) |i| {
                if (comptime fn_info.param_types[i].? == usize) {
                    @compileError("Variadic stub fixed parameters must not be usize: declare the parameter as a pointer or a sized int");
                }
            }
        }

        // On WASM, generate a variadic thunk handler that reads fixed params
        // from the guest stack and passes a translated va_list as the last arg.
        // On native, thunk_handler is null: x86 stubs use @cVaStart, and the
        // x86_64 compat dispatcher passes the va_list address (see va_fixed).
        const handler: ?*const fn (*Cpu) void = if (comptime platform.uses_guest_memory)
            &(struct {
                fn thunkHandler(cpu: *Cpu) void {
                    const ret_addr = cpu.pop32();

                    // Read only fixed parameters from guest stack
                    var args: [fixed_params]u32 = undefined;
                    inline for (0..fixed_params) |i| {
                        args[i] = cpu.memory.read32(cpu.esp +% @as(u32, @intCast(i * 4)));
                    }

                    // Build call args: fixed params + translated va_list
                    var call_args: std.meta.ArgsTuple(FnType(func)) = undefined;

                    // Fill fixed params (all except the last, which is va_list)
                    inline for (0..fixed_params) |i| {
                        const ParamType = fn_info.param_types[i].?;
                        call_args[i] = castArg(ParamType, args[i], &cpu.memory);
                    }

                    // Last param is the va_list: translated host pointer to
                    // the guest stack location of the first variadic argument
                    const va_guest_addr = cpu.esp +% @as(u32, fixed_params * 4);
                    call_args[fixed_params] = translateGuestAddr(va_guest_addr, &cpu.memory);

                    cpu.eax = toU32(@call(.auto, func, call_args), &cpu.memory);

                    // cdecl: caller pops, so we don't adjust ESP
                    cpu.eip = ret_addr;
                }
            }.thunkHandler)
        else
            null;

        const builtin = try self.getOrCreateModule(dll);
        // For variadic functions, param_bytes is just the fixed params
        // (cdecl: the caller cleans up, so the exact byte count doesn't matter for ESP
        // adjustment)
        try builtin.exports.put(name, .{
            .name = name,
            .addr = @intFromPtr(if (@typeInfo(@TypeOf(func)) == .@"fn") &func else func),
            .param_bytes = fixed_params * 4,
            .thunk_handler = handler,
            .va_fixed = @intCast(fixed_params),
            // Variadic exports are caller-pops (see the handler above); store
            // it so dispatch never re-derives it from the name.
            .conv = .cdecl,
        });
    }

    /// Recursively registers all function pointers in a COM VTable struct
    /// to the native thunk registry so the interpreter doesn't crash if
    /// a COM method is called natively.
    pub fn addBuiltinVtableComptime(self: *Environment, comptime VTableType: type, vtable: *const VTableType) void {
        _ = self;
        if (comptime !platform.uses_guest_memory) {
            const info = @typeInfo(VTableType);
            if (info != .@"struct") @compileError("VTableType must be a struct");

            inline for (info.@"struct".field_names) |field_name| {
                const slot = @field(vtable, field_name);
                const maybe_ptr = if (@typeInfo(@TypeOf(slot)) == .optional) slot else @as(?@TypeOf(slot), slot);
                // u32 COM vtable entries are registered individually via
                // thunks.comPtr() with correct param counts. Skip here.
                const info_ptr = @typeInfo(@TypeOf(maybe_ptr.?));
                if (comptime info_ptr != .pointer or @typeInfo(info_ptr.pointer.child) != .@"fn") continue;
                const param_count = @typeInfo(info_ptr.pointer.child).@"fn".param_types.len;
                if (maybe_ptr) |ptr| x86_thunks.registerNativeImport(@intFromPtr(ptr), "COM", field_name, param_count * 4);
            }
        }
    }

    /// Retrieves the fake PE header handle for a built-in module,
    /// materializing its lazy registrar on first request.
    pub fn getBuiltinHandle(self: *Environment, dll_name: []const u8) ?usize {
        return if (self.ensureBuiltin(dll_name)) |builtin| builtin.handle else null;
    }

    /// Case-insensitive lookup of an already-registered DLL without locking or
    /// triggering lazy registration (safe inside `finalizeExports`).
    fn findBuiltin(self: *Environment, dll_name: []const u8) ?*BuiltinModule {
        var lower_buf: [256]u8 = undefined;
        const known = dll_name.len <= lower_buf.len;
        return self.builtins.get(if (known) std.ascii.lowerString(&lower_buf, dll_name) else dll_name);
    }

    /// Binary search in the sorted `lazy_registrars` slice.
    fn findLazyRegistrar(self: *const Environment, lower_dll: []const u8) ?*const LazyRegistrar {
        var lo: usize = 0;
        var hi: usize = self.lazy_registrars.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, lower_dll, self.lazy_registrars[mid].dll_name)) {
                .eq => return &self.lazy_registrars[mid],
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return null;
    }

    /// Case-insensitive lookup of a builtin DLL, running its lazy registrar
    /// once on first access if not yet materialized.
    fn ensureBuiltin(self: *Environment, dll_name: []const u8) ?*BuiltinModule {
        var lower_buf: [256]u8 = undefined;
        const lower = if (dll_name.len <= lower_buf.len) std.ascii.lowerString(&lower_buf, dll_name) else dll_name;
        if (self.lazy_registrars.len == 0) return self.builtins.get(lower);

        self.lazy_mutex.lock();
        defer self.lazy_mutex.unlock();
        if (self.builtins.get(lower)) |existing| return existing;
        const reg = self.findLazyRegistrar(lower) orelse return null;
        reg.register_fn(self) catch |err| {
            log.err("loader: lazy registration of '{s}' failed: {t}", .{ reg.dll_name, err });
            return null;
        };
        return self.builtins.get(lower);
    }

    /// Thread-safe lookup of a builtin module by guest handle, synchronizing
    /// with concurrent lazy DLL materialization under `lazy_mutex`.
    pub fn getBuiltinByHandle(self: *Environment, handle: usize) ?BuiltinByHandle {
        if (self.lazy_registrars.len == 0) return self.builtins_by_handle.get(handle);
        self.lazy_mutex.lock();
        defer self.lazy_mutex.unlock();
        return self.builtins_by_handle.get(handle);
    }

    /// Resolves (and lazily materializes) the builtin module for `dll_name`.
    /// Intended for hoisting outside an import descriptor's IAT loop.
    pub fn resolveBuiltinModule(self: *Environment, dll_name: []const u8) ?*const BuiltinModule {
        return self.ensureBuiltin(dll_name);
    }

    /// Resolves the Universal CRT / API-set forwarding target builtin module
    /// for `dll_name` (`api-ms-win-crt-*` -> msvcrt, `api-ms-win-core-*` -> kernel32).
    pub fn resolveApiSetBuiltin(self: *Environment, dll_name: []const u8) ?*const BuiltinModule {
        const host_dll = if (std.ascii.startsWithIgnoreCase(dll_name, "api-ms-win-crt-"))
            "msvcrt.dll"
        else if (std.ascii.startsWithIgnoreCase(dll_name, "api-ms-win-core-"))
            "kernel32.dll"
        else
            return null;
        return self.ensureBuiltin(host_dll);
    }

    /// Resolves an import using pre-hoisted builtin/API-set modules so an IAT
    /// loop does not re-lowercase or re-hash `dll_name` per imported function.
    pub fn resolveExportWithBuiltin(
        self: *Environment,
        cached_builtin: ?*const BuiltinModule,
        api_set_builtin: ?*const BuiltinModule,
        dll_name: []const u8,
        func_name: []const u8,
    ) ?BuiltinExport {
        if (cached_builtin) |builtin| {
            if (builtin.exports.get(func_name)) |exp| return exp;
        }
        const ordinal = if (std.mem.startsWith(u8, func_name, "ordinal_")) std.fmt.parseInt(u32, func_name["ordinal_".len..], 10) catch null else null;
        const exported = if (ordinal) |n| self.registry.getExportByOrdinal(dll_name, n) else self.registry.getExport(dll_name, func_name);
        if (exported) |exported_addr| {
            return .{ .addr = exported_addr, .param_bytes = 0, .is_native = false };
        }
        if (api_set_builtin) |host_mod| {
            return host_mod.exports.get(func_name);
        }
        return null;
    }

    /// Build a real PE export directory in the fake header page so games
    /// that manually parse PE exports (instead of GetProcAddress) can find
    /// the registered exports.  Must be called AFTER all exports are registered.
    /// Fails when the exports do not fit the page, or when it cannot be made
    /// executable: the thunks would fault on first use, so the caller must
    /// see the failure.
    pub fn finalizeExports(self: *Environment, dll_name: []const u8) !void {
        if (comptime platform.uses_guest_memory) return;
        const builtin = self.findBuiltin(dll_name) orelse return;
        const n = builtin.exports.count();
        if (n == 0) return;

        const header = @as([*]u8, @ptrFromInt(builtin.handle));
        const base: usize = builtin.handle;
        const base32: u32 = @intCast(builtin.handle);

        // PE layout:
        //   0x00: MZ header
        //   0x3C: e_lfanew → 0x40
        //   0x40: PE signature
        //   0x44: COFF header (20 bytes)
        //   0x58: Optional header (PE32, 224 bytes)
        //     +28 (0x74): ImageBase
        //     +56 (0x90): SizeOfImage
        //     +92 (0xB4): NumberOfRvaAndSizes
        //     +96 (0xB8): DataDirectory[0] = Export (VA, Size)

        // COFF: SizeOfOptionalHeader = 224
        @as(*align(1) u16, @ptrFromInt(base + 0x54)).* = 224;
        // Optional: Magic = PE32
        @as(*align(1) u16, @ptrFromInt(base + 0x58)).* = 0x10B;
        // ImageBase = actual base (so game adds 0 displacement)
        @as(*align(1) u32, @ptrFromInt(base + 0x74)).* = base32;
        // SizeOfImage = 0x1000 (one page). Optional header offset 56.
        @as(*align(1) u32, @ptrFromInt(base + 0x90)).* = 0x1000;
        // NumberOfRvaAndSizes = 16
        @as(*align(1) u32, @ptrFromInt(base + 0xB4)).* = 16;

        // All RVAs are relative to module base (= base).
        // Layout within page (all offsets from base):
        //   0x200: IMAGE_EXPORT_DIRECTORY (40 bytes)
        //   0x228: DLL name string (up to 64 bytes)
        //   0x268: Thunks, 10 bytes each: FF 25 [addr32] + the 4-byte target
        //   after: AddressOfFunctions array (n * 4): RVAs to thunks
        //   after: AddressOfNames array (n * 4): RVAs to name strings
        //   after: AddressOfNameOrdinals array (n * 2)
        //   after: Name strings (packed, null-terminated)

        const export_dir_off: u32 = 0x200;
        const dll_name_off: u32 = 0x228;
        const thunks_off: u32 = 0x268;
        const thunk_size: u32 = 10; // 6 bytes for jmp + 4 bytes for the target address
        // Write DLL name
        const dll_copy_len = @min(dll_name.len, @as(usize, 63));
        @memcpy(header[dll_name_off .. dll_name_off + dll_copy_len], dll_name[0..dll_copy_len]);
        header[dll_name_off + dll_copy_len] = 0;

        // Collect exports sorted by name (PE requires name table sorted)
        const Export = struct {
            name: []const u8,
            addr: usize,
            fn lessThan(_: void, a: @This(), b: @This()) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        };
        const sorted = try self.allocator.alloc(Export, n);
        defer self.allocator.free(sorted);
        var name_bytes: usize = 0;
        var it = builtin.exports.iterator();
        for (sorted) |*slot| {
            const entry = it.next().?;
            slot.* = .{ .name = entry.key_ptr.*, .addr = entry.value_ptr.addr };
            name_bytes += slot.name.len + 1;
        }
        std.mem.sort(Export, sorted, {}, Export.lessThan);

        if (thunks_off + n * (thunk_size + 4 + 4 + 2) + name_bytes > builtin.header.len) return error.ExportTableTooLarge;
        const count: u32 = @intCast(n);
        const funcs_off: u32 = thunks_off + count * thunk_size;
        const names_off: u32 = funcs_off + count * 4;
        const ords_off: u32 = names_off + count * 4;
        const strings_off: u32 = ords_off + count * 2;

        var str_pos: u32 = strings_off;
        for (sorted, 0..) |exported, si| {
            // Build a jmp thunk: FF 25 [absolute 4-byte addr]
            // This is an indirect jump through an absolute address.
            // On x86: FF 25 DD CC BB AA  → jmp dword ptr [0xAABBCCDD]
            // We store the target address right after the instruction bytes.
            const thunk_addr = thunks_off + @as(u32, @intCast(si)) * thunk_size;
            header[thunk_addr + 0] = 0xFF; // jmp
            header[thunk_addr + 1] = 0x25; // [disp32]
            // The disp32 is the absolute address of the 4 bytes that hold the target
            @as(*align(1) u32, @ptrFromInt(base + thunk_addr + 2)).* = base32 + thunk_addr + 6;
            // The actual target address (stored at thunk+6)
            // On x86_64, stub addresses are above 4GB (in the Zig binary) and
            // can't fit in the 32-bit jmp thunk. Truncate: only games that
            // manually parse PE exports use these thunks (very rare).
            @as(*align(1) u32, @ptrFromInt(base + thunk_addr + 6)).* = @truncate(exported.addr);

            // Function RVA → thunk offset
            @as(*align(1) u32, @ptrFromInt(base + funcs_off + si * 4)).* = thunk_addr;
            // Name RVA → string offset
            @as(*align(1) u32, @ptrFromInt(base + names_off + si * 4)).* = str_pos;
            // Ordinal index
            @as(*align(1) u16, @ptrFromInt(base + ords_off + si * 2)).* = @intCast(si);

            // Write name string
            @memcpy(header[str_pos..][0..exported.name.len], exported.name);
            header[str_pos + exported.name.len] = 0;
            str_pos += @intCast(exported.name.len + 1);
        }

        // Write IMAGE_EXPORT_DIRECTORY (40 bytes at export_dir_off)
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x0C)).* = dll_name_off; // Name RVA
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x10)).* = 1; // Base
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x14)).* = count; // NumberOfFunctions
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x18)).* = count; // NumberOfNames
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x1C)).* = funcs_off; // AddressOfFunctions RVA
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x20)).* = names_off; // AddressOfNames RVA
        @as(*align(1) u32, @ptrFromInt(base + export_dir_off + 0x24)).* = ords_off; // AddressOfNameOrdinals RVA

        // Set DataDirectory[0] (Export), at offset 0xB8 from file start
        @as(*align(1) u32, @ptrFromInt(base + 0xB8)).* = export_dir_off; // VirtualAddress (RVA)
        @as(*align(1) u32, @ptrFromInt(base + 0xBC)).* = 40; // Size

        // Make the page executable (thunks need to be executable)
        try platform.mprotect(@intCast(base), 4096, true, true, true);
    }

    /// Resolves an imported function by name from built-in stubs or loaded PE modules.
    pub fn resolveExport(self: *Environment, dll_name: []const u8, func_name: []const u8) ?BuiltinExport {
        // Check builtin stubs FIRST: they take priority over PE exports (e.g.
        // proxy/wrapper DLLs like dxwrapper whose forwarding thunks may point
        // to a missing system DLL).
        if (self.ensureBuiltin(dll_name)) |builtin| {
            if (builtin.exports.get(func_name)) |exp| {
                return exp;
            }
        }

        // Fallback: check PE DLLs loaded from disk (following forwarded
        // exports to their target module). An ordinal import arrives under its
        // builtin key.
        const ordinal = if (std.mem.startsWith(u8, func_name, "ordinal_")) std.fmt.parseInt(u32, func_name["ordinal_".len..], 10) catch null else null;
        const exported = if (ordinal) |n| self.registry.getExportByOrdinal(dll_name, n) else self.registry.getExport(dll_name, func_name);
        if (exported) |exported_addr| {
            return .{ .addr = exported_addr, .param_bytes = 0, .is_native = false };
        }

        // Windows API set DLLs: redirect api-ms-win-crt-* to MSVCRT.dll
        // and api-ms-win-core-* to kernel32.dll (Universal CRT forwarding).
        const host_mod = self.resolveApiSetBuiltin(dll_name) orelse return null;
        return host_mod.exports.get(func_name);
    }
};

const testing = std.testing;

test "builtin handles keep the live export table across name map growth" {
    var env = Environment.init(testing.allocator);
    defer env.deinit();

    try env.addBuiltinExport("KERNEL32.dll", "First", 0x1234);
    const handle = env.getBuiltinHandle("kernel32.dll").?;
    try env.builtins.ensureTotalCapacity(env.builtins.capacity() + 1);
    try env.addBuiltinExport("kernel32.dll", "ordinal_7", 0x5678);

    const indexed = env.builtins_by_handle.get(handle).?;
    try testing.expectEqualStrings("kernel32.dll", indexed.dll_name);
    try testing.expect(indexed.module == try env.getOrCreateModule(indexed.dll_name));
    try testing.expectEqual(0x1234, indexed.module.exports.get("First").?.addr);
    try testing.expectEqual(0x5678, indexed.module.exports.get("ordinal_7").?.addr);
}

test "64-bit guest arguments and results fill two dwords or ST(0)" {
    const Stubs = struct {
        fn scale(x: f64, by: i32, bias: i64) callconv(.c) f64 {
            return x * @as(f64, @floatFromInt(by)) + @as(f64, @floatFromInt(bias));
        }
        fn negate(value: i64) callconv(.c) i64 {
            return -value;
        }
    };
    try testing.expectEqual(5, argDwords(@TypeOf(Stubs.scale)));
    var cpu = Cpu{};
    const x: u64 = @bitCast(@as(f64, 2.5));
    const bias: u64 = @bitCast(@as(i64, -5_000_000_000));
    GuestCall(Stubs.scale, .cdecl).call(&.{ @truncate(x), @truncate(x >> 32), 4, @truncate(bias), @truncate(bias >> 32) }, &cpu.memory).store(&cpu);
    try testing.expectEqual(@as(f64, -4_999_999_990), cpu.fpu.pop());
    GuestCall(Stubs.negate, .cdecl).call(&.{ @truncate(bias), @truncate(bias >> 32) }, &cpu.memory).store(&cpu);
    try testing.expectEqual(5_000_000_000, @as(u64, cpu.edx) << 32 | cpu.eax);
}

test "a fake PE export directory lists every export or is refused" {
    if (comptime platform.uses_guest_memory) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var env = Environment.init(testing.allocator);
    defer env.deinit();

    for (0..100) |i| try env.addBuiltinExport("many.dll", try arena.allocator().print("Export{d:0>3}", .{i}), 0x1000 + i);
    try env.finalizeExports("many.dll");
    const base = env.getBuiltinHandle("many.dll").?;
    const page = @as([*]const u8, @ptrFromInt(base))[0..4096];
    const directory = std.mem.readInt(u32, page[0xB8..0xBC], .little);
    const word = struct {
        fn at(bytes: []const u8, offset: usize) u32 {
            return std.mem.readInt(u32, bytes[offset..][0..4], .little);
        }
    }.at;
    try testing.expectEqual(100, word(page, directory + 0x18));
    for (0..100) |i| {
        const name = std.mem.sliceTo(page[word(page, word(page, directory + 0x20) + 4 * i)..], 0);
        var buf: [16]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&buf, "Export{d:0>3}", .{i}), name);
        const thunk = word(page, word(page, directory + 0x1C) + 4 * i);
        try testing.expectEqual(0x1000 + i, word(page, thunk + 6));
    }

    for (100..200) |i| try env.addBuiltinExport("toomany.dll", try arena.allocator().print("AnExportWithALongName{d}", .{i}), 1);
    try testing.expectError(error.ExportTableTooLarge, env.finalizeExports("toomany.dll"));
}

/// Guest memory stand-in: hands out 16-byte-aligned addresses from a fixed
/// base, so a test reads the address each export was given.
const SequencedGuestMemory = struct {
    next: u32,

    pub fn guestAlloc(self: *@This(), size: u32) u32 {
        const addr = self.next;
        self.next += (size + 15) & ~@as(u32, 15);
        return addr;
    }
};

test "data exports relocate in module then name order, whatever order they registered" {
    const guest_base: u32 = 0x0040_0000;
    const names = [_]struct { dll: []const u8, name: []const u8, byte: u8 }{
        .{ .dll = "MSVCRT.dll", .name = "_iob", .byte = 1 },
        .{ .dll = "KERNEL32.dll", .name = "zz_data", .byte = 2 },
        .{ .dll = "MSVCRT.dll", .name = "__pioinfo", .byte = 3 },
        .{ .dll = "ADVAPI32.dll", .name = "mid_data", .byte = 4 },
        .{ .dll = "MSVCRT.dll", .name = "_nhandle", .byte = 5 },
        .{ .dll = "KERNEL32.dll", .name = "aa_data", .byte = 6 },
    };

    // Sorted by (dll, name), which is the order the addresses must follow.
    const sorted = [_]usize{ 3, 5, 1, 2, 0, 4 };

    var env = Environment.init(testing.allocator);
    defer env.deinit();

    var storage: [names.len][8]u8 = undefined;
    for (names, 0..) |n, i| {
        @memset(&storage[i], n.byte);
        try env.addBuiltinDataExport(n.dll, n.name, @intFromPtr(&storage[i]), 8);
    }

    var buf: [names.len * 16]u8 = undefined;
    var gmem = SequencedGuestMemory{ .next = guest_base };
    try env.relocateDataExports(&gmem, &buf, guest_base);

    for (sorted, 0..) |n, slot| {
        const exp = env.resolveExport(names[n].dll, names[n].name).?;
        try testing.expectEqual(guest_base + @as(u32, @intCast(slot * 16)), exp.addr);
        // The host bytes travelled with the address.
        const off: usize = exp.addr - guest_base;
        try testing.expectEqualSlices(u8, &storage[n], buf[off..][0..8]);
    }
}

test "lazy builtin registrars materialize once on first lookup and forward API sets" {
    const Calls = struct {
        var alpha: u32 = 0;
        var msvcrt: u32 = 0;
        fn regAlpha(e: *Environment) Environment.RegisterError!void {
            alpha += 1;
            try e.addBuiltinExport("ALPHA.dll", "Foo", 0x1111);
        }
        fn regMsvcrt(e: *Environment) Environment.RegisterError!void {
            msvcrt += 1;
            try e.addBuiltinExport("MSVCRT.dll", "printf", 0x2222);
        }
    };
    Calls.alpha = 0;
    Calls.msvcrt = 0;

    const table = [_]Environment.LazyRegistrar{
        .{ .dll_name = "alpha.dll", .register_fn = Calls.regAlpha },
        .{ .dll_name = "msvcrt.dll", .register_fn = Calls.regMsvcrt },
    };
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    try env.setLazyRegistrars(&table);

    // Nothing materialized yet.
    try testing.expectEqual(@as(usize, 0), env.builtins.count());
    try testing.expect(env.resolveExport("unknown.dll", "Bar") == null);
    try testing.expectEqual(@as(u32, 0), Calls.alpha);

    // First lookup materializes only alpha.dll; repeated lookups reuse it.
    try testing.expectEqual(@as(usize, 0x1111), env.resolveExport("ALPHA.DLL", "Foo").?.addr);
    const alpha_handle = env.getBuiltinHandle("alpha.dll").?;
    try testing.expectEqualStrings("alpha.dll", env.getBuiltinByHandle(alpha_handle).?.dll_name);
    try testing.expect(env.getBuiltinByHandle(0xDEAD) == null);
    try testing.expectEqual(@as(u32, 1), Calls.alpha);
    try testing.expectEqual(@as(u32, 0), Calls.msvcrt);

    // Universal CRT API-set forwarding materializes msvcrt.dll on demand.
    try testing.expectEqual(@as(usize, 0x2222), env.resolveExport("api-ms-win-crt-stdio-l1-1-0.dll", "printf").?.addr);
    try testing.expectEqual(@as(u32, 1), Calls.msvcrt);
}
