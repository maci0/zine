//! Canonical decomposition (NFD) for case-insensitive name comparison.
//!
//! `eqlIgnoreCase` in text_utils.zig compares two names code point by code
//! point after folding. That misses the same name spelled NFC on one side
//! and NFD on the other ("caf\u{E9}.txt" from a Windows guest against
//! "cafe\u{301}.txt" stored by a macOS-created file): equal names, different
//! code points. Decomposing both sides to NFD before folding makes the
//! spellings meet.
//!
//! Coverage is the scripts this codebase already case-folds or names files
//! in: Latin (Latin-1 Supplement through Latin Extended Additional, plus
//! U+212B), Greek (including Greek Extended, U+1F00..U+1FFF) and Cyrillic,
//! the U+2126/U+212A singletons, and Hangul syllables (decomposed
//! algorithmically). A precomposed character outside those ranges compares
//! code point for code point, so an NFD spelling of it still misses its NFC
//! twin; characters in them decompose in one step (no output below itself
//! decomposes), which the tests pin.
//!
//! Decomposition is not composition: nothing here recomposes, so stored
//! names keep their original bytes and only comparisons see the NFD form.

const std = @import("std");

/// Characters by the last mark of their canonical decomposition: each precomposed
/// one follows what the mark is added to, which may itself decompose.
const marked = [_]struct { mark: u21, pairs: []const u8 }{
    .{ .mark = 0x300, .pairs = "AÀEÈIÌOÒUÙaàeèiìoòuùÜǛüǜNǸnǹЕЀИЍеѐиѝĒḔēḕŌṐōṑWẀwẁÂẦâầĂẰăằÊỀêềÔỒôồƠỜơờƯỪưừYỲyỳἀἂἁἃἈἊἉἋἐἒἑἓἘἚ" },
    .{ .mark = 0x300, .pairs = "ἙἛἠἢἡἣἨἪἩἫἰἲἱἳἸἺἹἻὀὂὁὃὈὊὉὋὐὒὑὓὙὛὠὢὡὣὨὪὩὫαὰεὲηὴιὶοὸυὺωὼΑᾺΕῈΗῊ᾿῍ϊῒΙῚ῾῝ϋῢΥῪ¨῭ΟῸΩῺ" },
    .{ .mark = 0x301, .pairs = "AÁEÉIÍOÓUÚYÝaáeéiíoóuúyýCĆcćLĹlĺNŃnńRŔrŕSŚsśZŹzźÜǗüǘGǴgǵÅǺåǻÆǼæǽØǾøǿ¨΅ΑΆΕΈΗΉΙΊΟΌΥΎΩΏϊΐαάεέ" },
    .{ .mark = 0x301, .pairs = "ηήιίϋΰοόυύωώϒϓГЃКЌгѓкќÇḈçḉĒḖēḗÏḮïḯKḰkḱMḾmḿÕṌõṍŌṒōṓPṔpṕŨṸũṹWẂwẃÂẤâấĂẮăắÊẾêếÔỐôốƠỚơớƯỨưứἀἄἁἅ" },
    .{ .mark = 0x301, .pairs = "ἈἌἉἍἐἔἑἕἘἜἙἝἠἤἡἥἨἬἩἭἰἴἱἵἸἼἹἽὀὄὁὅὈὌὉὍὐὔὑὕὙὝὠὤὡὥὨὬὩὭ᾿῎῾῞" },
    .{ .mark = 0x302, .pairs = "AÂEÊIÎOÔUÛaâeêiîoôuûCĈcĉGĜgĝHĤhĥJĴjĵSŜsŝWŴwŵYŶyŷZẐzẑẠẬạậẸỆẹệỌỘọộ" },
    .{ .mark = 0x303, .pairs = "AÃNÑOÕaãnñoõIĨiĩUŨuũVṼvṽÂẪâẫĂẴăẵEẼeẽÊỄêễÔỖôỗƠỠơỡƯỮưữYỸyỹ" },
    .{ .mark = 0x304, .pairs = "AĀaāEĒeēIĪiīOŌoōUŪuūÜǕüǖÄǞäǟȦǠȧǡÆǢæǣǪǬǫǭÖȪöȫÕȬõȭȮȰȯȱYȲyȳИӢиӣУӮуӯGḠgḡḶḸḷḹṚṜṛṝαᾱΑᾹιῑΙῙυῡΥῩ" },
    .{ .mark = 0x306, .pairs = "AĂaăEĔeĕGĞgğIĬiĭOŎoŏUŬuŭУЎИЙийуўЖӁжӂАӐаӑЕӖеӗȨḜȩḝẠẶạặαᾰΑᾸιῐΙῘυῠΥῨ" },
    .{ .mark = 0x307, .pairs = "CĊcċEĖeėGĠgġIİZŻzżAȦaȧOȮoȯBḂbḃDḊdḋFḞfḟHḢhḣMṀmṁNṄnṅPṖpṗRṘrṙSṠsṡŚṤśṥŠṦšṧṢṨṣṩTṪtṫWẆwẇXẊxẋYẎyẏ" },
    .{ .mark = 0x307, .pairs = "ſẛ" },
    .{ .mark = 0x308, .pairs = "AÄEËIÏOÖUÜaäeëiïoöuüyÿYŸΙΪΥΫιϊυϋϒϔЕЁІЇеёіїАӒаӓӘӚәӛЖӜжӝЗӞзӟИӤиӥОӦоӧӨӪөӫЭӬэӭУӰуӱЧӴчӵЫӸыӹHḦhḧ" },
    .{ .mark = 0x308, .pairs = "ÕṎõṏŪṺūṻWẄwẅXẌxẍtẗ" },
    .{ .mark = 0x309, .pairs = "AẢaảÂẨâẩĂẲăẳEẺeẻÊỂêểIỈiỉOỎoỏÔỔôổƠỞơởUỦuủƯỬưửYỶyỷ" },
    .{ .mark = 0x30A, .pairs = "AÅaåUŮuůwẘyẙ" },
    .{ .mark = 0x30B, .pairs = "OŐoőUŰuűУӲуӳ" },
    .{ .mark = 0x30C, .pairs = "CČcčDĎdďEĚeěLĽlľNŇnňRŘrřSŠsšTŤtťZŽzžAǍaǎIǏiǐOǑoǒUǓuǔÜǙüǚGǦgǧKǨkǩƷǮʒǯjǰHȞhȟ" },
    .{ .mark = 0x30F, .pairs = "AȀaȁEȄeȅIȈiȉOȌoȍRȐrȑUȔuȕѴѶѵѷ" },
    .{ .mark = 0x311, .pairs = "AȂaȃEȆeȇIȊiȋOȎoȏRȒrȓUȖuȗ" },
    .{ .mark = 0x313, .pairs = "αἀΑἈεἐΕἘηἠΗἨιἰΙἸοὀΟὈυὐωὠΩὨρῤ" },
    .{ .mark = 0x314, .pairs = "αἁΑἉεἑΕἙηἡΗἩιἱΙἹοὁΟὉυὑΥὙωὡΩὩρῥΡῬ" },
    .{ .mark = 0x31B, .pairs = "OƠoơUƯuư" },
    .{ .mark = 0x323, .pairs = "BḄbḅDḌdḍHḤhḥKḲkḳLḶlḷMṂmṃNṆnṇRṚrṛSṢsṣTṬtṭVṾvṿWẈwẉZẒzẓAẠaạEẸeẹIỊiịOỌoọƠỢơợUỤuụƯỰưựYỴyỵ" },
    .{ .mark = 0x324, .pairs = "UṲuṳ" },
    .{ .mark = 0x325, .pairs = "AḀaḁ" },
    .{ .mark = 0x326, .pairs = "SȘsșTȚtț" },
    .{ .mark = 0x327, .pairs = "CÇcçGĢgģKĶkķLĻlļNŅnņRŖrŗSŞsşTŢtţEȨeȩDḐdḑHḨhḩ" },
    .{ .mark = 0x328, .pairs = "AĄaąEĘeęIĮiįUŲuųOǪoǫ" },
    .{ .mark = 0x32D, .pairs = "DḒdḓEḘeḙLḼlḽNṊnṋTṰtṱUṶuṷ" },
    .{ .mark = 0x32E, .pairs = "HḪhḫ" },
    .{ .mark = 0x330, .pairs = "EḚeḛIḬiḭUṴuṵ" },
    .{ .mark = 0x331, .pairs = "BḆbḇDḎdḏKḴkḵLḺlḻNṈnṉRṞrṟTṮtṯZẔzẕhẖ" },
    .{ .mark = 0x342, .pairs = "ἀἆἁἇἈἎἉἏἠἦἡἧἨἮἩἯἰἶἱἷἸἾἹἿὐὖὑὗὙὟὠὦὡὧὨὮὩὯαᾶ¨῁ηῆ᾿῏ιῖϊῗ῾῟υῦϋῧωῶ" },
    .{ .mark = 0x345, .pairs = "ἀᾀἁᾁἂᾂἃᾃἄᾄἅᾅἆᾆἇᾇἈᾈἉᾉἊᾊἋᾋἌᾌἍᾍἎᾎἏᾏἠᾐἡᾑἢᾒἣᾓἤᾔἥᾕἦᾖἧᾗἨᾘἩᾙἪᾚἫᾛἬᾜἭᾝἮᾞἯᾟὠᾠὡᾡὢᾢὣᾣὤᾤὥᾥὦᾦὧᾧὨᾨὩᾩὪᾪὫᾫὬᾬ" },
    .{ .mark = 0x345, .pairs = "ὭᾭὮᾮὯᾯὰᾲαᾳάᾴᾶᾷΑᾼὴῂηῃήῄῆῇΗῌὼῲωῳώῴῶῷΩῼ" },
};

