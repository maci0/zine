//! Portable Executable (PE) structures and constants.
//!
//! This module defines the core data structures for Windows PE files,
//! including DOS headers, COFF file headers, Optional headers, and Section
//! headers, as well as common constants for imports and exports.

const std = @import("std");

/// The DOS header magic number "MZ".
pub const IMAGE_DOS_SIGNATURE = 0x5A4D;
/// The NT header signature "PE\0\0".
pub const IMAGE_NT_SIGNATURE = 0x00004550;

/// Windows GUI subsystem.
pub const IMAGE_SUBSYSTEM_WINDOWS_GUI = 2;

/// Section contains executable code.
pub const IMAGE_SCN_CNT_CODE = 0x00000020;

/// Index of the Export Directory in the Data Directory.
pub const IMAGE_DIRECTORY_ENTRY_EXPORT = 0;
/// Index of the Import Directory in the Data Directory.
pub const IMAGE_DIRECTORY_ENTRY_IMPORT = 1;
/// Index of the Resource Directory in the Data Directory.
pub const IMAGE_DIRECTORY_ENTRY_RESOURCE = 2;
/// Index of the Base Relocation Table in the Data Directory.
pub const IMAGE_DIRECTORY_ENTRY_BASERELOC = 5;

/// Standard MS-DOS header.
pub const IMAGE_DOS_HEADER = extern struct {
    /// Magic number "MZ".
    e_magic: u16,
    /// Bytes on last page of file.
    e_cblp: u16,
    /// Pages in file.
    e_cp: u16,
    /// Relocations.
    e_crlc: u16,
    /// Size of header in paragraphs.
    e_cparhdr: u16,
    /// Minimum extra paragraphs needed.
    e_minalloc: u16,
    /// Maximum extra paragraphs needed.
    e_maxalloc: u16,
    /// Initial (relative) SS value.
    e_ss: u16,
    /// Initial SP value.
    e_sp: u16,
    /// Checksum.
    e_csum: u16,
    /// Initial IP value.
    e_ip: u16,
    /// Initial (relative) CS value.
    e_cs: u16,
    /// File address of relocation table.
    e_lfarlc: u16,
    /// Overlay number.
    e_ovno: u16,
    /// Reserved words.
    e_res: [4]u16,
    /// OEM identifier (for e_oeminfo).
    e_oemid: u16,
    /// OEM information; e_oemid specific.
    e_oeminfo: u16,
    /// Reserved words.
    e_res2: [10]u16,
    /// File address of new exe header (NT header).
    e_lfanew: u32,
};

/// COFF File Header.
pub const IMAGE_FILE_HEADER = extern struct {
    /// The architecture type of the computer.
    Machine: u16,
    /// The number of sections.
    NumberOfSections: u16,
    /// The low 32 bits of the number of seconds since 00:00 January 1, 1970.
    TimeDateStamp: u32,
    /// The file offset of the COFF symbol table.
    PointerToSymbolTable: u32,
    /// The number of entries in the symbol table.
    NumberOfSymbols: u32,
    /// The size of the optional header, in bytes.
    SizeOfOptionalHeader: u16,
    /// The characteristics of the image.
    Characteristics: u16,
};

/// Section characteristic: the section is writable (`IMAGE_SCN_MEM_WRITE`).
pub const SECTION_MEM_WRITE: u32 = 0x8000_0000;

/// Index of the resource directory (`IMAGE_DIRECTORY_ENTRY_RESOURCE`).
pub const DIRECTORY_ENTRY_RESOURCE = 2;

/// Entry in the Data Directory.
pub const IMAGE_DATA_DIRECTORY = extern struct {
    /// The relative virtual address of the table.
    VirtualAddress: u32,
    /// The size of the table, in bytes.
    Size: u32,
};

