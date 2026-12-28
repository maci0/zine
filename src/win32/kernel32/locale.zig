const std = @import("std");
const trace = @import("../../trace.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");
const ansi = @import("../../ansi.zig");
const shared = @import("../shared.zig");
const kernel32_error = @import("error.zig");
const fail = kernel32_error.fail;
const kernel32_path = @import("path.zig");
const kernel32_time = @import("time.zig");
const w32 = @import("../constants.zig");
const w32cc = @import("../../calling_convention.zig");

const ERROR_INVALID_PARAMETER = 87;
const ERROR_INSUFFICIENT_BUFFER = 122;
const ERROR_INVALID_FLAGS = 1004;
const ERROR_NO_UNICODE_TRANSLATION = 1113;

/// The locale Zine emulates. Every locale-answering stub reports it, so it is
/// named once here rather than spelled as 1033, 0x0409 and "0409" at each use.
const default_lcid: u32 = 0x0409;

/// The string at guest address `ptr`: `count` units, or those up to its NUL
/// and `nul` more when `count` is negative.
fn guestText(comptime Unit: type, ptr: usize, count: i32, nul: usize) []const Unit {
    if (count >= 0) return @as([*]const Unit, @ptrFromInt(trace.addr(ptr)))[0..@intCast(count)];
    if (ptr < 0x10000) return @as(*const [1]Unit, &.{0})[0..nul]; // As trace.c_span: no string.
    const text = if (Unit == u8) trace.c_span(ptr) else trace.c_span_w(ptr);
    return text.ptr[0 .. text.len + nul];
}

/// `CP_ACP`, `CP_OEMCP`, `CP_THREAD_ACP` and `CP_UTF8`.
const CP_ACP = 0;
const CP_OEMCP = 1;
const CP_THREAD_ACP = 3;
const CP_UTF8 = 65001;

/// Whether `CodePage` is UTF-8 or names the ANSI code page; null for one this
/// file cannot convert.
fn isUtf8Page(CodePage: u32) ?bool {
    return switch (CodePage) {
        CP_ACP, CP_OEMCP, CP_THREAD_ACP, ansi.code_page => false,
        CP_UTF8 => true,
        else => null,
    };
}

/// Retrieves information about any valid installed or available code page.
/// Implementation status: Fully implemented
pub fn GetCPInfo(CodePage: u32, lpCPInfo: *anyopaque) callconv(w32cc.WINAPI) i32 {
    const utf8 = isUtf8Page(CodePage) orelse return fail(ERROR_INVALID_PARAMETER);
    const cpinfo = @as([*]u8, @ptrCast(lpCPInfo));
    @memset(cpinfo[0..18], 0); // No lead byte ranges.
    cpinfo[0] = if (utf8) 4 else 1; // MaxCharSize
    cpinfo[4] = ansi.default_char; // DefaultChar
    return 1;
}

/// Retrieves the current Windows ANSI code page identifier for the operating system.
/// Implementation status: Fully implemented
pub fn GetACP() callconv(w32cc.WINAPI) u32 {
    return ansi.code_page;
}

/// Determines whether a specified code page is valid.
/// Implementation status: Fully implemented
pub fn IsValidCodePage(CodePage: u32) callconv(w32cc.WINAPI) i32 {
    return @intFromBool(CodePage > CP_THREAD_ACP and isUtf8Page(CodePage) != null);
}

/// Determines whether a specified character is a lead byte for the specified code page.
/// Implementation status: Partially implemented
pub fn IsDBCSLeadByteEx(CodePage: u32, TestChar: u8) callconv(w32cc.WINAPI) i32 {
    _ = CodePage;
    _ = TestChar;
    return 0;
}

/// Determines whether a character is a lead byte for the system default ANSI code page.
/// Implementation status: Partially implemented
pub fn IsDBCSLeadByte(testChar: u8) callconv(w32cc.WINAPI) i32 {
    _ = testChar;
    // We assume an ASCII/ANSI setup without DBCS
    return 0;
}

fn decodeWideAt(wide: []const u16, i: usize) struct { cp: u21, next: usize } {
    const unit = wide[i];
    if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < wide.len and wide[i + 1] >= 0xDC00 and wide[i + 1] < 0xE000) {
        return .{ .cp = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, wide[i + 1]) - 0xDC00), .next = i + 2 };
    }
    if (unit >= 0xD800 and unit < 0xE000) return .{ .cp = 0xFFFD, .next = i + 1 };
    return .{ .cp = unit, .next = i + 1 };
}

/// Encodes `cp` at `out`; returns the units written.
fn putWide(out: [*]u16, cp: u21) usize {
    if (cp < 0x10000) {
        out[0] = @intCast(cp);
        return 1;
    }
    out[0] = @intCast(0xD800 + ((cp - 0x10000) >> 10));
    out[1] = @intCast(0xDC00 + ((cp - 0x10000) & 0x3FF));
    return 2;
}

/// Answers a size query (no capacity or no buffer) with `required` and a
/// short buffer with 0/ERROR_INSUFFICIENT_BUFFER; null when the conversion
/// fits at `out_ptr`.
fn sizeOnlyResult(required: usize, out_ptr: usize, capacity: i32) ?i32 {
    if (capacity == 0 or out_ptr < 0x10000) return @intCast(required);
    return if (capacity < 0 or @as(usize, @intCast(capacity)) < required) fail(ERROR_INSUFFICIENT_BUFFER) else null;
}

/// Decodes `text` to `out`, or only counts the units when that is null. A byte
/// that starts no well-formed sequence is U+FFFD.
fn decodeUtf8(text: []const u8, out: ?[*]u16) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var cp: u21 = 0xFFFD;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const valid = if (len > 0 and i + len <= text.len) std.unicode.utf8Decode(text[i..][0..len]) else error.Utf8ExpectedContinuation;
        i += if (valid) |decoded| blk: {
            cp = decoded;
            break :blk len;
        } else |_| 1;
        if (out) |o| _ = putWide(o + units, cp);
        units += if (cp >= 0x10000) 2 else 1;
    }
    return units;
}

/// Returns true when every UTF-16 code unit in `text` is pure ASCII (< 0x80).
/// Checks 4 code units per word to match `text_utils.isPureAscii`.
fn isPureAsciiWide(text: []const u16) bool {
    var i: usize = 0;
    while (i + 4 <= text.len) : (i += 4) {
        const chunk = std.mem.readInt(u64, std.mem.sliceAsBytes(text[i..][0..4])[0..8], .little);
        if (chunk & 0xFF80_FF80_FF80_FF80 != 0) return false;
    }
    while (i < text.len) : (i += 1) {
        if (text[i] >= 0x80) return false;
    }
    return true;
}

/// CP1252 maps every byte to one code point.
/// Implementation status: Fully implemented
pub fn MultiByteToWideChar(CodePage: u32, dwFlags: u32, lpMultiByteStr_ptr: usize, cbMultiByte: i32, lpWideCharStr_ptr: usize, cchWideChar: i32) callconv(w32cc.WINAPI) i32 {
    const utf8 = isUtf8Page(CodePage) orelse return fail(ERROR_INVALID_PARAMETER);
    if (lpMultiByteStr_ptr == 0 or cbMultiByte == 0) return fail(ERROR_INVALID_PARAMETER);
    const text = guestText(u8, lpMultiByteStr_ptr, cbMultiByte, 1);

    if (trace.enable_tracing and text.len < 1024) {
        trace.print("MB2WC: ptr=0x{x} ", .{lpMultiByteStr_ptr});
        for (text[0..@min(text.len, 16)]) |b| trace.print("{x:0>2} ", .{b});
        trace.print(" (cbMultiByte={d}, cchWideChar={d})\n", .{ cbMultiByte, cchWideChar });
    }

    // Pure-ASCII fast path: valid UTF-8 and CP1252 identity (0x00..0x7F),
    // skipping validation + count + decode multi-pass loops.
    if (text_utils.isPureAscii(text)) {
        if (sizeOnlyResult(text.len, lpWideCharStr_ptr, cchWideChar)) |result| return result;
        const out = @as([*]u16, @ptrFromInt(trace.addr(lpWideCharStr_ptr)));
        for (out[0..text.len], text) |*unit, b| unit.* = b;
        return @intCast(text.len);
    }

    const MB_ERR_INVALID_CHARS = 8;
    if (utf8 and dwFlags & MB_ERR_INVALID_CHARS != 0 and !std.unicode.utf8ValidateSlice(text)) return fail(ERROR_NO_UNICODE_TRANSLATION);
    const required = if (utf8) decodeUtf8(text, null) else text.len;
    if (sizeOnlyResult(required, lpWideCharStr_ptr, cchWideChar)) |result| return result;
    const out = @as([*]u16, @ptrFromInt(trace.addr(lpWideCharStr_ptr)));
    if (utf8) {
        _ = decodeUtf8(text, out);
    } else for (out[0..text.len], text) |*unit, b| {
        unit.* = @intCast(ansi.byteToCodepoint(b));
    }
    return @intCast(required);
}

/// Maps a UTF-16 (wide character) string to a character string. A buffer too
/// small for the whole string fails with ERROR_INSUFFICIENT_BUFFER.
/// Implementation status: Fully implemented
pub fn WideCharToMultiByte(CodePage: u32, dwFlags: u32, lpWideCharStr_ptr: usize, cchWideChar: i32, lpMultiByteStr_ptr: usize, cbMultiByte: i32, lpDefaultChar: ?*const u8, lpUsedDefaultChar: ?*align(1) i32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    const utf8 = isUtf8Page(CodePage) orelse return fail(ERROR_INVALID_PARAMETER);
    if (lpWideCharStr_ptr == 0 or cchWideChar == 0) return fail(ERROR_INVALID_PARAMETER);
    const text = guestText(u16, lpWideCharStr_ptr, cchWideChar, 1);

    // Pure-ASCII fast path: 1 byte per code unit in both UTF-8 and CP1252,
    // never substitutes a default char, avoids counting + encoding two passes.
    if (isPureAsciiWide(text)) {
        if (lpUsedDefaultChar) |used| used.* = 0;
        if (sizeOnlyResult(text.len, lpMultiByteStr_ptr, cbMultiByte)) |result| return result;
        const out = @as([*]u8, @ptrFromInt(trace.addr(lpMultiByteStr_ptr)))[0..text.len];
        for (out, text) |*b, w| b.* = @intCast(w);
        return @intCast(text.len);
    }

    // A CP1252 character is one byte, a surrogate pair included.
    var required: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const char = decodeWideAt(text, i);
        required += if (utf8) std.unicode.utf8CodepointSequenceLength(char.cp) catch unreachable else 1;
        i = char.next;
    }
    if (utf8) if (lpUsedDefaultChar) |used| {
        used.* = 0;
    };
    if (sizeOnlyResult(required, lpMultiByteStr_ptr, cbMultiByte)) |result| return result;

    const out = @as([*]u8, @ptrFromInt(trace.addr(lpMultiByteStr_ptr)))[0..required];
    if (utf8) {
        _ = text_utils.wideToUtf8(text, out);
        return @intCast(required);
    }
    const used_default = ansi.wideToAnsiReport(text, out).used_default;
    if (lpUsedDefaultChar) |used| used.* = @intFromBool(used_default);
    if (used_default) if (lpDefaultChar) |default| {
        i = 0;
        for (out) |*b| {
            const char = decodeWideAt(text, i);
            if (ansi.codepointToByte(char.cp) == null) b.* = default.*;
            i = char.next;
        }
    };
    return @intCast(required);
}

const FORMAT_MESSAGE_ALLOCATE_BUFFER = 0x0100;
const FORMAT_MESSAGE_FROM_STRING = 0x0400;
const FORMAT_MESSAGE_FROM_SYSTEM = 0x1000;

/// The system messages that programs show most, in the words of Windows 2000.
const system_messages = .{
    .{ 0, "The operation completed successfully." },
    .{ 1, "Incorrect function." },
    .{ 2, "The system cannot find the file specified." },
    .{ 3, "The system cannot find the path specified." },
    .{ 4, "The system cannot open the file." },
    .{ 5, "Access is denied." },
    .{ 6, "The handle is invalid." },
    .{ 8, "Not enough storage is available to process this command." },
    .{ 14, "Not enough storage is available to complete this operation." },
    .{ 15, "The system cannot find the drive specified." },
    .{ 18, "There are no more files." },
    .{ 19, "The media is write protected." },
    .{ 21, "The device is not ready." },
    .{ 32, "The process cannot access the file because it is being used by another process." },
    .{ 80, "The file exists." },
    .{ 87, "The parameter is incorrect." },
    .{ 112, "There is not enough space on the disk." },
    .{ 120, "This function is not supported on this system." },
    .{ 122, "The data area passed to a system call is too small." },
    .{ 123, "The filename, directory name, or volume label syntax is incorrect." },
    .{ 126, "The specified module could not be found." },
    .{ 127, "The specified procedure could not be found." },
    .{ 145, "The directory is not empty." },
    .{ 183, "Cannot create a file when that file already exists." },
    .{ 206, "The filename or extension is too long." },
    .{ 1223, "The operation was canceled by the user." },
    .{ 3012, "No printers were found." },
};

fn systemMessage(comptime Unit: type, id: u32) ?[:0]const Unit {
    inline for (system_messages) |message| {
        if (id == message[0]) return asciiText(Unit, message[1] ++ "\r\n");
    }
    return null;
}

/// Formats a message string.
/// Implementation status: Partially implemented (inserts stay as they are, and
/// the system has the texts of `system_messages` alone)
pub fn FormatMessageA(dwFlags: u32, lpSource: ?*anyopaque, dwMessageId: u32, dwLanguageId: u32, lpBuffer: [*]u8, nSize: u32, Arguments: ?*anyopaque) callconv(w32cc.WINAPI) u32 {
    _ = dwLanguageId;
    _ = Arguments;
    return formatMessage(u8, dwFlags, lpSource, dwMessageId, lpBuffer, nSize);
}

