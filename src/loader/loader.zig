//! PE loader and import resolver.
//!
//! This module handles loading PE files into guest memory, mapping sections,
//! resolving DLL imports, and setting up thunks for Win32 API calls. It also
//! manages the thunk code region used on WASM to bridge guest and host, plus
//! image placement helpers (reverse relocation, BSS zero-fill, .rsrc
//! protection) shared by both entry points.

const std = @import("std");
const pe = @import("../pe.zig");
const Module = @import("module.zig").Module;
const Environment = @import("env.zig").Environment;
const DllIndex = @import("registry.zig").DllIndex;
const BuiltinExport = @import("env.zig").BuiltinExport;
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const x86_thunks = @import("../x86/thunks.zig");
const x86_memory = @import("../x86/memory.zig");
const w32cc = @import("../calling_convention.zig");
const platform = @import("../platform.zig");

// Thunk code region for WASM

var thunk_memory: ?*x86_memory.GuestMemory = null;
var thunk_write_addr: u32 = 0;
/// Base of the current thunk code area. The area spans
/// `x86_thunks.THUNK_RESERVE_BYTES` from here; `allocThunkCode` refuses
/// to write past it. Saved/restored for the nested-spawn case below.
var thunk_area_base: u32 = 0;

/// Configures the guest memory region and base address for thunk allocation.
/// This memory is used on WASM to store small code snippets that bridge
/// guest x86 calls to host WASM functions.
pub fn setThunkMemory(mem: *x86_memory.GuestMemory, start_addr: u32) void {
    thunk_memory = mem;
    thunk_write_addr = start_addr;
    thunk_area_base = start_addr;
}

/// Save and restore thunk state for nested PE execution (WASM spawn handler).
pub const ThunkState = struct { mem: ?*x86_memory.GuestMemory, addr: u32, base: u32 };

pub fn saveThunkState() ThunkState {
    return .{ .mem = thunk_memory, .addr = thunk_write_addr, .base = thunk_area_base };
}

pub fn restoreThunkState(state: ThunkState) void {
    thunk_memory = state.mem;
    thunk_write_addr = state.addr;
    thunk_area_base = state.base;
}

/// Allocates and writes a thunk stub in guest memory at the current write address.
/// Returns the guest address of the written thunk and advances the write address.
///
/// This is used on WASM to generate the actual machine code (INT 0xFE + ID)
/// that the interpreter will trap on to call the host function.
fn allocThunkCode(mem: *x86_memory.GuestMemory, thunk_id: u32) u32 {
    const addr = thunk_write_addr;
    // The reserved thunk area holds exactly one slot per table entry
    // (x86_thunks.THUNK_RESERVE_BYTES). Writing past it would overwrite
    // the guest heap that follows; `registerThunk` fails only on the
    // (MAX_THUNKS+1)th entry, after this write, so the bound belongs
    // here: refuse to write outside the area and hand back a dead
    // address the guest faults on, loudly, under trace.
    const limit = @as(u64, addr) + x86_thunks.THUNK_CODE_BYTES;
    const area_end = @as(u64, thunk_area_base) + x86_thunks.THUNK_RESERVE_BYTES;
    if (limit > area_end) {
        log.err("loader: thunk code area exhausted at 0x{X} (capacity {d} entries)", .{ addr, x86_thunks.MAX_THUNKS });
        return 0;
    }
    thunk_write_addr = x86_thunks.writeThunkCode(mem, addr, thunk_id);
    return addr;
}

/// Copy a loaded PE DLL into GuestMemory so the x86 interpreter can execute
/// its code. Updates the module's image_base and mapped_memory to point at the
/// guest copy. Applies relocations for the new base address.
/// Called on WASM when resolveImports encounters a real PE dependency.
pub fn copyModuleToGuest(mod: *Module) void {
    log.info("copyModuleToGuest: {s}, guest_memory={?}, heap_start={d}", .{
        mod.name,
        @as(?usize, if (x86_memory.guest_memory) |g| @intFromPtr(g) else null),
        if (x86_memory.guest_memory) |g| g.heap_start else 0,
    });
    const gmem = x86_memory.guest_memory orelse return;

    // Skip if already in guest memory (image_base falls within guest range)
    const guest_end = gmem.base_addr +% @as(u32, @intCast(gmem.base.len));
    if (mod.image_base >= gmem.base_addr and mod.image_base < guest_end) return;

    // A SizeOfImage past 4GB has no 32-bit guest address, so the cast below
    // would trap on a value taken from the file's header. Refuse the copy
    // rather than abort the run over one.
    if (mod.mapped_memory.len > std.math.maxInt(u32)) {
        log.warn("copyModuleToGuest: {s} image of {d} bytes exceeds the 32-bit guest address space", .{ mod.name, mod.mapped_memory.len });
        return;
    }
    const image_size: u32 = @intCast(mod.mapped_memory.len);
    const guest_va = gmem.guestAlloc(image_size);
    if (guest_va == 0) {
        log.warn("copyModuleToGuest: OOM for {s} ({d} bytes)", .{ mod.name, image_size });
        return;
    }
    const offset = guest_va - gmem.base_addr;

    // Copy PE image into guest memory
    @memcpy(gmem.base[offset..][0..image_size], mod.mapped_memory[0..image_size]);

    // Apply relocations: Module.load already relocated the image to
    // mod.image_base (the host mapped address). We need to re-relocate
    // from that base to the guest VA.
    const actual_base: u32 = @truncate(mod.image_base);
    applyReverseRelocations(
        gmem.base[offset..][0..image_size],
        &mod.parser,
        image_size,
        actual_base,
        guest_va,
    );
    zeroFillBss(gmem.base[offset..][0..image_size], mod.parser.sections);

    // Update image_base so getExport() returns guest VAs.
    // Keep mapped_memory pointing at original buffer so parser references
    // remain valid for import resolution of this dependency.
    mod.image_base = guest_va;

    log.info("copyModuleToGuest: {s} at guest 0x{X}-0x{X} ({d} bytes), heap_cursor now 0x{X}", .{ mod.name, guest_va, guest_va + image_size, image_size, gmem.heap_cursor + gmem.base_addr });
}

// Reverse Relocation (WASM only)