/// PE32 (32-bit) Optional Header.
pub const IMAGE_OPTIONAL_HEADER32 = extern struct {
    /// The state of the image file (0x10b for PE32, 0x20b for PE32+).
    Magic: u16,
    /// The major version number of the linker.
    MajorLinkerVersion: u8,
    /// The minor version number of the linker.
    MinorLinkerVersion: u8,
    /// The size of the code (text) section, or the sum of all code sections.
    SizeOfCode: u32,
    /// The size of the initialized data section, or the sum of all such sections.
    SizeOfInitializedData: u32,
    /// The size of the uninitialized data section (BSS), or the sum of all such sections.
    SizeOfUninitializedData: u32,
    /// The address of the entry point relative to the image base.
    AddressOfEntryPoint: u32,
    /// The address that is relative to the image base of the beginning-of-code section.
    BaseOfCode: u32,
    /// The address that is relative to the image base of the beginning-of-data section.
    BaseOfData: u32,
    /// The preferred address of the first byte of image when loaded into memory.
    ImageBase: u32,
    /// The alignment (in bytes) of sections when they are loaded into memory.
    SectionAlignment: u32,
    /// The alignment factor (in bytes) that is used to align the raw data of sections in the image file.
    FileAlignment: u32,
    /// The major version number of the required operating system.
    MajorOperatingSystemVersion: u16,
    /// The minor version number of the required operating system.
    MinorOperatingSystemVersion: u16,
    /// The major version number of the image.
    MajorImageVersion: u16,
    /// The minor version number of the image.
    MinorImageVersion: u16,
    /// The major version number of the subsystem.
    MajorSubsystemVersion: u16,
    /// The minor version number of the subsystem.
    MinorSubsystemVersion: u16,
    /// Reserved, must be zero.
    Win32VersionValue: u32,
    /// The size (in bytes) of the image, including all headers, as the image is loaded in memory.
    SizeOfImage: u32,
    /// The combined size of an MS-DOS stub, PE header, and section headers rounded up to a multiple of FileAlignment.
    SizeOfHeaders: u32,
    /// The image file checksum.
    CheckSum: u32,
    /// The subsystem that is required to run this image.
    Subsystem: u16,
    /// The DLL characteristics of the image.
    DllCharacteristics: u16,
    /// The size of the stack to reserve.
    SizeOfStackReserve: u32,
    /// The size of the stack to commit.
    SizeOfStackCommit: u32,
    /// The size of the heap to reserve.
    SizeOfHeapReserve: u32,
    /// The size of the heap to commit.
    SizeOfHeapCommit: u32,
    /// Reserved, must be zero.
    LoaderFlags: u32,
    /// The number of data-directory entries in the remainder of the optional header.
    NumberOfRvaAndSizes: u32,
    /// A pointer to the first IMAGE_DATA_DIRECTORY structure in the data directory.
    DataDirectory: [16]IMAGE_DATA_DIRECTORY,
};

/// PE32 (32-bit) NT Headers.
pub const IMAGE_NT_HEADERS32 = extern struct {
    /// PE signature "PE\0\0".
    Signature: u32,
    /// COFF File Header.
    FileHeader: IMAGE_FILE_HEADER,
    /// Optional Header.
    OptionalHeader: IMAGE_OPTIONAL_HEADER32,
};

/// PE Section Header.
pub const IMAGE_SECTION_HEADER = extern struct {
    /// An 8-byte, null-padded UTF-8 string.
    Name: [8]u8,
    /// Miscellaneous information.
    Misc: extern union {
        /// The file address.
        PhysicalAddress: u32,
        /// The total size of the section when loaded into memory.
        VirtualSize: u32,
    },
    /// The address of the first byte of the section when loaded into memory, relative to the image base.
    VirtualAddress: u32,
    /// The size of the initialized data on disk, in bytes.
    SizeOfRawData: u32,
    /// A file pointer to the first page within the COFF file.
    PointerToRawData: u32,
    /// A file pointer to the beginning of the relocation entries for the section.
    PointerToRelocations: u32,
    /// A file pointer to the beginning of the line-number entries for the section.
    PointerToLinenumbers: u32,
    /// The number of relocation entries for the section.
    NumberOfRelocations: u16,
    /// The number of line-number entries for the section.
    NumberOfLinenumbers: u16,
    /// The characteristics of the image.
    Characteristics: u32,
};

