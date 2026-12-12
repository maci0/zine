const std = @import("std");
const x86_memory = @import("../../x86/memory.zig");
const trace = @import("../../trace.zig");
const unicase = @import("../../unicase.zig");
const text_utils = @import("../../text_utils.zig");

/// The locale Zine emulates. Every locale-answering stub reports it, so it is
/// named once here rather than spelled as 1033, 0x0409 and "0409" at each use.
const default_lcid: u32 = 0x0409;

/// Retrieves information about any valid installed or available code page.
/// Implementation status: Partially implemented
pub fn GetCPInfo(CodePage: u32, lpCPInfo: *anyopaque) callconv(w32cc.WINAPI) i32 {
    _ = CodePage;
    const cpinfo = @as([*]u8, @ptrCast(lpCPInfo));
    @memset(cpinfo[0..18], 0);
    const max_char_size = @as(*u32, @ptrCast(@alignCast(cpinfo)));
    max_char_size.* = 1;
    return 1;
}

/// Retrieves the current Windows ANSI code page identifier for the operating system.
/// Implementation status: Fully implemented
pub fn GetACP() callconv(w32cc.WINAPI) u32 {
    return ansi.code_page;
}

/// Determines whether a specified code page is valid.
/// Implementation status: Partially implemented
pub fn IsValidCodePage(CodePage: u32) callconv(w32cc.WINAPI) i32 {
    _ = CodePage;
    return 1;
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

/// --- Conversion functions ---
/// CP1252 (0 and GetACP()): a single byte maps to one code point, so a
/// surrogate pair encodes to `ansi.default_char` ('?'). CP_UTF8 (65001):
/// strict UTF-8 both ways; invalid sequences decode to U+FFFD per byte
/// (MB_TO_WIDECHAR semantics without MB_ERR_INVALID_CHARS checking).
/// Implementation status: Fully implemented
const CP_UTF8: u32 = 65001;

fn decodeWideAt(wide: []const u16, i: usize) struct { cp: u21, next: usize } {
    const unit = wide[i];
    if (unit >= 0xD800 and unit < 0xDC00 and i + 1 < wide.len and wide[i + 1] >= 0xDC00 and wide[i + 1] < 0xE000) {
        return .{ .cp = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, wide[i + 1]) - 0xDC00), .next = i + 2 };
    }
    if (unit >= 0xD800 and unit < 0xE000) return .{ .cp = 0xFFFD, .next = i + 1 };
    return .{ .cp = unit, .next = i + 1 };
}

/// Decode one UTF-8 step at `i`: a well-formed sequence of length `seq_len`
/// wholly inside `len` decodes; anything else is U+FFFD advancing one byte.
fn decodeUtf8At(mb_str: [*]const u8, len: usize, i: usize) struct { cp: u21, adv: usize } {
    const seq_len = std.unicode.utf8ByteSequenceLength(mb_str[i]) catch 0;
    if (seq_len > 0 and i + seq_len <= len) {
        if (std.unicode.utf8Decode(mb_str[i .. i + seq_len])) |cp| {
            return .{ .cp = cp, .adv = seq_len };
        } else |_| {}
    }
    return .{ .cp = 0xFFFD, .adv = 1 };
}

pub fn MultiByteToWideChar(CodePage: u32, dwFlags: u32, lpMultiByteStr_ptr: usize, cbMultiByte: i32, lpWideCharStr_ptr: usize, cchWideChar: i32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    const is_utf8 = CodePage == CP_UTF8;
    if (CodePage != 0 and CodePage != ansi.code_page and !is_utf8) {
        kernel32_error.SetLastError(1);
        return 0;
    }

    if (lpMultiByteStr_ptr == 0) return 0;
    const mb_str = @as([*]const u8, @ptrFromInt(trace.addr(lpMultiByteStr_ptr)));

    const len: usize = if (cbMultiByte == -1)
        trace.c_span(lpMultiByteStr_ptr).len + 1
    else
        @intCast(cbMultiByte);

    if (trace.enable_tracing and len > 0 and len < 1024) {
        trace.print("MB2WC: ptr=0x{x} ", .{lpMultiByteStr_ptr});
        for (0..@min(len, 16)) |i| trace.print("{x:0>2} ", .{mb_str[i]});
        trace.print(" (cbMultiByte={d}, cchWideChar={d})\n", .{ cbMultiByte, cchWideChar });
    }

    if (!is_utf8) {
        if (cchWideChar == 0 or lpWideCharStr_ptr == 0) return @intCast(len);
        if (lpWideCharStr_ptr < 0x10000) return @intCast(len);
        const wc_str = @as([*]u16, @ptrFromInt(trace.addr(lpWideCharStr_ptr)));
        if (cchWideChar < 0 or @as(usize, @intCast(cchWideChar)) < len) {
            kernel32_error.SetLastError(122);
            return 0;
        }
        for (0..len) |i| wc_str[i] = @intCast(ansi.byteToCodepoint(mb_str[i]));
        return @intCast(len);
    }

    // UTF-8: decode whole code points; invalid byte -> U+FFFD, advance 1.
    // Required wide count counts UTF-16 units (astral = 2).
    var required: usize = 0;
    var i: usize = 0;
    while (i < len) {
        const step = decodeUtf8At(mb_str, len, i);
        required += if (step.cp >= 0x10000) @as(usize, 2) else 1;
        i += step.adv;
    }
    if (cchWideChar == 0 or lpWideCharStr_ptr == 0) return @intCast(required);
    if (lpWideCharStr_ptr < 0x10000) return @intCast(required);
    if (cchWideChar < 0 or @as(usize, @intCast(cchWideChar)) < required) {
        kernel32_error.SetLastError(122);
        return 0;
    }
    const wc_str = @as([*]u16, @ptrFromInt(trace.addr(lpWideCharStr_ptr)));
    var pos: usize = 0;
    i = 0;
    while (i < len) {
        const step = decodeUtf8At(mb_str, len, i);
        if (step.cp >= 0x10000) {
            const v = step.cp - 0x10000;
            wc_str[pos] = @intCast(0xD800 + (v >> 10));
            wc_str[pos + 1] = @intCast(0xDC00 + (v & 0x3FF));
            pos += 2;
        } else {
            wc_str[pos] = @intCast(step.cp);
            pos += 1;
        }
        i += step.adv;
    }
    return @intCast(pos);
}

/// Maps a UTF-16 (wide character) string to a character string.
/// Implementation status: Partially implemented. lpDefaultChar is ignored
/// (unmappable code points always become ansi.default_char) and the output
/// is never NUL-terminated. A buffer too small for the whole string fails
/// with ERROR_INSUFFICIENT_BUFFER, as Win32 does, instead of reporting a
/// truncated success the caller reads as the full string.
pub fn WideCharToMultiByte(CodePage: u32, dwFlags: u32, lpWideCharStr_ptr: usize, cchWideChar: i32, lpMultiByteStr_ptr: usize, cbMultiByte: i32, lpDefaultChar: ?*const u8, lpUsedDefaultChar: ?*i32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    _ = lpDefaultChar;
    const is_utf8 = CodePage == CP_UTF8;
    if (CodePage != 0 and CodePage != ansi.code_page and !is_utf8) {
        kernel32_error.SetLastError(1);
        return 0;
    }

    if (lpWideCharStr_ptr == 0) return 0;
    const wc_str = @as([*]const u16, @ptrFromInt(trace.addr(lpWideCharStr_ptr)));

    const len: usize = if (cchWideChar < 0)
        trace.c_span_w(lpWideCharStr_ptr).len + 1
    else
        @intCast(cchWideChar);

    if (is_utf8) {
        var required: usize = 0;
        var i: usize = 0;
        while (i < len) {
            const d = decodeWideAt(wc_str[0..len], i);
            required += std.unicode.utf8CodepointSequenceLength(d.cp) catch 3;
            i = d.next;
        }
        if (lpUsedDefaultChar) |used| used.* = 0;
        if (cbMultiByte == 0 or lpMultiByteStr_ptr == 0) return @intCast(required);
        if (lpMultiByteStr_ptr < 0x10000) return @intCast(required);
        const cap: usize = if (cbMultiByte < 0) 0 else @intCast(cbMultiByte);
        if (cap < required) {
            kernel32_error.SetLastError(122);
            return 0;
        }
        const mb_str = @as([*]u8, @ptrFromInt(trace.addr(lpMultiByteStr_ptr)));
        var pos: usize = 0;
        i = 0;
        while (i < len) {
            const d = decodeWideAt(wc_str[0..len], i);
            var enc: [4]u8 = undefined;
            const enc_len = std.unicode.utf8Encode(d.cp, &enc) catch 3;
            @memcpy(mb_str[pos..][0..enc_len], enc[0..enc_len]);
            pos += enc_len;
            i = d.next;
        }
        return @intCast(pos);
    }

    // CP1252: one byte per code point, so a surrogate pair is one byte
    // (the default character), not one per code unit. The size query
    // counts code points, and a short buffer fails rather than freeing
    // the caller from noticing the string was cut.
    var required: usize = 0;
    {
        var i: usize = 0;
        while (i < len) {
            required += 1;
            i = decodeWideAt(wc_str[0..len], i).next;
        }
    }
    if (cbMultiByte == 0 or lpMultiByteStr_ptr == 0) return @intCast(required);
    if (lpMultiByteStr_ptr < 0x10000) return @intCast(required);
    if (cbMultiByte < 0 or @as(usize, @intCast(cbMultiByte)) < required) {
        kernel32_error.SetLastError(122);
        return 0;
    }

    const mb_str = @as([*]u8, @ptrFromInt(trace.addr(lpMultiByteStr_ptr)));
    const result = ansi.wideToAnsiReport(wc_str[0..len], mb_str[0..required]);
    if (lpUsedDefaultChar) |used| used.* = @intFromBool(result.used_default);
    return @intCast(result.bytes.len);
}