/// Wide form of FormatMessageA.
/// Implementation status: Partially implemented
pub fn FormatMessageW(dwFlags: u32, lpSource: ?*anyopaque, dwMessageId: u32, _: u32, lpBuffer: [*]u16, nSize: u32, _: ?*anyopaque) callconv(w32cc.WINAPI) u32 {
    return formatMessage(u16, dwFlags, lpSource, dwMessageId, lpBuffer, nSize);
}

fn formatMessage(comptime Unit: type, dwFlags: u32, lpSource: ?*anyopaque, dwMessageId: u32, lpBuffer: [*]Unit, nSize: u32) u32 {
    const msg: []const Unit = if (dwFlags & FORMAT_MESSAGE_FROM_STRING != 0 and lpSource != null)
        guestText(Unit, shared.hostToGuest(@intFromPtr(lpSource.?)), -1, 0)
    else if (dwMessageId == 2101)
        asciiText(Unit, "invalid directive in preprocessed RC file\n")
    else
        (if (dwFlags & FORMAT_MESSAGE_FROM_SYSTEM != 0) systemMessage(Unit, dwMessageId) else null) orelse asciiText(Unit, "Error message not available.\n");
    if (trace.enable_tracing) trace.print("KERNEL32: FormatMessage(id={d}, flags={x}) -> {d}\n", .{ dwMessageId, dwFlags, msg.len });

    var out = lpBuffer;
    if (dwFlags & FORMAT_MESSAGE_ALLOCATE_BUFFER != 0) {
        // `nSize` is the least to allocate.
        const buf = shared.raw_alloc(@max(msg.len + 1, nSize) * @sizeOf(Unit)) orelse return fail(8); // ERROR_NOT_ENOUGH_MEMORY
        // lpBuffer is the guest's pointer variable: 4 bytes wide whatever the
        // host's are, and for a guest address.
        @as(*align(1) u32, @ptrCast(lpBuffer)).* = @intCast(shared.hostToGuest(@intFromPtr(buf)));
        out = @ptrCast(@alignCast(buf));
    } else if (nSize <= msg.len) return fail(ERROR_INSUFFICIENT_BUFFER);
    @memcpy(out[0..msg.len], msg);
    out[msg.len] = 0;
    return @intCast(msg.len);
}

fn asciiText(comptime Unit: type, comptime text: []const u8) [:0]const Unit {
    return if (Unit == u8) text ++ "" else std.unicode.utf8ToUtf16LeStringLiteral(text);
}

// --- String type/comparison functions ---

/// Upper case characters
const C1_UPPER = 0x0001;
/// Lower case characters
const C1_LOWER = 0x0002;
/// Decimal digits
const C1_DIGIT = 0x0004;
/// Space characters
const C1_SPACE = 0x0008;
/// Punctuation characters
const C1_PUNCT = 0x0010;
/// Control characters
const C1_CNTRL = 0x0020;
/// Blank characters
const C1_BLANK = 0x0040;
/// Hexadecimal digits
const C1_XDIGIT = 0x0080;
/// Any alphabetic character
const C1_ALPHA = 0x0100;
/// Any defined character
const C1_DEFINED = 0x0200;

/// Unicode space separators (Zs) plus the bidi separators and line/paragraph
/// separators Windows reports as C1_SPACE. U+00A0 and U+202F are Zs, so they
/// are spaces with DEFINED; only U+00A0 also carries BLANK in the en-US table.
fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        0x0009...0x000D, 0x0020, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Decimal digit blocks are ten contiguous values each. The ASCII, Arabic-Indic
/// and Devanagari blocks a guest most often meets are listed; a digit outside
/// them still classifies as ALPHA, never as a space or punctuation.
fn isDecimalDigit(cp: u21) bool {
    return switch (cp) {
        '0'...'9', 0x0660...0x0669, 0x06F0...0x06F9, 0x07C0...0x07C9, 0x0966...0x096F, 0x09E6...0x09EF, 0x0A66...0x0A6F, 0x0AE6...0x0AEF, 0x0B66...0x0B6F, 0x0BE6...0x0BEF, 0x0C66...0x0C6F, 0x0CE6...0x0CEF, 0x0D66...0x0D6F, 0x0E50...0x0E59, 0x0ED0...0x0ED9, 0x0F20...0x0F29, 0x1040...0x1049, 0x1090...0x1099, 0x17E0...0x17E9, 0x1810...0x1819, 0x1946...0x194F, 0x19D0...0x19D9, 0x1A80...0x1A89, 0x1A90...0x1A99, 0x1B50...0x1B59, 0x1BB0...0x1BB9, 0x1C40...0x1C49, 0x1C50...0x1C59, 0xA620...0xA629, 0xA8D0...0xA8D9, 0xA900...0xA909, 0xA9D0...0xA9D9, 0xA9F0...0xA9F9, 0xAA50...0xAA59, 0xABF0...0xABF9, 0xFF10...0xFF19 => true,
        else => false,
    };
}

/// CT_CTYPE2 bidi classes (winnls.h C2_*); 0 is C2_NOTAPPLICABLE.
const C2_LEFTTORIGHT: u16 = 0x0001;
const C2_RIGHTTOLEFT: u16 = 0x0002;
const C2_EUROPENUMBER: u16 = 0x0003;
const C2_EUROPESEPARATOR: u16 = 0x0004;
const C2_EUROPETERMINATOR: u16 = 0x0005;
const C2_ARABICNUMBER: u16 = 0x0006;
const C2_COMMONSEPARATOR: u16 = 0x0007;
const C2_BLOCKSEPARATOR: u16 = 0x0008;
const C2_SEGMENTSEPARATOR: u16 = 0x0009;
const C2_WHITESPACE: u16 = 0x000A;
const C2_OTHERNEUTRAL: u16 = 0x000B;

fn getCharBidiClass(ch: u16) u16 {
    if (ch >= 0xD800 and ch < 0xE000) return 0;
    if (unicase.isAlphabetic(ch)) {
        if ((ch >= 0x0590 and ch <= 0x05FF) or (ch >= 0x0600 and ch <= 0x06FF) or (ch >= 0x0750 and ch <= 0x077F) or (ch >= 0x08A0 and ch <= 0x08FF) or (ch >= 0xFB1D and ch <= 0xFDFF) or (ch >= 0xFE70 and ch <= 0xFEFF)) return C2_RIGHTTOLEFT;
        return C2_LEFTTORIGHT;
    }
    if (ch >= 0x0660 and ch <= 0x0669) return C2_ARABICNUMBER;
    if (isDecimalDigit(ch)) return C2_EUROPENUMBER;
    return switch (ch) {
        '\n', '\r', 0x1C...0x1E, 0x85, 0x2029 => C2_BLOCKSEPARATOR,
        '\t', 0x0B, 0x1F => C2_SEGMENTSEPARATOR,
        0x00...0x08, 0x0E...0x1B, 0x7F...0x84, 0x86...0x9F => 0,
        '+', '-' => C2_EUROPESEPARATOR,
        '.', ',', ':', '/', 0x00A0 => C2_COMMONSEPARATOR,
        '#', '$', '%', 0x00A2...0x00A5, 0x20A0...0x20BF => C2_EUROPETERMINATOR,
        // Marks take the direction of their letter, formatting codes have none.
        0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF, 0x05C1...0x05C2, 0x05C4...0x05C7, 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7...0x06E8, 0x06EA...0x06ED => 0,
        0x202A...0x202E => 0,
        else => if (isUnicodeSpace(ch)) C2_WHITESPACE else C2_OTHERNEUTRAL,
    };
}

/// CT_CTYPE3 text-processing flags (winnls.h C3_*).
const C3_SYMBOL: u16 = 0x0008;
const C3_KATAKANA: u16 = 0x0010;
const C3_HIRAGANA: u16 = 0x0020;
const C3_HALFWIDTH: u16 = 0x0040;
const C3_FULLWIDTH: u16 = 0x0080;
const C3_IDEOGRAPH: u16 = 0x0100;
const C3_ALPHA: u16 = 0x8000;

fn getCharType3(ch: u16) u16 {
    const c1 = getCharTypeW(ch);
    const base = (if (c1 & C1_ALPHA != 0) C3_ALPHA else 0) | (if (c1 & C1_PUNCT != 0) C3_SYMBOL else 0);
    return base | switch (ch) {
        0x30A1...0x30FA => C3_KATAKANA | C3_FULLWIDTH,
        0x3041...0x3096 => C3_HIRAGANA | C3_FULLWIDTH,
        0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF => C3_IDEOGRAPH | C3_FULLWIDTH,
        0xFF66...0xFF9D => C3_KATAKANA | C3_HALFWIDTH,
        0xFF01...0xFF60, 0xFFE0...0xFFE6 => C3_FULLWIDTH,
        else => 0,
    };
}

fn getCharTypeW(ch: u16) u16 {
    // A surrogate half is not a character at all: Windows reports it with no
    // flags set for the unit, rather than as a letter.
    if (ch >= 0xD800 and ch < 0xE000) return 0;
    var ct: u16 = C1_DEFINED;
    if (ch < 0x20 or ch == 0x7F or (ch >= 0x80 and ch < 0xA0)) ct |= C1_CNTRL;
    if (unicase.isUpper(ch)) ct |= C1_UPPER | C1_ALPHA;
    if (unicase.isLower(ch)) ct |= C1_LOWER | C1_ALPHA;
    if (unicase.isAlphabetic(ch)) ct |= C1_ALPHA;
    if (ch >= '0' and ch <= '9') {
        ct |= C1_DIGIT | C1_XDIGIT;
    } else if ((ch >= 'A' and ch <= 'F') or (ch >= 'a' and ch <= 'f')) {
        ct |= C1_XDIGIT;
    } else if (isDecimalDigit(ch)) {
        ct |= C1_DIGIT;
        return ct;
    }
    if (isUnicodeSpace(ch)) ct |= C1_SPACE;
    if (ch == ' ' or ch == 0x09 or ch == 0x00A0) ct |= C1_BLANK;
    // Punctuation, by general category blocks a guest meets: ASCII punctuation
    // plus the well-known ranges. Everything else above U+00FF that is not a
    // letter, digit, or space falls through to DEFINED only, so an emoji or a
    // symbol is never misreported as ALPHA.
    if (((ch >= 0x21 and ch <= 0x2F) or (ch >= 0x3A and ch <= 0x40) or
        (ch >= 0x5B and ch <= 0x60) or (ch >= 0x7B and ch <= 0x7E) or
        (ch >= 0x2000 and ch <= 0x206F and !isUnicodeSpace(ch)) or
        (ch >= 0x3001 and ch <= 0x303F) or (ch >= 0xFF01 and ch <= 0xFF0F) or
        (ch >= 0xFF1A and ch <= 0xFF20) or (ch >= 0xFF3B and ch <= 0xFF40) or
        (ch >= 0xFF5B and ch <= 0xFF65))) ct |= C1_PUNCT;
    return ct;
}

test "GetStringTypeW classifies beyond the Latin-1 assumption" {
    // Latin-1 letters carry their case, not just DEFINED (0x00E9 = e acute).
    try testing.expectEqual(@as(u16, C1_LOWER | C1_ALPHA | C1_DEFINED), getCharTypeW(0x00E9));
    try testing.expectEqual(@as(u16, C1_UPPER | C1_ALPHA | C1_DEFINED), getCharTypeW(0x00C9));
    // Cyrillic and Greek letters above U+00FF are letters with a case.
    try testing.expectEqual(@as(u16, C1_LOWER | C1_ALPHA | C1_DEFINED), getCharTypeW(0x0436));
    try testing.expectEqual(@as(u16, C1_UPPER | C1_ALPHA | C1_DEFINED), getCharTypeW(0x0416));
    try testing.expectEqual(@as(u16, C1_LOWER | C1_ALPHA | C1_DEFINED), getCharTypeW(0x03B1));
    // A caseless letter (hiragana) is ALPHA without UPPER/LOWER.
    try testing.expectEqual(@as(u16, C1_ALPHA | C1_DEFINED), getCharTypeW(0x3042));
    // Unicode spaces are SPACE, not ALPHA: em space, ideographic space, NBSP.
    try testing.expect((getCharTypeW(0x2003) & C1_SPACE) != 0);
    try testing.expect((getCharTypeW(0x2003) & C1_ALPHA) == 0);
    try testing.expect((getCharTypeW(0x3000) & C1_SPACE) != 0);
    try testing.expectEqual(@as(u16, C1_SPACE | C1_BLANK | C1_DEFINED), getCharTypeW(0x00A0));
    // A non-ASCII decimal digit is DIGIT, not ALPHA (Arabic-Indic, fullwidth).
    try testing.expect((getCharTypeW(0x0660) & C1_DIGIT) != 0);
    try testing.expect((getCharTypeW(0xFF10) & C1_DIGIT) != 0);
    try testing.expect((getCharTypeW(0xFF21) & C1_ALPHA) != 0);
    try testing.expect((getCharTypeW(0xFF21) & C1_UPPER) == 0); // fullwidth case pair is not in unicase; ALPHA only
    // Symbols and emoji are DEFINED only, never ALPHA; a lone surrogate is nothing.
    try testing.expectEqual(@as(u16, C1_DEFINED), getCharTypeW(0x20AC));
    try testing.expectEqual(@as(u16, 0), getCharTypeW(0xD83D));
    try testing.expectEqual(@as(u16, 0), getCharTypeW(0xDE00));
    // ASCII answers are unchanged.
    try testing.expectEqual(@as(u16, C1_UPPER | C1_ALPHA | C1_XDIGIT | C1_DEFINED), getCharTypeW('A'));
    try testing.expectEqual(@as(u16, C1_SPACE | C1_BLANK | C1_DEFINED), getCharTypeW(' '));
}