/// Characters that decompose to a single other one. Escaped, because an editor
/// that normalizes text replaces them.
const singletons = [_][2]u21{
    .{ 0x374, 0x2B9 },  .{ 0x37E, 0x3B },   .{ 0x387, 0xB7 },   .{ 0x1F71, 0x3AC }, .{ 0x1F73, 0x3AD }, .{ 0x1F75, 0x3AE }, .{ 0x1F77, 0x3AF },
    .{ 0x1F79, 0x3CC }, .{ 0x1F7B, 0x3CD }, .{ 0x1F7D, 0x3CE }, .{ 0x1FBB, 0x386 }, .{ 0x1FBE, 0x3B9 }, .{ 0x1FC9, 0x388 }, .{ 0x1FCB, 0x389 },
    .{ 0x1FD3, 0x390 }, .{ 0x1FDB, 0x38A }, .{ 0x1FE3, 0x3B0 }, .{ 0x1FEB, 0x38E }, .{ 0x1FEE, 0x385 }, .{ 0x1FEF, 0x60 },  .{ 0x1FF9, 0x38C },
    .{ 0x1FFB, 0x38F }, .{ 0x1FFD, 0xB4 },  .{ 0x2126, 0x3A9 }, .{ 0x212A, 0x4B },  .{ 0x212B, 0xC5 },
};

