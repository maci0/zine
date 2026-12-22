//! Win32 PE module representation.
//!
//! This module defines the `Module` struct, which represents a loaded PE
//! executable or DLL in the guest address space, and provides functions for
//! loading, mapping, and resolving exports.

const std = @import("std");
const runtime = @import("../runtime.zig");
const pe = @import("../pe.zig");
const log = @import("../log.zig");
const pe_resources = @import("../pe_resources.zig");
const path_utils = @import("../path_utils.zig");
const builtin = @import("builtin");

/// statx mask for raw fstat (see openFilePortable for why std.Io is avoided
/// in the compat-mode signal dispatch context).
const linux_statx_mask: std.os.linux.STATX = .{
    .TYPE = true,
    .MODE = true,
    .ATIME = true,
    .MTIME = true,
    .CTIME = true,
    .INO = true,
    .SIZE = true,
    .NLINK = true,
    .BLOCKS = true,
};

/// Raw fstat (statx with EMPTY_PATH) on native Linux.
fn fileLengthLinux(file: std.Io.File) !u64 {
    const linux = std.os.linux;
    var stx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, linux_statx_mask, &stx);
    if (@as(isize, @bitCast(rc)) < 0) return error.Unexpected;
    return stx.size;
}

/// PE resource directory constants.
const RESOURCE_DATA_IS_DIRECTORY: u32 = 0x80000000;
const RESOURCE_OFFSET_MASK: u32 = 0x7FFFFFFF;

/// Loader constant capping one PE file read whole into memory before
/// parsing. The read is the first allocation load makes, sized by the
/// file (user/outside-the-build input), so the bound is checked against
/// this constant before alloc — not just against the 32-bit guest
/// address-space limit, which would still allow a multi-gigabyte read
/// staging bytes no valid PE image of this emulator maps. 512 MiB is far
/// above any Win9x-era executable; larger images are refused whole.
pub const max_pe_file_bytes: u64 = 512 * 1024 * 1024;

/// True if `[off, off+size)` lies entirely within the mapped image. Every
/// pointer formed from PE-supplied resource-directory offsets must pass this
/// first: malformed PEs can otherwise form out-of-bounds references into
/// host memory adjacent to the mapping.
fn inImage(image: []const u8, off: u64, size: u64) bool {
    return off + size <= image.len;
}

/// CVTRES under the emulator writes resource type/name entries as string names
/// holding the NUMERIC value in a single wchar (char 0x0006 for type 6), and
/// byte-swaps the resource data RVA. Normalize an entry's NameOrId to its
/// numeric id so lookups match both forms.
fn entryNameValue(image: []const u8, res_dir_rva: u32, name_or_id: u32) ?u32 {
    if (name_or_id & 0x80000000 == 0) return name_or_id;
    const off = @as(u64, res_dir_rva) + (name_or_id & RESOURCE_OFFSET_MASK);
    if (!inImage(image, off, 4)) return null;
    const len = std.mem.readInt(u16, image[@intCast(off)..][0..2], .little);
    if (len != 1) return null;
    return std.mem.readInt(u16, image[@intCast(off + 2)..][0..2], .little);
}

/// CVTRES byte-swaps the 16-bit halves of the resource data RVA (0x9060
/// written as 0x6090). Return a value that actually points into the image.
fn fixDataRva(image: []const u8, rva: u32, size: u32) u32 {
    if (@as(u64, rva) + size <= image.len) return rva;
    const swapped = ((rva & 0xFFFF) << 16) | (rva >> 16);
    if (@as(u64, swapped) + size <= image.len) return swapped;
    return rva;
}

