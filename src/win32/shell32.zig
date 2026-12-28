//! SHELL32.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const stubs = @import("shell32/shell.zig");
const browse = @import("shell32/browse.zig");
const extract = @import("shell32/extract.zig");
const ord = @import("ordinals.zig").SHELL32;
const stub_args = @import("shared.zig").stub_args;
const answering = @import("shared.zig").answering;
const failing = @import("shared.zig").failing; // where 0 is success

const E_NOTIMPL = 0x80004001;

/// The exports by name, shared with the standalone DLL. CommandLineToArgvW is
/// not among them: it needs the LocalAlloc of the embedded KERNEL32.
pub const exports = .{
    .{ "ShellExecuteA", failing(6, 31) }, // SE_ERR_NOASSOC; above 32 is success
    .{ "DragFinish", stub_args(1) },
    .{ "DragAcceptFiles", stub_args(2) },
    .{ "DragQueryFileA", stub_args(4) },
    .{ "DragQueryFileW", stub_args(4) },
    .{ "SHGetFileInfoA", &stubs.SHGetFileInfoA },
    .{ "SHGetPathFromIDListA", &browse.SHGetPathFromIDListA },
    .{ "SHBrowseForFolderA", &browse.SHBrowseForFolderA },
    .{ "ExtractIconA", &extract.ExtractIconA },
    .{ "ExtractIconExA", &extract.ExtractIconExA },
    .{ "ExtractIconExW", &extract.ExtractIconExW },
    .{ "SHGetMalloc", &extract.SHGetMalloc },
    .{ "SHChangeNotify", stub_args(4) },
    .{ "Shell_NotifyIconA", answering(2, 1, .{}) }, // TRUE
    .{ "ShellAboutA", &stubs.ShellAboutA },
    .{ "ShellAboutW", &stubs.ShellAboutW },
    .{ "SHAppBarMessage", stub_args(2) },
    .{ "ShellExecuteW", failing(6, 31) }, // SE_ERR_NOASSOC; above 32 is success
    .{ "ExtractIconW", &extract.ExtractIconW },
    .{ "Shell_NotifyIconW", answering(2, 1, .{}) }, // TRUE
    .{ "SHGetSpecialFolderPathW", stub_args(4) },
    // --- Unsuffixed name aliases + additional SHELL32 stubs ---
    .{ "SHGetPathFromIDList", &browse.SHGetPathFromIDListA },
    .{ "SHGetSpecialFolderLocation", &stubs.SHGetSpecialFolderLocation },
    .{ "SHBrowseForFolder", &browse.SHBrowseForFolderA },
    .{ "ShellExecuteExA", stub_args(1) },
    .{ "SHFileOperationA", failing(1, 120) }, // ERROR_CALL_NOT_IMPLEMENTED
    .{ "SHFileOperationW", failing(1, 120) },
    .{ "FindExecutableA", stub_args(3) },
    .{ "FindExecutableW", stub_args(3) },
    .{ "SHAddToRecentDocs", stub_args(2) },
    .{ "SHBrowseForFolderW", &browse.SHBrowseForFolderW },
    .{ "SHCreateDirectoryExW", &@import("kernel32/path.zig").SHCreateDirectoryExW },
    .{ "ShellExecuteExW", stub_args(1) },
    .{ "SHGetDataFromIDListW", failing(5, E_NOTIMPL) },
    .{ "SHGetDesktopFolder", failing(1, E_NOTIMPL) },
    .{ "SHGetFileInfoW", &stubs.SHGetFileInfoW },
    .{ "SHGetFolderPathW", failing(5, E_NOTIMPL) },
    .{ "SHGetPathFromIDListW", &browse.SHGetPathFromIDListW },
};

/// Registers SHELL32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "SHELL32.dll";
    try environment.addBuiltinExportComptime(m, "CommandLineToArgvW", CommandLineToArgvW);
    try environment.addBuiltinExportComptime(m, ord.SHGetSpecialFolderPath, stub_args(4));
    try environment.addBuiltinExportComptime(m, ord.SHRestricted, stub_args(1));
    try environment.addBuiltinExportComptime(m, ord.RunFileDlg, @import("shell32/run.zig").RunFileDlg);
    try environment.addBuiltinExportComptime(m, ord.SHGetNewLinkInfoW, stub_args(5));
    try environment.addBuiltinExportComptime(m, ord.LinkWindow_RegisterClass, LinkWindow_RegisterClass);
    try environment.addBuiltinExports(m, exports);
}

