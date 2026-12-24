//! Regression tests for the fuzz harnesses.
//!
//! These replay the seed corpora and a deterministic mutation sweep under
//! `std.testing.allocator`, so a leak or a broken parser/JSON contract fails
//! `zig build test` rather than only surfacing under a coverage-guided fuzzer.
//! A minimized input from `zig-out/fuzz/` belongs in one of the seed arrays.

const std = @import("std");
const testing = std.testing;
const mutation = @import("mutation.zig");
const seed_source = @import("seed.zig");
const bat_fuzz = @import("bat.zig");
const dialog_fuzz = @import("dialog.zig");
const icon_fuzz = @import("icon.zig");
const loadstring_fuzz = @import("loadstring.zig");
const menu_fuzz = @import("menu.zig");
const pe_fuzz = @import("pe.zig");
const export_fuzz = @import("export.zig");
const resource_fuzz = @import("resource.zig");
const rc_fuzz = @import("rc.zig");
const decode_fuzz = @import("decode.zig");
const pe_icon_fuzz = @import("pe_icon.zig");
const printf_fmt_fuzz = @import("printf_fmt.zig");
const wide_printf_fuzz = @import("wide_printf.zig");
const datetime_fuzz = @import("datetime.zig");
const path_fuzz = @import("path.zig");
const reloc_fuzz = @import("reloc.zig");
const web_ws_fuzz = @import("web_ws.zig");
const text_conv_fuzz = @import("text_conv.zig");
const config_origin_fuzz = @import("config_origin.zig");
const ini_fuzz = @import("ini.zig");
const json_escape_fuzz = @import("json_escape.zig");
const demangle_fuzz = @import("demangle.zig");
const web_path_fuzz = @import("web_path.zig");
const registry_lookup_fuzz = @import("registry_lookup.zig");
const ini_write_fuzz = @import("ini_write.zig");
const jit_fuzz = @import("jit.zig");
const imports_fuzz = @import("imports.zig");
const codepage_fuzz = @import("codepage.zig");
const jit_compile_fuzz = @import("jit_compile.zig");
const wave_fuzz = @import("wave.zig");
const update_fuzz = @import("update.zig");

/// Mutations replayed per target in CI. Small enough to keep the unit-test
/// gate fast, large enough to reach the truncation and boundary paths.
const replay_iterations = 5000;

fn replay(
    seeds: []const []const u8,
    comptime run: fn (std.mem.Allocator, []u8) anyerror!void,
) !void {
    // The same seed `zig build fuzz` streams from (seed.default), so an input
    // the driver blamed is one of the inputs this sweep derives.
    var prng = std.Random.DefaultPrng.init(seed_source.default);
    const rand = prng.random();
    var buffer: [mutation.max_input_len]u8 = undefined;

    for (seeds) |seed| {
        try run(testing.allocator, mutation.loadSeed(&buffer, seed));
    }
    for (0..replay_iterations) |i| {
        const input = mutation.loadSeed(&buffer, seeds[i % seeds.len]);
        const len = mutation.apply(rand, input);
        try run(testing.allocator, input[0..len]);
    }
}

test "fuzz: menu seeds and mutations hold the parser contract" {
    try replay(&menu_fuzz.seeds, menu_fuzz.harness);
}

test "fuzz: dialog seeds and mutations hold the parser contract" {
    try replay(&dialog_fuzz.seeds, dialog_fuzz.harness);
}

test "fuzz: icon seeds and mutations hold the parser contract" {
    try replay(&icon_fuzz.seeds, icon_fuzz.harness);
}

test "fuzz: pe seeds and mutations hold the parser contract" {
    try replay(&pe_fuzz.seeds, pe_fuzz.harness);
}

test "fuzz: loadstring seeds and mutations hold the parser contract" {
    try replay(&loadstring_fuzz.seeds, loadstring_fuzz.harness);
}

test "fuzz: resource seeds and mutations hold the lookup contract" {
    try replay(&resource_fuzz.seeds, resource_fuzz.harness);
}

test "fuzz: export seeds and mutations hold the lookup contract" {
    try replay(&export_fuzz.seeds, export_fuzz.harness);
}

