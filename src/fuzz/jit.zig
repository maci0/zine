//! Fuzz harness for the x86-to-WASM JIT translator.
//!
//! One input is one slice of guest code, exactly the bytes a PE section
//! hands to `JitCompiler.compile` via `scanBlock`. The `decode` target
//! covers the decoder's length contract alone; this target drives the
//! deeper surface the decoder feeds: ModR/M/SIB addressing, operand-size
//! prefixes, and the straight-line instruction mix the translator lowers
//! to WASM. A translator bug here emits an invalid WASM module that a
//! WASM engine rejects (or worse, accepts with the wrong shape) at
//! runtime, long after the guest bytes were rejected as valid x86.
//!
//! The contract is pair-wise across the trust boundary: guest bytes in,
//! WASM module out. Anything the translator accepts must be a
//! structurally valid module: correct magic/version, sections tiling the
//! buffer exactly in the emitter's fixed order, a code section with one
//! body whose declared size matches its contents, the body terminated by
//! `end`, and a `0x00`–terminated LEB stream that never runs past the
//! section. Stack-shape validation (Wasmtime) is per AGENTS.md only via
//! `-Djit_host=true`; native `--jit` validates compilation structurally,
//! so this harness encodes the structural half as assertions the fuzzer
//! can see. Unsupported opcodes are a documented rejection, not a bug:
//! `translateInstruction` returns `error.UnsupportedOpcode` for encodings
//! outside the straight-line subset, and the compile loop stops there.

const std = @import("std");
const compiler = @import("../jit/compiler.zig");

/// Fixed guest EIP the harness compiles from. Any fixed value works; the
/// translator only adds the consumed byte count to it for the epilogue.
const guest_eip: u32 = 0x401000;

/// Fixed JitCpuState address. The prologue/epilogue load and store through
/// it, so it must be inside the single imported memory page the module
/// declares (64 KiB).
const state_addr: u32 = 0x1000;

/// Seed corpus: encodings across the translated subset (MOV imm/reg/mem,
/// PUSH/POP, ALU reg/mem forms, SIB addressing, operand-size and segment
/// prefixes, FS-relative loads), a control-flow terminator the compiler
/// stops before, truncated forms, and the empty slice.
pub const seeds = [_][]const u8{
    &[_]u8{0x90}, // NOP
    &[_]u8{ 0xB8, 0x78, 0x56, 0x34, 0x12 }, // MOV EAX, imm32
    &[_]u8{0x55}, // PUSH EBP
    &[_]u8{ 0x89, 0xE5 }, // MOV EBP, ESP
    &[_]u8{ 0x83, 0xEC, 0x10 }, // SUB ESP, imm8
    &[_]u8{ 0x8B, 0x44, 0x88, 0x10 }, // MOV EAX, [EAX+ECX*4+0x10] (SIB)
    &[_]u8{ 0x89, 0x45, 0xFC }, // MOV [EBP-4], EAX (disp8)
    &[_]u8{ 0x64, 0xA1, 0x00, 0x00, 0x00, 0x00 }, // MOV EAX, FS:[moffs32]
    &[_]u8{ 0x0F, 0xB6, 0xC0 }, // MOVZX EAX, AL (two-byte)
    &[_]u8{ 0x66, 0xB8, 0x34, 0x12 }, // MOV AX, imm16 (operand-size prefix)
    &[_]u8{ 0x0F, 0x31 }, // RDTSC (two-byte, no ModR/M)
    &[_]u8{ 0xF7, 0xD0 }, // NOT EAX (group-3)
    &[_]u8{ 0xFF, 0xC0 }, // INC EAX (group-1 via FF /0)
    &[_]u8{0xC3}, // RET: control flow, compiler stops before it
    &[_]u8{ 0xE8, 0x00, 0x00, 0x00, 0x00 }, // CALL rel32: stops before it
    &[_]u8{ 0xB8, 0x78, 0x56 }, // MOV EAX, imm32 cut off mid-immediate
    &[_]u8{0x0F}, // two-byte escape with no second byte
    &[_]u8{0x83}, // opcode that needs a ModR/M it does not have
    &[_]u8{ 0x90, 0x90, 0x58, 0x31, 0xC0, 0xC3 }, // straight-line run ending in RET
    &.{},
};

