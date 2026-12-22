//! Simple (single code point) Unicode case mapping for the case-folding the
//! Win32 and MSVCRT string APIs need: LCMapString, CompareString, lstrcmpi,
//! wcsicmp, towupper/towlower. Lives at the top level, not under `win32/`:
//! the core text utilities (`text_utils.zig`) fold through it, so it must
//! not sit in a layer above them. Its only dependency is `ansi.zig`.
//!
//! Covers ASCII, Latin-1 Supplement, Latin Extended-A, Greek and Cyrillic.
//! Characters whose case mapping changes length (German sharp s uppercasing to
//! "SS", final sigma to sigma) have no simple mapping and are returned
//! unchanged, which is what a one-code-point mapping can express.

const std = @import("std");
const ansi = @import("ansi.zig");

/// A contiguous block where the code points alternate upper, lower, upper,
/// lower, ... starting at `start` with the case named by `upper_first`.
const PairBlock = struct {
    start: u16,
    end: u16,
    upper_first: bool,
};

const pair_blocks = [_]PairBlock{
    // Latin Extended Additional: adjacent upper/lower pairs, even=upper,
    // 0x1E96-0x1E9A are lone lowercase forms and 0x1E9B/0x1E9E are handled
    // apart in toUpper/toLower.
    .{ .start = 0x1E00, .end = 0x1E95, .upper_first = true },
    .{ .start = 0x1EA0, .end = 0x1EFF, .upper_first = true },
    // Latin Extended-A: uppercase, lowercase, uppercase, ... from each block
    // start. 0x0138 and 0x0149 are lone lowercase forms, and 0x014A pairs with
    // 0x0149 rather than with its own block, so all three are handled apart
    // from the table.
    .{ .start = 0x0100, .end = 0x0137, .upper_first = true },
    .{ .start = 0x0139, .end = 0x0148, .upper_first = true },
    .{ .start = 0x014A, .end = 0x0177, .upper_first = true },
    .{ .start = 0x0179, .end = 0x017E, .upper_first = true },
    // Cyrillic, from 0x0460 up: adjacent pairs, even=upper except
    // 0x04C1-0x04CE (Yo and the letters derived from it), which is odd=upper.
    // The 0x0400-0x045F block is two parallel halves, handled by fixed offsets
    // rather than by this table, and 0x048A-0x04BF, 0x04C0/0x04CF do not
    // alternate cleanly and stay unmapped.
    .{ .start = 0x0460, .end = 0x0481, .upper_first = true },
    .{ .start = 0x04C2, .end = 0x04CE, .upper_first = false },
    .{ .start = 0x04D0, .end = 0x052F, .upper_first = true },
};

/// Code points whose case partner sits outside their block, so the paired
/// helpers must leave them alone: y diaeresis (0x0178, whose partner 0x00FF is handled
/// in toUpper/toLower), Eng (0x014A) and yo (0x04C1/0x04C2).
const unpaired = [_]u16{ 0x014A, 0x0178, 0x04C1, 0x04C2 };

fn pairedCaseToUpper(c: u16) ?u16 {
    if (pairIsUpper(c)) |is_upper| {
        if (is_upper) return c;
        return c -% 1;
    }
    return null;
}

fn pairedCaseToLower(c: u16) ?u16 {
    if (pairIsUpper(c)) |is_upper| {
        if (!is_upper) return c;
        return c +% 1;
    }
    return null;
}

