const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const runtime = @import("../../runtime.zig");
const env = @import("../../loader/env.zig");
const trace = @import("../../trace.zig");
const log = @import("../../log.zig");
const state = @import("state.zig");
const loader = @import("../../loader/loader.zig");
const kernel32_mem = @import("mem.zig");
const platform = @import("../../platform.zig");
const text_utils = @import("../../text_utils.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");
const ansi = @import("../../ansi.zig");
const kernel32_error = @import("error.zig");

/// Signal a tracked child and, when it leads its own process group
/// (`CreateProcessA` spawns with `pgid = 0`), its whole group. Killing
/// only the leader orphaned grandchildren (helpers the child itself
/// spawned) past host exit. A group signal fails with ESRCH when the
/// child never became a leader (spawn raced exec, or a test fork), so
/// fall back to the single pid: the leader still dies either way.
fn signalChildGroup(pid: i32, sig: std.os.linux.SIG) void {
    if (pid <= 0) return;
    if (comptime @import("builtin").target.os.tag == .linux) {
        const rc = std.os.linux.kill(-pid, sig);
        if (@as(isize, @bitCast(rc)) == 0) return;
        if (std.os.linux.errno(rc) == .SRCH) {
            _ = std.os.linux.kill(pid, sig);
            return;
        }
    }
    _ = std.os.linux.kill(pid, sig);
}

/// Detect if a Win32 path references a system directory.
/// Matches patterns like C:\Windows\System32\*, C:\WINDOWS\system32\*
/// (case-insensitive).
fn isSystemDirPath(path: []const u8) bool {
    // Look for \Windows\System32\ (case-insensitive, handles both \ and /)
    const pattern = "windows";
    const sys32 = "system32";
    var i: usize = 0;
    while (i + pattern.len + 1 + sys32.len < path.len) : (i += 1) {
        const sep1 = (path[i] == '\\' or path[i] == '/');
        if (sep1 and std.ascii.startsWithIgnoreCase(path[i + 1 ..], pattern)) {
            const after_win = i + 1 + pattern.len;
            if (after_win < path.len and (path[after_win] == '\\' or path[after_win] == '/')) {
                if (std.ascii.startsWithIgnoreCase(path[after_win + 1 ..], sys32)) {
                    return true;
                }
            }
        }
    }
    return false;
}

const EXCEPTION_POINTERS = extern struct {
    ExceptionRecord: *const @import("../../teb_layout.zig").EXCEPTION_RECORD,
    ContextRecord: *const @import("../../teb_layout.zig").CONTEXT,
};

/// Reused guest stack for the WASM DllMain runs below, one allocation per
/// GuestMemory instance (mirrors wndproc_stack_va in user32.zig). The heap
/// cursor guestAlloc bumps never rewinds, so a fresh 64-byte allocation per
/// LoadLibrary leaked on every call and a guest loading DLLs in a loop
/// exhausted the heap; the runs are strictly sequential, so one region
/// serves every DllMain. 64 bytes holds the four pushes the run makes.
var dllmain_stack_va: u32 = 0;
var dllmain_stack_owner: ?*const anyopaque = null;

/// Called when an exception occurs that is not handled by any exception handlers.
/// Implementation status: Fully implemented (logs and exits)
pub fn UnhandledExceptionFilter(ExceptionInfo: usize) callconv(w32cc.WINAPI) u32 {
    if (ExceptionInfo != 0) {
        const ptrs = @as(*EXCEPTION_POINTERS, @ptrFromInt(ExceptionInfo));
        const code = ptrs.ExceptionRecord.ExceptionCode;
        const addr = ptrs.ExceptionRecord.ExceptionAddress;

        // STATUS_FATAL_APP_EXIT (0x40000015) from _amsg_exit (R6025 pure virtual, etc.)
        // Suppress and continue — the app may recover.
        if (code == 0x40000015) {
            log.warn("UnhandledExceptionFilter: suppressed STATUS_FATAL_APP_EXIT at 0x{X}", .{addr});
            return 0xFFFFFFFF; // EXCEPTION_CONTINUE_EXECUTION
        }

        log.err("UnhandledExceptionFilter caught code 0x{X} at 0x{X}", .{ code, addr });

        const renderer = @import("../../gui/renderer.zig");
        var buf: [512]u8 = undefined;
        const text = std.mem.print(&buf, "This program has performed an illegal operation and will be shut down.\\n\\nException Code: 0x{X}\\nFault Address: 0x{X}", .{ code, addr }) catch "Error";
        renderer.showMessageBox("Application Error", text);
    }

    // Give WebSocket time to flush
    runtime.pauseOrAdvance(100 * std.time.ns_per_ms);
    reapAllChildrenOnExit();
    platform.exitProcess(1);
    return 1; // EXCEPTION_EXECUTE_HANDLER (though we never reach here)
}

/// Reaps every still-running tracked child on host exit.
/// `ExitProcess` used `_exit`/`exit_group` at once here: tracked children
/// were orphaned (reparented, still running) and unreaped grandchildren
/// outlived the owner. Terminate each live child (SIGTERM, short grace,
/// SIGKILL escalate like `stub_TerminateProcess`) and reap it before exit.
/// No-op on non-native/WASM-nested runs, where the host owns the children.
pub fn reapAllChildrenOnExit() void {
    if (comptime !platform.is_native) return;
    if (comptime @import("builtin").target.os.tag != .linux) return;
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    for (&child_procs) |*cp| {
        if (cp.reserved or cp.handle == 0 or cp.exitCode() != null) continue;
        const child = &(cp.child orelse continue);
        const pid: i32 = child.id orelse continue;
        signalChildGroup(pid, std.os.linux.SIG.TERM);
        var spins: usize = 0;
        while (spins < 100) : (spins += 1) {
            var wait_status: i32 = 0;
            const wrc = std.os.linux.waitpid(pid, &wait_status, std.os.linux.W.NOHANG);
            if (std.os.linux.errno(wrc) == .SUCCESS and wrc != 0) {
                child.id = null;
                break;
            }
            if (std.os.linux.errno(wrc) == .CHILD) {
                child.id = null;
                break;
            }
            runtime.pauseOrAdvance(1 * std.time.ns_per_ms);
        }
        if (child.id != null) {
            signalChildGroup(pid, std.os.linux.SIG.KILL);
            _ = child.wait(runtime.io()) catch |err| {
                log.err("ExitProcess: child {d} could not be reaped: {t}", .{ pid, err });
            };
            child.id = null;
        }
    }
}

/// Ends the calling process and all its threads.
/// Implementation status: Fully implemented (exits the WASM/native host)
pub fn ExitProcess(exitCode: u32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: ExitProcess({d})\n", .{exitCode});
    // The guest's own exit is the outcome record for a run: it was trace
    // only, so a plain captured log never said how the run ended. Name it
    // at info without the trace gate; the profiler report, if enabled,
    // belongs with it.
    log.info("guest exited: ExitProcess({d})", .{exitCode});
    @import("../../profiler.zig").dump();
    // In WASM child-process mode, store the exit code and halt the child
    // CPU, rather than killing the whole WASM process.
    const shared = @import("../shared.zig");
    if (shared.child_exit_code) |ptr| {
        ptr.* = @bitCast(exitCode);
        if (shared.child_cpu) |cpu| {
            cpu.halted = true;
        }
        return;
    }
    reapAllChildrenOnExit();
    platform.exitProcess(@intCast(exitCode & 0xFF));
}

/// Implementation status: No-op fallback
pub fn stub_SetConsoleCtrlHandler(handler: *const anyopaque, add: i32) callconv(w32cc.WINAPI) i32 {
    _ = handler;
    _ = add;
    return 1;
}

/// Implementation status: No-op fallback
pub fn stub_DisableThreadLibraryCalls(hLibModule: ?*anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = hLibModule;
    return 1;
}

/// Loads the specified module into the address space of the calling process.
/// Implementation status: Partially implemented (supports DLL loading and builtin stubs)
pub fn LoadLibraryA(lpFileName_ptr: usize) callconv(w32cc.WINAPI) usize {
    if (lpFileName_ptr == 0) return 0;
    const name = trace.c_span(lpFileName_ptr);

    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA('{s}')\n", .{name});

    if (state.global_env) |genv| {
        // Convert Win32 path (e.g. C:\Desktop\Guild\MP3DEC.ASI) to POSIX.
        // toHostPath anchors ".." inside drive_c/ so LoadLibrary cannot point
        // the PE loader at arbitrary host files outside the virtual drive.
        const path_utils = @import("../../path_utils.zig");
        var posix_buf: [1024]u8 = undefined;
        // A bare name ("MSDIS110.DLL") goes through the DLL search path, as
        // on Windows; toHostPath would pin it to the current directory.
        const has_dir = std.mem.findAny(u8, name, "/\\:") != null;
        const posix_len = if (has_dir) path_utils.toHostPath(name, &posix_buf) else 0;
        var load_name = if (posix_len > 0) posix_buf[0..posix_len] else name;

        // Strip "./" or ".\" prefix — Windows apps use ".\foo.dll" meaning "same dir as me"
        // but loadModule will search registered paths, so just use the basename
        if (load_name.len > 2 and load_name[0] == '.' and (load_name[1] == '/' or load_name[1] == '\\')) {
            load_name = load_name[2..];
        }

        // If path references a system directory (e.g. C:\Windows\System32\ddraw.dll),
        // check builtins FIRST. This is critical for proxy DLLs like dxwrapper that
        // try to LoadLibrary the "real" system DLL — they should get our builtin stubs.
        if (isSystemDirPath(name)) {
            var basename = name;
            for (name, 0..) |c, i| {
                if (c == '\\' or c == '/') basename = name[i + 1 ..];
            }
            if (genv.getBuiltinHandle(basename)) |handle| {
                if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA found builtin '{s}' for system path '{s}', returning handle {x}\n", .{ basename, name, handle });
                return handle;
            }
        }

        if (genv.registry.loadModule(load_name)) |mod| {
            if (!mod.imports_resolved.load(.acquire)) {
                loader.resolveImports(genv, mod) catch |err| {
                    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA failed to resolve imports: {}\n", .{err});
                    return 0;
                };
            }

            if (comptime platform.is_wasm) {
                loader.copyModuleToGuest(mod);
            }

            // Claim the attach atomically: two guest threads loading one DLL
            // concurrently both passed the old check-then-set and ran
            // DllMain(PROCESS_ATTACH) twice on the same module state.
            if (mod.attached.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
                const opt_header = &mod.parser.getNtHeaders().OptionalHeader;
                if (opt_header.AddressOfEntryPoint != 0) {
                    if (comptime !platform.is_wasm) {
                        const entry_point_addr = @intFromPtr(mod.mapped_memory.ptr) + opt_header.AddressOfEntryPoint;
                        if (trace.enable_tracing) trace.print("KERNEL32: Executing DllMain for {s} at {x}\n", .{ load_name, entry_point_addr });
                        if (comptime platform.is_x86_64) {
                            const compat_thunks_mod = @import("../../x86/compat_thunks.zig");
                            _ = compat_thunks_mod.callCompat32(
                                @truncate(entry_point_addr),
                                @truncate(@intFromPtr(mod.mapped_memory.ptr)),
                                1, // DLL_PROCESS_ATTACH
                                0, // lpReserved
                            );
                        } else {
                            const DllMain = @as(*const fn (usize, u32, usize) callconv(w32cc.WINAPI) i32, @ptrFromInt(entry_point_addr));
                            const ret = DllMain(@intFromPtr(mod.mapped_memory.ptr), 1, 0);
                            if (trace.enable_tracing) trace.print("KERNEL32: DllMain returned {d}\n", .{ret});
                        }
                    } else {
                        const shared = @import("../shared.zig");
                        if (x86_memory.guest_memory) |gmem| {
                            const stack_owner = @as(?*const anyopaque, @ptrCast(x86_memory.guest_memory));
                            if (dllmain_stack_owner != stack_owner) {
                                dllmain_stack_va = gmem.guestAlloc(64);
                                dllmain_stack_owner = stack_owner;
                            }
                            const stack_base = dllmain_stack_va;
                            if (stack_base != 0) {
                                const x86_cpu = @import("../../x86/cpu.zig");
                                const x86_execute = @import("../../x86/execute.zig");
                                var temp_cpu = x86_cpu.Cpu{};
                                temp_cpu.memory = gmem.*;
                                if (shared.child_cpu) |child| {
                                    temp_cpu.fs_base = child.fs_base;
                                }

                                temp_cpu.memory.write8(stack_base, 0xF4); // HLT

                                temp_cpu.esp = stack_base + 64;
                                temp_cpu.esp -= 4;
                                temp_cpu.memory.write32(temp_cpu.esp, 0); // lpReserved
                                temp_cpu.esp -= 4;
                                temp_cpu.memory.write32(temp_cpu.esp, 1); // DLL_PROCESS_ATTACH
                                temp_cpu.esp -= 4;
                                temp_cpu.memory.write32(temp_cpu.esp, @truncate(mod.image_base)); // hModule
                                temp_cpu.esp -= 4;
                                temp_cpu.memory.write32(temp_cpu.esp, stack_base); // Return to HLT

                                temp_cpu.eip = @truncate(mod.image_base + opt_header.AddressOfEntryPoint);

                                if (trace.enable_tracing) trace.print("KERNEL32: Executing DllMain for {s} at guest {x} (WASM emulator)\n", .{ load_name, temp_cpu.eip });

                                x86_execute.run(&temp_cpu);

                                if (trace.enable_tracing) trace.print("KERNEL32: DllMain (WASM) returned {d}\n", .{temp_cpu.eax});
                            }
                        }
                    }
                }
            }

            return mod.image_base;
        } else |err| {
            // Windows API set DLLs (api-ms-win-core-*) redirect to kernel32/ntdll
            if (std.ascii.startsWithIgnoreCase(name, "api-ms-win-")) {
                if (genv.getBuiltinHandle("kernel32.dll")) |handle| {
                    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA redirecting API set '{s}' -> kernel32.dll handle {x}\n", .{ name, handle });
                    return handle;
                }
            }

            // Try full name first
            if (genv.getBuiltinHandle(name)) |handle| {
                if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA found builtin '{s}', returning handle {x}\n", .{ name, handle });
                return handle;
            }

            // Strip path (e.g. "C:\WINDOWS\SYSTEM32\advapi32.dll" -> "advapi32.dll")
            var basename = name;
            for (name, 0..) |c, i| {
                if (c == '\\' or c == '/') basename = name[i + 1 ..];
            }
            if (basename.len != name.len) {
                if (genv.getBuiltinHandle(basename)) |handle| {
                    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA found builtin '{s}' (from '{s}'), returning handle {x}\n", .{ basename, name, handle });
                    return handle;
                }
            }

            // Try with .dll extension appended (e.g. "kernel32" -> "kernel32.dll")
            // MSVC CRT loads DLLs without extension
            var has_dot = false;
            for (basename) |c| {
                if (c == '.') {
                    has_dot = true;
                    break;
                }
            }
            if (!has_dot and basename.len < 250) {
                var ext_buf: [256]u8 = undefined;
                @memcpy(ext_buf[0..basename.len], basename);
                @memcpy(ext_buf[basename.len .. basename.len + 4], ".dll");
                ext_buf[basename.len + 4] = 0;
                if (genv.getBuiltinHandle(ext_buf[0 .. basename.len + 4])) |handle| {
                    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA found builtin '{s}.dll' (from '{s}'), returning handle {x}\n", .{ basename, name, handle });
                    return handle;
                }
            }

            if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryA failed with error: {}\n", .{err});
            return 0;
        }
    }
    return 0;
}

/// Cache of resolved builtin-export lookups, keyed by (module handle, name).
/// Win32 returns a stable pointer for a given (module, name) pair; without
/// this cache every lookup allocates a fresh thunk (WASM/x86_64 pool) or
/// import-registry entry, so an app querying the same export repeatedly
/// exhausts those fixed-size tables. Hash-keyed by (handle, name): guests
/// probe dozens of names per DLL, and the linear list this replaced walked
/// up to the full cap on every call.
const ProcCacheKey = struct {
    hmodule: usize,
    name: []const u8,

    pub fn hash(self: ProcCacheKey) u64 {
        var h = std.hash.Wyhash.hash(0, std.mem.asBytes(&self.hmodule));
        h = std.hash.Wyhash.hash(h, self.name);
        return h;
    }
    pub fn eql(self: ProcCacheKey, other: ProcCacheKey) bool {
        return self.hmodule == other.hmodule and std.mem.eql(u8, self.name, other.name);
    }
};
const ProcCacheValue = struct { name: []u8, addr: usize };
var proc_cache: std.HashMapUnmanaged(ProcCacheKey, ProcCacheValue, ProcCacheKeyContext, 80) = .empty;
const ProcCacheKeyContext = struct {
    pub fn hash(self: @This(), key: ProcCacheKey) u64 {
        _ = self;
        return key.hash();
    }
    pub fn eql(self: @This(), a: ProcCacheKey, b: ProcCacheKey) bool {
        _ = self;
        return a.eql(b);
    }
};
/// Allocator the cached name copies came from, captured on the first insert.
var proc_cache_allocator: ?std.mem.Allocator = null;
/// Guest threads call `GetProcAddress` concurrently; map growth reallocates
/// the table under readers and two inserts racing corrupt it, so every
/// access is serialized here.
var proc_cache_mutex: runtime.Mutex = .{};

fn lookupCachedProcAddress(hModule: usize, name: []const u8) ?usize {
    proc_cache_mutex.lock();
    defer proc_cache_mutex.unlock();
    const entry = proc_cache.get(.{ .hmodule = hModule, .name = name }) orelse return null;
    return entry.addr;
}

/// Cap on distinct (module, name) entries. A guest probing many names
/// (including misses that get cached by callers) must not grow this
/// process-lifetime map without bound; eviction clears the whole map
/// (thunk addresses stay valid, the next lookup simply re-resolves).
const max_proc_cache_entries = 4096;

fn cacheProcAddress(alloc: std.mem.Allocator, hModule: usize, name: []const u8, addr: usize) void {
    proc_cache_mutex.lock();
    defer proc_cache_mutex.unlock();
    proc_cache_allocator = alloc;
    const key: ProcCacheKey = .{ .hmodule = hModule, .name = name };
    // Two guest threads can both miss the lookup and both allocate a thunk
    // for one (module, name); the second insert must not append a duplicate
    // that shadows the first and burns a thunk-pool slot per retry. The
    // first entry wins so every caller of one name gets one address.
    if (proc_cache.contains(key)) return;
    if (proc_cache.count() >= max_proc_cache_entries) resetProcCacheLocked(alloc);
    const owned = alloc.dupe(u8, name) catch return;
    proc_cache.put(alloc, .{ .hmodule = hModule, .name = owned }, .{ .name = owned, .addr = addr }) catch alloc.free(owned);
}

fn resetProcCacheLocked(alloc: std.mem.Allocator) void {
    var it = proc_cache.valueIterator();
    while (it.next()) |v| alloc.free(v.name);
    proc_cache.clearRetainingCapacity();
}

/// Drop every cached (module, name) → address entry.
///
/// Cached addresses are thunks written into whichever guest memory is
/// current, so they do not outlive it. A nested spawn (WASM spawn handler)
/// switches thunk memory and restores it afterwards; without this the parent
/// would be handed an address that was emitted into the child's image.
pub fn resetProcCache() void {
    proc_cache_mutex.lock();
    defer proc_cache_mutex.unlock();
    if (proc_cache_allocator) |alloc| resetProcCacheLocked(alloc);
}

