//! Win32 calling convention aliases.
//!
//! Lives at the tree root, not under `win32/`, because the loader
//! (`loader/env.zig`) and the x86 thunk layer (`x86/thunks.zig`) import
//! it too: root placement keeps lower layers from reaching into the
//! Win32 stub tree for a dependency-free leaf. `win32_dll_api` re-exports
//! it for the external-stub surface.

// Calling convention alias for Win32 API stubs.
//
// On native x86/x86_64 targets, this resolves to `std.lang.CallingConvention.winapi`
// (stdcall on x86, Win64 on x86_64).  On all other targets (WASM, ARM,
// RISC-V, etc.) where there is no stdcall convention, we fall back to `.c`.
//
// All Win32 API stubs should use `callconv(WINAPI)` instead of
// `callconv(.winapi)` to ensure cross-target compilation.

const std = @import("std");

const arch = @import("builtin").target.cpu.arch;

pub const WINAPI: std.lang.CallingConvention = if (arch == .x86 or arch == .x86_64)
    .winapi
else
    .c;

/// How a built-in stub receives its arguments and who pops them.
pub const Convention = enum {
    /// Caller pops (MSVCRT, MSVCP free functions).
    cdecl,
    /// Callee pops (WINAPI).
    stdcall,
    /// `this` in ECX, callee pops the stack arguments (C++ members). The stub
    /// declares `this` as its first parameter.
    thiscall,
};

/// The convention typed registration recorded for an export, when it did.
/// Dispatch reads this instead of re-deriving the split from DLL+name, so a
/// registration-time decision (thiscall members, variadic formatters) cannot
/// drift from what dispatch assumes.
pub fn registeredConvention(recorded: ?Convention, dll: []const u8, name: []const u8, is_thiscall: bool) Convention {
    if (recorded) |conv| return conv;
    // Raw/data exports carry no recorded convention; name derivation is the
    // only signal they have: thiscall when registered as one, otherwise
    // cdecl or stdcall by DLL and name.
    if (is_thiscall) return .thiscall;
    return if (isCdeclExport(dll, name)) .cdecl else .stdcall;
}

/// Fully implemented: USER32's variadic formatters use cdecl like the CRT.
pub fn isCdeclExport(dll: []const u8, name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(dll, "MSVCRT.dll") or std.ascii.startsWithIgnoreCase(dll, "MSVCP") or
        (std.ascii.eqlIgnoreCase(dll, "USER32.dll") and
            (std.mem.eql(u8, name, "wsprintfA") or std.mem.eql(u8, name, "wsprintfW")));
}

test "a recorded convention wins over name derivation at dispatch" {
    try std.testing.expectEqual(Convention.stdcall, registeredConvention(.stdcall, "USER32.dll", "wsprintfA", false));
    try std.testing.expectEqual(Convention.cdecl, registeredConvention(.cdecl, "USER32.dll", "wsprintfA", false));
    try std.testing.expectEqual(Convention.thiscall, registeredConvention(.thiscall, "MSVCP60.dll", "??0ostrstream@std@@QAE@PADHH@Z", true));
    try std.testing.expectEqual(Convention.cdecl, registeredConvention(null, "MSVCRT.dll", "sprintf", false));
    try std.testing.expectEqual(Convention.stdcall, registeredConvention(null, "KERNEL32.dll", "CreateFileA", false));
    try std.testing.expectEqual(Convention.thiscall, registeredConvention(null, "MSVCP60.dll", "??0ostrstream@std@@QAE@PADHH@Z", true));
}

test "only USER32 variadic formatters use caller stack cleanup" {
    try std.testing.expect(isCdeclExport("user32.dll", "wsprintfW"));
    try std.testing.expect(isCdeclExport("USER32.dll", "wsprintfA"));
    try std.testing.expect(!isCdeclExport("user32.dll", "wvsprintfW"));
    try std.testing.expect(!isCdeclExport("other.dll", "wsprintfA"));
    try std.testing.expect(isCdeclExport("msvcrt.dll", "sprintf"));
}

/// True when `name` is an MSVC-decorated non-static member function with the
/// __thiscall convention: after the qualified name's `@@` comes a member
/// access code (private, protected or public; plain or virtual), the `this`
/// cv-qualifier (A-D) and the convention code E.
pub fn isThiscallName(name: []const u8) bool {
    if (name.len == 0 or name[0] != '?') return false;
    var i: usize = 0;
    while (std.mem.findPos(u8, name, i, "@@")) |at| : (i = at + 1) {
        const rest = name[at + 2 ..];
        if (rest.len >= 3 and std.mem.findScalar(u8, "ABEFIJMNQRUV", rest[0]) != null and
            rest[1] >= 'A' and rest[1] <= 'D' and rest[2] == 'E') return true;
    }
    return false;
}

test "member functions decode as thiscall, free and static functions do not" {
    try std.testing.expect(isThiscallName("??0ostrstream@std@@QAE@PADHH@Z"));
    try std.testing.expect(isThiscallName("??1ostrstream@std@@UAE@XZ"));
    try std.testing.expect(isThiscallName("??6?$basic_ostream@DU?$char_traits@D@std@@@std@@QAEAAV01@K@Z"));
    try std.testing.expect(isThiscallName("?find@?$basic_string@DU?$char_traits@D@std@@V?$allocator@D@2@@std@@QBEIPBDI@Z"));
    try std.testing.expect(!isThiscallName("??6std@@YAAAV?$basic_ostream@DU?$char_traits@D@std@@@0@AAV10@PBD@Z"));
    try std.testing.expect(!isThiscallName("?setw@std@@YA?AU?$_Smanip@H@1@H@Z"));
    try std.testing.expect(!isThiscallName("?_Fpz@std@@3_JB"));
    try std.testing.expect(!isThiscallName("strlen"));
}