/// The last character with an entry in the tables above.
const last_composed = 0x212B;

/// One precomposed code point and its canonical decomposition: a starter
/// followed by one to three combining marks (`n` valid entries in `d`).
const Decomp = struct { cp: u21, d: [4]u21, n: u8 };

/// The tables above expanded, sorted by `cp` for binary search. They hold the
/// Unicode canonical decomposition mapping for the ranges the module names.
const table = blk: {
    @setEvalBranchQuota(100_000);
    // By character, what it decomposes to: one character and maybe a mark.
    var steps: [last_composed + 1][2]u21 = @splat(.{ 0, 0 });
    var count: usize = 0;
    for (singletons) |entry| steps[entry[0]] = .{ entry[1], 0 };
    count += singletons.len;
    for (marked) |group| {
        var it = std.unicode.Utf8View.initComptime(group.pairs).iterator();
        while (it.nextCodepoint()) |base| : (count += 1) steps[it.nextCodepoint().?] = .{ base, group.mark };
    }
    var rows: [count]Decomp = undefined;
    var filled: usize = 0;
    for (steps, 0..) |step, cp| {
        if (step[0] == 0) continue;
        // Follow the steps down to the starter; the marks appear last first.
        var row: Decomp = .{ .cp = cp, .d = @splat(0), .n = 0 };
        var rest: u21 = cp;
        while (rest <= last_composed and steps[rest][0] != 0) : (rest = steps[rest][0]) {
            if (steps[rest][1] == 0) continue;
            row.n += 1;
            row.d[row.n] = steps[rest][1];
        }
        row.d[0] = rest;
        std.mem.reverse(u21, row.d[1..][0..row.n]);
        row.n += 1;
        rows[filled] = row;
        filled += 1;
    }
    break :blk rows;
};