/// Retrieves the address of an exported function or variable from the specified DLL.
/// Implementation status: Partially implemented (supports builtin exports and mapped modules)
pub fn GetProcAddress(hModule: usize, lpProcName_ptr: usize) callconv(w32cc.WINAPI) usize {
    if (hModule == 0 or lpProcName_ptr == 0) return 0;

    var is_ordinal = false;
    if (lpProcName_ptr < 0x10000) {
        is_ordinal = true;
    }

    if (state.global_env) |genv| {
        if (is_ordinal) {
            // Ordinal lookup: builtins key exports by the same ordinal_N
            // spelling import resolution uses; PE modules resolve through
            // the registry ordinal walk (forwarder-aware).
            const ord: u32 = @intCast(lpProcName_ptr);
            var ord_buf: [32]u8 = undefined;
            const ord_name = std.mem.print(&ord_buf, "ordinal_{d}", .{ord}) catch "ordinal_0";
            if (lookupCachedProcAddress(hModule, ord_name)) |cached| return cached;
            if (genv.builtins_by_handle.get(hModule)) |indexed| {
                if (indexed.module.exports.get(ord_name)) |exp| {
                    const loader_mod = @import("../../loader/loader.zig");
                    const result = loader_mod.allocThunkForExport(exp, indexed.dll_name, ord_name);
                    if (result != 0) cacheProcAddress(genv.allocator, hModule, ord_name, result);
                    return result;
                }
            }
            if (genv.registry.moduleForImageBase(hModule)) |mod| {
                if (genv.registry.getExportByOrdinal(mod.name, ord)) |addr| {
                    cacheProcAddress(genv.allocator, hModule, ord_name, addr);
                    return addr;
                }
            }
            return 0;
        }
        {
            const name = trace.c_span(lpProcName_ptr);
            if (lookupCachedProcAddress(hModule, name)) |cached| {
                if (trace.enable_tracing) trace.print("KERNEL32: GetProcAddress('{s}') -> {x} (cached)\n", .{ name, cached });
                return cached;
            }
            // O(1) by handle instead of scanning every builtin module: a
            // guest probing one DLL's exports pays per call, and there are
            // dozens of builtin modules. The DLL key feeds only the thunk
            // registration, recovered from the handle index's module.
            if (genv.builtins_by_handle.get(hModule)) |indexed| {
                if (indexed.module.exports.get(name)) |exp| {
                    const loader_mod = @import("../../loader/loader.zig");
                    const result = loader_mod.allocThunkForExport(exp, indexed.dll_name, name);
                    // Cache successful results; names must be duped because
                    // c_span points into mutable guest memory.
                    if (result != 0) {
                        cacheProcAddress(genv.allocator, hModule, name, result);
                    }
                    if (trace.enable_tracing) trace.print("KERNEL32: GetProcAddress('{s}') -> {x} (from builtin)\n", .{ name, result });
                    return result;
                }
            }
        }

        // Load-order walk under the registry lock: `moduleForImageBase`
        // finds the same first match the snapshot walk did, without a heap
        // copy of every module pointer per `GetProcAddress` call.
        const target_mod = genv.registry.moduleForImageBase(hModule);

        if (target_mod) |mod| {
            const name = trace.c_span(lpProcName_ptr);
            if (trace.enable_tracing) trace.print("KERNEL32: GetProcAddress('{s}')\n", .{name});
            // Follow a forwarded export to its target module: the
            // registry walk is the one `resolveExport` shares.
            if (genv.registry.getExport(mod.name, name)) |addr| {
                // Cache PE-module hits like builtin hits: the address is
                // stable for the module's lifetime, and an uncached
                // guest re-walks the export table on every call.
                cacheProcAddress(genv.allocator, hModule, name, addr);
                if (trace.enable_tracing) trace.print("KERNEL32: GetProcAddress -> {x}\n", .{addr});
                return addr;
            }
        }
    }
    if (trace.enable_tracing and !is_ordinal) {
        const name = trace.c_span(lpProcName_ptr);
        trace.print("KERNEL32: GetProcAddress('{s}') -> NOT FOUND\n", .{name});
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn GetStartupInfoA(si: *w32.STARTUPINFOA) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: GetStartupInfoA\n", .{});
    si.* = .{}; // zero all, cb defaults to 68
}

/// Implementation status: Partially implemented
pub fn GetModuleHandleA(lpModuleName_ptr: usize) callconv(w32cc.WINAPI) usize {
    @setRuntimeSafety(false);
    const frame_addr = @frameAddress();
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA esp={x}\n", .{frame_addr});

    if (lpModuleName_ptr == 0) {
        return state.main_module_handle;
    }
    const name = trace.c_span(lpModuleName_ptr);

    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA('{s}')\n", .{name});

    if (state.global_env) |genv| {
        // Basename form, for the built-in modules the guest may also name by
        // path.
        var basename = name;
        for (name, 0..) |c, i| {
            if (c == '\\' or c == '/') basename = name[i + 1 ..];
        }

        if (genv.registry.findModuleByName(name)) |found| {
            const handle = @intFromPtr(found.mapped_memory.ptr);
            if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA -> {x}\n", .{handle});
            return handle;
        }

        if (genv.getBuiltinHandle(name)) |handle| {
            if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA -> {x}\n", .{handle});
            return handle;
        }

        if (genv.getBuiltinHandle(basename)) |handle| {
            if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA('{s}' basename) -> {x}\n", .{ basename, handle });
            return handle;
        }

        // Try with ".dll" suffix appended (games often pass "KERNEL32" without extension)
        if (basename.len < 248 and !std.ascii.endsWithIgnoreCase(basename, ".dll")) {
            var ext_buf: [256]u8 = undefined;
            @memcpy(ext_buf[0..basename.len], basename);
            @memcpy(ext_buf[basename.len .. basename.len + 4], ".dll");
            if (genv.getBuiltinHandle(ext_buf[0 .. basename.len + 4])) |handle| {
                if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA('{s}' + .dll) -> {x}\n", .{ basename, handle });
                return handle;
            }
        }
    }
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleA -> 0 (not found)\n", .{});
    return 0;
}

/// Implementation status: Partially implemented
pub fn GetModuleHandleW(lpModuleName_ptr: usize) callconv(w32cc.WINAPI) usize {
    if (lpModuleName_ptr == 0) {
        return state.main_module_handle;
    }
    // Convert wide string to narrow, then delegate to the A version
    var narrow_buf: [256]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpModuleName_ptr), &narrow_buf);
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleW('{s}')\n", .{name});
    return GetModuleHandleA(@intFromPtr(name.ptr));
}

var cmdline_initialized: bool = false;
var cmdline_host_addr: usize = 0; // Host pointer to the command-line buffer
var cmdline_guest_addr: usize = 0; // Guest VA handed back to the x86 code

var cmdline_w_initialized: bool = false;
var cmdline_w_host_addr: usize = 0; // Host pointer to the wide command-line buffer
var cmdline_w_guest_addr: usize = 0; // Guest VA handed back to the x86 code

/// Guards the six globals above. Not reentrant, so `GetCommandLineW` builds the
/// wide string in a separate critical section after `ensureCommandLineA` has
/// released it, never nested.
var cmdline_mutex: runtime.Mutex = .{};

/// Reset command line state so the next GetCommandLineA rebuilds from current argv.
/// Called by the WASM spawn handler before executing a child PE.
pub fn resetCommandLine() void {
    cmdline_mutex.lock();
    defer cmdline_mutex.unlock();
    cmdline_initialized = false;
    cmdline_host_addr = 0;
    cmdline_guest_addr = 0;
    cmdline_w_initialized = false;
    cmdline_w_host_addr = 0;
    cmdline_w_guest_addr = 0;
}

/// Retrieves the command-line string for the current process.
/// Implementation status: Partially implemented (constructs command line from guest arguments)
pub fn GetCommandLineA() callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCommandLineA\n", .{});
    return ensureCommandLineA();
}

/// Build the narrow command line on first use and return its guest VA.
///
/// Any guest thread can reach this, so the check-then-build runs under
/// `cmdline_mutex`: racing it would let two threads each allocate a buffer,
/// and the loser would return a VA that no longer names the buffer it filled.
fn ensureCommandLineA() usize {
    cmdline_mutex.lock();
    defer cmdline_mutex.unlock();
    if (!cmdline_initialized) {
        // Determine working buffer: allocate from shared guest heap.
        // raw_alloc returns a HOST pointer; writes below use it directly and
        // hostToGuest() derives the guest VA that x86 code sees in EAX.
        const kernel32_mem_mod = @import("mem.zig");
        if (cmdline_host_addr == 0) {
            const raw = kernel32_mem_mod.raw_alloc(4096) orelse return 0;
            cmdline_host_addr = @intFromPtr(raw);
            cmdline_guest_addr = @import("../shared.zig").hostToGuest(cmdline_host_addr);
        }

        const host_ptr = @as([*]u8, @ptrFromInt(cmdline_host_addr));
        var buf: []u8 = host_ptr[0..4096];

        const msvcrt = @import("../msvcrt/state.zig");
        var pos: usize = 0;
        if (msvcrt.global_argc > 0) {
            // Use the actual argv[0] (already has Win32-style path from posixToWin32).
            // global_argv entries are HOST pointers — read without translation.
            if (msvcrt.global_argv[0]) |argv0| {
                const span = trace.host_c_span(@intFromPtr(argv0));
                const copy_len = text_utils.truncateUtf8(span, 4094).len;
                @memcpy(buf[0..copy_len], span[0..copy_len]);
                pos = copy_len;
            } else {
                const exe_stub = "C:\\program.exe";
                @memcpy(buf[0..exe_stub.len], exe_stub);
                pos = exe_stub.len;
            }

            var i: usize = 1;
            while (i < msvcrt.global_argc) : (i += 1) {
                if (msvcrt.global_argv[i]) |arg_ptr| {
                    const arg = trace.host_c_span(@intFromPtr(arg_ptr));

                    if (pos < 4094) {
                        buf[pos] = ' ';
                        pos += 1;
                    }

                    var write_arg = arg;
                    var needs_quotes = false;
                    for (write_arg) |c| {
                        if (c == ' ' or c == '\t') needs_quotes = true;
                    }

                    if (write_arg.len >= 2 and write_arg[0] == '"' and write_arg[write_arg.len - 1] == '"') {
                        write_arg = write_arg[1 .. write_arg.len - 1];
                        needs_quotes = true;
                    }

                    if (needs_quotes and pos < 4094) {
                        buf[pos] = '"';
                        pos += 1;
                    }

                    const copy_len = text_utils.truncateUtf8(write_arg, 4094 - pos).len;
                    @memcpy(buf[pos .. pos + copy_len], write_arg[0..copy_len]);
                    pos += copy_len;

                    if (needs_quotes and pos < 4094) {
                        buf[pos] = '"';
                        pos += 1;
                    }
                }
            }
        } else {
            const dummy = "C:\\program.exe";
            @memcpy(buf[0..dummy.len], dummy);
            pos = dummy.len;
        }
        buf[pos] = 0;

        cmdline_initialized = true;
    }

    if (trace.enable_tracing) trace.print("KERNEL32: GetCommandLineA -> '{s}'\n", .{trace.c_span(cmdline_guest_addr)});
    return cmdline_guest_addr;
}

/// Retrieves a pseudo-handle for the current process.
/// Implementation status: Fully implemented
pub fn GetCurrentProcess() callconv(w32cc.WINAPI) usize {
    return 0xFFFFFFFF; // Pseudo-handle for current process
}

/// Implementation status: Fully implemented
///
/// The emulator process, not a spawned one: a guest that writes the id to a
/// file or a log gets the same bytes on every run, which a host pid could not
/// deliver.
pub fn GetCurrentProcessId() callconv(w32cc.WINAPI) u32 {
    return platform.guest_process_id;
}

/// Implementation status: Fully implemented
pub fn GetCurrentThreadId() callconv(w32cc.WINAPI) u32 {
    return currentGuestThreadId();
}

/// Implementation status: Partially implemented
pub fn SetEnvironmentVariableA(lpName: usize, lpValue: usize) callconv(w32cc.WINAPI) i32 {
    if (lpName == 0) return 0;
    const name = trace.c_span(lpName);
    // The name may be cached from the inherited block; drop that copy before
    // the override below replaces it.
    @import("../shared.zig").invalidateEnvCache(name);
    const msvcrt = @import("../msvcrt/state.zig");
    // Win32 contract: lpValue == NULL deletes the variable.
    if (lpValue != 0) {
        const value = trace.c_span(lpValue);
        if (trace.enable_tracing) trace.print("KERNEL32: SetEnvironmentVariableA('{s}', '{s}')\n", .{ name, log.redactEnvValue(name, value) });
        return if (msvcrt.setEnvVar(name, value)) 1 else 0;
    }
    if (trace.enable_tracing) trace.print("KERNEL32: SetEnvironmentVariableA('{s}', DELETE)\n", .{name});
    return if (msvcrt.setEnvVar(name, null)) 1 else 0;
}

const EnvLookup = struct { value: []const u8, owned: bool };

/// Look up an environment variable by narrow name as a caller-owned copy in
/// both branches (override values are duped under the lock; the inherited
/// fallback slices process-lifetime host storage and is duped here too), so
/// every caller frees unconditionally and no live table slice escapes its
/// lock. A tombstone means the guest deleted the name: it must not fall
/// through to the inherited value. Null when absent (or allocation fails).
fn getEnvValue(name: []const u8) ?EnvLookup {
    const msvcrt = @import("../msvcrt/state.zig");
    // First check overridden vars under the lock and dupe the value out: a
    // concurrent putenv frees the old value in place, so the live slice
    // cannot escape the lock.
    const override: union(enum) { none, tombstone, value: []const u8 } = blk: {
        msvcrt.env_vars_mutex.lock();
        defer msvcrt.env_vars_mutex.unlock();
        for (msvcrt.msvcrt_env_vars.items) |v| {
            if (!text_utils.eqlIgnoreCaseName(v.key, name)) continue;
            if (v.deleted) break :blk .tombstone;
            // dupe failed: report null (unset) instead of falling through
            // to the host block, which would hand back the stale host
            // value for a guest-overridden name. Name the failure so an
            // operator can tell OOM from genuinely unset.
            if (std.heap.page_allocator.dupe(u8, v.val)) |vd| {
                break :blk .{ .value = vd };
            } else |dupe_err| {
                log.warn("getEnvValue: copying guest override '{s}' failed: {t} (treated as unset)", .{ name, dupe_err });
                break :blk .tombstone;
            }
        }
        break :blk .none;
    };
    switch (override) {
        .value => |v| return .{ .value = v, .owned = true },
        .tombstone => return null,
        .none => {},
    }
    // Then check global_envp (entries are HOST pointers — no translation).
    // Operator `ZINE_*` entries in the inherited host block are emulator
    // settings, never guest variables; a guest-set override above still wins.
    if (std.ascii.startsWithIgnoreCase(name, "ZINE_")) return null;
    var env_i: usize = 0;
    while (msvcrt.global_envp[env_i]) |e_ptr| : (env_i += 1) {
        const e_str = trace.host_c_span(@intFromPtr(e_ptr));
        // Split at '=' and compare names with eqlIgnoreCaseName, not a byte
        // prefix test: the host block is UTF-8 while the guest name is
        // CP1252, so a non-ASCII name (CP1252 0xE9 against host UTF-8
        // C3 A9) needs the folded comparison, and a prefix test would also
        // match a longer host name whose next byte merely folds alike.
        const eq = std.mem.findScalar(u8, e_str, '=') orelse continue;
        if (!text_utils.eqlIgnoreCaseName(e_str[0..eq], name)) continue;
        const inherited = e_str[eq + 1 ..];
        const dupe = std.heap.page_allocator.dupe(u8, inherited) catch return null;
        return .{ .value = dupe, .owned = true };
    }
    return null;
}

/// Test view of `getEnvValue`: copies the value into `out`, frees the owned
/// lookup copy, and returns the `out` slice.
fn envValueForTest(name: []const u8, out: []u8) []const u8 {
    const lookup = getEnvValue(name).?;
    defer std.heap.page_allocator.free(lookup.value);
    const n = @min(lookup.value.len, out.len);
    @memcpy(out[0..n], lookup.value[0..n]);
    return out[0..n];
}

/// Implementation status: Partially implemented
pub fn GetEnvironmentVariableA(lpName: usize, lpBuffer: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    const name = trace.c_span(lpName);
    if (trace.enable_tracing) trace.print("KERNEL32: GetEnvironmentVariableA('{s}')\n", .{name});

    const lookup = getEnvValue(name) orelse return 0; // Not found
    defer std.heap.page_allocator.free(lookup.value);
    const value = lookup.value;

    if (lpBuffer != 0 and nSize > value.len) {
        // lpBuffer is a guest VA (usize param — not auto-translated)
        const buf = @as([*]u8, @ptrFromInt(trace.addr(lpBuffer)));
        @memcpy(buf[0..value.len], value);
        buf[value.len] = 0;
        return @intCast(value.len);
    }
    return @intCast(value.len + 1); // Return required size
}

/// GetEnvironmentVariableW — retrieves the value of an environment variable (wide).
pub fn GetEnvironmentVariableW(lpName: usize, lpBuffer: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    const name_w = trace.c_span_w(lpName);
    if (name_w.len == 0) return 0;
    if (trace.enable_tracing) trace.print("KERNEL32: GetEnvironmentVariableW(len={d})\n", .{name_w.len});

    // Narrow the name to the code page the A twin takes and look up through
    // the shared helper.
    var narrow_buf: [512]u8 = undefined;
    const name = ansi.narrowWide(name_w, &narrow_buf);

    const lookup = getEnvValue(name) orelse return 0;
    defer std.heap.page_allocator.free(lookup.value);
    const value = lookup.value;

    if (lpBuffer != 0 and @as(usize, nSize) > value.len) {
        // lpBuffer is a guest VA (usize param — not auto-translated).
        // Widen through CP1252, not byte identity: 0x80 is U+20AC and 0x93
        // is U+201C, so copying the byte as a code unit handed the guest a
        // C1 control instead of the character its A twin returned.
        const buf = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer)));
        for (value, 0..) |c, i| {
            buf[i] = @intCast(ansi.byteToCodepoint(c));
        }
        buf[value.len] = 0;
        return @intCast(value.len);
    }
    return @intCast(value.len + 1); // Required size in WCHARs (incl. NUL)
}

/// Implementation status: Partially implemented
pub fn GetModuleFileNameA(hModule: usize, lpFilename: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    _ = hModule;
    if (lpFilename != 0 and nSize > 0) {
        if (state.global_env) |genv| {
            _ = genv;
            const msvcrt = @import("../msvcrt/state.zig");
            if (msvcrt.global_argc > 0 and msvcrt.global_argv[0] != null) {
                const exe_path = std.mem.span(msvcrt.global_argv[0].?);
                const host_buf_addr = trace.addr(lpFilename);
                const buf = @as([*]u8, @ptrFromInt(host_buf_addr));
                // exe_path is host UTF-8: cut on a code point boundary, or
                // nSize-1 landing inside a multi-byte sequence (caf\xC3\xA9
                // at nSize=8) hands the guest a lone lead byte.
                const copy_len = text_utils.truncateUtf8(exe_path, @as(usize, nSize) - 1).len;
                const buf_slice = buf[0..copy_len];
                @memcpy(buf_slice, exe_path[0..copy_len]);
                buf[copy_len] = 0;

                std.mem.replaceScalar(u8, buf_slice, '/', '\\');

                if (trace.enable_tracing) trace.print("KERNEL32: GetModuleFileNameA -> '{s}'\n", .{buf[0..copy_len]});
                return @intCast(copy_len);
            }
        }
    }
    return 0;
}

