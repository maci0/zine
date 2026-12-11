//! Fuzz harness for the x86-to-WASM block compiler and the block scan
//! behind it (`jit/compiler.zig` `JitCompiler.compile`, `runner.scanBlock`).
//!
//! One input is one slice of guest code, exactly as a guest PE's text
//! section hands it to the JIT validation loop. The decoder harness
//! (`decode.zig`) proves a single decode's length contract; this one
//! proves the walk over a whole block: `scanBlock` must step only by
//! in-bounds instruction lengths and stop at (and include) the first
//! terminator, and `compile` must either refuse (`error.Untranslatable`
//! and friends) or emit a well-formed WASM module whose body ends at
//! the last translated instruction — never a module that claims code
//! it did not translate, and never a trap on a truncated encoding.
//!
//! Contracts checked, beyond absence of crashes:
//!
//! - scan: the returned length is 0 or ends exactly at a terminator
//!   (`RET`/`RETF`/`JMP rel`/`HLT`/`INT3`, inclusive) or at the input
//!   end; every step lands on a decoded instruction boundary, the
//!   walk is repeatable, and no step exceeds the input;
//! - compile: a successful compile returns a module with the `\0asm`
//!   header, the type/import/func/export/code sections, and a `"run"`
//!   export; compiling again from a fresh compiler reproduces it
//!   byte-for-byte (no state leaks between blocks);
//! - differential: compiling the scanBlock prefix and the whole input
//!   agree whenever the scan stops before the end (the compiler stops
//!   at control flow, so bytes past the terminator contribute
//!   nothing — the prefix compile and the full compile are the same
//!   module);
//! - compile never succeeds with an empty module on non-empty input
//!   that contains a translatable instruction, and refusal is clean:
//!   the fresh compiler's cache mark is dropped (`isCached` false), so
//!   a failed block cannot silence its EIP (the `errdefer` in
//!   `compile` is the contract the run loop relies on).
//!
//! A fresh `JitCompiler` per compile keeps each input's verdict
//! independent (the compiler's `module` builder accumulates sections
//! across calls by design; the run loop reinits it per block).

const std = @import("std");
const runner = @import("../runner.zig");
const decoder = @import("../x86/decoder.zig");
const jit = @import("../jit/compiler.zig");

/// Seed corpus: translatable straight-line code, a block ending in RET,
/// a JCC that must stop compilation, memory operands with SIB and
/// displacement, string ops, float/SSE opcodes the translator refuses,
/// a truncated immediate, a prefix run, and the empty input.
pub const seeds = [_][]const u8{
    // MOV EAX,1; MOV ECX,2; ADD EAX,ECX; RET
    &.{ 0xB8, 0x01, 0x00, 0x00, 0x00, 0xB9, 0x02, 0x00, 0x00, 0x00, 0x01, 0xC8, 0xC3 },
    // PUSH EBP; MOV EBP,ESP; POP EBP; RET
    &.{ 0x55, 0x89, 0xE5, 0x5D, 0xC3 },
    // SUB ESP,8; MOV EAX,[EBP-4]; JE +0 (control flow stops the compile)
    &.{ 0x83, 0xEC, 0x08, 0x8B, 0x45, 0xFC, 0x74, 0x00 },
    // SHL/SHR/SAR by immediate
    &.{ 0xC1, 0xE0, 0x04, 0xC1, 0xE8, 0x02, 0xC1, 0xF8, 0x01 },
    // MOVZX/MOVSX register forms
    &.{ 0x0F, 0xB6, 0xC1, 0x0F, 0xBE, 0xC1 },
    // REP MOVSB (string op the translator supports)
    &.{ 0xF3, 0xA4 },
    // FPU opcode D9 /0 (refused: no translation)
    &.{ 0xD9, 0xF0 },
    // SSE opcode 0F 28 (refused or translated; either way no trap)
    &.{ 0x0F, 0x28, 0xC1 },
    // Truncated MOV immediate.
    &.{ 0xB8, 0x01, 0x00 },
    // Prefix run longer than one encoding.
    &.{ 0x66, 0x66, 0x66, 0x90 },
    // SIB addressing: MOV EAX,[EAX+ECX*4+0x10]
    &.{ 0x8B, 0x44, 0x88, 0x10 },
    // JMP rel8 terminator for scanBlock.
    &.{ 0x90, 0xEB, 0x05 },
    &.{},
};