test "export: the seed directory resolves its names and rejects the rest" {
    // The mutations only reach the function table if the seeds do, so pin the
    // lookups the seed directory is built to satisfy.
    const module = @import("../loader/module.zig");
    const image = export_fuzz.seeds[0];
    const rva = std.mem.readInt(u32, image[0..4], .little);
    const size = std.mem.readInt(u32, image[4..8], .little);

    var fwd: ?[]const u8 = null;
    try testing.expectEqual(@as(u32, 0x800), module.findExportInImage(image, rva, size, .{ .name = "ZineFirst" }, &fwd).?);
    try testing.expectEqual(@as(u32, 0x900), module.findExportInImage(image, rva, size, .{ .name = "ZineSecond" }, &fwd).?);
    // The name compare is exact, so a different case is a different export.
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .name = "zinethird2" }, &fwd));
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .name = "Missing" }, &fwd));
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, 0, size, .{ .name = "ZineFirst" }, &fwd));
    // Ordinal walk: Base 1, slot 4 is the ordinal-only export (0xB00),
    // slot 3 forwards, holes and wrap-around ordinals miss.
    try testing.expectEqual(@as(?u32, 0xB00), module.findExportInImage(image, rva, size, .{ .ordinal = 5 }, &fwd));
    try testing.expectEqual(@as(?[]const u8, null), fwd);
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .ordinal = 4 }, &fwd));
    try testing.expectEqualStrings("OTHERDLL.Forwarded", fwd.?);
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .ordinal = 0 }, &fwd));
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .ordinal = 0xFFFFFFFF }, &fwd));
    // Named forwarder: null RVA, string captured.
    fwd = null;
    try testing.expectEqual(@as(?u32, null), module.findExportInImage(image, rva, size, .{ .name = "ZineFwd" }, &fwd));
    try testing.expectEqualStrings("OTHERDLL.Forwarded", fwd.?);
}

test "resource: the seed tree resolves by id and by name" {
    // The mutations only reach the data entry if the seeds do, so pin the
    // lookups the seed tree is built to satisfy.
    const module = @import("../loader/module.zig");
    const pe_resources = @import("../pe_resources.zig");
    const image = resource_fuzz.seeds[0];
    const res_rva = std.mem.readInt(u32, image[0..4], .little);

    try testing.expectEqualStrings("ICONDATA", module.findResourceInImage(image, res_rva, .{ .id = pe_resources.RT_ICON }, .{ .id = 1 }).?);
    try testing.expectEqualStrings("ICONDATA", module.findFirstResourceInImage(image, res_rva, pe_resources.RT_ICON).?);
    try testing.expectEqualStrings("NAMEDATA", module.findResourceInImage(image, res_rva, .{ .id = pe_resources.RT_DIALOG }, .{ .name = "mainicon" }).?);
    // Nothing the tree does not hold resolves, and a directory RVA outside
    // the image walks nothing at all.
    try testing.expectEqual(@as(?[]const u8, null), module.findResourceInImage(image, res_rva, .{ .id = pe_resources.RT_ICON }, .{ .id = 2 }));
    try testing.expectEqual(@as(?[]const u8, null), module.findResourceInImage(image, 0xFFFF_0000, .{ .id = pe_resources.RT_ICON }, .{ .id = 1 }));
    // The named-type walk resolves the seed's "MYTYPE" type (case-folded)
    // to its id-1 resource; unknown type names miss.
    try testing.expectEqualStrings("TYPEDATA", module.findResourceInImage(image, res_rva, .{ .name = "MYTYPE" }, .{ .id = 1 }).?);
    try testing.expectEqualStrings("TYPEDATA", module.findResourceInImage(image, res_rva, .{ .name = "mytype" }, .{ .id = 1 }).?);
    try testing.expectEqual(@as(?[]const u8, null), module.findResourceInImage(image, res_rva, .{ .name = "MYTYPE" }, .{ .id = 2 }));
    try testing.expectEqual(@as(?[]const u8, null), module.findResourceInImage(image, res_rva, .{ .name = "NOPE" }, .{ .id = 1 }));
}