// --- Child process tracking ---
const max_child_procs = 16;
/// `ChildProc.exit_code` sentinel for a child that has not been reaped yet.
const child_still_running: u32 = std.math.maxInt(u32);
pub const ChildProc = struct {
    handle: usize = 0,
    /// Claims the slot between `reserveChildSlot` and `adoptReservedChild`.
    /// The host `spawn` between them cannot hold `child_procs_mutex`, so the
    /// reservation has to be visible on its own: every scan skips a reserved
    /// slot, otherwise two concurrent `CreateProcessA` calls both claim the
    /// same one and the loser's child is never tracked, so never reaped.
    /// Only touched under `child_procs_mutex`.
    reserved: bool = false,
    /// Set by CloseHandle while the child is still running: the guest can no
    /// longer wait on or query this handle, so once the reaper collects the
    /// exit the slot must become claimable instead of staying pinned to a
    /// handle nobody can close again. Only touched under `child_procs_mutex`.
    handle_closed: bool = false,
    /// In-flight users: `getChildProc` pins the slot, and the caller must
    /// `releaseChildProc` when done. `reserveChildSlot` skips pinned slots
    /// and `closeChildProcHandle` only marks a pinned slot closed, so a
    /// waiter blocked in `waitpid` on this slot is never operating on storage
    /// a new spawn has already recycled. Plain `u32` under
    /// `child_procs_mutex`: inc/dec/reset all happen there.
    users: u32 = 0,
    /// Handed to the one thread performing the blocking `child.wait`, so
    /// concurrent waiters cannot both reap the same pid. Only touched
    /// under `child_procs_mutex`.
    take_claimed: bool = false,
    child: if (platform.is_native) ?std.process.Child else ?void = null,
    /// Written by whoever reaps the child (the WaitForSingleObject stub or
    /// `reapExitedChildren`, on whichever guest thread got there first) and
    /// read by any other thread's GetExitCodeProcess, so it is atomic. The
    /// sentinel stands for "still running", since an atomic optional has no
    /// guaranteed representation.
    exit_code: std.atomic.Value(u32) = std.atomic.Value(u32).init(child_still_running),

    pub fn exitCode(self: *const ChildProc) ?u32 {
        const code = self.exit_code.load(.acquire);
        return if (code == child_still_running) null else code;
    }
    pub fn setExitCode(self: *ChildProc, code: ?u32) void {
        self.exit_code.store(code orelse child_still_running, .release);
    }
};
var child_procs: [max_child_procs]ChildProc = @as([max_child_procs]ChildProc, @splat(.{}));
var next_process_handle: usize = 0xCA000001;
/// Serializes the slot scans below. `reapExitedChildren` runs on a timer
/// alongside guest waits, so a create/evict scan and a reap pass touch the
/// same table concurrently.
var child_procs_mutex: runtime.Mutex = .{};

fn allocChildProc(child: if (platform.is_native) std.process.Child else void) ?usize {
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    return adoptReservedChild(reserveChildSlot() orelse return null, child);
}

/// Find a free or evictable table slot and mark it reserved. Callers hold
/// `child_procs_mutex` and must pass the slot to `adoptReservedChild` (or
/// `releaseChildSlot` on a failed spawn) before unlocking.
fn reserveChildSlot() ?*ChildProc {
    for (&child_procs) |*cp| {
        if (cp.handle == 0 and !cp.reserved and cp.users == 0) {
            cp.reserved = true;
            return cp;
        }
    }
    // Evict an already-reaped child so repeated spawn/wait cycles don't
    // exhaust the table with finished entries. A closed child's slot joins
    // this set the moment the reaper collects its exit (`reapExitedChildren`
    // runs at the top of every spawn, and a closed entry's handle is
    // dropped there): evicting it while it is still running would lose the
    // pid and orphan the zombie, so `handle_closed` alone never evicts.
    for (&child_procs) |*cp| {
        if (!cp.reserved and cp.users == 0 and cp.exitCode() != null) {
            cp.reserved = true;
            return cp;
        }
    }
    return null;
}

/// Give a reserved slot back after a failed spawn, so it does not stay
/// claimed for the life of the process.
pub fn releaseChildSlot(cp: *ChildProc) void {
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    cp.reserved = false;
}

fn adoptReservedChild(cp: *ChildProc, child: if (platform.is_native) std.process.Child else void) usize {
    // Handle derives from the slot index, not a process-lifetime counter:
    // a guest looping CreateProcess/CloseHandle would otherwise march
    // `next_process_handle` toward a wrap that aliases a still-live slot,
    // and its `& 0xFFFF` guest id already repeats every 64K spawns today.
    // The slot bounds the handle by construction (16 values); the counter
    // stays only as a tie-breaker so sequential spawns differ. Callers
    // hold `child_procs_mutex` (allocChildProc/reserve+adopt), so no two
    // live slots share an index.
    const slot_index: usize = @intFromPtr(cp) - @intFromPtr(&child_procs[0]);
    const idx: usize = slot_index / @sizeOf(ChildProc);
    const seq = @atomicRmw(usize, &next_process_handle, .Add, 1, .monotonic);
    const h = (seq & ~@as(usize, 0xFFFF)) | @as(usize, @intCast(idx + 1));
    cp.reserved = false;
    cp.handle_closed = false;
    cp.handle = h;
    cp.child = child;
    cp.setExitCode(null);
    return h;
}

/// Poll every tracked-but-unwaited child with waitpid(WNOHANG), recording the
/// exit code of finished ones. Without this, a guest that spawns short-lived
/// processes without waiting on them accumulates one zombie per spawn until
/// the table fills and spawns start failing.
pub fn reapExitedChildren() void {
    if (comptime !platform.is_native) return;
    if (comptime @import("builtin").target.os.tag != .linux) return;
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    for (&child_procs) |*cp| {
        if (cp.reserved or cp.handle == 0 or cp.exitCode() != null) continue;
        const child = &(cp.child orelse continue);
        const id = child.id orelse continue;
        var wait_status: i32 = 0;
        const wrc = std.os.linux.waitpid(@intCast(id), &wait_status, std.os.linux.W.NOHANG);
        const waited: isize = @bitCast(wrc);
        if (waited != id) continue; // still running (0) or error (<0)
        const status: u32 = @bitCast(wait_status);
        cp.setExitCode(if (std.posix.W.IFEXITED(status)) @as(u32, std.posix.W.EXITSTATUS(status)) else 1);
        // The closed entry's child was reaped above even though no wait
        // will ever name it again; dropping its handle here makes the slot
        // evictable by the next `reserveChildSlot` scan (which requires a
        // recorded exit, so no still-running child is ever evicted).
        if (cp.handle_closed) cp.handle = 0;
    }
}

/// Look up a child process by handle and pin its slot against reuse.
/// Every caller must pair a non-null result with `releaseChildProc` once it
/// stops touching the slot: the returned pointer stays valid until then
/// even if a concurrent thread closes the handle, because reuse waits for
/// the last pin to drop.
/// Implementation status: Partially implemented
pub fn getChildProc(handle: usize) ?*ChildProc {
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    for (&child_procs) |*cp| {
        // A closed handle names no process to a later caller, even though
        // the slot is kept briefly so its child can still be reaped.
        if (cp.handle == handle and !cp.handle_closed) {
            cp.users += 1;
            return cp;
        }
    }
    return null;
}

/// Drops one pin taken by `getChildProc`. When the last user of a closed,
/// already-exited slot drops, the slot is reset and reusable; a live slot
/// keeps its handle for the next lookup.
pub fn releaseChildProc(cp: *ChildProc) void {
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    cp.users -= 1;
    if (cp.users == 0 and cp.handle_closed and cp.exitCode() != null) cp.* = .{};
}

/// Hands the slot's `Child` to the caller for the blocking reap, marking
/// the slot claimed so no second waiter reaps the same pid. The caller
/// owns the returned copy and must `releaseChild` when done — on failure
/// put it back with `restoreChild`; on success the exit code is recorded
/// and the slot's own copy is cleared on release. Null when another thread
/// already claimed the reap or the slot holds no child.
pub fn takeChildForWait(cp: *ChildProc) ?std.process.Child {
    if (comptime !platform.is_native) return null;
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    if (cp.take_claimed) return null;
    const child = cp.child orelse return null;
    cp.take_claimed = true;
    return child;
}

/// Returns a claimed `Child` whose reap failed, so a later waiter can retry
/// instead of the pid being lost. Runs on the slot the claim came from.
pub fn restoreChild(cp: *ChildProc, child: std.process.Child) void {
    if (comptime !platform.is_native) return;
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    cp.child = child;
    cp.take_claimed = false;
}

/// Ends a claim from `takeChildForWait` after a successful reap: clears the
/// slot's copy and the claim, and records the exit code when the slot still
/// names this child. The pin guarantees the slot was not reused while
/// claimed, so the recorded pid is the one just reaped.
pub fn releaseChild(cp: *ChildProc, pid: ?i32, code: u32) void {
    if (comptime !platform.is_native) return;
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    cp.take_claimed = false;
    if (cp.child) |cur| {
        if (cur.id != null and pid != null and cur.id.? == pid.?) {
            cp.child = null;
            cp.setExitCode(code);
            if (cp.handle_closed) cp.handle = 0;
        }
    }
}

/// Creates a new process and its primary thread.
/// Implementation status: Partially implemented (spawns a new instance of zine with the target PE)
pub fn CreateProcessA(
    lpApplicationName: usize,
    lpCommandLine: usize,
    lpProcessAttributes: usize,
    lpThreadAttributes: usize,
    bInheritHandles: i32,
    dwCreationFlags: u32,
    lpEnvironment: usize,
    lpCurrentDirectory: usize,
    lpStartupInfo: usize,
    lpProcessInformation: usize,
) callconv(w32cc.WINAPI) i32 {
    _ = lpProcessAttributes;
    _ = lpThreadAttributes;
    _ = bInheritHandles;
    _ = dwCreationFlags;
    _ = lpEnvironment;
    _ = lpCurrentDirectory;
    _ = lpStartupInfo;

    const app_name: []const u8 = if (lpApplicationName != 0) trace.c_span(lpApplicationName) else "";
    const cmd_line: []const u8 = if (lpCommandLine != 0) trace.c_span(lpCommandLine) else "";

    if (trace.enable_tracing) trace.print("KERNEL32: CreateProcessA(app='{s}', cmd='{s}')\n", .{ app_name, cmd_line });

    if (comptime !platform.is_native) {
        // WASM: can't spawn processes, return fake handles
        if (lpProcessInformation != 0) {
            const pi = @as(*align(1) w32.PROCESS_INFORMATION, @ptrFromInt(lpProcessInformation));
            pi.hProcess = 0x1234;
            pi.hThread = 0x5678;
            pi.dwProcessId = 1337;
            pi.dwThreadId = 1338;
        }
        return 1;
    }

    // Determine the target PE path from either app_name or cmd_line
    var target_path_buf: [1024]u8 = undefined;
    var target_path_len: usize = 0;

    if (app_name.len > 0) {
        target_path_len = @min(app_name.len, 1023);
        @memcpy(target_path_buf[0..target_path_len], app_name[0..target_path_len]);
    } else if (cmd_line.len > 0) {
        // Parse the executable from the command line (may be quoted)
        var start: usize = 0;
        var end: usize = 0;
        if (cmd_line[0] == '"') {
            start = 1;
            end = start;
            while (end < cmd_line.len and cmd_line[end] != '"') : (end += 1) {}
        } else {
            while (end < cmd_line.len and cmd_line[end] != ' ') : (end += 1) {}
        }
        target_path_len = @min(end - start, 1023);
        @memcpy(target_path_buf[0..target_path_len], cmd_line[start .. start + target_path_len]);
    }

    if (target_path_len == 0) {
        log.warn("CreateProcessA: no target executable specified", .{});
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }

    // Convert Win32 path to POSIX. toHostPath anchors ".." inside drive_c/
    // (win32ToPosix does not normalize), keeping child launches inside the
    // virtual drive.
    const path_utils = @import("../../path_utils.zig");
    var posix_buf: [1024]u8 = undefined;
    const posix_len = path_utils.toHostPath(target_path_buf[0..target_path_len], &posix_buf);
    if (posix_len == 0) {
        // Cannot be distinguished from a missing file by the guest, so
        // name the offending path for the operator instead of a silent 0.
        log.warn("CreateProcessA: cannot resolve target '{s}' to a host path", .{target_path_buf[0..target_path_len]});
        kernel32_error.SetLastError(3); // ERROR_PATH_NOT_FOUND
        return 0;
    }

    if (trace.enable_tracing) trace.print("KERNEL32: CreateProcessA -> spawning '{s}'\n", .{posix_buf[0..posix_len]});

    // Get our own executable path to re-invoke zine
    var self_exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rt_io = runtime.io();
    // executablePath wraps /proc/self/exe on Linux; on a host without
    // /proc it fails and the spawn below cannot re-invoke the emulator.
    // Name the API, not the procfs path, in the diagnosis.
    const self_exe_len = std.process.executablePath(rt_io, &self_exe_buf) catch |exe_err| blk: {
        log.warn("CreateProcessA('{s}'): failed to determine own executable path: {t}", .{ target_path_buf[0..target_path_len], exe_err });
        break :blk @as(usize, 0);
    };
    if (self_exe_len == 0) {
        // Fake handles with a TRUE return: the guest must not chase a
        // spawn that never happened, so keep the documented fallback but
        // record why a real child does not exist.
        kernel32_error.SetLastError(50); // ERROR_NOT_SUPPORTED
        if (lpProcessInformation != 0) {
            const pi = @as(*align(1) w32.PROCESS_INFORMATION, @ptrFromInt(lpProcessInformation));
            pi.hProcess = 0x1234;
            pi.hThread = 0x5678;
            pi.dwProcessId = 1337;
            pi.dwThreadId = 1338;
        }
        return 1;
    }
    const self_exe = self_exe_buf[0..self_exe_len];

    // Build argv: [zine, "--", <posix_path>]
    // Also pass through any additional command-line args from cmd_line
    var argv_buf: [16][]const u8 = undefined;
    var argc: usize = 0;
    argv_buf[argc] = self_exe;
    argc += 1;
    argv_buf[argc] = "--";
    argc += 1;
    argv_buf[argc] = posix_buf[0..posix_len];
    argc += 1;

    // Parse additional args from cmd_line (after the executable)
    if (cmd_line.len > 0) {
        var arg_start: usize = 0;
        // Skip past the executable in cmd_line
        if (cmd_line[0] == '"') {
            arg_start = 1;
            while (arg_start < cmd_line.len and cmd_line[arg_start] != '"') : (arg_start += 1) {}
            if (arg_start < cmd_line.len) arg_start += 1;
        } else {
            while (arg_start < cmd_line.len and cmd_line[arg_start] != ' ') : (arg_start += 1) {}
        }
        while (arg_start < cmd_line.len and cmd_line[arg_start] == ' ') : (arg_start += 1) {}
        // Add remaining args (split by spaces, respecting quotes)
        while (arg_start < cmd_line.len and argc < argv_buf.len - 1) {
            var arg_end = arg_start;
            if (cmd_line[arg_start] == '"') {
                arg_start += 1;
                arg_end = arg_start;
                while (arg_end < cmd_line.len and cmd_line[arg_end] != '"') : (arg_end += 1) {}
                argv_buf[argc] = cmd_line[arg_start..arg_end];
                argc += 1;
                arg_end += 1;
            } else {
                while (arg_end < cmd_line.len and cmd_line[arg_end] != ' ') : (arg_end += 1) {}
                if (arg_end > arg_start) {
                    argv_buf[argc] = cmd_line[arg_start..arg_end];
                    argc += 1;
                }
            }
            arg_start = arg_end;
            while (arg_start < cmd_line.len and cmd_line[arg_start] == ' ') : (arg_start += 1) {}
        }
    }

    if (trace.enable_tracing) {
        trace.print("KERNEL32: CreateProcessA -> exec:", .{});
        for (argv_buf[0..argc]) |arg| {
            trace.print(" '{s}'", .{arg});
        }
        trace.print("\n", .{});
    }

    // Reclaim slots of children that already exited un-waited, then reserve
    // a table slot BEFORE spawning: spawning a child we cannot track would
    // leave it permanently unreaped (zombie) and unwaitable.
    reapExitedChildren();
    child_procs_mutex.lock();
    const reserved_slot = reserveChildSlot() orelse {
        child_procs_mutex.unlock();
        log.warn("CreateProcessA('{s}'): child process table full ({d} live children)", .{ target_path_buf[0..target_path_len], max_child_procs });
        kernel32_error.SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0; // FALSE
    };
    child_procs_mutex.unlock();

    // Spawn the child process. The slot stays reserved across this call, so
    // a concurrent CreateProcessA cannot claim it and a reaper cannot see the
    // half-published entry. The child is a fresh emulator: pass it a copy of
    // the host environment with the operator's `ZINE_*` settings removed, so
    // a guest that can read its own environment (GetEnvironmentVariable)
    // does not receive the operator's settings, and the child's log level is
    // the parent's effective level, as on the MSVCRT spawn path.
    var child_env = std.process.Environ.Map.init(std.heap.page_allocator);
    defer child_env.deinit();
    {
        var host_map = runtime.environ().createMap(std.heap.page_allocator) catch |err| blk: {
            log.warn("CreateProcessA: host environment unreadable ({}); child starts with a bare environment", .{err});
            break :blk null;
        };
        if (host_map) |*hm| {
            defer hm.deinit();
            const shared_mod = @import("../shared.zig");
            // Guest overrides (putenv/SetEnvironmentVariable) shadow the
            // host block below, tombstones included: a name the guest set
            // or deleted must not re-resolve to its inherited value in the
            // child, and a guest override is what the loader filter must
            // judge. Snapshot under the lock; copies outlive the lock.
            const msvcrt_mod = @import("../msvcrt/state.zig");
            const override_snapshot: []msvcrt_mod.EnvVar = blk: {
                msvcrt_mod.env_vars_mutex.lock();
                defer msvcrt_mod.env_vars_mutex.unlock();
                const snap = std.heap.page_allocator.dupe(msvcrt_mod.EnvVar, msvcrt_mod.msvcrt_env_vars.items) catch |snap_err| {
                    // Empty snapshot: every guest override is invisible to
                    // the child build below (host values leak through,
                    // deletes resurrect). Name it; the child still starts.
                    log.warn("CreateProcessA: snapshotting guest env overrides failed: {t} (child built from host env only)", .{snap_err});
                    break :blk &[_]msvcrt_mod.EnvVar{};
                };
                for (snap) |*v| {
                    // A failed dupe keeps the table slice, which the table
                    // still owns: blank it so the deferred free below does
                    // not free the table's copy a second time.
                    if (std.heap.page_allocator.dupe(u8, v.key)) |kd| v.key = kd else |_| v.key = "";
                    if (std.heap.page_allocator.dupe(u8, v.val)) |vd| v.val = vd else |_| v.val = "";
                }
                break :blk snap;
            };
            defer {
                for (override_snapshot) |v| {
                    std.heap.page_allocator.free(v.key);
                    std.heap.page_allocator.free(v.val);
                }
                std.heap.page_allocator.free(override_snapshot);
            }
            const guestShadows = struct {
                fn f(vars: []const msvcrt_mod.EnvVar, key: []const u8) bool {
                    for (vars) |v| {
                        // Fold like getEnvValue, or an accented guest
                        // override fails to shadow the inherited entry
                        // and the child gets the stale value too.
                        if (text_utils.eqlIgnoreCaseName(v.key, key)) return true;
                    }
                    return false;
                }
            }.f;
            var it = hm.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                // Fold case like the guest-visible filter (getEnvValue):
                // a differently-cased guest `ZINE_` name must not ride
                // along to the child either.
                if (std.ascii.startsWithIgnoreCase(key, "ZINE_")) continue;
                if (shared_mod.isHostLoaderVar(key)) continue;
                if (guestShadows(override_snapshot, key)) continue;
                child_env.put(key, entry.value_ptr.*) catch |err| {
                    log.warn("CreateProcessA: dropping environment variable '{s}' for child: {}", .{ key, err });
                    break;
                };
            }
            for (override_snapshot) |v| {
                if (v.deleted) continue;
                if (std.ascii.startsWithIgnoreCase(v.key, "ZINE_")) continue;
                if (shared_mod.isHostLoaderVar(v.key)) continue;
                child_env.put(v.key, v.val) catch |err| {
                    log.warn("CreateProcessA: dropping environment variable '{s}' for child: {}", .{ v.key, err });
                };
            }
        }
        child_env.put("ZINE_LOG_LEVEL", @tagName(log.getMinLevel())) catch |err| {
            log.warn("CreateProcessA: cannot set ZINE_LOG_LEVEL for child: {}", .{err});
        };
        // The parent's remaining effective settings propagate the same way
        // (see the MSVCRT spawner): live globals, never inherited strings a
        // guest putenv could have forged. Without this the child traces
        // nothing, binds a different web port, or (WASI) runs against a
        // different guest root than the parent chose. Child-process env
        // only; the guest-visible filter above still strips every ZINE_*.
        const cfg = @import("../../config.zig");
        const prof = @import("../../profiler.zig");
        if (trace.enable_tracing) {
            child_env.put("ZINE_TRACE", "") catch |err| log.warn("CreateProcessA: cannot set ZINE_TRACE for child: {}", .{err});
        }
        if (trace.enable_instructions) {
            child_env.put("ZINE_TRACE_INSN", "") catch |err| log.warn("CreateProcessA: cannot set ZINE_TRACE_INSN for child: {}", .{err});
        }
        if (prof.enabled.load(.acquire)) {
            child_env.put("ZINE_PROFILE", "") catch |err| log.warn("CreateProcessA: cannot set ZINE_PROFILE for child: {}", .{err});
        }
        if (cfg.guest.cwd()) |cwd| {
            child_env.put("ZINE_CWD", cwd) catch |err| log.warn("CreateProcessA: cannot set ZINE_CWD for child: {}", .{err});
        }
        // Stack buffers live until the spawn below consumes child_env.
        var port_buf: [32]u8 = undefined;
        const web = cfg.web_server;
        if (!std.mem.eql(u8, web.host(), cfg.default_host) or web.port != cfg.default_port) {
            child_env.put("ZINE_WEB_HOST", web.host()) catch |err| log.warn("CreateProcessA: cannot set ZINE_WEB_HOST for child: {}", .{err});
            if (std.fmt.bufPrint(&port_buf, "{d}", .{web.port})) |port_text| {
                child_env.put("ZINE_WEB_PORT", port_text) catch |err| log.warn("CreateProcessA: cannot set ZINE_WEB_PORT for child: {}", .{err});
            } else |err| {
                log.warn("CreateProcessA: cannot format ZINE_WEB_PORT for child: {}", .{err});
            }
        }
        // Deterministic-run settings propagate to the child emulator:
        // without them the child replays host time/random while the parent
        // is seeded/virtual, so one seed cannot replay the whole run.
        var seed_buf: [32]u8 = undefined;
        var clock_buf: [32]u8 = undefined;
        var step_buf: [32]u8 = undefined;
        if (runtime.nextChildGuestSeed()) |seed| {
            if (std.fmt.bufPrint(&seed_buf, "{d}", .{seed})) |text| {
                child_env.put("ZINE_SEED", text) catch |err| {
                    log.warn("CreateProcessA: cannot set ZINE_SEED for child: {}", .{err});
                };
            } else |err| {
                log.warn("CreateProcessA: cannot format ZINE_SEED for child: {}", .{err});
            }
        }
        if (cfg.clock.start_ns) |start_ns| {
            if (std.fmt.bufPrint(&clock_buf, "{d}", .{start_ns})) |text| {
                child_env.put("ZINE_VIRTUAL_CLOCK_NS", text) catch |err| {
                    log.warn("CreateProcessA: cannot set ZINE_VIRTUAL_CLOCK_NS for child: {}", .{err});
                };
            } else |err| {
                log.warn("CreateProcessA: cannot format ZINE_VIRTUAL_CLOCK_NS for child: {}", .{err});
            }
            if (std.fmt.bufPrint(&step_buf, "{d}", .{cfg.clock.step_ns})) |step_text| {
                child_env.put("ZINE_CLOCK_STEP_NS", step_text) catch |err| {
                    log.warn("CreateProcessA: cannot set ZINE_CLOCK_STEP_NS for child: {}", .{err});
                };
            } else |err| {
                log.warn("CreateProcessA: cannot format ZINE_CLOCK_STEP_NS for child: {}", .{err});
            }
        }
        _ = .{ &port_buf, &seed_buf, &clock_buf, &step_buf };
    }
    // `pgid = 0`: the child leads its own process group (setpgid(0, 0) in
    // the fork child, before exec), so TerminateProcess/reapAllChildren-
    // OnExit can kill(-pid) the whole tree instead of orphaning whatever
    // helpers the child spawned. It fails only when the child already
    // exec'd past setpgid, which cannot happen before the fork child
    // runs it; on non-Linux/WASM the option is ignored by the backend.
    const child_pgid: ?std.posix.pid_t = if (comptime platform.is_native and @import("builtin").target.os.tag == .linux) 0 else null;
    const child = std.process.spawn(rt_io, .{ .argv = argv_buf[0..argc], .environ_map = &child_env, .pgid = child_pgid }) catch |err| {
        releaseChildSlot(reserved_slot);
        log.warn("CreateProcessA('{s}'): spawn failed: {t}", .{ target_path_buf[0..target_path_len], err });
        kernel32_error.SetLastError(switch (err) {
            error.FileNotFound => 2, // ERROR_FILE_NOT_FOUND
            error.AccessDenied => 5, // ERROR_ACCESS_DENIED
            error.OutOfMemory => 8, // ERROR_NOT_ENOUGH_MEMORY
            else => 50, // ERROR_NOT_SUPPORTED
        });
        return 0; // FALSE
    };

    child_procs_mutex.lock();
    const proc_handle = adoptReservedChild(reserved_slot, child);
    child_procs_mutex.unlock();

    if (lpProcessInformation != 0) {
        const pi = @as(*align(1) w32.PROCESS_INFORMATION, @ptrFromInt(lpProcessInformation));
        pi.hProcess = @truncate(proc_handle);
        pi.hThread = @truncate(proc_handle + 0x10000); // fake thread handle
        // Guest-visible ids are guest handles, not the host pid: the host
        // pid differs on every run, so a guest writing it to output could
        // not replay byte-for-byte. Same rule as GetCurrentProcessId.
        pi.dwProcessId = @truncate(proc_handle & 0xFFFF);
        pi.dwThreadId = @truncate((proc_handle + 0x10000) & 0xFFFF);
    }

    log.info("Spawned child process (pid={d}, handle=0x{X})", .{ child.id orelse 0, proc_handle });
    return 1; // TRUE
}