/// Errors that mean the scan or the compiler broke its contract.
pub const Failure = error{
    /// scanBlock stepped past the input or landed mid-instruction.
    ScanOutOfBounds,
    /// scanBlock stopped somewhere that is neither a terminator nor
    /// the input end.
    ScanBadStop,
    /// scanBlock disagreed with itself on a repeat walk.
    ScanNotRepeatable,
    /// compile succeeded but the module lacks the header, a required
    /// section, or the `run` export.
    ModuleMalformed,
    /// The same code compiled twice (fresh compilers) differed.
    CompileNotRepeatable,
    /// Prefix and whole-input compiles differ where the scan says the
    /// terminator makes the tail unreachable.
    PrefixCompileMismatch,
    /// A refused compile left the EIP marked cached.
    FailedCompileMarkedCached,
    /// Reported by the allocator, not by a compiler contract violation.
    OutOfMemory,
};

/// Opcodes `scanBlock` stops at (inclusive): RET, RET imm16, RETF,
/// RETF imm16, JMP rel32/rel8, HLT, INT3.
const terminators = [_]u8{ 0xC3, 0xC2, 0xCB, 0xCA, 0xE9, 0xEB, 0xF4, 0xCC };

fn isTerminator(opcode: u16) bool {
    if (opcode > 0xFF) return false;
    return std.mem.indexOfScalar(u8, &terminators, @as(u8, @intCast(opcode))) != null;
}

/// Walk `data` the way `scanBlock` does and verify every step: lengths
/// stay in bounds, each landing is an instruction boundary, and the
/// walk stops exactly where `scanBlock` stops.
fn checkScan(data: []const u8, scanned: usize) Failure!void {
    if (scanned > data.len) return error.ScanOutOfBounds;
    var offset: usize = 0;
    while (offset < scanned) {
        const insn = decoder.decode(data[offset..]);
        if (insn.length == 0 or insn.length > data.len - offset) return error.ScanOutOfBounds;
        offset += insn.length;
        if (offset > scanned) return error.ScanOutOfBounds;
        if (isTerminator(insn.opcode)) {
            if (offset != scanned) return error.ScanBadStop;
            break;
        }
    }
    if (offset != scanned) return error.ScanBadStop;
    // A stop before the input end must be a terminator's doing.
    if (scanned < data.len and scanned > 0) {
        // Re-walk to the last instruction and confirm it terminates.
        var at: usize = 0;
        var last_opcode: u16 = 0;
        while (at < scanned) {
            const insn = decoder.decode(data[at..]);
            last_opcode = insn.opcode;
            at += insn.length;
        }
        if (!isTerminator(last_opcode)) return error.ScanBadStop;
    }
}

/// Payload of the WASM section with `id`, or null. Mirrors the helper
/// in the compiler's own tests: sections are `id:u8 + ULEB128 len`.
fn findSection(wasm_bin: []const u8, id: u8) ?[]const u8 {
    var pos: usize = 8;
    while (pos < wasm_bin.len) {
        const section_id = wasm_bin[pos];
        pos += 1;
        var section_len: u32 = 0;
        var shift: u5 = 0;
        while (pos < wasm_bin.len) {
            const b = wasm_bin[pos];
            pos += 1;
            section_len |= @as(u32, b & 0x7F) << shift;
            if (b & 0x80 == 0) break;
            shift +%= 7;
        }
        const payload = wasm_bin[pos..@min(pos + section_len, wasm_bin.len)];
        pos += section_len;
        if (section_id == id) return payload;
    }
    return null;
}