/// Retrieves character-type information for the characters in the specified Unicode source string.
/// Implementation status: Partially implemented
pub fn GetStringTypeW(dwInfoType: u32, lpSrcStr: usize, cchSrc: i32, lpCharType: usize) callconv(w32cc.WINAPI) i32 {
    return stringType(u16, dwInfoType, lpSrcStr, cchSrc, lpCharType);
}

/// Retrieves character-type information for the characters in the specified ANSI source string.
/// Implementation status: Partially implemented
pub fn GetStringTypeA(Locale: u32, dwInfoType: u32, lpSrcStr: usize, cchSrc: i32, lpCharType: usize) callconv(w32cc.WINAPI) i32 {
    _ = Locale; // The A string decodes through CP1252 whatever the locale (see LCMapStringA).
    return stringType(u8, dwInfoType, lpSrcStr, cchSrc, lpCharType);
}

/// Implementation status: Partially implemented
pub fn GetStringTypeExW(_: u32, dwInfoType: u32, lpSrcStr: usize, cchSrc: i32, lpCharType: usize) callconv(w32cc.WINAPI) i32 {
    return stringType(u16, dwInfoType, lpSrcStr, cchSrc, lpCharType);
}

fn stringType(comptime Unit: type, dwInfoType: u32, lpSrcStr: usize, cchSrc: i32, lpCharType: usize) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetStringType{s}(type={d}, src={x}, len={d})\n", .{ if (Unit == u8) "A" else "W", dwInfoType, lpSrcStr, cchSrc });
    if (lpCharType == 0 or lpSrcStr == 0 or cchSrc == 0) return fail(ERROR_INVALID_PARAMETER);
    const typeOf = switch (dwInfoType) {
        1 => &getCharTypeW, // CT_CTYPE1
        2 => &getCharBidiClass, // CT_CTYPE2
        4 => &getCharType3, // CT_CTYPE3
        else => return fail(ERROR_INVALID_FLAGS),
    };
    // A negative count takes in the NUL.
    const src = guestText(Unit, lpSrcStr, cchSrc, 1);
    const out = @as([*]align(1) u16, @ptrFromInt(trace.addr(lpCharType)));
    // An A string is CP1252 bytes: 0x93 is a quotation mark (U+201C).
    for (out[0..src.len], src) |*char_type, c| char_type.* = typeOf(if (Unit == u8) @intCast(ansi.byteToCodepoint(c)) else c);
    return 1;
}

/// --- LCMapString functions ---
const LCMAP_LOWERCASE: u32 = 0x00000100;
const LCMAP_UPPERCASE: u32 = 0x00000200;
const LCMAP_SORTKEY: u32 = 0x00000400;

/// Implementation status: Partially implemented (case mapping; no sort keys)
pub fn LCMapStringA(Locale: u32, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32) callconv(w32cc.WINAPI) i32 {
    // CP1252 encodes neither 0x130 nor 0x131, so the byte mapping has no
    // locale-dependent case to apply and `Locale` selects nothing here.
    return mapString(u8, Locale, dwMapFlags, lpSrcStr, cchSrc, lpDestStr, cchDest);
}

/// Maps one Unicode character string to another.
/// Implementation status: Partially implemented (case mapping; no sort keys)
pub fn LCMapStringW(Locale: u32, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32) callconv(w32cc.WINAPI) i32 {
    return mapString(u16, Locale, dwMapFlags, lpSrcStr, cchSrc, lpDestStr, cchDest);
}

/// A negative `cchSrc` takes in the NUL, which is then mapped and counted.
fn mapString(comptime Unit: type, lcid: u32, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: LCMapString{s}(flags=0x{X}, locale={x})\n", .{ if (Unit == u8) "A" else "W", dwMapFlags, lcid });
    if (lpSrcStr == 0 or cchSrc == 0) return fail(ERROR_INVALID_PARAMETER);
    if (dwMapFlags & LCMAP_SORTKEY != 0) return fail(ERROR_INVALID_FLAGS);
    const src = guestText(Unit, lpSrcStr, cchSrc, 1);
    if (sizeOnlyResult(src.len, lpDestStr, cchDest)) |result| return result;
    const dst = @as([*]Unit, @ptrFromInt(trace.addr(lpDestStr)));
    const upper = dwMapFlags & LCMAP_UPPERCASE != 0;
    const lower = dwMapFlags & LCMAP_LOWERCASE != 0;

    // Map whole code points: an astral letter is a surrogate pair, and
    // mapping either half alone would leave Deseret capitals unfolded. Case
    // partners share a plane, so the text keeps its length. Astral letters
    // have no Turkish case partner, so the locale fold stays BMP-only.
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (Unit == u8) {
            dst[i] = if (upper) unicase.toUpperAnsiByte(ch) else if (lower) unicase.toLowerAnsiByte(ch) else ch;
            i += 1;
            continue;
        }
        const step = decodeWideAt(src, i);
        if (step.cp >= 0x10000) {
            _ = putWide(dst + i, if (upper) text_utils.upperCodepoint(step.cp) else if (lower) text_utils.lowerCodepoint(step.cp) else step.cp);
        } else dst[i] = if (upper) unicase.toUpperForLocale(ch, lcid) else if (lower) unicase.toLowerForLocale(ch, lcid) else ch;
        i = step.next;
    }
    return @intCast(src.len);
}

const NORM_IGNORECASE = 0x00000001;

fn orderSign(order: std.math.Order) i32 {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn compareAnsiFolded(s1: []const u8, s2: []const u8) i32 {
    for (0..@min(s1.len, s2.len)) |i| {
        const c1 = unicase.toLowerAnsiByte(s1[i]);
        const c2 = unicase.toLowerAnsiByte(s2[i]);
        if (c1 != c2) return if (c1 < c2) -1 else 1;
    }
    return orderSign(std.math.order(s1.len, s2.len));
}

/// Compares two character strings, for a specified locale.
/// Implementation status: Partially implemented
pub fn CompareStringA(Locale: u32, dwCmpFlags: u32, lpString1: usize, cchCount1: i32, lpString2: usize, cchCount2: i32) callconv(w32cc.WINAPI) i32 {
    // CP1252 has no 0x130 or 0x131, so the byte folding is locale-independent.
    return compareString(u8, Locale, dwCmpFlags, lpString1, cchCount1, lpString2, cchCount2);
}

/// Compares two Unicode character strings.
/// Implementation status: Partially implemented
pub fn CompareStringW(Locale: u32, dwCmpFlags: u32, lpString1: usize, cchCount1: i32, lpString2: usize, cchCount2: i32) callconv(w32cc.WINAPI) i32 {
    return compareString(u16, Locale, dwCmpFlags, lpString1, cchCount1, lpString2, cchCount2);
}

/// Returns CSTR_LESS_THAN (1), CSTR_EQUAL (2) or CSTR_GREATER_THAN (3). A
/// counted length compares exactly that many units, embedded NULs included.
fn compareString(comptime Unit: type, lcid: u32, dwCmpFlags: u32, lpString1: usize, cchCount1: i32, lpString2: usize, cchCount2: i32) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: CompareString{s}(flags={x}, locale={x})\n", .{ if (Unit == u8) "A" else "W", dwCmpFlags, lcid });
    if (lpString1 == 0 or lpString2 == 0) return fail(ERROR_INVALID_PARAMETER);
    const s1 = guestText(Unit, lpString1, cchCount1, 0);
    const s2 = guestText(Unit, lpString2, cchCount2, 0);
    return 2 + if (dwCmpFlags & NORM_IGNORECASE == 0)
        orderSign(std.mem.order(Unit, s1, s2))
    else if (Unit == u8) compareAnsiFolded(s1, s2) else compareWideFolded(s1, s2, lcid);
}

/// Folds whole code points. The Turkish dotless-i distinction is one of BMP
/// units; astral letters have no Turkish case partner.
fn compareWideFolded(s1: []const u16, s2: []const u16, locale: u32) i32 {
    if (!unicase.usesDotlessI(locale)) return text_utils.eqlWideIgnoreCase(s1, s2);
    var pos1: usize = 0;
    var pos2: usize = 0;
    while (true) {
        const a = nextFoldedForCompare(s1, &pos1, locale) orelse return if (pos2 < s2.len) -1 else 0;
        const b = nextFoldedForCompare(s2, &pos2, locale) orelse return 1;
        if (a != b) return if (a < b) -1 else 1;
    }
}

fn nextFoldedForCompare(s: []const u16, pos: *usize, locale: u32) ?u21 {
    if (pos.* >= s.len) return null;
    const step = decodeWideAt(s, pos.*);
    pos.* = step.next;
    return if (step.cp >= 0x10000) text_utils.foldCodepoint(step.cp) else unicase.foldKeyForLocale(@intCast(step.cp), locale);
}

/// Returns the locale identifier for the system default locale.
/// Implementation status: Partially implemented
pub fn GetSystemDefaultLCID() callconv(w32cc.WINAPI) u32 {
    return default_lcid;
}

/// Returns the locale identifier for the user default locale.
/// Implementation status: Partially implemented
/// The locale behind LOCALE_NEUTRAL, LOCALE_USER_DEFAULT and LOCALE_SYSTEM_DEFAULT; any
/// other as it is.
pub fn ConvertDefaultLocale(Locale: u32) callconv(w32cc.WINAPI) u32 {
    return if (Locale == 0 or Locale == 0x400 or Locale == 0x800) GetUserDefaultLCID() else Locale;
}

pub fn GetUserDefaultLCID() callconv(w32cc.WINAPI) u32 {
    return default_lcid;
}

/// Determines whether a locale identifier is valid.
/// Implementation status: No-op fallback
pub fn stub_IsValidLocale(Locale: u32, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    _ = dwFlags;
    return 1;
}

/// Enumerates the locales that are either installed on or supported by an operating system.
/// Implementation status: Partially implemented
pub fn EnumSystemLocalesA(lpLocaleEnumProc: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    return enumLocales(u8, lpLocaleEnumProc);
}

/// Enumerates the Unicode locales that are either installed on or supported by an operating system.
/// Implementation status: Partially implemented
pub fn EnumSystemLocalesW(lpLocaleEnumProc: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    return enumLocales(u16, lpLocaleEnumProc);
}

/// Hands the callback the one locale there is, as a NUL-terminated string.
fn enumLocales(comptime Unit: type, callback: usize) i32 {
    const id: [9]Unit = .{ '0', '0', '0', '0', '0', '4', '0', '9', 0 }; // English US
    if (callback != 0) _ = @import("../com.zig").callGuest(callback, .{&id});
    return 1;
}

/// Maps one character string to another, performing a specified locale-dependent transformation using a locale name.
/// Honors LCMAP_LOWERCASE and LCMAP_UPPERCASE; other flags are ignored and the text passes through.
/// Implementation status: Partially implemented
pub fn LCMapStringEx(lpLocaleName: usize, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32, lpVersionInformation: usize, lpReserved: usize, sortHandle: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: LCMapStringEx(flags=0x{X}, localeName={X}, ver={X}, reserved={X}, sort={X})\n", .{ dwMapFlags, lpLocaleName, lpVersionInformation, lpReserved, sortHandle });

    // A null locale name means the system default, the locale every other
    // stub here reports.
    var name: [85]u8 = undefined; // LOCALE_NAME_MAX_LENGTH
    const lcid = if (lpLocaleName == 0) default_lcid else unicase.lcidFromLocaleName(ansi.narrowWide(trace.c_span_w(lpLocaleName), &name));
    return mapString(u16, lcid, dwMapFlags, lpSrcStr, cchSrc, lpDestStr, cchDest);
}

/// The en-US values of the LCTYPEs from LOCALE_ILANGUAGE (1) on.
const locale_values = [_][]const u8{
    // ILANGUAGE, SLANGUAGE, SABBREVLANGNAME, SNATIVELANGNAME, ICOUNTRY, SCOUNTRY, SABBREVCTRYNAME, SNATIVECTRYNAME
    "0409",     "English (United States)", "ENU",        "English",   "1",        "United States", "USA",      "United States",
    // IDEFAULTLANGUAGE, IDEFAULTCOUNTRY, IDEFAULTCODEPAGE (OEM), SLIST, IMEASURE, SDECIMAL, STHOUSAND, SGROUPING
    "0409",     "1",                       "1252",       ",",         "1",        ".",             ",",        "3;0",
    // IDIGITS, ILZERO, SNATIVEDIGITS, SCURRENCY, SINTLSYMBOL, SMONDECIMALSEP, SMONTHOUSANDSEP, SMONGROUPING
    "2",        "1",                       "0123456789", "$",         "USD",      ".",             ",",        "3;0",
    // ICURRDIGITS, IINTLCURRDIGITS, ICURRENCY, INEGCURR, SDATE, STIME, SSHORTDATE, SLONGDATE
    "2",        "2",                       "0",          "0",         "/",        ":",             "M/d/yyyy", "dddd, MMMM dd, yyyy",
    // 0x21: IDATE, ILDATE, ITIME, ICENTURY, ITLZERO, IDAYLZERO, IMONLZERO, S1159, S2359
    "0",        "0",                       "0",          "1",         "0",        "0",             "0",        "AM",
    "PM",
    // 0x2A: SDAYNAME1 to 7, then SABBREVDAYNAME1 to 7
          "Monday",                  "Tuesday",    "Wednesday", "Thursday", "Friday",        "Saturday", "Sunday",
    "Mon",      "Tue",                     "Wed",        "Thu",       "Fri",      "Sat",           "Sun",
    // 0x38: SMONTHNAME1 to 12, then SABBREVMONTHNAME1 to 12
         "January",
    "February", "March",                   "April",      "May",       "June",     "July",          "August",   "September",
    "October",  "November",                "December",   "Jan",       "Feb",      "Mar",           "Apr",      "May",
    "Jun",      "Jul",                     "Aug",        "Sep",       "Oct",      "Nov",           "Dec",
    // 0x50: SPOSITIVESIGN, SNEGATIVESIGN, IPOSSIGNPOSN, INEGSIGNPOSN, IPOSSYMPRECEDES, IPOSSEPBYSPACE, INEGSYMPRECEDES, INEGSEPBYSPACE
         "",
    "-",        "3",                       "0",          "1",         "0",        "1",             "0",
};
const day_names = locale_values[0x2A - 1 ..][0..7];
const month_names = locale_values[0x38 - 1 ..][0..12];