/// Implementation status: Partially implemented
pub fn CreateProcessW(
    lpApplicationName: usize,
    lpCommandLine: usize,
    lpProcessAttributes: usize,
    lpThreadAttributes: usize,
    bInheritHandles: i32,
    dwCreationFlags: u32,
    lpEnvironment: usize,
    lpCurrentDirectory: usize,
    lpStartupInfo: usize,
    lpProcessInformation: usize,
) callconv(w32cc.WINAPI) i32 {
    // Convert wide strings to narrow, then delegate to CreateProcessA
    var narrow_app: [1024]u8 = undefined;
    var narrow_app_addr: usize = 0;
    if (lpApplicationName != 0) {
        const app = ansi.narrowWide(trace.c_span_w(lpApplicationName), &narrow_app);
        narrow_app_addr = @intFromPtr(app.ptr);
        if (trace.enable_tracing) trace.print("KERNEL32: CreateProcessW(app='{s}')\n", .{app});
    }

    var narrow_cmd: [4096]u8 = undefined;
    var narrow_cmd_addr: usize = 0;
    if (lpCommandLine != 0) {
        const cmd = ansi.narrowWide(trace.c_span_w(lpCommandLine), &narrow_cmd);
        narrow_cmd_addr = @intFromPtr(cmd.ptr);
        if (trace.enable_tracing) trace.print("KERNEL32: CreateProcessW(cmd='{s}')\n", .{cmd});
    }

    return CreateProcessA(
        narrow_app_addr,
        narrow_cmd_addr,
        lpProcessAttributes,
        lpThreadAttributes,
        bInheritHandles,
        dwCreationFlags,
        lpEnvironment,
        lpCurrentDirectory,
        lpStartupInfo,
        lpProcessInformation,
    );
}

/// Implementation status: Partially implemented
pub fn GetEnvironmentStringsA() callconv(w32cc.WINAPI) ?*anyopaque {
    if (trace.enable_tracing) trace.print("KERNEL32: GetEnvironmentStringsA()\n", .{});
    const msvcrt = @import("../msvcrt/state.zig");
    var total_len: usize = 1; // Final null
    if (msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            total_len += trace.host_c_span(@intFromPtr(env_ptr)).len + 1;
        }
    }

    const ptr = kernel32_mem.raw_alloc(total_len) orelse return null;
    const buf = @as([*]u8, @ptrCast(ptr));
    var pos: usize = 0;
    if (msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const span = trace.host_c_span(@intFromPtr(env_ptr));
            // Operator ZINE_* settings are not guest variables (see getEnvValue).
            if (std.ascii.startsWithIgnoreCase(span, "ZINE_")) continue;
            @memcpy(buf[pos .. pos + span.len], span);
            pos += span.len;
            buf[pos] = 0;
            pos += 1;
        }
    }
    buf[pos] = 0;
    return ptr;
}

/// Implementation status: Partially implemented (recycles via raw_free)
pub fn FreeEnvironmentStringsA(penv: usize) callconv(w32cc.WINAPI) i32 {
    if (penv != 0) kernel32_mem.raw_free(@ptrFromInt(trace.addr(penv)));
    return 1;
}

/// Implementation status: Partially implemented (recycles via raw_free)
pub fn FreeEnvironmentStringsW(penv: usize) callconv(w32cc.WINAPI) i32 {
    if (penv != 0) kernel32_mem.raw_free(@ptrFromInt(trace.addr(penv)));
    return 1;
}

/// Implementation status: Partially implemented
pub fn GetEnvironmentStringsW() callconv(w32cc.WINAPI) ?*anyopaque {
    if (trace.enable_tracing) trace.print("KERNEL32: GetEnvironmentStringsW()\n", .{});
    const msvcrt = @import("../msvcrt/state.zig");
    // The inherited block is host UTF-8 (see getEnvValue), so its wide
    // length is UTF-16 code units, not bytes: "CAF\u{00E9}=v" is 8 UTF-8
    // bytes but 7 WCHARs. Counting/widening per byte handed the guest
    // U+00C3 U+00A9 for "e-acute" and astral characters as broken halves.
    var total_chars: usize = 1; // Final null
    if (msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const span = trace.host_c_span(@intFromPtr(env_ptr));
            // The size pass counts hidden ZINE_* entries the copy pass
            // skips; the slack is harmless (the block is NUL-padded).
            total_chars += text_utils.utf16Len(span) + 1;
        }
    }

    const ptr = kernel32_mem.raw_alloc(total_chars * 2) orelse return null;
    const buf = @as([*]u16, @ptrCast(@alignCast(ptr)));
    var pos: usize = 0;
    if (msvcrt.global_env_initialized) {
        var i: usize = 0;
        while (msvcrt.global_envp[i]) |env_ptr| : (i += 1) {
            const span = trace.host_c_span(@intFromPtr(env_ptr));
            // Operator ZINE_* settings are not guest variables (see getEnvValue).
            if (std.ascii.startsWithIgnoreCase(span, "ZINE_")) continue;
            pos += text_utils.utf8ToWide(span, buf[pos..total_chars]);
            buf[pos] = 0;
            pos += 1;
        }
    }
    buf[pos] = 0;
    return ptr;
}

const ThreadStartFn = *const fn (usize) callconv(w32cc.WINAPI) u32;
var next_thread_handle: usize = 0xA0010001;

/// Thread id the main thread reports. It owns no registry slot, and Windows
/// starts user-mode thread ids at 2, which the first CreateThread handle also
/// avoids.
pub const main_thread_id: u32 = 2;

/// Guest-visible id of a registry slot, the same value CreateThread writes
/// through `lpThreadId`.
fn guestThreadId(handle: usize) u32 {
    return @truncate(handle & 0xFFFF);
}

/// Thread id of the calling thread, from the registry slot it runs in.
fn currentGuestThreadId() u32 {
    if (comptime platform.is_native) {
        const host_id = std.Thread.getCurrentId();
        // `handle` is plain storage that CreateThread and CloseHandle write
        // under this lock, so the scan has to take it too.
        thread_registry_mutex.lock();
        defer thread_registry_mutex.unlock();
        for (&thread_registry) |*ti| {
            if (ti.handle != 0 and ti.isRunning() and ti.hostThreadId() == host_id) return guestThreadId(ti.handle);
        }
    }
    return main_thread_id;
}

// --- Thread Handle Registry ---
// Tracks guest threads for lifecycle management (WaitForSingleObject, ExitThread).
// The capacity itself lives in the `thread_limits.zig` leaf so the TLS and
// last-error tables can size from it without importing this module.
pub const MAX_GUEST_THREADS = @import("../thread_limits.zig").MAX_GUEST_THREADS;

const ThreadInfo = struct {
    handle: usize = 0,
    /// Set by CloseHandle while the guest thread is still running: callers
    /// can no longer name this handle, so the slot joins the recyclable set
    /// as soon as the thread finishes instead of staying pinned to a handle
    /// nobody can close again. The slot itself must survive the close —
    /// threadWrapper still writes `running`/exit state into it — so only
    /// the handle is released here. Only touched under `thread_registry_mutex`.
    handle_closed: bool = false,
    /// In-flight users: `getThreadInfo` pins the slot, and the caller must
    /// `releaseThreadInfoRef` when done. `claimThreadInfo` recycles only
    /// unpinned finished slots and `closeThreadHandle` only marks a pinned
    /// slot closed, so a waiter polling `running` or joining `thread` on
    /// this slot is never racing a fresh claim stamped over the same
    /// storage. Plain `u32` under `thread_registry_mutex`.
    users: u32 = 0,
    thread: if (platform.is_native) ?std.Thread else void = if (platform.is_native) null else {},
    /// Cleared by the guest thread as it finishes and read by whichever other
    /// thread calls WaitForSingleObject on this handle, so it is atomic.
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// Host thread id of the guest thread running in this slot, published by
    /// threadWrapper and by the synchronous WASM path. ExitThread matches on
    /// it so one thread cannot stamp its exit code onto another's slot.
    host_id: std.atomic.Value(std.Thread.Id) = std.atomic.Value(std.Thread.Id).init(0),
    /// TEB copy owned by this slot and reused by every guest thread created
    /// on it. Allocating a fresh one per CreateThread cycle and never freeing
    /// it leaked one page-allocator block per finished thread; slots are
    /// bounded (MAX_GUEST_THREADS) so reuse bounds total TEB memory too.
    teb_mem: ?[]u8 = null,

    pub fn isRunning(self: *const ThreadInfo) bool {
        return self.running.load(.acquire);
    }
    pub fn setRunning(self: *ThreadInfo, value: bool) void {
        self.running.store(value, .release);
    }
    pub fn exitCode(self: *const ThreadInfo) u32 {
        return self.exit_code.load(.acquire);
    }
    pub fn setExitCode(self: *ThreadInfo, code: u32) void {
        self.exit_code.store(code, .release);
    }
    pub fn hostThreadId(self: *const ThreadInfo) std.Thread.Id {
        return self.host_id.load(.acquire);
    }
    pub fn setHostThreadId(self: *ThreadInfo, id: std.Thread.Id) void {
        self.host_id.store(id, .release);
    }
};

var thread_registry: [MAX_GUEST_THREADS]ThreadInfo = @as([MAX_GUEST_THREADS]ThreadInfo, @splat(.{}));
var thread_registry_mutex: if (platform.is_native) runtime.Mutex else struct {
    pub fn lock(_: *@This()) void {}
    pub fn unlock(_: *@This()) void {}
} = .{};

/// Claims a registry slot for `handle` and publishes it in the same critical
/// section. Claiming and publishing in separate steps let two guest threads
/// calling CreateThread at once walk away with the same slot: both scan for
/// `handle == 0` and both spawn a guest thread into it.
fn handleForSlot(i: usize) usize {
    // Slot-derived handle (`guestThreadId` reads the low 16 bits, so the
    // index *is* the guest id): a process-lifetime counter marches to a
    // 64K wrap that aliases a live thread's id, then to a full wrap that
    // hands two live threads one handle. Bounded by registry size.
    const seq = @atomicRmw(usize, &next_thread_handle, .Add, 1, .monotonic);
    return (seq & ~@as(usize, 0xFFFF)) | @as(usize, @intCast(i + 1));
}

/// Explicit-handle claim for tests that must name the slot they claimed.
/// Production derives the handle from the slot (claimThreadInfo).
fn claimThreadInfoForTest(handle: usize) ?*ThreadInfo {
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    for (&thread_registry) |*ti| {
        if (ti.handle == 0 and ti.users == 0) return claim(ti, handle);
    }
    for (&thread_registry) |*ti| {
        if (!ti.isRunning() and ti.users == 0) {
            if (comptime platform.is_native) {
                if (ti.thread) |t| t.detach();
                ti.thread = null;
            }
            return claim(ti, handle);
        }
    }
    return null;
}

fn claimThreadInfo() ?*ThreadInfo {
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    for (&thread_registry, 0..) |*ti, i| {
        if (ti.handle == 0) return claim(ti, handleForSlot(i));
    }
    // Recycle a finished thread's slot so sequential CreateThread cycles
    // don't exhaust the registry with exited entries. A closed handle joins
    // this set only once the wrapper clears `running`: recycling a slot
    // under a still-running wrapper would let two threads share one slot's
    // state (and TEB block), so `handle_closed` alone never recycles.
    for (&thread_registry, 0..) |*ti, i| {
        if (!ti.isRunning() and ti.users == 0) {
            if (comptime platform.is_native) {
                if (ti.thread) |t| t.detach();
                ti.thread = null;
            }
            return claim(ti, handleForSlot(i));
        }
    }
    return null;
}

/// Stamps a claimed slot. Runs under `thread_registry_mutex`.
fn claim(ti: *ThreadInfo, handle: usize) *ThreadInfo {
    ti.handle = handle;
    ti.handle_closed = false;
    ti.setExitCode(0);
    ti.setRunning(true);
    return ti;
}