/// Apply reverse base relocations to a PE image buffer, skipping IAT slots.
/// Used in WASM mode where the PE is copied into a combined buffer at a
/// different base address than where Module.load mapped it.
pub fn applyReverseRelocations(
    buf: []u8,
    parser: anytype,
    image_size: u32,
    actual_base: u32,
    preferred_base: u32,
) void {
    if (actual_base == preferred_base) return;
    const reverse_delta = preferred_base -% actual_base;
    const opt_header = &parser.getNtHeaders().OptionalHeader;

    // Every RVA below comes from guest data, so each bound is computed in
    // u64: `rva + n` in u32 wraps and lets a huge RVA pass a range check.
    const img_end: u64 = image_size;

    // Collect IAT ranges to skip (resolveImports already wrote correct thunk addresses)
    const import_dir_entry = opt_header.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT];
    var iat_ranges: [32][2]u32 = undefined;
    var iat_range_count: usize = 0;
    if (import_dir_entry.Size > 0) {
        var imp_off: u64 = import_dir_entry.VirtualAddress;
        while (imp_off + 20 <= img_end) {
            const imp_name = @as(*align(1) const u32, @ptrCast(buf[@intCast(imp_off + 12)..].ptr)).*;
            if (imp_name == 0) break;
            const first_thunk_rva = @as(*align(1) const u32, @ptrCast(buf[@intCast(imp_off + 16)..].ptr)).*;
            const orig_thunk_rva_raw = @as(*align(1) const u32, @ptrCast(buf[@intCast(imp_off)..].ptr)).*;
            const ilt_rva: u64 = if (orig_thunk_rva_raw == 0) first_thunk_rva else orig_thunk_rva_raw;
            var count: u32 = 0;
            var entry_off = ilt_rva;
            while (entry_off + 4 <= img_end) {
                const e_val = @as(*align(1) const u32, @ptrCast(buf[@intCast(entry_off)..].ptr)).*;
                if (e_val == 0) break;
                count += 1;
                entry_off += 4;
            }
            if (iat_range_count < iat_ranges.len) {
                // IAT RVAs in buf are in actual_base terms (from Module.load relocation),
                // but .reloc entries use preferred_base terms. Adjust to match.
                // The end of the range is computed in u64 and the range is kept
                // only when it lands inside the image: a thunk table declared
                // near the top of the address space would otherwise wrap
                // `adj_start + count * 4` and produce a range no patch
                // address can match, silently disabling the IAT skip.
                const start: u64 = @as(u64, first_thunk_rva) +% @as(u64, reverse_delta);
                const range_end: u64 = start + @as(u64, count) * 4;
                if (range_end <= img_end) {
                    iat_ranges[iat_range_count] = .{ @intCast(start), @intCast(range_end) };
                    iat_range_count += 1;
                }
            }
            imp_off += 20;
        }
    }

    const reloc_dir = opt_header.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC];
    if (reloc_dir.Size > 0) {
        var reloc_offset = reloc_dir.VirtualAddress;
        // Clamp the reloc table to the buffer; malformed PEs may declare a
        // directory extending past the image.
        const buf_end: u64 = @min(@as(u64, reloc_offset) + reloc_dir.Size, image_size);
        while (@as(u64, reloc_offset) + 8 <= buf_end) {
            const block_va = @as(*align(1) const u32, @ptrCast(buf[reloc_offset..].ptr)).*;
            const block_size = @as(*align(1) const u32, @ptrCast(buf[reloc_offset + 4 ..].ptr)).*;
            if (block_size < 8) break;
            if (@as(u64, reloc_offset) + block_size > image_size) break;
            const entries_count = (block_size - 8) / 2;
            for (0..entries_count) |e| {
                const entry = @as(*align(1) const u16, @ptrCast(buf[reloc_offset + 8 + e * 2 ..].ptr)).*;
                const IMAGE_REL_BASED_HIGHLOW = 3;
                if (entry >> 12 == IMAGE_REL_BASED_HIGHLOW) {
                    // u64 arithmetic: a block VA near the top of the address
                    // space plus its entry offset wraps in u32, which traps
                    // under the safety checks and, in a release build, patches
                    // an address unrelated to the block the entry came from.
                    const patch_addr: u64 = @as(u64, block_va) + (entry & 0x0FFF);
                    if (patch_addr >= img_end) continue;
                    const patch: u32 = @intCast(patch_addr);
                    const in_iat = for (iat_ranges[0..iat_range_count]) |range| {
                        if (patch >= range[0] and patch < range[1]) break true;
                    } else false;
                    if (in_iat) continue;
                    if (patch_addr + 4 <= img_end) {
                        const ptr = @as(*align(1) u32, @ptrCast(buf[patch..].ptr));
                        ptr.* = ptr.* +% reverse_delta;
                    }
                }
            }
            reloc_offset += block_size;
        }
    }
}

// BSS Zero-Fill

/// Zero-fill BSS regions in PE sections (VirtualSize > SizeOfRawData).
pub fn zeroFillBss(buf: []u8, sections: anytype) void {
    for (sections) |sec| {
        const vsize = sec.Misc.VirtualSize;
        if (vsize > sec.SizeOfRawData) {
            // u64 arithmetic: a wrapping section address must not produce a
            // reversed slice.
            const bss_start: u64 = @as(u64, sec.VirtualAddress) + sec.SizeOfRawData;
            const bss_end: u64 = @as(u64, sec.VirtualAddress) + vsize;
            if (bss_end <= buf.len and bss_start <= bss_end) {
                @memset(buf[@intCast(bss_start)..@intCast(bss_end)], 0);
            }
        }
    }
}

// PE Section Write Protection

/// Protect every section the PE header marks non-writable from guest
/// buffer overflows, registering each writable section as a carve-out.
///
/// The space is derived from header facts, not from a section name: a
/// section is protected when `IMAGE_SCN_MEM_WRITE` is clear in its
/// `Characteristics`, and the resource directory range (DataDirectory[2])
/// is protected even though `.rsrc` sections are routinely marked
/// writable. Writable sections other than the resource range stay
/// writable, so CRT startup IAT writes keep working. Sections that lie
/// outside the image or wrap past its end contribute no range rather
/// than a reversed one; when no section range at all registers, the
/// image window stays unprotected (`pe_image_end` keeps its zero
/// sentinel and every write is allowed, the pre-protection baseline).
pub fn protectImageSections(
    sections: anytype,
    resource_rva: u32,
    resource_size: u32,
    memory: *x86_memory.GuestMemory,
    preferred_base: u32,
    image_size: u32,
) void {
    const image_end: u64 = @as(u64, preferred_base) + image_size;
    const resource_start: u64 = @as(u64, preferred_base) + resource_rva;
    const resource_end: u64 = resource_start + resource_size;
    const resource_in_image = resource_size != 0 and resource_start >= preferred_base and resource_start <= image_end and resource_end <= image_end;

    var registered: usize = 0;
    for (sections) |sec| {
        if ((sec.Characteristics & pe.SECTION_MEM_WRITE) == 0) continue;
        // u64 arithmetic throughout: a section whose VirtualAddress or
        // VirtualSize is large enough to wrap makes the end fall below
        // its start, and the ranges built from it then leave the rest of
        // the image writable.
        const start: u64 = @as(u64, preferred_base) + sec.VirtualAddress;
        const end: u64 = start + sec.Misc.VirtualSize;
        if (start < preferred_base or start > image_end or end > image_end or end <= start) continue;
        if (resource_in_image and start < resource_end and resource_start < end) continue;
        if (!memory.addWritableSection(@intCast(start), @intCast(end))) {
            // Dropping a writable section leaves the guest's writes to it
            // silently discarded, which reads as an unrelated misbehaviour
            // much later, so running out is fatal rather than a dropped
            // registration.
            log.fatal("PE write-protection table overflow ({d} entries)", .{x86_memory.MAX_WRITABLE_SECTIONS});
        }
        registered += 1;
    }
    if (registered == 0) return;
    memory.pe_image_end = @intCast(image_end);
}

