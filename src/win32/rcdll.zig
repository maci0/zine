//! RCDLL.dll stub registration.
//!
//! Provides stubs for the two exports that RC.EXE imports from RCDLL.DLL.
//! `RC` is a minimal but real resource compiler: it parses the .rc command
//! line, reads the input .rc, handles STRINGTABLE blocks, and emits a .res
//! file. Enough for the test suite; more resource types can be added.

const std = @import("std");
const env = @import("../loader/env.zig");
const trace = @import("../trace.zig");
const log = @import("../log.zig");
const w32cc = @import("../calling_convention.zig");
const ansi = @import("../ansi.zig");
const startsWithIgnoreCase = std.ascii.startsWithIgnoreCase;

// Preprocessor #define map (name -> numeric value) collected from the .rc.
var define_names: [32][32]u8 = undefined;
var define_vals: [32]u32 = undefined;
var define_count: usize = 0;

const RcMenuItem = struct { name: []const u8 = "", id: u16 = 0, flags: u16 = 0 };

/// A coordinate or point size the resource format stores in fewer bits than
/// the script writes: the value saturates rather than wrapping or panicking.
fn clampI16(value: i32) i16 {
    return std.math.cast(i16, value) orelse
        if (value < 0) std.math.minInt(i16) else std.math.maxInt(i16);
}

fn clampU16(value: u32) u16 {
    return std.math.cast(u16, value) orelse std.math.maxInt(u16);
}

fn skipSpace(text: []const u8, i: *usize) void {
    while (i.* < text.len and std.ascii.isWhitespace(text[i.*])) i.* += 1;
}

fn skipSeparators(text: []const u8, i: *usize) void {
    while (i.* < text.len and (std.ascii.isWhitespace(text[i.*]) or text[i.*] == ',')) i.* += 1;
}

fn skipComma(text: []const u8, i: *usize) bool {
    var look = i.*;
    skipSpace(text, &look);
    if (look >= text.len or text[look] != ',') return false;
    i.* = look + 1;
    return true;
}

fn skipWord(text: []const u8, i: *usize) void {
    while (i.* < text.len and !std.ascii.isWhitespace(text[i.*])) i.* += 1;
}

fn skipLine(text: []const u8, i: *usize) void {
    while (i.* < text.len and text[i.*] != '\n') i.* += 1;
    if (i.* < text.len) i.* += 1;
}

/// Advances past the next `{` or BEGIN.
fn enterBlock(text: []const u8, i: *usize) void {
    while (i.* < text.len) : (i.* += 1) {
        if (skipBracket(text, i, '{', "BEGIN")) return;
    }
}

/// Skips separators, then a `}` or END. True there and at the end of the text.
fn atBlockEnd(text: []const u8, i: *usize) bool {
    skipSeparators(text, i);
    return i.* >= text.len or skipBracket(text, i, '}', "END");
}

fn skipBracket(text: []const u8, i: *usize, bracket: u8, keyword: []const u8) bool {
    if (text[i.*] == bracket) {
        i.* += 1;
    } else if (startsWithIgnoreCase(text[i.*..], keyword)) {
        i.* += keyword.len;
    } else return false;
    return true;
}

/// The .rc script is guest-supplied, so a decimal run is however long the
/// script makes it. The accumulator stops at the field's maximum instead of
/// overflowing, which would panic in a checked build and wrap to a different
/// number in a fast one.
fn readDigits(text: []const u8, i: *usize, base: u8) u32 {
    var v: u32 = 0;
    while (i.* < text.len) : (i.* += 1) {
        const digit = std.fmt.charToDigit(text[i.*], base) catch break;
        v = v *| base +| digit;
    }
    return v;
}

fn readDecimal(text: []const u8, i: *usize) u32 {
    return readDigits(text, i, 10);
}

fn readHexOrDecimal(text: []const u8, i: *usize) u32 {
    if (!startsWithIgnoreCase(text[i.*..], "0x")) return readDecimal(text, i);
    i.* += 2;
    return readDigits(text, i, 16);
}

fn readSigned(text: []const u8, i: *usize) i32 {
    const neg = i.* < text.len and text[i.*] == '-';
    if (neg) i.* += 1;
    const magnitude = std.math.lossyCast(i32, readDecimal(text, i));
    return if (neg) -magnitude else magnitude;
}

fn readDefineOrNumber(text: []const u8, i: *usize) ?u32 {
    if (i.* < text.len and std.ascii.isDigit(text[i.*])) return readHexOrDecimal(text, i);
    var end = i.*;
    while (end < text.len and !std.ascii.isWhitespace(text[end]) and text[end] != ',') end += 1;
    if (end == i.*) return null;
    if (defineLookup(text[i.*..end])) |v| {
        i.* = end;
        return v;
    }
    return null;
}

/// Parses one MENUITEM clause at *pos: `MENUITEM SEPARATOR` or
/// `MENUITEM "text", id[, option]...`. Advances
/// *pos past the consumed text even on failure. Returns null when the text is not a well-formed MENUITEM.
fn parseRcMenuitem(rc_text: []const u8, pos: *usize) ?RcMenuItem {
    if (!startsWithIgnoreCase(rc_text[pos.*..], "MENUITEM")) return null;
    var ci = pos.* + 8;
    skipSeparators(rc_text, &ci);
    var item = RcMenuItem{};
    if (startsWithIgnoreCase(rc_text[ci..], "SEPARATOR")) {
        item.flags = 0x0800;
        ci += 9;
    } else {
        item.name = parseQuotedString(rc_text, &ci);
        skipSeparators(rc_text, &ci);
        const val = readDefineOrNumber(rc_text, &ci) orelse {
            pos.* = ci;
            return null;
        };
        item.id = @intCast(val & 0xFFFF);
        const options = [_]struct { []const u8, u16 }{
            .{ "GRAYED", 0x0001 },    .{ "INACTIVE", 0x0002 },     .{ "CHECKED", 0x0008 },
            .{ "MENUBREAK", 0x0040 }, .{ "MENUBARBREAK", 0x0020 }, .{ "HELP", 0x4000 },
        };
        options: while (true) {
            var start = ci;
            skipSeparators(rc_text, &start);
            var end = start;
            while (end < rc_text.len and !std.ascii.isWhitespace(rc_text[end]) and rc_text[end] != ',') end += 1;
            for (options) |option| {
                if (!std.ascii.eqlIgnoreCase(rc_text[start..end], option[0])) continue;
                item.flags |= option[1];
                ci = end;
                continue :options;
            }
            break;
        }
    }
    pos.* = ci;
    return item;
}