/// The emulated en-US locale string for `LCType`, or null when the code is
/// not one the emulator knows.
fn localeInfoValue(LCType: u32) ?[]const u8 {
    const id = LCType & 0xFFFF; // mask off flags
    if (id -% 1 < locale_values.len) return locale_values[id - 1];
    return switch (id) {
        0x0059 => "en", // LOCALE_SISO639LANGNAME
        0x005A => "US", // LOCALE_SISO3166CTRYNAME
        0x1001 => "English", // LOCALE_SENGLANGUAGE
        0x1002 => "United States", // LOCALE_SENGCOUNTRY
        0x1003 => "h:mm:ss tt", // LOCALE_STIMEFORMAT
        0x1004 => "1252", // LOCALE_IDEFAULTANSICODEPAGE
        0x1005 => "0", // LOCALE_ITIMEMARKPOSN
        0x1006 => "MMMM yyyy", // LOCALE_SYEARMONTH
        0x1007, 0x1008 => "US Dollar", // LOCALE_SENGCURRNAME, LOCALE_SNATIVECURRNAME
        0x1009 => "1", // LOCALE_ICALENDARTYPE
        0x100A => "1", // LOCALE_IPAPERSIZE
        0x100B => "0", // LOCALE_IOPTIONALCALENDAR
        0x100C => "6", // LOCALE_IFIRSTDAYOFWEEK (0=Mon)
        0x100D => "0", // LOCALE_IFIRSTWEEKOFYEAR
        0x100E, 0x100F => "", // LOCALE_SMONTHNAME13, LOCALE_SABBREVMONTHNAME13
        0x1010 => "1", // LOCALE_INEGNUMBER
        else => null, // unknown LCType
    };
}

/// Retrieves information about a locale specified by identifier.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn GetLocaleInfoA(Locale: u32, LCType: u32, lpLCData: usize, cchData: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return localeInfo(u8, LCType, lpLCData, cchData);
}

/// Retrieves Unicode information about a locale specified by identifier.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn GetLocaleInfoW(Locale: u32, LCType: u32, lpLCData: usize, cchData: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return localeInfo(u16, LCType, lpLCData, cchData);
}

fn localeInfo(comptime Unit: type, LCType: u32, lpLCData: usize, cchData: i32) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetLocaleInfo{s}(LCType={x})\n", .{ if (Unit == u8) "A" else "W", LCType });
    const value = localeInfoValue(LCType) orelse return fail(ERROR_INVALID_FLAGS);
    const LOCALE_RETURN_NUMBER = 0x20000000;
    if (LCType & LOCALE_RETURN_NUMBER == 0) return giveText(Unit, value, lpLCData, cchData);
    // The two language identifiers are hexadecimal.
    const number = std.fmt.parseInt(u32, value, if (value.len == 4 and value[0] == '0') 16 else 10) catch return fail(ERROR_INVALID_FLAGS);
    if (sizeOnlyResult(4 / @sizeOf(Unit), lpLCData, cchData)) |result| return result;
    @as(*align(1) u32, @ptrFromInt(trace.addr(lpLCData))).* = number;
    return 4 / @sizeOf(Unit);
}

/// Writes the CP1252 `text` and its NUL at guest address `out_ptr` and returns
/// the units written, or only returns those a `capacity` of 0 asks for. One too
/// small fails.
fn giveText(comptime Unit: type, text: []const u8, out_ptr: usize, capacity: i32) i32 {
    if (capacity < 0 or (capacity != 0 and out_ptr == 0)) return fail(ERROR_INVALID_PARAMETER);
    if (sizeOnlyResult(text.len + 1, out_ptr, capacity)) |result| return result;
    return @intCast(kernel32_path.copyAnsiString(Unit, text, out_ptr, @intCast(capacity)) + 1);
}

/// NUMBERFMT.
const NumberFormat = extern struct {
    digits: u32 = 2,
    leading_zero: u32 = 1,
    grouping: u32 = 3,
    decimal: u32 = 0,
    thousand: u32 = 0,
    negative_order: u32 = 1,
};

/// How many digits stand before the separator that is `index` groups left of the decimal
/// point, 0 for none: 3 repeats threes, 32 is a three and twos, 30 one three.
fn groupSize(grouping: u32, index: usize) usize {
    var buf: [10]u8 = undefined;
    const sizes = std.mem.print(&buf, "{d}", .{grouping}) catch return 0;
    if (index < sizes.len) return sizes[index] - '0';
    return sizes[sizes.len - 1] - '0';
}

/// `value` is `-`, digits and a decimal point. Fully implemented for en-US and what the
/// caller's NUMBERFMT says.
fn formatNumber(comptime Unit: type, flags: u32, value: usize, format: usize, out: usize, capacity: i32) i32 {
    const LOCALE_NOUSEROVERRIDE = 0x80000000;
    if (value == 0 or capacity < 0 or (capacity != 0 and out == 0) or (format != 0 and flags & ~@as(u32, LOCALE_NOUSEROVERRIDE) != 0)) return fail(ERROR_INVALID_PARAMETER);
    const span = if (Unit == u8) trace.c_span else trace.c_span_w;
    const text = span(value);
    const how: NumberFormat = if (format == 0) .{} else @as(*align(1) const NumberFormat, @ptrFromInt(trace.addr(format))).*;
    const negative = text.len > 0 and text[0] == '-';
    const number = text[@intFromBool(negative)..];
    // One digit of its own for a carry.
    var digits: [128]u8 = undefined;
    digits[0] = 0;
    var whole: usize = 1;
    var len: usize = 1;
    var point: ?usize = null;
    for (number, 0..) |unit, i| {
        if (unit == '.' and point == null) {
            point = i;
            continue;
        }
        if (unit < '0' or unit > '9' or len == digits.len) return fail(ERROR_INVALID_PARAMETER);
        digits[len] = @intCast(unit - '0');
        len += 1;
        if (point == null) whole = len;
    }
    if (len == 1 or how.digits > 9 or how.negative_order > 4) return fail(ERROR_INVALID_PARAMETER);
    const end = whole + how.digits;
    if (end + 1 > digits.len) return fail(ERROR_INVALID_PARAMETER);
    if (len > end) {
        if (digits[end] >= 5) {
            var i = end;
            while (i > 0) {
                i -= 1;
                digits[i] += 1;
                if (digits[i] < 10) break;
                digits[i] = 0;
            }
        }
    } else @memset(digits[len..end], 0);
    var first: usize = 0;
    while (first < whole and digits[first] == 0) first += 1;
    if (first == whole and how.leading_zero != 0) first -= 1;

    const separators = [_]usize{ how.decimal, how.thousand };
    var signs: [2][]const Unit = .{ &.{'.'}, &.{','} };
    if (format != 0) for (separators, &signs) |address, *sign| {
        sign.* = span(address);
        // The documented limit is three characters.
        if (sign.len > 8) return fail(ERROR_INVALID_PARAMETER);
    };

    var result: [2048]Unit = undefined;
    var used: usize = 0;
    const put = struct {
        fn put(to: []Unit, at: *usize, units: []const Unit) void {
            for (units) |unit| {
                to[at.*] = unit;
                at.* += 1;
            }
        }
    }.put;
    const is_zero = for (digits[0..end]) |digit| {
        if (digit != 0) break false;
    } else true;
    const minus = negative and !is_zero;
    if (minus) switch (how.negative_order) {
        0 => put(&result, &used, &.{'('}),
        1 => put(&result, &used, &.{'-'}),
        2 => put(&result, &used, &.{ '-', ' ' }),
        else => {},
    };
    // Whether a separator follows the digit with this many digits after it.
    var breaks: std.StaticBitSet(digits.len) = .empty;
    var at: usize = 0;
    for (0..whole) |group| {
        const size = groupSize(how.grouping, group);
        if (size == 0) break;
        at += size;
        if (at >= whole) break;
        breaks.set(at);
    }
    for (first..whole) |i| {
        put(&result, &used, &.{digits[i] + '0'});
        if (breaks.isSet(whole - 1 - i)) put(&result, &used, signs[1]);
    }
    if (how.digits != 0) {
        put(&result, &used, signs[0]);
        for (digits[whole..end]) |digit| put(&result, &used, &.{digit + '0'});
    }
    if (minus) switch (how.negative_order) {
        0 => put(&result, &used, &.{')'}),
        3 => put(&result, &used, &.{'-'}),
        4 => put(&result, &used, &.{ ' ', '-' }),
        else => {},
    };
    if (sizeOnlyResult(used + 1, out, capacity)) |size| return size;
    const target: [*]align(1) Unit = @ptrFromInt(trace.addr(out));
    @memcpy(target[0..used], result[0..used]);
    target[used] = 0;
    return @intCast(used + 1);
}

pub fn GetNumberFormatA(Locale: u32, dwFlags: u32, lpValue: usize, lpFormat: usize, lpNumberStr: usize, cchNumber: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatNumber(u8, dwFlags, lpValue, lpFormat, lpNumberStr, cchNumber);
}

pub fn GetNumberFormatW(Locale: u32, dwFlags: u32, lpValue: usize, lpFormat: usize, lpNumberStr: usize, cchNumber: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatNumber(u16, dwFlags, lpValue, lpFormat, lpNumberStr, cchNumber);
}

test "GetNumberFormat groups, rounds and signs" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const S = struct {
        var out: [64]u8 = undefined;
        var format: NumberFormat = .{};
        fn expect(want: []const u8, value: [*:0]const u8, with: ?NumberFormat) !void {
            if (with) |given| {
                format = given;
                format.decimal = @intCast(@intFromPtr(","));
                format.thousand = @intCast(@intFromPtr("."));
            }
            const len = GetNumberFormatA(0x409, 0, @intFromPtr(value), if (with == null) 0 else @intFromPtr(&format), @intFromPtr(&out), out.len);
            try std.testing.expectEqual(@as(i32, @intCast(want.len + 1)), len);
            try std.testing.expectEqualStrings(want, out[0..want.len]);
        }
    };
    try S.expect("1,234,567.00", "1234567", null);
    try S.expect("-999.99", "-999.994", null);
    try S.expect("1,000.00", "999.995", null);
    try S.expect("0.50", ".5", null);
    try S.expect("0.00", "-0.001", null);
    try S.expect("(1.234.567)", "-1234567", .{ .digits = 0, .negative_order = 0 });
    try S.expect("12.34.567,0", "1234567", .{ .digits = 1, .grouping = 32 });
    try S.expect("1234.567 -", "-1234567", .{ .digits = 0, .grouping = 30, .negative_order = 4 });
    try S.expect(",5", "0.5", .{ .digits = 1, .leading_zero = 0 });
    try std.testing.expectEqual(0, GetNumberFormatA(0x409, 0, @intFromPtr("12a"), 0, @intFromPtr(&S.out), 64));
}

/// Retrieves the locale identifier for the current thread.
/// Implementation status: Partially implemented
pub fn GetThreadLocale() callconv(w32cc.WINAPI) u32 {
    return default_lcid;
}

/// SYSTEMTIME the caller asked to format; null lpDate means "now" on the UTC
/// guest clock (same policy as GetLocalTime).
fn formatInputSystemTime(lpSystemTime: usize) w32.SYSTEMTIME {
    if (lpSystemTime != 0) {
        return @as(*align(1) const w32.SYSTEMTIME, @ptrFromInt(trace.addr(lpSystemTime))).*;
    }
    var now = w32.SYSTEMTIME{};
    kernel32_time.GetLocalTime(@intFromPtr(&now));
    return now;
}

/// The day of the week, 0 for Monday, and month index, folded into range so
/// guest garbage cannot index out of bounds. Windows validates and fails; zine
/// folds like mktime/asctime do.
fn dayOfWeekIndex(st: *const w32.SYSTEMTIME) usize {
    // The weekday is a function of the date, not a free field: real
    // Windows recomputes it (the parameter is ignored), so a caller may leave
    // the struct zeroed. Recompute for a real calendar date; only garbage
    // month/day falls back to folding the caller's wDayOfWeek.
    if (st.wYear >= 1601 and st.wYear <= 30827 and st.wMonth >= 1 and st.wMonth <= 12 and
        st.wDay >= 1 and st.wDay <= std.time.epoch.getDaysInMonth(st.wYear, @fromBackingInt(@intCast(st.wMonth))))
    {
        return @intCast(@mod(@import("../civil_time.zig").daysFromCivil(st.wYear, st.wMonth, st.wDay) + 3, 7));
    }
    return (st.wDayOfWeek % 7 + 6) % 7;
}
fn monthIndex(st: *const w32.SYSTEMTIME) usize {
    return @intCast(@mod(@as(i64, st.wMonth) - 1, 12));
}

const TIME_NOMINUTESORSECONDS = 1;
const TIME_NOSECONDS = 2;
const TIME_NOTIMEMARKER = 4;
const TIME_FORCE24HOURFORMAT = 8;