/// Registers a native export for the interpreter's dispatch and returns the
/// address the guest calls: the ECX shim for a native x86 thiscall export,
/// otherwise the stub itself.
fn registerNativeEntry(exp: BuiltinExport, dll_name: []const u8, func_name: []const u8) usize {
    if (w32cc.isThiscallExport(exp.conv, func_name)) {
        const entry = if (exp.thiscall_entry != 0) exp.thiscall_entry else exp.addr;
        x86_thunks.registerThiscallImport(entry, exp.addr, exp.param_bytes, exp.typed_call);
        return entry;
    }
    x86_thunks.registerNativeImportTyped(exp.addr, dll_name, func_name, exp.param_bytes, exp.typed_call);
    return exp.addr;
}

/// The name a thunk keeps for the life of the process: dispatch compares it
/// and the profiler reports it, while `func_name` may be a stack buffer or
/// guest memory.
fn thunkName(exp: BuiltinExport, func_name: []const u8) []const u8 {
    return if (exp.name.len != 0) exp.name else func_name;
}

/// Registers a WASM thunk for a function export and returns its id. A comptime
/// handler calls the stub with its exact signature (avoids WASM type
/// mismatch); anything else (e.g. _EH_prolog, _ftol) gets a generic thunk
/// dispatching to the host function.
fn registerGuestThunk(exp: BuiltinExport, dll_name: []const u8, func_name: []const u8) u32 {
    const handler = exp.thunk_handler orelse
        return x86_thunks.registerNativeThunk(thunkName(exp, func_name), exp.addr, exp.param_bytes, w32cc.registeredConvention(exp.conv, dll_name, func_name));
    return x86_thunks.registerThunk(.{
        .name = thunkName(exp, func_name),
        .param_count = null, // handler manages ESP itself
        .handler = handler,
    });
}

/// The address a guest on a native host reads a data export at: its own, or
/// that of a copy when it lies above 4 GiB.
fn nativeDataAddress(exp: BuiltinExport) u32 {
    if (comptime platform.is_x86_64) {
        if (exp.addr > 0xFFFFFFFF and exp.data_size != 0) {
            if (@import("../x86/compat_thunks.zig").allocData(@ptrFromInt(exp.addr), exp.data_size)) |addr32| return addr32;
        }
    }
    return @truncate(exp.addr);
}

/// Allocate a guest thunk for a builtin export resolved at runtime (e.g. via
/// GetProcAddress).  Returns the guest VA of the thunk, or 0 on failure. A data
/// export needs no thunk: the result is the address of the data.
/// On native targets this is a no-op and returns the host address unchanged.
pub fn allocThunkForExport(exp: BuiltinExport, dll_name: []const u8, func_name: []const u8) usize {
    if (exp.is_data) return if (comptime platform.uses_guest_memory) exp.addr else nativeDataAddress(exp);
    if (comptime !platform.uses_guest_memory) {
        // Native: register for dispatch and return host addr directly
        const entry = registerNativeEntry(exp, dll_name, func_name);
        if (comptime platform.is_x86_64) {
            // On x86_64 compat mode, allocate an INT 0xFE stub in the low 4GB pool
            const compat_thunks = @import("../x86/compat_thunks.zig");
            const conv = w32cc.registeredConvention(exp.conv, dll_name, func_name);
            const thunk_id = x86_thunks.registerNativeThunkTyped(thunkName(exp, func_name), exp.addr, exp.param_bytes, conv, exp.va_fixed, exp.typed_call);
            if (compat_thunks.allocThunk(thunk_id)) |addr32| {
                return @as(usize, addr32);
            }
        }
        return entry;
    }
    const thunk_id = registerGuestThunk(exp, dll_name, func_name);
    if (thunk_memory) |mem| return allocThunkCode(mem, thunk_id);
    return exp.addr; // fallback
}