/// Simple uppercase mapping: the single code point `c` maps to, or `c` when
/// no single code point maps to it.
pub fn toUpper(c: u16) u16 {
    if (c >= 'a' and c <= 'z') return c - 0x20;
    if (c < 0x80) return c;

    // Latin-1 Supplement, excluding the signs (0xD7, 0xF7) and sharp s (0xDF),
    // which has no single code point uppercase mapping.
    if (c >= 0xE0 and c <= 0xFE and c != 0xF7) return c - 0x20;
    if (c == 0xFF) return 0x178;

    if (c == 0x0131) return 'I'; // dotless i
    if (c == 0x017F) return 'S'; // long s
    if (c == 0x1E9B) return 0x1E60; // long s with dot above
    if (c == 0x04C2) return 0x04C1; // yo
    // Armenian lowercase letters pair with capitals 0x30 below.
    if (c >= 0x0561 and c <= 0x0586) return c - 0x30;
    // Cherokee small letters: U+AB70.. and U+13F8.. pair upward.
    if (c >= 0xAB70 and c <= 0xABBF) return c - 0x97D0;
    if (c >= 0x13F8 and c <= 0x13FC) return c - 8;
    if (c >= 0x1E00 and c <= 0x1E95) return pairedCaseToUpper(c) orelse c;
    if (c >= 0x1EA1 and c <= 0x1EFF) return pairedCaseToUpper(c) orelse c;
    if (c >= 0x0100 and c <= 0x017E) {
        if (c == 0x0130 or c == 0x0131 or c == 0x0138 or c == 0x0149) return c;
        return pairedCaseToUpper(c) orelse c;
    }

    // Greek, with 0x03C2 (final sigma) mapping to 0x03A3 outside the
    // final-letter pair and 0x03D8/0x03D9 handled with their block.
    if (c == 0x03C2) return 0x03A3;
    if (c >= 0x03B1 and c <= 0x03C1) return c - 0x20;
    if (c >= 0x03C3 and c <= 0x03CB) return c - 0x20;
    if (c == 0x03AC) return 0x0386;
    if (c >= 0x03AD and c <= 0x03AF) return c - 0x25; // to 0x0388-0x038A
    if (c == 0x03CC) return 0x038C;
    if (c == 0x03CD) return 0x038E;
    if (c == 0x03CE) return 0x038F;

    // Cyrillic: 0x0430-0x044F are the lowercase of 0x0410-0x042F, and
    // 0x0450-0x045F the lowercase of 0x0400-0x040F.
    if (c >= 0x0430 and c <= 0x044F) return c - 0x20;
    if (c >= 0x0450 and c <= 0x045F) return c - 0x50;
    if (c >= 0x0460 and c <= 0x052F) return pairedCaseToUpper(c) orelse c;

    // Cherokee capitals pair downward across blocks.
    if (c >= 0x13A0 and c <= 0x13EF) return c + 0x97D0;
    if (c >= 0x13F0 and c <= 0x13F4) return c + 8;

    return c;
}

/// Simple lowercase mapping: the single code point `c` maps to, or `c` when
/// no single code point maps to it.
pub fn toLower(c: u16) u16 {
    if (c >= 'A' and c <= 'Z') return c + 0x20;
    if (c < 0x80) return c;

    if (c >= 0xC0 and c <= 0xDE and c != 0xD7) return c + 0x20;
    if (c == 0x0178) return 0x00FF; // y diaeresis
    if (c == 0x014A) return 0x0149; // Eng, whose partner has no uppercase
    if (c == 0x04C1) return 0x04C2; // yo

    if (c >= 0x0100 and c <= 0x17E) {
        if (c == 0x0130 or c == 0x0131 or c == 0x0138 or c == 0x0149) return c;
        return pairedCaseToLower(c) orelse c;
    }

    if (c >= 0x0391 and c <= 0x03A1) return c + 0x20;
    if (c >= 0x03A3 and c <= 0x03AB) return c + 0x20;
    if (c == 0x0386) return 0x03AC;
    if (c >= 0x0388 and c <= 0x038A) return c + 0x25;
    if (c == 0x038C) return 0x03CC;
    if (c == 0x038E) return 0x03CD;
    if (c == 0x038F) return 0x03CE;

    if (c >= 0x0410 and c <= 0x042F) return c + 0x20;
    if (c >= 0x0400 and c <= 0x040F) return c + 0x50;
    if (c >= 0x0460 and c <= 0x052F) return pairedCaseToLower(c) orelse c;

    if (c == 0x1E9E) return 0x00DF; // capital sharp s
    if (c == 0x212A) return 'k'; // Kelvin sign
    if (c == 0x212B) return 0x00E5; // Angstrom sign
    // Armenian capitals pair with lowercase 0x30 above.
    if (c >= 0x0531 and c <= 0x0556) return c + 0x30;
    // Cherokee capitals pair downward across blocks.
    if (c >= 0x13A0 and c <= 0x13EF) return c + 0x97D0;
    if (c >= 0x13F0 and c <= 0x13F4) return c + 8;
    if (c >= 0x1E00 and c <= 0x1E95) return pairedCaseToLower(c) orelse c;
    if (c >= 0x1EA0 and c <= 0x1EFF) return pairedCaseToLower(c) orelse c;

    return c;
}