/// Open a file portably — on WASI, resolves absolute paths through preopened dirs.
fn openFilePortable(path: []const u8) !std.Io.File {
    if (comptime builtin.target.os.tag == .linux) {
        // Raw open: std.Io.Dir goes through Io.Threaded (TLS), which faults
        // when invoked from a stub (e.g. LoadLibraryA) running inside the
        // compat-mode SIGSEGV dispatch handler (FS points at the guest TEB).
        var buf: [std.posix.PATH_MAX]u8 = undefined;
        if (path.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        const rc = std.os.linux.open(@ptrCast(&buf), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const fd: isize = @bitCast(rc);
        if (fd < 0) return error.FileNotFound;
        return std.Io.File{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
    }
    if (comptime builtin.target.os.tag == .wasi) {
        if (std.fs.path.isAbsolute(path)) {
            // resolveWasiPath claims only component-boundary matches and
            // picks the longest preopen; a bare prefix test would open
            // "/home/username/file" through a "/home/user" preopen.
            const resolved = path_utils.resolveWasiPath(path) orelse return error.FileNotFound;
            return resolved.dir.openFile(runtime.io(), resolved.rel_path, .{});
        }
        // Relative path: the WASI cwd (fd 3) may not be the actual working
        // dir — zine-host preopens "/" at fd 3, so relative opens against the
        // cwd fail. Try the path against every preopened dir.
        const Opener = struct {
            path: []const u8,
            pub fn tryDir(self: @This(), dir: std.Io.Dir) ?std.Io.File {
                return dir.openFile(runtime.io(), self.path, .{}) catch null;
            }
        };
        return path_utils.tryWasiPreopens(std.Io.File, Opener{ .path = path }) orelse error.FileNotFound;
    }
    return std.Io.Dir.cwd().openFile(runtime.io(), path, .{});
}

/// Represents a loaded Win32 PE module (executable or DLL) in the guest address space.
///
/// A Module encapsulates the raw file data, the mapped memory image, its
/// metadata (parsed PE headers), and state related to its lifecycle in the
/// guest environment (such as whether imports have been resolved).
pub const Module = struct {
    /// The allocator used for this module's metadata.
    allocator: std.mem.Allocator,
    /// The name of the module (e.g., "kernel32.dll").
    name: []const u8,
    /// The path the image was mapped from, as resolved by the registry. The
    /// registry compares it to tell a re-request of the same file apart from a
    /// different file that happens to share the basename.
    path: []const u8,
    /// Raw bytes of the PE file as loaded from disk. Empty once `load` has
    /// copied the image into `mapped_memory`: the file bytes duplicate the
    /// mapping, and `parser` reads headers from the mapping instead, so the
    /// copy is freed at load rather than retained for the module's lifetime.
    /// Only the synthetic test module keeps this populated.
    file_data: []u8 = &.{},
    /// The mapped PE image in guest memory (aligned to 4096).
    mapped_memory: []align(4096) u8,
    /// The actual base address where the image was mapped.
    image_base: usize,
    /// Virtual address of the entry point, if any.
    entry_point: ?usize,
    /// The PE parser instance for this module.
    parser: pe.PEParser,
    /// Whether this module's imports have been resolved. Atomic: two guest
    /// threads racing LoadLibrary for one DLL both reach the check, and a
    /// plain bool let both resolve (double IAT walk) while a third read a
    /// torn claim. Claimed with cmpxchg in `resolveImports`.
    imports_resolved: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Whether this module is attached to the environment. Atomic for the
    /// same reason: the check-then-set in LoadLibraryA let two racing
    /// threads both observe false and both run DllMain(PROCESS_ATTACH).
    attached: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Loads a PE module from the specified path and prepares it for execution.
    pub fn load(allocator: std.mem.Allocator, path: []const u8) !*Module {
        const file = openFilePortable(path) catch |err| {
            log.err("Module.load: failed to open '{s}': {}", .{ path, err });
            return err;
        };
        defer if (comptime builtin.target.os.tag == .linux) {
            _ = std.os.linux.close(file.handle);
        } else {
            file.close(runtime.io());
        };

        const file_size = if (comptime builtin.target.os.tag == .linux)
            try fileLengthLinux(file)
        else
            try file.length(runtime.io());
        // A PE larger than the 32-bit guest address space cannot be mapped
        // (its SizeOfImage is a u32); refusing before the allocation keeps a
        // multi-gigabyte file from becoming a multi-gigabyte read on a host
        // that could size it, and keeps `@intCast` from trapping on one that
        // cannot widen it.
        if (file_size > @min(@as(u64, std.math.maxInt(u32)), max_pe_file_bytes)) {
            log.err("Module.load: '{s}': file size {d} exceeds the {d}-byte loader cap (32-bit guest address space)", .{ path, file_size, max_pe_file_bytes });
            return error.InvalidPELayout;
        }
        // Stage raw file bytes in page_allocator (outside the caller's arena)
        // so freeing after section mapping actually releases the memory; keep
        // `allocator` in unit tests so testing.allocator still tracks every byte.
        const file_alloc = if (builtin.is_test) allocator else std.heap.page_allocator;
        const file_data = try file_alloc.alloc(u8, @intCast(file_size));
        defer file_alloc.free(file_data);

        // A short read leaves the tail of file_data uninitialized, and the PE
        // parser would then read garbage as if it were file content. Report
        // the shortfall with the path and both byte counts instead.
        if (comptime builtin.target.os.tag == .linux) {
            var off: u64 = 0;
            while (off < file_data.len) {
                const rc = std.os.linux.pread(file.handle, file_data.ptr + @as(usize, @intCast(off)), file_data.len - @as(usize, @intCast(off)), @as(i64, @intCast(off)));
                if (std.os.linux.errno(rc) == .INTR) continue;
                const signed: isize = @bitCast(rc);
                if (signed < 0) {
                    log.err("Module.load: read of '{s}' failed at offset {d} of {d}: errno {}", .{ path, off, file_data.len, std.os.linux.errno(rc) });
                    return error.ReadFailed;
                }
                if (signed == 0) {
                    log.err("Module.load: '{s}' ended at {d} of {d} bytes, the PE image is truncated", .{ path, off, file_data.len });
                    return error.ReadFailed;
                }
                off += @intCast(rc);
            }
        } else {
            const got = try file.readPositionalAll(runtime.io(), file_data, 0);
            if (got < file_data.len) {
                log.err("Module.load: '{s}' ended at {d} of {d} bytes, the PE image is truncated", .{ path, got, file_data.len });
                return error.ReadFailed;
            }
        }

        var parser = pe.PEParser.parse(allocator, file_data) catch |err| {
            log.err("Module.load: failed to parse '{s}': {} ({d} bytes)", .{ path, err, file_data.len });
            return err;
        };
        errdefer parser.deinit(allocator);
        const opt_header = &parser.getNtHeaders().OptionalHeader;

        // A zero SizeOfImage reaches mmap/alignment rounding as an empty
        // range and panics the host instead of reporting a bad PE. Refuse
        // it here, where every other layout refusal lives.
        if (opt_header.SizeOfImage == 0) {
            log.err("Module.load: '{s}': SizeOfImage is zero", .{std.fs.path.basename(path)});
            return error.InvalidPELayout;
        }

        const platform = @import("../platform.zig");
        // Map the PE image into executable memory via platform abstraction
        const ptr_hint: ?[*]align(4096) u8 = @ptrFromInt(opt_header.ImageBase);

        const has_relocs = opt_header.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC].Size > 0;

        const mapped_slice = try platform.mmap(
            ptr_hint,
            opt_header.SizeOfImage,
            true,
            -1,
            0,
            false,
            !has_relocs, // Force fixed mapping if no relocations
        );
        errdefer platform.munmap(mapped_slice);

        const actual_base = @intFromPtr(mapped_slice.ptr);
        const delta: isize = @as(isize, @bitCast(actual_base)) -% @as(isize, @intCast(opt_header.ImageBase));
        log.info("Mapped {s} at 0x{X} (preferred: 0x{X}, delta: 0x{X})", .{ std.fs.path.basename(path), actual_base, opt_header.ImageBase, delta });

        // The parser keeps reading headers after the file bytes are freed
        // below, so the copied header region must cover the whole header
        // block (DOS + NT + section table), not only the declared
        // SizeOfHeaders: a PE may declare the latter smaller than the
        // section table the parser already validated.
        const headers_end = parser.nt_headers_offset + @sizeOf(u32) + @sizeOf(pe.IMAGE_FILE_HEADER) +
            @sizeOf(pe.IMAGE_OPTIONAL_HEADER32) + parser.sections.len * @sizeOf(pe.IMAGE_SECTION_HEADER);
        const header_copy_len = @max(@as(usize, opt_header.SizeOfHeaders), headers_end);
        if (header_copy_len > mapped_slice.len or header_copy_len > file_data.len) {
            log.err("Module.load: '{s}': header block {d} exceeds image ({d}) or file size ({d})", .{
                std.fs.path.basename(path), header_copy_len, mapped_slice.len, file_data.len,
            });
            return error.InvalidPELayout;
        }
        @memcpy(mapped_slice[0..header_copy_len], file_data[0..header_copy_len]);

        const sections = parser.sections;
        for (sections) |section| {
            const vsize = section.Misc.VirtualSize;
            if (section.SizeOfRawData > 0) {
                // Malformed PEs may declare section ranges beyond the image or
                // past EOF; skip them instead of panicking or reading out of bounds.
                const sec_end = @as(u64, section.VirtualAddress) + section.SizeOfRawData;
                if (sec_end > mapped_slice.len or section.PointerToRawData > file_data.len) {
                    log.warn("Module.load: '{s}': section '{s}' range out of bounds (VA=0x{X} raw=0x{X} size={d}), skipping", .{
                        std.fs.path.basename(path),
                        std.mem.sliceTo(&section.Name, 0),
                        section.VirtualAddress,
                        section.PointerToRawData,
                        section.SizeOfRawData,
                    });
                    continue;
                }
                const copy_size = @min(section.SizeOfRawData, file_data.len - section.PointerToRawData);
                const dest = mapped_slice[section.VirtualAddress .. section.VirtualAddress + section.SizeOfRawData];
                const src = file_data[section.PointerToRawData .. section.PointerToRawData + copy_size];

                @memcpy(dest[0..copy_size], src);

                if (copy_size < dest.len) {
                    @memset(dest[copy_size..], 0);
                }
            }
            // Zero-fill BSS tail: when VirtualSize > SizeOfRawData, the region
            // beyond the raw data is uninitialized data that must be zeroed.
            // On native Linux, mmap returns zero-filled pages so this happens
            // implicitly. On WASM, the allocator fills with 0xAA in debug mode.
            if (vsize > section.SizeOfRawData) {
                // u64 arithmetic: a section whose VirtualAddress + VirtualSize
                // wraps a u32 would otherwise produce a reversed slice.
                const bss_start: u64 = @as(u64, section.VirtualAddress) + section.SizeOfRawData;
                const bss_end: u64 = @as(u64, section.VirtualAddress) + vsize;
                if (bss_end <= mapped_slice.len and bss_start <= bss_end) {
                    @memset(mapped_slice[@intCast(bss_start)..@intCast(bss_end)], 0);
                }
            }
        }

        if (delta != 0) {
            const reloc_dir = opt_header.DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_BASERELOC];
            if (reloc_dir.Size > 0) {
                var reloc_offset: usize = reloc_dir.VirtualAddress;
                // Clamp the reloc table to the mapped image; malformed PEs may
                // declare a directory extending past SizeOfImage.
                const reloc_end = @min(@as(u64, reloc_offset) + reloc_dir.Size, mapped_slice.len);
                var skipped_blocks: usize = 0;

                // Every directory offset below comes from the file, so the
                // structures are read unaligned: a malformed image may place a
                // table at any address, and @alignCast would panic on the ones
                // that are not naturally aligned.
                while (reloc_offset + @sizeOf(pe.IMAGE_BASE_RELOCATION) <= reloc_end) {
                    const block = @as(*align(1) pe.IMAGE_BASE_RELOCATION, @ptrCast(&mapped_slice[reloc_offset]));
                    if (block.SizeOfBlock < @sizeOf(pe.IMAGE_BASE_RELOCATION)) break;
                    if (@as(u64, reloc_offset) + block.SizeOfBlock > mapped_slice.len) {
                        skipped_blocks += 1;
                        break;
                    }

                    const entries_count = (block.SizeOfBlock - @sizeOf(pe.IMAGE_BASE_RELOCATION)) / @sizeOf(u16);
                    const entries = @as([*]align(1) u16, @ptrCast(&mapped_slice[reloc_offset + @sizeOf(pe.IMAGE_BASE_RELOCATION)]));

                    for (0..entries_count) |e| {
                        const entry = entries[e];
                        const reloc_type = entry >> 12;
                        const offset = entry & 0x0FFF;

                        const IMAGE_REL_BASED_HIGHLOW = 3;
                        if (reloc_type == IMAGE_REL_BASED_HIGHLOW) {
                            const patch_addr = @as(u64, block.VirtualAddress) + offset;
                            // Skip entries pointing outside the image instead of
                            // corrupting host memory adjacent to the mapping.
                            if (patch_addr + @sizeOf(u32) > mapped_slice.len) {
                                skipped_blocks += 1;
                                continue;
                            }
                            const ptr = @as(*align(1) u32, @ptrCast(&mapped_slice[@intCast(patch_addr)]));
                            ptr.* = ptr.* +% @as(u32, @truncate(@as(usize, @bitCast(delta))));
                        }
                    }
                    reloc_offset += block.SizeOfBlock;
                }
                if (skipped_blocks > 0) {
                    log.warn("Module.load: '{s}': skipped {d} out-of-bounds relocation {s}", .{
                        std.fs.path.basename(path), skipped_blocks, if (skipped_blocks == 1) "entry" else "entries",
                    });
                }
            }
        }

        // From here on, ownership of parser state moves into the Module; the
        // errdefers below only run if construction itself fails.
        const name = try allocator.dupe(u8, std.fs.path.basename(path));
        errdefer allocator.free(name);
        const loaded_path = try allocator.dupe(u8, path);
        errdefer allocator.free(loaded_path);
        const mod = try allocator.create(Module);
        errdefer allocator.destroy(mod);
        // AddressOfEntryPoint is a header field with no lower bound, so it can
        // name an address outside the image. Callers turn it straight into an
        // EIP or a host function pointer, so require it to be mapped.
        // The type matches `Module.entry_point` and the host-pointer-typed
        // `image_base` beside it: the sum is a usize, which is only also a u32
        // on a 32-bit host.
        const entry_rva = opt_header.AddressOfEntryPoint;
        const entry_point: ?usize = if (entry_rva != 0 and
            @as(u64, entry_rva) < mapped_slice.len)
            actual_base + entry_rva
        else
            null;
        // The file bytes were only a staging buffer for the mapping above.
        // Repoint the parser at the mapped header page (same offsets, guest
        // relocations applied to it like any other image byte); `defer` above
        // releases the staging copy on return.
        parser.data = mapped_slice;
        mod.* = .{
            .allocator = allocator,
            .name = name,
            .path = loaded_path,
            .mapped_memory = mapped_slice,
            .image_base = actual_base,
            .entry_point = entry_point,
            .parser = parser,
        };

        return mod;
    }

    /// Frees all memory associated with the module, including the mapped image.
    pub fn deinit(self: *Module) void {
        const platform = @import("../platform.zig");
        platform.munmap(self.mapped_memory);
        self.parser.deinit(self.allocator);
        if (self.file_data.len > 0) self.allocator.free(self.file_data);
        self.allocator.free(self.name);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    /// NUL-terminated guest string at `rva`.
    ///
    /// Guest data is not required to be terminated, so the scan stops at the
    /// end of the mapping and reports null rather than reading the host memory
    /// that follows it.
    pub fn stringAt(self: *const Module, rva: u32) ?[]const u8 {
        return stringAtInImage(self.mapped_memory, rva);
    }

    /// Resolves a named exported symbol and returns its virtual address.
    /// Returns null for forwarded exports (e.g. NTDLL.RtlAllocateHeap →
    /// KERNEL32.HeapAlloc): the target lives in another module, so callers
    /// that hold the registry follow `getExportOrForward` instead.
    pub fn getExport(self: *Module, name: []const u8) ?usize {
        const export_dir = self.parser.getNtHeaders().OptionalHeader
            .DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_EXPORT];
        const func_rva = findExportRvaInImage(
            self.mapped_memory,
            export_dir.VirtualAddress,
            export_dir.Size,
            name,
        ) orelse return null;
        return self.image_base + func_rva;
    }

    /// One export walk for both answers: the guest address when the named
    /// export resolves in this image, else the forwarder string when it
    /// forwards. `Registry.getExport` follows forwarder chains, so a
    /// separate walk per question would binary-search the same table twice
    /// for every forwarded or absent name.
    pub fn getExportOrForward(self: *Module, name: []const u8) union(enum) { addr: usize, forward: []const u8, absent: void } {
        const export_dir = self.parser.getNtHeaders().OptionalHeader
            .DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_EXPORT];
        var forwarder: ?[]const u8 = null;
        if (findExportInImage(
            self.mapped_memory,
            export_dir.VirtualAddress,
            export_dir.Size,
            name,
            &forwarder,
        )) |func_rva| return .{ .addr = self.image_base + func_rva };
        if (forwarder) |fwd| return .{ .forward = fwd };
        return .absent;
    }

    /// Ordinal counterpart of `getExportOrForward`: slot `ordinal` of the
    /// function table, where the ordinal is the PE ordinal (export
    /// directory `Base` + table index), as `GetProcAddress` and PE import
    /// thunks carry it. A slot holding 0 names no export.
    pub fn getExportByOrdinalOrForward(self: *Module, ordinal: u32) union(enum) { addr: usize, forward: []const u8, absent: void } {
        const export_dir = self.parser.getNtHeaders().OptionalHeader
            .DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_EXPORT];
        var forwarder: ?[]const u8 = null;
        if (findExportRvaByOrdinalInImage(
            self.mapped_memory,
            export_dir.VirtualAddress,
            export_dir.Size,
            ordinal,
            &forwarder,
        )) |func_rva| return .{ .addr = self.image_base + func_rva };
        if (forwarder) |fwd| return .{ .forward = fwd };
        return .absent;
    }

    /// RVA the resource directory lives at, or 0 when the image declares none.
    fn resourceDirRva(self: *Module) u32 {
        return self.parser.getNtHeaders().OptionalHeader
            .DataDirectory[pe.IMAGE_DIRECTORY_ENTRY_RESOURCE].VirtualAddress;
    }

    /// Returns the raw data of the first resource of a given type.
    /// Used when the resource ID is unknown or the first available resource
    /// of that type is needed (e.g. the first icon in a module).
    pub fn getFirstResource(self: *Module, resource_type: u32) ?[]const u8 {
        return findFirstResourceInImage(self.mapped_memory, self.resourceDirRva(), resource_type);
    }

    /// Returns the raw data of a specific resource by type and ID.
    /// Traverses the PE resource directory tree: Type -> Name/ID -> Language.
    /// Always returns the first language entry found for the given ID.
    pub fn getResource(self: *Module, resource_type: u32, resource_id: u32) ?[]const u8 {
        return findResourceInImage(self.mapped_memory, self.resourceDirRva(), resource_type, resource_id);
    }

    /// Look up a resource by type ID and string name (e.g., Delphi form resources).
    /// Named resource entries have bit 31 set in NameOrId, pointing to a
    /// UTF-16 name string in the resource directory.
    pub fn getResourceByName(self: *Module, resource_type: u32, name: []const u8) ?[]const u8 {
        return findResourceByNameInImage(self.mapped_memory, self.resourceDirRva(), resource_type, name);
    }

    /// Look up a resource by string type name and integer ID. `FindResource`
    /// accepts a string type, held as a named entry in the type table.
    pub fn getResourceByTypeName(self: *Module, resource_id: u32, type_name: []const u8) ?[]const u8 {
        return findResourceByTypeNameInImage(self.mapped_memory, self.resourceDirRva(), type_name, resource_id);
    }

    /// Look up a resource by string type name and string name.
    pub fn getResourceByTypeAndName(self: *Module, type_name: []const u8, name: []const u8) ?[]const u8 {
        return findResourceByTypeAndNameInImage(self.mapped_memory, self.resourceDirRva(), type_name, name);
    }
};