/// Patches a single Import Address Table (IAT) slot with the address of a resolved export.
///
/// On WASM targets, this is a complex operation:
/// - If the export is data or guest code, its guest address is written directly.
/// - If the export is a function with a comptime handler, a thunk is allocated that
///   calls that specific handler (avoiding WASM indirect call type mismatches).
/// - Otherwise, a generic native thunk is created to dispatch to the host function.
///
/// On native targets, the address is written directly to the IAT slot, and
/// native imports are registered in the thunk table for host-side dispatch.
fn patchImport(
    first_thunk: *align(1) u32,
    exp: BuiltinExport,
    dll_name: []const u8,
    func_name: []const u8,
) void {
    if (comptime platform.uses_guest_memory) {
        if (exp.is_data or !exp.is_native) {
            // Data export (e.g., _iob, _adjust_fdiv), or guest code in a
            // loaded DLL: the address goes in the IAT as is, without a thunk.
            first_thunk.* = @intCast(exp.addr);
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} at {X} (direct)\n", .{ dll_name, func_name, exp.addr });
            }
        } else {
            const thunk_id = registerGuestThunk(exp, dll_name, func_name);
            if (thunk_memory) |mem| {
                const guest_addr = allocThunkCode(mem, thunk_id);
                first_thunk.* = guest_addr;
                if (trace.enable_tracing) {
                    trace.print("loader: {s} -> {s} at thunk {X} (id={d})\n", .{ dll_name, func_name, guest_addr, thunk_id });
                }
            } else {
                first_thunk.* = @intCast(exp.addr);
                if (trace.enable_tracing) {
                    trace.print("loader: {s} -> {s} at {X} (no thunk mem!)\n", .{ dll_name, func_name, exp.addr });
                }
            }
        }
    } else if (comptime platform.is_x86_64) {
        // On x86_64 compat mode: 64-bit stub addresses don't fit in 32-bit IAT slots.
        // Use compat_thunks to allocate INT 0xFE stubs in the low 4GB pool.
        const compat_thunks = @import("../x86/compat_thunks.zig");
        if (exp.is_data) {
            first_thunk.* = nativeDataAddress(exp);
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} at {X} (data compat)\n", .{ dll_name, func_name, first_thunk.* });
            }
        } else if (exp.is_native) {
            // Function export: register as a native thunk for signal dispatch.
            const conv = w32cc.registeredConvention(exp.conv, dll_name, func_name);
            const thunk_id = x86_thunks.registerNativeThunkTyped(thunkName(exp, func_name), exp.addr, exp.param_bytes, conv, exp.va_fixed, exp.typed_call);
            if (compat_thunks.allocThunk(thunk_id)) |addr32| {
                first_thunk.* = addr32;
            } else {
                log.warn("compat: pool full for {s}::{s}", .{ dll_name, func_name });
                first_thunk.* = 0;
            }
            _ = registerNativeEntry(exp, dll_name, func_name);
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} via compat thunk at {X} (native 0x{X})\n", .{ dll_name, func_name, first_thunk.*, exp.addr });
            }
        } else {
            // Guest PE export — already in low 4GB via MAP_32BIT
            first_thunk.* = @truncate(exp.addr);
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} at {X} (guest compat)\n", .{ dll_name, func_name, exp.addr });
            }
        }
    } else {
        // On native x86: write the address directly.
        first_thunk.* = @intCast(exp.addr);
        if (exp.is_native) {
            // Register for dispatchNativeCall
            first_thunk.* = @intCast(registerNativeEntry(exp, dll_name, func_name));
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} at {X} (native IAT=0x{x})\n", .{ dll_name, func_name, exp.addr, @intFromPtr(first_thunk) });
            }
        } else {
            // Guest export
            if (trace.enable_tracing) {
                trace.print("loader: {s} -> {s} at {X} (guest IAT=0x{x})\n", .{ dll_name, func_name, exp.addr, @intFromPtr(first_thunk) });
            }
        }
    }
}

/// Recursively resolves all imports for a given module, patching its Import
/// Address Table (IAT) with either host stub addresses (on native) or guest
/// thunk addresses (on WASM). Imports that resolve to nothing are registered
/// for diagnostics rather than aborting the load.
pub fn resolveImports(env: *Environment, mod: *Module) !void {
    var index = DllIndex{ .allocator = env.registry.allocator };
    defer index.deinit();
    return resolveImportsIndexed(env, mod, &index);
}

fn resolveImportsIndexed(env: *Environment, mod: *Module, index: *DllIndex) !void {
    if (mod.imports_resolved.load(.acquire)) return;
    // Claim atomically before walking the table: a module importing itself
    // (Zig's kernel32.dll imports KERNEL32.dll) or an import cycle returns
    // here instead of recursing without end, and two guest threads racing
    // LoadLibrary for one DLL cannot both walk the table — the loser sees
    // the claim and returns, treating resolution as in-progress/done.
    if (mod.imports_resolved.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
    errdefer mod.imports_resolved.store(false, .release);

    const opt_header = &mod.parser.getNtHeaders().OptionalHeader;
    const import_dir_entry = opt_header.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT];

    if (import_dir_entry.Size == 0) return;

    var import_desc_offset = import_dir_entry.VirtualAddress;
    while (true) {
        if (@as(u64, import_desc_offset) + @sizeOf(pe.IMAGE_IMPORT_DESCRIPTOR) > mod.mapped_memory.len) {
            log.warn("loader: {s}: import descriptor table out of bounds at RVA 0x{X}, stopping", .{ mod.name, import_desc_offset });
            break;
        }
        const import_desc = @as(*align(1) pe.IMAGE_IMPORT_DESCRIPTOR, @ptrCast(&mod.mapped_memory[import_desc_offset]));
        if (import_desc.Name == 0) break;
        if (import_desc.Name >= mod.mapped_memory.len) {
            log.warn("loader: {s}: import DLL name RVA 0x{X} out of bounds, stopping", .{ mod.name, import_desc.Name });
            break;
        }

        const dll_name = mod.stringAt(import_desc.Name) orelse {
            log.warn("loader: {s}: unterminated import DLL name at RVA 0x{X}, stopping", .{ mod.name, import_desc.Name });
            break;
        };

        if (env.registry.loadModuleIndexed(dll_name, index)) |loaded_mod| {
            log.info("Loaded dependency: {s}", .{loaded_mod.name});

            if (!loaded_mod.imports_resolved.load(.acquire)) {
                resolveImportsIndexed(env, loaded_mod, index) catch |resolve_err| {
                    log.warn("loader: failed to resolve imports for {s}: {} — its exports will be stubs", .{ dll_name, resolve_err });
                };
            }

            // On WASM, copy DLL into GuestMemory AFTER its imports are resolved.
            // This way the guest copy has the final IAT values (thunk addresses).
            if (comptime platform.uses_guest_memory) {
                copyModuleToGuest(loaded_mod);
            }
        } else |err| {
            if (err != error.FileNotFound and err != error.ModuleNotFound) return err;
        }

        const thunk_rva = if (import_desc.OriginalFirstThunk == 0) import_desc.FirstThunk else import_desc.OriginalFirstThunk;

        var thunk_offset: u32 = 0;
        while (true) : (thunk_offset += @sizeOf(u32)) {
            const orig_rva: u64 = @as(u64, thunk_rva) + thunk_offset;
            const iat_rva: u64 = @as(u64, import_desc.FirstThunk) + thunk_offset;
            if (orig_rva + @sizeOf(pe.IMAGE_THUNK_DATA32) > mod.mapped_memory.len or
                iat_rva + @sizeOf(u32) > mod.mapped_memory.len)
            {
                log.warn("loader: {s}: import thunk table for {s} out of bounds at offset {d}, stopping", .{ mod.name, dll_name, thunk_offset });
                break;
            }
            const orig_thunk = @as(*align(1) pe.IMAGE_THUNK_DATA32, @ptrCast(&mod.mapped_memory[@intCast(orig_rva)]));
            const first_thunk = @as(*align(1) u32, @ptrCast(&mod.mapped_memory[@intCast(iat_rva)]));

            if (orig_thunk.u1.AddressOfData == 0) break;

            if (import_desc.FirstThunk + thunk_offset == 0x5A68) {
                if (trace.enable_tracing) trace.print("WATCHPOINT: IAT overwrite detected! dll={s} orig_thunk_u1={x}\n", .{ dll_name, orig_thunk.u1.Ordinal });
            }

            const by_ordinal = (orig_thunk.u1.Ordinal & 0x80000000) != 0;
            const ordinal = orig_thunk.u1.Ordinal & 0xFFFF;
            var ord_name_buf: [32]u8 = undefined;
            const func_name = if (by_ordinal)
                std.mem.print(&ord_name_buf, "ordinal_{d}", .{ordinal}) catch unreachable
            else name: {
                // u64: AddressOfData is a guest u32, so the add wraps at
                // 0xFFFFFFFF and the bounds check would pass.
                const name_rva: u64 = @as(u64, orig_thunk.u1.AddressOfData) + @sizeOf(pe.IMAGE_IMPORT_BY_NAME);
                if (name_rva >= mod.mapped_memory.len) {
                    log.warn("loader: {s}: import name RVA 0x{X} for {s} out of bounds, skipping", .{ mod.name, orig_thunk.u1.AddressOfData, dll_name });
                    first_thunk.* = 0;
                    continue;
                }
                break :name mod.stringAt(@intCast(name_rva)) orelse {
                    log.warn("loader: {s}: unterminated import name RVA 0x{X} for {s}, skipping", .{ mod.name, orig_thunk.u1.AddressOfData, dll_name });
                    first_thunk.* = 0;
                    continue;
                };
            };

            if (env.resolveExport(dll_name, func_name)) |exp| {
                patchImport(first_thunk, exp, dll_name, func_name);
                continue;
            }
            if (env.resolveExport("builtin", "not_implemented")) |ni| {
                var missing = ni;
                if (!by_ordinal) missing.name = func_name;
                patchImport(first_thunk, missing, dll_name, func_name);
            } else {
                first_thunk.* = 0;
            }
            if (by_ordinal) {
                log.warn("Unresolved ordinal import {s} -> {d}", .{ dll_name, ordinal });
            } else {
                log.warn("Unresolved import {s} -> {s}", .{ dll_name, func_name });
            }
            x86_thunks.registerUnresolvedImport(@truncate(mod.image_base + iat_rva), dll_name, func_name);
        }
        import_desc_offset += @sizeOf(pe.IMAGE_IMPORT_DESCRIPTOR);
    }
}