/// Case-insensitive comparison key for one UTF-16 code unit. Case mapping is
/// not symmetric for every character (German sharp s uppercases to two code
/// points), so comparing the lowercase forms is the stable direction; an
/// unpaired uppercase code unit keeps its own value.
///
/// Three code points fold onto a partner the simple lowercase mapping does
/// not reach, so a caseless comparison would split one letter in two:
/// final sigma (U+03C2 folds to U+03C3, while its simple lowercase is
/// itself), long s (U+017F folds to `s`) and script capital B (U+212C
/// folds to `b`). They stay out of `toLower` because the classification
/// helpers read `toLower(c) == c` as "already lowercase".
pub fn foldKey(c: u16) u16 {
    if (c == 0x03C2) return 0x03C3;
    if (c == 0x017F) return 's';
    if (c == 0x212C) return 'b';
    return toLower(c);
}

// --- Letter and case classification ---
//
// The IsCharAlpha/Lower/Upper family. A code point in one of the pair blocks
// gets its case from the block, since a partner alone says nothing about
// which case the code point itself is in: 0x0179 (Z with acute, upper) and
// 0x017A (lower) are partners, and reading the low byte of 0x0179 would land
// on 'y' instead. Elsewhere a code point with a case partner is a letter, so
// the classification follows from the two mappings; the letters below have no
// partner, and Unicode gives them a category the mappings do not reproduce.

/// Letters that are upper case and map only to themselves.
const upper_case_only = [_]u16{ 0x0130, 0x0178 };

/// Letters that are lower case and map only to themselves.
const lower_case_only = [_]u16{ 0x00DF, 0x0131, 0x0138, 0x0149, 0x017F, 0x0180, 0x1E96, 0x1E97, 0x1E98, 0x1E99, 0x1E9A };

/// Letters with no case at all, neither upper nor lower.
const case_less_letters = [_]u16{ 0x00AA, 0x00B5, 0x00BA };

/// Whether `c` is the upper-case member of its pair block, and null when it
/// is in none. A block alternates upper and lower from `start`, so the parity
/// of the offset names the case, and `upper_first` says which parity is upper.
fn pairIsUpper(c: u16) ?bool {
    for (unpaired) |u| {
        if (c == u) return null;
    }
    for (pair_blocks) |b| {
        if (c < b.start or c > b.end) continue;
        return ((c - b.start) % 2 == 0) == b.upper_first;
    }
    return null;
}

/// Whether `c` is an upper-case letter. German sharp s and the other letters
/// with no upper-case form are not one.
pub fn isUpper(c: u16) bool {
    if (c < 0x80) return c >= 'A' and c <= 'Z';
    if (pairIsUpper(c)) |in_block| return in_block;
    for (upper_case_only) |u| {
        if (c == u) return true;
    }
    return toUpper(c) == c and toLower(c) != c;
}

/// Whether `c` is a lower-case letter. Dotted capital I, y diaeresis and the
/// other letters with no lower-case form are not one.
pub fn isLower(c: u16) bool {
    if (c < 0x80) return c >= 'a' and c <= 'z';
    if (pairIsUpper(c)) |in_block| return !in_block;
    for (lower_case_only) |l| {
        if (c == l) return true;
    }
    return toLower(c) == c and toUpper(c) != c;
}

