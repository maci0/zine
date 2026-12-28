//! WASM binary emitter.
//!
//! This module provides the `Buffer` and `WasmModule` structs for
//! programmatically constructing WebAssembly binary modules. It handles
//! section generation and LEB128 encoding of integers.

const std = @import("std");
const wasm = @import("wasm.zig");
const GuestMemory = @import("../x86/memory.zig").GuestMemory;

/// A simple byte buffer that supports LEB128 encoding.
pub const Buffer = struct {
    /// The allocator used for the buffer's backing storage.
    allocator: std.mem.Allocator,
    /// The raw bytes in the buffer.
    bytes: std.ArrayList(u8),
    /// Open `block`, `loop` and `if` constructs, when it holds a function body.
    depth: u32 = 0,
    /// Guest address of the x86 instruction being translated.
    eip: u32 = 0,
    /// Memory whose bounds and write protection the emitted accesses check;
    /// unchecked when null. Must outlive the compiled code's use.
    memory: ?*const GuestMemory = null,

    /// Initializes a new, empty Buffer.
    pub fn init(allocator: std.mem.Allocator) Buffer {
        return .{
            .allocator = allocator,
            .bytes = .empty,
        };
    }

    /// Frees all memory associated with the buffer.
    pub fn deinit(self: *Buffer) void {
        self.bytes.deinit(self.allocator);
    }

    /// Resets the buffer length to zero while retaining its heap capacity.
    pub fn clearRetainingCapacity(self: *Buffer) void {
        self.bytes.clearRetainingCapacity();
    }

    /// Appends a single byte to the buffer.
    pub fn append(self: *Buffer, byte: u8) !void {
        try self.bytes.append(self.allocator, byte);
    }

    /// Appends a slice of bytes to the buffer.
    pub fn appendSlice(self: *Buffer, slice: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, slice);
    }

    /// Appends a 32-bit unsigned integer in ULEB128 encoding.
    pub fn appendUleb128(self: *Buffer, value: u32) !void {
        var v = value;
        while (true) {
            const byte: u8 = @truncate(v & 0x7F);
            v >>= 7;
            if (v == 0) {
                try self.append(byte);
                break;
            } else {
                try self.append(byte | 0x80);
            }
        }
    }

    /// Appends a 32-bit signed integer in ILEB128 encoding.
    pub fn appendIleb128(self: *Buffer, value: i32) !void {
        var v = value;
        var more = true;
        while (more) {
            var byte: u8 = @truncate(@as(u32, @bitCast(v)) & 0x7F);
            v >>= 7;
            const sign_bit_set = (byte & 0x40) != 0;

            if ((v == 0 and !sign_bit_set) or (v == -1 and sign_bit_set)) {
                more = false;
            } else {
                byte |= 0x80;
            }
            try self.append(byte);
        }
    }

    /// Appends a WASM opcode byte to the buffer.
    pub fn appendOpcode(self: *Buffer, op: wasm.Opcode) !void {
        try self.append(@backingInt(op));
        switch (op) {
            .block, .loop, .if_ => self.depth += 1,
            .end => self.depth -|= 1, // the last one closes the function
            else => {},
        }
    }

    /// Opens a `block`, `loop` or `if` that yields no value.
    pub fn open(self: *Buffer, op: wasm.Opcode) !void {
        try self.appendOpcode(op);
        try self.append(@backingInt(wasm.BlockType.void));
    }

    /// Appends `local.get index`.
    pub fn localGet(self: *Buffer, index: u32) !void {
        try self.appendOpcode(.local_get);
        try self.appendUleb128(index);
    }

    /// Appends `local.set index`.
    pub fn localSet(self: *Buffer, index: u32) !void {
        try self.appendOpcode(.local_set);
        try self.appendUleb128(index);
    }

    /// Appends `local.tee index`.
    pub fn localTee(self: *Buffer, index: u32) !void {
        try self.appendOpcode(.local_tee);
        try self.appendUleb128(index);
    }

    /// Appends `i32.const value`.
    pub fn i32Const(self: *Buffer, value: i32) !void {
        try self.appendOpcode(.i32_const);
        try self.appendIleb128(value);
    }

    /// Appends `i32.const value` followed by the binary operator `op`.
    pub fn opConst(self: *Buffer, op: wasm.Opcode, value: i32) !void {
        try self.i32Const(value);
        try self.appendOpcode(op);
    }

    /// Appends a load or store with its memarg; `log2_align` is the exponent
    /// the format stores (2 for a 4-byte access).
    pub fn memOp(self: *Buffer, op: wasm.Opcode, log2_align: u32, offset: u32) !void {
        try self.appendOpcode(op);
        try self.appendUleb128(log2_align);
        try self.appendUleb128(offset);
    }
};