/// Releases a claimed slot back to the pool. Runs under
/// `thread_registry_mutex`. Callers that did not claim the slot must use
/// `releaseThreadInfoRef` instead: this reset is only safe when no pinned
/// user still holds the slot.
fn releaseThreadInfo(ti: *ThreadInfo) void {
    ti.handle = 0;
    ti.handle_closed = false;
    ti.setRunning(false);
    ti.setHostThreadId(0);
}

/// Publishes the spawned OS thread for a claimed slot, so the joiner in
/// WaitForSingleObject and CloseHandle read it under the same lock.
pub fn setThreadHandle(ti: *ThreadInfo, thread: std.Thread) void {
    if (comptime !platform.is_native) return;
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    ti.thread = thread;
}

/// Hands the OS thread behind a guest thread handle to the caller, which joins
/// it outside the registry lock. Joining under the lock would block every
/// other registry operation for the joined thread's whole life, and that
/// thread's own exit path calls back into the registry.
pub fn takeThreadForJoin(ti: *ThreadInfo) ?std.Thread {
    if (comptime !platform.is_native) return null;
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    const t = ti.thread orelse return null;
    ti.thread = null;
    return t;
}

/// Release a thread handle via CloseHandle.
/// Returns true when the handle belonged to this registry.
pub fn closeThreadHandle(handle: usize) bool {
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    for (&thread_registry) |*ti| {
        if (ti.handle == handle) {
            if (comptime platform.is_native) {
                // Detach any unjoined OS thread so its resources are freed at
                // exit. A still-running thread keeps its slot reserved until
                // threadWrapper clears running, so the slot is never reused
                // while the detached thread still writes it.
                if (ti.thread) |t| t.detach();
                ti.thread = null;
                if (ti.isRunning()) {
                    // The guest can no longer wait on or close this handle,
                    // so mark it closed: `claimThreadInfo` may recycle the
                    // slot once the wrapper clears `running`, instead of
                    // pinning one registry entry per closed-while-running
                    // thread for process life. The slot (and its TEB block)
                    // stay with the wrapper until it exits.
                    ti.handle_closed = true;
                    return true;
                }
                if (ti.users > 0) {
                    // A waiter still holds this slot (polling `running` or
                    // about to join): mark closed and let
                    // `releaseThreadInfoRef` reset it on the last drop.
                    ti.handle_closed = true;
                    return true;
                }
            }
            releaseThreadInfo(ti);
            return true;
        }
    }
    return false;
}

/// Release a child-process handle via CloseHandle.
/// Returns true when the handle belonged to this registry. Inspecting,
/// terminating, and reaping-after-close contract aside, a guest must be
/// able to close a live child's handle (the usual terminate-then-close
/// shape): it reports true and marks the slot closed, so the reaper still
/// collects the zombie and `reserveChildSlot` can reuse the slot. Freeing
/// the slot outright here would drop the `Child` needed to reap it.
pub fn closeChildProcHandle(handle: usize) bool {
    child_procs_mutex.lock();
    defer child_procs_mutex.unlock();
    for (&child_procs) |*cp| {
        if (cp.handle == handle) {
            cp.handle_closed = true;
            if (cp.exitCode() != null) cp.handle = 0;
            return true;
        }
    }
    return false;
}

/// Look up a ThreadInfo entry by its Win32 handle and pin its slot against
/// reuse. Every caller must pair a non-null result with
/// `releaseThreadInfoRef` once it stops touching the slot: the returned
/// pointer stays valid until then even if a concurrent thread closes the
/// handle, because recycling waits for the last pin to drop.
/// Used by WaitForSingleObject in sync.zig.
pub fn getThreadInfo(handle: usize) ?*ThreadInfo {
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    for (&thread_registry) |*ti| {
        // A closed handle names no thread to a later caller, even though
        // the slot is kept until the wrapper finishes.
        if (ti.handle == handle and !ti.handle_closed) {
            ti.users += 1;
            return ti;
        }
    }
    return null;
}

/// Drops one pin taken by `getThreadInfo`. When the last user of a closed,
/// finished slot drops, the slot is reset and reusable; a still-running or
/// still-open slot keeps its state for the next lookup.
pub fn releaseThreadInfoRef(ti: *ThreadInfo) void {
    thread_registry_mutex.lock();
    defer thread_registry_mutex.unlock();
    ti.users -= 1;
    if (ti.users == 0 and ti.handle_closed and !ti.isRunning()) releaseThreadInfo(ti);
}

const ThreadWrapperCtx = struct {
    start_address: usize,
    parameter: usize,
    thread_info: *ThreadInfo,
};

fn threadWrapper(ctx: ThreadWrapperCtx) void {
    const start_address = ctx.start_address;
    const parameter = ctx.parameter;
    const thread_info = ctx.thread_info;

    // Publish this host thread's id before any guest code runs, so an
    // ExitThread from the guest lands on this slot and not on another
    // running thread's.
    thread_info.setHostThreadId(std.Thread.getCurrentId());

    // Allocate a per-thread TEB so each thread has its own SEH chain and TLS.
    // Copy the main thread's TEB as a template. The allocation belongs to the
    // registry slot (thread_info.teb_mem) and is reused across CreateThread
    // cycles on that slot, so repeated thread create/exit stays bounded.
    const teb_mod = @import("../../teb_layout.zig");
    const teb_setup = @import("../teb.zig");
    const builtin_mod = @import("builtin");

    // This OS thread's own TLS location, captured before setupFS points FS
    // at the guest TEB. Restored in the defer below: past this function the
    // spawned thread still runs its own exit path (std.Thread/pthread
    // teardown reads per-thread libc state via %fs), and with the slot-owned
    // TEB now reusable by the next CreateThread, leaving FS aimed at it would
    // let a dying thread corrupt its successor's TLS. It also stops every
    // finished thread from reading TLS out of leaked TEB memory forever.
    var saved_fs_base: usize = 0;
    var saved_fs_sel: u16 = 0;
    defer {
        if (comptime builtin_mod.os.tag == .linux and platform.is_native) {
            if (comptime builtin_mod.target.cpu.arch == .x86_64) {
                if (saved_fs_base != 0) {
                    asm volatile ("syscall"
                        :
                        : [num] "{rax}" (@as(usize, @backingInt(std.os.linux.SYS.arch_prctl))), // __NR_arch_prctl
                          [arg1] "{rdi}" (@as(usize, 0x1002)), // ARCH_SET_FS
                          [arg2] "{rsi}" (saved_fs_base),
                        : .{ .rax = true, .rcx = true, .r11 = true, .memory = true });
                }
            } else if (comptime builtin_mod.target.cpu.arch == .x86) {
                if (saved_fs_sel != 0) {
                    asm volatile ("mov %[sel], %%fs"
                        :
                        : [sel] "r" (saved_fs_sel),
                    );
                }
            }
        }
        // Clear running only after FS is back on host TLS: claimThreadInfo
        // recycles any slot whose thread is !running, and the recycled TEB
        // must not be repopulated while this thread can still reach it.
        // The TLS entry is keyed by host thread id, which the next thread
        // spawned on this slot can be given; releasing it here keeps that
        // thread from starting with this one's values.
        // Released through the handoff leaf (callbacks published by
        // kernel32.zig at registration) instead of importing those sibling
        // stub modules here: registry -> sync/error and error/sync sizing
        // back into this module closed a cycle. No-ops until registered.
        const handoff = @import("../../platform/interpreter_handoff.zig");
        if (handoff.release_tls_entry) |release_tls| release_tls();
        if (handoff.release_last_error) |release_err| release_err();
        if (handoff.release_errno) |release_errno| release_errno();
        thread_info.setRunning(false);
    }

    if (teb_mod.tebBaseAddr() != 0) {
        const teb_size = @sizeOf(teb_mod.TEB);
        const thread_teb_mem = blk: {
            if (thread_info.teb_mem) |m| break :blk m;
            const m = std.heap.page_allocator.alloc(u8, teb_size) catch |err| {
                log.err("CreateThread: TEB allocation failed ({d} bytes): {}, sharing main TEB", .{ teb_size, err });
                // Fallback: share main thread's TEB
                teb_setup.setupFS(@ptrFromInt(teb_mod.tebBaseAddr())) catch |fs_err| {
                    log.err("CreateThread: setupFS(main TEB) failed: {}", .{fs_err});
                };
                if (start_address != 0) {
                    const func = @as(ThreadStartFn, @ptrFromInt(start_address));
                    thread_info.setExitCode(func(parameter));
                }
                return;
            };
            thread_info.teb_mem = m;
            break :blk m;
        };

        // Capture the pre-swap TLS base/selector for the defer above.
        if (comptime builtin_mod.os.tag == .linux and platform.is_native) {
            if (comptime builtin_mod.target.cpu.arch == .x86_64) {
                // ARCH_GET_FS writes through arg2; rax return (0 or -errno) unused.
                _ = asm volatile ("syscall"
                    : [ret] "={rax}" (-> usize),
                    : [num] "{rax}" (@as(usize, @backingInt(std.os.linux.SYS.arch_prctl))), // __NR_arch_prctl
                      [arg1] "{rdi}" (@as(usize, 0x1003)), // ARCH_GET_FS
                      [arg2] "{rsi}" (@intFromPtr(&saved_fs_base)),
                    : .{ .rax = true, .rcx = true, .r11 = true, .memory = true });
            } else if (comptime builtin_mod.target.cpu.arch == .x86) {
                asm volatile ("mov %%fs, %[out]"
                    : [out] "=r" (saved_fs_sel),
                );
            }
        }

        // Copy main thread's TEB
        const main_teb = @as([*]const u8, @ptrFromInt(teb_mod.tebBaseAddr()));
        @memcpy(thread_teb_mem[0..teb_size], main_teb[0..teb_size]);
        // Initialize per-thread fields
        const thread_teb = @as(*teb_mod.TEB, @ptrCast(@alignCast(thread_teb_mem.ptr)));
        thread_teb.NtTib.ExceptionList = 0xFFFFFFFF; // Empty SEH chain
        thread_teb.NtTib.Self = @truncate(@intFromPtr(thread_teb_mem.ptr) + 0x18); // Self pointer
        // Set up FS to point to this thread's TEB. Without it the guest
        // thread runs with the host FS base: every FS-relative access
        // (TEB fields, SEH chain) reads host TLS, so fail loudly instead
        // of letting the thread fault later with no trace to this cause.
        teb_setup.setupFS(@ptrCast(@alignCast(thread_teb_mem.ptr))) catch |err| {
            log.err("CreateThread: setupFS(thread TEB at 0x{X}) failed: {}", .{ @intFromPtr(thread_teb_mem.ptr), err });
        };
    }

    if (start_address == 0) {
        return;
    }

    // On native x86, guest code runs natively — call directly as before.
    // On x86_64, guest code runs in compat mode via signal-based dispatcher.
    // On WASM, guest code runs through the x86 interpreter.
    if (comptime !platform.is_native) {
        // WASM: use x86 interpreter for guest code
        const x86_cpu = @import("../../x86/cpu.zig");
        const x86_execute = @import("../../x86/execute.zig");
        const shared = @import("../shared.zig");

        var cpu = x86_cpu.Cpu{};
        // Share the same guest memory
        if (x86_memory.guest_memory) |gm| {
            cpu.memory = gm.*;
        }
        cpu.eip = @intCast(start_address);
        // Allocate 8MB guest stack (standard Linux thread stack size, Windows default is 1MB but compilers are hungry)
        const stack_size: u32 = 8 * 1024 * 1024;
        const stack_ptr = shared.raw_alloc(stack_size);
        if (stack_ptr) |sp| {
            cpu.esp = @intCast(@intFromPtr(sp) + stack_size - 16);
        }
        defer if (stack_ptr) |sp| shared.raw_free(sp);
        // Win32 LPTHREAD_START_ROUTINE: push parameter, push return address (0 = halt)
        cpu.push32(@intCast(parameter));
        cpu.push32(0); // Return to address 0 causes halt

        if (teb_mod.tebBaseAddr() != 0) {
            cpu.fs_base = @intCast(teb_mod.tebBaseAddr());
        }

        x86_execute.run(&cpu);
        thread_info.setExitCode(cpu.eax);
    } else if (comptime platform.is_x86_64) {
        // x86_64: use compat mode (signal-based CS=0x23 execution)
        const compat_thunks = @import("../../x86/compat_thunks.zig");
        thread_info.setExitCode(compat_thunks.callCompat32(@intCast(start_address), @intCast(parameter), 0, 0));
    } else {
        // Native x86: call directly — guest code runs natively on host CPU
        const func = @as(ThreadStartFn, @ptrFromInt(start_address));
        thread_info.setExitCode(func(parameter));
    }
}

/// CreateThread: Creates a thread to execute within the virtual address space of the calling process.
/// Implementation status: Partially implemented
pub fn CreateThread(lpThreadAttributes: usize, dwStackSize: usize, lpStartAddress: usize, lpParameter: usize, dwCreationFlags: u32, lpThreadId: usize) callconv(w32cc.WINAPI) usize {
    _ = lpThreadAttributes;
    _ = dwStackSize;
    _ = dwCreationFlags;
    if (trace.enable_tracing) trace.print("KERNEL32: CreateThread(start={x}, param={x})\n", .{ lpStartAddress, lpParameter });

    // The slot is claimed and published under one lock, so a concurrent
    // CreateThread cannot pick the same entry and spawn into it too. The
    // handle comes from the claimed slot (see claimThreadInfo).
    const ti = claimThreadInfo() orelse {
        if (trace.enable_tracing) trace.print("KERNEL32: CreateThread failed — thread registry full\n", .{});
        return 0;
    };
    const handle = ti.handle;

    if (lpThreadId != 0) {
        @as(*u32, @ptrFromInt(lpThreadId)).* = guestThreadId(handle);
    }

    if (comptime platform.is_native) {
        const thread = std.Thread.spawn(.{}, threadWrapper, .{ThreadWrapperCtx{
            .start_address = lpStartAddress,
            .parameter = lpParameter,
            .thread_info = ti,
        }}) catch {
            if (trace.enable_tracing) trace.print("KERNEL32: CreateThread spawn failed\n", .{});
            thread_registry_mutex.lock();
            defer thread_registry_mutex.unlock();
            if (ti.handle == handle) releaseThreadInfo(ti);
            return 0;
        };
        setThreadHandle(ti, thread);
    } else {
        // WASM: run synchronously (no real threading)
        threadWrapper(ThreadWrapperCtx{
            .start_address = lpStartAddress,
            .parameter = lpParameter,
            .thread_info = ti,
        });
    }

    return handle;
}

/// ExitThread: Ends the calling thread.
/// Implementation status: Partially implemented
pub fn ExitThread(dwExitCode: u32) callconv(w32cc.WINAPI) void {
    if (trace.enable_tracing) trace.print("KERNEL32: ExitThread({d})\n", .{dwExitCode});
    // Store the exit code on this thread's own slot. Matching on the host
    // thread id, not on "some running thread", is what keeps one guest thread
    // from overwriting another's exit code.
    if (comptime platform.is_native) {
        const tid = std.Thread.getCurrentId();
        // Same reason as currentGuestThreadId: the scan reads `handle`, which
        // CreateThread and CloseHandle mutate under the registry lock.
        thread_registry_mutex.lock();
        defer thread_registry_mutex.unlock();
        for (&thread_registry) |*ti| {
            if (ti.handle != 0 and ti.isRunning() and ti.hostThreadId() == tid) {
                ti.setExitCode(dwExitCode);
                break;
            }
        }
    }
    // On native x86 this returns to threadWrapper, which then sets
    // running=false. On WASM the interpreter continues until halt.
}

/// Implementation status: Partially implemented
pub fn GetModuleFileNameW(hModule: usize, lpFilename: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    _ = hModule;
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleFileNameW\n", .{});
    if (lpFilename == 0 or nSize == 0) return 0;

    const msvcrt = @import("../msvcrt/state.zig");
    if (msvcrt.global_argc > 0 and msvcrt.global_argv[0] != null) {
        // global_argv[0] is the host UTF-8 path (see GetModuleFileNameA).
        // Convert UTF-8 -> UTF-16 code points, never one unit per byte, or
        // a non-ASCII byte (0xC3 0xA9 for \u{00E9}) reaches the guest as two
        // characters and the copied count claims nSize units were written.
        const exe_path = trace.host_c_span(@intFromPtr(msvcrt.global_argv[0].?));
        // Replace '/' with '\\' in a scratch copy on code-point boundaries:
        // '/' is ASCII, so a byte-wise replace over valid UTF-8 is safe.
        var scratch: [1024]u8 = undefined;
        const path = blk: {
            // Cut on a code point boundary: a split tail would convert to
            // U+FFFD pairs in utf8ToWide instead of ending the path cleanly.
            const n = text_utils.truncateUtf8(exe_path, scratch.len).len;
            @memcpy(scratch[0..n], exe_path[0..n]);
            std.mem.replaceScalar(u8, scratch[0..n], '/', '\\');
            break :blk scratch[0..n];
        };
        const wbuf = @as([*]u16, @ptrFromInt(trace.addr(lpFilename)));
        const cap: usize = @as(usize, nSize) - 1;
        const n = text_utils.utf8ToWide(path, wbuf[0..cap]);
        wbuf[n] = 0;
        return @intCast(n);
    }
    return 0;
}

/// Implementation status: Partially implemented
pub fn GetCommandLineW() callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: GetCommandLineW\n", .{});
    // ensureCommandLineA releases `cmdline_mutex` before returning, so taking
    // it again here is a separate section rather than a recursive acquisition.
    const narrow_ptr = ensureCommandLineA();

    cmdline_mutex.lock();
    defer cmdline_mutex.unlock();
    if (!cmdline_w_initialized) {
        const narrow = trace.c_span(narrow_ptr);

        const kernel32_mem_mod = @import("mem.zig");
        if (cmdline_w_host_addr == 0) {
            const raw = kernel32_mem_mod.raw_alloc(8192) orelse return 0;
            cmdline_w_host_addr = @intFromPtr(raw);
            cmdline_w_guest_addr = @import("../shared.zig").hostToGuest(cmdline_w_host_addr);
        }

        const wbuf = @as([*]u16, @ptrFromInt(cmdline_w_host_addr));
        const copy_len = @min(narrow.len, 4095);
        for (0..copy_len) |i| {
            // Widen through CP1252 (see GetEnvironmentVariableW): a byte in
            // 0x80..0x9F is its code page character, not a C1 control.
            wbuf[i] = @intCast(ansi.byteToCodepoint(narrow[i]));
        }
        wbuf[copy_len] = 0;
        cmdline_w_initialized = true;
    }
    return cmdline_w_guest_addr;
}

/// Implementation status: Partially implemented
pub fn LoadLibraryW(lpFileName_ptr: usize) callconv(w32cc.WINAPI) usize {
    if (lpFileName_ptr == 0) return 0;
    const wstr = trace.c_span_w(lpFileName_ptr);
    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryW (len={d})\n", .{wstr.len});
    // Convert wide to narrow
    var narrow_buf: [1024]u8 = undefined;
    const name = ansi.narrowWide(wstr, &narrow_buf);
    // Delegate to LoadLibraryA
    return LoadLibraryA(@intFromPtr(name.ptr));
}

/// Implementation status: Stub
pub fn stub_OpenProcess(dwDesiredAccess: u32, bInheritHandle: i32, dwProcessId: u32) callconv(w32cc.WINAPI) usize {
    _ = dwDesiredAccess;
    _ = bInheritHandle;
    _ = dwProcessId;
    if (trace.enable_tracing) trace.print("KERNEL32: OpenProcess -> 0 (fail)\n", .{});
    return 0;
}

