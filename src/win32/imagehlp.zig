//! IMAGEHLP.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");

/// Every export, shared with the standalone DLL.
pub const exports = .{
    .{ "UnDecorateSymbolName", &stub_UnDecorateSymbolName },
};

/// Registers IMAGEHLP.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    try environment.addBuiltinExports("IMAGEHLP.dll", exports);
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
        else => null,
    };
}

/// Demangles a global function, `?name@Inner@Outer@@Y<convention><return
/// type><parameter types>`, whose list is `X` for none or ends with `@`, or with
/// `Z` for an ellipsis; a last `Z` stands for no exception specification.
/// Anything else is returned verbatim.
fn demangleMsName(name: []const u8, out: *[1024]u8) []const u8 {
    if (name.len < 4 or name[0] != '?') return name;
    const sep = std.mem.findPos(u8, name, 1, "@@") orelse return name;
    const sig = name[sep + 2 ..];
    if (sig.len < 5 or sig[0] != 'Y') return name;
    // The second letter of each pair is the exported (__saveregs) variant.
    const convention = switch (sig[1]) {
        'A', 'B' => "__cdecl",
        'C', 'D' => "__pascal",
        'E', 'F' => "__thiscall",
        'G', 'H' => "__stdcall",
        'I', 'J' => "__fastcall",
        else => return name,
    };
    var writer: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
    writer.print("{s} {s} ", .{ msTypeName(sig[2]) orelse return name, convention }) catch return name;
    // The innermost name comes first.
    var pieces = std.mem.splitBackwardsScalar(u8, name[1..sep], '@');
    while (pieces.next()) |piece| {
        // Operators and back references are spelled with `?` and digits.
        if (piece.len == 0 or !(std.ascii.isAlphabetic(piece[0]) or piece[0] == '_')) return name;
        writer.print("{s}{s}", .{ piece, if (pieces.index == null) "(" else "::" }) catch return name;
    }
    const params = sig[3..];
    if (std.mem.eql(u8, params, "XZ")) {
        writer.writeAll("void") catch return name;
    } else for (params, 0..) |code, i| {
        if (i > 0 and code == '@' and std.mem.eql(u8, params[i..], "@Z")) break;
        if (i > 0) writer.writeByte(',') catch return name;
        if (std.mem.eql(u8, params[i..], "ZZ")) {
            writer.writeAll("...") catch return name;
            break;
        }
        if (code == 'X') return name;
        writer.writeAll(msTypeName(code) orelse return name) catch return name;
    } else return name;
    writer.writeByte(')') catch return name;
    return writer.buffered();
}

test "UnDecorateSymbolName spells global functions as undname does" {
    var out: [1024]u8 = undefined;
    for ([_][2][]const u8{
        .{ "?foo@@YGHH@Z", "int __stdcall foo(int)" },
        .{ "?foo@@YAXXZ", "void __cdecl foo(void)" },
        .{ "?f@Bar@ns@@YIGDN@Z", "unsigned short __fastcall ns::Bar::f(char,double)" },
        .{ "?log@@YAHHZZ", "int __cdecl log(int,...)" },
        .{ "?get@Bar@@QAEHXZ", "?get@Bar@@QAEHXZ" }, // a member function
        .{ "??0Bar@@YAHXZ", "??0Bar@@YAHXZ" },
        .{ "?foo@@YAHHX@Z", "?foo@@YAHHX@Z" },
        .{ "?foo@@YAHH", "?foo@@YAHH" },
    }) |case| try std.testing.expectEqualStrings(case[1], demangleMsName(case[0], &out));
}
