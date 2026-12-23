//! SHELL32.dll registration.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const w32cc = @import("../calling_convention.zig");
const stubs = @import("shell32/shell.zig");
const ord = @import("ordinals.zig").SHELL32;

/// Registers SHELL32.dll functions with the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    const m = "SHELL32.dll";
    try environment.addBuiltinExportComptime(m, "ShellExecuteA", stubs.stub_ShellExecuteA);
    try environment.addBuiltinExportComptime(m, "DragFinish", stubs.stub_DragFinish);
    try environment.addBuiltinExportComptime(m, "DragAcceptFiles", stubs.stub_DragAcceptFiles);
    try environment.addBuiltinExportComptime(m, "DragQueryFileA", stubs.stub_DragQueryFileA);
    try environment.addBuiltinExportComptime(m, "DragQueryFileW", stubs.stub_DragQueryFileW);
    try environment.addBuiltinExportComptime(m, "SHGetFileInfoA", stubs.SHGetFileInfoA);
    try environment.addBuiltinExportComptime(m, "SHGetPathFromIDListA", stubs.stub_SHGetPathFromIDListA);
    try environment.addBuiltinExportComptime(m, "SHBrowseForFolderA", stubs.stub_SHBrowseForFolderA);
    try environment.addBuiltinExportComptime(m, "ExtractIconA", stubs.stub_ExtractIconA);
    try environment.addBuiltinExportComptime(m, "Shell_NotifyIconA", stubs.stub_Shell_NotifyIconA);
    try environment.addBuiltinExportComptime(m, "ShellAboutW", stubs.ShellAboutW);

    const kernel32 = @import("kernel32.zig");
    try environment.addBuiltinExportComptime(m, "SHAppBarMessage", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, ord.SHGetSpecialFolderPath, kernel32.stub_args4);
    try environment.addBuiltinExportComptime(m, "ShellExecuteW", stubs.stub_ShellExecuteA);
    try environment.addBuiltinExportComptime(m, "ExtractIconW", stubs.stub_ExtractIconA);
    try environment.addBuiltinExportComptime(m, "CommandLineToArgvW", CommandLineToArgvW);
    try environment.addBuiltinExportComptime(m, "Shell_NotifyIconW", stubs.stub_Shell_NotifyIconA);
    try environment.addBuiltinExportComptime(m, ord.SHRestricted, kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, ord.RunFileDlg, kernel32.stub_args6);
    try environment.addBuiltinExportComptime(m, "SHGetSpecialFolderPathW", kernel32.stub_args4);

    // --- Unsuffixed name aliases + additional SHELL32 stubs ---
    try environment.addBuiltinExportComptime(m, "SHGetPathFromIDList", stubs.stub_SHGetPathFromIDListA);
    try environment.addBuiltinExportComptime(m, "SHGetSpecialFolderLocation", stubs.SHGetSpecialFolderLocation);
    try environment.addBuiltinExportComptime(m, "SHBrowseForFolder", stubs.stub_SHBrowseForFolderA);
    try environment.addBuiltinExportComptime(m, "ShellExecuteExA", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "SHFileOperationA", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "FindExecutableA", kernel32.stub_args3);
    try environment.addBuiltinExportComptime(m, "FindExecutableW", kernel32.stub_args3);

    try environment.addBuiltinExportComptime(m, "SHAddToRecentDocs", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, "SHBrowseForFolderW", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "SHCreateDirectoryExW", @import("kernel32/path.zig").SHCreateDirectoryExW);
    try environment.addBuiltinExportComptime(m, "ShellExecuteExW", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "SHGetDataFromIDListW", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "SHGetDesktopFolder", kernel32.stub_args1);
    try environment.addBuiltinExportComptime(m, "SHGetFileInfoW", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "SHGetFolderPathW", kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, "SHGetPathFromIDListW", kernel32.stub_args2);
    try environment.addBuiltinExportComptime(m, ord.SHGetNewLinkInfoW, kernel32.stub_args5);
    try environment.addBuiltinExportComptime(m, ord.LinkWindow_RegisterClass, kernel32.stub_args0);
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
        const wide_line = if (lpCmdLine == 0) &[_]u16{} else trace.c_span_w(lpCmdLine);
        if (wide_line.len == 0) {
            var path: [1024]u16 = undefined;
            const len = process.GetModuleFileNameW(0, @intFromPtr(&path), path.len);
            args.append(arena, std.unicode.wtf16LeToWtf8Alloc(arena, path[0..len]) catch break :split null) catch break :split null;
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