test "fuzz: bat seeds and mutations hold the interpreter contract" {
    try replay(&bat_fuzz.seeds, bat_fuzz.harness);
}

test "fuzz: rc seeds and mutations hold the resource image contract" {
    try replay(&rc_fuzz.seeds, rc_fuzz.harness);
}

test "fuzz: wave seeds and mutations hold the parser contract" {
    try replay(&wave_fuzz.seeds, wave_fuzz.harness);
}

test "fuzz: update seeds and mutations hold the parser contract" {
    try replay(&update_fuzz.seeds, update_fuzz.harness);
}

test "fuzz: pe_icon seeds and mutations hold the extractor contract" {
    try replay(&pe_icon_fuzz.seeds, pe_icon_fuzz.harness);
}

test "pe_icon: the seed image extracts its icon and the wrapped ones reject" {
    // The mutations only reach the resource walk if the seed does, so pin
    // the well-formed image resolving and the `u32`-wrapping sections
    // answering null instead of overflowing.
    const pe_icon = @import("../gui/pe_icon.zig");
    const allocator = testing.allocator;
    const seed = pe_icon_fuzz.seeds[0];
    const b64 = pe_icon.extractIconBase64(allocator, seed) orelse return error.SeedDidNotResolve;
    defer allocator.free(b64);
    const decoder = std.base64.standard.Decoder;
    const ico = try allocator.alloc(u8, decoder.calcSizeForSlice(b64) catch return error.SeedDidNotResolve);
    defer allocator.free(ico);
    decoder.decode(ico, b64) catch return error.SeedDidNotResolve;
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, ico[14..18], .little));
    try testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF }, ico[22..]);

    // Seeds 3..5 wrap u32 section arithmetic; each must be a clean reject.
    for (pe_icon_fuzz.seeds[3..6]) |wrapped| {
        try testing.expectEqual(@as(?[]const u8, null), pe_icon.extractIconBase64(allocator, wrapped));
    }
}

test "fuzz: printf_fmt seeds and mutations hold the formatter contract" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    try replay(&printf_fmt_fuzz.seeds, printf_fmt_fuzz.harness);
}

test "fuzz: decode seeds and mutations hold the length contract" {
    try replay(&decode_fuzz.seeds, decode_fuzz.harness);

    // The mutations only reach a long prefix run if the seed does, so pin the
    // length a section of nothing but prefixes decodes to.
    const decoder = @import("../x86/decoder.zig");
    const insn = decoder.decode(&decode_fuzz.prefix_run);
    try testing.expectEqual(decoder.max_insn_len, insn.length);
}

test "rc: a script with resource data compiles to a loadable image" {
    // The mutations only reach the emitters if the seeds do, so pin what a
    // well-formed script produces: a STRINGTABLE record the loader can walk.
    const rcdll = @import("../win32/rcdll.zig");
    const allocator = testing.allocator;
    const buf = try allocator.alloc(u8, rcdll.res_capacity);
    defer allocator.free(buf);
    const len = rcdll.buildResImage(rc_fuzz.seeds[0], buf).?;
    try testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, buf[4..8], .little));
    try testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, buf[8..12], .little)); // RT_STRING
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, buf[12..16], .little)); // block 1
    try testing.expect(len > 32 + 2 + 5 * 2);
    // `hello` lands in slot 1 of block 1, right behind the block's slot 0.
    try testing.expectEqualSlices(u8, "h\x00e\x00l\x00l\x00o\x00", buf[32 + 2 + 2 .. 32 + 2 + 2 + 10]);
}

test "loadstring: a well-formed string table yields its strings" {
    const resource = @import("../win32/user32/resource.zig");
    const image = loadstring_fuzz.seeds[0];

    for (loadstring_fuzz.seed_strings, 0..) |expected, uID| {
        var narrow: [64]u8 = undefined;
        const len = resource.loadStringFromImage(image, @intCast(uID), &narrow, narrow.len);
        var want: [64]u8 = undefined;
        for (expected, 0..) |wc, i| want[i] = @intCast(wc & 0xFF);
        try testing.expectEqualStrings(want[0..expected.len], narrow[0..len]);
        try testing.expectEqual(@as(u8, 0), narrow[len]);

        var wide: [64]u16 = undefined;
        const wide_len = resource.loadStringFromImageW(image, @intCast(uID), &wide, wide.len);
        try testing.expectEqualSlices(u16, expected, wide[0..wide_len]);
    }

    // A block the image does not hold must resolve to nothing, not to a
    // neighbouring string.
    var narrow: [64]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), resource.loadStringFromImage(image, 0x20, &narrow, narrow.len));
}