const ResourceTypeTable = struct {
    res_dir_rva: u32,
    entries: []align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY,
};

/// Validates the root resource directory and returns its type-entry table,
/// or null if the image has no resource directory or it is malformed.
fn resourceTypeTable(image: []const u8, res_dir_rva: u32) ?ResourceTypeTable {
    if (res_dir_rva == 0) return null;
    if (!inImage(image, res_dir_rva, @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY))) return null;

    const root_dir = @as(*align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY, @ptrCast(&image[res_dir_rva]));
    const num_type_entries: u32 = @as(u32, root_dir.NumberOfNamedEntries) + root_dir.NumberOfIdEntries;
    if (!inImage(image, @as(u64, res_dir_rva) + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY), @as(u64, num_type_entries) * @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY))) return null;

    const type_entries = @as([*]align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY, @ptrCast(&image[res_dir_rva + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY)]));
    return .{ .res_dir_rva = res_dir_rva, .entries = type_entries[0..num_type_entries] };
}

/// Finds the type subdirectory whose entry matches `resource_type`.
/// `resolve_names` compares named entries through `entryNameValue`
/// instead of using the raw `NameOrId` word.
fn typeSubdirOffset(image: []const u8, table: ResourceTypeTable, resource_type: u32, resolve_names: bool) ?u32 {
    for (table.entries) |entry| {
        const id = if (resolve_names) entryNameValue(image, table.res_dir_rva, entry.NameOrId) else entry.NameOrId;
        if (id != resource_type) continue;
        const type_off = entry.OffsetToData & RESOURCE_OFFSET_MASK;
        if (!inImage(image, @as(u64, table.res_dir_rva) + type_off, @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY) + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY))) return null;
        return type_off;
    }
    return null;
}