const ansi = @import("../../ansi.zig");
const kernel32_error = @import("error.zig");

const kernel32_mem = @import("mem.zig");
const w32cc = @import("../../calling_convention.zig");

/// Formats a message string.
/// Implementation status: Partially implemented
pub fn FormatMessageA(dwFlags: u32, lpSource: ?*anyopaque, dwMessageId: u32, dwLanguageId: u32, lpBuffer: [*]u8, nSize: u32, Arguments: ?*anyopaque) callconv(w32cc.WINAPI) u32 {
    _ = dwLanguageId;

    if (trace.enable_tracing) {
        trace.print("KERNEL32: FormatMessageA(id={d}, flags={x})\n", .{ dwMessageId, dwFlags });
        if (Arguments != null) {
            // Guest varargs are DWORD_PTR-sized for a 32-bit guest: 4-byte
            // slots whatever the host word size. Reading them as `usize`
            // on a 64-bit host walked off-stride from the second argument.
            const args = @as([*]align(1) const u32, @ptrCast(Arguments.?));
            const arg1 = args[0];
            if (arg1 != 0 and arg1 > 0x10000) {
                const wc_str = trace.c_span(arg1);
                var buf: [1024]u8 = undefined;
                const copy_len = @min(wc_str.len, 1023);
                for (wc_str[0..copy_len], 0..) |c, i| {
                    buf[i] = @intCast(c & 0xFF);
                }
                buf[copy_len] = 0;
                trace.print("  Arg1 (ws): {s}\n", .{buf[0..copy_len]});
            }
        }
    }

    const FORMAT_MESSAGE_ALLOCATE_BUFFER = 0x0100;
    const FORMAT_MESSAGE_FROM_STRING = 0x0400;
    var msg: []const u8 = "Error message not available.\n\x00";

    if ((dwFlags & FORMAT_MESSAGE_FROM_STRING) != 0 and lpSource != null) {
        msg = trace.c_span(@intFromPtr(@as([*:0]const u8, @ptrCast(lpSource.?))));
    } else if (dwMessageId == 2101) {
        msg = "invalid directive in preprocessed RC file\n\x00";
    }

    if ((dwFlags & FORMAT_MESSAGE_ALLOCATE_BUFFER) != 0) {
        // The buffer must hold the message the caller supplied: with
        // FROM_STRING its length is theirs, so the allocation follows msg.len
        // instead of a fixed size that a long string would overrun.
        const ptr = kernel32_mem.raw_alloc(msg.len);
        if (ptr) |p| {
            const out_buf = @as([*]u8, @ptrCast(p));
            @memcpy(out_buf[0..msg.len], msg);

            // lpBuffer is a typed pointer (auto-translated to host). The slot
            // must receive the GUEST VA of the message so the x86 code can
            // read it back through the interpreter.
            const shared = @import("../shared.zig");
            const out_ptr = @as(*?[*]u8, @ptrCast(@alignCast(lpBuffer)));
            out_ptr.* = @ptrFromInt(shared.hostToGuest(@intFromPtr(p)));
            if (trace.enable_tracing) trace.print("  -> returning {d}\n", .{msg.len - 1});
            return @intCast(msg.len - 1);
        }
        if (trace.enable_tracing) trace.print("  -> returning 0 (alloc failed)\n", .{});
        return 0;
    } else {
        if (nSize > 0) {
            const copy_len = @min(nSize - 1, msg.len - 1);
            @memcpy(lpBuffer[0..copy_len], msg[0..copy_len]);
            lpBuffer[copy_len] = 0;
            if (trace.enable_tracing) trace.print("  -> returning {d}\n", .{copy_len});
            return @intCast(copy_len);
        }
    }
    if (trace.enable_tracing) trace.print("  -> returning 0 (nSize 0)\n", .{});
    return 0;
}

/// Wide form of FormatMessageA: same flags and message selection, with the
/// ANSI text widened to UTF-16. FROM_STRING reads a wide source string.
/// Implementation status: Partially implemented
pub fn FormatMessageW(dwFlags: u32, lpSource: ?*anyopaque, dwMessageId: u32, _: u32, lpBuffer: [*]u16, nSize: u32, _: ?*anyopaque) callconv(w32cc.WINAPI) u32 {
    const FORMAT_MESSAGE_ALLOCATE_BUFFER = 0x0100;
    const FORMAT_MESSAGE_FROM_STRING = 0x0400;
    var narrow_buf: [4096]u8 = undefined;
    var msg: []const u8 = "Error message not available.\n";
    if ((dwFlags & FORMAT_MESSAGE_FROM_STRING) != 0 and lpSource != null) {
        const wide = trace.c_span_w(@intFromPtr(lpSource.?));
        msg = ansi.narrowWide(wide, &narrow_buf);
    } else if (dwMessageId == 2101) {
        msg = "invalid directive in preprocessed RC file\n";
    }
    // `msg` is ANSI/CP1252 here (the W twin narrows its wide source through
    // `ansi.narrowWide` above, and the built-in text is ASCII), so decode it
    // through the code page before widening. Feeding the bytes to the UTF-8
    // wideners turned every byte >= 0x80 into U+FFFD: a CP1252 "é" (0xE9)
    // reached the wide guest as U+FFFD, and "€" (0x80) as well.
    var utf8_buf: [8192]u8 = undefined;
    const utf8_msg = ansi.toUtf8(msg, &utf8_buf);
    const wide_len = text_utils.utf16Len(utf8_msg);
    if ((dwFlags & FORMAT_MESSAGE_ALLOCATE_BUFFER) != 0) {
        const ptr = kernel32_mem.raw_alloc((wide_len + 1) * 2) orelse return 0;
        const out_w = @as([*]u16, @ptrCast(@alignCast(ptr)));
        const n = text_utils.utf8ToWide(utf8_msg, out_w[0 .. wide_len + 1]);
        out_w[n] = 0;
        const shared = @import("../shared.zig");
        const out_ptr = @as(*?[*]u16, @ptrCast(@alignCast(lpBuffer)));
        out_ptr.* = @ptrFromInt(shared.hostToGuest(@intFromPtr(ptr)));
        return @intCast(n);
    }
    if (nSize == 0) return 0;
    const capacity: usize = @intCast(nSize);
    const copy_units = @min(wide_len, capacity - 1);
    var tmp: [4096]u16 = undefined;
    const avail = @min(tmp.len, wide_len + 1);
    const n = text_utils.utf8ToWide(utf8_msg, tmp[0..avail]);
    var units = @min(copy_units, n);
    // A cap landing between a surrogate pair must not emit the lone high
    // half: back off one unit so the guest never sees half a character.
    if (units > 0 and tmp[units - 1] >= 0xD800 and tmp[units - 1] < 0xDC00) units -= 1;
    @memcpy(lpBuffer[0..units], tmp[0..units]);
    lpBuffer[units] = 0;
    return @intCast(units);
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

/// CT_CTYPE2 bidi classes (winnls.h C2_*). White space folds onto ES.
const C2_LEFTTORIGHT: u16 = 0x0001;
const C2_RIGHTTOLEFT: u16 = 0x0002;
const C2_EUROPENUMBER: u16 = 0x0003;
const C2_EUROPESEPARATOR: u16 = 0x0004;
const C2_EUROPESEPARATOR_TERMINATOR: u16 = 0x0005;
const C2_ARABICNUMBER: u16 = 0x0006;
const C2_COMMONNUMBERSEPARATOR: u16 = 0x0007;
const C2_NONSPACINGMARK: u16 = 0x0008;
const C2_POPDIRFORMAT: u16 = 0x0009;

fn getCharBidiClass(ch: u16) u16 {
    if (ch >= 0xD800 and ch < 0xE000) return 0;
    if (unicase.isAlphabetic(ch)) {
        if ((ch >= 0x0590 and ch <= 0x05FF) or (ch >= 0x0600 and ch <= 0x06FF) or (ch >= 0x0750 and ch <= 0x077F) or (ch >= 0x08A0 and ch <= 0x08FF) or (ch >= 0xFB1D and ch <= 0xFDFF) or (ch >= 0xFE70 and ch <= 0xFEFF)) return C2_RIGHTTOLEFT;
        return C2_LEFTTORIGHT;
    }
    if (ch >= '0' and ch <= '9') return C2_EUROPENUMBER;
    if (ch >= 0x0660 and ch <= 0x0669) return C2_ARABICNUMBER;
    if (isDecimalDigit(ch)) return C2_EUROPENUMBER;
    if (isUnicodeSpace(ch)) return C2_EUROPESEPARATOR;
    return switch (ch) {
        '+', '-' => C2_EUROPESEPARATOR,
        '.', ',' => C2_COMMONNUMBERSEPARATOR,
        '#', '$', '%', '@', 0x00A2...0x00A5, 0x20A0...0x20BF => C2_EUROPESEPARATOR_TERMINATOR,
        0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF, 0x05C1...0x05C2, 0x05C4...0x05C7, 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7...0x06E8, 0x06EA...0x06ED => C2_NONSPACINGMARK,
        0x202A...0x202E => C2_POPDIRFORMAT,
        else => C2_LEFTTORIGHT,
    };
}

/// CT_CTYPE3 layers a category flag (winnls.h C3_*) over the CT_CTYPE1 bits.
const C3_KATAKANA: u32 = 0x00010000;
const C3_HIRAGANA: u32 = 0x00020000;
const C3_HALFWIDTHKATAKANA: u32 = 0x00040000;
const C3_FULLWIDTH: u32 = 0x00080000;

fn getCharType3(ch: u16) u32 {
    const base: u32 = getCharTypeW(ch);
    if (ch >= 0xD800 and ch < 0xE000) return base;
    if (ch >= 0x30A1 and ch <= 0x30FA) return base | C3_KATAKANA;
    if (ch >= 0x3041 and ch <= 0x3096) return base | C3_HIRAGANA;
    if (ch >= 0xFF66 and ch <= 0xFF9D) return base | C3_HALFWIDTHKATAKANA;
    if ((ch >= 0xFF01 and ch <= 0xFF60) or (ch >= 0xFFE0 and ch <= 0xFFE6)) return base | C3_FULLWIDTH;
    return base;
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
    if (trace.enable_tracing) trace.print("KERNEL32: GetStringTypeW(type={d}, src={x}, len={d})\n", .{ dwInfoType, lpSrcStr, cchSrc });

    if (lpCharType == 0 or lpSrcStr == 0) return 0;
    const len: usize = if (cchSrc < 0) trace.c_span_w(lpSrcStr).len else @intCast(cchSrc);
    if (len == 0) return 0;

    // lpSrcStr/lpCharType are guest VAs (usize params — not auto-translated).
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpSrcStr)));
    const out = @as([*]u16, @ptrFromInt(trace.addr(lpCharType)));

    // CT_CTYPE1 = 1, CT_CTYPE2 = 2, CT_CTYPE3 = 4. Type 3's flags exceed a
    // u16, so its writes truncate to the low word exactly as the guest's
    // WORD buffer does; the full classification is in `getCharType3`.
    switch (dwInfoType) {
        1 => {
            for (0..len) |i| out[i] = getCharTypeW(src[i]);
        },
        2 => {
            for (0..len) |i| out[i] = getCharBidiClass(src[i]);
        },
        4 => {
            for (0..len) |i| out[i] = @truncate(getCharType3(src[i]));
        },
        else => {
            for (0..len) |i| out[i] = 0;
        },
    }
    return 1;
}