/// Caseless letter ranges: scripts with no upper/lower pair, so the case
/// mappings above say nothing about them. Each range is a letter block;
/// digits and punctuation inside a script's block sit outside the ranges
/// given (for example Devanagari digits 0x0966-0x096F are excluded, and
/// CJK punctuation 0x3000-0x303F is not in any range). This covers the
/// scripts a guest binary most often carries text in; a letter outside
/// them still sorts as not alphabetic rather than guessing ALPHA for
/// every code point above U+00FF, which misclassified spaces and symbols.
fn isCaselessLetter(c: u16) bool {
    return switch (c) {
        0x0590...0x05F2, // Hebrew letters (0x05B0-0x05C7 marks are included in the block; guests rarely distinguish)
        0x0627...0x064A,
        0x066E...0x06D3,
        0x06FA...0x06FC,
        0x06FF, // Arabic letters
        0x0904...0x0939,
        0x093D,
        0x0950,
        0x0958...0x0961, // Devanagari letters
        0x0E01...0x0E2E, // Thai letters
        0x10A0...0x10C5,
        0x10D0...0x10FA,
        0x10FC...0x10FF, // Georgian (Mkhedruli/Asomtavruli)
        0x1100...0x11FF, // Hangul Jamo
        0x1780...0x17B3, // Khmer
        0x1E00...0x1EFF, // Latin Extended Additional letters (some have case pairs handled above; the range is letter-dense)
        0x3041...0x3096,
        0x30A1...0x30FA, // Hiragana, Katakana
        0x31F0...0x31FF, // Katakana phonetic extensions
        0x3400...0x4DBF,
        0x4E00...0x9FFF, // CJK Ext A, CJK Unified
        0xAC00...0xD7A3, // Hangul syllables
        0xF900...0xFAFF, // CJK compatibility ideographs
        0xFF21...0xFF3A,
        0xFF41...0xFF5A, // fullwidth Latin letters
        0xFF66...0xFF9D, // halfwidth katakana
        => true,
        else => false,
    };
}

/// Whether `c` is a letter: one with a case partner, one of the fixed-case
/// letters, or one of the caseless letters.
pub fn isAlphabetic(c: u16) bool {
    if (c < 0x80) return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z');
    if (isUpper(c) or isLower(c)) return true;
    for (case_less_letters) |l| {
        if (c == l) return true;
    }
    return isCaselessLetter(c);
}

// --- Locale-sensitive case mapping ---
//
// The mappings above are the Unicode default ones, which Turkish and Azerbaijani
// override for the letter I: 'I' lowercases to dotless 0x131 rather than 'i', and
// 'i' uppercases to dotted 0x130 rather than 'I'. LCMapString and CompareString
// take a locale for exactly this reason, so the mapping is selected by the
// caller's locale rather than fixed.

// LANG_TR and LANG_AZ share the dotted/dotless I rules.
const LANG_TURKISH: u16 = 0x041F;
const LANG_AZERBAIJANI: u16 = 0x042C;

// The primary language ID of an LCID, with LOCALE_USER_DEFAULT (0x0400) and
// LOCALE_NAME_DEFAULT (0x1000) resolving to the emulated en-US locale.
pub const LANG_ENGLISH_US: u16 = 0x0409;
const LANG_NEUTRAL: u16 = 0x0400;
const LOCALE_NAME_DEFAULT: u32 = 0x1000;

/// Whether `lcid` (Turkish/Azerbaijani) maps I/ı specially. Public so the
/// wide comparison path can keep the locale fold for BMP units.
pub fn usesDotlessI(lcid: u32) bool {
    const lang: u16 = switch (lcid) {
        LANG_NEUTRAL, LOCALE_NAME_DEFAULT => LANG_ENGLISH_US,
        else => @truncate(lcid),
    };
    return lang == LANG_TURKISH or lang == LANG_AZERBAIJANI;
}