/// Reads the language-level data entry of the directory at `dir_offset`
/// (relative to `res_dir_rva`) and returns the resource bytes. This is the
/// shared tail of all resource lookups: Type -> Name/ID -> Language -> data.
fn resourceDataSlice(image: []const u8, res_dir_rva: u32, dir_offset: u32) ?[]const u8 {
    if (!inImage(image, @as(u64, res_dir_rva) + dir_offset, @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY) + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY))) return null;

    const lang_dir = @as(*align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY, @ptrCast(&image[res_dir_rva + dir_offset]));
    if (lang_dir.NumberOfIdEntries == 0 and lang_dir.NumberOfNamedEntries == 0) return null;

    const lang_entries = @as([*]align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY, @ptrCast(&image[res_dir_rva + dir_offset + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY)]));
    const data_offset = lang_entries[0].OffsetToData & RESOURCE_OFFSET_MASK;
    if (!inImage(image, @as(u64, res_dir_rva) + data_offset, @sizeOf(pe_resources.IMAGE_RESOURCE_DATA_ENTRY))) return null;

    const data_entry = @as(*align(1) const pe_resources.IMAGE_RESOURCE_DATA_ENTRY, @ptrCast(&image[res_dir_rva + data_offset]));

    const data_rva = fixDataRva(image, data_entry.OffsetToData, data_entry.Size);
    if (@as(u64, data_rva) + data_entry.Size > image.len) return null;
    return image[@intCast(data_rva)..@intCast(data_rva + data_entry.Size)];
}

/// Reads the name/ID directory at `table.res_dir_rva + type_off` and returns
/// its entry table. Shared by the numeric and first-resource lookups, which
/// differ only in which entry they select.
fn nameEntryTable(image: []const u8, table: ResourceTypeTable, type_off: u32) ?[]align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY {
    const name_dir = @as(*align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY, @ptrCast(&image[table.res_dir_rva + type_off]));
    const num_name_entries: u32 = @as(u32, name_dir.NumberOfNamedEntries) + name_dir.NumberOfIdEntries;
    if (num_name_entries == 0) return null;
    if (!inImage(image, @as(u64, table.res_dir_rva) + type_off + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY), @as(u64, num_name_entries) * @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY))) return null;
    return @as([*]align(1) const pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY, @ptrCast(&image[table.res_dir_rva + type_off + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY)]))[0..num_name_entries];
}