/// PE Export Directory.
pub const IMAGE_EXPORT_DIRECTORY = extern struct {
    /// Reserved, must be 0.
    Characteristics: u32,
    /// The time and date that the export data was created.
    TimeDateStamp: u32,
    /// The major version number.
    MajorVersion: u16,
    /// The minor version number.
    MinorVersion: u16,
    /// The address of the ASCII string that contains the name of the DLL.
    Name: u32,
    /// The starting ordinal number for exports in this image.
    Base: u32,
    /// The number of entries in the export address table.
    NumberOfFunctions: u32,
    /// The number of entries in the name pointer table.
    NumberOfNames: u32,
    /// The address of the export address table, relative to the image base.
    AddressOfFunctions: u32,
    /// The address of the export name pointer table, relative to the image base.
    AddressOfNames: u32,
    /// The address of the ordinal table, relative to the image base.
    AddressOfNameOrdinals: u32,
};

/// PE Import Descriptor.
pub const IMAGE_IMPORT_DESCRIPTOR = extern struct {
    /// The RVA of the import lookup table.
    OriginalFirstThunk: u32,
    /// The stamp that is set to zero until the image is bound.
    TimeDateStamp: u32,
    /// The index of the first forwarder reference.
    ForwarderChain: u32,
    /// The address of an ASCII string that contains the name of the DLL.
    Name: u32,
    /// The RVA of the import address table.
    FirstThunk: u32,
};

/// PE Thunk Data (32-bit).
pub const IMAGE_THUNK_DATA32 = extern struct {
    /// Union of possible thunk data.
    u1: extern union {
        /// RVA to forwarder string.
        ForwarderString: u32,
        /// RVA to function.
        Function: u32,
        /// Ordinal number.
        Ordinal: u32,
        /// RVA to IMAGE_IMPORT_BY_NAME.
        AddressOfData: u32,
    },
};

/// PE Import By Name entry.
pub const IMAGE_IMPORT_BY_NAME = extern struct {
    /// An index into the export name pointer table.
    Hint: u16,
    // Name follows (null-terminated string)
};

/// PE Base Relocation Block Header.
pub const IMAGE_BASE_RELOCATION = extern struct {
    /// The RVA of the image block.
    VirtualAddress: u32,
    /// The size of the relocation block, in bytes.
    SizeOfBlock: u32,
};