fn defineLookup(name: []const u8) ?u32 {
    for (0..define_count) |i| {
        const n = define_names[i];
        const len = std.mem.findScalar(u8, &n, 0) orelse n.len;
        if (std.mem.eql(u8, name, n[0..len])) return define_vals[i];
    }
    return null;
}

/// RC entry point. Signature (from the real RCDLL): the last two args are
/// (argc, argv) — RC.EXE passes its full command line that way.
fn rc_main(a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) callconv(w32cc.WINAPI) i32 {
    _ = .{ a, b, c, d };
    if (trace.enable_tracing) trace.print("RCDLL: RC(argc={d}, argv={x})\n", .{ e, f });
    const argc = e;
    const argv = f;

    // Collect the guest argv strings (guest VAs, translated by c_span).
    var arg_list: [32][]const u8 = undefined;
    var arg_count: usize = 0;
    if (argv != 0 and argc > 0) {
        const argv_host = trace.addr(argv);
        const argv_arr = @as([*]const u32, @ptrFromInt(argv_host));
        var i: usize = 0;
        while (i < argc and i < arg_list.len) : (i += 1) {
            const s = trace.c_span(argv_arr[i]);
            arg_list[i] = s;
            arg_count += 1;
        }
    }

    return compileResources(arg_list[0..arg_count]);
}

fn compileResources(arg_list: []const []const u8) i32 {
    const arg_count = arg_list.len;
    // Parse options: /fo <out> or /fo<out>, /I <dir> or /I<dir>, <input.rc>
    var output: ?[]const u8 = null;
    var input: ?[]const u8 = null;
    var i: usize = 1;
    while (i < arg_count) : (i += 1) {
        const a2 = arg_list[i];
        if (a2.len == 0) continue;
        if (a2[0] == '/' or a2[0] == '-') {
            if (a2.len >= 3 and (a2[1] == 'f' or a2[1] == 'F') and a2[2] == 'o') {
                if (a2.len > 3) {
                    output = a2[3..];
                } else if (i + 1 < arg_count) {
                    i += 1;
                    output = arg_list[i];
                }
            }
            // /I include dirs are accepted but unused by STRINGTABLE.
        } else if (input == null) {
            input = a2;
        }
    }
    if (input == null) {
        if (trace.enable_tracing) trace.print("RCDLL: RC no input file\n", .{});
        return 1;
    }

    // Read the .rc file (Win32 path → host path).
    const path_utils = @import("../path_utils.zig");
    var rc_host_buf: [1024]u8 = undefined;
    const rc_host_path = rc_host_buf[0..path_utils.toHostPath(input.?, &rc_host_buf)];
    if (rc_host_path.len == 0) return 1;
    // host_io wraps raw POSIX syscalls on Linux (std.Io's TLS machinery is
    // unsafe inside the native64 compat dispatch context) and WASI on wasm.
    const hio = @import("host_io.zig");
    const rc_fd = hio.open(rc_host_path, hio.O_RDONLY, 0);
    if (rc_fd < 0) {
        if (trace.enable_tracing) trace.print("RCDLL: cannot open '{s}'\n", .{rc_host_path});
        return 1;
    }
    const rc_file = hio.fileFromFd(rc_fd);
    defer hio.closeFile(rc_file);
    var rc_data: [65536]u8 = undefined;
    const rc_len = hio.readFromFile(rc_file, &rc_data) catch |err| {
        trace.print("RCDLL: cannot read '{s}': {s}\n", .{ rc_host_path, @errorName(err) });
        return 1;
    };
    const rc_text = rc_data[0..rc_len];

    if (trace.enable_tracing) trace.print("RCDLL: input '{s}' ({d} bytes)\n", .{ rc_host_path, rc_len });
    return compileRcText(rc_text, output);
}

/// Upper bound on the .res image: 16 string blocks of 16 slots (a slot is a
/// WORD length plus 128 UTF-16 chars), 8 dialogs, 8 menus and 4 icons, each
/// behind a 32-byte resource header. The .rc file is guest-supplied, so the
/// buffer is sized from the counts the parser can hold rather than a fixed
/// stack array the emitters would run past.
pub const res_capacity = 16 * (32 + 16 * (2 + 128 * 2) + 4) +
    8 * (32 + 4096) +
    8 * (32 + 2048) +
    4 * (32 + 4096 + 32 + 20);

/// Compiles one `.rc` script and writes the `.res` to `output`. The script text
/// comes from the guest, so nothing here trusts its shape.
fn compileRcText(rc_text: []const u8, output: ?[]const u8) i32 {
    const path_utils = @import("../path_utils.zig");
    const out_alloc = std.heap.page_allocator.alloc(u8, res_capacity) catch return 1;
    defer std.heap.page_allocator.free(out_alloc);
    const ob = buildResImage(rc_text, out_alloc) orelse return 1;

    if (output == null) {
        if (trace.enable_tracing) trace.print("RCDLL: no output file\n", .{});
        return 1;
    }
    var res_host_buf: [1024]u8 = undefined;
    const res_host_len = path_utils.toHostPath(output.?, &res_host_buf);
    if (res_host_len == 0) return 1;
    const posix_fs = @import("posix_fs.zig");
    const out_fd = posix_fs.open(@as([*:0]const u8, @ptrCast(&res_host_buf)), 64 | 2 | 512, 0o666); // O_CREAT|O_RDWR|O_TRUNC
    if (out_fd < 0) {
        if (trace.enable_tracing) trace.print("RCDLL: cannot create '{s}'\n", .{res_host_buf[0..res_host_len]});
        return 1;
    }
    const host_io = @import("host_io.zig");
    const out_file = host_io.fileFromFd(@intCast(out_fd));
    // The output file was already created and truncated by the open above, so
    // a failed write leaves a partial .res on disk that a later build step
    // would link as if it were complete. Say which file and how much is
    // missing, then fail.
    host_io.writeAllToFile(out_file, out_alloc[0..ob]) catch |err| {
        log.err("RCDLL: writing {d} bytes to '{s}' failed: {t}; the output file is truncated", .{ ob, res_host_buf[0..res_host_len], err });
        host_io.closeFile(out_file);
        return 1;
    };
    // A failed close drops buffered .res data after a clean write: fail
    // the compile instead of reporting success over a torn output.
    if (!host_io.closeFileChecked(out_file)) {
        log.err("RCDLL: closing '{s}' after writing {d} bytes failed; the output file may be truncated", .{ res_host_buf[0..res_host_len], ob });
        return 1;
    }
    if (trace.enable_tracing) trace.print("RCDLL: wrote {d} bytes to '{s}'\n", .{ ob, res_host_buf[0..res_host_len] });
    return 0; // success
}