/// The resource walk proper, over the mapped image rather than a `Module`:
/// every offset it dereferences is PE-supplied, so the whole surface is
/// reachable from raw bytes, and a fuzz harness can drive it without a loader.
pub fn findResourceInImage(image: []const u8, res_dir_rva: u32, resource_type: u32, resource_id: u32) ?[]const u8 {
    const table = resourceTypeTable(image, res_dir_rva) orelse return null;
    const type_off = typeSubdirOffset(image, table, resource_type, true) orelse return null;
    const name_entries = nameEntryTable(image, table, type_off) orelse return null;

    var name_offset: ?u32 = null;
    for (name_entries) |entry| {
        if ((entryNameValue(image, table.res_dir_rva, entry.NameOrId) orelse continue) == resource_id) {
            name_offset = entry.OffsetToData & RESOURCE_OFFSET_MASK;
            break;
        }
    }
    const name_off = name_offset orelse return null;
    return resourceDataSlice(image, table.res_dir_rva, name_off);
}

/// The same walk with the id match dropped, taking the first name entry (or
/// the one named after the type) when no id was given.
pub fn findFirstResourceInImage(image: []const u8, res_dir_rva: u32, resource_type: u32) ?[]const u8 {
    const table = resourceTypeTable(image, res_dir_rva) orelse return null;
    const type_off = typeSubdirOffset(image, table, resource_type, true) orelse return null;
    const name_entries = nameEntryTable(image, table, type_off) orelse return null;

    var name_offset: ?u32 = null;
    for (name_entries) |entry| {
        if ((entryNameValue(image, table.res_dir_rva, entry.NameOrId) orelse continue) == resource_type) {
            name_offset = entry.OffsetToData & RESOURCE_OFFSET_MASK;
            break;
        }
    }
    // Fall back to the first entry when no name matches.
    const name_off = name_offset orelse name_entries[0].OffsetToData & RESOURCE_OFFSET_MASK;
    return resourceDataSlice(image, table.res_dir_rva, name_off);
}

/// Case-insensitive comparison of a named resource entry's UTF-16 name
/// against an ASCII `name`. Bounds-checks the whole string first: the name
/// data is a many-pointer, so indexing it past the image would read host
/// memory beyond the mapping.
fn resourceNameMatches(image: []const u8, res_dir_rva: u32, name_or_id: u32, name: []const u8) bool {
    if (name_or_id & RESOURCE_DATA_IS_DIRECTORY == 0) return false;
    const str_off = @as(u64, res_dir_rva) + (name_or_id & RESOURCE_OFFSET_MASK);
    if (!inImage(image, str_off, 2 + 2 * @as(u64, name.len))) return false;
    const str_len = std.mem.readInt(u16, image[@intCast(str_off)..][0..2], .little);
    if (str_len != name.len) return false;
    const str_data = @as([*]align(1) const u16, @ptrCast(&image[@intCast(str_off + 2)]));
    for (0..name.len) |j| {
        const wc = str_data[j];
        const nc: u16 = name[j];
        const wl = if (wc >= 'A' and wc <= 'Z') wc + 32 else wc;
        const nl = if (nc >= 'A' and nc <= 'Z') nc + 32 else nc;
        if (wl != nl) return false;
    }
    return true;
}

/// The type-level subdirectory for a string type name (e.g. "MYTYPE"),
/// matching named type entries the same way `findResourceByNameInImage`
/// matches named name entries.
fn namedTypeSubdirOffset(image: []const u8, table: ResourceTypeTable, type_name: []const u8) ?u32 {
    for (table.entries) |entry| {
        if (!resourceNameMatches(image, table.res_dir_rva, entry.NameOrId, type_name)) continue;
        const type_off = entry.OffsetToData & RESOURCE_OFFSET_MASK;
        if (!inImage(image, @as(u64, table.res_dir_rva) + type_off, @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY) + @sizeOf(pe_resources.IMAGE_RESOURCE_DIRECTORY_ENTRY))) return null;
        return type_off;
    }
    return null;
}

/// Walks `table`'s name entries under `type_off`, returning the selected
/// entry's language-directory offset. `id` returns null unless an entry
/// matches it; `name` returns null unless a named entry matches it.
fn selectedNameOffset(image: []const u8, table: ResourceTypeTable, type_off: u32, key: union(enum) { id: u32, name: []const u8 }) ?u32 {
    const name_entries = nameEntryTable(image, table, type_off) orelse return null;
    for (name_entries) |entry| {
        const hit = switch (key) {
            .id => |id| (entryNameValue(image, table.res_dir_rva, entry.NameOrId) orelse continue) == id,
            .name => |name| resourceNameMatches(image, table.res_dir_rva, entry.NameOrId, name),
        };
        if (hit) return entry.OffsetToData & RESOURCE_OFFSET_MASK;
    }
    return null;
}

/// Looks a resource up by a UTF-16 string name (e.g. Delphi form resources).
/// Named entries have bit 31 set in NameOrId, pointing at the name string.
pub fn findResourceByNameInImage(image: []const u8, res_dir_rva: u32, resource_type: u32, name: []const u8) ?[]const u8 {
    const table = resourceTypeTable(image, res_dir_rva) orelse return null;
    const type_off = typeSubdirOffset(image, table, resource_type, false) orelse return null;
    const name_off = selectedNameOffset(image, table, type_off, .{ .name = name }) orelse return null;
    return resourceDataSlice(image, table.res_dir_rva, name_off);
}

/// The same walk with the type given as a string name instead of an ID:
/// `FindResource` accepts a string type, and the type table holds it as a
/// named entry.
pub fn findResourceByTypeNameInImage(image: []const u8, res_dir_rva: u32, type_name: []const u8, resource_id: u32) ?[]const u8 {
    const table = resourceTypeTable(image, res_dir_rva) orelse return null;
    const type_off = namedTypeSubdirOffset(image, table, type_name) orelse return null;
    const name_off = selectedNameOffset(image, table, type_off, .{ .id = resource_id }) orelse return null;
    return resourceDataSlice(image, table.res_dir_rva, name_off);
}

/// The same walk with both type and name given as strings.
pub fn findResourceByTypeAndNameInImage(image: []const u8, res_dir_rva: u32, type_name: []const u8, name: []const u8) ?[]const u8 {
    const table = resourceTypeTable(image, res_dir_rva) orelse return null;
    const type_off = namedTypeSubdirOffset(image, table, type_name) orelse return null;
    const name_off = selectedNameOffset(image, table, type_off, .{ .name = name }) orelse return null;
    return resourceDataSlice(image, table.res_dir_rva, name_off);
}

/// NUL-terminated string at `rva` inside a mapped image. Guest data is not
/// required to be terminated, so the scan stops at the end of the mapping and
/// reports null rather than reading the host memory that follows it.
pub fn stringAtInImage(image: []const u8, rva: u32) ?[]const u8 {
    if (rva >= image.len) return null;
    const rest = image[rva..];
    const end = std.mem.findScalar(u8, rest, 0) orelse return null;
    return rest[0..end];
}