/// Retrieves character-type information for the characters in the specified ANSI source string.
/// Implementation status: Partially implemented
pub fn GetStringTypeA(dwInfoType: u32, lpSrcStr: usize, cchSrc: i32, lpCharType: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetStringTypeA(type={d}, src={x}, len={d})\n", .{ dwInfoType, lpSrcStr, cchSrc });

    if (lpCharType == 0 or lpSrcStr == 0) return 0;
    const len: usize = if (cchSrc < 0) trace.c_span(lpSrcStr).len else @intCast(cchSrc);
    if (len == 0) return 0;

    // lpSrcStr/lpCharType are guest VAs (usize params — not auto-translated).
    const src = @as([*]const u8, @ptrFromInt(trace.addr(lpSrcStr)));
    const out = @as([*]u16, @ptrFromInt(trace.addr(lpCharType)));

    // The A string is CP1252 bytes, not code points: byte 0x93 is a
    // quotation mark (U+201C) and 0xA0 is a no-break space, neither of
    // which the byte value names. Decode through the code page first,
    // as MultiByteToWideChar does.
    switch (dwInfoType) {
        1 => {
            for (0..len) |i| out[i] = getCharTypeW(@truncate(ansi.byteToCodepoint(src[i])));
        },
        2 => {
            for (0..len) |i| out[i] = getCharBidiClass(@truncate(ansi.byteToCodepoint(src[i])));
        },
        4 => {
            for (0..len) |i| out[i] = @truncate(getCharType3(@truncate(ansi.byteToCodepoint(src[i]))));
        },
        else => {
            for (0..len) |i| out[i] = 0;
        },
    }
    return 1;
}

/// --- LCMapString functions ---
const LCMAP_UPPERCASE: u32 = 0x00000200;
const LCMAP_LOWERCASE: u32 = 0x00000100;

/// Implementation status: Partially implemented
pub fn LCMapStringA(Locale: u32, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32) callconv(w32cc.WINAPI) i32 {
    // CP1252 encodes neither 0x130 nor 0x131, so the byte mapping has no
    // locale-dependent case to apply and `Locale` selects nothing here.
    _ = Locale;
    if (trace.enable_tracing) trace.print("KERNEL32: LCMapStringA(flags=0x{X})\n", .{dwMapFlags});

    if (lpSrcStr == 0) return 0;
    const counted = countForMap(cchSrc, if (cchSrc < 0) trace.c_span(lpSrcStr).len else 0);
    if (cchDest == 0 or lpDestStr == 0) return @intCast(counted.reported);

    // lpSrcStr/lpDestStr are guest VAs (usize params — not auto-translated).
    const src = @as([*]const u8, @ptrFromInt(trace.addr(lpSrcStr)));
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpDestStr)));
    const copy_len = @min(counted.src_len, @as(usize, @intCast(cchDest)));

    for (0..copy_len) |i| {
        if ((dwMapFlags & LCMAP_UPPERCASE) != 0) {
            dst[i] = unicase.toUpperAnsiByte(src[i]);
        } else if ((dwMapFlags & LCMAP_LOWERCASE) != 0) {
            dst[i] = unicase.toLowerAnsiByte(src[i]);
        } else {
            dst[i] = src[i];
        }
    }
    return @intCast(counted.report(copy_len));
}

/// Win32 length convention shared by the LCMapString family: a negative
/// `cchSrc` measures a NUL-terminated string and the return value excludes
/// the terminator, a non-negative one counts the terminator as a character.
const MappedLen = struct {
    /// Bytes or code units copied, terminator included.
    src_len: usize,
    /// What a sizing call (cchDest == 0) reports.
    reported: usize,
    /// What a completed call reports for `copy_len` units written.
    fn report(self: MappedLen, copy_len: usize) usize {
        return copy_len - @min(copy_len, self.src_len - self.reported);
    }
};

/// `text_len_excl_nul` is the string length without its terminator, and is
/// read only for a NUL-terminated source: a counted one needs no scan, and
/// scanning it would read past a buffer that has none.
fn countForMap(cchSrc: i32, text_len_excl_nul: usize) MappedLen {
    if (cchSrc < 0) return .{ .src_len = text_len_excl_nul + 1, .reported = text_len_excl_nul };
    const n: usize = @intCast(cchSrc);
    return .{ .src_len = n, .reported = n };
}