/// The canonical decomposition of `cp`, or null when it has none in the
/// covered ranges. Hangul syllables decompose algorithmically instead; see
/// `hangulDecomp`.
pub fn decomposition(cp: u21) ?[]const u21 {
    if (cp < 0xC0 or cp > last_composed) return null;
    const index = std.sort.binarySearch(Decomp, &table, cp, orderByCodepoint) orelse return null;
    return table[index].d[0..table[index].n];
}

fn orderByCodepoint(cp: u21, row: Decomp) std.math.Order {
    return std.math.order(cp, row.cp);
}

/// Hangul syllable decomposition (Unicode algorithmic mapping): a syllable
/// in U+AC00..U+D7A3 becomes leading and vowel jamo, plus a trailing jamo
/// when the syllable carries one. `out` receives two or three code points.
pub fn hangulDecomp(cp: u21, out: *[3]u21) ?usize {
    if (cp < 0xAC00 or cp > 0xD7A3) return null;
    const s_index = cp - 0xAC00;
    out[0] = 0x1100 + (s_index / 588);
    out[1] = 0x1161 + ((s_index % 588) / 28);
    const t = s_index % 28;
    if (t == 0) return 2;
    out[2] = 0x11A7 + t;
    return 3;
}

/// Canonical combining class of a code point: nonzero for combining marks,
/// zero for starters. Covers Combining Diacritical Marks (U+0300..U+036F),
/// the block every decomposition above and ordinary Latin/Greek/Cyrillic
/// NFD text uses, plus the combining blocks other scripts' NFD text uses
/// (Hebrew points, Arabic vowel marks, Indic nukta/virama, Thai/Lao tone
/// and vowel marks, Combining Diacritical Marks Extended/Supplement,
/// Combining Diagraphs): reporting those as starters made a canonically
/// reordered pair ("a"+U+0301+U+0652 vs "a"+U+0652+U+0301) compare unequal.
/// Marks outside the listed ranges still report zero, so a mark in an
/// unlisted block never reorders against a listed one of a different
/// class either; extending the ranges is the upgrade path.
pub fn combiningClass(cp: u21) u8 {
    if (cp < 0x300) return 0;
    return switch (cp) {
        // Combining Diacritical Marks (U+034F, the grapheme joiner, is 0).
        0x0334...0x0338 => 1,
        0x0321...0x0322, 0x0327...0x0328 => 202,
        0x031B => 216,
        0x0316...0x0319, 0x031C...0x0320, 0x0323...0x0326, 0x0329...0x0333, 0x0339...0x033C, 0x0347...0x0349, 0x034D...0x034E, 0x0353...0x0356, 0x0359...0x035A => 220,
        0x0300...0x0314, 0x033D...0x0344, 0x0346, 0x034A...0x034C, 0x0350...0x0352, 0x0357, 0x035B, 0x0363...0x036F => 230,
        0x0315, 0x031A, 0x0358 => 232,
        0x035C, 0x035F, 0x0362 => 233,
        0x035D...0x035E, 0x0360...0x0361 => 234,
        0x0345 => 240,
        // Hebrew accents and points: points U+05B0..U+05BD carry classes
        // 10..22 in order (U+05B9/U+05BA share 19); accents are 220/230
        // with U+059A/U+05AD at 222 and U+05AE at 228.
        0x0591, 0x0596, 0x059B => 220,
        0x059A, 0x05AD => 222,
        0x05AE => 228,
        0x0592...0x0595, 0x0597...0x0599, 0x059C...0x05A1, 0x05A8...0x05A9, 0x05AB...0x05AC, 0x05AF, 0x05C4 => 230,
        0x05A2...0x05A7, 0x05AA, 0x05C5 => 220,
        0x05B0 => 10,
        0x05B1 => 11,
        0x05B2 => 12,
        0x05B3 => 13,
        0x05B4 => 14,
        0x05B5 => 15,
        0x05B6 => 16,
        0x05B7 => 17,
        0x05B8 => 18,
        0x05B9, 0x05BA => 19,
        0x05BB => 20,
        0x05BC => 21,
        0x05BD => 22,
        0x05BF => 23,
        0x05C1 => 24,
        0x05C2 => 25,
        0x05C7 => 18,
        // Arabic vowel marks U+064B..U+0652 carry classes 27..34; the
        // superscript alef is 35. Remaining Arabic marks are 220/230.
        0x064B => 27,
        0x064C => 28,
        0x064D => 29,
        0x064E => 30,
        0x064F => 31,
        0x0650 => 32,
        0x0651 => 33,
        0x0652 => 34,
        0x0670 => 35,
        0x0610...0x0617, 0x0653...0x0654, 0x0657...0x065B, 0x065D...0x065E => 230,
        0x0655...0x0656, 0x065C, 0x065F, 0x06E3, 0x06EA, 0x06ED => 220,
        0x06D6...0x06DC, 0x06DF...0x06E2, 0x06E4, 0x06E7...0x06E8, 0x06EB...0x06EC => 230,
        // Syriac supralinear marks are class 230 (U+0711 sits below, at 36).
        0x0711 => 36,
        0x0730, 0x0732...0x0733, 0x0735...0x0736, 0x073A, 0x073D, 0x073F...0x0741, 0x0743, 0x0745, 0x0747, 0x0749...0x074A => 230,
        0x0731, 0x0734, 0x0737...0x0739, 0x073B...0x073C, 0x073E, 0x0742, 0x0744, 0x0746, 0x0748 => 220,
        // Thaana and NKo vowel marks are class 230, signed x2 below at 220.
        0x07EB...0x07F1, 0x07F3 => 230,
        0x07F2 => 220,
        // Indic nukta (class 7) and virama (class 9) across the scripts
        // that share the pattern; U+0D3C is a virama, not a nukta.
        0x093C, 0x09BC, 0x0A3C, 0x0ABC, 0x0B3C, 0x0C3C, 0x1B34 => 7,
        0x094D, 0x09CD, 0x0A4D, 0x0ACD, 0x0BCD, 0x0C4D, 0x0D4D, 0x0DCA, 0x0D3C, 0x1039 => 9,
        0x0951, 0x0953...0x0954 => 230,
        0x0952 => 220,
        // Thai/Lao below marks and tone marks carry their own classes;
        // above marks in those scripts are class 0 starters by design.
        0x0E38...0x0E39 => 103,
        0x0E3A => 9,
        0x0E48...0x0E4B => 107,
        0x0EB8...0x0EB9 => 118,
        0x0EC8 => 122,
        // Combining Diacritical Marks Extended and Supplement.
        0x1AB0...0x1AB4, 0x1ABB...0x1ABC => 230,
        0x1AB5...0x1ABA, 0x1ABD => 220,
        0x1DC0...0x1DC1, 0x1DC3...0x1DC9, 0x1DCB...0x1DCC, 0x1DD1...0x1DF5, 0x1DFB, 0x1DFE => 230,
        0x1DC2, 0x1DCA, 0x1DCF, 0x1DF9, 0x1DFD, 0x1DFF => 220,
        0x1DCD => 234,
        0x1DCE => 214,
        0x1DD0 => 202,
        0x1DF6 => 232,
        0x1DF7...0x1DF8 => 228,
        0x1DFA => 218,
        0x1DFC => 233,
        // Combining Diagraphs and the enclosing/half marks.
        0x20D0...0x20D1, 0x20D4...0x20D7, 0x20DB...0x20DC, 0x20E1, 0x20E7, 0x20E9, 0x20F0 => 230,
        0x20D2...0x20D3, 0x20D8...0x20DA, 0x20E5...0x20E6, 0x20EA...0x20EB => 1,
        0x20E8, 0x20EC...0x20EF => 220,
        0xFE20...0xFE26, 0xFE2E...0xFE2F => 230,
        0xFE27...0xFE2D => 220,
        else => 0,
    };
}