/// The export walk proper, over the mapped image rather than a `Module`: it
/// reads the name, ordinal, and function tables the export directory declares,
/// so every table offset and every count comes from the file. Returns the RVA
/// of the named export, or null when the directory is malformed or the name
/// is absent. A forwarded export is reported through `forwarder` instead of
/// an RVA: the string ("OTHERDLL.Func") names the target, since the target
/// may live in another module this walk cannot see.
pub fn findExportRvaInImage(image: []const u8, export_dir_rva: u32, export_dir_size: u32, name: []const u8) ?u32 {
    var ignored: ?[]const u8 = null;
    return findExportInImage(image, export_dir_rva, export_dir_size, name, &ignored);
}

/// Same walk with the forwarder string captured when the export forwards.
pub fn findExportInImage(image: []const u8, export_dir_rva: u32, export_dir_size: u32, name: []const u8, forwarder_out: *?[]const u8) ?u32 {
    if (export_dir_rva == 0) return null;
    if (!inImage(image, export_dir_rva, @sizeOf(pe.IMAGE_EXPORT_DIRECTORY))) return null;
    // The forwarder range and the directory's own extent are file-supplied
    // and can wrap a u32, so both are computed in u64.
    const dir_end = @as(u64, export_dir_rva) + export_dir_size;
    if (dir_end > image.len) return null;

    const export_dir = @as(*align(1) const pe.IMAGE_EXPORT_DIRECTORY, @ptrCast(&image[export_dir_rva]));
    const names_rva = export_dir.AddressOfNames;
    const funcs_rva = export_dir.AddressOfFunctions;
    const ords_rva = export_dir.AddressOfNameOrdinals;

    // Malformed export directories can point outside the image; bail out
    // instead of reading host memory adjacent to the mapping.
    if (@as(u64, @max(names_rva, @max(funcs_rva, ords_rva))) > image.len or
        @as(u64, names_rva) + @as(u64, export_dir.NumberOfNames) * @sizeOf(u32) > image.len or
        @as(u64, funcs_rva) + @as(u64, export_dir.NumberOfFunctions) * @sizeOf(u32) > image.len or
        @as(u64, ords_rva) + @as(u64, export_dir.NumberOfNames) * @sizeOf(u16) > image.len)
    {
        return null;
    }

    const names = @as([*]align(1) const u32, @ptrCast(&image[names_rva]));
    const funcs = @as([*]align(1) const u32, @ptrCast(&image[funcs_rva]));
    const ords = @as([*]align(1) const u16, @ptrCast(&image[ords_rva]));

    // AddressOfNames is sorted lexicographically (PE spec), so binary
    // search replaces the linear scan over up to thousands of exports:
    // import resolution resolves every import this way, so a miss cost
    // O(n) string compares each. A table the file left unsorted is
    // malformed; the walk finds nothing along that path.
    var lo: usize = 0;
    var hi: usize = export_dir.NumberOfNames;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const func_name = stringAtInImage(image, names[mid]) orelse return null;
        const ord = std.mem.order(u8, func_name, name);
        switch (ord) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => {
                const ordinal = ords[mid];
                if (ordinal >= export_dir.NumberOfFunctions) return null;
                const func_rva = funcs[ordinal];

                // Check for forwarded exports: if func_rva points inside the export directory, it's a forwarder
                if (@as(u64, func_rva) >= export_dir_rva and @as(u64, func_rva) < dir_end) {
                    const forwarder = stringAtInImage(image, func_rva) orelse return null;
                    forwarder_out.* = forwarder;
                    log.warn("Forwarded export {s} -> {s}", .{ name, forwarder });
                    return null;
                }

                // The function table holds an RVA like any other file-supplied
                // one, and a caller turns it into a guest address, so it has to
                // name a byte of this image.
                if (func_rva >= image.len) return null;

                return func_rva;
            },
        }
    }

    return null;
}

/// Ordinal form of the named export walk: function-table slot for PE
/// ordinal `ordinal` (Base + index). Same bounds, forwarder, and
/// empty-slot rules as the named walk, so an ordinal-only export and a
/// DLL.#n forwarder resolve the same way a named one does.
pub fn findExportRvaByOrdinalInImage(image: []const u8, export_dir_rva: u32, export_dir_size: u32, ordinal: u32, forwarder_out: *?[]const u8) ?u32 {
    if (export_dir_rva == 0) return null;
    if (!inImage(image, export_dir_rva, @sizeOf(pe.IMAGE_EXPORT_DIRECTORY))) return null;
    const dir_end = @as(u64, export_dir_rva) + export_dir_size;
    if (dir_end > image.len) return null;
    const export_dir = @as(*align(1) const pe.IMAGE_EXPORT_DIRECTORY, @ptrCast(&image[export_dir_rva]));
    const funcs_rva = export_dir.AddressOfFunctions;
    if (@as(u64, funcs_rva) + @as(u64, export_dir.NumberOfFunctions) * @sizeOf(u32) > image.len) return null;
    const index: u64 = @as(u64, ordinal) -% export_dir.Base;
    if (index >= export_dir.NumberOfFunctions) return null;
    const funcs = @as([*]align(1) const u32, @ptrCast(&image[funcs_rva]));
    const func_rva = funcs[@intCast(index)];
    if (func_rva == 0) return null;
    if (@as(u64, func_rva) >= export_dir_rva and @as(u64, func_rva) < dir_end) {
        const forwarder = stringAtInImage(image, func_rva) orelse return null;
        forwarder_out.* = forwarder;
        log.warn("Forwarded export #{d} -> {s}", .{ ordinal, forwarder });
        return null;
    }
    if (func_rva >= image.len) return null;
    return func_rva;
}

// Tests

const testing = @import("std").testing;