/// "Link Window" is a system class of zine's.
fn LinkWindow_RegisterClass() callconv(w32cc.WINAPI) i32 {
    return 1;
}

/// Splits a command line into arguments. Returns their addresses in one block
/// with the strings, for LocalFree, and stores their number at `pNumArgs`. An
/// empty line stands for the path of the running program.
/// Implementation status: Fully implemented
pub fn CommandLineToArgvW(lpCmdLine: usize, pNumArgs: ?*align(1) i32) callconv(w32cc.WINAPI) ?*anyopaque {
    const process = @import("kernel32/process.zig");
    const x86_memory = @import("../x86/memory.zig");
    const set_last_error = @import("kernel32/error.zig").SetLastError;
    const count = pNumArgs orelse {
        set_last_error(87); // ERROR_INVALID_PARAMETER
        return null;
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const block = split: {
        var args: std.ArrayList([]const u8) = .empty;
        const wide_line = trace.c_span_w(lpCmdLine);
        if (wide_line.len == 0) {
            var path: [1024]u8 = undefined;
            args.append(arena, arena.dupe(u8, process.moduleFileName(0, &path).?) catch break :split null) catch break :split null;
        } else {
            const line = std.unicode.wtf16LeToWtf8Alloc(arena, wide_line) catch break :split null;
            const split = process.splitProgram(line);
            args.append(arena, split.program) catch break :split null;
            @import("msvcrt/process.zig").appendCrtArgs(arena, &args, split.args) catch break :split null;
        }
        const pointers_len = (args.items.len + 1) * 4;
        var size = pointers_len;
        for (args.items) |arg| size += (arg.len + 1) * 2;
        const memory = @import("kernel32/mem.zig").LocalAlloc(0, size) orelse break :split null;
        const bytes: [*]align(4) u8 = @ptrCast(@alignCast(memory));
        const pointers: [*]u32 = @ptrCast(bytes);
        const units: []u16 = @as([*]u16, @ptrCast(bytes))[0 .. size / 2];
        var at = pointers_len / 2;
        for (args.items, pointers) |arg, *pointer| {
            pointer.* = @intCast(x86_memory.hostToGuest(@intFromPtr(&units[at])));
            at += std.unicode.wtf8ToWtf16Le(units[at..], arg) catch unreachable; // It came from WTF-16.
            units[at] = 0;
            at += 1;
        }
        pointers[args.items.len] = 0;
        count.* = @intCast(args.items.len);
        break :split memory;
    };
    if (block == null) set_last_error(8); // ERROR_NOT_ENOUGH_MEMORY
    return block;
}

test "CommandLineToArgvW takes the arguments a command line was built from" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const process = @import("kernel32/process.zig");
    const texts = [_]?[*:0]const u8{ "Z:\\my dir\\a.exe", "", "a b", "a\"b", "a\\", "a b\\", "a\\\\\"b", "\u{20AC}" };
    var line: [128]u8 = undefined;
    const len = process.writeCommandLine(&line, &texts);
    var wide: [128]u16 = undefined;
    wide[try std.unicode.utf8ToUtf16Le(&wide, line[0..len])] = 0;
    var count: i32 = 0;
    const args: [*]const u32 = @ptrCast(@alignCast(CommandLineToArgvW(@intFromPtr(&wide), &count).?));
    defer _ = @import("kernel32/mem.zig").LocalFree(@ptrCast(@constCast(args)));
    try std.testing.expectEqual(texts.len, @as(usize, @intCast(count)));
    try std.testing.expectEqual(0, args[texts.len]);
    for (texts, args) |text, arg| {
        var buf: [32]u8 = undefined;
        const got = buf[0..std.unicode.wtf16LeToWtf8(&buf, trace.c_span_w(arg))];
        try std.testing.expectEqualStrings(std.mem.span(text.?), got);
    }
}
