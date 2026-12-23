const std = @import("std");
const runtime = @import("../../runtime.zig");
const trace = @import("../../trace.zig");
const w32cc = @import("../../calling_convention.zig");
const host_io = @import("../host_io.zig");
const log = @import("../../log.zig");
const fail = @import("error.zig").fail;
const ansi = @import("../../ansi.zig");
const text_utils = @import("../../text_utils.zig");

const ERROR_READ_FAULT = 30;
const ERROR_WRITE_FAULT = 29;

/// Retrieves the current input mode of a console's input buffer.
pub fn GetConsoleMode(hConsoleHandle: usize, lpMode: *u32) callconv(w32cc.WINAPI) i32 {
    _ = hConsoleHandle;
    lpMode.* = 0x0007; // ENABLE_PROCESSED_INPUT | ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT
    return 1;
}

/// Retrieves information about the specified console screen buffer.
pub fn GetConsoleScreenBufferInfo(hConsoleOutput: usize, info: *[11]u16) callconv(w32cc.WINAPI) i32 {
    _ = hConsoleOutput;
    if (trace.enable_tracing) trace.print("KERNEL32: GetConsoleScreenBufferInfo\n", .{});
    info[0] = 80; // dwSize.X
    info[1] = 300; // dwSize.Y
    info[2] = 0; // dwCursorPosition.X
    info[3] = 0; // dwCursorPosition.Y
    info[4] = 0x07; // wAttributes
    info[5] = 0; // srWindow.Left
    info[6] = 0; // srWindow.Top
    info[7] = 79; // srWindow.Right
    info[8] = 24; // srWindow.Bottom
    info[9] = 80; // dwMaximumWindowSize.X
    info[10] = 25; // dwMaximumWindowSize.Y
    return 1;
}

/// Reads character input from the console input buffer.
pub fn ReadConsoleW(hConsoleInput: usize, lpBuffer: [*]u16, nNumberOfCharsToRead: u32, lpNumberOfCharsRead: ?*u32, pInputControl: usize) callconv(w32cc.WINAPI) i32 {
    _ = hConsoleInput;
    _ = pInputControl;
    if (trace.enable_tracing) trace.print("KERNEL32: ReadConsoleW(max={d})\n", .{nNumberOfCharsToRead});

    const stdin = host_io.fileFromFd(0);
    var narrow_buf: [4096]u8 = undefined;
    const max_read = @min(nNumberOfCharsToRead, narrow_buf.len);
    const bytes_read = host_io.readFromFile(stdin, narrow_buf[0..max_read]) catch |err| {
        log.err("ReadConsoleW: reading up to {d} characters from stdin failed: {t}", .{ max_read, err });
        if (lpNumberOfCharsRead) |p| p.* = 0;
        return fail(ERROR_READ_FAULT);
    };

    // Host stdin is UTF-8; the guest buffer is UTF-16. Decoding through
    // utf8ToWide keeps multi-byte input (é, CJK, emoji) whole instead of
    // storing each UTF-8 byte as a separate code unit (mojibake).
    const wide_n = text_utils.utf8ToWide(narrow_buf[0..bytes_read], lpBuffer[0..nNumberOfCharsToRead]);
    if (lpNumberOfCharsRead) |p| p.* = @intCast(wide_n);
    return 1;
}

fn writeConsole(hConsoleOutput: usize, bytes: []const u8) i32 {
    const fd = @as(i32, @bitCast(@as(u32, @truncate(hConsoleOutput))));
    host_io.fileFromFd(fd).writeStreamingAll(runtime.io(), bytes) catch |err| {
        log.err("WriteConsole: writing {d} bytes to fd {d} failed: {t}", .{ bytes.len, fd, err });
        return fail(ERROR_WRITE_FAULT);
    };
    return 1;
}

/// Writes a wide character string to a console screen buffer.
pub fn WriteConsoleW(hConsoleOutput: usize, lpBuffer: [*]const u16, nNumberOfCharsToWrite: u32, lpNumberOfCharsWritten: ?*u32, lpReserved: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpReserved;
    // CP1252 narrow form, surrogate pairs combined: taking the low byte
    // turned U+20AC into 0xAC and split astral characters into two bytes.
    var buf_a: [4096]u8 = undefined;
    var done: u32 = 0;
    defer if (lpNumberOfCharsWritten) |p| {
        p.* = done;
    };
    while (done < nNumberOfCharsToWrite) {
        var part = lpBuffer[done..nNumberOfCharsToWrite];
        if (part.len > buf_a.len) {
            part = part[0..buf_a.len];
            if (std.unicode.utf16IsHighSurrogate(part[part.len - 1])) part = part[0 .. part.len - 1];
        }
        if (writeConsole(hConsoleOutput, ansi.wideToAnsi(part, &buf_a)) == 0) return 0;
        done += @intCast(part.len);
    }
    return 1;
}

/// Writes a narrow character string to a console screen buffer.
pub fn WriteConsoleA(hConsoleOutput: usize, lpBuffer: [*]const u8, nNumberOfCharsToWrite: u32, lpNumberOfCharsWritten: ?*u32, lpReserved: usize) callconv(w32cc.WINAPI) i32 {
    _ = lpReserved;
    const ok = writeConsole(hConsoleOutput, lpBuffer[0..nNumberOfCharsToWrite]);
    if (lpNumberOfCharsWritten) |p| p.* = if (ok != 0) nNumberOfCharsToWrite else 0;
    return ok;
}

/// Implementation status: Fully implemented (the file APIs never leave the ANSI code page)
pub fn AreFileApisANSI() callconv(w32cc.WINAPI) i32 {
    return 1;
}

/// For functions with nothing to do. Implementation status: No-op fallback
pub fn stub_ret_true_1(a: usize) callconv(w32cc.WINAPI) i32 {
    _ = a;
    return 1;
}

/// For functions with nothing to do. Implementation status: No-op fallback
pub fn stub_ret_true_2(a: usize, b: usize) callconv(w32cc.WINAPI) i32 {
    _ = a;
    _ = b;
    return 1;
}

test "WriteConsoleW counts characters and does not cut a long text" {
    if (comptime !@import("../../platform.zig").is_native) return error.SkipZigTest;
    var dir = try @import("file.zig").TestDir.init();
    defer dir.deinit();
    const file = try dir.tmp.dir.createFile(runtime.io(), "out", .{ .read = true });
    defer file.close(runtime.io());
    // A surrogate pair, which the code page has no character for, across the
    // end of the first part.
    var text: [5000]u16 = @splat('x');
    text[4095..4097].* = .{ 0xD83D, 0xDE00 };
    var written: u32 = 0;
    try std.testing.expectEqual(1, WriteConsoleW(@intCast(file.handle), &text, text.len, &written, 0));
    try std.testing.expectEqual(text.len, written);
    var out: [5001]u8 = undefined;
    try std.testing.expectEqual(text.len - 1, try file.readPositionalAll(runtime.io(), &out, 0));
    try std.testing.expectEqualStrings("x?x", out[4094..4097]);
}