const TestImage = struct {
    file_data: []u8,
    image: []align(4096) u8,
    parser: pe.PEParser,
    mod: Module,

    const res_rva: u32 = 0x100;

    /// Build a minimal PE (headers only) plus a page-aligned mapped image
    /// whose resource directory lives at `res_rva`. Callers then poke raw
    /// words into `image` to shape the directory tree.
    fn create(allocator: std.mem.Allocator) !TestImage {
        return createAt(allocator, res_rva);
    }

    /// Same image, but with the resource directory at a caller-chosen RVA, so
    /// a test can place the tree at an address that is not naturally aligned.
    fn createAt(allocator: std.mem.Allocator, dir_rva: u32) !TestImage {
        const file_data = try allocator.alloc(u8, 512);
        errdefer allocator.free(file_data);
        @memset(file_data, 0);
        // DOS header with e_lfanew = 64
        @memcpy(file_data[0..2], "MZ");
        std.mem.writeInt(u32, file_data[60..64], 64, .little);
        // NT signature + COFF header (no sections, optional header = 224)
        @memcpy(file_data[64..68], "PE\x00\x00");
        std.mem.writeInt(u16, file_data[68..70], 0x14c, .little);
        std.mem.writeInt(u16, file_data[68 + 16 ..][0..2], 224, .little);
        // Optional header: magic 0x10b, 16 data directories
        std.mem.writeInt(u16, file_data[88..][0..2], 0x10b, .little);
        std.mem.writeInt(u32, file_data[88 + 92 ..][0..4], 16, .little);
        std.mem.writeInt(u32, file_data[88 + 96 + 2 * 8 ..][0..4], dir_rva, .little);

        var parser = try pe.PEParser.parse(allocator, file_data);
        errdefer parser.deinit(allocator);

        const image = try testing.allocator.alignedAlloc(u8, .fromByteUnits(4096), 8192);
        errdefer testing.allocator.free(image);
        @memset(image, 0);

        var ti = TestImage{
            .file_data = file_data,
            .image = image,
            .parser = parser,
            .mod = undefined,
        };
        ti.mod = .{
            .allocator = allocator,
            .name = "test.dll",
            .path = try allocator.dupe(u8, "test.dll"),
            .file_data = file_data,
            .mapped_memory = image,
            .image_base = @intFromPtr(image.ptr),
            .entry_point = null,
            .parser = parser,
        };
        return ti;
    }

    fn destroy(self: *TestImage, allocator: std.mem.Allocator) void {
        self.parser.deinit(allocator);
        allocator.free(self.mod.path);
        testing.allocator.free(self.image);
        allocator.free(self.file_data);
    }

    fn put32(self: *TestImage, img_off: u32, value: u32) void {
        std.mem.writeInt(u32, self.image[img_off..][0..4], value, .little);
    }

    fn put16(self: *TestImage, img_off: u32, value: u16) void {
        std.mem.writeInt(u16, self.image[img_off..][0..2], value, .little);
    }

    /// Write a resource-directory header: named/id entry counts.
    fn putDirHeader(self: *TestImage, dir_rva: u32, num_id: u16) void {
        self.put16(dir_rva + 12, 0); // NumberOfNamedEntries
        self.put16(dir_rva + 14, num_id); // NumberOfIdEntries
    }

    fn putDirHeaderCounts(self: *TestImage, dir_rva: u32, num_named: u16, num_id: u16) void {
        self.put16(dir_rva + 12, num_named);
        self.put16(dir_rva + 14, num_id);
    }

    /// Write a UTF-16 length-prefixed resource name string at `img_off`.
    fn putNameString(self: *TestImage, img_off: u32, name: []const u8) void {
        self.put16(img_off, @intCast(name.len));
        for (name, 0..) |c, i| self.put16(img_off + 2 + 2 * @as(u32, @intCast(i)), c);
    }
};

test "load frees the staging file bytes and keeps headers readable" {
    if (comptime !@import("../platform.zig").is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 align(8) = @splat(0);
    const Dh = pe.IMAGE_DOS_HEADER;
    const Nt = pe.IMAGE_NT_HEADERS32;
    const dos = @as(*Dh, @ptrCast(@alignCast(&buf)));
    dos.e_magic = pe.IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt = @as(*Nt, @ptrCast(@alignCast(buf[64..].ptr)));
    nt.Signature = pe.IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.FileHeader.NumberOfSections = 1;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(pe.IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.Magic = 0x10b;
    nt.OptionalHeader.ImageBase = 0x10000000;
    nt.OptionalHeader.SizeOfImage = 4096;
    nt.OptionalHeader.SizeOfHeaders = 512;
    nt.OptionalHeader.AddressOfEntryPoint = 0x1000;
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "tiny.dll", .data = &buf });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(runtime.io(), &path_buf);
    @memcpy(path_buf[plen..][0..9], "/tiny.dll");
    const full = path_buf[0 .. plen + 9];

    const mod = try Module.load(std.testing.allocator, full);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 0), mod.file_data.len);
    try std.testing.expectEqual(@intFromPtr(mod.mapped_memory.ptr), @intFromPtr(mod.parser.data.ptr));
    try std.testing.expectEqual(@as(u32, 0x10000000), mod.parser.getNtHeaders().OptionalHeader.ImageBase);
    try std.testing.expectEqual(@as(usize, 1), mod.parser.sections.len);
    try std.testing.expect(mod.entry_point == null);
}

test "getResource resolves a well-formed resource tree" {
    var ti = try TestImage.create(testing.allocator);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva;
    // Root dir: 1 id entry of type RT_ICON(3), subdirectory at rva+0x80.
    ti.putDirHeader(rva, 1);
    ti.put32(rva + 16, 3); // entry NameOrId
    ti.put32(rva + 20, 0x80000080); // entry OffsetToData -> subdir
    // Name/ID dir: 1 id entry id=1, language dir at rva+0xC0.
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 1);
    ti.put32(rva + 0x80 + 20, 0x800000C0);
    // Lang dir: 1 entry, data entry at rva+0x100.
    ti.putDirHeader(rva + 0xC0, 1);
    ti.put32(rva + 0xC0 + 16, 0x409);
    ti.put32(rva + 0xC0 + 20, 0x100);
    // Data entry: data RVA rva+0x200, size 8.
    ti.put32(rva + 0x100, rva + 0x200);
    ti.put32(rva + 0x104, 8);
    @memcpy(ti.image[rva + 0x200 ..][0..8], "ICONDATA");

    const data = ti.mod.getResource(pe_resources.RT_ICON, 1) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ICONDATA", data);
}

test "getResource rejects out-of-bounds data-entry offsets instead of panicking" {
    var ti = try TestImage.create(testing.allocator);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva;
    ti.putDirHeader(rva, 1);
    ti.put32(rva + 16, 3);
    ti.put32(rva + 20, 0x80000080);
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 1);
    ti.put32(rva + 0x80 + 20, 0xFFFFFFF0); // far past the image end

    try testing.expectEqual(@as(?[]const u8, null), ti.mod.getResource(pe_resources.RT_ICON, 1));
}

test "getResourceByName skips named entries whose string runs past the image" {
    var ti = try TestImage.create(testing.allocator);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva;
    // Type dir: direct NameOrId match on type 42.
    ti.putDirHeader(rva, 1);
    ti.put32(rva + 16, 42);
    ti.put32(rva + 20, 0x80000080);
    // Name dir: one NAMED entry whose string starts at the last 2 bytes of
    // the image; its length word would claim chars beyond the mapping.
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 0x80000000 | @as(u32, @intCast(ti.image.len - 2 - rva)));
    ti.put32(rva + 0x80 + 20, 0x800000C0);
    std.mem.writeInt(u16, ti.image[ti.image.len - 2 ..][0..2], 4, .little); // claims 4 wchars

    try testing.expectEqual(@as(?[]const u8, null), ti.mod.getResourceByName(42, "abcd"));
}

test "getFirstResource falls back to the first name entry" {
    var ti = try TestImage.create(testing.allocator);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva;
    // Root dir: 1 id entry of type RT_ICON(3), subdirectory at rva+0x80.
    ti.putDirHeader(rva, 1);
    ti.put32(rva + 16, pe_resources.RT_ICON);
    ti.put32(rva + 20, 0x80000080);
    // Name/ID dir: one id entry that does not equal the type; the lookup
    // must still return the first (only) language branch.
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 7);
    ti.put32(rva + 0x80 + 20, 0x800000C0);
    ti.putDirHeader(rva + 0xC0, 1);
    ti.put32(rva + 0xC0 + 16, 0x409);
    ti.put32(rva + 0xC0 + 20, 0x100);
    ti.put32(rva + 0x100, rva + 0x200);
    ti.put32(rva + 0x104, 8);
    @memcpy(ti.image[rva + 0x200 ..][0..8], "ICONDATA");

    const data = ti.mod.getFirstResource(pe_resources.RT_ICON) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ICONDATA", data);
}