/// A helper struct to cleanly encapsulate PE parsing and metadata extraction.
pub const PEParser = struct {
    /// The raw byte data of the PE file.
    data: []u8,
    /// Offset to the IMAGE_NT_HEADERS32.
    nt_headers_offset: usize,
    /// Parsed section headers.
    sections: []IMAGE_SECTION_HEADER,

    /// Errors that can occur during PE parsing.
    pub const Error = error{
        /// The provided data buffer is too small to contain the expected headers.
        BufferTooSmall,
        /// The DOS magic number "MZ" was not found.
        InvalidDOSSignature,
        /// The PE signature "PE\0\0" was not found.
        InvalidPESignature,
        UnsupportedArchitecture,
        InvalidImageBase,
        /// Memory allocation failed.
        OutOfMemory,
    };

    /// Parses a PE file from the given raw data buffer.
    /// Validates MZ and PE signatures and extracts section headers.
    pub fn parse(allocator: std.mem.Allocator, data: []u8) Error!PEParser {
        if (data.len < @sizeOf(IMAGE_DOS_HEADER)) return error.BufferTooSmall;

        const dos_header_ptr: *align(1) const IMAGE_DOS_HEADER = @ptrCast(data.ptr);
        if (dos_header_ptr.e_magic != IMAGE_DOS_SIGNATURE) return error.InvalidDOSSignature;

        // The second bound is computed in usize: e_lfanew is a u32 from the
        // file, and adding the header size in u32 wraps for a value near
        // 0xFFFFFFFF, so the check would pass and the cast below would read a
        // header from an arbitrary offset.
        if (dos_header_ptr.e_lfanew >= data.len or @as(usize, dos_header_ptr.e_lfanew) + @sizeOf(IMAGE_NT_HEADERS32) > data.len) {
            return error.BufferTooSmall;
        }

        const nt_headers_ptr: *align(1) const IMAGE_NT_HEADERS32 = @ptrCast(data.ptr + @as(usize, @intCast(dos_header_ptr.e_lfanew)));
        if (nt_headers_ptr.Signature != IMAGE_NT_SIGNATURE) return error.InvalidPESignature;
        // PE32+ stores ImageBase at a different offset; never interpret it as PE32.
        if (nt_headers_ptr.FileHeader.Machine != 0x14c or nt_headers_ptr.OptionalHeader.Magic != 0x10b) return error.UnsupportedArchitecture;
        if (nt_headers_ptr.OptionalHeader.ImageBase & 0xfff != 0) return error.InvalidImageBase;
        // SizeOfOptionalHeader normally equals @sizeOf(IMAGE_OPTIONAL_HEADER32)
        // (224). A larger forgery shifts the section table past the claimed
        // optional header into whatever follows, so the copied headers would
        // not be the ones the header describes; a smaller one truncates the
        // fields read above. Reject anything but the exact PE32 size.
        if (nt_headers_ptr.FileHeader.SizeOfOptionalHeader != @sizeOf(IMAGE_OPTIONAL_HEADER32)) return error.UnsupportedArchitecture;

        const num_sections = nt_headers_ptr.FileHeader.NumberOfSections;
        // Bound the headers before allocating: NumberOfSections is a raw u16
        // from the file, and a short file claiming 65535 sections would
        // otherwise cost a 2.5 MB allocation before the check rejects it.
        const section_headers_offset = @as(usize, @intCast(dos_header_ptr.e_lfanew)) + @sizeOf(u32) + @sizeOf(IMAGE_FILE_HEADER) + nt_headers_ptr.FileHeader.SizeOfOptionalHeader;
        const section_headers_end = section_headers_offset + @as(usize, num_sections) * @sizeOf(IMAGE_SECTION_HEADER);
        if (section_headers_end > data.len) return error.BufferTooSmall;

        const sections_array = allocator.alloc(IMAGE_SECTION_HEADER, num_sections) catch return error.OutOfMemory;
        errdefer allocator.free(sections_array);

        const sections_ptr: [*]align(1) const IMAGE_SECTION_HEADER = @ptrCast(data.ptr + section_headers_offset);

        for (0..num_sections) |i| {
            sections_array[i] = sections_ptr[i];
        }

        return PEParser{
            .data = data,
            .nt_headers_offset = @as(usize, @intCast(dos_header_ptr.e_lfanew)),
            .sections = sections_array,
        };
    }

    /// Frees the section headers array.
    pub fn deinit(self: *PEParser, allocator: std.mem.Allocator) void {
        allocator.free(self.sections);
    }

    /// Returns a pointer to the IMAGE_NT_HEADERS32.
    pub fn getNtHeaders(self: *const PEParser) *align(1) const IMAGE_NT_HEADERS32 {
        return @ptrCast(self.data.ptr + self.nt_headers_offset);
    }

    /// Returns the section headers parse copied out of the file.
    pub fn getSectionHeaders(self: *const PEParser) []IMAGE_SECTION_HEADER {
        return self.sections;
    }
};

/// Canonical definition of a resource directory.
/// Re-exported from pe_resources.zig.
pub const IMAGE_RESOURCE_DIRECTORY = @import("pe_resources.zig").IMAGE_RESOURCE_DIRECTORY;
/// Canonical definition of a resource directory entry.
/// Re-exported from pe_resources.zig.
pub const IMAGE_RESOURCE_DIRECTORY_ENTRY = @import("pe_resources.zig").IMAGE_RESOURCE_DIRECTORY_ENTRY;
/// Canonical definition of a resource data entry.
/// Re-exported from pe_resources.zig.
pub const IMAGE_RESOURCE_DATA_ENTRY = @import("pe_resources.zig").IMAGE_RESOURCE_DATA_ENTRY;

// Tests

const testing = @import("std").testing;

test "parse: rejects data smaller than the DOS header" {
    const data = [_]u8{ 'M', 'Z', 0, 0 };
    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, @constCast(&data)));
}

test "parse: rejects truncated section header table" {
    // Build a minimal PE whose NumberOfSections claims more headers than
    // the buffer holds; parse must fail cleanly instead of reading OOB.
    // Layout: DOS header at 0, NT headers at 64 (248 bytes), one section
    // header slot's worth of slack after that.
    var buf: [64 + @sizeOf(IMAGE_NT_HEADERS32) + @sizeOf(IMAGE_SECTION_HEADER)]u8 align(8) = undefined;
    @memset(&buf, 0);

    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;

    const nt: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.OptionalHeader.Magic = 0x10b;
    nt.FileHeader.NumberOfSections = 2; // only room for one header
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32);

    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf));
}