/// Writes `st` by a picture of GetDateFormat ("dMyg") or GetTimeFormat
/// ("hHmst"), whose fields `fields` lists. A field that the TIME_* `flags`
/// leave out takes the separator before it along.
fn formatPicture(writer: *std.Io.Writer, picture: []const u8, fields: []const u8, st: *const w32.SYSTEMTIME, flags: u32) !void {
    var field_end: usize = 0;
    var i: usize = 0;
    while (i < picture.len) {
        const c = picture[i];
        if (c == '\'') { // Quoted text, in which '' is a quote.
            i += 1;
            while (i < picture.len) : (i += 1) {
                if (picture[i] == '\'') {
                    i += 1;
                    if (i == picture.len or picture[i] != '\'') break;
                }
                try writer.writeByte(picture[i]);
            }
            continue;
        }
        if (std.mem.findScalar(u8, fields, c) == null) {
            try writer.writeByte(c);
            i += 1;
            continue;
        }
        const run = std.mem.findNonePos(u8, picture, i, &.{c}) orelse picture.len;
        const len = run - i;
        i = run;
        const left_out: u32 = switch (c) {
            'm' => TIME_NOMINUTESORSECONDS,
            's' => TIME_NOMINUTESORSECONDS | TIME_NOSECONDS,
            't' => TIME_NOTIMEMARKER,
            else => 0,
        };
        if (flags & left_out != 0) {
            writer.end = field_end;
            continue;
        }
        const number: u16 = switch (c) {
            'd' => st.wDay,
            'M' => st.wMonth,
            'y' => if (len > 2) st.wYear else st.wYear % 100,
            'h' => if (flags & TIME_FORCE24HOURFORMAT != 0) st.wHour else (st.wHour % 12 + 11) % 12 + 1,
            'H' => st.wHour,
            'm' => st.wMinute,
            's' => st.wSecond,
            else => 0,
        };
        switch (c) {
            'g' => {}, // The era, which en-US dates do not show.
            't' => {
                const marker = if (st.wHour < 12) "AM" else "PM";
                try writer.writeAll(marker[0..@min(len, 2)]);
            },
            'd', 'M' => if (len > 2) {
                const name = if (c == 'd') day_names[dayOfWeekIndex(st)] else month_names[monthIndex(st)];
                try writer.writeAll(if (len == 3) name[0..3] else name);
            } else try writer.printInt(number, 10, .lower, .{ .width = len, .fill = '0' }),
            else => try writer.printInt(number, 10, .lower, .{ .width = if (c == 'y') len else @min(len, 2), .fill = '0' }),
        }
        field_end = writer.end;
    }
}

fn formatDateTime(comptime Unit: type, picture_ptr: usize, default: []const u8, fields: []const u8, flags: u32, lpSystemTime: usize, out_ptr: usize, capacity: i32) i32 {
    const st = formatInputSystemTime(lpSystemTime);
    var narrow: [256]u8 = undefined;
    const picture = if (picture_ptr == 0) default else if (Unit == u8) trace.c_span(picture_ptr) else ansi.narrowWide(trace.c_span_w(picture_ptr), &narrow);
    if (trace.enable_tracing) trace.print("KERNEL32: Get{s}Format{s}('{s}', flags={x})\n", .{ if (fields[0] == 'd') "Date" else "Time", if (Unit == u8) "A" else "W", picture, flags });
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    formatPicture(&writer, picture, fields, &st, flags) catch return fail(ERROR_INVALID_PARAMETER);
    return giveText(Unit, writer.buffered(), out_ptr, capacity);
}

/// Formats a date by `lpFormat`, or the picture that the DATE_* flags choose.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn stub_GetDateFormatA(Locale: u32, dwFlags: u32, lpDate: usize, lpFormat: usize, lpDateStr: usize, cchDate: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatDateTime(u8, lpFormat, defaultDatePicture(dwFlags), "dMyg", 0, lpDate, lpDateStr, cchDate);
}

/// Wide GetDateFormat.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn stub_GetDateFormatW(Locale: u32, dwFlags: u32, lpDate: usize, lpFormat: usize, lpDateStr: usize, cchDate: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatDateTime(u16, lpFormat, defaultDatePicture(dwFlags), "dMyg", 0, lpDate, lpDateStr, cchDate);
}

/// The picture of DATE_LONGDATE, of DATE_YEARMONTH, else of DATE_SHORTDATE.
fn defaultDatePicture(flags: u32) []const u8 {
    return localeInfoValue(if (flags & 0x2 != 0) 0x20 else if (flags & 0x8 != 0) 0x1006 else 0x1F).?;
}

/// Formats a time by `lpFormat`, else as "h:mm:ss tt", or as "HH:mm:ss" with
/// TIME_FORCE24HOURFORMAT.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn stub_GetTimeFormatA(Locale: u32, dwFlags: u32, lpTime: usize, lpFormat: usize, lpTimeStr: usize, cchTime: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatDateTime(u8, lpFormat, defaultTimePicture(dwFlags), "hHmst", dwFlags, lpTime, lpTimeStr, cchTime);
}

/// Wide GetTimeFormat.
/// Implementation status: Partially implemented (en-US for every locale)
pub fn stub_GetTimeFormatW(Locale: u32, dwFlags: u32, lpTime: usize, lpFormat: usize, lpTimeStr: usize, cchTime: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    return formatDateTime(u16, lpFormat, defaultTimePicture(dwFlags), "hHmst", dwFlags, lpTime, lpTimeStr, cchTime);
}

fn defaultTimePicture(flags: u32) []const u8 {
    return if (flags & TIME_FORCE24HOURFORMAT != 0) "HH:mm:ss" else localeInfoValue(0x1003).?;
}

/// --- String functions (lstr*) ---
/// Copies `src` and its NUL to guest address `dst`, after the string there when
/// `append`, and returns `dst`: null for a null source or destination.
fn copyString(comptime Unit: type, dst: usize, src: usize, append: bool) usize {
    if (dst == 0 or src == 0) return 0;
    const text = guestText(Unit, src, -1, 0);
    const out = @as([*]Unit, @ptrFromInt(trace.addr(dst))) + if (append) guestText(Unit, dst, -1, 0).len else 0;
    // The source may lie in the destination.
    @memmove(out[0..text.len], text);
    out[text.len] = 0;
    return dst;
}

/// Copies at most `max` units of `src`, a NUL included, to `dst`; a null source
/// yields an empty string.
fn copyStringN(comptime Unit: type, dst: usize, src: usize, max: i32) usize {
    if (dst == 0 or max <= 0) return dst;
    const text = guestText(Unit, src, -1, 0);
    var len = @min(text.len, @as(usize, @intCast(max)) - 1);
    // Never split a surrogate pair: a cut after a high half would hand the
    // guest an unpaired surrogate.
    if (Unit == u16 and len > 0 and len < text.len and text[len - 1] & 0xFC00 == 0xD800) len -= 1;
    const out = @as([*]Unit, @ptrFromInt(trace.addr(dst)));
    @memmove(out[0..len], text[0..len]);
    out[len] = 0;
    return dst;
}

/// Copies a string to a buffer.
/// Implementation status: Fully implemented
pub fn lstrcpyA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    return copyString(u8, lpString1, lpString2, false);
}

/// Copies a Unicode string to a buffer.
/// Implementation status: Fully implemented
pub fn lstrcpyW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    return copyString(u16, lpString1, lpString2, false);
}

/// Appends one string to another.
/// Implementation status: Fully implemented
pub fn lstrcatA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    return copyString(u8, lpString1, lpString2, true);
}

/// Appends one Unicode string to another.
/// Implementation status: Fully implemented
pub fn lstrcatW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    return copyString(u16, lpString1, lpString2, true);
}

/// Copies a specified number of characters from a source string into a buffer.
/// Implementation status: Fully implemented
pub fn lstrcpynA(lpString1: usize, lpString2: usize, iMaxLength: i32) callconv(w32cc.WINAPI) usize {
    return copyStringN(u8, lpString1, lpString2, iMaxLength);
}

/// Copies a specified number of characters from a source Unicode string into a buffer.
/// Implementation status: Fully implemented
pub fn lstrcpynW(lpString1: usize, lpString2: usize, iMaxLength: i32) callconv(w32cc.WINAPI) usize {
    return copyStringN(u16, lpString1, lpString2, iMaxLength);
}

/// Returns the length of the specified string (not including the terminating null character).
/// Implementation status: Fully implemented
pub fn lstrlenA(lpString: usize) callconv(w32cc.WINAPI) i32 {
    return @intCast(guestText(u8, lpString, -1, 0).len);
}

/// Returns the length of the specified Unicode string.
/// Implementation status: Fully implemented
pub fn lstrlenW(lpString: usize) callconv(w32cc.WINAPI) i32 {
    return @intCast(guestText(u16, lpString, -1, 0).len);
}

/// Compares two character strings.
/// Implementation status: Partially implemented
pub fn lstrcmpA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return orderSign(std.mem.order(u8, trace.c_span(lpString1), trace.c_span(lpString2)));
}

/// Compares two character strings. The comparison is not case-sensitive.
/// Implementation status: Partially implemented
pub fn lstrcmpiA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return compareAnsiFolded(trace.c_span(lpString1), trace.c_span(lpString2));
}

/// Compares two Unicode character strings.
/// Implementation status: Partially implemented
pub fn lstrcmpW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return orderSign(std.mem.order(u16, trace.c_span_w(lpString1), trace.c_span_w(lpString2)));
}

/// Compares two Unicode character strings. The comparison is not case-sensitive
/// and folds whole code points, so an astral capital (Deseret U+10400) meets
/// its small (U+10428).
/// Implementation status: Partially implemented
pub fn lstrcmpiW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return text_utils.eqlWideIgnoreCase(trace.c_span_w(lpString1), trace.c_span_w(lpString2));
}

/// Returns the language identifier of the user default locale.
/// Implementation status: Partially implemented
pub fn GetUserDefaultLangID() callconv(w32cc.WINAPI) u16 {
    return default_lcid;
}

// Tests

const testing = std.testing;

fn formatDate(st: *const w32.SYSTEMTIME, flags: u32, buf: []u8) []const u8 {
    const n = stub_GetDateFormatA(0, flags, @intFromPtr(st), 0, @intFromPtr(buf.ptr), @intCast(buf.len));
    return std.mem.sliceTo(buf[0..@intCast(n - 1)], 0);
}

fn formatTime(st: *const w32.SYSTEMTIME, flags: u32, buf: []u8) []const u8 {
    const n = stub_GetTimeFormatA(0, flags, @intFromPtr(st), 0, @intFromPtr(buf.ptr), @intCast(buf.len));
    return std.mem.sliceTo(buf[0..@intCast(n - 1)], 0);
}

test "lstrcmpiW preserves non-ASCII UTF-16 code units" {
    // Each pair also pins its exact sign: `!= 0` plus antisymmetry alone
    // pass under a reversed comparator (or one returning a code-unit
    // difference instead of -1/1), which would invert every guest
    // ordering check on non-ASCII names.
    const pairs = .{
        .{ [_:0]u16{0x0101}, [_:0]u16{0x0201}, @as(i32, -1) },
        .{ [_:0]u16{0x0161}, [_:0]u16{'a'}, @as(i32, 1) },
        .{ [_:0]u16{ 0xD83D, 0xDE00 }, [_:0]u16{ 0xD83D, 0xDF00 }, @as(i32, -1) },
    };
    inline for (pairs) |pair| {
        var first_text = pair[0];
        var second_text = pair[1];
        const first = @intFromPtr(&first_text);
        const second = @intFromPtr(&second_text);
        try testing.expectEqual(pair[2], lstrcmpiW(first, second));
        try testing.expectEqual(-pair[2], lstrcmpiW(second, first));
        try testing.expectEqual(@as(i32, 0), lstrcmpiW(first, first));
    }

    const upper = [_:0]u16{ 'A', 0x0101, 'Z' };
    const lower = [_:0]u16{ 'a', 0x0101, 'z' };
    try testing.expectEqual(@as(i32, 0), lstrcmpiW(@intFromPtr(&upper), @intFromPtr(&lower)));
    try testing.expect(lstrcmpiW(@intFromPtr(&[_:0]u16{}), @intFromPtr(&lower)) < 0);
}

test "lstrcmpiW folds case beyond ASCII" {
    const pairs = .{
        .{ [_:0]u16{0x00C9}, [_:0]u16{0x00E9} }, // E acute
        .{ [_:0]u16{0x0178}, [_:0]u16{0x00FF} }, // y diaeresis
        .{ [_:0]u16{0x0410}, [_:0]u16{0x0430} }, // Cyrillic a
        .{ [_:0]u16{0x0391}, [_:0]u16{0x03B1} }, // Greek alpha
        .{ [_:0]u16{ 'S', 0x00E9 }, [_:0]u16{ 's', 0x00C9 } },
    };
    inline for (pairs) |pair| {
        var first_text = pair[0];
        var second_text = pair[1];
        try testing.expectEqual(@as(i32, 0), lstrcmpiW(@intFromPtr(&first_text), @intFromPtr(&second_text)));
    }

    // Case folding must not make unrelated letters equal. Cyrillic small a
    // (U+0430) folds to itself, above Latin 'a', so the order is +1. Pin the
    // sign, not merely non-zero, or a reversed comparator passes.
    const cyrillic = [_:0]u16{0x0430};
    const latin = [_:0]u16{'a'};
    try testing.expectEqual(@as(i32, 1), lstrcmpiW(@intFromPtr(&cyrillic), @intFromPtr(&latin)));
    try testing.expectEqual(@as(i32, -1), lstrcmpiW(@intFromPtr(&latin), @intFromPtr(&cyrillic)));
}

test "lstrcmpiA folds accented CP1252 bytes" {
    const upper = [_:0]u8{0xC9}; // E acute
    const lower = [_:0]u8{0xE9}; // e acute
    try testing.expectEqual(@as(i32, 0), lstrcmpiA(@intFromPtr(&upper), @intFromPtr(&lower)));
}

test "GetDateFormatA derives the weekday from the date, not the caller field" {
    // The usual zeroed-struct idiom stores wDayOfWeek = 0 (Sunday); real
    // Windows ignores the field and recomputes it, so a leap-day date must
    // still print Thursday.
    const zeroed: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29 };
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Thursday, February 29, 2024", formatDate(&zeroed, 0x2, &buf));
    // A wrong weekday is corrected the same way (2024-02-29 was Thursday).
    const wrong: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDayOfWeek = 1, .wDay = 29 };
    try testing.expectEqualStrings("Thursday, February 29, 2024", formatDate(&wrong, 0x2, &buf));
}