/// Builds the .res image for one `.rc` script into `out_buf`, which must hold
/// `res_capacity` bytes. Returns the number of bytes written, or null when the
/// script holds no resource data. The whole parse and emit path runs from
/// `rc_text` alone, so the fuzzer and the tests drive it without a file.
pub fn buildResImage(rc_text: []const u8, out_buf: []u8) ?usize {
    // A second compile in the same process must not resolve a name the
    // previous script defined, so the table starts empty on every run.
    define_count = 0;
    collectDefines(rc_text);

    var strings: [64]StringEntry = undefined;
    const string_count = parseStringTables(rc_text, &strings);
    if (trace.enable_tracing) trace.print("RCDLL: parsed {d} strings\n", .{string_count});

    var menu_bufs: [8][2048]u8 = undefined;
    var menus: [8]Resource = undefined;
    const menu_count = parseStatements(rc_text, "MENU", parseMenu, &menu_bufs, &menus);
    if (trace.enable_tracing) trace.print("RCDLL: parsed {d} menus\n", .{menu_count});

    var dialog_bufs: [8][4096]u8 = undefined;
    var dialogs: [8]Resource = undefined;
    const dialog_count = parseStatements(rc_text, "DIALOG", parseDialog, &dialog_bufs, &dialogs);
    if (trace.enable_tracing) trace.print("RCDLL: parsed {d} dialogs\n", .{dialog_count});

    var out = Out{ .buf = out_buf };
    emitStringBlocks(&out, strings[0..string_count]);
    for (dialogs[0..dialog_count]) |dialog| out.resource(RT_DIALOG, dialog.id, dialog.data);
    for (menus[0..menu_count]) |menu| out.resource(RT_MENU, menu.id, menu.data);
    const icon_count = emitIcons(rc_text, &out) catch return null;

    if (out.pos == 0) {
        if (trace.enable_tracing) trace.print("RCDLL: no resource data\n", .{});
        return null;
    }
    if (trace.enable_tracing) trace.print("RCDLL: parsed {d} icons\n", .{icon_count});
    return out.pos;
}

const RT_ICON = 3;
const RT_MENU = 4;
const RT_DIALOG = 5;
const RT_STRING = 6;
const RT_GROUP_ICON = 14;

/// Little-endian append cursor over a fixed buffer.
const Out = struct {
    buf: []u8,
    pos: usize = 0,

    fn int(out: *Out, comptime T: type, value: T) void {
        const size = @sizeOf(T);
        std.mem.writeInt(T, out.buf[out.pos..][0..size], value, .little);
        out.pos += size;
    }

    fn bytes(out: *Out, data: []const u8) void {
        @memcpy(out.buf[out.pos..][0..data.len], data);
        out.pos += data.len;
    }

    /// NUL-terminated UTF-16 copy of a script string.
    fn wide(out: *Out, text: []const u8) void {
        for (text) |ch| out.int(u16, wideChar(ch));
        out.int(u16, 0);
    }

    fn alignDword(out: *Out) void {
        while (out.pos % 4 != 0) out.int(u8, 0);
    }

    /// One RESOURCEHEADER and its data, padded so the next header is aligned.
    fn resource(out: *Out, kind: u32, name: u32, data: []const u8) void {
        out.int(u32, @intCast(data.len));
        out.int(u32, 0x20); // HeaderSize
        out.int(u32, kind);
        out.int(u32, name);
        out.int(u32, 0); // DataVersion
        out.int(u16, 0x30); // MemoryFlags
        out.int(u16, 0x409); // LanguageId (US English)
        out.int(u32, 0); // Version
        out.int(u32, 0); // Characteristics
        out.bytes(data);
        out.alignDword();
    }
};

/// Scripts are CP1252, whose characters are all one UTF-16 unit.
fn wideChar(byte: u8) u16 {
    return @intCast(ansi.byteToCodepoint(byte));
}

const Resource = struct { id: u32, data: []const u8 };

const StringEntry = struct { id: u16, len: usize, chars: [128]u16 };

/// Minimal preprocessor: collect `#define NAME value` numeric defines so
/// dialog/control IDs can use symbolic names (as real .rc files do).
fn collectDefines(text: []const u8) void {
    var line: usize = 0;
    while (line < text.len) : (skipLine(text, &line)) {
        if (text[line] != '#') continue;
        var i = line + 1;
        skipSpace(text, &i);
        if (!startsWithIgnoreCase(text[i..], "define")) continue;
        i += "define".len;
        skipSpace(text, &i);
        const name_start = i;
        skipWord(text, &i);
        const name = text[name_start..i];
        skipSpace(text, &i);
        const val = readHexOrDecimal(text, &i);
        if (define_count < define_names.len and name.len > 0 and name.len < 32) {
            @memcpy(define_names[define_count][0..name.len], name);
            define_names[define_count][name.len] = 0;
            define_vals[define_count] = val;
            define_count += 1;
        }
    }
}