/// Implementation status: No-op fallback
pub fn stub_SetHandleInformation(hObject: usize, dwMask: u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = hObject;
    _ = dwMask;
    _ = dwFlags;
    return 1;
}

/// Implementation status: Partially implemented
pub fn CreatePipe(hReadPipe: usize, hWritePipe: usize, lpPipeAttributes: usize, nSize: u32) callconv(w32cc.WINAPI) i32 {
    _ = lpPipeAttributes;
    _ = nSize;
    if (trace.enable_tracing) trace.print("KERNEL32: CreatePipe()\n", .{});

    if (hReadPipe == 0 or hWritePipe == 0) {
        @import("error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }

    if (comptime !platform.is_native) {
        // WASM: can't create pipes
        @import("error.zig").SetLastError(50); // ERROR_NOT_SUPPORTED
        return 0;
    }

    const fds = platform.pipe() catch |err| {
        // A failed pipe() must not leave stale last-error behind: the guest
        // reads GetLastError after FALSE, and a recycled code misdirects
        // its recovery (e.g. retrying a parameter error that is really EMFILE).
        log.err("KERNEL32: CreatePipe pipe() failed: {t}", .{err});
        @import("error.zig").SetLastError(8); // ERROR_NOT_ENOUGH_MEMORY
        return 0;
    };
    @as(*u32, @ptrFromInt(hReadPipe)).* = @bitCast(fds[0]);
    @as(*u32, @ptrFromInt(hWritePipe)).* = @bitCast(fds[1]);
    if (trace.enable_tracing) trace.print("KERNEL32: CreatePipe -> read={d}, write={d}\n", .{ fds[0], fds[1] });
    return 1; // TRUE
}

/// GetPriorityClass: returns priority class of a process
/// NORMAL_PRIORITY_CLASS = 0x00000020
/// Implementation status: Stub
pub fn stub_GetPriorityClass(hProcess: usize) callconv(w32cc.WINAPI) u32 {
    _ = hProcess;
    return 0x20; // NORMAL_PRIORITY_CLASS
}

/// --- DxWrapper / MSVC CRT stubs ---
/// Implementation status: Partially implemented
pub fn LoadLibraryExA(lpLibFileName: usize, hFile: usize, dwFlags: u32) callconv(w32cc.WINAPI) usize {
    _ = hFile;
    _ = dwFlags;
    return LoadLibraryA(lpLibFileName);
}

/// Implementation status: Partially implemented
pub fn LoadLibraryExW(lpLibFileName: usize, hFile: usize, dwFlags: u32) callconv(w32cc.WINAPI) usize {
    if (trace.enable_tracing) trace.print("KERNEL32: LoadLibraryExW(hFile={X}, flags=0x{X})\n", .{ hFile, dwFlags });
    // Delegate to LoadLibraryW which handles wide-to-narrow conversion
    return LoadLibraryW(lpLibFileName);
}

/// Implementation status: Partially implemented
pub fn GetModuleHandleExW(dwFlags: u32, lpModuleName: usize, phModule: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleHandleExW(flags=0x{X})\n", .{dwFlags});

    var handle: usize = 0;

    if (lpModuleName == 0) {
        // NULL module name = main exe
        handle = state.main_module_handle;
    } else {
        // Convert wide to narrow and use existing GetModuleHandleA
        var narrow_buf: [1024]u8 = undefined;
        handle = GetModuleHandleA(@intFromPtr(ansi.narrowWide(trace.c_span_w(lpModuleName), &narrow_buf).ptr));
    }

    if (phModule != 0) {
        @as(*u32, @ptrFromInt(phModule)).* = @truncate(handle);
    }
    return if (handle != 0) 1 else 0;
}

/// Implementation status: Partially implemented
pub fn IsDebuggerPresent() callconv(w32cc.WINAPI) i32 {
    return 0; // Not being debugged
}

/// --- Additional process stubs ---
/// Implementation status: Partially implemented
pub fn GetCurrentThread() callconv(w32cc.WINAPI) usize {
    return 0xFFFFFFFE; // Pseudo-handle for current thread
}

/// Implementation status: No-op fallback
pub fn stub_FreeLibrary(hLibModule: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: FreeLibrary({x})\n", .{hLibModule});
    return 1; // TRUE = success (no-op, we don't unload)
}

/// Implementation status: No-op fallback
pub fn stub_SetPriorityClass(hProcess: usize, dwPriorityClass: u32) callconv(w32cc.WINAPI) i32 {
    _ = hProcess;
    _ = dwPriorityClass;
    return 1; // TRUE
}

/// Implementation status: No-op fallback
pub fn stub_SetThreadPriority(hThread: usize, nPriority: i32) callconv(w32cc.WINAPI) i32 {
    _ = hThread;
    _ = nPriority;
    return 1; // TRUE
}

/// Implementation status: No-op fallback
pub fn stub_ResumeThread(hThread: usize) callconv(w32cc.WINAPI) u32 {
    _ = hThread;
    return 1; // Previous suspend count = 1
}

/// Implementation status: Partially implemented (tracked native children)
pub fn stub_TerminateProcess(hProcess: usize, uExitCode: u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: TerminateProcess({x}, {d})\n", .{ hProcess, uExitCode });
    // Kill the tracked child and record its exit code, so the slot becomes
    // evictable. A no-op left a guest that spawns and terminates helpers
    // accumulating live processes until the table filled.
    if (comptime platform.is_native) {
        if (getChildProc(hProcess)) |cp| {
            defer releaseChildProc(cp);
            if (cp.exitCode() == null) {
                if (cp.child) |*child| {
                    if (child.id) |pid| {
                        // Child.kill sends SIGTERM then blocks in waitpid:
                        // a child that ignores SIGTERM hangs this guest
                        // thread forever, holding the slot and the process.
                        // Escalate to SIGKILL (uncatchable) on a short grace
                        // so TerminateProcess always reaps, as on Windows.
                        signalChildGroup(pid, std.os.linux.SIG.TERM);
                        var spins: usize = 0;
                        while (spins < 100) : (spins += 1) {
                            var wait_status: i32 = 0;
                            const wrc = std.os.linux.waitpid(pid, &wait_status, std.os.linux.W.NOHANG);
                            if (std.os.linux.errno(wrc) == .SUCCESS and wrc != 0) {
                                child.id = null;
                                break;
                            }
                            if (std.os.linux.errno(wrc) == .CHILD) {
                                child.id = null;
                                break;
                            }
                            runtime.pauseOrAdvance(1 * std.time.ns_per_ms);
                        }
                        if (child.id != null) {
                            signalChildGroup(pid, std.os.linux.SIG.KILL);
                            // The SIGKILL wait is the reap: a failure here
                            // leaves a zombie and the slot evictable beside a
                            // live process. Report it instead of recording a
                            // clean exit over it.
                            _ = child.wait(runtime.io()) catch |err| {
                                log.err("TerminateProcess({x}): SIGKILLed child {d} could not be reaped: {t}", .{ hProcess, pid, err });
                                return 0;
                            };
                            child.id = null;
                        }
                    }
                }
                cp.setExitCode(uExitCode);
            }
            return 1;
        }
    }
    return 1; // TRUE
}

/// Implementation status: Partially implemented
pub fn GetExitCodeProcess(hProcess: usize, lpExitCode: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExitCode == 0) return 1;

    if (getChildProc(hProcess)) |cp| {
        defer releaseChildProc(cp);
        if (cp.exitCode()) |code| {
            @as(*u32, @ptrFromInt(lpExitCode)).* = code;
        } else {
            @as(*u32, @ptrFromInt(lpExitCode)).* = 259; // STILL_ACTIVE
        }
        return 1;
    }

    @as(*u32, @ptrFromInt(lpExitCode)).* = 0;
    return 1; // TRUE
}

/// Retrieves the termination status of the specified thread.
/// Implementation status: Partially implemented
pub fn GetExitCodeThread(hThread: usize, lpExitCode: usize) callconv(w32cc.WINAPI) i32 {
    if (lpExitCode == 0) {
        @import("error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    if (getThreadInfo(hThread)) |ti| {
        defer releaseThreadInfoRef(ti);
        const code: u32 = if (ti.isRunning()) 259 else ti.exitCode(); // STILL_ACTIVE
        @as(*u32, @ptrFromInt(trace.addr(lpExitCode))).* = code;
        return 1;
    }
    @import("error.zig").SetLastError(6); // ERROR_INVALID_HANDLE
    return 0;
}

/// Implementation status: Stub
pub fn stub_SuspendThread(hThread: usize) callconv(w32cc.WINAPI) u32 {
    _ = hThread;
    return 0; // Previous suspend count = 0
}

// Module / atom / env-string

/// Returns the path of the executable file of the current process.
pub fn GetModuleFileNameA_Full(hModule: usize, lpFilename: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetModuleFileNameA(hModule={x})\n", .{hModule});
    if (lpFilename == 0 or nSize == 0) return 0;
    const buf = @as([*]u8, @ptrFromInt(lpFilename));

    // For the main module (hModule == 0 or matches main_module_handle), return real exe path
    if (hModule == 0 or hModule == state.main_module_handle) {
        const result = GetModuleFileNameA(hModule, lpFilename, nSize);
        if (result > 0) return result;

        // Fallback to exe dir + generic name
        const dir = runtime.main_exe_dir;
        const exe_name = "program.exe";
        const total = dir.len + exe_name.len;
        if (total < nSize) {
            @memcpy(buf[0..dir.len], dir);
            @memcpy(buf[dir.len..total], exe_name);
            buf[total] = 0;
            return @intCast(total);
        }
    }

    // Fallback: try to find module name from registry
    if (state.moduleForInstance(hModule)) |m| {
        const dir = runtime.main_exe_dir;
        const mname = m.name;
        const total = dir.len + mname.len;
        if (total < nSize) {
            @memcpy(buf[0..dir.len], dir);
            @memcpy(buf[dir.len..total], mname);
            buf[total] = 0;
            return @intCast(total);
        }
    }

    // Last resort fallback: use main_exe_dir if available
    if (runtime.main_exe_dir.len > 0) {
        const dir = runtime.main_exe_dir;
        const exe_name = "program.exe";
        const total = dir.len + exe_name.len;
        if (total < nSize) {
            @memcpy(buf[0..dir.len], dir);
            @memcpy(buf[dir.len..total], exe_name);
            buf[total] = 0;
            return @intCast(total);
        }
    }
    const name = "C:\\program.exe";
    const copy_len = @min(name.len, @as(usize, nSize) - 1);
    @memcpy(buf[0..copy_len], name[0..copy_len]);
    buf[copy_len] = 0;
    return @intCast(copy_len);
}

/// Highest atom `GlobalAddAtomA` hands out before it saturates.
const max_global_atom: u16 = 0xFFFE;

/// The global atom table. Win32 returns one atom for a string for the life of
/// the process: a second `GlobalAddAtom` of the same string (a guest retry, a
/// re-entered init) must not mint another, or two callers of the same name no
/// longer compare equal. Case is significant. A name longer than an entry, or
/// one that arrives after the table is full, keeps the atom only for the call
/// that made it rather than aliasing every other long name onto one id.
const GlobalAtom = struct { name: [255]u8, len: u8, atom: u16 };
const max_global_atoms = 256;
var global_atoms: [max_global_atoms]GlobalAtom = undefined;
var global_atom_count: usize = 0;
var next_global_atom: u16 = 0xC000;
/// Guards the table + count: GlobalAddAtom is a check-then-insert on
/// `global_atom_count`, so two guest threads adding distinct names at once
/// both write slot `global_atom_count` and lose one entry (and can hit the
/// same-name lookup twice and mint two atoms for one name).
var global_atom_mutex: runtime.Mutex = .{};

fn addGlobalAtom(label: []const u8, name: []const u8) u16 {
    global_atom_mutex.lock();
    defer global_atom_mutex.unlock();
    for (global_atoms[0..global_atom_count]) |*e| {
        if (e.len == name.len and std.mem.eql(u8, e.name[0..e.len], name)) {
            if (trace.enable_tracing) trace.print("KERNEL32: {s}('{s}') -> 0x{X} (cached)\n", .{ label, name, e.atom });
            return e.atom;
        }
    }
    const atom = @atomicRmw(u16, &next_global_atom, .Add, 1, .monotonic);
    if (atom >= max_global_atom) {
        // Saturate rather than wrap back into the range the guest uses for
        // its own predefined atoms.
        return max_global_atom;
    }
    if (name.len <= global_atoms[0].name.len and global_atom_count < global_atoms.len) {
        const e = &global_atoms[global_atom_count];
        global_atom_count += 1;
        @memcpy(e.name[0..name.len], name);
        e.len = @intCast(name.len);
        e.atom = atom;
    }
    if (trace.enable_tracing) trace.print("KERNEL32: {s}('{s}') -> 0x{X}\n", .{ label, name, atom });
    return atom;
}

/// Adds a character string to the global atom table and returns its atom.
/// Implementation status: Partially implemented (string atoms are remembered;
/// integer atoms and `GlobalDeleteAtom` are not)
pub fn GlobalAddAtomA(lpString: usize) callconv(w32cc.WINAPI) u16 {
    if (lpString == 0) return 0;
    // An integer atom (the MAKEINTATOM form, a value below 0xC000) is already
    // its own id. Only a pointer names a string.
    if (lpString < 0xC000) return @truncate(lpString);
    return addGlobalAtom("GlobalAddAtomA", trace.c_span(lpString));
}

/// Wide twin of `GlobalAddAtomA`. Narrowed to the same CP1252 bytes, so a
/// string added through either entry is the same atom.
/// Implementation status: Partially implemented
pub fn GlobalAddAtomW(lpString: usize) callconv(w32cc.WINAPI) u16 {
    if (lpString == 0) return 0;
    if (lpString < 0xC000) return @truncate(lpString);
    var narrow_buf: [256]u8 = undefined;
    const name = ansi.narrowWide(trace.c_span_w(lpString), &narrow_buf);
    return addGlobalAtom("GlobalAddAtomW", name);
}

/// The guest computer name both twins report: one source of truth, so a
/// guest comparing A and W results sees the same machine.
/// Implementation status: Partially implemented (fixed name, no host lookup)
pub const computer_name = "ZINE";
const ERROR_INSUFFICIENT_BUFFER: u32 = 122;

/// Identifies the local computer. On too-small buffer (or a null/in-size
/// probe) reports the required size in characters incl. NUL via
/// `nSize` and fails, per the Win32 contract.
pub fn GetComputerNameA(lpBuffer: usize, nSize: *u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetComputerNameA\n", .{});
    const required: u32 = computer_name.len + 1;
    if (lpBuffer == 0 or nSize.* < required) {
        nSize.* = required;
        @import("error.zig").SetLastError(ERROR_INSUFFICIENT_BUFFER);
        return 0;
    }
    const buf = @as([*]u8, @ptrFromInt(trace.addr(lpBuffer)));
    @memcpy(buf[0..computer_name.len], computer_name);
    buf[computer_name.len] = 0;
    nSize.* = required;
    return 1;
}

/// Wide twin of `GetComputerNameA`, reporting the same name.
pub fn GetComputerNameW(lpBuffer: usize, nSize: *u32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetComputerNameW\n", .{});
    const required: u32 = computer_name.len + 1;
    if (lpBuffer == 0 or nSize.* < required) {
        nSize.* = required;
        @import("error.zig").SetLastError(ERROR_INSUFFICIENT_BUFFER);
        return 0;
    }
    const buf = @as([*]u16, @ptrFromInt(trace.addr(lpBuffer)));
    for (computer_name, 0..) |c, i| buf[i] = c;
    buf[computer_name.len] = 0;
    nSize.* = required;
    return 1;
}

/// Wide twin of `SetEnvironmentVariableA`: narrows name/value through the
/// A twin's store, so a variable set through either entry reads back
/// through both. A null value deletes.
pub fn SetEnvironmentVariableW(lpName: usize, lpValue: usize) callconv(w32cc.WINAPI) i32 {
    if (lpName == 0) return 0;
    const name_w = trace.c_span_w(lpName);
    if (name_w.len == 0) return 0;
    var name_buf: [512]u8 = undefined;
    const name = ansi.narrowWide(name_w, &name_buf);
    // Copy before the value conversion reuses any shared scratch: narrowWide
    // writes into name_buf, and SetEnvironmentVariableA reads name first.
    var name_copy: [512]u8 = undefined;
    const name_len = @min(name.len, name_copy.len);
    @memcpy(name_copy[0..name_len], name[0..name_len]);
    name_copy[name_len] = 0;
    if (lpValue == 0) {
        return SetEnvironmentVariableA(@intFromPtr(&name_copy), 0);
    }
    var value_buf: [1024]u8 = undefined;
    const value = ansi.narrowWide(trace.c_span_w(lpValue), &value_buf);
    var value_copy: [1024]u8 = undefined;
    const value_len = @min(value.len, value_copy.len);
    @memcpy(value_copy[0..value_len], value[0..value_len]);
    value_copy[value_len] = 0;
    return SetEnvironmentVariableA(@intFromPtr(&name_copy), @intFromPtr(&value_copy));
}

/// Expands every `%NAME%` in `src` through the guest environment (guest
/// overrides, then the inherited block; an unknown name stays literal),
/// appending to `out`. An unterminated `%` stays literal, as does `%%`.
/// Returns false only on allocation failure.
fn expandEnvironmentInto(alloc: std.mem.Allocator, src: []const u8, out: *std.ArrayList(u8)) bool {
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] != '%') {
            // Copy the whole literal run in one append: expanding a path
            // with several %VARS% used to grow the buffer a byte at a time.
            const next = std.mem.indexOfScalarPos(u8, src, i, '%') orelse src.len;
            out.appendSlice(alloc, src[i..next]) catch return false;
            i = next;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, src, i + 1, '%') orelse {
            out.appendSlice(alloc, src[i..]) catch return false;
            return true;
        };
        if (end == i + 1) {
            out.appendSlice(alloc, "%%") catch return false;
            i = end + 1;
            continue;
        }
        const name = src[i + 1 .. end];
        if (getEnvValue(name)) |lookup| {
            defer std.heap.page_allocator.free(lookup.value);
            out.appendSlice(alloc, lookup.value) catch return false;
        } else {
            out.appendSlice(alloc, src[i .. end + 1]) catch return false;
        }
        i = end + 1;
    }
    return true;
}

/// Copies `expanded` (narrow) chars into a guest narrow buffer, returning
/// the required size incl. NUL. Writes only when the buffer holds the
/// whole string plus NUL; a null/short buffer just reports the size.
fn copyExpandedA(expanded: []const u8, lpDst: usize, nSize: u32) u32 {
    if (lpDst != 0 and @as(usize, nSize) > expanded.len) {
        const dst = @as([*]u8, @ptrFromInt(trace.addr(lpDst)));
        @memcpy(dst[0..expanded.len], expanded);
        dst[expanded.len] = 0;
    }
    return @intCast(expanded.len + 1);
}