/// Maps one Unicode character string to another.
/// Implementation status: Partially implemented
pub fn LCMapStringW(Locale: u32, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: LCMapStringW(flags=0x{X}, locale={x})\n", .{ dwMapFlags, Locale });

    if (lpSrcStr == 0) return 0;
    const counted = countForMap(cchSrc, if (cchSrc < 0) trace.c_span_w(lpSrcStr).len else 0);
    if (cchDest == 0 or lpDestStr == 0) return @intCast(counted.reported);

    // lpSrcStr/lpDestStr are guest VAs (usize params — not auto-translated).
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpSrcStr)));
    const dst = @as([*]u16, @ptrFromInt(trace.addr(lpDestStr)));
    const copy_len = @min(counted.src_len, @as(usize, @intCast(cchDest)));

    // Map whole code points: an astral letter is a surrogate pair, and
    // mapping either half alone would leave Deseret capitals unfolded.
    // A pair the destination would cut in half is not written.
    var written: usize = 0;
    var i: usize = 0;
    while (i < copy_len) {
        const ch = src[i];
        if (ch >= 0xD800 and ch < 0xDC00 and i + 1 < copy_len and src[i + 1] >= 0xDC00 and src[i + 1] < 0xE000) {
            if (written + 2 > @min(counted.src_len, @as(usize, @intCast(cchDest)))) break;
            const cp: u21 = 0x10000 + ((@as(u21, ch) - 0xD800) << 10) + (@as(u21, src[i + 1]) - 0xDC00);
            var mapped = cp;
            if ((dwMapFlags & LCMAP_UPPERCASE) != 0) {
                mapped = text_utils.upperCodepoint(cp);
            } else if ((dwMapFlags & LCMAP_LOWERCASE) != 0) {
                mapped = text_utils.lowerCodepoint(cp);
            }
            if (mapped >= 0x10000) {
                const v = mapped - 0x10000;
                dst[written] = @intCast(0xD800 + (v >> 10));
                dst[written + 1] = @intCast(0xDC00 + (v & 0x3FF));
            } else {
                dst[written] = @intCast(mapped);
                dst[written + 1] = 0;
            }
            written += 2;
            i += 2;
            continue;
        }
        // A high surrogate at the copy boundary has its low half past
        // cchDest (or past a counted source): emitting it alone hands the
        // guest an unpaired surrogate, so stop before it, as lstrcpynW does.
        if (ch >= 0xD800 and ch < 0xDC00 and i + 1 >= copy_len) break;
        if ((dwMapFlags & LCMAP_UPPERCASE) != 0) {
            dst[written] = unicase.toUpperForLocale(ch, Locale);
        } else if ((dwMapFlags & LCMAP_LOWERCASE) != 0) {
            dst[written] = unicase.toLowerForLocale(ch, Locale);
        } else {
            dst[written] = ch;
        }
        written += 1;
        i += 1;
    }
    return @intCast(counted.report(written));
}

/// Compares two character strings, for a specified locale.
/// Implementation status: Partially implemented
pub fn CompareStringA(Locale: u32, dwCmpFlags: u32, lpString1: usize, cchCount1: i32, lpString2: usize, cchCount2: i32) callconv(w32cc.WINAPI) i32 {
    // CP1252 has no 0x130 or 0x131, so the byte folding is locale-independent.
    _ = Locale;
    // A counted length compares exactly that many bytes, embedded NULs
    // included; clamping to the NUL-terminated span made "a\\0b" and "a\\0c"
    // compare equal. A negative count measures to the terminator.
    const sl1 = if (lpString1 == 0) "" else blk: {
        const p = @as([*]const u8, @ptrFromInt(trace.addr(lpString1)));
        const n: usize = if (cchCount1 < 0) trace.c_span(lpString1).len else @intCast(cchCount1);
        break :blk p[0..n];
    };
    const sl2 = if (lpString2 == 0) "" else blk: {
        const p = @as([*]const u8, @ptrFromInt(trace.addr(lpString2)));
        const n: usize = if (cchCount2 < 0) trace.c_span(lpString2).len else @intCast(cchCount2);
        break :blk p[0..n];
    };
    if (trace.enable_tracing) trace.print("KERNEL32: CompareStringA('{s}', '{s}', flags={x})\n", .{ sl1, sl2, dwCmpFlags });

    const NORM_IGNORECASE = 0x00000001;
    const ignore_case = (dwCmpFlags & NORM_IGNORECASE) != 0;

    const min_len = @min(sl1.len, sl2.len);
    for (0..min_len) |i| {
        var c1 = sl1[i];
        var c2 = sl2[i];
        if (ignore_case) {
            c1 = unicase.toLowerAnsiByte(c1);
            c2 = unicase.toLowerAnsiByte(c2);
        }
        if (c1 < c2) return 1; // CSTR_LESS_THAN
        if (c1 > c2) return 3; // CSTR_GREATER_THAN
    }
    if (sl1.len < sl2.len) return 1;
    if (sl1.len > sl2.len) return 3;
    return 2; // CSTR_EQUAL
}

/// Compares two Unicode character strings.
/// Implementation status: Partially implemented
pub fn CompareStringW(Locale: u32, dwCmpFlags: u32, lpString1: usize, cchCount1: i32, lpString2: usize, cchCount2: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: CompareStringW(flags={x}, locale={x})\n", .{ dwCmpFlags, Locale });

    if (lpString1 == 0 or lpString2 == 0) {
        kernel32_error.SetLastError(87); // ERROR_INVALID_PARAMETER
        return 0;
    }
    // lpString1/lpString2 are guest VAs (usize params — not auto-translated).
    const s1 = @as([*]const u16, @ptrFromInt(trace.addr(lpString1)));
    const s2 = @as([*]const u16, @ptrFromInt(trace.addr(lpString2)));

    const len1: usize = if (cchCount1 < 0) trace.c_span_w(lpString1).len else @intCast(cchCount1);
    const len2: usize = if (cchCount2 < 0) trace.c_span_w(lpString2).len else @intCast(cchCount2);

    const NORM_IGNORECASE = 0x00000001;
    const ignore_case = (dwCmpFlags & NORM_IGNORECASE) != 0;

    if (ignore_case) {
        // Fold whole code points (astral-aware). The Turkish dotless-i
        // distinction lives in foldKeyForLocale for BMP units; astral
        // letters have no Turkish case partner.
        const cmp = compareWideFolded(s1, s2, len1, len2, Locale);
        return if (cmp < 0) 1 else if (cmp > 0) 3 else 2;
    }
    const min_len = @min(len1, len2);
    for (0..min_len) |i| {
        const c1 = s1[i];
        const c2 = s2[i];
        if (c1 < c2) return 1; // CSTR_LESS_THAN
        if (c1 > c2) return 3; // CSTR_GREATER_THAN
    }
    if (len1 < len2) return 1;
    if (len1 > len2) return 3;
    return 2; // CSTR_EQUAL
}

fn compareWideFolded(s1: [*]const u16, s2: [*]const u16, len1: usize, len2: usize, locale: u32) i32 {
    if (!unicase.usesDotlessI(locale)) {
        return text_utils.eqlWideIgnoreCase(s1[0..len1], s2[0..len2]);
    }
    var pos1: usize = 0;
    var pos2: usize = 0;
    while (true) {
        const a = nextFoldedForCompare(s1, len1, &pos1, locale);
        const b = nextFoldedForCompare(s2, len2, &pos2, locale);
        if (a == null and b == null) return 0;
        if (a == null) return -1;
        if (b == null) return 1;
        if (a.? < b.?) return -1;
        if (a.? > b.?) return 1;
    }
}

fn nextFoldedForCompare(s: [*]const u16, len: usize, pos: *usize, locale: u32) ?u21 {
    if (pos.* >= len) return null;
    const unit = s[pos.*];
    if (unit >= 0xD800 and unit < 0xDC00 and pos.* + 1 < len and s[pos.* + 1] >= 0xDC00 and s[pos.* + 1] < 0xE000) {
        const cp: u21 = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, s[pos.* + 1]) - 0xDC00);
        pos.* += 2;
        return text_utils.foldCodepoint(cp);
    }
    pos.* += 1;
    if (unit >= 0xD800 and unit < 0xE000) return 0xFFFD;
    return unicase.foldKeyForLocale(unit, locale);
}

/// Returns the locale identifier for the system default locale.
/// Implementation status: Partially implemented
pub fn GetSystemDefaultLCID() callconv(w32cc.WINAPI) u32 {
    return default_lcid;
}

/// Returns the locale identifier for the user default locale.
/// Implementation status: Partially implemented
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
    if (lpLocaleEnumProc != 0) {
        var buf: [9]u8 = .{ '0', '0', '0', '0', '0', '4', '0', '9', 0 }; // "00000409", English US
        callGuestCallback1(lpLocaleEnumProc, @intFromPtr(&buf));
    }
    return 1;
}

/// Enumerates the Unicode locales that are either installed on or supported by an operating system.
/// Implementation status: Partially implemented
pub fn EnumSystemLocalesW(lpLocaleEnumProc: usize, dwFlags: u32) callconv(w32cc.WINAPI) i32 {
    _ = dwFlags;
    if (lpLocaleEnumProc != 0) {
        var buf: [9]u16 = .{ '0', '0', '0', '0', '0', '4', '0', '9', 0 }; // L"00000409", English US
        callGuestCallback1(lpLocaleEnumProc, @intFromPtr(&buf));
    }
    return 1;
}