test "fuzz: reloc seeds and mutations hold the relocation contract" {
    try replay(&reloc_fuzz.seeds, reloc_fuzz.harness);
}

test "reloc: the seed image patches outside the IAT and skips inside it" {
    // Pin the seed the mutations start from: word at seed_patch_rva gains
    // reverse_delta exactly once; the IAT slot the second block targets
    // is untouched. Bases match the harness constants replicated here so
    // the test names the arithmetic, not just the outcome.
    const loader = @import("../loader/loader.zig");
    const allocator = testing.allocator;
    const seed = reloc_fuzz.seeds[0];
    const buf = try allocator.alloc(u8, seed.len);
    defer allocator.free(buf);
    @memcpy(buf, seed);
    const pe = @import("../pe.zig");
    var parser = try pe.PEParser.parse(allocator, buf);
    defer parser.deinit(allocator);
    // Harness contribution: it syncs Sizes to 0xFFFF_FFFF; here the seed
    // headers already carry the RVAs, and Sizes are only needed nonzero.
    loader.applyReverseRelocations(buf, &parser, @intCast(buf.len), 0x7000_0000, 0x0040_0000);
    const delta: u32 = @as(u32, 0x0040_0000) -% @as(u32, 0x7000_0000);
    try testing.expectEqual(reloc_fuzz.seed_patch_value +% delta, std.mem.readInt(u32, buf[reloc_fuzz.seed_patch_rva..][0..4], .little));
    try testing.expectEqual(@as(u32, 0xAAAA_AAAA), std.mem.readInt(u32, buf[0x1A0..][0..4], .little));
}

test "fuzz: path seeds and mutations hold the translation contract" {
    try replay(&path_fuzz.seeds, path_fuzz.harness);
}

test "path: a well-formed virtual path resolves and escapes reject" {
    // The mutations only reach the sandbox check if the seeds do, so pin
    // the mapping the seed corpus is built around.
    const path_utils = @import("../path_utils.zig");
    var buf: [256]u8 = undefined;
    const len = path_utils.virtualPathToDriveC("Desktop/games", &buf);
    try testing.expectEqualStrings("drive_c/Desktop/games", buf[0..len]);
    try testing.expectEqual(@as(usize, 0), path_utils.virtualPathToDriveC("../etc/passwd", &buf));
    try testing.expectEqual(@as(usize, 0), path_utils.virtualPathToDriveC("Desktop/../outside", &buf));
}

test "fuzz: text_conv seeds and mutations hold the conversion contract" {
    try replay(&text_conv_fuzz.seeds, text_conv_fuzz.harness);
}

test "text_conv: lone surrogate halves replace, pairs combine" {
    const text_utils = @import("../text_utils.zig");
    // A high half followed by a low half is one code point (U+10000);
    // halves followed by a non-pairing unit each become U+FFFD.
    const paired = [_]u16{ 0xD83D, 0xDE00, 'a', 0xD800, 0xDC00, 'b' };
    var out: [32]u8 = undefined;
    try testing.expectEqualStrings("\u{1F600}a\u{10000}b", text_utils.wideToUtf8(&paired, &out));
    const lone = [_]u16{ 'a', 0xD800, 'b', 0xDC00, 'c' };
    try testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}c", text_utils.wideToUtf8(&lone, &out));
}

test "fuzz: config_origin seeds and mutations hold the config contract" {
    try replay(&config_origin_fuzz.seeds, config_origin_fuzz.harness);
}

test "fuzz: ini seeds and mutations hold the lookup contract" {
    try replay(&ini_fuzz.seeds, ini_fuzz.harness);
}