/// Collects the entries of every `STRINGTABLE { ID, "string" ... }` block.
fn parseStringTables(text: []const u8, strings: []StringEntry) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (true) {
        skipSpace(text, &i);
        if (i >= text.len) return count;
        if (!startsWithIgnoreCase(text[i..], "STRINGTABLE")) {
            skipLine(text, &i);
            continue;
        }
        i += "STRINGTABLE".len;
        enterBlock(text, &i);
        while (!atBlockEnd(text, &i)) {
            const id = readHexOrDecimal(text, &i);
            skipSeparators(text, &i);
            if (i >= text.len or text[i] != '"') break;
            i += 1;
            // Parse the quoted string (basic escapes)
            var entry = StringEntry{ .id = 0, .len = 0, .chars = undefined };
            while (i < text.len and text[i] != '"' and entry.len < entry.chars.len) {
                var ch = text[i];
                i += 1;
                if (ch == '\\' and i < text.len) {
                    ch = switch (text[i]) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => |esc| esc,
                    };
                    i += 1;
                }
                entry.chars[entry.len] = wideChar(ch);
                entry.len += 1;
            }
            if (i < text.len and text[i] == '"') i += 1; // closing quote
            // Entries are separated by commas or newlines — the next loop
            // iteration skips whitespace/commas, so do NOT eat past the
            // line (the old code scanned to the next ','/'}' and silently
            // dropped every entry after the first in newline-separated
            // STRINGTABLE blocks).
            if (count < strings.len and id >= 1 and id <= 0xFFFF) {
                entry.id = @intCast(id);
                strings[count] = entry;
                count += 1;
            }
        }
        while (i < text.len and text[i] != '}') i += 1;
        if (i < text.len) i += 1;
    }
}

/// Groups the strings into 16-slot blocks, in order of first use.
/// Win32 STRINGTABLE convention: string ID N lives in block (N>>4)+1 at index
/// (N & 0xF) — so ID 1 is at block 1 index 1, ID 16 at block 2 index 0. (The
/// old (id-1)%16 layout mismatched LoadStringA.)
fn emitStringBlocks(out: *Out, strings: []const StringEntry) void {
    const Block = struct { base: u16, slots: [16][]const u16 };
    var blocks: [16]Block = undefined;
    var block_count: usize = 0;
    for (strings) |*string| {
        const block_idx = (string.id >> 4) & 0xFF;
        if (block_idx >= blocks.len) continue;
        const block = for (blocks[0..block_count]) |*block| {
            if (block.base == block_idx + 1) break block;
        } else blk: {
            blocks[block_count] = .{ .base = block_idx + 1, .slots = @splat(&.{}) };
            block_count += 1;
            break :blk &blocks[block_count - 1];
        };
        block.slots[string.id & 0xF] = string.chars[0..string.len];
    }

    for (blocks[0..block_count]) |*block| {
        // A slot is a WORD length plus up to 128 UTF-16 chars.
        var data_buf: [16 * (2 + 128 * 2) + 4]u8 = undefined;
        var data = Out{ .buf = &data_buf };
        for (block.slots) |chars| {
            data.int(u16, @intCast(chars.len));
            for (chars) |ch| data.int(u16, ch);
        }
        data.alignDword();
        out.resource(RT_STRING, block.base, data_buf[0..data.pos]);
    }
}

/// Finds each `ID <keyword>` statement, where ID is a number or a #define
/// name, and builds its body into the next of `bufs`. Statements past the last
/// buffer are skipped.
fn parseStatements(
    text: []const u8,
    comptime keyword: []const u8,
    comptime parseBody: fn ([]const u8, *usize, *Out) void,
    bufs: anytype,
    resources: []Resource,
) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (true) {
        skipSpace(text, &i);
        if (i >= text.len) return count;
        const id = parseStatementId(text, &i, keyword);
        if (id == null or count >= resources.len) {
            skipLine(text, &i);
            continue;
        }
        var body = Out{ .buf = &bufs[count] };
        parseBody(text, &i, &body);
        resources[count] = .{ .id = id.?, .data = body.buf[0..body.pos] };
        count += 1;
    }
}

fn parseStatementId(text: []const u8, i: *usize, comptime keyword: []const u8) ?u32 {
    if (std.ascii.isDigit(text[i.*])) {
        const id = readDecimal(text, i);
        skipSeparators(text, i);
        if (!startsWithIgnoreCase(text[i.*..], keyword)) return null;
        i.* += keyword.len;
        return id;
    }
    // A name counts only when the keyword follows it.
    var after = i.*;
    skipWord(text, &after);
    const name = text[i.*..after];
    skipSpace(text, &after);
    if (!startsWithIgnoreCase(text[after..], keyword)) return null;
    const id = defineLookup(name) orelse return null;
    i.* = after + keyword.len;
    return id;
}

const MF_END: u16 = 0x0080;
const MF_POPUP: u16 = 0x0010;

/// Parses a MENU body: MENUITEMTEMPLATEHEADER, whose version and offset from the
/// header's end to the first item are 0, then the items.
fn parseMenu(text: []const u8, i: *usize, out: *Out) void {
    enterBlock(text, i);
    out.int(u32, 0);
    parseMenuLevel(text, i, out, 0);
}

/// Deeper popups are skipped: the nesting comes from the guest's script.
const max_menu_depth = 16;

/// Parses one menu level and the popups below it, setting MF_END on its last
/// item. Items past the end of the buffer are dropped.
fn parseMenuLevel(text: []const u8, i: *usize, out: *Out, depth: usize) void {
    var last: ?usize = null;
    while (!atBlockEnd(text, i)) {
        if (depth < max_menu_depth and startsWithIgnoreCase(text[i.*..], "POPUP")) {
            i.* += "POPUP".len;
            skipSeparators(text, i);
            last = emitMenuItem(out, .{ .name = parseQuotedString(text, i), .flags = MF_POPUP }) orelse last;
            enterBlock(text, i);
            parseMenuLevel(text, i, out, depth + 1);
        } else if (parseRcMenuitem(text, i)) |item| {
            last = emitMenuItem(out, item) orelse last;
        } else skipLine(text, i);
    }
    if (last) |flags| out.buf[flags] |= MF_END;
}