test "getResource reads a resource tree at an unaligned RVA" {
    // The directory RVA is file data, so an image may put the tree anywhere.
    var ti = try TestImage.createAt(testing.allocator, TestImage.res_rva + 1);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva + 1;
    ti.putDirHeader(rva, 1);
    ti.put32(rva + 16, pe_resources.RT_ICON);
    ti.put32(rva + 20, 0x80000080);
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 1);
    ti.put32(rva + 0x80 + 20, 0x800000C0);
    ti.putDirHeader(rva + 0xC0, 1);
    ti.put32(rva + 0xC0 + 16, 0x409);
    ti.put32(rva + 0xC0 + 20, 0x100);
    ti.put32(rva + 0x100, rva + 0x200);
    ti.put32(rva + 0x104, 8);
    @memcpy(ti.image[rva + 0x200 ..][0..8], "ICONDATA");

    const data = ti.mod.getResource(pe_resources.RT_ICON, 1) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ICONDATA", data);
}

test "getResourceByTypeName resolves a named type entry" {
    var ti = try TestImage.create(testing.allocator);
    defer ti.destroy(testing.allocator);

    const rva = TestImage.res_rva;
    ti.putDirHeaderCounts(rva, 1, 0);
    ti.putNameString(rva + 0x40, "MYTYPE");
    ti.put32(rva + 16, 0x80000040);
    ti.put32(rva + 20, 0x80000080);
    ti.putDirHeader(rva + 0x80, 1);
    ti.put32(rva + 0x80 + 16, 7);
    ti.put32(rva + 0x80 + 20, 0x800000C0);
    ti.putDirHeader(rva + 0xC0, 1);
    ti.put32(rva + 0xC0 + 16, 0x409);
    ti.put32(rva + 0xC0 + 20, 0x100);
    ti.put32(rva + 0x100, rva + 0x200);
    ti.put32(rva + 0x104, 8);
    @memcpy(ti.image[rva + 0x200 ..][0..8], "ICONDATA");

    const data = ti.mod.getResourceByTypeName(7, "mytype") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("ICONDATA", data);
    try testing.expectEqual(@as(?[]const u8, null), ti.mod.getResourceByTypeName(7, "OTHER"));
    try testing.expectEqual(@as(?[]const u8, null), ti.mod.getResourceByTypeName(8, "MYTYPE"));
}

test "findExportRvaByOrdinalInImage resolves Base-relative slots, holes, and forwarders" {
    // Export dir at 0x100 (size 0x200 covers the forwarder string):
    // Base=5, 4 functions: [code, hole(0), code, forwarder].
    var image: [8192]u8 = @splat(0);
    const dir_rva: u32 = 0x100;
    const dir_size: u32 = 0x200;
    const funcs_rva: u32 = 0x140;
    const fwd_rva: u32 = 0x180;
    std.mem.writeInt(u32, image[dir_rva + 0x10 ..][0..4], 5, .little); // Base
    std.mem.writeInt(u32, image[dir_rva + 0x14 ..][0..4], 4, .little); // NumberOfFunctions
    std.mem.writeInt(u32, image[dir_rva + 0x1C ..][0..4], funcs_rva, .little); // AddressOfFunctions
    std.mem.writeInt(u32, image[funcs_rva..][0..4], 0x300, .little);
    std.mem.writeInt(u32, image[funcs_rva + 4 ..][0..4], 0, .little); // hole
    std.mem.writeInt(u32, image[funcs_rva + 8 ..][0..4], 0x310, .little);
    std.mem.writeInt(u32, image[funcs_rva + 12 ..][0..4], fwd_rva, .little);
    @memcpy(image[fwd_rva..][0..11], "OTHER.Func\x00");

    var fwd: ?[]const u8 = null;
    try testing.expectEqual(@as(?u32, 0x300), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 5, &fwd));
    try testing.expect(fwd == null);
    try testing.expectEqual(@as(?u32, null), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 6, &fwd)); // hole
    try testing.expectEqual(@as(?u32, 0x310), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 7, &fwd));
    try testing.expectEqual(@as(?u32, null), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 8, &fwd)); // forwarder
    try testing.expectEqualStrings("OTHER.Func", fwd.?);
    try testing.expectEqual(@as(?u32, null), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 4, &fwd)); // below Base
    try testing.expectEqual(@as(?u32, null), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 9, &fwd)); // past end
    try testing.expectEqual(@as(?u32, null), findExportRvaByOrdinalInImage(&image, dir_rva, dir_size, 0xFFFFFFFF, &fwd)); // wraps below Base
}

test "load refuses a file past the loader byte cap before allocating it" {
    if (comptime !@import("../platform.zig").is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Sparse file one byte past the cap: rejected on the length check,
    // before the staging allocation the cap exists to bound.
    const f = try tmp.dir.createFile(runtime.io(), "huge.exe", .{ .truncate = true });
    defer f.close(runtime.io());
    if (comptime builtin.target.os.tag == .linux) {
        const rc = std.os.linux.ftruncate(f.handle, @intCast(max_pe_file_bytes + 1));
        if (@as(isize, @bitCast(rc)) < 0) return error.SkipZigTest;
    } else {
        try f.setLength(runtime.io(), max_pe_file_bytes + 1);
    }
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(runtime.io(), &path_buf);
    @memcpy(path_buf[plen..][0..9], "/huge.exe");
    const full = path_buf[0 .. plen + 9];
    try std.testing.expectError(error.InvalidPELayout, Module.load(std.testing.allocator, full));
}

test "load refuses a zero SizeOfImage instead of panicking in mmap sizing" {
    if (comptime !@import("../platform.zig").is_native) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [1024]u8 align(8) = @splat(0);
    const Dh = pe.IMAGE_DOS_HEADER;
    const Nt = pe.IMAGE_NT_HEADERS32;
    const dos = @as(*Dh, @ptrCast(@alignCast(&buf)));
    dos.e_magic = pe.IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt = @as(*Nt, @ptrCast(@alignCast(buf[64..].ptr)));
    nt.Signature = pe.IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.FileHeader.NumberOfSections = 1;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(pe.IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.Magic = 0x10b;
    nt.OptionalHeader.ImageBase = 0x10000000;
    nt.OptionalHeader.SizeOfImage = 0;
    nt.OptionalHeader.SizeOfHeaders = 512;
    try tmp.dir.writeFile(runtime.io(), .{ .sub_path = "zero.dll", .data = &buf });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const plen = try tmp.dir.realPath(runtime.io(), &path_buf);
    @memcpy(path_buf[plen..][0..9], "/zero.dll");
    const full = path_buf[0 .. plen + 9];
    try std.testing.expectError(error.InvalidPELayout, Module.load(std.testing.allocator, full));
}