/// ExpandEnvironmentStringsA — expands %VARIABLE% references in a string.
/// The return value is the required size incl. NUL (WIN32: the full
/// expanded length, or 0 with ERROR_INVALID_PARAMETER for a null source).
/// Implementation status: Partially implemented (unknown names stay literal;
/// an allocation failure returns 0)
pub fn ExpandEnvironmentStringsA(lpSrc: usize, lpDst: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    if (lpSrc == 0) {
        @import("error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const src = trace.c_span(lpSrc);
    if (trace.enable_tracing) trace.print("KERNEL32: ExpandEnvironmentStringsA('{s}')\n", .{src});

    var expanded: std.ArrayList(u8) = .empty;
    defer expanded.deinit(std.heap.page_allocator);
    if (!expandEnvironmentInto(std.heap.page_allocator, src, &expanded)) return 0;
    return copyExpandedA(expanded.items, lpDst, nSize);
}

/// Wide twin of `ExpandEnvironmentStringsA`: expands in the narrow store,
/// then widens. The return value is the required size in WCHARs incl. NUL.
pub fn ExpandEnvironmentStringsW(lpSrc: usize, lpDst: usize, nSize: u32) callconv(w32cc.WINAPI) u32 {
    if (lpSrc == 0) {
        @import("error.zig").SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    const src_w = trace.c_span_w(lpSrc);
    var narrow_src: [2048]u8 = undefined;
    const src = ansi.narrowWide(src_w, &narrow_src);
    var expanded: std.ArrayList(u8) = .empty;
    defer expanded.deinit(std.heap.page_allocator);
    if (!expandEnvironmentInto(std.heap.page_allocator, src, &expanded)) return 0;
    // Widen through UTF-8-aware conversion so a CP1252 value byte does not
    // widen as one code unit per byte for values above 0x7F differently
    // from GetEnvironmentVariableW (which widens byte-by-byte): values here
    // reached the store as CP1252 bytes, so decode CP1252 to code points.
    var wide_buf: [2048]u16 = undefined;
    var wide_len: usize = 0;
    for (expanded.items) |b| {
        if (wide_len >= wide_buf.len) break;
        wide_buf[wide_len] = @intCast(ansi.byteToCodepoint(b));
        wide_len += 1;
    }
    const wide = wide_buf[0..wide_len];
    if (lpDst != 0 and @as(usize, nSize) > wide.len) {
        const dst = @as([*]u16, @ptrFromInt(trace.addr(lpDst)));
        @memcpy(dst[0..wide.len], wide);
        dst[wide.len] = 0;
    }
    return @intCast(wide.len + 1);
}

test "GetComputerNameA/W report the same name and size contract" {
    var buf_a: [16]u8 = @splat(0);
    var size_a: u32 = @intCast(buf_a.len);
    try std.testing.expectEqual(@as(i32, 1), GetComputerNameA(@intFromPtr(&buf_a), &size_a));
    try std.testing.expectEqualStrings(computer_name, std.mem.span(@as([*:0]u8, @ptrCast(&buf_a))));
    try std.testing.expectEqual(@as(u32, @intCast(computer_name.len + 1)), size_a);

    var buf_w: [16]u16 = @splat(0);
    var size_w: u32 = @intCast(buf_w.len);
    try std.testing.expectEqual(@as(i32, 1), GetComputerNameW(@intFromPtr(&buf_w), &size_w));
    try std.testing.expectEqual(@as(u32, @intCast(computer_name.len + 1)), size_w);
    for (computer_name, 0..) |c, i| try std.testing.expectEqual(@as(u16, c), buf_w[i]);
    try std.testing.expectEqual(@as(u16, 0), buf_w[computer_name.len]);

    // Too-small and null-buffer probes report the required size and fail.
    var small: u32 = 2;
    try std.testing.expectEqual(@as(i32, 0), GetComputerNameA(@intFromPtr(&buf_a), &small));
    try std.testing.expectEqual(@as(u32, @intCast(computer_name.len + 1)), small);
    try std.testing.expectEqual(@as(i32, 0), GetComputerNameW(0, &small));
    try std.testing.expectEqual(@as(u32, @intCast(computer_name.len + 1)), small);
}

test "ExpandEnvironmentStringsA expands guest vars and keeps unknowns literal" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |entry| {
            if (entry.key.len > 0) std.heap.page_allocator.free(entry.key);
            if (entry.val.len > 0) std.heap.page_allocator.free(entry.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }
    const name: [*:0]const u8 = "ZINE_EXPAND_TEST_VAR";
    const value: [*:0]const u8 = "world";
    _ = SetEnvironmentVariableA(@intFromPtr(name), @intFromPtr(value));

    const src: [*:0]const u8 = "hello %ZINE_EXPAND_TEST_VAR% %NO_SUCH_ZINE_VAR% end%";
    var dst: [128]u8 = @splat(0);
    const required = ExpandEnvironmentStringsA(@intFromPtr(src), @intFromPtr(&dst), @intCast(dst.len));
    const expected = "hello world %NO_SUCH_ZINE_VAR% end%";
    try std.testing.expectEqual(@as(u32, @intCast(expected.len + 1)), required);
    try std.testing.expectEqualStrings(expected, std.mem.span(@as([*:0]u8, @ptrCast(&dst))));

    // Size probe (null dst) reports the same required size without writing.
    try std.testing.expectEqual(required, ExpandEnvironmentStringsA(@intFromPtr(src), 0, 0));
    // Null source fails.
    try std.testing.expectEqual(@as(u32, 0), ExpandEnvironmentStringsA(0, @intFromPtr(&dst), @intCast(dst.len)));
    _ = SetEnvironmentVariableA(@intFromPtr(name), 0);
}

test "ExpandEnvironmentStringsW widens the A expansion" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |entry| {
            if (entry.key.len > 0) std.heap.page_allocator.free(entry.key);
            if (entry.val.len > 0) std.heap.page_allocator.free(entry.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }
    const name: [*:0]const u8 = "ZINE_EXPAND_TEST_VAR";
    const value: [*:0]const u8 = "world";
    _ = SetEnvironmentVariableA(@intFromPtr(name), @intFromPtr(value));

    const src_w = [_]u16{ '%', 'Z', 'I', 'N', 'E', '_', 'E', 'X', 'P', 'A', 'N', 'D', '_', 'T', 'E', 'S', 'T', '_', 'V', 'A', 'R', '%', 0 };
    var dst_w: [64]u16 = @splat(0);
    const required = ExpandEnvironmentStringsW(@intFromPtr(&src_w), @intFromPtr(&dst_w), @intCast(dst_w.len));
    try std.testing.expectEqual(@as(u32, 6), required);
    try std.testing.expectEqual(@as(u16, 'w'), dst_w[0]);
    try std.testing.expectEqual(@as(u16, 0), dst_w[5]);
    _ = SetEnvironmentVariableA(@intFromPtr(name), 0);
}

test "SetEnvironmentVariableW shares the A store" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |entry| {
            if (entry.key.len > 0) std.heap.page_allocator.free(entry.key);
            if (entry.val.len > 0) std.heap.page_allocator.free(entry.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }
    const name_w = [_]u16{ 'Z', 'I', 'N', 'E', '_', 'W', '_', 'S', 'E', 'T', '_', 'V', 'A', 'R', 0 };
    const value_w = [_]u16{ 'v', 'a', 'l', 0 };
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableW(@intFromPtr(&name_w), @intFromPtr(&value_w)));
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("val", envValueForTest("ZINE_W_SET_VAR", &out));
    // Deleting through W deletes through A too.
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableW(@intFromPtr(&name_w), 0));
    try std.testing.expect(getEnvValue("ZINE_W_SET_VAR") == null);
}

// Tests

fn testDummyChild() if (platform.is_native) std.process.Child else void {
    if (comptime platform.is_native) {
        return .{
            .id = null,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
    } else {
        return {};
    }
}

test "caching one proc address twice keeps one entry" {
    const saved_cache = proc_cache;
    const saved_alloc = proc_cache_allocator;
    proc_cache = .empty;
    proc_cache_allocator = null;
    defer {
        var it = proc_cache.valueIterator();
        while (it.next()) |entry| std.heap.page_allocator.free(entry.name);
        proc_cache.deinit(std.heap.page_allocator);
        proc_cache = saved_cache;
        proc_cache_allocator = saved_alloc;
    }

    // Two threads resolving one export both miss the lookup and both reach
    // here: the second insert must not append a duplicate entry.
    cacheProcAddress(std.heap.page_allocator, 0x1000, "Func", 0xAAAA);
    cacheProcAddress(std.heap.page_allocator, 0x1000, "Func", 0xBBBB);
    try std.testing.expectEqual(@as(usize, 1), proc_cache.count());
    try std.testing.expectEqual(@as(usize, 0xAAAA), lookupCachedProcAddress(0x1000, "Func").?);
    // A different name or module is a distinct entry.
    cacheProcAddress(std.heap.page_allocator, 0x1000, "Other", 0xCCCC);
    cacheProcAddress(std.heap.page_allocator, 0x2000, "Func", 0xDDDD);
    try std.testing.expectEqual(@as(usize, 3), proc_cache.count());
}

test "GlobalAddAtom returns one atom per string" {
    const saved_atoms = global_atoms;
    const saved_count = global_atom_count;
    const saved_next = next_global_atom;
    defer {
        global_atoms = saved_atoms;
        global_atom_count = saved_count;
        next_global_atom = saved_next;
    }
    global_atom_count = 0;
    next_global_atom = 0xC000;

    const name: [*:0]const u8 = "ZINE_ATOM";
    const first = GlobalAddAtomA(@intFromPtr(name));
    const again = GlobalAddAtomA(@intFromPtr(name));
    try std.testing.expectEqual(first, again);
    try std.testing.expectEqual(@as(usize, 1), global_atom_count);

    const other: [*:0]const u8 = "ZINE_ATOM_OTHER";
    try std.testing.expect(GlobalAddAtomA(@intFromPtr(other)) != first);

    // Case is significant: a different case is a different atom.
    const upper: [*:0]const u8 = "ZINE_atom";
    try std.testing.expect(GlobalAddAtomA(@intFromPtr(upper)) != first);

    // The wide entry shares the table, so the same text is the same atom.
    const wide = [_]u16{ 'Z', 'I', 'N', 'E', '_', 'A', 'T', 'O', 'M', 0 };
    try std.testing.expectEqual(first, GlobalAddAtomW(@intFromPtr(&wide)));

    // MAKEINTATOM: a value below 0xC000 is the atom itself, stored nowhere.
    try std.testing.expectEqual(@as(u16, 7), GlobalAddAtomA(7));
    try std.testing.expectEqual(@as(usize, 3), global_atom_count);
}

test "child handles derive from the slot, not a marching counter" {
    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));
    const saved_next = next_process_handle;
    defer next_process_handle = saved_next;
    next_process_handle = 0xCA000000;
    const dummy = testDummyChild();
    const h1 = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
    const h2 = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
    try std.testing.expect(h1 != h2);
    try std.testing.expect((h1 & 0xFFFF) != (h2 & 0xFFFF));
    {
        const cp = getChildProc(h1).?;
        defer releaseChildProc(cp);
        cp.setExitCode(0);
    }
    try std.testing.expect(closeChildProcHandle(h1));
    const h3 = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
    try std.testing.expect(h3 != h2);
}

test "thread handles derive from the slot, not a marching counter" {
    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};
    const saved_next = next_thread_handle;
    defer next_thread_handle = saved_next;
    next_thread_handle = 0xA0010000;
    const a = claimThreadInfo() orelse return error.TestUnexpectedResult;
    const ah = a.handle;
    const b = claimThreadInfo() orelse return error.TestUnexpectedResult;
    const bh = b.handle;
    try std.testing.expect(ah != bh);
    try std.testing.expect((ah & 0xFFFF) != (bh & 0xFFFF));
    try std.testing.expectEqual(@as(u32, @truncate(ah & 0xFFFF)), guestThreadId(ah));
    releaseThreadInfo(a);
    const c = claimThreadInfo() orelse return error.TestUnexpectedResult;
    try std.testing.expect(c.handle != bh);
    releaseThreadInfo(b);
    releaseThreadInfo(c);
}

test "child proc table recycles reaped slots" {
    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));

    const dummy = testDummyChild();
    var first_handle: usize = 0;
    for (0..max_child_procs) |i| {
        const h = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
        if (i == 0) first_handle = h;
    }
    // Table full of live children — no free slot.
    try std.testing.expect(allocChildProc(dummy) == null);

    // Once the first child is reaped, its slot is evictable.
    {
        const cp = getChildProc(first_handle).?;
        defer releaseChildProc(cp);
        cp.setExitCode(0);
    }
    try std.testing.expect(allocChildProc(dummy) != null);
}

test "closeChildProcHandle releases live handles and frees reaped slots" {
    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));

    const dummy = testDummyChild();
    const h_live = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
    const h_done = allocChildProc(dummy) orelse return error.TestUnexpectedResult;
    {
        const cp = getChildProc(h_done).?;
        defer releaseChildProc(cp);
        cp.setExitCode(7);
    }

    try std.testing.expect(closeChildProcHandle(h_done));
    try std.testing.expect(getChildProc(h_done) == null);
    // Closing a live child's handle (the terminate-then-close shape)
    // releases it to callers while the slot survives the close so the
    // reaper can still collect the child: it becomes evictable the moment
    // its exit is recorded, not before (evicting a running child would
    // orphan it unreaped).
    try std.testing.expect(closeChildProcHandle(h_live));
    try std.testing.expect(getChildProc(h_live) == null);
    for (&child_procs) |*cp| {
        if (cp.handle == h_live) cp.setExitCode(0);
    }
    const dummy2 = testDummyChild();
    try std.testing.expect(allocChildProc(dummy2) != null);
}

test "guest process and thread ids do not depend on the host" {
    // The host pid and pthread ids change on every run; the ids the guest
    // reads must not, or a replay of the same seed produces other bytes.
    try std.testing.expectEqual(platform.guest_process_id, GetCurrentProcessId());
    try std.testing.expectEqual(main_thread_id, GetCurrentThreadId());

    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};

    // A claimed slot reports the id CreateThread wrote through lpThreadId,
    // not the host thread id that happens to be running it.
    var owned_id: u32 = 0;
    const ti = claimThreadInfoForTest(0xA0010001).?;
    ti.setHostThreadId(std.Thread.getCurrentId());
    owned_id = GetCurrentThreadId();
    try std.testing.expectEqual(@as(u32, 0x0001), owned_id);
}

test "thread registry recycles finished slots" {
    // No outer lock: claimThreadInfo() takes thread_registry_mutex itself and
    // the mutex is a non-reentrant spinlock — locking first would deadlock.
    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};
    for (&thread_registry, 0..) |*ti, i| {
        ti.handle = 0xA0010000 + i;
        ti.setRunning(false);
    }

    // Every slot holds a finished thread — allocation must recycle, not fail.
    // Pin the recycled slot's identity and stamped state: merely non-null
    // would also pass if claimThreadInfo handed back a stale slot without
    // stamping the new handle/running flag, leaving the guest thread
    // unreachable by handle and its slot immediately re-recyclable.
    const claimed = claimThreadInfoForTest(0xA0010100) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0xA0010100), claimed.handle);
    try std.testing.expect(claimed.isRunning());
    try std.testing.expectEqual(@as(u32, 0), claimed.exitCode());
    // The old handle that owned slot 0 is gone; the new one resolves.
    try std.testing.expectEqual(claimed, getThreadInfo(0xA0010100).?);
}

test "concurrent claims never hand the same slot to two threads" {
    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};

    const workers = 8;
    const Context = struct {
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        slots: [workers]?*ThreadInfo = @as([workers]?*ThreadInfo, @splat(null)),

        fn run(ctx: *@This(), worker: usize) void {
            while (!ctx.start.load(.acquire)) std.atomic.spinLoopHint();
            ctx.slots[worker] = claimThreadInfoForTest(0xA0020000 + worker);
        }
    };
    var ctx: Context = .{};
    var threads: [workers]std.Thread = undefined;
    var spawned: usize = 0;
    {
        defer {
            ctx.start.store(true, .release);
            for (threads[0..spawned]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, worker| {
            thread.* = try std.Thread.spawn(.{}, Context.run, .{ &ctx, worker });
            spawned += 1;
        }
    }

    for (ctx.slots, 0..) |slot, worker| {
        const ti = slot orelse return error.TestUnexpectedResult;
        // Claiming and publishing in separate steps let two workers scan for
        // handle == 0 and both walk away with the same entry.
        try std.testing.expectEqual(@as(usize, 0xA0020000 + worker), ti.handle);
        for (ctx.slots[0..worker]) |other| try std.testing.expect(other != slot);
    }
    for (ctx.slots) |slot| releaseThreadInfo(slot.?);
}

test "reapExitedChildren records exit codes of finished children" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;

    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));

    const fork_rc = std.os.linux.fork();
    const pid_signed: isize = @bitCast(fork_rc);
    if (pid_signed < 0) return error.SkipZigTest;
    if (pid_signed == 0) {
        // Child: exit immediately with a known code (raw exit, no atexit).
        std.os.linux.exit(7);
    }

    child_procs[0] = .{
        .handle = 0xCA000001,
        .child = .{
            .id = @intCast(pid_signed),
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        },
        .exit_code = std.atomic.Value(u32).init(child_still_running),
    };

    // The child may need a moment to terminate; reapExitedChildren only
    // collects children that have already exited.
    var spins: usize = 0;
    while (spins < 1000 and child_procs[0].exitCode() == null) : (spins += 1) {
        reapExitedChildren();
        if (child_procs[0].exitCode() == null) platform.sleep(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(child_procs[0].exitCode() != null);
    try std.testing.expectEqual(@as(u32, 7), child_procs[0].exitCode().?);

    // A reaped entry is evictable again.
    try std.testing.expect(allocChildProc(testDummyChild()) != null);
}

test "TerminateProcess kills a child that ignores SIGTERM" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;

    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));

    // Handshake pipe: the child writes one byte once its SIGTERM handler
    // is installed. A fixed sleep instead raced the child's startup — on a
    // loaded host SIGTERM arrived before the handler existed, killed the
    // child directly, and the SIGKILL escalation this test exists to cover
    // never ran while the test still passed.
    var pipe_fds: [2]i32 = undefined;
    if (std.os.linux.pipe(&pipe_fds) != 0) return error.SkipZigTest;

    const fork_rc = std.os.linux.fork();
    const pid_signed: isize = @bitCast(fork_rc);
    if (pid_signed < 0) {
        _ = std.os.linux.close(pipe_fds[0]);
        _ = std.os.linux.close(pipe_fds[1]);
        return error.SkipZigTest;
    }
    if (pid_signed == 0) {
        // Child: ignore SIGTERM, report ready, then sleep until killed.
        // TerminateProcess must escalate to SIGKILL or its blocking wait
        // never returns.
        _ = std.os.linux.close(pipe_fds[0]);
        // The handler records that SIGTERM arrived (and was caught):
        // without this byte the parent cannot tell a child that ignored
        // SIGTERM and forced the SIGKILL escalation from one that was
        // simply killed by the first signal before its handler existed.
        const ign = struct {
            var term_fd: i32 = -1;
            fn handler(_: std.os.linux.SIG) callconv(.c) void {
                const seen = [_]u8{'t'};
                _ = std.os.linux.write(term_fd, &seen, 1);
            }
        };
        ign.term_fd = pipe_fds[1];
        var act = std.posix.Sigaction{
            .handler = .{ .handler = ign.handler },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESTART,
        };
        var old_act: std.posix.Sigaction = undefined;
        const sa_rc = std.os.linux.sigaction(std.os.linux.SIG.TERM, &act, &old_act);
        if (std.os.linux.errno(sa_rc) != .SUCCESS) {
            const tag = [_]u8{'E'};
            _ = std.os.linux.write(pipe_fds[1], &tag, 1);
            std.os.linux.exit(98);
        }
        // The test runner thread may inherit SIGTERM blocked; a forked
        // child that never unblocks it dies by SIGTERM with the handler
        // installed yet never runs it, which made this test
        // intermittently miss its own 't' byte.
        var term_set = std.posix.sigemptyset();
        std.posix.sigaddset(&term_set, std.posix.SIG.TERM);
        std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &term_set, null);
        const ready = [_]u8{'r'};
        if (std.os.linux.write(pipe_fds[1], &ready, 1) != 1) std.os.linux.exit(99);
        // Write end stays open: the SIGTERM handler above writes its
        // 't' byte through it for the parent's escalation check.
        while (true) platform.sleep(10 * std.time.ns_per_ms);
    }
    const pid: i32 = @intCast(pid_signed);
    // Parent holds only the read end, so a child that dies before
    // reporting ready shows up as EOF instead of a blocked read.
    _ = std.os.linux.close(pipe_fds[1]);
    defer _ = std.os.linux.close(pipe_fds[0]);
    defer {
        // Cleanup if the assertion failed before the kill landed.
        _ = std.os.linux.kill(pid, std.os.linux.SIG.KILL);
        var st: i32 = 0;
        _ = std.os.linux.waitpid(@intCast(pid), &st, 0);
    }

    child_procs[0] = .{
        .handle = 0xCA000002,
        .child = .{
            .id = pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        },
        .exit_code = std.atomic.Value(u32).init(child_still_running),
    };

    // Block until the handler is in place; EOF/short read fails the test
    // rather than letting TerminateProcess take the untested easy path.
    var ready_buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), std.posix.read(pipe_fds[0], &ready_buf) catch 0);
    try std.testing.expectEqual(@as(u8, 'r'), ready_buf[0]);
    try std.testing.expectEqual(@as(i32, 1), stub_TerminateProcess(0xCA000002, 42));
    try std.testing.expectEqual(@as(?u32, 42), child_procs[0].exitCode());

    // The child must be gone (reaped), not merely signalled: waitpid from
    // here fails with ECHILD because TerminateProcess already collected it.
    var wait_status: i32 = 0;
    const wrc = std.os.linux.waitpid(@intCast(pid), &wait_status, std.os.linux.W.NOHANG);
    try std.testing.expectEqual(std.os.linux.E.CHILD, std.os.linux.errno(wrc));

    // SIGTERM reached the installed handler (its 't' byte) and the child
    // still had to be SIGKILLed — a direct SIGTERM death writes nothing
    // here, so this fails if the escalation path is deleted.
    const nonblock = @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    _ = std.os.linux.fcntl(pipe_fds[0], std.os.linux.F.SETFL, nonblock);
    var term_buf: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), std.posix.read(pipe_fds[0], &term_buf) catch 0);
    try std.testing.expectEqual(@as(u8, 't'), term_buf[0]);
}