/// Appends flags u16, [id u16], name utf16 + NUL, stopping where the buffer
/// ends. Returns the offset of the flags, or null when nothing was written.
fn emitMenuItem(out: *Out, item: RcMenuItem) ?usize {
    const start = out.pos;
    if (start + 4 >= out.buf.len) return null;
    out.int(u16, item.flags);
    if ((item.flags & MF_POPUP) == 0) out.int(u16, item.id);
    for (item.name) |ch| {
        if (out.pos + 2 >= out.buf.len) return start;
        out.int(u16, wideChar(ch));
    }
    if (out.pos + 2 < out.buf.len) out.int(u16, 0);
    return start;
}

const max_caption_chars = 255;
const max_control_chars = 63;

/// Parses a DIALOG statement's coordinates, options and controls into a binary
/// DLGTEMPLATE that dialog_parser.zig can read back at runtime.
fn parseDialog(text: []const u8, i: *usize, out: *Out) void {
    // Up to 5 comma-separated ints (optional leading exstyle); the first
    // non-comma token (STYLE/CAPTION/FONT) ends them.
    var coords: [5]i32 = undefined;
    var coord_count: usize = 0;
    while (coord_count < coords.len) {
        skipSeparators(text, i);
        if (i.* >= text.len or !(std.ascii.isDigit(text[i.*]) or text[i.*] == '-')) break;
        coords[coord_count] = readSigned(text, i);
        coord_count += 1;
        var look = i.*;
        skipSpace(text, &look);
        if (look >= text.len or text[look] != ',') break;
        i.* = look + 1;
    }
    var exstyle: u32 = if (coord_count == 5) @bitCast(coords[0]) else 0;
    const rect: [4]i32 = if (coord_count >= 4) coords[coord_count - 4 ..][0..4].* else @splat(0);

    // Option keywords until BEGIN/{: STYLE, EXSTYLE, CAPTION, FONT, MENU, CLASS
    var style: u32 = 0;
    var caption: []const u8 = "";
    var font: ?struct { pt: u16, name: []const u8 } = null;
    while (true) {
        skipSeparators(text, i);
        const rest = text[i.*..];
        if (rest.len == 0) break;
        if (rest[0] == '{' or startsWithIgnoreCase(rest, "BEGIN")) {
            i.* += if (rest[0] == '{') 1 else "BEGIN".len;
            break;
        }
        if (startsWithIgnoreCase(rest, "CAPTION")) {
            i.* += "CAPTION".len;
            caption = parseQuotedString(text, i);
        } else if (startsWithIgnoreCase(rest, "STYLE")) {
            i.* += "STYLE".len;
            style = parseStyleExpr(text, i, 0);
        } else if (startsWithIgnoreCase(rest, "EXSTYLE")) {
            i.* += "EXSTYLE".len;
            exstyle = parseStyleExpr(text, i, 0);
        } else if (startsWithIgnoreCase(rest, "FONT")) {
            i.* += "FONT".len;
            skipSpace(text, i);
            const pt = clampU16(readDecimal(text, i));
            skipSeparators(text, i);
            font = .{ .pt = pt, .name = parseQuotedString(text, i) };
        } else for ([_][]const u8{ "MENU", "CLASS", "CHARACTERISTICS", "LANGUAGE", "VERSION" }) |unused| {
            if (startsWithIgnoreCase(rest, unused)) {
                skipLine(text, i);
                break;
            }
        } else skipWord(text, i); // Unknown keyword
    }
    if (font != null) style |= 0x40; // DS_SETFONT

    // DLGTEMPLATE: style(4) exstyle(4) cdit(2) x(2) y(2) cx(2) cy(2)
    out.int(u32, style);
    out.int(u32, exstyle);
    const cdit = out.pos;
    out.int(u16, 0); // set once the controls are counted
    for (rect) |coord| out.int(i16, clampI16(coord));
    out.int(u16, 0); // menu
    out.int(u16, 0); // class
    // Bounded so the header and 16 controls always fit the buffer.
    out.wide(caption[0..@min(caption.len, max_caption_chars)]);
    if (font) |f| {
        out.int(u16, f.pt);
        out.wide(f.name[0..@min(f.name.len, max_control_chars)]);
    }

    var count: u8 = 0;
    while (count < 16 and !atBlockEnd(text, i)) {
        if (parseDialogControl(text, i, out)) count += 1 else skipLine(text, i);
    }
    out.buf[cdit] = count;
    out.alignDword();
}

/// Emits RT_ICON + RT_GROUP_ICON for each `ID ICON "file.ico"` statement, at
/// most 4. Fails when an icon file cannot be read.
fn emitIcons(text: []const u8, out: *Out) error{IconUnreadable}!usize {
    const path_utils = @import("../path_utils.zig");
    const io = @import("../runtime.zig").io();
    var count: usize = 0;
    var i: usize = 0;
    while (count < 4) : (skipLine(text, &i)) {
        skipSpace(text, &i);
        if (i >= text.len) break;
        var pos = i;
        skipWord(text, &pos);
        const name = text[i..pos];
        skipSpace(text, &pos);
        if (!startsWithIgnoreCase(text[pos..], "ICON")) continue;
        var digits: usize = 0;
        const id = if (std.ascii.isDigit(name[0])) readDecimal(name, &digits) else defineLookup(name) orelse continue;
        pos += "ICON".len;
        skipSeparators(text, &pos);
        if (pos >= text.len or text[pos] != '"') continue;
        const ico_path = parseQuotedString(text, &pos);

        var ico_host_buf: [1024]u8 = undefined;
        const ico_host = ico_host_buf[0..path_utils.toHostPath(ico_path, &ico_host_buf)];
        if (ico_host.len == 0) {
            trace.print("RCDLL: cannot resolve icon '{s}'\n", .{ico_path});
            return error.IconUnreadable;
        }
        var ico_file = std.Io.Dir.cwd().openFile(io, ico_host, .{}) catch |err| {
            trace.print("RCDLL: cannot open icon '{s}': {s}\n", .{ ico_host, @errorName(err) });
            return error.IconUnreadable;
        };
        defer ico_file.close(io);
        var ico_data: [8192]u8 = undefined;
        const ico_len = ico_file.readStreaming(io, &.{&ico_data}) catch |err| {
            trace.print("RCDLL: cannot read icon '{s}': {s}\n", .{ ico_host, @errorName(err) });
            return error.IconUnreadable;
        };
        if (ico_len < 22) {
            trace.print("RCDLL: icon '{s}' too short ({d} bytes)\n", .{ ico_host, ico_len });
            return error.IconUnreadable;
        }
        // ICONDIR: reserved(2) type(2) count(2)
        if (std.mem.readInt(u16, ico_data[4..6], .little) == 0) continue;
        // First ICONDIRENTRY (16 bytes at file offset 6):
        // bWidth, bHeight, bColorCount, bReserved, wPlanes(4), wBitCount(6),
        // dwBytesInRes(8), dwImageOffset(12)
        const bytes_in_res = std.mem.readInt(u32, ico_data[14..18], .little);
        const img_off = std.mem.readInt(u32, ico_data[18..22], .little);
        if (@as(usize, img_off) + bytes_in_res > ico_len) continue;
        out.resource(RT_ICON, @intCast(count + 1), ico_data[img_off..][0..@min(bytes_in_res, 4096)]);

        var group_buf: [20]u8 = undefined;
        var group = Out{ .buf = &group_buf };
        group.int(u16, 0); // reserved
        group.int(u16, 1); // type = icon
        group.int(u16, 1); // count
        group.bytes(ico_data[6..8]); // width, height
        group.int(u16, 0); // color count, reserved
        group.bytes(ico_data[10..18]); // planes, bit count, bytes in resource
        group.int(u16, @intCast(count + 1)); // nId -> RT_ICON name
        out.resource(RT_GROUP_ICON, id, &group_buf);
        count += 1;
    }
    return count;
}