test "parse: rejects a SizeOfOptionalHeader that is not the PE32 size" {
    // A forged size shifts the section table parse copies from; only the
    // exact PE32 optional-header size keeps header and sections in agreement.
    var buf: [512]u8 align(8) = undefined;
    @memset(&buf, 0);
    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.OptionalHeader.Magic = 0x10b;
    nt.FileHeader.NumberOfSections = 1;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32) + 16;
    try testing.expectError(error.UnsupportedArchitecture, PEParser.parse(testing.allocator, &buf));
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32) - 16;
    try testing.expectError(error.UnsupportedArchitecture, PEParser.parse(testing.allocator, &buf));
}

test "parse: accepts well-formed minimal PE" {
    var buf: [512]u8 align(8) = undefined;
    @memset(&buf, 0);

    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;

    const nt: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.OptionalHeader.Magic = 0x10b;
    nt.FileHeader.NumberOfSections = 1;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32);
    nt.OptionalHeader.ImageBase = 0x400000;
    nt.OptionalHeader.AddressOfEntryPoint = 0x1000;

    // The sole section header sits right after the NT headers; fill its
    // identifying fields so the assertions below prove parse copied that
    // header, not merely that it allocated a 1-element array.
    const section_offset = 64 + @sizeOf(IMAGE_NT_HEADERS32);
    const section: *align(1) IMAGE_SECTION_HEADER = @ptrCast(&buf[section_offset]);
    section.Name = [_]u8{ '.', 't', 'e', 'x', 't', 0, 0, 0 };
    section.Misc.VirtualSize = 0x234;
    section.VirtualAddress = 0x1000;
    section.SizeOfRawData = 0x200;
    section.PointerToRawData = 0x400;
    section.Characteristics = IMAGE_SCN_CNT_CODE;

    var parser = try PEParser.parse(testing.allocator, &buf);
    defer parser.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), parser.sections.len);
    try testing.expectEqual(@as(usize, 64), parser.nt_headers_offset);
    try testing.expectEqualSlices(u8, &.{ '.', 't', 'e', 'x', 't', 0, 0, 0 }, &parser.sections[0].Name);
    try testing.expectEqual(@as(u32, 0x234), parser.sections[0].Misc.VirtualSize);
    try testing.expectEqual(@as(u32, 0x1000), parser.sections[0].VirtualAddress);
    try testing.expectEqual(@as(u32, 0x200), parser.sections[0].SizeOfRawData);
    try testing.expectEqual(@as(u32, 0x400), parser.sections[0].PointerToRawData);
    try testing.expectEqual(@as(u32, IMAGE_SCN_CNT_CODE), parser.sections[0].Characteristics);
    // getNtHeaders must resolve to the header parse actually validated.
    try testing.expectEqual(@as(u32, 0x400000), parser.getNtHeaders().OptionalHeader.ImageBase);
    try testing.expectEqual(@as(u32, 0x1000), parser.getNtHeaders().OptionalHeader.AddressOfEntryPoint);
    try testing.expectEqual(@as(u16, 1), parser.getNtHeaders().FileHeader.NumberOfSections);
    // parse copies section headers into its own allocation, independent of
    // the input buffer: mutating the source must not change the copy, and
    // the copy must not alias the buffer. (There is no getSectionHeaders
    // accessor; parse fills `sections` itself and callers read it directly.
    // Untagged unions have no equality, so compare the backing pointers.)
    @as(*align(1) IMAGE_SECTION_HEADER, @ptrCast(&buf[section_offset])).Misc.VirtualSize = 0x999;
    try testing.expectEqual(@as(u32, 0x234), parser.sections[0].Misc.VirtualSize);
    try testing.expect(@intFromPtr(parser.sections.ptr) != @intFromPtr(&buf[section_offset]));
}