test "reapAllChildrenOnExit kills and reaps still-running children" {
    if (comptime !platform.is_native) return error.SkipZigTest;
    if (comptime @import("builtin").target.os.tag != .linux) return error.SkipZigTest;

    const saved_procs = child_procs;
    defer child_procs = saved_procs;
    child_procs = @as([max_child_procs]ChildProc, @splat(.{}));

    const fork_rc = std.os.linux.fork();
    const pid_signed: isize = @bitCast(fork_rc);
    if (pid_signed < 0) return error.SkipZigTest;
    if (pid_signed == 0) {
        while (true) platform.sleep(10 * std.time.ns_per_ms);
    }
    const pid: i32 = @intCast(pid_signed);
    defer {
        _ = std.os.linux.kill(pid, std.os.linux.SIG.KILL);
        var st: i32 = 0;
        _ = std.os.linux.waitpid(@intCast(pid), &st, 0);
    }
    child_procs[0] = .{
        .handle = 0xCA000003,
        .child = .{
            .id = pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        },
        .exit_code = std.atomic.Value(u32).init(child_still_running),
    };
    reapAllChildrenOnExit();
    try std.testing.expect(child_procs[0].child.?.id == null);
    var wait_status: i32 = 0;
    const wrc = std.os.linux.waitpid(@intCast(pid), &wait_status, std.os.linux.W.NOHANG);
    try std.testing.expectEqual(std.os.linux.E.CHILD, std.os.linux.errno(wrc));
}

test "closeThreadHandle releases finished entries and closes running ones" {
    // No outer lock: closeThreadHandle()/claimThreadInfo() lock internally.
    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};

    const done = claimThreadInfoForTest(0xA0010042) orelse return error.TestUnexpectedResult;
    done.setRunning(false);

    const live = claimThreadInfoForTest(0xA0010043) orelse return error.TestUnexpectedResult;
    live.thread = if (platform.is_native) null else {};

    try std.testing.expect(closeThreadHandle(0xA0010042));
    try std.testing.expect(getThreadInfo(0xA0010042) == null);

    try std.testing.expect(closeThreadHandle(0xA0010043));
    // A running (detached) thread keeps its slot until it finishes, but the
    // closed handle no longer resolves to it, and the slot is recyclable
    // once cleared — one pinned entry per closed-while-running thread
    // would exhaust the registry.
    try std.testing.expect(getThreadInfo(0xA0010043) == null);
    try std.testing.expect(live.handle_closed);
    live.setRunning(false);
    try std.testing.expect(claimThreadInfoForTest(0xA0010044) != null);
}

test "GetProcAddress returns a stable cached address per module+name" {
    const saved_env = state.global_env;
    defer state.global_env = saved_env;

    const alloc = std.heap.page_allocator;
    var environment = env.Environment.init(alloc);
    defer {
        // Cache entries own their (page_allocator) name copies.
        resetProcCache();
        environment.deinit();
    }
    try environment.addBuiltinExport("TESTDLL.dll", "FakeApi", 0x00F00D00);
    state.global_env = &environment;

    const hmod = environment.getBuiltinHandle("TESTDLL.dll") orelse return error.TestUnexpectedResult;
    const name_z: [*:0]const u8 = "FakeApi";

    const first = GetProcAddress(hmod, @intFromPtr(name_z));
    try std.testing.expect(first != 0);
    // Second lookup must return the SAME address (Win32 semantics), not
    // allocate another thunk.
    const second = GetProcAddress(hmod, @intFromPtr(name_z));
    try std.testing.expectEqual(first, second);

    // A miss is not cached and must not disturb cached entries.
    const missing = GetProcAddress(hmod, @intFromPtr(@as([*:0]const u8, "NoSuchApi")));
    try std.testing.expectEqual(@as(usize, 0), missing);
    const third = GetProcAddress(hmod, @intFromPtr(name_z));
    try std.testing.expectEqual(first, third);
}

test "resetProcCache drops entries so no address outlives its guest memory" {
    const saved_env = state.global_env;
    defer state.global_env = saved_env;

    const alloc = std.heap.page_allocator;
    var environment = env.Environment.init(alloc);
    defer {
        resetProcCache();
        environment.deinit();
    }
    try environment.addBuiltinExport("TESTDLL.dll", "FakeApi", 0x00F00D00);
    state.global_env = &environment;

    const hmod = environment.getBuiltinHandle("TESTDLL.dll") orelse return error.TestUnexpectedResult;
    const name_z: [*:0]const u8 = "FakeApi";

    const first = GetProcAddress(hmod, @intFromPtr(name_z));
    try std.testing.expect(first != 0);

    resetProcCache();
    try std.testing.expectEqual(@as(usize, 0), lookupCachedProcAddress(hmod, "FakeApi") orelse 0);

    // The export resolves again, and the fresh address is what is cached.
    const after_reset = GetProcAddress(hmod, @intFromPtr(name_z));
    try std.testing.expect(after_reset != 0);
    try std.testing.expectEqual(after_reset, lookupCachedProcAddress(hmod, "FakeApi").?);
}

test "SetEnvironmentVariableA NULL value deletes and shadows inherited vars" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |v| {
            if (!v.deleted) {
                std.heap.page_allocator.free(v.key);
                std.heap.page_allocator.free(v.val);
            } else if (v.key.len > 0) {
                std.heap.page_allocator.free(v.key);
            }
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }

    var name_buf: [8]u8 = undefined;
    @memcpy(name_buf[0..4], "PATH");
    name_buf[4] = 0;
    var val_buf: [16]u8 = undefined;
    @memcpy(val_buf[0..7], "newdir/");
    val_buf[7] = 0;

    // Set an override (different case than a typical inherited "PATH").
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), @intFromPtr(&val_buf)));
    var out_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("newdir/", envValueForTest("path", &out_buf));

    // Delete via lpValue == NULL (Win32 contract).
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), 0));
    try std.testing.expect(getEnvValue("PATH") == null);
}

test "GetExitCodeThread reports running, finished, and invalid handles" {
    const saved_registry = thread_registry;
    defer thread_registry = saved_registry;
    for (&thread_registry) |*ti| ti.* = .{};
    const ti = claimThreadInfoForTest(0xA0010777) orelse return error.TestUnexpectedResult;
    ti.setExitCode(42);
    var code: u32 = 0;
    try std.testing.expectEqual(@as(i32, 1), GetExitCodeThread(0xA0010777, @intFromPtr(&code)));
    try std.testing.expectEqual(@as(u32, 259), code);
    ti.setRunning(false);
    code = 0;
    try std.testing.expectEqual(@as(i32, 1), GetExitCodeThread(0xA0010777, @intFromPtr(&code)));
    try std.testing.expectEqual(@as(u32, 42), code);
    try std.testing.expectEqual(@as(i32, 0), GetExitCodeThread(0xDEADBEEF, @intFromPtr(&code)));
    try std.testing.expectEqual(@as(i32, 0), GetExitCodeThread(0xA0010777, 0));
}

test "deleting an absent environment variable twice keeps one tombstone" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |v| {
            if (v.key.len > 0) std.heap.page_allocator.free(v.key);
            if (v.val.len > 0) std.heap.page_allocator.free(v.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }

    var name_buf: [8]u8 = undefined;
    @memcpy(name_buf[0..5], "ZINE2");
    name_buf[5] = 0;

    // A setup step that deletes a variable it never set, retried verbatim,
    // must leave the same state as one delete: one tombstone, not one per
    // attempt. The tombstone still shadows any inherited value.
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), 0));
    const after_one = msvcrt.msvcrt_env_vars.items.len;
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), 0));
    try std.testing.expectEqual(after_one, msvcrt.msvcrt_env_vars.items.len);
    try std.testing.expect(getEnvValue("ZINE2") == null);
    // A different absent name still gets its own tombstone.
    var other_buf: [8]u8 = undefined;
    @memcpy(other_buf[0..5], "OTHER");
    other_buf[5] = 0;
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&other_buf), 0));
    try std.testing.expectEqual(after_one + 1, msvcrt.msvcrt_env_vars.items.len);
}

test "cycling an environment variable reuses its slot" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |v| {
            if (v.key.len > 0) std.heap.page_allocator.free(v.key);
            if (v.val.len > 0) std.heap.page_allocator.free(v.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }

    var name_buf: [8]u8 = undefined;
    @memcpy(name_buf[0..4], "ZINE");
    name_buf[4] = 0;
    var val_buf: [16]u8 = undefined;
    @memcpy(val_buf[0..6], "value1");
    val_buf[6] = 0;
    var out_buf: [32]u8 = undefined;

    // A guest that sets and deletes the same name over and over must not grow
    // the override list by one entry per cycle: a delete empties the entry it
    // used, so the next set has to reclaim it rather than append another.
    for (0..8) |_| {
        try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), @intFromPtr(&val_buf)));
        try std.testing.expectEqual(@as(usize, 1), msvcrt.msvcrt_env_vars.items.len);
        try std.testing.expectEqualStrings("value1", envValueForTest("zine", &out_buf));
        try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), 0));
        try std.testing.expectEqual(@as(usize, 1), msvcrt.msvcrt_env_vars.items.len);
        try std.testing.expect(getEnvValue("ZINE") == null);
    }
}

test "operator ZINE_ settings are not guest environment variables" {
    // Inherited host block carries ZINE_SEED; the guest must not read it.
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    msvcrt.msvcrt_env_vars = .empty;
    const block = [_]?[*:0]const u8{ "ZINE_SEED=99", "OTHER=1", null };
    msvcrt.global_envp = &block;
    defer {
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }
    try std.testing.expect(getEnvValue("ZINE_SEED") == null);
    // getEnvValue returns an owned copy the caller frees; read its value
    // through EnvLookup rather than expecting a bare slice.
    {
        const other = getEnvValue("OTHER").?;
        defer std.heap.page_allocator.free(other.value);
        try std.testing.expectEqualStrings("1", other.value);
    }
}

test "GetEnvironmentVariableW widens CP1252 bytes, not C1 controls" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    msvcrt.msvcrt_env_vars = .empty;
    msvcrt.global_envp = &empty_envp;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |entry| {
            if (entry.key.len > 0) std.heap.page_allocator.free(entry.key);
            if (entry.val.len > 0) std.heap.page_allocator.free(entry.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }
    // 0x80 is the euro sign and 0x93 a left double quote in CP1252; byte
    // widening handed the guest U+0080/U+0093 controls instead.
    var name_buf: [16]u8 = undefined;
    @memcpy(name_buf[0..9], "ZINE_WCP\x00");
    var val_buf: [4]u8 = .{ 0x80, 0x93, 'x', 0 };
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(&name_buf), @intFromPtr(&val_buf)));
    // Set via A under one spelling, read via W under the case-swapped one.
    const name_w = [_]u16{ 'z', 'i', 'n', 'e', '_', 'w', 'c', 'p', 0 };
    var out_w: [8]u16 = @splat(0);
    const len = GetEnvironmentVariableW(@intFromPtr(&name_w), @intFromPtr(&out_w), @intCast(out_w.len));
    try std.testing.expectEqual(@as(u32, 3), len);
    try std.testing.expectEqualSlices(u16, &.{ 0x20AC, 0x201C, 'x', 0 }, out_w[0..4]);

    // The env cache agrees under CP1252 folding: a name cached as
    // "CAF\xE9" (lowercase e-acute byte) must answer for "CAF\xC9".
    const shared = @import("../shared.zig");
    var acc_name: [5]u8 = .{ 'C', 'A', 'F', 0xE9, 0 };
    const cached = shared.cacheEnv(&acc_name, "v").?;
    const upper_name: [5]u8 = .{ 'c', 'a', 'f', 0xC9, 0 };
    try std.testing.expectEqual(@intFromPtr(cached), @intFromPtr(shared.cachedEnv(&upper_name).?));
    // Re-caching same name+value (retry / racing threads) returns same pointer, no second slot.
    const slots_before = shared.saveEnvCacheForTest().len;
    const again = shared.cacheEnv(&upper_name, "v").?;
    try std.testing.expectEqual(@intFromPtr(cached), @intFromPtr(again));
    try std.testing.expectEqual(slots_before, shared.saveEnvCacheForTest().len);
    shared.invalidateEnvCache(&upper_name);
    try std.testing.expect(shared.cachedEnv(&acc_name) == null);
}

test "GetEnvironmentStringsW widens host UTF-8, not bytes" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    const saved_envp = msvcrt.global_envp;
    const saved_init = msvcrt.global_env_initialized;
    msvcrt.msvcrt_env_vars = .empty;
    // Host block is UTF-8: U+00E9 is C3 A9, U+1F600 is F0 9F 98 80.
    const block = [_]?[*:0]const u8{ "CAF\u{00E9}=\u{1F600}", null };
    msvcrt.global_envp = &block;
    msvcrt.global_env_initialized = true;
    defer {
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
        msvcrt.global_env_initialized = saved_init;
    }
    const ptr = GetEnvironmentStringsW().?;
    defer kernel32_mem.raw_free(ptr);
    const buf = @as([*]u16, @ptrCast(@alignCast(ptr)));
    // One unit per byte would give U+00C3 U+00A9 and four broken units
    // for the astral character; UTF-8 widening gives the characters.
    try std.testing.expectEqualSlices(u16, &.{ 'C', 'A', 'F', 0xE9, '=', 0xD83D, 0xDE00, 0, 0 }, buf[0..9]);
}

test "GetModuleFileNameA/W cut a UTF-8 host path on a code point boundary" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_argc = msvcrt.global_argc;
    const saved_argv = msvcrt.global_argv;
    const saved_env = state.global_env;
    defer {
        msvcrt.global_argc = saved_argc;
        msvcrt.global_argv = saved_argv;
        state.global_env = saved_env;
    }
    // Host UTF-8 path: e-acute is C3 A9 at bytes 6..8. A buffer of 8
    // (nSize 8, room 7) byte-cut would hand the guest the lone lead byte
    // C3; the boundary cut ends after "caf".
    var argv: [1]?[*:0]u8 = .{@constCast("C:\\caf\u{00E9}.exe")};
    msvcrt.global_argv = &argv;
    msvcrt.global_argc = 1;
    var environment = env.Environment.init(std.heap.page_allocator);
    defer environment.deinit();
    state.global_env = &environment;

    var buf: [16]u8 = @splat(0xFF);
    try std.testing.expectEqual(@as(u32, 6), GetModuleFileNameA(0, @intFromPtr(&buf), 8));
    try std.testing.expectEqualStrings("C:\\caf", buf[0..6]);
    try std.testing.expectEqual(@as(u8, 0), buf[6]);

    var wbuf: [16]u16 = @splat(0xFFFF);
    try std.testing.expectEqual(@as(u32, 7), GetModuleFileNameW(0, @intFromPtr(&wbuf), 8));
    try std.testing.expectEqualSlices(u16, &.{ 'C', ':', '\\', 'c', 'a', 'f', 0xE9, 0 }, wbuf[0..8]);
}

test "environment override table is bounded" {
    const msvcrt = @import("../msvcrt/state.zig");
    const saved_vars = msvcrt.msvcrt_env_vars;
    var empty_envp: [1]?[*:0]const u8 = .{null};
    const saved_envp = msvcrt.global_envp;
    msvcrt.global_envp = &empty_envp;
    msvcrt.msvcrt_env_vars = .empty;
    defer {
        for (msvcrt.msvcrt_env_vars.items) |entry| {
            if (entry.key.len > 0) std.heap.page_allocator.free(entry.key);
            if (entry.val.len > 0) std.heap.page_allocator.free(entry.val);
        }
        msvcrt.msvcrt_env_vars.deinit(std.heap.page_allocator);
        msvcrt.msvcrt_env_vars = saved_vars;
        msvcrt.global_envp = saved_envp;
    }

    var name_buf: [16]u8 = undefined;
    var val_buf: [8]u8 = undefined;
    @memcpy(val_buf[0..2], "v1");
    val_buf[2] = 0;
    for (0..msvcrt.max_env_vars) |i| {
        const name = std.mem.printSentinel(&name_buf, "Z{d}", .{i}, 0) catch unreachable;
        try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(name.ptr), @intFromPtr(&val_buf)));
    }
    try std.testing.expectEqual(@as(usize, msvcrt.max_env_vars), msvcrt.msvcrt_env_vars.items.len);

    const overflow = std.mem.printSentinel(&name_buf, "Z{d}", .{msvcrt.max_env_vars}, 0) catch unreachable;
    try std.testing.expectEqual(@as(i32, 0), SetEnvironmentVariableA(@intFromPtr(overflow.ptr), @intFromPtr(&val_buf)));
    try std.testing.expectEqual(@as(usize, msvcrt.max_env_vars), msvcrt.msvcrt_env_vars.items.len);

    const first = std.mem.printSentinel(&name_buf, "Z0", .{}, 0) catch unreachable;
    try std.testing.expectEqual(@as(i32, 1), SetEnvironmentVariableA(@intFromPtr(first.ptr), @intFromPtr(&val_buf)));
}