/// Lowercase mapping as `locale` (an LCID) requires. A Turkish or Azerbaijani
/// locale maps 'I' to dotless 0x131 and 0x130 to 'i'; every other locale uses
/// the Unicode default mapping.
pub fn toLowerForLocale(c: u16, lcid: u32) u16 {
    if (!usesDotlessI(lcid)) return toLower(c);
    if (c == 'I') return 0x131;
    if (c == 0x130) return 'i';
    return toLower(c);
}

/// Uppercase mapping as `locale` (an LCID) requires. A Turkish or Azerbaijani
/// locale maps 'i' to dotted 0x130 and 0x131 to 'I'; every other locale uses
/// the Unicode default mapping.
pub fn toUpperForLocale(c: u16, lcid: u32) u16 {
    if (!usesDotlessI(lcid)) return toUpper(c);
    if (c == 'i') return 0x130;
    if (c == 0x131) return 'I';
    return toUpper(c);
}

/// Case-insensitive comparison key for one UTF-16 code unit under `locale`.
/// Comparing lowercase forms is the stable direction; see `foldKey`. The
/// locale fold must keep foldKey's specials (final sigma, long s, script
/// capital B) or a locale-aware compare splits one letter in two.
pub fn foldKeyForLocale(c: u16, lcid: u32) u16 {
    if (!usesDotlessI(lcid)) return foldKey(c);
    if (c == 'I') return 0x131;
    if (c == 0x130) return 'i';
    if (c == 0x03C2) return 0x03C3;
    if (c == 0x017F) return 's';
    if (c == 0x212C) return 'b';
    return toLower(c);
}

/// Primary language IDs reachable by locale name, for the languages whose
/// case mapping differs from the Unicode default. Every other locale name
/// resolves to the emulated default, whose mapping is the default one.
const NamedLanguage = struct { name: []const u8, lcid: u16 };
const named_languages = [_]NamedLanguage{
    .{ .name = "tr", .lcid = LANG_TURKISH },
    .{ .name = "az", .lcid = LANG_AZERBAIJANI },
};

/// The LCID for a BCP-47 or POSIX locale name ("tr-TR", "tr_TR", "tr"),
/// comparing language subtags case-insensitively as BCP-47 requires. Names
/// whose language has no special case mapping return the emulated default.
pub fn lcidFromLocaleName(name: []const u8) u32 {
    const lang = name[0..@min(name.len, langSubtagLen(name))];
    for (named_languages) |entry| {
        if (std.ascii.eqlIgnoreCase(lang, entry.name)) return entry.lcid;
    }
    return LANG_ENGLISH_US;
}

/// Length of the language subtag: everything before the first "-" or "_".
fn langSubtagLen(name: []const u8) usize {
    for (name, 0..) |c, i| {
        if (c == '-' or c == '_') return i;
    }
    return name.len;
}

const ansi_lower_lut: [256]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var lut: [256]u8 = undefined;
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        const folded = toLower(@as(u16, @intCast(ansi.byteToCodepoint(b))));
        lut[i] = ansi.codepointToByte(folded) orelse b;
    }
    break :blk lut;
};

const ansi_upper_lut: [256]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var lut: [256]u8 = undefined;
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        const mapped = toUpper(@as(u16, @intCast(ansi.byteToCodepoint(b))));
        lut[i] = ansi.codepointToByte(mapped) orelse b;
    }
    break :blk lut;
};

/// Lowercase one CP1252 byte, mapping the byte through the ANSI code page so
/// accented Latin characters fold the way the wide comparison folds them.
/// CP1252 has no 0x130 or 0x131, so this mapping is the same in every locale.
pub fn toLowerAnsiByte(b: u8) u8 {
    return ansi_lower_lut[b];
}