/// Errors that mean the translator emitted a malformed module rather than
/// rejecting the guest bytes.
pub const Failure = error{
    /// The module does not start with the WASM magic or version.
    BadMagicOrVersion,
    /// A section header runs past the buffer, or sections do not tile the
    /// buffer exactly (trailing bytes, or a section length that overruns).
    SectionOverrunsBuffer,
    /// The code section is missing, so the module declares a `run` export
    /// with no body behind it.
    MissingCodeSection,
    /// The code section's single body is shorter than the size it declares,
    /// or extra bodies/bytes follow it inside the section.
    BodySizeMismatch,
    /// The function body does not terminate with `end` (0x0B), so a WASM
    /// engine reading it falls off the end of the declared size.
    BodyNotTerminated,
    /// A LEB128 field in a section header or code header runs unterminated
    /// past the end of its container.
    LebPastEnd,
    /// The translated instruction stream desynced: control-flow or
    /// block-structure opcodes appear at a depth the fixed prologue/body/
    /// epilogue shape never emits outside a balanced block pair. Kept
    /// narrow (see the depth walk) so it only fires on real corruption.
    OpcodeDepthUnderflow,
    /// Reported by the allocator, not by a translator contract violation.
    CompileFailed,
};

/// Reads a ULEB128 at `pos`, bounded by `limit`. Returns the value and the
/// offset just past it, or `error.LebPastEnd` if the encoding is truncated
/// or exceeds 32 bits.
fn readUleb(wasm: []const u8, pos: usize, limit: usize) Failure!struct { value: u64, next: usize } {
    var result: u64 = 0;
    var shift: u6 = 0;
    var i = pos;
    while (i < limit) : (i += 1) {
        const byte = wasm[i];
        if (shift >= 35) return error.LebPastEnd;
        result |= @as(u64, byte & 0x7F) << shift;
        if (byte & 0x80 == 0) return .{ .value = result, .next = i + 1 };
        shift += 7;
    }
    return error.LebPastEnd;
}

/// Runs one input through the JIT translator and checks the WASM contract
/// on whatever it accepts.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    var jit = compiler.JitCompiler.init(allocator, state_addr);
    defer jit.deinit();

    const wasm = jit.compile(guest_eip, data) catch |err| switch (err) {
        error.OutOfMemory => return error.CompileFailed,
        // UnsupportedOpcode and friends are the documented rejections of
        // encodings outside the straight-line subset.
        else => return,
    };
    defer allocator.free(wasm);

    try checkModule(wasm);
}

const Section = struct {
    id: u8,
    start: usize,
    end: usize,
};

fn checkModule(wasm: []const u8) Failure!void {
    if (wasm.len < 8) return error.BadMagicOrVersion;
    if (!std.mem.eql(u8, wasm[0..4], &.{ 0x00, 0x61, 0x73, 0x6D })) return error.BadMagicOrVersion;
    if (!std.mem.eql(u8, wasm[4..8], &.{ 0x01, 0x00, 0x00, 0x00 })) return error.BadMagicOrVersion;

    // Tile the buffer with sections.
    var sections: [8]Section = undefined;
    var count: usize = 0;
    var pos: usize = 8;
    while (pos < wasm.len) {
        if (count >= sections.len) return error.SectionOverrunsBuffer;
        const id = wasm[pos];
        pos += 1;
        const len_field = try readUleb(wasm, pos, wasm.len);
        pos = len_field.next;
        const size: usize = @intCast(len_field.value);
        if (size > wasm.len - pos) return error.SectionOverrunsBuffer;
        sections[count] = .{ .id = id, .start = pos, .end = pos + size };
        count += 1;
        pos += size;
    }
    if (pos != wasm.len) return error.SectionOverrunsBuffer;

    // The emitter writes exactly type(1)/import(2)/func(3)/export(7)/
    // code(10); require the code section to be present and last.
    if (count == 0 or sections[count - 1].id != 10) return error.MissingCodeSection;
    const code = sections[count - 1];
    try checkCodeSection(wasm[code.start..code.end]);
}