/// The longest decomposition this module produces: a three-way split.
pub const max_decomp = 4;

/// Compare two strings under Unicode case folding after canonical
/// decomposition: both sides become the same code point stream for NFC and
/// NFD spellings of one name. `fold` maps one code point to its comparison
/// key and is supplied by the caller, because the astral fold lives with
/// the other text helpers. Returns null when either side is not valid
/// UTF-8, so callers keep their invalid-input policy instead of receiving
/// a mangled comparison.
pub fn eqlFolded(a: []const u8, b: []const u8, fold: fn (u21) u21) ?bool {
    var ia = FoldedIter{ .text = a };
    var ib = FoldedIter{ .text = b };
    while (true) {
        const lhs = ia.next(fold);
        const rhs = ib.next(fold);
        if (ia.invalid or ib.invalid) return null;
        if (lhs == null and rhs == null) return true;
        if (lhs == null or rhs == null) return false;
        if (lhs.? != rhs.?) return false;
    }
}

/// Iterator over one string decomposed and folded piece by piece. `decodeNext`
/// decodes the code point at `pos` (always inside `text`) and advances past it.
/// A segment is a starter and the combining marks that follow it (a
/// precomposed character contributes its starter and marks as one segment).
/// Marks are stable-sorted by canonical combining class inside the segment
/// before emission, so a mark sequence in non-canonical order compares
/// equal to the canonical one. A segment holds at most `segment_cap`
/// pieces; a longer run of marks flushes its sorted prefix and starts a
/// fresh segment, which can misorder marks past the cap. That ceiling is
/// unreachable for a filename and is named here rather than hidden.
pub fn FoldedTextIter(
    comptime Unit: type,
    comptime decodeNext: fn (text: []const Unit, pos: *usize) error{InvalidText}!u21,
) type {
    return struct {
        const Self = @This();

        text: []const Unit,
        pos: usize = 0,
        // Decoded code point not yet consumed, when one was read ahead.
        peeked: ?u21 = null,
        // Folded pieces of the current segment not yet emitted.
        seg: [segment_cap]u21 = undefined,
        seg_len: usize = 0,
        seg_pos: usize = 0,
        overflow: [segment_cap]u21 = undefined,
        overflow_len: usize = 0,
        invalid: bool = false,

        const segment_cap = 32;

        pub fn next(self: *Self, fold: fn (u21) u21) ?u21 {
            while (true) {
                if (self.seg_pos < self.seg_len) {
                    const cp = self.seg[self.seg_pos];
                    self.seg_pos += 1;
                    if (self.seg_pos == self.seg_len) {
                        self.seg_len = 0;
                        self.seg_pos = 0;
                    }
                    return cp;
                }
                if (self.invalid) return null;
                if (self.overflow_len > 0) {
                    @memcpy(self.seg[0..self.overflow_len], self.overflow[0..self.overflow_len]);
                    self.seg_len = self.overflow_len;
                    self.overflow_len = 0;
                    self.seg_pos = 0;
                    continue;
                }
                if (!self.fillSegment(fold)) return null;
            }
        }

        fn readCp(self: *Self) ?u21 {
            if (self.peeked) |cp| {
                self.peeked = null;
                return cp;
            }
            if (self.pos >= self.text.len) return null;
            return decodeNext(self.text, &self.pos) catch {
                self.invalid = true;
                return null;
            };
        }

        fn fillSegment(self: *Self, fold: fn (u21) u21) bool {
            self.seg_len = 0;
            self.seg_pos = 0;
            var first = true;
            while (true) {
                const cp = self.readCp() orelse break;
                var pieces: [max_decomp]u21 = undefined;
                const n = decompose(cp, &pieces);
                if (!first and combiningClass(pieces[0]) == 0) {
                    // Next starter: put the code point back and stop, so the
                    // buffered segment emits first.
                    self.peeked = cp;
                    break;
                }
                first = false;
                // A segment holds at most segment_cap pieces. Pieces past the
                // cap (a starter plus dozens of marks) are held in `overflow`
                // and emitted as the next segment, in order, unsorted against
                // the flushed prefix.
                for (pieces[0..n]) |piece| {
                    if (self.seg_len < segment_cap) {
                        self.seg[self.seg_len] = fold(piece);
                        self.seg_len += 1;
                    } else if (self.overflow_len < segment_cap) {
                        self.overflow[self.overflow_len] = fold(piece);
                        self.overflow_len += 1;
                    }
                    // Past that second cap the pieces are dropped: thirty-two
                    // buffered marks plus thirty-two held ones already exceed
                    // any real name, and the comparison stays total.
                }
                if (self.seg_len >= segment_cap) break;
            }
            self.sortMarks();
            return self.seg_len > 0;
        }

        fn sortMarks(self: *Self) void {
            if (self.seg_len <= 2) return;
            for (1..self.seg_len) |i| {
                const key = self.seg[i];
                const kc = combiningClass(key);
                var j = i;
                while (j > 1 and combiningClass(self.seg[j - 1]) > kc) {
                    self.seg[j] = self.seg[j - 1];
                    j -= 1;
                }
                self.seg[j] = key;
            }
        }
    };
}