/// Uppercase one CP1252 byte. Bytes with no encoding in the code page (the
/// 0x80-0x9F range) are returned unchanged.
pub fn toUpperAnsiByte(b: u8) u8 {
    return ansi_upper_lut[b];
}

const testing = std.testing;

test "ASCII mapping is unchanged" {
    try testing.expectEqual(@as(u16, 'A'), toUpper('a'));
    try testing.expectEqual(@as(u16, 'z'), toLower('Z'));
    try testing.expectEqual(@as(u16, '0'), toUpper('0'));
    try testing.expectEqual(@as(u16, '~'), toLower('~'));
}

test "Latin-1 and Latin Extended-A mapping" {
    try testing.expectEqual(@as(u16, 0xC9), toUpper(0xE9)); // e acute
    try testing.expectEqual(@as(u16, 0xE9), toLower(0xC9));
    try testing.expectEqual(@as(u16, 0xC4), toUpper(0xE4)); // a diaeresis
    try testing.expectEqual(@as(u16, 0x100), toUpper(0x101)); // A with macron
    try testing.expectEqual(@as(u16, 0x101), toLower(0x100));
    try testing.expectEqual(@as(u16, 0x149), toLower(0x14A)); // Eng
    try testing.expectEqual(@as(u16, 0x149), toUpper(0x149)); // no simple uppercase
    try testing.expectEqual(@as(u16, 0x149), toLower(0x14A));
    try testing.expectEqual(@as(u16, 0x178), toUpper(0xFF)); // y diaeresis
    try testing.expectEqual(@as(u16, 0xFF), toLower(0x178));
    // Sharp s, dotted capital I and dotless i have no one-to-one swap here.
    try testing.expectEqual(@as(u16, 0xDF), toUpper(0xDF));
    try testing.expectEqual(@as(u16, 0x130), toLower(0x130));
}

test "Greek mapping, including final sigma" {
    try testing.expectEqual(@as(u16, 0x391), toUpper(0x3B1)); // alpha
    try testing.expectEqual(@as(u16, 0x3B1), toLower(0x391));
    try testing.expectEqual(@as(u16, 0x3A3), toUpper(0x3C2)); // final sigma
    try testing.expectEqual(@as(u16, 0x3C3), toLower(0x3A3)); // sigma
    try testing.expectEqual(@as(u16, 0x386), toUpper(0x3AC));
    try testing.expectEqual(@as(u16, 0x3AC), toLower(0x386));
    try testing.expectEqual(@as(u16, 0x38C), toUpper(0x3CC));
    try testing.expectEqual(@as(u16, 0x3CC), toLower(0x38C));
}

test "paired blocks map in the requested direction only" {
    // A bare partner flip sent capitals to their lowercase in toUpper and
    // smalls up in toLower for every alternating block; pin both directions
    // at both parities, Latin Extended-A and the odd=upper Cyrillic block.
    try testing.expectEqual(@as(u16, 0x100), toUpper(0x100));
    try testing.expectEqual(@as(u16, 0x101), toLower(0x101));
    try testing.expectEqual(@as(u16, 0x102), toUpper(0x102));
    try testing.expectEqual(@as(u16, 0x103), toLower(0x103));
    try testing.expectEqual(@as(u16, 0x460), toUpper(0x460));
    try testing.expectEqual(@as(u16, 0x461), toLower(0x461));
    // 0x4C2.. is odd=upper: 0x4C3 is a capital, 0x4C4 its small letter
    // (0x4C2 pairs with Yo 0x4C1 outside the block, handled apart above).
    try testing.expectEqual(@as(u16, 0x4C3), toUpper(0x4C3));
    try testing.expectEqual(@as(u16, 0x4C4), toLower(0x4C4));
    try testing.expectEqual(@as(u16, 0x4C3), toUpper(0x4C4));
    try testing.expectEqual(@as(u16, 0x4C4), toLower(0x4C3));
    // foldKey follows toLower, so both members share one key.
    try testing.expectEqual(foldKey(0x100), foldKey(0x101));
    try testing.expectEqual(foldKey(0x4C3), foldKey(0x4C4));
}