test "parse: rejects e_lfanew values that wrap the NT-header end bound" {
    // e_lfanew near u32 max: computing e_lfanew + size in u32 wraps to a
    // small offset that would pass the bound, then cast the header from an
    // arbitrary (here: wrapped) offset. The usize bound must reject every
    // near-max value against a small buffer, before either signature read.
    for ([_]u32{ 0xFFFFFFFF, 0xFFFFFFF0, 0xFFFFF000, 0xFFFFFF00 }) |lfanew| {
        var buf: [64]u8 align(8) = undefined;
        @memset(&buf, 0);
        const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
        dos.e_magic = IMAGE_DOS_SIGNATURE;
        dos.e_lfanew = lfanew;
        try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf));
    }
}

test "parse: rejects a section count whose header table overflows the buffer" {
    // NumberOfSections is a raw u16: 65535 claims a table far past the
    // buffer. Parse must reject on the bound, before allocating for it.
    var buf: [512]u8 align(8) = undefined;
    @memset(&buf, 0);
    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x14c;
    nt.OptionalHeader.Magic = 0x10b;
    nt.FileHeader.NumberOfSections = 65535;
    nt.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32);
    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf));
}

test "parse: rejects data one byte short of the NT headers and of the section table" {
    // Boundary: exactly enough bytes succeeds (above); one short fails.
    // NT-header boundary.
    var buf: [64 + @sizeOf(IMAGE_NT_HEADERS32) - 1]u8 align(8) = undefined;
    @memset(&buf, 0);
    const dos1: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos1.e_magic = IMAGE_DOS_SIGNATURE;
    dos1.e_lfanew = 64;
    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf));

    // Section-table boundary: headers fit, the one claimed section does not.
    var buf2: [64 + @sizeOf(IMAGE_NT_HEADERS32) + @sizeOf(IMAGE_SECTION_HEADER) - 1]u8 align(8) = undefined;
    @memset(&buf2, 0);
    const dos2: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf2));
    dos2.e_magic = IMAGE_DOS_SIGNATURE;
    dos2.e_lfanew = 64;
    const nt2: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf2[64..].ptr));
    nt2.Signature = IMAGE_NT_SIGNATURE;
    nt2.FileHeader.Machine = 0x14c;
    nt2.OptionalHeader.Magic = 0x10b;
    nt2.FileHeader.NumberOfSections = 1;
    nt2.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32);
    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf2));
    // One more byte (a complete section header) is accepted.
    var buf3: [64 + @sizeOf(IMAGE_NT_HEADERS32) + @sizeOf(IMAGE_SECTION_HEADER)]u8 align(8) = undefined;
    @memset(&buf3, 0);
    const dos3: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf3));
    dos3.e_magic = IMAGE_DOS_SIGNATURE;
    dos3.e_lfanew = 64;
    const nt3: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf3[64..].ptr));
    nt3.Signature = IMAGE_NT_SIGNATURE;
    nt3.FileHeader.Machine = 0x14c;
    nt3.OptionalHeader.Magic = 0x10b;
    nt3.FileHeader.NumberOfSections = 1;
    nt3.FileHeader.SizeOfOptionalHeader = @sizeOf(IMAGE_OPTIONAL_HEADER32);
    var parser = try PEParser.parse(testing.allocator, &buf3);
    defer parser.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), parser.sections.len);
}

test "parse: rejects a buffer without the MZ signature" {
    const data = [_]u8{ 'X', 'Y' } ++ (@as([62]u8, @splat(0)));
    try testing.expectError(error.InvalidDOSSignature, PEParser.parse(testing.allocator, @constCast(&data)));
}

test "parse: rejects an e_lfanew pointing past the buffer" {
    // DOS header valid, but the NT headers would start beyond the data.
    var buf: [64]u8 align(8) = undefined;
    @memset(&buf, 0);

    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 128;

    try testing.expectError(error.BufferTooSmall, PEParser.parse(testing.allocator, &buf));
}

test "parse: rejects a wrong NT signature" {
    // Valid DOS header whose e_lfanew points at a non-PE signature.
    var buf: [64 + @sizeOf(IMAGE_NT_HEADERS32)]u8 align(8) = undefined;
    @memset(&buf, 0);

    const dos: *IMAGE_DOS_HEADER = @ptrCast(@alignCast(&buf));
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;

    const nt: *IMAGE_NT_HEADERS32 = @ptrCast(@alignCast(buf[64..].ptr));
    nt.Signature = 0x454C4946; // "FILE" — plausible garbage, not "PE\0\0"

    try testing.expectError(error.InvalidPESignature, PEParser.parse(testing.allocator, &buf));
}

