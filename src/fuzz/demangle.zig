//! Fuzz harness for the MSVC name demangler behind
//! `UnDecorateSymbolName` in `src/win32/imagehlp.zig`.
//!
//! One input is one decorated symbol name exactly as a guest PE supplies
//! it (an export name, or the argv entry `UNDNAME` falls back to): the
//! `?name@@<cc><ret><params>@Z` shape the demangler recognizes, or anything
//! else, which passes through verbatim. Guest chosen names reach a fixed
//! 1024-byte scratch buffer and a 512-byte parameter scratch; the contract
//! checked here is the one the stub relies on when it copies the result
//! into the guest's output buffer:
//!
//! - a demangled result is a slice of the scratch buffer, ends with `)`,
//!   and opens with a rendered return type: impossible compositions
//!   (a length past the scratch, bytes from past the written prefix) fail;
//! - a verbatim result is the input itself;
//! - a long parameter list, a long leaf, and boundary type codes are the
//!   shapes that stress both scratch buffers.
//!
//! The wrapper `demangleMsNameForFuzz` returns the scratch slice directly,
//! so a composition that writes past the scratch is read back through the
//! result length instead of crashing the harness: in a safe build the
//! write itself panics (a failure), and the result-length check catches
//! release-mode overflow of the compose guard.

const std = @import("std");
const imagehlp = @import("../win32/imagehlp.zig");

/// Seed corpus: well-formed names in every calling convention the demangler
/// spells, a qualified name, an explicit-`void` and an unterminated
/// parameter list, unknown type and calling-convention codes, a name too
/// short to recognize, and the boundary shapes: params filling the
/// parameter scratch and a leaf long enough to push the composed length
/// against the output scratch.
pub const seeds = [_][]const u8{
    "?foo@@YGHH@Z", // __stdcall int foo(int) in MSVC spelling
    "?foo@@YAHXZ", // explicit void parameter
    "?foo@@YAHH", // unterminated: no @Z
    "?foo@@YAHQZ", // unknown type code Q
    "?foo@@ZAHH@Z", // unknown calling convention Z
    "?ns@foo@@YAXH@Z", // qualified name: leaf is foo
    "?f@@YAXV@Z",
    "?foo@@YAH@Z", // empty parameter list
    "?foo@@", // no signature after @@
    "?f",
    "plain_name",
    "",
    // Parameter scratch boundary: 60 int params render past 100 bytes.
    "?f@@GHAHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH@Z",
    // Long leaf plus a long parameter list against the output scratch.
    "?ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff@@GHAHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH@Z",
    // Long leaf plus long params: composed length crosses the output scratch
    // unless the guard reserves the rendered parameter list too.
    "?ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff@@GHAHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH@Z",
};

/// Errors that mean the demangler broke its stated contract.
pub const Failure = error{
    /// A result that is neither the input verbatim nor a demangled
    /// composition inside the scratch buffer.
    ResultNotInScratch,
    /// A demangled composition does not end with `)`, or its first type
    /// word is not one the type table spells.
    CompositionMalformed,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

const rendered_types = [_][]const u8{ "void", "char", "signed char", "unsigned char", "short", "unsigned short", "int", "unsigned int", "long", "unsigned long", "float", "double", "long double" };

/// Runs one input through the demangler and checks the composition
/// contract. Unrecognized input is not a failure: it passes through
/// verbatim, which the stub documents. Only a result that escapes the
/// scratch buffer or a malformed composition is a failure.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;
    var scratch: [1024]u8 = @splat(0xEE);
    const result = imagehlp.demangleMsNameForFuzz(data, &scratch);

    // Verbatim passthrough: the result is the input itself.
    if (result.ptr == data.ptr and result.len == data.len) return;

    // Demangled: a slice of the scratch, opening on a rendered type and
    // closing on `)`.
    const base = @intFromPtr(&scratch);
    const at = @intFromPtr(result.ptr);
    if (at < base or at + result.len > base + scratch.len) return error.ResultNotInScratch;
    if (result.len == 0 or result[result.len - 1] != ')') return error.CompositionMalformed;
    var opens_on_type = false;
    for (rendered_types) |text| {
        if (std.mem.startsWith(u8, result, text)) {
            opens_on_type = true;
            break;
        }
    }
    if (!opens_on_type) return error.CompositionMalformed;
    // The scratch past the written prefix must still hold the sentinel:
    // a composition that overran its guard but copied within the buffer
    // overwrote bytes inside the result, which the shape checks above
    // catch; one that ran past the scratch length already failed.
    for (scratch[result.len..]) |b| {
        if (b != 0xEE) return error.ResultNotInScratch;
    }
}