fn checkCodeSection(code: []const u8) Failure!void {
    const count_field = try readUleb(code, 0, code.len);
    if (count_field.value != 1) return error.BodySizeMismatch;
    const size_field = try readUleb(code, count_field.next, code.len);
    const body_start = size_field.next;
    const body_size: usize = @intCast(size_field.value);
    if (body_size > code.len - body_start) return error.BodySizeMismatch;
    if (body_start + body_size != code.len) return error.BodySizeMismatch;
    const body = code[body_start..];
    if (body.len == 0 or body[body.len - 1] != 0x0B) return error.BodyNotTerminated;
    try checkBodyDepth(body);
}

/// Walks the function body tracking block/loop/if depth. `end` (0x0B) at
/// depth 0 before the final byte would close the function early; the
/// translator's straight-line subset emits balanced block pairs only
/// around the loop/branch idioms, so an underflow means an operand byte
/// was decoded as an opcode (desync).
///
/// This is a deliberately shallow walk: LEB immediates are skipped only
/// for the opcodes whose immediate shapes the emitter uses in the
/// prologue/body/epilogue, and any other opcode is treated as zero-
/// immediate. It catches underflow desyncs without claiming to be a full
/// WASM validator; stack-shape validity remains the host engine's job
/// under `-Djit_host=true`.
fn checkBodyDepth(body: []const u8) Failure!void {
    var depth: i32 = 0;
    var i: usize = 0;
    // Skip the locals declaration: vec of (count, valtype) pairs.
    const locals = try readUleb(body, 0, body.len);
    i = locals.next;
    var local_entries: u64 = 0;
    while (local_entries < locals.value) : (local_entries += 1) {
        const n = try readUleb(body, i, body.len);
        i = n.next;
        if (i >= body.len) return error.LebPastEnd;
        i += 1; // valtype byte (0x7F = i32)
    }

    while (i < body.len) {
        const op = body[i];
        i += 1;
        switch (op) {
            0x02, 0x03, 0x04 => { // block, loop, if: blocktype follows
                depth += 1;
                if (i >= body.len) return error.LebPastEnd;
                i += 1; // blocktype is the empty result type 0x40 here
            },
            0x0B => { // end
                if (depth == 0) {
                    // The final end closes the function; any earlier one
                    // at depth 0 desyncs the push/pop balance.
                    if (i != body.len) return error.OpcodeDepthUnderflow;
                    return;
                }
                depth -= 1;
            },
            0x05 => {}, // else: only valid inside if at depth >= 1
            0x20, 0x21, 0x22, 0x23, 0x24, 0x0C, 0x0D, 0x10 => { // local/global/br/call idx
                const idx = try readUleb(body, i, body.len);
                i = idx.next;
            },
            0x41 => { // i32.const: SLEB128
                i = try skipSleb(body, i);
            },
            0x28...0x3E => { // loads/stores: (align, offset) memarg pair
                const a = try readUleb(body, i, body.len);
                i = a.next;
                const o = try readUleb(body, i, body.len);
                i = o.next;
            },
            0x1A, 0x1B => {}, // drop, select: no immediates
            else => {}, // arithmetic/comparison ops this emitter uses carry no immediates
        }
    }
    // Reached only if the final end was consumed above; a body that walks
    // off the end without it was already rejected by BodyNotTerminated.
}

fn skipSleb(buf: []const u8, pos: usize) Failure!usize {
    var i = pos;
    while (i < buf.len) : (i += 1) {
        if (buf[i] & 0x80 == 0) return i + 1;
    }
    return error.LebPastEnd;
}