/// Invoke a 32-bit guest callback: direct on native x86, via the compat
/// dispatcher on native x86_64 (a direct 64-bit call misdecodes the 32-bit
/// machine code), and via the interpreter on WASM.
fn callGuestCallback1(cb_addr: usize, arg0: usize) void {
    const platform = @import("../../platform.zig");
    if (comptime platform.is_x86) {
        const cb = @as(*const fn (usize) callconv(w32cc.WINAPI) i32, @ptrFromInt(cb_addr));
        _ = cb(arg0);
    } else if (comptime platform.is_x86_64) {
        const compat = @import("../../x86/compat_thunks.zig");
        _ = compat.callCompat32_4(@truncate(cb_addr), @truncate(arg0), 0, 0, 0);
    } else {
        // WASM: run the callback via the interpreter (guest fn ptr is not a
        // valid WASM indirect-call index).
        const x86_cpu = @import("../../x86/cpu.zig");
        const x86_execute = @import("../../x86/execute.zig");
        var cpu = x86_cpu.Cpu{};
        if (x86_memory.guest_memory) |gm| cpu.memory = gm.*;
        var stack: [256]u8 = undefined;
        cpu.esp = @truncate(@intFromPtr(&stack) + stack.len - 16);
        cpu.push32(@intCast(arg0));
        cpu.push32(0);
        cpu.eip = @intCast(cb_addr);
        x86_execute.run(&cpu);
    }
}

/// Maps one character string to another, performing a specified locale-dependent transformation using a locale name.
/// Honors LCMAP_LOWERCASE and LCMAP_UPPERCASE; other flags are ignored and the text passes through.
/// Implementation status: Partially implemented
pub fn LCMapStringEx(lpLocaleName: usize, dwMapFlags: u32, lpSrcStr: usize, cchSrc: i32, lpDestStr: usize, cchDest: i32, lpVersionInformation: usize, lpReserved: usize, sortHandle: usize) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: LCMapStringEx(flags=0x{X}, localeName={X}, ver={X}, reserved={X}, sort={X})\n", .{ dwMapFlags, lpLocaleName, lpVersionInformation, lpReserved, sortHandle });

    if (lpSrcStr == 0) return 0;

    // A null locale name means the system default, the locale every other
    // stub here reports.
    const lcid = if (lpLocaleName == 0) default_lcid else unicase.lcidFromLocaleName(trace.c_span(lpLocaleName));

    const counted = countForMap(cchSrc, if (cchSrc < 0) trace.c_span_w(lpSrcStr).len else 0);

    // If output buffer is 0, return required size
    if (cchDest == 0 or lpDestStr == 0) return @intCast(counted.reported);

    // lpSrcStr/lpDestStr are guest VAs (usize params — not auto-translated).
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpSrcStr)));
    const dst = @as([*]u16, @ptrFromInt(trace.addr(lpDestStr)));
    const copy_len = @min(counted.src_len, @as(usize, @intCast(cchDest)));
    // Map whole code points, as LCMapStringW does: a per-unit loop left
    // astral letters unfolded (upper(D801) is not a letter) and emitted a
    // lone high surrogate when cchDest cut a pair in half. Astral letters
    // have no Turkish case partner, so the locale fold below stays BMP-only.
    var written: usize = 0;
    var i: usize = 0;
    while (i < copy_len) {
        const ch = src[i];
        if (ch >= 0xD800 and ch < 0xDC00 and i + 1 < copy_len and src[i + 1] >= 0xDC00 and src[i + 1] < 0xE000) {
            if (written + 2 > copy_len) break;
            const cp: u21 = 0x10000 + ((@as(u21, ch) - 0xD800) << 10) + (@as(u21, src[i + 1]) - 0xDC00);
            var mapped = cp;
            if ((dwMapFlags & LCMAP_UPPERCASE) != 0) {
                mapped = text_utils.upperCodepoint(cp);
            } else if ((dwMapFlags & LCMAP_LOWERCASE) != 0) {
                mapped = text_utils.lowerCodepoint(cp);
            }
            if (mapped >= 0x10000) {
                const v = mapped - 0x10000;
                dst[written] = @intCast(0xD800 + (v >> 10));
                dst[written + 1] = @intCast(0xDC00 + (v & 0x3FF));
                written += 2;
            } else {
                dst[written] = @intCast(mapped);
                written += 1;
            }
            i += 2;
            continue;
        }
        // A high surrogate at the copy boundary has its low half past
        // cchDest (or past a counted source): emitting it alone hands the
        // guest an unpaired surrogate, so stop before it, as lstrcpynW does.
        if (ch >= 0xD800 and ch < 0xDC00 and i + 1 >= copy_len) break;
        if ((dwMapFlags & LCMAP_UPPERCASE) != 0) {
            dst[written] = unicase.toUpperForLocale(ch, lcid);
        } else if ((dwMapFlags & LCMAP_LOWERCASE) != 0) {
            dst[written] = unicase.toLowerForLocale(ch, lcid);
        } else {
            dst[written] = ch;
        }
        written += 1;
        i += 1;
    }
    return @intCast(counted.report(written));
}

/// The emulated en-US locale string for `LCType`, or null when the code is
/// not one the emulator knows. Both GetLocaleInfoA and GetLocaleInfoW read
/// this table so the two cannot drift apart.
fn localeInfoValue(LCType: u32) ?[]const u8 {
    return switch (LCType & 0xFFFF) { // mask off flags
        0x0001 => "0409", // LOCALE_ILANGUAGE, the primary language ID of default_lcid
        0x0002 => "English (United States)", // LOCALE_SLANGUAGE
        0x0003 => "ENU", // LOCALE_SABBREVLANGNAME
        0x000B => "1252", // LOCALE_IDEFAULTANSICODEPAGE
        0x000C => "437", // LOCALE_IDEFAULTCODEPAGE (OEM)
        0x000D => "-", // LOCALE_SNEGATIVESIGN
        0x000E => "dddd, MMMM dd, yyyy", // LOCALE_SLONGDATE
        0x000F => "USD", // LOCALE_SINTLSYMBOL
        0x0014 => "Monday", // LOCALE_SDAYNAME1
        0x0015 => "Tuesday", // LOCALE_SDAYNAME2
        0x0016 => "Wednesday", // LOCALE_SDAYNAME3
        0x0017 => "Thursday", // LOCALE_SDAYNAME4
        0x0018 => "Friday", // LOCALE_SDAYNAME5
        0x0019 => "Saturday", // LOCALE_SDAYNAME6
        0x001A => "Sunday", // LOCALE_SDAYNAME7
        0x001B => "1", // LOCALE_IFIRSTDAYOFWEEK (0=Mon)
        0x001C => "M/d/yyyy", // LOCALE_SSHORTDATE
        0x001D => ".", // LOCALE_SDECIMAL
        0x001E => ",", // LOCALE_STHOUSAND
        0x001F => "3;0", // LOCALE_SGROUPING
        0x0020 => "2", // LOCALE_IDIGITS
        0x0025 => "/", // LOCALE_SDATE
        0x0026 => ":", // LOCALE_STIME
        0x0027 => "h:mm:ss tt", // LOCALE_STIMEFORMAT
        0x0028 => "M/d/yyyy", // LOCALE_SSHORTDATE (alt)
        0x0029 => "AM", // LOCALE_S1159
        0x002A => "PM", // LOCALE_S2359
        0x002D => "Mon", // LOCALE_SABBREVDAYNAME1
        0x002E => "Tue", // LOCALE_SABBREVDAYNAME2
        0x002F => "Wed", // LOCALE_SABBREVDAYNAME3
        0x0030 => "Thu", // LOCALE_SABBREVDAYNAME4
        0x0031 => "Fri", // LOCALE_SABBREVDAYNAME5
        0x0032 => "Sat", // LOCALE_SABBREVDAYNAME6
        0x0033 => "Sun", // LOCALE_SABBREVDAYNAME7
        0x0034 => "January", // LOCALE_SMONTHNAME1 (alt position used by some apps)
        0x0035 => "February",
        0x0036 => "March",
        0x0038 => "Jan", // LOCALE_SABBREVMONTHNAME1
        0x0039 => "Feb",
        0x003A => "Mar",
        0x003B => "Apr",
        0x003C => "May",
        0x003D => "Jun",
        0x003E => "Jul",
        0x003F => "Aug",
        0x0040 => "Sep",
        0x0041 => "Oct",
        0x0042 => "Nov",
        0x0043 => "Dec",
        0x0044 => "January", // LOCALE_SMONTHNAME1
        0x0045 => "February",
        0x0046 => "March",
        0x0047 => "April",
        0x0048 => "May",
        0x0049 => "June",
        0x004A => "July",
        0x004B => "August",
        0x004C => "September",
        0x004D => "October",
        0x004E => "November",
        0x004F => "December",
        0x0050 => "$", // LOCALE_SCURRENCY
        0x1003 => "ENU", // LOCALE_SABBREVLANGNAME
        0x1004 => "English", // LOCALE_SNATIVELANGNAME
        else => null, // unknown LCType
    };
}