test "parse: rejects PE32+ and unaligned image bases before mapping" {
    var buf = @as([512]u8, @splat(0));
    const dos: *align(1) IMAGE_DOS_HEADER = @ptrCast(&buf);
    dos.e_magic = IMAGE_DOS_SIGNATURE;
    dos.e_lfanew = 64;
    const nt: *align(1) IMAGE_NT_HEADERS32 = @ptrCast(buf[64..].ptr);
    nt.Signature = IMAGE_NT_SIGNATURE;
    nt.FileHeader.Machine = 0x8664;
    nt.OptionalHeader.Magic = 0x20b;
    try testing.expectError(error.UnsupportedArchitecture, PEParser.parse(testing.allocator, &buf));
    nt.FileHeader.Machine = 0x14c;
    nt.OptionalHeader.Magic = 0x10b;
    nt.OptionalHeader.ImageBase = 1;
    try testing.expectError(error.InvalidImageBase, PEParser.parse(testing.allocator, &buf));
}

/// Stack size to reserve for the main guest thread when its PE header asks
/// for less than `minimum`, and the cap the reserve is honoured up to. The
/// WASM combined buffer laid the guest stack out at a fixed 64KB regardless
/// of the header, so a PE reserving the usual 1MB overflowed into the image
/// below it (the interpreter only checks the buffer bounds, so the clobber
/// was silently in-bounds) and `_chkstk` against zero TEB bounds never
/// fired. The cap keeps a forged multi-gigabyte reserve from eating the
/// heap the layout exists for; the TEB bounds tell the guest where the real
/// edge is regardless, because the buffer is allocated at the cap.
///
/// `reserve` is the header's `SizeOfStackReserve`; 0 means the header was
/// never filled in (some linkers write 0 stack fields) and the minimum
/// stands.
pub fn guestStackReserve(reserve: u32) u32 {
    const minimum: u32 = 64 * 1024;
    const maximum: u32 = 16 * 1024 * 1024;
    if (reserve == 0) return minimum;
    return @min(@max(reserve, minimum), maximum);
}

/// Guest heap bytes to reserve in the WASM combined buffer. Mirrors
/// `guestStackReserve`: the header's `SizeOfHeapReserve` floored and capped,
/// 0 (unfilled header) taking the floor. The floor is the 128 MiB the child
/// spawn path already proved LINK.EXE needs (its default header asks for far
/// less, so honouring the header alone at the floor would regress spawn);
/// the cap is the 512 MiB the main path reserved unconditionally, kept as
/// the ceiling paired with the 2 GiB WASM max so a forged reserve cannot
/// crowd out the image. A PE asking for more than the cap still gets the
/// cap: its header reserve is a hint the loader honours up to the address
/// space, not a promise the combined buffer can always keep.
pub fn guestHeapReserve(reserve: u32) u32 {
    const minimum: u32 = 128 * 1024 * 1024;
    const maximum: u32 = 512 * 1024 * 1024;
    if (reserve == 0) return minimum;
    return @min(@max(reserve, minimum), maximum);
}

test "guestHeapReserve honours the header between its floor and cap" {
    // 0 and any small header take the proved floor, never below it.
    try testing.expectEqual(@as(u32, 128 * 1024 * 1024), guestHeapReserve(0));
    try testing.expectEqual(@as(u32, 128 * 1024 * 1024), guestHeapReserve(1024 * 1024));
    try testing.expectEqual(@as(u32, 256 * 1024 * 1024), guestHeapReserve(256 * 1024 * 1024));
    try testing.expectEqual(@as(u32, 512 * 1024 * 1024), guestHeapReserve(0xFFFFFFFF));
}

test "guestStackReserve honours the header between its floor and cap" {
    // 0 is an unfilled header, not a request for no stack.
    try testing.expectEqual(@as(u32, 64 * 1024), guestStackReserve(0));
    try testing.expectEqual(@as(u32, 64 * 1024), guestStackReserve(4096));
    try testing.expectEqual(@as(u32, 1024 * 1024), guestStackReserve(1024 * 1024));
    try testing.expectEqual(@as(u32, 16 * 1024 * 1024), guestStackReserve(0xFFFFFFFF));
}