/// Parses a double-quoted string starting at `*idx` (which must point at the
/// opening quote). Advances `*idx` past the closing quote. Returns the slice.
fn parseQuotedString(text: []const u8, idx: *usize) []const u8 {
    while (idx.* < text.len and text[idx.*] != '"') idx.* += 1;
    if (idx.* >= text.len) return "";
    const start = idx.* + 1;
    var end = start;
    while (end < text.len and text[end] != '"') end += 1;
    idx.* = if (end < text.len) end + 1 else end;
    return text[start..end];
}

/// Applies an expression of style names and numeric constants to `defaults`:
/// `A | B` adds bits, `NOT A` removes them.
fn parseStyleExpr(text: []const u8, idx: *usize, defaults: u32) u32 {
    var result = defaults;
    while (true) {
        skipSeparators(text, idx);
        var negated = false;
        var bits: u32 = 0;
        while (true) {
            if (idx.* < text.len and std.ascii.isDigit(text[idx.*])) {
                bits = readHexOrDecimal(text, idx);
                break;
            }
            const start = idx.*;
            while (idx.* < text.len and !std.ascii.isWhitespace(text[idx.*]) and text[idx.*] != '|' and text[idx.*] != ',') idx.* += 1;
            const name = text[start..idx.*];
            if (negated or !std.ascii.eqlIgnoreCase(name, "NOT")) {
                bits = styleFromName(name);
                break;
            }
            negated = true;
            skipSpace(text, idx);
        }
        result = if (negated) result & ~bits else result | bits;
        // after a term, continue if the next non-ws char is '|'
        var look = idx.*;
        skipSpace(text, &look);
        if (look >= text.len or text[look] != '|') return result;
        idx.* = look + 1;
    }
}

fn styleFromName(name: []const u8) u32 {
    const table = [_]struct { name: []const u8, val: u32 }{
        .{ .name = "WS_POPUP", .val = 0x80000000 },
        .{ .name = "WS_CHILD", .val = 0x40000000 },
        .{ .name = "WS_MINIMIZE", .val = 0x20000000 },
        .{ .name = "WS_VISIBLE", .val = 0x10000000 },
        .{ .name = "WS_DISABLED", .val = 0x08000000 },
        .{ .name = "WS_CLIPSIBLINGS", .val = 0x04000000 },
        .{ .name = "WS_CLIPCHILDREN", .val = 0x02000000 },
        .{ .name = "WS_MAXIMIZE", .val = 0x01000000 },
        .{ .name = "WS_CAPTION", .val = 0x00C00000 },
        .{ .name = "WS_BORDER", .val = 0x00800000 },
        .{ .name = "WS_DLGFRAME", .val = 0x00400000 },
        .{ .name = "WS_VSCROLL", .val = 0x00200000 },
        .{ .name = "WS_HSCROLL", .val = 0x00100000 },
        .{ .name = "WS_SYSMENU", .val = 0x00080000 },
        .{ .name = "WS_THICKFRAME", .val = 0x00040000 },
        .{ .name = "WS_GROUP", .val = 0x00020000 },
        .{ .name = "WS_TABSTOP", .val = 0x00010000 },
        .{ .name = "DS_MODALFRAME", .val = 0x00000080 },
        .{ .name = "DS_SETFONT", .val = 0x00000040 },
        .{ .name = "DS_CENTER", .val = 0x00000800 },
        .{ .name = "WS_EX_CLIENTEDGE", .val = 0x00000200 },
        .{ .name = "ES_CENTER", .val = 0x0001 },
        .{ .name = "ES_RIGHT", .val = 0x0002 },
        .{ .name = "ES_MULTILINE", .val = 0x0004 },
        .{ .name = "ES_PASSWORD", .val = 0x0020 },
        .{ .name = "ES_AUTOHSCROLL", .val = 0x0080 },
        .{ .name = "ES_READONLY", .val = 0x0800 },
        .{ .name = "SS_CENTER", .val = 0x0001 },
        .{ .name = "SS_RIGHT", .val = 0x0002 },
        .{ .name = "SS_ICON", .val = 0x0003 },
        .{ .name = "SS_BLACKFRAME", .val = 0x0007 },
        .{ .name = "SS_SUNKEN", .val = 0x1000 },
        .{ .name = "BS_DEFPUSHBUTTON", .val = 0x0001 },
        .{ .name = "BS_CHECKBOX", .val = 0x0002 },
        .{ .name = "BS_AUTOCHECKBOX", .val = 0x0003 },
        .{ .name = "BS_RADIOBUTTON", .val = 0x0004 },
        .{ .name = "BS_3STATE", .val = 0x0005 },
        .{ .name = "BS_AUTO3STATE", .val = 0x0006 },
        .{ .name = "BS_GROUPBOX", .val = 0x0007 },
        .{ .name = "BS_AUTORADIOBUTTON", .val = 0x0009 },
        .{ .name = "BS_OWNERDRAW", .val = 0x000B },
        .{ .name = "CBS_DROPDOWN", .val = 0x0002 },
        .{ .name = "CBS_DROPDOWNLIST", .val = 0x0003 },
        .{ .name = "LBS_SORT", .val = 0x0002 },
        .{ .name = "LBS_MULTIPLESEL", .val = 0x0008 },
        .{ .name = "SBS_VERT", .val = 0x0001 },
    };
    for (table) |t| {
        if (std.ascii.eqlIgnoreCase(t.name, name)) return t.val;
    }
    return defineLookup(name) orelse 0;
}