test "fuzz: json_escape seeds and mutations hold the escape contract" {
    try replay(&json_escape_fuzz.seeds, json_escape_fuzz.harness);
}

test "json_escape: the injection seed escapes shut" {
    const je = @import("../json_escape.zig");
    var buf: [64]u8 = undefined;
    const n = je.jsonEscape(json_escape_fuzz.seeds[1], &buf);
    try std.testing.expectEqual(@as(u8, '\\'), buf[2]);
    try std.testing.expectEqual(@as(u8, '"'), buf[3]);
    try std.testing.expectEqual(@as(usize, 23), n);
}

test "fuzz: demangle seeds and mutations hold the composition contract" {
    try replay(&demangle_fuzz.seeds, demangle_fuzz.harness);
}

test "demangle: the well-formed seed composes its signature" {
    var scratch: [1024]u8 = @splat(0xEE);
    const imagehlp = @import("../win32/imagehlp.zig");
    const out = imagehlp.demangleMsNameForFuzz(demangle_fuzz.seeds[0], &scratch);
    try testing.expectEqualStrings("int __stdcall foo(int)", out);
    try testing.expectEqual(@as(u8, 0xEE), scratch[out.len]);
}

test "fuzz: web_path seeds and mutations hold the gate contract" {
    try replay(&web_path_fuzz.seeds, web_path_fuzz.harness);
}

test "fuzz: ini_write seeds and mutations hold the write contract" {
    try replay(&ini_write_fuzz.seeds, ini_write_fuzz.harness);
}

test "fuzz: registry_lookup seeds and mutations hold the lookup contract" {
    defer registry_lookup_fuzz.testCleanup();
    try replay(&registry_lookup_fuzz.seeds, registry_lookup_fuzz.harness);
}

test "fuzz: jit seeds and mutations hold the WASM contract" {
    try replay(&jit_fuzz.seeds, jit_fuzz.harness);
}

test "fuzz: imports seeds and mutations hold the IAT contract" {
    try replay(&imports_fuzz.seeds, imports_fuzz.harness);
}

test "fuzz: codepage seeds and mutations hold the conversion contract" {
    try replay(&codepage_fuzz.seeds, codepage_fuzz.harness);
}

test "codepage: the seed text round-trips and the short buffer refuses" {
    // Pin the seeds the mutations start from: CP1252 undefined bytes
    // become '?', UTF-8 astral text counts two wide units, and a
    // one-short buffer fails with 122 instead of truncating.
    const locale = @import("../win32/kernel32/locale.zig");
    const kernel32_error = @import("../win32/kernel32/error.zig");
    const seed = codepage_fuzz.seeds[0];
    const nul = std.mem.indexOfScalar(u8, seed, 0).?;
    const mb = seed[0..nul];
    var wide: [64]u16 = undefined;
    const need = locale.MultiByteToWideChar(1252, 0, @intFromPtr(mb.ptr), @intCast(mb.len), 0, 0);
    try testing.expectEqual(@as(i32, @intCast(mb.len)), need);
    const n = locale.MultiByteToWideChar(1252, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(&wide), @intCast(wide.len));
    try testing.expectEqual(need, n);
    var back: [64]u8 = undefined;
    const m = locale.WideCharToMultiByte(1252, 0, @intFromPtr(&wide), n, @intFromPtr(&back), @intCast(back.len), null, null);
    // The undefined 0x81 byte has no CP1252 round trip: it comes back '?'.
    try testing.expectEqual(@as(i32, @intCast(mb.len)), m);
    try testing.expectEqual(@as(u8, '?'), back[6]);
    kernel32_error.SetLastError(0);
    try testing.expectEqual(@as(i32, 0), locale.MultiByteToWideChar(1252, 0, @intFromPtr(mb.ptr), @intCast(mb.len), @intFromPtr(&wide), @intCast(n - 1)));
    try testing.expectEqual(@as(u32, 122), kernel32_error.GetLastError());
}

test "fuzz: jit_compile seeds and mutations hold the compile contract" {
    try replay(&jit_compile_fuzz.seeds, jit_compile_fuzz.harness);
}