/// A builder for a complete WASM binary module.
pub const WasmModule = struct {
    /// The allocator used for all module sections.
    allocator: std.mem.Allocator,
    /// The Type section (section ID 1).
    type_section: Buffer,
    /// The Import section (section ID 2).
    import_section: Buffer,
    /// The Function section (section ID 3).
    func_section: Buffer,
    /// The Export section (section ID 7).
    export_section: Buffer,
    /// The Code section (section ID 10).
    code_section: Buffer,
    /// Reusable final module output buffer (retained across `reset()` calls).
    out: Buffer,

    /// Initializes a new WasmModule builder.
    pub fn init(allocator: std.mem.Allocator) WasmModule {
        return .{
            .allocator = allocator,
            .type_section = Buffer.init(allocator),
            .import_section = Buffer.init(allocator),
            .func_section = Buffer.init(allocator),
            .export_section = Buffer.init(allocator),
            .code_section = Buffer.init(allocator),
            .out = Buffer.init(allocator),
        };
    }

    /// Frees all memory associated with the builder's sections.
    pub fn deinit(self: *WasmModule) void {
        self.type_section.deinit();
        self.import_section.deinit();
        self.func_section.deinit();
        self.export_section.deinit();
        self.code_section.deinit();
        self.out.deinit();
    }

    /// Clears all sections while retaining their backing buffers for reuse
    /// across compiled blocks.
    pub fn reset(self: *WasmModule) void {
        self.type_section.clearRetainingCapacity();
        self.import_section.clearRetainingCapacity();
        self.func_section.clearRetainingCapacity();
        self.export_section.clearRetainingCapacity();
        self.code_section.clearRetainingCapacity();
        self.out.clearRetainingCapacity();
    }

    fn uleb128Size(value: u32) usize {
        var v = value;
        var n: usize = 1;
        while (v >= 0x80) {
            v >>= 7;
            n += 1;
        }
        return n;
    }

    fn sectionEncodedSize(content: *const Buffer) usize {
        const len = content.bytes.items.len;
        if (len == 0) return 0;
        return 1 + uleb128Size(@as(u32, @intCast(len))) + len;
    }

    fn encodedSize(self: *const WasmModule) usize {
        return wasm.magic.len + wasm.version.len +
            sectionEncodedSize(&self.type_section) +
            sectionEncodedSize(&self.import_section) +
            sectionEncodedSize(&self.func_section) +
            sectionEncodedSize(&self.export_section) +
            sectionEncodedSize(&self.code_section);
    }

    fn writeUleb128Slice(dst: []u8, pos: *usize, value: u32) void {
        var v = value;
        while (true) {
            const byte: u8 = @truncate(v & 0x7F);
            v >>= 7;
            if (v == 0) {
                dst[pos.*] = byte;
                pos.* += 1;
                break;
            }
            dst[pos.*] = byte | 0x80;
            pos.* += 1;
        }
    }

    fn writeSectionSlice(dst: []u8, pos: *usize, id: wasm.SectionId, content: *const Buffer) void {
        const items = content.bytes.items;
        if (items.len == 0) return;
        dst[pos.*] = @backingInt(id);
        pos.* += 1;
        writeUleb128Slice(dst, pos, @as(u32, @intCast(items.len)));
        @memcpy(dst[pos.*..][0..items.len], items);
        pos.* += items.len;
    }

    fn writeModuleBytes(self: *const WasmModule, dst: []u8) void {
        var pos: usize = 0;
        @memcpy(dst[pos..][0..wasm.magic.len], &wasm.magic);
        pos += wasm.magic.len;
        @memcpy(dst[pos..][0..wasm.version.len], &wasm.version);
        pos += wasm.version.len;
        writeSectionSlice(dst, &pos, .type_, &self.type_section);
        writeSectionSlice(dst, &pos, .import, &self.import_section);
        writeSectionSlice(dst, &pos, .func, &self.func_section);
        writeSectionSlice(dst, &pos, .export_, &self.export_section);
        writeSectionSlice(dst, &pos, .code, &self.code_section);
    }

    /// Finalizes the module into the reusable internal output buffer and
    /// returns a borrowed slice valid until the next `reset()`, `finishBorrowed()`,
    /// or `deinit()`. Performs zero allocations once capacity is warmed up.
    pub fn finishBorrowed(self: *WasmModule) ![]const u8 {
        const total_size = self.encodedSize();
        self.out.bytes.clearRetainingCapacity();
        try self.out.bytes.ensureTotalCapacity(self.allocator, total_size);
        self.out.bytes.items.len = total_size;
        self.writeModuleBytes(self.out.bytes.items);
        return self.out.bytes.items;
    }

    /// Finalizes the module and returns an owned copy of the complete WASM binary.
    /// The caller frees the returned slice.
    pub fn finish(self: *WasmModule) ![]u8 {
        const total_size = self.encodedSize();
        const dst = try self.allocator.alloc(u8, total_size);
        self.writeModuleBytes(dst);
        return dst;
    }
};