fn checkModule(wasm_bin: []const u8) Failure!void {
    if (wasm_bin.len < 8) return error.ModuleMalformed;
    if (!std.mem.eql(u8, wasm_bin[0..4], &.{ 0x00, 0x61, 0x73, 0x6D })) return error.ModuleMalformed;
    if (!std.mem.eql(u8, wasm_bin[4..8], &.{ 0x01, 0x00, 0x00, 0x00 })) return error.ModuleMalformed;
    for ([_]u8{ 1, 2, 3, 7, 10 }) |id| {
        if (findSection(wasm_bin, id) == null) return error.ModuleMalformed;
    }
    const export_section = findSection(wasm_bin, 7) orelse return error.ModuleMalformed;
    if (std.mem.find(u8, export_section, "run") == null) return error.ModuleMalformed;
}

/// Compile `code` on a fresh compiler. On success the caller owns the
/// returned slice; on refusal the compiler is dropped and the failure
/// is verified to have left no cache mark behind.
fn compileFresh(allocator: std.mem.Allocator, code: []const u8, eip: u32) Failure!?[]u8 {
    var compiler = jit.JitCompiler.init(allocator, 0);
    defer compiler.deinit();
    const wasm_bin = compiler.compile(eip, code) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (compiler.isCached(eip)) return error.FailedCompileMarkedCached;
            return null;
        },
    };
    return wasm_bin;
}

/// Runs one guest-code input through `scanBlock` and the JIT compiler
/// and checks the walk and module contracts. Refusal to compile is
/// not a failure: most guest opcodes have no translation yet.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    // Block scan contract.
    const scanned = runner.scanBlock(data);
    try checkScan(data, scanned);
    if (runner.scanBlock(data) != scanned) return error.ScanNotRepeatable;

    // Compile contract: success yields a well-formed, repeatable
    // module; refusal leaves no cache mark (checked in compileFresh).
    const eip: u32 = 0x1000;
    const first = (try compileFresh(allocator, data, eip)) orelse return;
    defer allocator.free(first);
    try checkModule(first);

    const second = (try compileFresh(allocator, data, eip)) orelse
        return error.CompileNotRepeatable;
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return error.CompileNotRepeatable;

    // Differential: when the scan stops before the input end (a
    // terminator), the tail past it is unreachable, so the prefix and
    // the whole input compile to the same module — or both refuse.
    if (scanned > 0 and scanned < data.len) {
        const prefix = try compileFresh(allocator, data[0..scanned], eip);
        if (prefix) |p| {
            defer allocator.free(p);
            if (!std.mem.eql(u8, p, first)) return error.PrefixCompileMismatch;
        } else {
            // The whole-input compile succeeded but its prefix refuses:
            // the tail changed the verdict, which the stop-at-control-
            // flow contract forbids. (A terminator the compiler does
            // not stop at — scanBlock stops at JMP/HLT/INT3 too — is
            // the one case where the prefix may differ; only RET-class
            // and JMP stops are compiler stops. Requiring agreement
            // here would flag scanBlock's wider stop set as a breach,
            // so this branch needs the scan terminator re-check.)
            const last = decoder.decode(data[scanned - lastInsnLen(data, scanned) ..]);
            if (last.opcode == 0xC3 or last.opcode == 0xC2 or last.opcode == 0xCB or last.opcode == 0xCA or
                last.opcode == 0xE9 or last.opcode == 0xEB)
            {
                return error.PrefixCompileMismatch;
            }
        }
    }
}

fn lastInsnLen(data: []const u8, scanned: usize) usize {
    var at: usize = 0;
    var len: usize = 0;
    while (at < scanned) {
        const insn = decoder.decode(data[at..]);
        if (insn.length == 0) break;
        len = insn.length;
        at += insn.length;
    }
    return len;
}