/// `FoldedTextIter` over UTF-8 text.
pub const FoldedIter = FoldedTextIter(u8, decodeUtf8);

/// Decode only the sequence at `pos`. Validating the whole suffix per code
/// point (Utf8View.init) made folding O(n^2); utf8Decode rejects overlong
/// forms and surrogates, matching Utf8View on one sequence.
fn decodeUtf8(text: []const u8, pos: *usize) error{InvalidText}!u21 {
    const tail = text[pos.*..];
    const seq_len = std.unicode.utf8ByteSequenceLength(tail[0]) catch return error.InvalidText;
    if (seq_len > tail.len) return error.InvalidText;
    const cp = std.unicode.utf8Decode(tail[0..seq_len]) catch return error.InvalidText;
    pos.* += seq_len;
    return cp;
}

/// Split one code point into its canonical pieces: the table row when it
/// has one, the Hangul jamo when it is a syllable, or the code point itself.
pub fn decompose(cp: u21, out: *[max_decomp]u21) usize {
    if (cp < 0xC0) {
        out[0] = cp;
        return 1;
    }
    if (hangulDecomp(cp, out[0..3])) |n| return n;
    if (decomposition(cp)) |d| {
        @memcpy(out[0..d.len], d);
        return d.len;
    }
    out[0] = cp;
    return 1;
}