/// Retrieves information about a locale specified by identifier.
/// Implementation status: Partially implemented
pub fn GetLocaleInfoA(Locale: u32, LCType: u32, lpLCData: usize, cchData: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    if (trace.enable_tracing) trace.print("KERNEL32: GetLocaleInfoA(LCType={x})\n", .{LCType});

    const val = localeInfoValue(LCType) orelse return 0;

    // A negative buffer size is a caller error; it must fail rather than be
    // cast to a huge unsigned capacity.
    if (cchData < 0) return 0;

    if (cchData == 0) {
        return @intCast(val.len + 1);
    }

    if (lpLCData != 0) {
        const out = @as([*]u8, @ptrFromInt(trace.addr(lpLCData)));
        const copy_len = @min(val.len, @as(usize, @intCast(cchData)) - 1);
        @memcpy(out[0..copy_len], val[0..copy_len]);
        out[copy_len] = 0;
        return @intCast(copy_len + 1);
    }
    return 0;
}

/// Retrieves Unicode information about a locale specified by identifier.
/// Implementation status: Partially implemented
pub fn GetLocaleInfoW(Locale: u32, LCType: u32, lpLCData: usize, cchData: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    if (trace.enable_tracing) trace.print("KERNEL32: GetLocaleInfoW(LCType={x})\n", .{LCType});

    // The wide call returns the same locale data as the narrow one; a caller
    // asking for the language or the date separator must not receive the
    // answer of a different code page constant.
    const val = localeInfoValue(LCType) orelse return 0;

    // A negative buffer size is a caller error; it must fail rather than be
    // cast to a huge unsigned capacity.
    if (cchData < 0) return 0;

    if (cchData == 0) {
        return @intCast(val.len + 1);
    }

    if (lpLCData != 0) {
        const out = @as([*]u16, @ptrFromInt(trace.addr(lpLCData)));
        const copy_len = @min(val.len, @as(usize, @intCast(cchData)) - 1);
        for (0..copy_len) |i| out[i] = val[i];
        out[copy_len] = 0;
        return @intCast(copy_len + 1);
    }
    return 0;
}

/// Retrieves the locale identifier for the current thread.
/// Implementation status: Partially implemented
pub fn GetThreadLocale() callconv(w32cc.WINAPI) u32 {
    return default_lcid;
}

const kernel32_time = @import("time.zig");
const w32 = @import("../constants.zig");

const full_day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
const full_month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

/// SYSTEMTIME the caller asked to format; null lpDate means "now" on the UTC
/// guest clock (same policy as GetLocalTime).
fn formatInputSystemTime(lpSystemTime: usize) w32.SYSTEMTIME {
    if (lpSystemTime != 0) {
        const st = @as(*const w32.SYSTEMTIME, @ptrFromInt(trace.addr(lpSystemTime)));
        return st.*;
    }
    var now = w32.SYSTEMTIME{};
    kernel32_time.GetLocalTime(@intFromPtr(&now));
    return now;
}

/// Month/day indices folded into range so guest garbage cannot index out of
/// bounds. Windows validates and fails; zine folds like mktime/asctime do.
fn monthIndex(st: *const w32.SYSTEMTIME) usize {
    return @intCast(@mod(@as(i64, st.wMonth) - 1, 12));
}
fn dayOfWeekIndex(st: *const w32.SYSTEMTIME) usize {
    // The weekday is a function of the date, not a free field: real
    // Windows recomputes it (the parameter is ignored), so a caller that
    // zeroes the struct before the call used to be told every date is a
    // Sunday. Recompute for a real calendar date; only garbage month/day
    // falls back to folding the caller's wDayOfWeek.
    if (st.wYear >= 1601 and st.wYear <= 30827 and st.wMonth >= 1 and st.wMonth <= 12 and
        st.wDay >= 1 and st.wDay <= std.time.epoch.getDaysInMonth(st.wYear, @fromBackingInt(@intCast(st.wMonth))))
    {
        const civil_time = @import("../civil_time.zig");
        return @intCast(@mod(civil_time.daysFromCivil(st.wYear, st.wMonth, st.wDay) + 4, 7));
    }
    return @intCast(@mod(@as(i64, st.wDayOfWeek), 7));
}

/// Wide counterpart of `writeFormattedOut`, for GetDateFormatW /
/// GetTimeFormatW. The formatted text is ASCII by construction (fixed en-US
/// names and digits), so each byte widens to one UTF-16 unit.
fn writeFormattedWide(out_ptr: usize, cch: i32, formatted: []const u8) i32 {
    if (cch == 0) return @intCast(formatted.len + 1);
    if (out_ptr == 0 or cch <= 0 or @as(usize, @intCast(cch)) <= formatted.len) return 0;
    const buf = @as([*]u16, @ptrFromInt(trace.addr(out_ptr)));
    for (formatted, 0..) |ch, i| buf[i] = ch;
    buf[formatted.len] = 0;
    return @intCast(formatted.len + 1);
}

/// Copy `formatted` into the guest NUL-terminated output buffer with Win32
/// buffer semantics: cch==0 queries the size, a too-small buffer fails with 0,
/// success returns chars written including the NUL.
fn writeFormattedOut(out_ptr: usize, cch: i32, formatted: []const u8) i32 {
    if (cch == 0) return @intCast(formatted.len + 1);
    if (out_ptr == 0 or cch <= 0 or @as(usize, @intCast(cch)) <= formatted.len) return 0;
    const buf = @as([*]u8, @ptrFromInt(trace.addr(out_ptr)));
    @memcpy(buf[0..formatted.len], formatted);
    buf[formatted.len] = 0;
    return @intCast(formatted.len + 1);
}

/// Formats a date as a date string for the fixed en-US locale
/// (short "M/d/yyyy", long "dddd, MMMM dd, yyyy"). A custom lpFormat picture
/// string is not interpreted and falls back to the default short format.
/// Implementation status: Partially implemented
pub fn stub_GetDateFormatA(Locale: u32, dwFlags: u32, lpDate: usize, lpFormat: usize, lpDateStr: usize, cchDate: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    if (trace.enable_tracing) trace.print("KERNEL32: GetDateFormatA(flags={x})\n", .{dwFlags});
    const st = formatInputSystemTime(lpDate);

    var buf: [64]u8 = undefined;
    // DATE_LONGDATE 0x2, DATE_YEARMONTH 0x8; anything else is the default
    // short date (DATE_SHORTDATE).
    const formatted = if (dwFlags & 0x2 != 0) blk: {
        // LOCALE_SLONGDATE is "dddd, MMMM dd, yyyy": the day is zero-padded.
        break :blk std.mem.print(&buf, "{s}, {s} {d:0>2}, {d:0>4}", .{
            full_day_names[dayOfWeekIndex(&st)],
            full_month_names[monthIndex(&st)],
            st.wDay,
            st.wYear,
        }) catch {
            kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
            return 0;
        };
    } else if (dwFlags & 0x8 != 0) blk: {
        break :blk std.mem.print(&buf, "{s} {d:0>4}", .{
            full_month_names[monthIndex(&st)],
            st.wYear,
        }) catch {
            kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
            return 0;
        };
    } else blk: {
        _ = lpFormat;
        break :blk std.mem.print(&buf, "{d}/{d}/{d:0>4}", .{ st.wMonth, st.wDay, st.wYear }) catch {
            kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
            return 0;
        };
    };
    return writeFormattedOut(lpDateStr, cchDate, formatted);
}