test "jit_compile: the seed block compiles and the scan stops at RET" {
    // Pin the seed the mutations start from: the first seed scans to
    // its RET inclusive and compiles to a module exporting "run".
    const runner = @import("../runner.zig");
    const jit_mod = @import("../jit/compiler.zig");
    const alloc = testing.allocator;
    const seed = jit_compile_fuzz.seeds[0];
    try testing.expectEqual(seed.len, runner.scanBlock(seed));
    var compiler = jit_mod.JitCompiler.init(alloc, 0);
    defer compiler.deinit();
    const wasm_bin = try compiler.compile(0x1000, seed);
    defer alloc.free(wasm_bin);
    try testing.expect(wasm_bin.len >= 8);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x61, 0x73, 0x6D }, wasm_bin[0..4]);
    try testing.expect(std.mem.find(u8, wasm_bin, "run") != null);
}

test "registry_lookup: the real NT key hits in either case and overlong keys miss cleanly" {
    // The mutations only reach a hit if the seeds do, so pin the
    // lookups the corpus is built around, then the boundary the
    // fixed folded buffers guard: a key past the folded capacity
    // must miss, never trap or truncate onto a real key.
    const registry_config = @import("../win32/advapi32/registry_config.zig");
    const alloc = std.testing.allocator;
    registry_config.init(alloc);
    defer registry_config.deinit(alloc);
    try testing.expect(registry_config.lookup("HKLM\\Software\\Microsoft\\Windows NT\\CurrentVersion", "ProductName") != null);
    try testing.expect(registry_config.lookup("hklm\\software\\microsoft\\windows nt\\currentversion", "productname") != null);
    const overlong = try alloc.alloc(u8, 2000);
    defer alloc.free(overlong);
    @memset(overlong, 'A');
    try testing.expectEqual(@as(?registry_config.RegValue, null), registry_config.lookup(overlong, "ProductName"));
    try testing.expect(!registry_config.keyExists(overlong));
    const short_overlong = try alloc.alloc(u8, 1100);
    defer alloc.free(short_overlong);
    @memset(short_overlong, 'A');
    try testing.expectEqual(@as(?registry_config.RegValue, null), registry_config.lookup(short_overlong, "x"));
    try testing.expect(!registry_config.keyExists(short_overlong));
}

test "web_path: declared names pass and traversal shapes refuse" {
    const web_ui = @import("../gui/web_ui.zig");
    try testing.expect(web_ui.staticPathGateForFuzz("/app.js") == .allowed);
    try testing.expect(web_ui.staticPathGateForFuzz("/") == .allowed);
    try testing.expect(web_ui.staticPathGateForFuzz("/../web_ui.zig") == .refused);
    try testing.expect(web_ui.staticPathGateForFuzz("/%2e%2e/web_ui.zig") == .refused);
    try testing.expect(web_ui.staticPathGateForFuzz("/nope.css") == .undeclared);
    try testing.expect(web_ui.urlDigestForFuzz("/app.js") == null);
}

test "fuzz: wide_printf seeds and mutations hold the wrapper contract" {
    if (comptime !@import("../platform.zig").host_pointers_fit_u32) return error.SkipZigTest;
    try replay(&wide_printf_fuzz.seeds, wide_printf_fuzz.harness);
}

test "fuzz: datetime seeds and mutations hold the format contract" {
    try replay(&datetime_fuzz.seeds, datetime_fuzz.harness);
}

test "datetime: the leap-day seed derives its weekday from the calendar" {
    // The mutations only reach the name tables if the seeds do, so pin
    // the calendar derivation the corpus is built around.
    const locale = @import("../win32/kernel32/locale.zig");
    const seed = datetime_fuzz.seeds[0];
    const year = std.mem.readInt(u16, seed[0..2], .little);
    const month = std.mem.readInt(u16, seed[2..4], .little);
    const day = std.mem.readInt(u16, seed[6..8], .little);
    try std.testing.expectEqual(@as(u16, 2024), year);
    try std.testing.expectEqual(@as(u16, 2), month);
    try std.testing.expectEqual(@as(u16, 29), day);
    var st: @import("../win32/constants.zig").SYSTEMTIME = .{
        .wYear = year,
        .wMonth = month,
        .wDay = day,
    };
    var buf: [64]u8 = undefined;
    const n = locale.stub_GetDateFormatA(0, 0x2, @intFromPtr(&st), 0, @intFromPtr(&buf), @intCast(buf.len));
    try std.testing.expectEqualStrings("Thursday, February 29, 2024", buf[0..@as(usize, @intCast(n - 1))]);
    st.wMonth = 25; // garbage month folds, never indexes out of bounds
    const m = locale.stub_GetDateFormatA(0, 0x2, @intFromPtr(&st), 0, @intFromPtr(&buf), @intCast(buf.len));
    try std.testing.expect(m > 0);
}