const testing = std.testing;

test "decomposition splits precomposed Latin and Greek letters" {
    try testing.expectEqualSlices(u21, &.{ 0x63, 0x327 }, decomposition(0xE7).?); // c with cedilla
    try testing.expectEqualSlices(u21, &.{ 0x45, 0x301 }, decomposition(0xC9).?); // capital E acute
    try testing.expectEqualSlices(u21, &.{ 0x3B9, 0x308, 0x301 }, decomposition(0x390).?); // iota with dialytika and tonos
    try testing.expectEqual(@as(?[]const u21, null), decomposition('a'));
}

test "table rows never decompose further" {
    // One-step lookup is only correct while no row output is itself a row
    // key; pin that invariant so a future table edit cannot break it.
    for (table) |row| {
        for (row.d[0..row.n]) |piece| {
            try testing.expectEqual(@as(?[]const u21, null), decomposition(piece));
        }
    }
}

fn foldIdentity(cp: u21) u21 {
    return cp;
}

test "eqlFolded meets NFC and NFD spellings" {
    // "cafe" + combining acute against precomposed e acute.
    try testing.expect(eqlFolded("cafe\u{301}.txt", "caf\u{E9}.txt", foldIdentity).?);
    try testing.expect(!eqlFolded("cafe.txt", "caf\u{E9}.txt", foldIdentity).?);
    // Hangul syllable against its jamo sequence.
    try testing.expect(eqlFolded("\u{D55C}", "\u{1112}\u{1161}\u{11AB}", foldIdentity).?);
}