test "Cyrillic mapping" {
    try testing.expectEqual(@as(u16, 0x410), toUpper(0x430)); // a -> A
    try testing.expectEqual(@as(u16, 0x430), toLower(0x410));
    try testing.expectEqual(@as(u16, 0x401), toUpper(0x451)); // yo
    try testing.expectEqual(@as(u16, 0x451), toLower(0x401));
    try testing.expectEqual(@as(u16, 0x42F), toUpper(0x44F)); // ya
    try testing.expectEqual(@as(u16, 0x4C1), toUpper(0x4C2)); // Yo keeps odd=upper
    try testing.expectEqual(@as(u16, 0x4C2), toLower(0x4C1));
    try testing.expectEqual(@as(u16, 0x4D0), toUpper(0x4D1)); // A
}

test "every mapped code point round-trips through its inverse" {
    const ranges = [_][2]u16{ .{ 0x41, 0x5A }, .{ 0x61, 0x7A }, .{ 0xC0, 0xFF }, .{ 0x100, 0x17E }, .{ 0x386, 0x3FF }, .{ 0x400, 0x52F } };
    for (ranges) |r| {
        var c: u32 = r[0];
        while (c <= r[1]) : (c += 1) {
            const cp: u16 = @intCast(c);
            // These map to a partner that is itself unmapped, so the mapping
            // is one-way by construction.
            if (cp == 0x130 or cp == 0x131 or cp == 0x138 or cp == 0x139 or
                cp == 0x148 or cp == 0x149 or cp == 0x14A or cp == 0x14B or cp == 0x3C2) continue;
            const lower = toLower(cp);
            const upper = toUpper(cp);
            if (lower != cp) try testing.expectEqual(cp, toUpper(lower));
            if (upper != cp) try testing.expectEqual(cp, toLower(upper));
        }
    }
}

test "CP1252 byte mapping matches the wide mapping" {
    try testing.expectEqual(@as(u8, 0xC9), toUpperAnsiByte(0xE9));
    try testing.expectEqual(@as(u8, 0xE9), toLowerAnsiByte(0xC9));
    try testing.expectEqual(@as(u8, 'A'), toUpperAnsiByte('a'));
    // 0x81 has no CP1252 character, so it must survive the round trip.
    try testing.expectEqual(@as(u8, 0x81), toLowerAnsiByte(0x81));
}

test "non-Turkish locales keep the Unicode default I mapping" {
    for ([_]u32{ LANG_ENGLISH_US, 0x0407, 0x040C, LANG_NEUTRAL, LOCALE_NAME_DEFAULT }) |lcid| {
        try testing.expectEqual(@as(u16, 'i'), toLowerForLocale('I', lcid));
        try testing.expectEqual(@as(u16, 'I'), toUpperForLocale('i', lcid));
        try testing.expectEqual(@as(u16, 'i'), foldKeyForLocale('I', lcid));
    }
}

test "Turkish and Azerbaijani locales map I to dotless and i to dotted" {
    for ([_]u32{ 0x041F, 0x042C }) |lcid| {
        try testing.expectEqual(@as(u16, 0x131), toLowerForLocale('I', lcid));
        try testing.expectEqual(@as(u16, 'i'), toLowerForLocale(0x130, lcid));
        try testing.expectEqual(@as(u16, 0x130), toUpperForLocale('i', lcid));
        try testing.expectEqual(@as(u16, 'I'), toUpperForLocale(0x131, lcid));
    }
    // Folding 'I' to 0x131 and 0x131 to 0x131 makes a dotted and an undotted I
    // compare equal in a Turkish locale, as NORM_IGNORECASE requires.
    try testing.expectEqual(foldKeyForLocale('I', 0x041F), foldKeyForLocale(0x131, 0x041F));
    // Under the default mapping they do not, which is the bug this fixes.
    try testing.expect(foldKey('I') != foldKey(0x131));
}