test "lstrcpynA with null source writes an empty string" {
    var dst: [4]u8 = @splat(0xFF);
    _ = lstrcpynA(@intFromPtr(&dst), 0, 4);
    try testing.expectEqualSlices(u8, &[_]u8{0}, dst[0..1]);
}

test "lstrcpynW never splits a surrogate pair" {
    // "a" + U+1F600 (high D83D, low DE00) + "b": a 2-unit budget would copy
    // "a" + the high half alone, leaving an unpaired surrogate.
    const src = [_:0]u16{ 'a', 0xD83D, 0xDE00, 'b', 0 };
    var dst: [8]u16 = @splat(0xFFFF);
    _ = lstrcpynW(@intFromPtr(&dst), @intFromPtr(&src), 3);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 0 }, dst[0..2]);
    // A budget that holds both halves copies the pair whole.
    var dst2: [8]u16 = @splat(0xFFFF);
    _ = lstrcpynW(@intFromPtr(&dst2), @intFromPtr(&src), 4);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 0xD83D, 0xDE00, 0 }, dst2[0..4]);
}

test "GetDateFormatA honors the caller's SYSTEMTIME" {
    // Leap day pins the calendar arithmetic; wDayOfWeek 4 = Thursday.
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDayOfWeek = 4, .wDay = 29 };

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("2/29/2024", formatDate(&st, 0, &buf)); // DATE_SHORTDATE
    try testing.expectEqualStrings("Thursday, February 29, 2024", formatDate(&st, 0x2, &buf)); // DATE_LONGDATE
    try testing.expectEqualStrings("February 2024", formatDate(&st, 0x8, &buf)); // DATE_YEARMONTH
}

test "GetDateFormatA buffer semantics follow Win32" {
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 29 };
    var buf: [64]u8 = undefined;

    // cchDate == 0 queries the required size including the NUL.
    try testing.expectEqual(@as(i32, "2/29/2024".len + 1), stub_GetDateFormatA(0, 0, @intFromPtr(&st), 0, 0, 0));

    // A buffer that cannot hold text + NUL fails without touching it.
    @memset(&buf, 0xCD);
    try testing.expectEqual(@as(i32, 0), stub_GetDateFormatA(0, 0, @intFromPtr(&st), 0, @intFromPtr(&buf), "2/29/2024".len));
    for (buf) |byte| try testing.expectEqual(@as(u8, 0xCD), byte);

    // Exactly text + NUL succeeds.
    try testing.expectEqual(@as(i32, "2/29/2024".len + 1), stub_GetDateFormatA(0, 0, @intFromPtr(&st), 0, @intFromPtr(&buf), "2/29/2024".len + 1));
    try testing.expectEqualStrings("2/29/2024", std.mem.sliceTo(&buf, 0));

    // Out-of-range month folds into range instead of indexing out of bounds:
    // wMonth 25 is 24 months past January 1970-style, i.e. month index 0,
    // and wDayOfWeek 0 is Sunday.
    const weird: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 25, .wDay = 1 };
    try testing.expectEqualStrings("Sunday, January 01, 2024", formatDate(&weird, 0x2, &buf));
    try testing.expectEqual(
        @as(i32, "Sunday, January 01, 2024".len + 1),
        stub_GetDateFormatA(0, 0x2, @intFromPtr(&weird), 0, 0, 0),
    );
}

test "GetTimeFormatA formats en-US 12-hour clock with AM/PM" {
    var buf: [64]u8 = undefined;

    const afternoon: w32.SYSTEMTIME = .{ .wHour = 13, .wMinute = 5, .wSecond = 9 };
    try testing.expectEqualStrings("1:05:09 PM", formatTime(&afternoon, 0, &buf));

    // Midnight is hour 12 AM, noon is hour 12 PM on a 12-hour clock.
    const midnight: w32.SYSTEMTIME = .{ .wHour = 0, .wMinute = 15 };
    try testing.expectEqualStrings("12:15:00 AM", formatTime(&midnight, 0, &buf));
    const noon: w32.SYSTEMTIME = .{ .wHour = 12 };
    try testing.expectEqualStrings("12:00:00 PM", formatTime(&noon, 0, &buf));

    // TIME_NOSECONDS 0x2 / TIME_NOMINUTESORSECONDS 0x1 / TIME_FORCE24HOURFORMAT 0x8
    try testing.expectEqualStrings("1:05 PM", formatTime(&afternoon, 0x2, &buf));
    try testing.expectEqualStrings("1 PM", formatTime(&afternoon, 0x1, &buf));
    try testing.expectEqualStrings("13:05:09", formatTime(&afternoon, 0x8, &buf));
}

test "LCMapStringEx maps case and reports Win32 lengths" {
    // A non-Latin script, to keep the mapping from being ASCII-only. Sharp s
    // has no single code point uppercase mapping and stays as it is.
    var src = [_:0]u16{ 0x0436, 0x0430, 0x00E9, 'a', 0x00DF };
    const src_va = @intFromPtr(&src);
    var dst: [16]u16 = undefined;

    try testing.expectEqual(@as(i32, 6), LCMapStringEx(0, LCMAP_UPPERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0x0416, 0x0410, 0x00C9, 'A', 0x00DF, 0 }, dst[0..6]);

    try testing.expectEqual(@as(i32, 6), LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0x0436, 0x0430, 0x00E9, 'a', 0x00DF, 0 }, dst[0..6]);

    // Counted or not, the terminator is a character of the source: a guest
    // that sizes its buffer with -1 needs room for it.
    try testing.expectEqual(@as(i32, 6), LCMapStringEx(0, 0, src_va, 6, 0, 0, 0, 0, 0));
    try testing.expectEqual(@as(i32, 6), LCMapStringEx(0, 0, src_va, -1, 0, 0, 0, 0, 0));
}

test "LCMapStringEx and LCMapStringW fold astral letters as code points" {
    // Deseret capital U+10400 (D801 DC00) lowers to U+10428 (D801 DC28);
    // a per-unit loop would leave it unfolded. A destination of one unit must
    // not receive the lone high half either.
    var src = [_:0]u16{ 0xD801, 0xDC00, 'a' };
    const src_va = @intFromPtr(&src);
    var dst: [8]u16 = @splat(0xFFFF);

    try testing.expectEqual(@as(i32, 4), LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC28, 'a', 0 }, dst[0..4]);

    try testing.expectEqual(@as(i32, 4), LCMapStringW(default_lcid, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len));
    try testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC28, 'a', 0 }, dst[0..4]);

    var one: [1]u16 = .{0xFFFF};
    try testing.expectEqual(@as(i32, 0), LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&one), 1, 0, 0, 0));
    try testing.expectEqual(@as(u16, 0xFFFF), one[0]);
    try testing.expectEqual(@as(i32, 0), LCMapStringW(default_lcid, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&one), 1));
    try testing.expectEqual(@as(u16, 0xFFFF), one[0]);
}

const LANG_TR: u32 = 0x041F;

/// Map `text` with LCMapStringW under `locale` and return what it wrote.
fn mapWide(text: []const u16, locale: u32, flags: u32, out: []u16) ![]const u16 {
    const n = LCMapStringW(locale, flags, @intFromPtr(text.ptr), @intCast(text.len), @intFromPtr(out.ptr), @intCast(out.len));
    if (n <= 0) return error.LCMapStringWFailed;
    return out[0..@intCast(n)];
}

test "LCMapStringW lowercases I to dotless in a Turkish locale" {
    const src = [_]u16{ 'I', 'S', 'T', 'A', 'N', 'B', 'U', 'L' };
    var out: [16]u16 = undefined;

    try testing.expectEqualSlices(u16, &[_]u16{ 0x131, 's', 't', 'a', 'n', 'b', 'u', 'l' }, try mapWide(&src, LANG_TR, LCMAP_LOWERCASE, &out));

    // Every other locale keeps the Unicode default mapping.
    try testing.expectEqualSlices(u16, &[_]u16{ 'i', 's', 't', 'a', 'n', 'b', 'u', 'l' }, try mapWide(&src, default_lcid, LCMAP_LOWERCASE, &out));
    try testing.expectEqualSlices(u16, &[_]u16{ 'i', 's', 't', 'a', 'n', 'b', 'u', 'l' }, try mapWide(&src, 0x0400, LCMAP_LOWERCASE, &out)); // LOCALE_USER_DEFAULT
    try testing.expectEqualSlices(u16, &[_]u16{ 'i', 's', 't', 'a', 'n', 'b', 'u', 'l' }, try mapWide(&src, 0, LCMAP_LOWERCASE, &out));
}

test "LCMapStringW uppercases i to dotted in a Turkish locale" {
    const src = [_]u16{ 'i', 'z', 'm', 'i', 'r' };
    var out: [16]u16 = undefined;

    try testing.expectEqualSlices(u16, &[_]u16{ 0x130, 'Z', 'M', 0x130, 'R' }, try mapWide(&src, LANG_TR, LCMAP_UPPERCASE, &out));
    try testing.expectEqualSlices(u16, &[_]u16{ 'I', 'Z', 'M', 'I', 'R' }, try mapWide(&src, default_lcid, LCMAP_UPPERCASE, &out));
}

test "CompareStringW folds I and dotless i together only in Turkish" {
    var plain = [_:0]u16{ 'I', 'Z', 'I', 'R' };
    var dotless = [_:0]u16{ 'I', 'Z', 0x131, 'R' };
    var dotted = [_:0]u16{ 0x130, 'Z', 0x130, 'R' };
    var lower = [_:0]u16{ 'i', 'z', 'i', 'r' };
    const p = @intFromPtr(&plain);
    const l = @intFromPtr(&dotless);
    const d = @intFromPtr(&dotted);
    const lo = @intFromPtr(&lower);

    // Turkish treats I and dotless i as cases of one letter, so NORM_IGNORECASE
    // folds them together; the Unicode default mapping keeps them apart.
    // Pin the direction: != 2 also holds for the reversed order. In the default
    // mapping plain I folds to 'i' (0x69) while dotless i stays 0x131, so
    // "IZIR" sorts before "IZ<dotless>R". In Turkish, plain I folds to dotless
    // i (0x131) and dotted I (0x130) folds to 'i', so the dotted spelling sorts
    // before the dotless one and plain I sorts after dotted I.
    try testing.expectEqual(@as(i32, 2), CompareStringW(LANG_TR, NORM_IGNORECASE, p, -1, l, -1));
    try testing.expectEqual(@as(i32, 1), CompareStringW(default_lcid, NORM_IGNORECASE, p, -1, l, -1));
    try testing.expectEqual(@as(i32, 3), CompareStringW(default_lcid, NORM_IGNORECASE, l, -1, p, -1));

    // Turkish equally folds a dotted I onto a plain i, and still tells a
    // dotted I apart from a dotless one: they are different letters.
    try testing.expectEqual(@as(i32, 2), CompareStringW(LANG_TR, NORM_IGNORECASE, d, -1, lo, -1));
    try testing.expectEqual(@as(i32, 1), CompareStringW(LANG_TR, NORM_IGNORECASE, d, -1, l, -1));
    try testing.expectEqual(@as(i32, 3), CompareStringW(LANG_TR, NORM_IGNORECASE, p, -1, d, -1));
    try testing.expectEqual(@as(i32, 2), CompareStringW(LANG_TR, NORM_IGNORECASE, lo, -1, d, -1));
}

test "CompareStringA compares the counted span, embedded NUL included" {
    // cchCount counts bytes, NULs included: "a\0b" and "a\0c" differ at the
    // third byte. Clamping to the NUL-terminated span reported them equal.
    var b_str = [_:0]u8{ 'a', 0, 'b' };
    var c_str = [_:0]u8{ 'a', 0, 'c' };
    const bp = @intFromPtr(&b_str);
    const cp = @intFromPtr(&c_str);
    // 'b' (0x62) < 'c' (0x63) at the third counted byte, so the order is 1,
    // not merely "not equal" (which the reversed 3 would also satisfy).
    try testing.expectEqual(@as(i32, 1), CompareStringA(default_lcid, 0, bp, 3, cp, 3));
    try testing.expectEqual(@as(i32, 3), CompareStringA(default_lcid, 0, cp, 3, bp, 3));
    try testing.expectEqual(@as(i32, 2), CompareStringA(default_lcid, 0, bp, 3, bp, 3));
    // A counted prefix still compares as that prefix.
    try testing.expectEqual(@as(i32, 2), CompareStringA(default_lcid, 0, bp, 1, cp, 1));
}

test "CompareStringW rejects a null string instead of reading address zero" {
    var text = [_:0]u16{ 'a', 'b' };
    const va = @intFromPtr(&text);

    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, 0, -1, va, -1));
    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, va, -1, 0, -1));
    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, 0, 0, va, -1));
}

test "LCMapStringEx resolves the locale name it is given" {
    var src = [_:0]u16{ 'I', 'R', 'A', 'N' };
    const src_va = @intFromPtr(&src);
    var dst: [8]u16 = undefined;
    const name = std.unicode.utf8ToUtf16LeStringLiteral("tr-TR"); // LPCWSTR

    const n = LCMapStringEx(@intFromPtr(name), LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0);
    try testing.expectEqualSlices(u16, &[_]u16{ 0x131, 'r', 'a', 'n', 0 }, dst[0..@intCast(n)]);

    // A null locale name means the system default, not the guest's language.
    const en = LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0);
    try testing.expectEqualSlices(u16, &[_]u16{ 'i', 'r', 'a', 'n', 0 }, dst[0..@intCast(en)]);
}