/// Parses one dialog control statement. Returns false if the line is not a
/// known control type; otherwise appends its DLGITEMTEMPLATE to `out`.
fn parseDialogControl(text: []const u8, idx: *usize, out: *Out) bool {
    const WS_CHILD: u32 = 0x40000000;
    const WS_VISIBLE: u32 = 0x10000000;
    const WS_BORDER: u32 = 0x00800000;
    const WS_TABSTOP: u32 = 0x00010000;
    const ctrl_type = struct {
        name: []const u8,
        class_atom: u16,
        base_style: u32,
        has_text: bool = true, // the first arg is quoted (for ICON, a resource id)
    };
    const types = [_]ctrl_type{
        .{ .name = "PUSHBUTTON", .class_atom = 0x0080, .base_style = 0x0000 },
        .{ .name = "DEFPUSHBUTTON", .class_atom = 0x0080, .base_style = 0x0001 },
        .{ .name = "CHECKBOX", .class_atom = 0x0080, .base_style = 0x0002 },
        .{ .name = "AUTOCHECKBOX", .class_atom = 0x0080, .base_style = 0x0003 },
        .{ .name = "RADIOBUTTON", .class_atom = 0x0080, .base_style = 0x0004 },
        .{ .name = "AUTORADIOBUTTON", .class_atom = 0x0080, .base_style = 0x0009 },
        .{ .name = "GROUPBOX", .class_atom = 0x0080, .base_style = 0x0007 },
        .{ .name = "PUSHBOX", .class_atom = 0x0080, .base_style = 0x000A },
        .{ .name = "LTEXT", .class_atom = 0x0082, .base_style = 0x0000 },
        .{ .name = "CTEXT", .class_atom = 0x0082, .base_style = 0x0001 },
        .{ .name = "RTEXT", .class_atom = 0x0082, .base_style = 0x0002 },
        .{ .name = "EDITTEXT", .class_atom = 0x0081, .base_style = 0x0080, .has_text = false },
        .{ .name = "COMBOBOX", .class_atom = 0x0085, .base_style = 0x0002, .has_text = false },
        .{ .name = "LISTBOX", .class_atom = 0x0083, .base_style = 0x0002, .has_text = false },
        .{ .name = "SCROLLBAR", .class_atom = 0x0084, .base_style = 0x0000, .has_text = false },
        .{ .name = "ICON", .class_atom = 0x0082, .base_style = 0x0003 },
    };

    const ct = for (types) |ct| {
        if (startsWithIgnoreCase(text[idx.*..], ct.name)) break ct;
    } else return false;
    const is_icon = std.mem.eql(u8, ct.name, "ICON");
    idx.* += ct.name.len;
    skipSeparators(text, idx);

    var title: union(enum) { text: []const u8, resource: u16 } = .{ .text = "" };
    if (ct.has_text) {
        if (idx.* < text.len and text[idx.*] == '"') {
            title = .{ .text = parseQuotedString(text, idx) };
        } else if (is_icon) {
            title = .{ .resource = @truncate(readDefineOrNumber(text, idx) orelse return false) };
        } else return false;
        skipSeparators(text, idx);
    }

    const id = if (idx.* < text.len and text[idx.*] == '-') blk: {
        idx.* += 1;
        break :blk 0 -% readDecimal(text, idx);
    } else readDefineOrNumber(text, idx) orelse return false;

    var rect: [4]i32 = undefined;
    for (&rect) |*coord| {
        skipSeparators(text, idx);
        coord.* = readSigned(text, idx);
    }

    var style: u32 = WS_CHILD | WS_VISIBLE | ct.base_style;
    // controls are dialog units; WS_BORDER for edit, WS_TABSTOP for buttons
    switch (ct.class_atom) {
        0x0081 => style |= WS_BORDER | WS_TABSTOP, // edit
        0x0080 => style |= WS_TABSTOP, // button
        else => {},
    }
    // The optional style expression modifies those defaults.
    var exstyle: u32 = 0;
    if (skipComma(text, idx)) {
        style = parseStyleExpr(text, idx, style);
        if (skipComma(text, idx)) exstyle = parseStyleExpr(text, idx, 0);
    }

    out.alignDword();
    out.int(u32, style);
    out.int(u32, exstyle);
    for (rect) |coord| out.int(i16, clampI16(coord));
    out.int(u16, @truncate(id));
    out.int(u16, 0xFFFF); // class atom
    out.int(u16, ct.class_atom);
    switch (title) {
        .text => |t| out.wide(t[0..@min(t.len, max_control_chars)]),
        .resource => |resource_id| {
            out.int(u16, 0xFFFF);
            out.int(u16, resource_id);
        },
    }
    out.int(u16, 0); // creation data length
    return true;
}

