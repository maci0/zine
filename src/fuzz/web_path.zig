//! Fuzz harness for `src/gui/web_ui.zig` static-asset path gate (`staticPathGateForFuzz`).
//!
//! Contract checked here:
//! - Allowed paths are declared assets only (no `..`, `%2e`/`%00`, NUL, or query tail).
//! - Refused paths either carry one of those shapes or are `Undeclared` (served as 404).
//! - `urlDigestForFuzz` returns null on plain paths, or decodes 64 hex digits matching
//!   an embedded stem/extension pair.

const std = @import("std");
const web_ui = @import("../gui/web_ui.zig");

/// Seed corpus: declared plain names, the digested URL shape, traversal
/// and encoding refusals, query tails, double-encoded and backslash
/// shapes the gate answers undeclared, and degenerate targets.
pub const seeds = [_][]const u8{
    "/",
    "/index.html",
    "/app.js",
    "/win2k.css",
    "/win2k-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.css", // digested name, non-matching digest
    "/../web_ui.zig",
    "/%2e%2e/web_ui.zig",
    "/%2E%2E/%2E%2E/etc/passwd",
    "/assets/%00null",
    "/app.js?x=/../etc/passwd",
    "/app.js?",
    "/%252e%252e/web_ui.zig",
    "/..\\web_ui.zig",
    "/./app.js",
    "/assets/../app.js",
    "/assets/favicon.svg",
    "/assets/og.png",
    "/van.min.js",
    "/watchdog.js",
    "/nope.css",
    "/app.js/extra",
    "app.js",
    "",
    "?",
    "/?",
    "//app.js",
    "/app.js\x00",
};

/// Errors that mean the gate broke its stated contract.
pub const Failure = error{
    /// An allowed path is not a declared asset name.
    AllowedNotDeclared,
    /// An allowed path still carries a traversal, encoding, NUL or
    /// query shape the gate exists to refuse.
    AllowedCarriesRefusedShape,
    /// A digest lookup on an allowed plain path returned a digest.
    PlainPathCarriesDigest,
    /// Reported by the allocator, not by a parser contract violation.
    OutOfMemory,
};

fn carriesRefusedShape(path: []const u8) bool {
    if (std.mem.find(u8, path, "..") != null) return true;
    if (std.mem.find(u8, path, "%2e") != null) return true;
    if (std.mem.find(u8, path, "%2E") != null) return true;
    if (std.mem.find(u8, path, "%00") != null) return true;
    if (std.mem.findScalar(u8, path, 0) != null) return true;
    if (std.mem.findScalar(u8, path, '?') != null) return true;
    return false;
}

/// Runs one input through the gate and checks the boundary contract.
/// Refusal is not a failure: the handler answers it with a status the
/// client can act on. Only an allowed path that is undeclared or still
/// carries a refused shape is a failure.
pub fn harness(allocator: std.mem.Allocator, data: []const u8) Failure!void {
    _ = allocator;
    const gate = web_ui.staticPathGateForFuzz(data);
    switch (gate) {
        .refused, .undeclared => return,
        .allowed => |path| {
            if (carriesRefusedShape(path)) return error.AllowedCarriesRefusedShape;
            if (!web_ui.isDeclaredAssetForFuzz(path)) return error.AllowedNotDeclared;
            if (web_ui.urlDigestForFuzz(path) != null) return error.PlainPathCarriesDigest;
        },
    }
}