test "an unknown locale name falls back to the default mapping" {
    try testing.expectEqual(@as(u32, default_lcid), unicase.lcidFromLocaleName("de-DE"));
    try testing.expectEqual(@as(u32, default_lcid), unicase.lcidFromLocaleName(""));
    try testing.expectEqual(@as(u32, LANG_TR), unicase.lcidFromLocaleName("tr"));
    try testing.expectEqual(@as(u32, LANG_TR), unicase.lcidFromLocaleName("tr_TR"));
    try testing.expectEqual(@as(u32, LANG_TR), unicase.lcidFromLocaleName("TR-tr"));
}

test "GetLocaleInfoW returns the same locale data as GetLocaleInfoA" {
    const LCType_ILANGUAGE: u32 = 0x0001;
    const LCType_SDECIMAL: u32 = 0x000E;
    const LCType_IDEFAULTANSICODEPAGE: u32 = 0x1004;

    var narrow: [64]u8 = undefined;
    var wide: [64]u16 = undefined;

    // Pin the count, not merely > 0: the Win32 contract includes the NUL,
    // so "0409" reports 5 and "." reports 2. Dropping the terminator (or
    // counting it twice) would keep n > 0 and n == w with a wrong buffer size.
    // The table at the end pins the strings.
    const expected = [_]struct { lc: u32, text: []const u8 }{
        .{ .lc = LCType_ILANGUAGE, .text = "0409" },
        .{ .lc = LCType_SDECIMAL, .text = "." },
        .{ .lc = LCType_IDEFAULTANSICODEPAGE, .text = "1252" },
    };
    inline for (expected) |case| {
        const n = GetLocaleInfoA(0, case.lc, @intFromPtr(&narrow), @intCast(narrow.len));
        try testing.expectEqual(@as(i32, @intCast(case.text.len + 1)), n);
        const w = GetLocaleInfoW(0, case.lc, @intFromPtr(&wide), @intCast(wide.len));
        try testing.expectEqual(n, w);
        const narrow_text = std.mem.sliceTo(narrow[0..@intCast(n - 1)], 0);
        const wide_text = std.mem.sliceTo(wide[0..@intCast(w - 1)], 0);
        try testing.expectEqualStrings(case.text, narrow_text);
        try testing.expectEqual(case.text.len, wide_text.len);
        for (wide_text, narrow_text) |wc, nc| try testing.expectEqual(nc, @as(u16, wc));
        try testing.expectEqual(@as(u8, 0), narrow[@intCast(n - 1)]);
        try testing.expectEqual(@as(u16, 0), wide[@intCast(w - 1)]);
    }

    // A language identifier is not a code page number.
    try testing.expectEqualStrings("0409", localeInfoValue(LCType_ILANGUAGE) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings("1252", localeInfoValue(LCType_IDEFAULTANSICODEPAGE) orelse return error.TestUnexpectedResult);
    try testing.expectEqualStrings(".", localeInfoValue(LCType_SDECIMAL) orelse return error.TestUnexpectedResult);
}

test "WideCharToMultiByte joins a surrogate pair into one default character" {
    // U+1F600 has no CP1252 form: it is one character, so it is one '?' and
    // the returned count counts characters, not UTF-16 code units.
    var src = [_:0]u16{ 0xD83D, 0xDE00, 'a', 0x00E9 };
    var dst: [8]u8 = undefined;
    var used_default: i32 = 0;
    const n = WideCharToMultiByte(0, 0, @intFromPtr(&src), -1, @intFromPtr(&dst), dst.len, null, &used_default);
    try testing.expectEqual(@as(i32, 4), n);
    try testing.expectEqualSlices(u8, &.{ '?', 'a', 0xE9, 0 }, dst[0..4]);
    try testing.expectEqual(@as(i32, 1), used_default);

    // Latin-1 text needs no default character.
    const plain = [_:0]u16{ 'c', 0x00E9, 0x20AC };
    var plain_dst: [8]u8 = undefined;
    used_default = 0;
    const m = WideCharToMultiByte(0, 0, @intFromPtr(&plain), -1, @intFromPtr(&plain_dst), plain_dst.len, null, &used_default);
    try testing.expectEqual(@as(i32, 4), m);
    try testing.expectEqualSlices(u8, &.{ 'c', 0xE9, 0x80, 0 }, plain_dst[0..4]);
    try testing.expectEqual(@as(i32, 0), used_default);

    // The size query counts CP1252 bytes (one per code point), not
    // UTF-16 code units, and a short buffer fails with 122.
    const need_pair = WideCharToMultiByte(0, 0, @intFromPtr(&src), -1, 0, 0, null, null);
    try testing.expectEqual(@as(i32, 4), need_pair);
    var tiny: [2]u8 = undefined;
    kernel32_error.SetLastError(0);
    try testing.expectEqual(@as(i32, 0), WideCharToMultiByte(0, 0, @intFromPtr(&src), -1, @intFromPtr(&tiny), tiny.len, null, null));
    try testing.expectEqual(@as(u32, 122), kernel32_error.GetLastError());
}

test "GetLocaleInfo rejects an unknown LCType on both widths" {
    var buf: [16]u8 = undefined;
    var wbuf: [16]u16 = undefined;
    try testing.expectEqual(@as(i32, 0), GetLocaleInfoA(0, 0x7FFF, @intFromPtr(&buf), @intCast(buf.len)));
    try testing.expectEqual(@as(i32, 0), GetLocaleInfoW(0, 0x7FFF, @intFromPtr(&wbuf), @intCast(wbuf.len)));
}

test "MultiByteToWideChar CP_UTF8 decodes UTF-8, astral counts 2 units" {
    var src = [_:0]u8{ 0xC3, 0xA9, 0xE4, 0xBD, 0xA0, 0xF0, 0x9F, 0x98, 0x80 };
    var dst: [16]u16 = undefined;
    const need = MultiByteToWideChar(65001, 0, @intFromPtr(&src), -1, 0, 0);
    try testing.expectEqual(@as(i32, 5), need);
    const n = MultiByteToWideChar(65001, 0, @intFromPtr(&src), -1, @intFromPtr(&dst), dst.len);
    try testing.expectEqual(@as(i32, 5), n);
    try testing.expectEqualSlices(u16, &.{ 0xE9, 0x4F60, 0xD83D, 0xDE00, 0 }, dst[0..5]);
    var bad = [_]u8{ 'a', 0xFF, 'b' };
    var dst2: [8]u16 = undefined;
    const m = MultiByteToWideChar(65001, 0, @intFromPtr(&bad), 3, @intFromPtr(&dst2), dst2.len);
    try testing.expectEqual(@as(i32, 3), m);
    try testing.expectEqualSlices(u16, &.{ 'a', 0xFFFD, 'b' }, dst2[0..3]);
    const small = MultiByteToWideChar(65001, 0, @intFromPtr(&src), 9, @intFromPtr(&dst), 2);
    try testing.expectEqual(@as(i32, 0), small);
}

test "WideCharToMultiByte CP_UTF8 encodes without splitting sequences" {
    var src = [_:0]u16{ 0xE9, 0x4F60, 0xD83D, 0xDE00 };
    var dst: [16]u8 = undefined;
    var used: i32 = 1;
    const need = WideCharToMultiByte(65001, 0, @intFromPtr(&src), -1, 0, 0, null, &used);
    try testing.expectEqual(@as(i32, 10), need);
    try testing.expectEqual(@as(i32, 0), used);
    const n = WideCharToMultiByte(65001, 0, @intFromPtr(&src), -1, @intFromPtr(&dst), dst.len, null, &used);
    try testing.expectEqual(@as(i32, 10), n);
    try testing.expectEqualSlices(u8, &.{ 0xC3, 0xA9, 0xE4, 0xBD, 0xA0, 0xF0, 0x9F, 0x98, 0x80, 0 }, dst[0..10]);
    // A buffer too small for the whole string fails with
    // ERROR_INSUFFICIENT_BUFFER (122); the size-query result above is what
    // sizes the retry.
    var small: [4]u8 = undefined;
    kernel32_error.SetLastError(0);
    const m = WideCharToMultiByte(65001, 0, @intFromPtr(&src), -1, @intFromPtr(&small), small.len, null, null);
    try testing.expectEqual(@as(i32, 0), m);
    try testing.expectEqual(@as(u32, 122), kernel32_error.GetLastError());
    var lone = [_:0]u16{ 'a', 0xD800, 'b' };
    var dst2: [8]u8 = undefined;
    const k = WideCharToMultiByte(65001, 0, @intFromPtr(&lone), -1, @intFromPtr(&dst2), dst2.len, null, null);
    try testing.expectEqual(@as(i32, 6), k);
    try testing.expectEqualSlices(u8, &.{ 'a', 0xEF, 0xBF, 0xBD, 'b', 0 }, dst2[0..6]);
}

test "GetStringTypeA takes the locale before the info type" {
    var types: [2]u16 = undefined;
    try testing.expectEqual(@as(i32, 1), GetStringTypeA(0x409, 1, @intFromPtr("a7"), 2, @intFromPtr(&types)));
    try testing.expect(types[0] & C1_ALPHA != 0);
    try testing.expect(types[1] & C1_DIGIT != 0);
}

test "GetStringType answers CT_CTYPE2 and CT_CTYPE3 with the winnls.h values" {
    try testing.expectEqual(C2_LEFTTORIGHT, getCharBidiClass('A'));
    try testing.expectEqual(C2_LEFTTORIGHT, getCharBidiClass(0x0061));
    try testing.expectEqual(C2_RIGHTTOLEFT, getCharBidiClass(0x05D0));
    try testing.expectEqual(C2_RIGHTTOLEFT, getCharBidiClass(0x0627));
    try testing.expectEqual(C2_EUROPENUMBER, getCharBidiClass('0'));
    try testing.expectEqual(C2_ARABICNUMBER, getCharBidiClass(0x0660));
    try testing.expectEqual(C2_EUROPENUMBER, getCharBidiClass(0x06F0));
    try testing.expectEqual(C2_EUROPESEPARATOR, getCharBidiClass('+'));
    try testing.expectEqual(C2_COMMONSEPARATOR, getCharBidiClass('.'));
    try testing.expectEqual(C2_EUROPETERMINATOR, getCharBidiClass('$'));
    try testing.expectEqual(@as(u16, 0), getCharBidiClass(0xD83D));
    try testing.expect((getCharType3(0x30A2) & C3_KATAKANA) != 0);
    try testing.expect((getCharType3(0x3042) & C3_HIRAGANA) != 0);
    try testing.expectEqual(C3_KATAKANA | C3_HALFWIDTH | C3_ALPHA, getCharType3(0xFF66));
    try testing.expect((getCharType3(0xFF21) & C3_FULLWIDTH) != 0);
    try testing.expectEqual(C3_ALPHA, getCharType3('A'));
    try testing.expectEqual(C3_SYMBOL, getCharType3('!'));
    try testing.expectEqual(0, getCharType3('1'));
    try testing.expectEqual(C2_WHITESPACE, getCharBidiClass(' '));
    try testing.expectEqual(C2_SEGMENTSEPARATOR, getCharBidiClass('\t'));
    try testing.expectEqual(C2_BLOCKSEPARATOR, getCharBidiClass('\n'));
    try testing.expectEqual(C2_OTHERNEUTRAL, getCharBidiClass('!'));
    try testing.expectEqual(0, getCharBidiClass(0x0301)); // C2_NOTAPPLICABLE
    // The NUL that a negative count takes in has its entry too.
    var types: [2]u16 = @splat(0xAAAA);
    try testing.expectEqual(1, GetStringTypeW(4, @intFromPtr(&[_:0]u16{0x3042}), -1, @intFromPtr(&types)));
    try testing.expectEqualSlices(u16, &.{ C3_HIRAGANA | C3_FULLWIDTH | C3_ALPHA, 0 }, &types);
    try testing.expectEqual(0, GetStringTypeA(0, 3, @intFromPtr("a"), 1, @intFromPtr(&types)));
    try testing.expectEqual(ERROR_INVALID_FLAGS, kernel32_error.GetLastError());
}

test "GetDateFormatW and GetTimeFormatW widen the narrow formatters" {
    // Unicode (wide) Delphi/VCL guests format dates through the W APIs.
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDayOfWeek = 4, .wDay = 29, .wHour = 13, .wMinute = 5, .wSecond = 9 };

    var wbuf: [64]u16 = undefined;
    // Size query: cch == 0 reports wide units including the NUL.
    try testing.expectEqual(@as(i32, "2/29/2024".len + 1), stub_GetDateFormatW(0, 0, @intFromPtr(&st), 0, 0, 0));
    try testing.expectEqual(@as(i32, "1:05:09 PM".len + 1), stub_GetTimeFormatW(0, 0, @intFromPtr(&st), 0, 0, 0));

    const n = stub_GetDateFormatW(0, 0x2, @intFromPtr(&st), 0, @intFromPtr(&wbuf), @intCast(wbuf.len));
    try testing.expectEqual(@as(i32, "Thursday, February 29, 2024".len + 1), n);
    try testing.expectEqualSlices(u16, &.{ 'T', 'h', 'u', 'r', 's', 'd', 'a', 'y', ',', ' ', 'F', 'e', 'b', 'r', 'u', 'a', 'r', 'y', ' ', '2', '9', ',', ' ', '2', '0', '2', '4', 0 }, wbuf[0..@intCast(n)]);

    const m = stub_GetTimeFormatW(0, 0, @intFromPtr(&st), 0, @intFromPtr(&wbuf), @intCast(wbuf.len));
    try testing.expectEqual(@as(i32, "1:05:09 PM".len + 1), m);
    try testing.expectEqualSlices(u16, &.{ '1', ':', '0', '5', ':', '0', '9', ' ', 'P', 'M', 0 }, wbuf[0..@intCast(m)]);

    // A too-small wide buffer fails without touching the output.
    @memset(&wbuf, 0xCDCD);
    try testing.expectEqual(@as(i32, 0), stub_GetDateFormatW(0, 0, @intFromPtr(&st), 0, @intFromPtr(&wbuf), "2/29/2024".len));
    for (wbuf) |unit| try testing.expectEqual(@as(u16, 0xCDCD), unit);
}