test "ini: the seed file resolves its value section and rejects misses" {
    // The mutations only reach the match if the seeds do, so pin the
    // lookups the seed corpus is built around.
    const profile = @import("../win32/kernel32/profile.zig");
    try testing.expectEqualStrings("value", profile.lookupIniValue(ini_fuzz.seeds[0], "main", "name").?);
    try testing.expectEqualStrings("spaced value", profile.lookupIniValue(ini_fuzz.seeds[1], "MAIN", "name").?);
    try testing.expectEqualStrings("first", profile.lookupIniValue(ini_fuzz.seeds[2], "main", "name").?);
    try testing.expectEqual(@as(?[]const u8, null), profile.lookupIniValue(ini_fuzz.seeds[0], "main", "missing"));
    try testing.expectEqual(@as(?[]const u8, null), profile.lookupIniValue(ini_fuzz.seeds[0], "missing", "name"));
    var out: [64]u8 = undefined;
    const used = profile.listIni(u8, ini_fuzz.seeds[0], "main", .lines, &out).? + 1;
    try testing.expectEqualSlices(u8, "name=value\x00other=1\x00\x00", out[0..used]);
}

test "config_origin: canonical origins pass, cross-site origins refuse" {
    const config = @import("../config.zig");
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("ZINE_WEB_HOST", "127.0.0.1");
    try env.put("ZINE_WEB_PORT", "1995");
    const server = try config.parseWebConfigForFuzz(&env);
    try testing.expect(server.originAllowed("http://127.0.0.1:1995"));
    try testing.expect(server.originAllowed("http://localhost:1995"));
    try testing.expect(!server.originAllowed("http://evil.example:1995"));
    try testing.expect(!server.originAllowed("https://127.0.0.1:1995"));
    try testing.expect(!server.originAllowed("http://127.0.0.1:1996"));
    try env.put("ZINE_WEB_HOST", "127.0.0.1:1995");
    try testing.expectError(error.InvalidWebHost, config.parseWebConfigForFuzz(&env));
}

test "fuzz: web_ws seeds and mutations hold the dispatch contract" {
    try replay(&web_ws_fuzz.seeds, web_ws_fuzz.harness);
}

test "web_ws: well-formed frames dispatch and escapes stay sandboxed" {
    // Pin the seeds the mutations start from: a launch outside drive_c
    // must not fire the file callback, and a valid command must.
    const web_ui = @import("../gui/web_ui.zig");
    const renderer = @import("../gui/renderer.zig");
    const saved_file = renderer.on_file_uploaded;
    const saved_command = renderer.on_command;
    defer {
        renderer.on_file_uploaded = saved_file;
        renderer.on_command = saved_command;
    }
    const State = struct {
        var file_calls: usize = 0;
        var command_calls: usize = 0;
        fn onFile(_: []const u8) void {
            file_calls += 1;
        }
        fn onCommand(_: u32) void {
            command_calls += 1;
        }
    };
    renderer.on_file_uploaded = State.onFile;
    renderer.on_command = State.onCommand;
    var out: [8192]u8 = undefined;
    _ = web_ui.handleSocketMessageForFuzz(testing.allocator, "{\"type\":\"launch\",\"path\":\"../escape.exe\"}", &out);
    try testing.expectEqual(@as(usize, 0), State.file_calls);
    _ = web_ui.handleSocketMessageForFuzz(testing.allocator, "{\"type\":\"command\",\"id\":7}", &out);
    try testing.expectEqual(@as(usize, 1), State.command_calls);
}