// Tests

const testing = @import("std").testing;

const FakeParser = struct {
    nt: *const pe.IMAGE_NT_HEADERS32,
    pub fn getNtHeaders(self: *const FakeParser) *const pe.IMAGE_NT_HEADERS32 {
        return self.nt;
    }
};

fn makeNtHeaders() pe.IMAGE_NT_HEADERS32 {
    var nt = std.mem.zeroes(pe.IMAGE_NT_HEADERS32);
    nt.OptionalHeader.Magic = 0x10b;
    return nt;
}

test "a thunk keeps the registered name, not the importer's buffer" {
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    try env.addBuiltinExport("names.dll", "ordinal_7", 0x1234);

    var buf = "ordinal_7".*;
    const exp = env.resolveExport("names.dll", &buf).?;
    @memset(&buf, 'x');
    try testing.expectEqualStrings("ordinal_7", thunkName(exp, &buf));
    try testing.expectEqualStrings("guest", thunkName(.{ .addr = 1, .param_bytes = 0, .is_native = false }, "guest"));
}

test "applyReverseRelocations: patches HIGHLOW entries" {
    var nt = comptime makeNtHeaders();
    const parser = FakeParser{ .nt = &nt };

    // Image with one reloc block at RVA 0 patching the u32 at RVA 12.
    var buf = @as([16]u8, @splat(0));
    std.mem.writeInt(u32, buf[0..4], 0, .little); // block VirtualAddress
    std.mem.writeInt(u32, buf[4..8], 10, .little); // block SizeOfBlock (1 entry)
    const entry: u16 = (3 << 12) | 0xC; // HIGHLOW, offset 12 -> patch RVA 12
    std.mem.writeInt(u16, buf[8..10], entry, .little);
    std.mem.writeInt(u32, buf[12..16], 0x0000_0001, .little);

    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0, .Size = 10 };

    applyReverseRelocations(&buf, &parser, buf.len, 0x0001_0000, 0x0002_0000);

    // reverse_delta = preferred - actual = 0x10000
    try testing.expectEqual(@as(u32, 0x0001_0001), std.mem.readInt(u32, buf[12..16], .little));
}

test "applyReverseRelocations: reloc directory beyond image is clamped" {
    var nt = comptime makeNtHeaders();
    const parser = FakeParser{ .nt = &nt };
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0x1000, .Size = 0x100 }; // entirely past image_size

    var buf = @as([64]u8, @splat(0xAB));
    // Must not read out of bounds or panic, and must not patch anything:
    // every byte stays untouched when the directory lies past the image.
    applyReverseRelocations(&buf, &parser, buf.len, 0x0001_0000, 0x0002_0000);
    for (buf) |byte| try testing.expectEqual(@as(u8, 0xAB), byte);
}

test "applyReverseRelocations: out-of-bounds HIGHLOW entry is skipped" {
    var nt = comptime makeNtHeaders();
    const parser = FakeParser{ .nt = &nt };

    // Reloc block claims an entry pointing past the end of the image.
    var buf = @as([16]u8, @splat(0));
    std.mem.writeInt(u32, buf[0..4], 0, .little); // block VirtualAddress
    std.mem.writeInt(u32, buf[4..8], 10, .little); // block SizeOfBlock (1 entry)
    const entry: u16 = (3 << 12) | 0xFC; // patch RVA 252 — far beyond 16 bytes
    std.mem.writeInt(u16, buf[8..10], entry, .little);

    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0, .Size = 10 };

    // The out-of-bounds patch address must be skipped without writing:
    // the image must come back byte-for-byte identical.
    const expected = buf;
    applyReverseRelocations(&buf, &parser, buf.len, 0x0001_0000, 0x0002_0000);
    try testing.expectEqualSlices(u8, &expected, &buf);
}