test "the Turkish mapping leaves every other letter alone" {
    for ([_]u32{ 0x041F, 0x042C }) |lcid| {
        const ranges = [_][2]u16{ .{ 0x41, 0x5A }, .{ 0x61, 0x7A }, .{ 0xC0, 0xFF }, .{ 0x100, 0x17E }, .{ 0x400, 0x52F } };
        for (ranges) |r| {
            var c: u32 = r[0];
            while (c <= r[1]) : (c += 1) {
                const cp: u16 = @intCast(c);
                if (cp == 'I' or cp == 'i' or cp == 0x130 or cp == 0x131) continue;
                try testing.expectEqual(toLower(cp), toLowerForLocale(cp, lcid));
                try testing.expectEqual(toUpper(cp), toUpperForLocale(cp, lcid));
            }
        }
    }
}

test "foldKey unifies sigma forms, sharp s capital and sign letters" {
    try testing.expectEqual(@as(u16, 0x03C3), foldKey(0x03A3));
    try testing.expectEqual(@as(u16, 0x03C3), foldKey(0x03C2));
    try testing.expectEqual(@as(u16, 0x03C3), foldKey(0x03C3));
    try testing.expectEqual(@as(u16, 0x00DF), foldKey(0x1E9E));
    try testing.expectEqual(@as(u16, 0x00DF), foldKey(0x00DF));
    try testing.expectEqual(@as(u16, 'k'), foldKey(0x212A));
    try testing.expectEqual(@as(u16, 0x00E5), foldKey(0x212B));
    try testing.expectEqual(@as(u16, 's'), foldKey(0x017F));
    try testing.expectEqual(@as(u16, 's'), foldKey('S'));
    try testing.expectEqual(@as(u16, 'b'), foldKey(0x212C));
    // The simple mappings themselves keep their Unicode meanings.
    try testing.expectEqual(@as(u16, 0x03C2), toLower(0x03C2));
    try testing.expectEqual(@as(u16, 0x00DF), toLower(0x1E9E));
}

test "Armenian and Cherokee pairs map both ways" {
    try testing.expectEqual(@as(u16, 0x0561), toLower(0x0531));
    try testing.expectEqual(@as(u16, 0x0531), toUpper(0x0561));
    try testing.expectEqual(@as(u16, 0xAB70), toLower(0x13A0));
    try testing.expectEqual(@as(u16, 0x13A0), toUpper(0xAB70));
    try testing.expectEqual(@as(u16, 0x13F8), toLower(0x13F0));
    try testing.expectEqual(@as(u16, 'I'), toUpper(0x0131));
    try testing.expectEqual(@as(u16, 'S'), toUpper(0x017F));
}

test "Latin Extended Additional pairs map both ways" {
    try testing.expectEqual(@as(u16, 0x1E00), toUpper(0x1E01));
    try testing.expectEqual(@as(u16, 0x1E01), toLower(0x1E00));
    try testing.expectEqual(@as(u16, 0x1EA0), toUpper(0x1EA1));
    try testing.expectEqual(@as(u16, 0x1EA1), toLower(0x1EA0));
    try testing.expectEqual(@as(u16, 0x1E60), toUpper(0x1E9B));
    try testing.expect(isLower(0x1E96));
    try testing.expect(!isUpper(0x1E96));
    var c: u32 = 0x1E00;
    while (c < 0x1F00) : (c += 1) {
        const cp: u16 = @intCast(c);
        if (cp == 0x1E96 or cp == 0x1E97 or cp == 0x1E98 or cp == 0x1E99 or cp == 0x1E9A or cp == 0x1E9B or cp == 0x1E9E) continue;
        const lower = toLower(cp);
        const upper = toUpper(cp);
        if (lower != cp) try testing.expectEqual(cp, toUpper(lower));
        if (upper != cp) try testing.expectEqual(cp, toLower(upper));
    }
}