/// Formats time as a time string for the fixed en-US locale ("h:mm:ss tt").
/// Honors TIME_NOMINUTESORSECONDS, TIME_NOSECONDS, TIME_NOTIMEMARKER and
/// TIME_FORCE24HOURFORMAT; a custom lpFormat picture string falls back to the
/// default format.
/// Implementation status: Partially implemented
pub fn stub_GetTimeFormatA(Locale: u32, dwFlags: u32, lpTime: usize, lpFormat: usize, lpTimeStr: usize, cchTime: i32) callconv(w32cc.WINAPI) i32 {
    _ = Locale;
    if (trace.enable_tracing) trace.print("KERNEL32: GetTimeFormatA(flags={x})\n", .{dwFlags});
    _ = lpFormat;
    const st = formatInputSystemTime(lpTime);

    // TIME_FORCE24HOURFORMAT 0x8 implies no AM/PM marker on real Windows.
    const force24 = dwFlags & 0x8 != 0;
    const show_marker = !force24 and dwFlags & 0x4 == 0; // TIME_NOTIMEMARKER 0x4

    var buf: [64]u8 = undefined;
    var formatted: []const u8 = "";
    if (dwFlags & 0x1 != 0) { // TIME_NOMINUTESORSECONDS
        formatted = if (force24)
            std.mem.print(&buf, "{d:0>2}", .{st.wHour}) catch {
                kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
                return 0;
            }
        else
            std.mem.print(&buf, "{d}{s}", .{ hour12(st.wHour), ampmSuffix(&st, show_marker) }) catch {
                kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
                return 0;
            };
    } else if (dwFlags & 0x2 != 0) { // TIME_NOSECONDS
        formatted = if (force24)
            std.mem.print(&buf, "{d:0>2}:{d:0>2}", .{ st.wHour, st.wMinute }) catch {
                kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
                return 0;
            }
        else
            std.mem.print(&buf, "{d}:{d:0>2}{s}", .{ hour12(st.wHour), st.wMinute, ampmSuffix(&st, show_marker) }) catch {
                kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
                return 0;
            };
    } else if (force24) {
        formatted = std.mem.print(&buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ st.wHour, st.wMinute, st.wSecond }) catch {
            kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
            return 0;
        };
    } else {
        formatted = std.mem.print(&buf, "{d}:{d:0>2}:{d:0>2}{s}", .{
            hour12(st.wHour), st.wMinute, st.wSecond, ampmSuffix(&st, show_marker),
        }) catch {
            kernel32_error.SetLastError(122); // ERROR_INSUFFICIENT_BUFFER
            return 0;
        };
    }
    return writeFormattedOut(lpTimeStr, cchTime, formatted);
}

/// Wide GetDateFormat. Shares the narrow formatter: the text is ASCII, so
/// the result is widened unit by unit with the same buffer semantics.
/// Implementation status: Partially implemented
pub fn stub_GetDateFormatW(Locale: u32, dwFlags: u32, lpDate: usize, lpFormat: usize, lpDateStr: usize, cchDate: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetDateFormatW(flags={x})\n", .{dwFlags});
    var buf: [64]u8 = undefined;
    const n = stub_GetDateFormatA(Locale, dwFlags, lpDate, lpFormat, @intFromPtr(&buf), @intCast(buf.len));
    if (n <= 0) return 0;
    return writeFormattedWide(lpDateStr, cchDate, buf[0..@as(usize, @intCast(n - 1))]);
}

/// Wide GetTimeFormat. Shares the narrow formatter (ASCII output widened).
/// Implementation status: Partially implemented
pub fn stub_GetTimeFormatW(Locale: u32, dwFlags: u32, lpTime: usize, lpFormat: usize, lpTimeStr: usize, cchTime: i32) callconv(w32cc.WINAPI) i32 {
    if (trace.enable_tracing) trace.print("KERNEL32: GetTimeFormatW(flags={x})\n", .{dwFlags});
    var buf: [64]u8 = undefined;
    const n = stub_GetTimeFormatA(Locale, dwFlags, lpTime, lpFormat, @intFromPtr(&buf), @intCast(buf.len));
    if (n <= 0) return 0;
    return writeFormattedWide(lpTimeStr, cchTime, buf[0..@as(usize, @intCast(n - 1))]);
}

fn hour12(wHour: u16) u16 {
    const h = wHour % 12;
    return if (h == 0) 12 else h;
}

fn ampmSuffix(st: *const w32.SYSTEMTIME, show: bool) []const u8 {
    if (!show) return "";
    return if (st.wHour < 12) " AM" else " PM";
}

/// --- String functions (lstr*) ---
/// Copies a specified number of characters from a source string into a buffer.
/// Implementation status: Partially implemented
pub fn lstrcpynA(lpString1: usize, lpString2: usize, iMaxLength: i32) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0 or iMaxLength <= 0) return lpString1;
    const dst0 = @as([*]u8, @ptrFromInt(trace.addr(lpString1)));
    if (lpString2 == 0) {
        // Match lstrcpynW: a null source still yields an empty,
        // NUL-terminated destination instead of untouched buffer bytes.
        dst0[0] = 0;
        return lpString1;
    }
    const src = trace.c_span(lpString2);
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpString1)));
    const max_len: usize = @intCast(iMaxLength);
    const copy_len = @min(src.len, max_len - 1);
    @memcpy(dst[0..copy_len], src[0..copy_len]);
    dst[copy_len] = 0;
    return lpString1;
}

/// Compares two character strings.
/// Implementation status: Partially implemented
pub fn lstrcmpA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    const s1 = if (lpString1 != 0) trace.c_span(lpString1) else "";
    const s2 = if (lpString2 != 0) trace.c_span(lpString2) else "";
    const order = std.mem.order(u8, s1, s2);
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

/// Copies a string to a buffer.
/// Implementation status: Partially implemented
pub fn lstrcpyA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0 or lpString2 == 0) return lpString1;
    const src = trace.c_span(lpString2);
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpString1)));
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    return lpString1;
}

/// Returns the length of the specified string (not including the terminating null character).
/// Implementation status: Partially implemented
pub fn lstrlenA(lpString: usize) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0) return 0;
    const s = trace.c_span(lpString);
    return @intCast(s.len);
}

/// Appends one string to another.
/// Implementation status: Partially implemented
pub fn lstrcatA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0) return 0;
    if (lpString2 == 0) return lpString1;
    const dst = @as([*]u8, @ptrFromInt(trace.addr(lpString1)));
    const src = trace.c_span(lpString2);
    // Bounded like c_span (64 KiB window) instead of scanning the
    // destination to its terminator without a cap.
    const len = std.mem.findScalarPos(u8, dst[0..65536], 0, 0) orelse 65536;
    @memcpy(dst[len .. len + src.len], src);
    dst[len + src.len] = 0;
    return lpString1;
}

/// Compares two character strings. The comparison is not case-sensitive.
/// Implementation status: Partially implemented
pub fn lstrcmpiA(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    if (lpString1 == 0 or lpString2 == 0) return 0;
    const s1 = trace.c_span(lpString1);
    const s2 = trace.c_span(lpString2);
    const len = @min(s1.len, s2.len);
    for (0..len) |i| {
        const c1 = unicase.toLowerAnsiByte(s1[i]);
        const c2 = unicase.toLowerAnsiByte(s2[i]);
        if (c1 < c2) return -1;
        if (c1 > c2) return 1;
    }
    if (s1.len < s2.len) return -1;
    if (s1.len > s2.len) return 1;
    return 0;
}

/// Returns the language identifier of the user default locale.
/// Implementation status: Partially implemented
pub fn GetUserDefaultLangID() callconv(w32cc.WINAPI) u16 {
    return default_lcid;
}

// --- Wide string (W) lstr* functions ---

fn wlen(ptr: [*]const u16) usize {
    // Bounded like trace.c_span_w (32768 units = 64 KiB): the ANSI twins
    // go through c_span's 64 KiB window, so an unterminated wide buffer
    // scans only that window here too instead of to an unmapped page.
    return std.mem.findScalarPos(u16, ptr[0..32768], 0, 0) orelse 32768;
}

/// Returns the length of the specified Unicode string.
/// Implementation status: Partially implemented
pub fn lstrlenW(lpString: usize) callconv(w32cc.WINAPI) i32 {
    if (lpString == 0) return 0;
    return @intCast(wlen(@ptrFromInt(trace.addr(lpString))));
}

/// Copies a Unicode string to a buffer.
/// Implementation status: Partially implemented
pub fn lstrcpyW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0) return 0;
    if (lpString2 == 0) return lpString1;
    const dst = @as([*]u16, @ptrFromInt(trace.addr(lpString1)));
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpString2)));
    const len = wlen(src);
    for (0..len) |i| dst[i] = src[i];
    dst[len] = 0;
    return lpString1;
}

/// Copies a specified number of characters from a source Unicode string into a buffer.
/// Implementation status: Partially implemented
pub fn lstrcpynW(lpString1: usize, lpString2: usize, iMaxLength: i32) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0 or iMaxLength <= 0) return lpString1;
    const dst = @as([*]u16, @ptrFromInt(trace.addr(lpString1)));
    if (lpString2 == 0) {
        dst[0] = 0;
        return lpString1;
    }
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpString2)));
    const max: usize = @intCast(iMaxLength);
    const src_len = wlen(src);
    var copy_len = @min(src_len, max - 1);
    // Never split a surrogate pair: a cut between a high half at
    // copy_len-1 and its low half would hand the guest an unpaired
    // surrogate. Drop the high half so the result stays decodable.
    if (copy_len > 0 and copy_len < src_len) {
        const last = src[copy_len - 1];
        if (last >= 0xD800 and last < 0xDC00) copy_len -= 1;
    }
    for (0..copy_len) |i| dst[i] = src[i];
    dst[copy_len] = 0;
    return lpString1;
}