test "applyReverseRelocations: a block VA that wraps past 32 bits is skipped" {
    var nt = comptime makeNtHeaders();
    const parser = FakeParser{ .nt = &nt };

    // block_va + entry offset exceeds u32. The sum is computed in u64, so the
    // entry is recognized as out of range and dropped rather than wrapping to
    // a small address inside the image and patching bytes the block never
    // named.
    var buf = @as([16]u8, @splat(0));
    std.mem.writeInt(u32, buf[0..4], 0xFFFF_FF00, .little);
    std.mem.writeInt(u32, buf[4..8], 10, .little); // SizeOfBlock (1 entry)
    const entry: u16 = (3 << 12) | 0x200; // 0xFFFF_FF00 + 0x200 wraps
    std.mem.writeInt(u16, buf[8..10], entry, .little);
    std.mem.writeInt(u32, buf[4..8], 0xDEAD_BEEF, .little); // a word in the image

    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0, .Size = 10 };

    const expected = buf;
    applyReverseRelocations(&buf, &parser, buf.len, 0x0001_0000, 0x0002_0000);
    try testing.expectEqualSlices(u8, &expected, &buf);
}

test "applyReverseRelocations: an IAT range that wraps past 32 bits is dropped" {
    const patch_rva = 0x58;
    // The reloc block below patches the u32 at `patch_rva`. The two cases
    // differ only in the import descriptor's FirstThunk, so the patch's fate
    // shows whether the IAT range was recorded.
    //
    // FirstThunk near the top of the address space: adj_start plus the thunk
    // table's length leaves u32, the range is dropped, and the patch is
    // applied on its own terms rather than being matched against a wrapped,
    // empty interval.
    var wrapped = comptime blk: {
        var buf = @as([0x60]u8, @splat(0));
        // Import descriptor at RVA 0x20: Name != 0, FirstThunk = 0xFFFFF000.
        std.mem.writeInt(u32, buf[0x20..0x24], 0, .little); // OriginalFirstThunk
        std.mem.writeInt(u32, buf[0x24..0x28], 0x1, .little); // TimeDateStamp
        std.mem.writeInt(u32, buf[0x28..0x2C], 0, .little); // ForwarderChain
        std.mem.writeInt(u32, buf[0x2C..0x30], 0x1, .little); // Name != 0
        std.mem.writeInt(u32, buf[0x30..0x34], 0xFFFF_F000, .little); // FirstThunk
        writePatch(&buf, patch_rva);
        break :blk buf;
    };
    var nt = comptime makeNtHeaders();
    const parser = FakeParser{ .nt = &nt };
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT] =
        .{ .VirtualAddress = 0x20, .Size = 20 };
    nt.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0x38, .Size = 10 };

    applyReverseRelocations(&wrapped, &parser, wrapped.len, 0x0001_0000, 0x0002_0000);
    // reverse_delta = 0x10000, so the patched word advances by that much.
    try testing.expectEqual(@as(u32, 0x0001_0001), std.mem.readInt(u32, wrapped[patch_rva..][0..4], .little));

    // A FirstThunk inside the image produces a range the patch falls in, and
    // the IAT slot is left for resolveImports rather than relocated again.
    // reverse_delta is 0x10 here, so the adjusted range starts exactly at the
    // patch target.
    var in_image = comptime blk: {
        var buf = @as([0x60]u8, @splat(0));
        std.mem.writeInt(u32, buf[0x20..0x24], 0, .little);
        std.mem.writeInt(u32, buf[0x24..0x28], 0x1, .little);
        std.mem.writeInt(u32, buf[0x28..0x2C], 0, .little);
        std.mem.writeInt(u32, buf[0x2C..0x30], 0x1, .little);
        // FirstThunk names a three-entry thunk table, so the adjusted range is
        // [0x50, 0x5C) and the patch target at 0x58 falls inside it.
        std.mem.writeInt(u32, buf[0x30..0x34], patch_rva - 0x18, .little);
        for (0..3) |i| std.mem.writeInt(u32, buf[patch_rva - 0x18 + i * 4 ..][0..4], 0x20, .little);
        writePatch(&buf, patch_rva);
        break :blk buf;
    };
    var nt_in_image = comptime makeNtHeaders();
    const parser_in_image = FakeParser{ .nt = &nt_in_image };
    nt_in_image.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_IMPORT] =
        .{ .VirtualAddress = 0x20, .Size = 20 };
    nt_in_image.OptionalHeader.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC] =
        .{ .VirtualAddress = 0x38, .Size = 10 };

    const before = std.mem.readInt(u32, in_image[patch_rva..][0..4], .little);
    applyReverseRelocations(&in_image, &parser_in_image, in_image.len, 0x0000_1000, 0x0000_1010);
    try testing.expectEqual(before, std.mem.readInt(u32, in_image[patch_rva..][0..4], .little));
}

/// Lays down a one-entry base-relocation block at RVA 0x38 that patches the
/// u32 at `patch_rva`, holding a word the caller can recognize. The block's
/// own VirtualAddress is 0, so the patch target is the entry's offset alone.
fn writePatch(buf: []u8, comptime patch_rva: usize) void {
    std.mem.writeInt(u32, buf[0x38..0x3C], 0, .little); // block VirtualAddress
    std.mem.writeInt(u32, buf[0x3C..0x40], 10, .little); // SizeOfBlock (1 entry)
    const entry: u16 = (3 << 12) | @as(u16, @intCast(patch_rva));
    std.mem.writeInt(u16, buf[0x38 + 8 ..][0..2], entry, .little);
    std.mem.writeInt(u32, buf[patch_rva..][0..4], 0x0000_0001, .little);
}