test "FormatMessageW widens FormatMessageA text" {
    var buf: [64]u16 = undefined;
    const n = FormatMessageW(0, null, 2101, 0, &buf, @intCast(buf.len), null);
    try testing.expectEqual(@as(u32, "invalid directive in preprocessed RC file\n".len), n);
    try testing.expectEqualStrings("invalid directive in preprocessed RC file\n", blk: {
        var narrow: [128]u8 = undefined;
        break :blk text_utils.wideToUtf8(buf[0..n], &narrow);
    });
    // FROM_STRING reads a wide source.
    const src_w: [6]u16 = .{ 'h', 'e', 'l', 'l', 'o', 0 };
    const m = FormatMessageW(0x0400, @ptrCast(@constCast(&src_w)), 0, 0, &buf, @intCast(buf.len), null);
    try testing.expectEqual(@as(u32, 5), m);
    try testing.expectEqualSlices(u16, &.{ 'h', 'e', 'l', 'l', 'o', 0 }, buf[0..6]);
    // A buffer that is too small fails the call.
    try testing.expectEqual(0, FormatMessageW(0, null, 2101, 0, &buf, 3, null));
    try testing.expectEqual(ERROR_INSUFFICIENT_BUFFER, kernel32_error.GetLastError());
}

test "FormatMessageW decodes CP1252 bytes, not UTF-8, and keeps pairs whole" {
    var buf2: [64]u16 = undefined;
    // CP1252 0xE9 is "e-acute", 0x80 is the euro sign: widening the ANSI
    // bytes as UTF-8 turned each into U+FFFD.
    const src_w: [5]u16 = .{ 'c', 'a', 'f', 0x00E9, 0 };
    const m = FormatMessageW(0x0400, @ptrCast(@constCast(&src_w)), 0, 0, &buf2, @intCast(buf2.len), null);
    try testing.expectEqual(@as(u32, 4), m);
    try testing.expectEqualSlices(u16, &.{ 'c', 'a', 'f', 0x00E9, 0 }, buf2[0..5]);
    const euro_w: [3]u16 = .{ 'a', 0x20AC, 0 };
    const e = FormatMessageW(0x0400, @ptrCast(@constCast(&euro_w)), 0, 0, &buf2, @intCast(buf2.len), null);
    try testing.expectEqual(@as(u32, 2), e);
    try testing.expectEqualSlices(u16, &.{ 'a', 0x20AC, 0 }, buf2[0..3]);
}

test "lstrcmpiW folds astral letters as code points" {
    // Deseret capital U+10400 vs small U+10428 share the high surrogate
    // D801; folding unit by unit never sees the case pair.
    const cap = [_:0]u16{ 0xD801, 0xDC00 };
    const small = [_:0]u16{ 0xD801, 0xDC28 };
    try testing.expectEqual(@as(i32, 0), lstrcmpiW(@intFromPtr(&cap), @intFromPtr(&small)));
}

test "FormatMessage knows the common system errors by number" {
    var buf: [128]u8 = undefined;
    for ([_]u32{ 2, 5, 9999 }, [_][]const u8{ "The system cannot find the file specified.\r\n", "Access is denied.\r\n", "Error message not available.\n" }) |id, want| {
        const len = FormatMessageA(FORMAT_MESSAGE_FROM_SYSTEM, null, id, 0, &buf, buf.len, null);
        try std.testing.expectEqualStrings(want, buf[0..len]);
    }
}

test "FormatMessageA returns a caller's string whole and terminated" {
    if (comptime !@import("../../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    const cases = [_][:0]const u8{ "hello", "" };
    for (cases) |text| {
        var out: [16]u8 = @splat(0xAA);
        try std.testing.expectEqual(text.len, FormatMessageA(FORMAT_MESSAGE_FROM_STRING, @ptrCast(@constCast(text.ptr)), 0, 0, &out, out.len, null));
        try std.testing.expectEqualStrings(text, std.mem.sliceTo(&out, 0));
        try std.testing.expectEqual(0xAA, out[text.len + 1]);

        var slot: [2]u32 = @splat(0xAAAAAAAA);
        try std.testing.expectEqual(text.len, FormatMessageA(FORMAT_MESSAGE_FROM_STRING | FORMAT_MESSAGE_ALLOCATE_BUFFER, @ptrCast(@constCast(text.ptr)), 0, 0, @ptrCast(&slot), 0, null));
        // The guest's variable is 4 bytes, and the next one is not ours.
        try std.testing.expectEqual(0xAAAAAAAA, slot[1]);
        const message: [*:0]const u8 = @ptrFromInt(trace.addr(slot[0]));
        try std.testing.expectEqualStrings(text, std.mem.span(message));
        shared.raw_free(@constCast(message));
    }
    var short: [4]u8 = undefined;
    kernel32_error.SetLastError(0);
    try std.testing.expectEqual(0, FormatMessageA(FORMAT_MESSAGE_FROM_STRING, @ptrCast(@constCast("hello")), 0, 0, &short, short.len, null));
    try std.testing.expectEqual(ERROR_INSUFFICIENT_BUFFER, kernel32_error.GetLastError());
}

test "the LCTYPEs have their winnls.h values" {
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 9, .wDay = 1 }; // A Sunday.
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("Sunday, September 01, 2024", formatDate(&st, 0x2, &buf));
    const expected = [_]struct { u32, []const u8 }{
        .{ 0x0C, "," },         .{ 0x0F, "," },   .{ 0x14, "$" },       .{ 0x1D, "/" },        .{ 0x1E, ":" },
        .{ 0x1F, "M/d/yyyy" },  .{ 0x28, "AM" },  .{ 0x29, "PM" },      .{ 0x2A, "Monday" },   .{ 0x30, "Sunday" },
        .{ 0x31, "Mon" },       .{ 0x37, "Sun" }, .{ 0x38, "January" }, .{ 0x43, "December" }, .{ 0x44, "Jan" },
        .{ 0x4F, "Dec" },       .{ 0x50, "" },    .{ 0x51, "-" },       .{ 0x57, "0" },        .{ 0x5A, "US" },
        .{ 0x1001, "English" }, .{ 0x100C, "6" },
    };
    for (expected) |e| {
        try testing.expectEqual(@as(i32, @intCast(e[1].len + 1)), GetLocaleInfoA(0, e[0], @intFromPtr(&buf), buf.len));
        try testing.expectEqualStrings(e[1], std.mem.sliceTo(&buf, 0));
    }
    try testing.expectEqual(null, localeInfoValue(0x58)); // LOCALE_FONTSIGNATURE is no text.

    // LOCALE_RETURN_NUMBER: a DWORD in the place of the text.
    var number: u32 = 0;
    try testing.expectEqual(4, GetLocaleInfoA(0, 0x2000_1004, @intFromPtr(&number), 4));
    try testing.expectEqual(1252, number);
    try testing.expectEqual(2, GetLocaleInfoW(0, 0x2000_0001, @intFromPtr(&number), 2));
    try testing.expectEqual(0x409, number);

    // A buffer too small fails instead of cutting the value.
    kernel32_error.SetLastError(0);
    try testing.expectEqual(0, GetLocaleInfoA(0, 0x2A, @intFromPtr(&buf), 6));
    try testing.expectEqual(ERROR_INSUFFICIENT_BUFFER, kernel32_error.GetLastError());
}

test "GetDateFormat and GetTimeFormat follow the caller's picture" {
    const st: w32.SYSTEMTIME = .{ .wYear = 2024, .wMonth = 2, .wDay = 9, .wHour = 0, .wMinute = 5, .wSecond = 7 };
    const dates = [_][2][:0]const u8{
        .{ "yyyy-MM-dd", "2024-02-09" },
        .{ "ddd',' MMM dd yy", "Fri, Feb 09 24" },
        .{ "dddd d 'o''clock' h", "Friday 9 o'clock h" },
    };
    const times = [_]struct { u32, [:0]const u8, []const u8 }{
        .{ 0, "HH.mm.ss", "00.05.07" },
        .{ 0, "h:m t d", "12:5 A d" },
        .{ TIME_NOSECONDS, "hh:mm:ss tt", "12:05 AM" },
        .{ TIME_NOTIMEMARKER, "h:mm tt", "12:05" },
    };
    var buf: [64]u8 = undefined;
    for (dates) |case| {
        try testing.expectEqual(@as(i32, @intCast(case[1].len + 1)), stub_GetDateFormatA(0, 0, @intFromPtr(&st), @intFromPtr(case[0].ptr), @intFromPtr(&buf), buf.len));
        try testing.expectEqualStrings(case[1], std.mem.sliceTo(&buf, 0));
    }
    for (times) |case| {
        try testing.expectEqual(@as(i32, @intCast(case[2].len + 1)), stub_GetTimeFormatA(0, case[0], @intFromPtr(&st), @intFromPtr(case[1].ptr), @intFromPtr(&buf), buf.len));
        try testing.expectEqualStrings(case[2], std.mem.sliceTo(&buf, 0));
    }
    var wide: [16]u16 = undefined;
    try testing.expectEqual(5, stub_GetTimeFormatW(0, 0, @intFromPtr(&st), @intFromPtr(std.unicode.utf8ToUtf16LeStringLiteral("mmss")), @intFromPtr(&wide), wide.len));
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("0507"), wide[0..4]);
}

test "code page functions agree on the pages they convert" {
    var info: [18]u8 = undefined;
    for ([_]u32{ 437, 932, 1251 }) |page| {
        try testing.expectEqual(0, IsValidCodePage(page));
        try testing.expectEqual(0, GetCPInfo(page, &info));
        try testing.expectEqual(0, MultiByteToWideChar(page, 0, @intFromPtr("a"), 1, 0, 0));
        try testing.expectEqual(ERROR_INVALID_PARAMETER, kernel32_error.GetLastError());
    }
    try testing.expectEqual(1, IsValidCodePage(CP_UTF8));
    try testing.expectEqual(1, GetCPInfo(CP_UTF8, &info));
    try testing.expectEqualSlices(u8, &.{ 4, 0, 0, 0, '?', 0 }, info[0..6]);
    try testing.expectEqual(1, MultiByteToWideChar(CP_OEMCP, 0, @intFromPtr("a"), 1, 0, 0));

    // MB_ERR_INVALID_CHARS is how a guest tells UTF-8 text from ANSI text.
    kernel32_error.SetLastError(0);
    try testing.expectEqual(0, MultiByteToWideChar(CP_UTF8, 8, @intFromPtr("caf\xE9"), -1, 0, 0));
    try testing.expectEqual(ERROR_NO_UNICODE_TRANSLATION, kernel32_error.GetLastError());

    // The caller's default character takes the place of what has no byte.
    var out: [4]u8 = undefined;
    const src = [_]u16{ '?', 0xD83D, 0xDE00, 0x4F60, 'a' };
    try testing.expectEqual(4, WideCharToMultiByte(CP_ACP, 0, @intFromPtr(&src), src.len, @intFromPtr(&out), out.len, &'_', null));
    try testing.expectEqualStrings("?__a", &out);
}

test "LCMapString fails on a buffer that is too small and on a sort key" {
    var out: [3]u8 = undefined;
    kernel32_error.SetLastError(0);
    try testing.expectEqual(0, LCMapStringA(0, LCMAP_UPPERCASE, @intFromPtr("abc"), -1, @intFromPtr(&out), out.len));
    try testing.expectEqual(ERROR_INSUFFICIENT_BUFFER, kernel32_error.GetLastError());
    try testing.expectEqual(3, LCMapStringA(0, LCMAP_UPPERCASE, @intFromPtr("abc"), 3, @intFromPtr(&out), out.len));
    try testing.expectEqualStrings("ABC", &out);
    try testing.expectEqual(0, LCMapStringA(0, LCMAP_SORTKEY, @intFromPtr("abc"), -1, 0, 0));
    try testing.expectEqual(ERROR_INVALID_FLAGS, kernel32_error.GetLastError());
}

test "MultiByteToWideChar and WideCharToMultiByte ASCII fast path matches full path and handles boundaries" {
    const ascii = "Hello, Win32! 0123456789";
    var wbuf: [32]u16 = @splat(0xCCCC);
    var nbuf: [32]u8 = @splat(0xCC);
    for ([_]u32{ CP_ACP, CP_UTF8 }) |cp| {
        try testing.expectEqual(@as(i32, ascii.len + 1), MultiByteToWideChar(cp, 8, @intFromPtr(ascii.ptr), -1, 0, 0));
        try testing.expectEqual(@as(i32, ascii.len + 1), MultiByteToWideChar(cp, 8, @intFromPtr(ascii.ptr), -1, @intFromPtr(&wbuf), wbuf.len));
        try testing.expect(isPureAsciiWide(wbuf[0 .. ascii.len + 1]));
        var used: i32 = 1;
        try testing.expectEqual(@as(i32, ascii.len + 1), WideCharToMultiByte(cp, 0, @intFromPtr(&wbuf), -1, @intFromPtr(&nbuf), nbuf.len, null, &used));
        try testing.expectEqual(@as(i32, 0), used);
        try testing.expectEqualStrings(ascii, nbuf[0..ascii.len]);
        try testing.expectEqual(@as(u8, 0), nbuf[ascii.len]);
        // Undersized output buffer fails with ERROR_INSUFFICIENT_BUFFER.
        kernel32_error.SetLastError(0);
        try testing.expectEqual(@as(i32, 0), WideCharToMultiByte(cp, 0, @intFromPtr(&wbuf), ascii.len, @intFromPtr(&nbuf), 4, null, null));
        try testing.expectEqual(ERROR_INSUFFICIENT_BUFFER, kernel32_error.GetLastError());
    }
    // Non-ASCII unit at any lane position disables the ASCII wide fast path.
    wbuf[7] = 0x0080;
    try testing.expect(!isPureAsciiWide(wbuf[0..12]));
}