/// Appends one Unicode string to another.
/// Implementation status: Partially implemented
pub fn lstrcatW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) usize {
    if (lpString1 == 0) return 0;
    if (lpString2 == 0) return lpString1;
    const dst = @as([*]u16, @ptrFromInt(trace.addr(lpString1)));
    const src = @as([*]const u16, @ptrFromInt(trace.addr(lpString2)));
    const dst_len = wlen(dst);
    const src_len = wlen(src);
    for (0..src_len) |i| dst[dst_len + i] = src[i];
    dst[dst_len + src_len] = 0;
    return lpString1;
}

fn lstrcmpWImpl(lpString1: usize, lpString2: usize, case_insensitive: bool) i32 {
    if (lpString1 == 0 or lpString2 == 0) return 0;
    const s1 = @as([*]const u16, @ptrFromInt(trace.addr(lpString1)));
    const s2 = @as([*]const u16, @ptrFromInt(trace.addr(lpString2)));
    // Case-insensitive wide comparison folds whole code points, so an
    // astral capital (Deseret U+10400) meets its small (U+10428) instead
    // of comparing surrogate halves one unit at a time.
    const len1 = wlen(s1);
    const len2 = wlen(s2);
    if (case_insensitive) return text_utils.eqlWideIgnoreCase(s1[0..len1], s2[0..len2]);
    const len = @min(len1, len2);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        if (s1[i] < s2[i]) return -1;
        if (s1[i] > s2[i]) return 1;
    }
    if (len1 < len2) return -1;
    if (len1 > len2) return 1;
    return 0;
}

/// Compares two Unicode character strings.
/// Implementation status: Partially implemented
pub fn lstrcmpW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return lstrcmpWImpl(lpString1, lpString2, false);
}

/// Compares two Unicode character strings. The comparison is not case-sensitive.
/// Implementation status: Partially implemented
pub fn lstrcmpiW(lpString1: usize, lpString2: usize) callconv(w32cc.WINAPI) i32 {
    return lstrcmpWImpl(lpString1, lpString2, true);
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
    // (U+0430) folds to itself, above Latin 'a', so the order is +1 — pin
    // the sign, not merely non-zero, or a reversed comparator passes.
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

    try testing.expectEqual(@as(i32, 5), LCMapStringEx(0, LCMAP_UPPERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0x0416, 0x0410, 0x00C9, 'A', 0x00DF, 0 }, dst[0..6]);

    try testing.expectEqual(@as(i32, 5), LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0x0436, 0x0430, 0x00E9, 'a', 0x00DF, 0 }, dst[0..6]);

    // A counted source reports the terminator, a NUL-terminated one does not.
    try testing.expectEqual(@as(i32, 6), LCMapStringEx(0, 0, src_va, 6, 0, 0, 0, 0, 0));
    try testing.expectEqual(@as(i32, 5), LCMapStringEx(0, 0, src_va, -1, 0, 0, 0, 0, 0));
}

test "LCMapStringEx and LCMapStringW fold astral letters as code points" {
    // Deseret capital U+10400 (D801 DC00) lowers to U+10428 (D801 DC28);
    // a per-unit loop left it unfolded. A destination of one unit must
    // not receive the lone high half either.
    var src = [_:0]u16{ 0xD801, 0xDC00, 'a' };
    const src_va = @intFromPtr(&src);
    var dst: [8]u16 = @splat(0xFFFF);

    try testing.expectEqual(@as(i32, 3), LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0));
    try testing.expectEqualSlices(u16, &.{ 0xD801, 0xDC28, 'a', 0 }, dst[0..4]);

    try testing.expectEqual(@as(i32, 3), LCMapStringW(default_lcid, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len));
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
    const NORM_IGNORECASE: u32 = 0x00000001;

    // Turkish treats I and dotless i as cases of one letter, so NORM_IGNORECASE
    // folds them together; the Unicode default mapping keeps them apart.
    // Pin the direction, not merely "not equal": != 2 also holds for the
    // reversed order, so a comparator that swapped its operands would
    // pass. In the default mapping plain I folds to 'i' (0x69) while
    // dotless i stays 0x131, so "IZIR" sorts before "IZ<dotless>R". In
    // Turkish, plain I folds to dotless i (0x131) and dotted I (0x130)
    // folds to 'i', so the dotted spelling sorts before the dotless one
    // and plain I sorts after dotted I.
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
    const NORM_IGNORECASE: u32 = 0x00000001;

    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, 0, -1, va, -1));
    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, va, -1, 0, -1));
    try testing.expectEqual(@as(i32, 0), CompareStringW(default_lcid, NORM_IGNORECASE, 0, 0, va, -1));
}

test "LCMapStringEx resolves the locale name it is given" {
    var src = [_:0]u16{ 'I', 'R', 'A', 'N' };
    const src_va = @intFromPtr(&src);
    var dst: [8]u16 = undefined;
    const name = "tr-TR";

    const n = LCMapStringEx(@intFromPtr(name), LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0);
    try testing.expectEqualSlices(u16, &[_]u16{ 0x131, 'r', 'a', 'n' }, dst[0..@intCast(n)]);

    // A null locale name means the system default, not the guest's language.
    const en = LCMapStringEx(0, LCMAP_LOWERCASE, src_va, -1, @intFromPtr(&dst), dst.len, 0, 0, 0);
    try testing.expectEqualSlices(u16, &[_]u16{ 'i', 'r', 'a', 'n' }, dst[0..@intCast(en)]);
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
    const LCType_SDECIMAL: u32 = 0x001D;
    const LCType_IDEFAULTANSICODEPAGE: u32 = 0x000B;

    var narrow: [64]u8 = undefined;
    var wide: [64]u16 = undefined;

    // Pin the count, not merely > 0: the Win32 contract includes the NUL,
    // so "0409" reports 5 and "." reports 2. A regression that dropped the
    // terminator (or counted it twice) kept n > 0 and n == w while handing
    // the guest a wrong buffer size. The table at the end pins the strings.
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

    // A language identifier is not a code page number: the wide call used to
    // answer "1252" for every query.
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
    // UTF-16 code units, and a short buffer fails with 122 rather than
    // truncating the conversion and reporting success.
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
    // ERROR_INSUFFICIENT_BUFFER (122) instead of reporting a truncated
    // success; the size-query result above is what sizes the retry.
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

test "GetStringType CT_CTYPE2 and CT_CTYPE3 classify from the CT_CTYPE1 tables" {
    try testing.expectEqual(C2_LEFTTORIGHT, getCharBidiClass('A'));
    try testing.expectEqual(C2_LEFTTORIGHT, getCharBidiClass(0x0061));
    try testing.expectEqual(C2_RIGHTTOLEFT, getCharBidiClass(0x05D0));
    try testing.expectEqual(C2_RIGHTTOLEFT, getCharBidiClass(0x0627));
    try testing.expectEqual(C2_EUROPENUMBER, getCharBidiClass('0'));
    try testing.expectEqual(C2_ARABICNUMBER, getCharBidiClass(0x0660));
    try testing.expectEqual(C2_EUROPENUMBER, getCharBidiClass(0x06F0));
    try testing.expectEqual(C2_EUROPESEPARATOR, getCharBidiClass('+'));
    try testing.expectEqual(C2_COMMONNUMBERSEPARATOR, getCharBidiClass('.'));
    try testing.expectEqual(C2_EUROPESEPARATOR_TERMINATOR, getCharBidiClass('$'));
    try testing.expectEqual(@as(u16, 0), getCharBidiClass(0xD83D));
    try testing.expect((getCharType3(0x30A2) & C3_KATAKANA) != 0);
    try testing.expect((getCharType3(0x3042) & C3_HIRAGANA) != 0);
    try testing.expect((getCharType3(0xFF66) & C3_HALFWIDTHKATAKANA) != 0);
    try testing.expect((getCharType3(0xFF21) & C3_FULLWIDTH) != 0);
    try testing.expectEqual(@as(u32, C1_UPPER | C1_XDIGIT | C1_ALPHA | C1_DEFINED), getCharType3('A'));
}

test "GetDateFormatW and GetTimeFormatW widen the narrow formatters" {
    // Unicode (wide) Delphi/VCL guests format dates through the W APIs;
    // they were generic zero-return stubs, so a leap-day date showed blank.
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
    // Truncation: a 3-unit buffer gets 2 chars plus NUL.
    const k = FormatMessageW(0, null, 2101, 0, &buf, 3, null);
    try testing.expectEqual(@as(u32, 2), k);
    try testing.expectEqualSlices(u16, &.{ 'i', 'n', 0 }, buf[0..3]);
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