test "protectImageSections: a VirtualSize that wraps past 32 bits leaves no writable range" {
    // A writable section whose start + VirtualSize leaves the 32-bit guest
    // address space. The range must not be built from the wrapped end, which
    // would leave the whole image outside the write-protected window.
    var section = std.mem.zeroes(pe.IMAGE_SECTION_HEADER);
    section.Characteristics = pe.SECTION_MEM_WRITE;
    section.Misc.VirtualSize = 0xFFFF_F000;
    section.VirtualAddress = 0x1000;
    var memory = x86_memory.GuestMemory{ .base = &[_]u8{}, .base_addr = 0x0040_0000 };
    protectImageSections(&[_]pe.IMAGE_SECTION_HEADER{section}, 0, 0, &memory, 0x0040_0000, 0x1000);
    try testing.expectEqual(@as(u8, 0), memory.writable_section_count);
    try testing.expectEqual(@as(u32, 0), memory.pe_image_end);

    // A non-writable section registers no carve-out, so the image window
    // stays unprotected: pe_image_end keeps its zero sentinel.
    var ro = std.mem.zeroes(pe.IMAGE_SECTION_HEADER);
    ro.Misc.VirtualSize = 0x200;
    ro.VirtualAddress = 0x1000;
    var ro_memory = x86_memory.GuestMemory{ .base = &[_]u8{}, .base_addr = 0x0040_0000 };
    protectImageSections(&[_]pe.IMAGE_SECTION_HEADER{ro}, 0, 0, &ro_memory, 0x0040_0000, 0x4000);
    try testing.expectEqual(@as(u8, 0), ro_memory.writable_section_count);
    try testing.expectEqual(@as(u32, 0), ro_memory.pe_image_end);

    // The ordinary shape: one writable data section beside the resource
    // range registers exactly that section, and the window is set.
    var sane = std.mem.zeroes(pe.IMAGE_SECTION_HEADER);
    sane.Characteristics = pe.SECTION_MEM_WRITE;
    sane.Misc.VirtualSize = 0x200;
    sane.VirtualAddress = 0x1000;
    var sane_memory = x86_memory.GuestMemory{ .base = &[_]u8{}, .base_addr = 0x0040_0000 };
    protectImageSections(&[_]pe.IMAGE_SECTION_HEADER{sane}, 0, 0, &sane_memory, 0x0040_0000, 0x4000);
    try testing.expectEqual(@as(u8, 1), sane_memory.writable_section_count);
    try testing.expectEqual(@as(u32, 0x0040_4000), sane_memory.pe_image_end);
}

test "allocThunkCode: refuses to write past the reserved thunk area" {
    // One slot per table entry is reserved; a write past the area would
    // land in the guest heap. Exhaust the area and the allocator must
    // hand back the dead address 0 instead of writing there.
    const area: u32 = x86_thunks.THUNK_RESERVE_BYTES;
    var buf: [area + 64]u8 = @splat(0xCC);
    var mem = x86_memory.GuestMemory{ .base = &buf, .base_addr = 0x1000 };
    const saved = saveThunkState();
    defer restoreThunkState(saved);
    setThunkMemory(&mem, 0x1000);
    const slots = area / x86_thunks.THUNK_CODE_BYTES;
    for (0..slots) |i| {
        const a = allocThunkCode(&mem, @intCast(i));
        try testing.expectEqual(@as(u32, 0x1000) + @as(u32, @intCast(i)) * x86_thunks.THUNK_CODE_BYTES, a);
    }
    // Area exhausted: next write is refused (0), heap bytes stay 0xCC.
    try testing.expectEqual(@as(u32, 0), allocThunkCode(&mem, 0));
    try testing.expectEqual(@as(u8, 0xCC), buf[area]);
}

test "saveThunkState round-trips the thunk area base for nested spawns" {
    var buf: [64]u8 = @splat(0);
    var mem = x86_memory.GuestMemory{ .base = &buf, .base_addr = 0x1000 };
    const outer = saveThunkState();
    defer restoreThunkState(outer);
    setThunkMemory(&mem, 0x1000);
    const inner = saveThunkState();
    restoreThunkState(inner);
    try testing.expectEqual(@as(u32, 0x1000), thunk_area_base);
    try testing.expectEqual(@as(u32, 0x1000), thunk_write_addr);
}

/// Runs 32-bit code in compat mode and in the interpreter. `emit` writes the
/// code at the start of the page `check` then reads.
fn runGuestCode(
    env: *Environment,
    comptime emit: fn (env: *Environment, page: []align(4096) u8, base: u32) void,
    comptime check: fn (page: []align(4096) u8, base: u32) anyerror!void,
) !void {
    const compat_thunks = @import("../x86/compat_thunks.zig");
    const signals = [_]std.posix.SIG{ .SEGV, .FPE, .ILL };
    var saved: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &saved) |sig, *act| std.posix.sigaction(sig, null, act);
    platform.installSegfaultHandler();
    defer for (signals, &saved) |sig, *act| std.posix.sigaction(sig, act, null);
    // Always: another test may have reset the thunk table under the pool.
    try compat_thunks.init();

    const page = try platform.mmap(null, 4096, true, -1, 0, false, false);
    defer platform.munmap(page);
    const base: u32 = @intCast(@intFromPtr(page.ptr));
    emit(env, page, base);
    _ = compat_thunks.callCompat32(base, 0, 0, 0);
    try check(page, base);

    @memset(page, 0);
    emit(env, page, base);
    var cpu = @import("../x86/cpu.zig").Cpu{ .memory = .{ .base = page, .base_addr = base, .native_linear = true } };
    page[2048] = 0xF4; // HLT
    cpu.esp = base + 4096 - 256; // dispatch reads 16 dwords whatever the arity
    cpu.push32(base + 2048);
    cpu.eip = base;
    @import("../x86/execute.zig").run(&cpu);
    try check(page, base);
}

/// Writes instruction bytes that end in a 32-bit immediate or address.
fn op(code: *std.Io.Writer, bytes: []const u8, immediate: u32) void {
    code.writeAll(bytes) catch unreachable;
    code.writeInt(u32, immediate, .little) catch unreachable;
}

/// The address GetProcAddress returns for the builtin `name` of msvcrt.dll.
fn testExport(env: *Environment, name: []const u8) u32 {
    const exp = env.builtins.get("msvcrt.dll").?.exports.get(name).?;
    return @intCast(allocThunkForExport(exp, "MSVCRT.dll", name));
}

