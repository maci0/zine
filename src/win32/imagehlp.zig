//! IMAGEHLP.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

/// Registers IMAGEHLP.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const imagehlp = "IMAGEHLP.dll";
    try environment.addBuiltinExportComptime(imagehlp, "UnDecorateSymbolName", stub_UnDecorateSymbolName);
}

/// Fuzz entry point: the demangler over caller-supplied scratch, so the
/// harness can sentinel-check the buffer past the written prefix.
pub const demangleMsNameForFuzz = demangleMsName;

fn stub_UnDecorateSymbolName(lpName_ptr: usize, lpOutput_ptr: usize, nSize: u32, Flags: u32) callconv(w32cc.WINAPI) u32 {
    _ = Flags;
    if (lpOutput_ptr == 0 or nSize == 0) return 0;
    var name: []const u8 = "";
    if (lpName_ptr != 0) {
        name = trace.c_span(lpName_ptr);
    }

    if (name.len == 0) {
        // Fall back to the last argv entry (UNDNAME calls with lpName on the
        // stack, but some callers pass null and expect argv[argc-1]).
        const msvcrt = @import("msvcrt/state.zig");
        if (msvcrt.global_argc > 1) {
            if (msvcrt.global_argv[@as(usize, @intCast(msvcrt.global_argc - 1))]) |last_arg| {
                // global_argv entries are HOST pointers — read without translation.
                name = trace.host_c_span(@intFromPtr(last_arg));
            }
        }
    }

    if (trace.enable_tracing) trace.print("IMAGEHLP: UnDecorateSymbolName('{s}', size={d})\n", .{ name, nSize });

    // Decode the decorated name; unrecognized names pass through verbatim.
    var out_buf: [1024]u8 = undefined;
    const result = demangleMsName(name, &out_buf);

    // lpOutput_ptr is a guest VA (usize param — not auto-translated).
    const out = @as([*]u8, @ptrFromInt(trace.addr(lpOutput_ptr)));
    const copy_len = @min(result.len, @as(usize, @intCast(nSize)) - 1);
    @memcpy(out[0..copy_len], result[0..copy_len]);
    out[copy_len] = 0;
    return @intCast(copy_len);
}

/// C spelling of one MSVC type code, or null when unrecognized.
fn msTypeName(code: u8) ?[]const u8 {
    return switch (code) {
        'X' => "void",
        'D' => "char",
        'C' => "signed char",
        'E' => "unsigned char",
        'F' => "short",
        'G' => "unsigned short",
        'H' => "int",
        'I' => "unsigned int",
        'J' => "long",
        'K' => "unsigned long",
        'M' => "float",
        'N' => "double",
        'O' => "long double",
        'A' => "int",
        else => null,
    };
}

/// Minimal MSVC name demangler for the common "?name@@..." form emitted by
/// MSVC 6-era tools. Handles the function signature alphabet (calling
/// convention + return type + parameter list terminated by "@Z"). Anything
/// unrecognized is returned verbatim so callers still get the decorated text.
fn demangleMsName(name: []const u8, out: *[1024]u8) []const u8 {
    if (name.len < 4 or name[0] != '?') return name;
    const sep = std.mem.findPos(u8, name, 1, "@@") orelse return name;
    const qualified = name[1..sep];
    const sig = name[sep + 2 ..];
    if (sig.len < 2) return name;

    const cc: []const u8 = switch (sig[0]) {
        'Y' => "__cdecl",
        'G' => "__stdcall",
        'Q' => "__pascal",
        'S' => "__thiscall",
        'J' => "__fastcall",
        else => return name,
    };

    // Leaf component of a qualified name (last '@'-separated piece).
    const leaf = if (std.mem.findScalarLast(u8, qualified, '@')) |at| qualified[at + 1 ..] else qualified;

    const ret = msTypeName(sig[1]) orelse return name;

    var params_buf: [511]u8 = undefined;
    var params: std.Io.Writer = .fixed(&params_buf);
    // Up to the "@Z" terminator or an explicit void parameter.
    for (sig[2..], 2..) |code, pos| {
        if (std.mem.startsWith(u8, sig[pos..], "@Z")) break;
        if (code == 'X') {
            params.writeAll("void") catch return name;
            break;
        }
        if (params.end > 0) params.writeAll(", ") catch return name;
        params.writeAll(msTypeName(code) orelse return name) catch return name;
    }
    if (params.end == 0) params.writeAll("void") catch unreachable;

    return std.mem.print(out[0 .. out.len - 1], "{s} {s} {s}({s})", .{ ret, cc, leaf, params.buffered() }) catch name;
}