test "eqlFolded reorders combining marks canonically" {
    // Dot below (ccc 220) before acute (ccc 230) is canonical; the reverse
    // typing order must compare equal.
    try testing.expect(eqlFolded("a\u{301}\u{323}", "a\u{323}\u{301}", foldIdentity).?);
}

test "eqlFolded reports invalid UTF-8 as unknown" {
    try testing.expectEqual(@as(?bool, null), eqlFolded("\xC3", "\xC3", foldIdentity));
}

test "hangul syllables decompose algorithmically" {
    var out: [3]u21 = undefined;
    // U+D55C (Hangul syllable) = H + A + N jamo.
    const n = hangulDecomp(0xD55C, &out).?;
    try testing.expectEqualSlices(u21, &.{ 0x1112, 0x1161, 0x11AB }, out[0..n]);
    // A syllable without a trailing jamo has two pieces.
    const m = hangulDecomp(0xAC00, &out).?;
    try testing.expectEqualSlices(u21, &.{ 0x1100, 0x1161 }, out[0..m]);
    try testing.expectEqual(@as(?usize, null), hangulDecomp('a', &out));
}

test "decomposition covers Greek Extended and the Ohm/Kelvin singletons" {
    // Greek Extended precomposed letters (U+1F00..U+1FFF) were absent from
    // the table, so an NFC Greek Extended name never met its NFD spelling:
    // U+1F04 is alpha + psili + oxia, and the ypogegrammeni forms carry a
    // fourth piece (U+1F82 = alpha + psili + grave + ypogegrammeni).
    try testing.expectEqualSlices(u21, &.{ 0x3B1, 0x313, 0x301 }, decomposition(0x1F04).?);
    try testing.expectEqualSlices(u21, &.{ 0x3B1, 0x313, 0x300, 0x345 }, decomposition(0x1F82).?);
    try testing.expectEqualSlices(u21, &.{ 0x391, 0x313 }, decomposition(0x1F08).?);
    // The canonical singletons: Ohm sign decomposes to Omega, Kelvin to K,
    // so each meets the letter it is canonically equal to.
    try testing.expectEqualSlices(u21, &.{0x3A9}, decomposition(0x2126).?);
    try testing.expectEqualSlices(u21, &.{0x4B}, decomposition(0x212A).?);
    try testing.expect(eqlFolded("\u{1F04}", "\u{03B1}\u{0313}\u{0301}", foldIdentity).?);
    try testing.expect(eqlFolded("\u{2126}", "\u{03A9}", foldIdentity).?);
    try testing.expect(eqlFolded("\u{212A}", "K", foldIdentity).?);
}

test "combiningClass knows the diacritical block and foreign marks" {
    try testing.expectEqual(@as(u8, 0), combiningClass('a'));
    try testing.expectEqual(@as(u8, 230), combiningClass(0x0301));
    try testing.expectEqual(@as(u8, 220), combiningClass(0x0323));
    try testing.expectEqual(@as(u8, 0), combiningClass(0x4F60));
    // Arabic sukun (34), Hebrew sheva (10), Bengali virama (9) and nukta
    // (7), Thai tone mark (107): all real classes, none zero.
    try testing.expectEqual(@as(u8, 34), combiningClass(0x0652));
    try testing.expectEqual(@as(u8, 10), combiningClass(0x05B0));
    try testing.expectEqual(@as(u8, 9), combiningClass(0x09CD));
    try testing.expectEqual(@as(u8, 7), combiningClass(0x093C));
    try testing.expectEqual(@as(u8, 107), combiningClass(0x0E48));
    // Canonical reorder across blocks: both spellings are one NFD stream.
    try testing.expect(eqlFolded("a\u{0301}\u{0652}", "a\u{0652}\u{0301}", foldIdentity).?);
    try testing.expect(eqlFolded("a\u{0301}\u{09CD}", "a\u{09CD}\u{0301}", foldIdentity).?);
}