test "resource compilation preserves output when an icon cannot be loaded" {
    const io = @import("../runtime.zig").io();
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir = dir_buf[0..dir_len];
    const input = try allocator.print("Z:{s}/input.rc", .{dir});
    defer allocator.free(input);
    const output = try allocator.print("{s}/output.res", .{dir});
    defer allocator.free(output);
    try tmp.dir.createDir(io, "directory", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "short.ico", .data = "short" });

    for ([_][]const u8{ "missing.ico", "directory", "short.ico" }) |icon| {
        const source = try allocator.print("STRINGTABLE\nBEGIN\n1, \"hello\"\nEND\n2 ICON \"{s}/{s}\"\n", .{ dir, icon });
        defer allocator.free(source);
        try tmp.dir.writeFile(io, .{ .sub_path = "input.rc", .data = source });
        try tmp.dir.writeFile(io, .{ .sub_path = "output.res", .data = "previous output" });
        try std.testing.expectEqual(@as(i32, 1), compileResources(&.{ "rc", "/fo", output, input }));
        const file = try tmp.dir.openFile(io, "output.res", .{});
        defer file.close(io);
        var contents: [32]u8 = undefined;
        const len = try file.readPositionalAll(io, &contents, 0);
        try std.testing.expectEqualStrings("previous output", contents[0..len]);
    }

    try tmp.dir.writeFile(io, .{ .sub_path = "input.rc", .data = "STRINGTABLE\nBEGIN\n1, \"hello\"\nEND\n" });
    try std.testing.expectEqual(@as(i32, 0), compileResources(&.{ "rc", "/fo", output, input }));
    const file = try tmp.dir.openFile(io, "output.res", .{});
    defer file.close(io);
    var contents: [128]u8 = undefined;
    const len = try file.readPositionalAll(io, &contents, 0);
    try std.testing.expectEqual(@as(usize, 76), len);
    try std.testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, contents[8..12], .little));
    try std.testing.expectEqualSlices(u8, "h\x00e\x00l\x00l\x00o\x00", contents[36..46]);
}

/// Handler callback registration — no-op.
fn rc_handler(a: usize) callconv(w32cc.WINAPI) void {
    _ = a;
    if (trace.enable_tracing) trace.print("RCDLL: Handler() (stub)\n", .{});
}

/// Registers RCDLL.dll functions with the environment.
pub fn register(environment: *env.Environment) !void {
    const m = "RCDLL.dll";
    try environment.addBuiltinExportComptime(m, "RC", rc_main);
    try environment.addBuiltinExportComptime(m, "Handler", rc_handler);
}

/// The data of the first resource in the image `script` compiles to.
fn compileFirst(script: []const u8, out_buf: []u8) ![]const u8 {
    const len = buildResImage(script, out_buf) orelse return error.NoResource;
    const data_len = std.mem.readInt(u32, out_buf[0..4], .little);
    return out_buf[32..len][0..data_len];
}

test "a caption or font name longer than the dialog buffer is cut" {
    const allocator = std.testing.allocator;
    const out_buf = try allocator.alloc(u8, res_capacity);
    defer allocator.free(out_buf);
    const long: [3000]u8 = @splat('x');
    const script = try allocator.print("1 DIALOG 0, 0, 10, 10\nCAPTION \"{s}\"\nFONT 8, \"{s}\"\nBEGIN\nEND\n", .{ long, long });
    defer allocator.free(script);
    const data = try compileFirst(script, out_buf);
    try std.testing.expectEqual(@as(usize, 18 + 4 + 2 * (max_caption_chars + 1) + 2 + 2 * (max_control_chars + 1)), data.len);
}

test "dialog controls take style expressions and icon ids" {
    const allocator = std.testing.allocator;
    const out_buf = try allocator.alloc(u8, res_capacity);
    defer allocator.free(out_buf);
    // Template header: 18 bytes, then empty menu, class and caption.
    const first_item = 24;
    var data = try compileFirst("1 DIALOG 0, 0, 10, 10\nBEGIN\nEDITTEXT 5, 1, 2, 3, 4, ES_READONLY | NOT WS_BORDER | 0x8, WS_EX_CLIENTEDGE\nLTEXT \"a\", 6, 0, 0, 0, 0\nEND\n", out_buf);
    try std.testing.expectEqual(@as(u8, 2), data[8]);
    try std.testing.expectEqual(@as(u32, 0x50010000 | 0x80 | 0x800 | 0x8), std.mem.readInt(u32, data[first_item..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x200), std.mem.readInt(u32, data[first_item + 4 ..][0..4], .little));

    data = try compileFirst("#define IDI_APP 300\n1 DIALOG 0, 0, 10, 10\nBEGIN\nICON IDI_APP, -1, 7, 7, 20, 20\nEND\n", out_buf);
    try std.testing.expectEqual(@as(u8, 1), data[8]);
    // Class atom, then the title as a resource ordinal.
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF, 0x82, 0, 0xFF, 0xFF, 300 & 0xFF, 300 >> 8 }, data[first_item + 18 ..][0..8]);
}

test "menus keep item options at every level and nested popups" {
    const allocator = std.testing.allocator;
    const out_buf = try allocator.alloc(u8, res_capacity);
    defer allocator.free(out_buf);
    const data = try compileFirst("1 MENU BEGIN\nMENUITEM SEPARATOR\nPOPUP \"A\"\nBEGIN\nPOPUP \"B\"\nBEGIN\nMENUITEM \"C\", 7, CHECKED, INACTIVE\nEND\nMENUITEM \"D\", 8\nEND\nMENUITEM \"\x80\", 9, HELP\nEND\n", out_buf);
    const words = [_]u16{
        0, 0, // header
        0x0800,          0,      0, // separator
        MF_POPUP,        'A',    0,
        MF_POPUP,        'B',    0,
        0x000A | MF_END, 7,      'C',
        0,               MF_END, 8,
        'D',             0,      0x4000 | MF_END,
        9,               0x20AC, 0,
    };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&words), data);
}

test "every resource header is aligned" {
    const allocator = std.testing.allocator;
    const out_buf = try allocator.alloc(u8, res_capacity);
    defer allocator.free(out_buf);
    // The first menu's data is 2 bytes short of a DWORD multiple.
    const len = buildResImage("1 MENU BEGIN\nMENUITEM \"ab\", 1\nEND\n2 MENU BEGIN\nMENUITEM \"a\", 1\nEND\n", out_buf).?;
    const first_len = std.mem.readInt(u32, out_buf[0..4], .little);
    try std.testing.expectEqual(@as(u32, 14), first_len);
    try std.testing.expectEqual(@as(u32, 0x20), std.mem.readInt(u32, out_buf[32 + 16 + 4 ..][0..4], .little));
    try std.testing.expectEqual(@as(usize, 0), len % 4);
}