test "guest calls pass and return 64-bit integers and doubles" {
    if (comptime !platform.is_x86_64 or !platform.is_native) return error.SkipZigTest;
    const Guest = struct {
        const x = 2.5;
        const bias: i64 = -5_000_000_000;

        fn scale(value: f64, by: i32, add: i64) callconv(.c) f64 {
            return value * @as(f64, @floatFromInt(by)) + @as(f64, @floatFromInt(add));
        }
        fn negate(value: i64) callconv(.c) i64 {
            return -value;
        }
        fn emit(env: *Environment, page: []align(4096) u8, base: u32) void {
            const x_bits: u64 = @bitCast(@as(f64, x));
            const bias_bits: u64 = @bitCast(bias);
            var code: std.Io.Writer = .fixed(page);
            // fld1; scale(x, 4, bias); fstp both the result and the 1
            code.writeAll("\xD9\xE8") catch unreachable;
            for ([_]u32{ @truncate(bias_bits >> 32), @truncate(bias_bits), 4, @truncate(x_bits >> 32), @truncate(x_bits) }) |arg| op(&code, "\x68", arg);
            op(&code, "\xB8", testExport(env, "scale"));
            op(&code, "\xFF\xD0\x83\xC4\x14\xDD\x1D", base + 3072);
            op(&code, "\xDD\x1D", base + 3080);
            // negate(bias); store EDX:EAX
            for ([_]u32{ @truncate(bias_bits >> 32), @truncate(bias_bits) }) |arg| op(&code, "\x68", arg);
            op(&code, "\xB8", testExport(env, "negate"));
            op(&code, "\xFF\xD0\x83\xC4\x08\xA3", base + 3088);
            op(&code, "\x89\x15", base + 3092);
            code.writeByte(0xC3) catch unreachable;
        }
        fn check(page: []align(4096) u8, _: u32) !void {
            const doubles: *const [2]f64 = @ptrCast(page[3072..]);
            try testing.expectEqual([2]f64{ -4_999_999_990, 1 }, doubles.*);
            try testing.expectEqual(-bias, std.mem.readInt(i64, page[3088..][0..8], .little));
        }
    };
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    try env.addBuiltinExportComptime("MSVCRT.dll", "scale", Guest.scale);
    try env.addBuiltinExportComptime("MSVCRT.dll", "negate", Guest.negate);
    try runGuestCode(&env, Guest.emit, Guest.check);
}

test "guest calls to register helpers change ESP and the x87 stack" {
    if (comptime !platform.is_x86_64 or !platform.is_native) return error.SkipZigTest;
    const Guest = struct {
        fn emit(env: *Environment, page: []align(4096) u8, base: u32) void {
            @as(*f64, @ptrCast(page[3136..])).* = 4294967297.75;
            var code: std.Io.Writer = .fixed(page);
            // fld1; fld [x]; _ftol; store EDX:EAX; fldz; _ftol; store EAX; fstp the 1
            op(&code, "\xD9\xE8\xDD\x05", base + 3136);
            op(&code, "\xB8", testExport(env, "_ftol"));
            op(&code, "\xFF\xD0\xA3", base + 3072);
            op(&code, "\x89\x15", base + 3076);
            op(&code, "\xD9\xEE\xB8", testExport(env, "_ftol"));
            op(&code, "\xFF\xD0\xA3", base + 3080);
            op(&code, "\xDD\x1D", base + 3088);
            // mov esi, esp; probe EAX bytes; sub esi, esp; store ESI; add esp, esi
            for ([_][]const u8{ "_chkstk", "_alloca_probe" }, 0..) |name, i| {
                op(&code, "\x89\xE6\xB8", 0x2345);
                op(&code, "\xB9", testExport(env, name));
                op(&code, "\xFF\xD1\x29\xE6\x89\x35", base + 3096 + @as(u32, @intCast(i)) * 4);
                code.writeAll("\x01\xF4") catch unreachable;
            }
            // _setjmp3(env, 0); inc [count]; if it returned 0, longjmp(env, 0); store EAX
            op(&code, "\x6A\x00\x68", base + 3200);
            op(&code, "\xB8", testExport(env, "_setjmp3"));
            op(&code, "\xFF\xD0\x83\xC4\x08\xFF\x05", base + 3104);
            op(&code, "\x85\xC0\x75\x0E\x6A\x00\x68", base + 3200);
            op(&code, "\xB8", testExport(env, "longjmp"));
            op(&code, "\xFF\xD0\xA3", base + 3108);
            code.writeByte(0xC3) catch unreachable;
        }
        fn check(page: []align(4096) u8, _: u32) !void {
            const results: *const [10]u32 = @ptrCast(page[3072..]);
            try testing.expectEqual([_]u32{ 1, 1, 0 }, results[0..3].*);
            try testing.expectEqual(1, @as(*const f64, @ptrCast(page[3088..])).*);
            try testing.expectEqual([_]u32{ 0x2345, 0x2345, 2, 1 }, results[6..10].*);
        }
    };
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    for ([_][]const u8{ "_ftol", "_chkstk", "_alloca_probe", "_setjmp3", "longjmp" }) |name| {
        try env.addBuiltinExport("MSVCRT.dll", name, @intFromPtr(&struct {
            fn stub() callconv(.c) u32 {
                return 0;
            }
        }.stub));
    }
    try runGuestCode(&env, Guest.emit, Guest.check);
}

test "GetProcAddress of a data export returns the data, not a code stub" {
    if (comptime platform.uses_guest_memory) return error.SkipZigTest;
    const compat_thunks = @import("../x86/compat_thunks.zig");
    if (comptime platform.is_x86_64) {
        if (compat_thunks.getPoolRange() == null) try compat_thunks.init();
    }
    var value: u32 = 0x11223344;
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    try env.addBuiltinDataExport("MSVCRT.dll", "_acmdln", @intFromPtr(&value), @sizeOf(u32));
    const guest: *align(1) const u32 = @ptrFromInt(testExport(&env, "_acmdln"));
    try testing.expectEqual(value, guest.*);
}

test "guest calls to maths intrinsics replace their x87 operands" {
    if (comptime !platform.is_x86_64 or !platform.is_native) return error.SkipZigTest;
    const Guest = struct {
        fn emit(env: *Environment, page: []align(4096) u8, base: u32) void {
            @as(*[2]f64, @ptrCast(page[3136..])).* = .{ 3, 4 };
            var code: std.Io.Writer = .fixed(page);
            // fld1; fld 3; fld 4; _CIpow; fstp; fld 4; _CIsqrt; fstp; fstp the 1
            op(&code, "\xD9\xE8\xDD\x05", base + 3136);
            op(&code, "\xDD\x05", base + 3144);
            op(&code, "\xB8", testExport(env, "_CIpow"));
            op(&code, "\xFF\xD0\xDD\x1D", base + 3072);
            op(&code, "\xDD\x05", base + 3144);
            op(&code, "\xB8", testExport(env, "_CIsqrt"));
            op(&code, "\xFF\xD0\xDD\x1D", base + 3080);
            op(&code, "\xDD\x1D", base + 3088);
            code.writeByte(0xC3) catch unreachable;
        }
        fn check(page: []align(4096) u8, _: u32) !void {
            try testing.expectEqual([3]f64{ 81, 2, 1 }, @as(*const [3]f64, @ptrCast(page[3072..])).*);
        }
    };
    var env = Environment.init(testing.allocator);
    defer env.deinit();
    try env.addBuiltinExport("MSVCRT.dll", "_CIpow", 1);
    try env.addBuiltinExport("MSVCRT.dll", "_CIsqrt", 1);
    try runGuestCode(&env, Guest.emit, Guest.check);
}
