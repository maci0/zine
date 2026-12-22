const std = @import("std");
const builtin = @import("builtin");
const package_version = @import("build.zig.zon").version;

/// Where a system FLTK 1.3 keeps its headers and libraries.
const FltkLayout = struct {
    include_dir: []const u8,
    /// null: the libraries are on the default linker search path.
    lib_dir: ?[]const u8,
};

/// Probed in order. Arch installs the 1.3 series beside 1.4 under fltk1.3/;
/// Debian and Ubuntu (libfltk1.3-dev) put FL/ straight into /usr/include.
/// Built from the host separator so the strings stay valid paths if the
/// build host ever stops being POSIX (the paths are host paths, probed
/// with accessAbsolute; "/" on POSIX only, by accident of Unix).
const usr_include = "/usr" ++ std.fs.path.sep_str ++ "include";
const fltk_layouts = [_]FltkLayout{
    .{ .include_dir = usr_include ++ std.fs.path.sep_str ++ "fltk1.3", .lib_dir = "/usr" ++ std.fs.path.sep_str ++ "lib" ++ std.fs.path.sep_str ++ "fltk1.3" },
    .{ .include_dir = usr_include, .lib_dir = null },
};

const fltk_missing_message = "FLTK 1.3 headers not found under " ++ usr_include ++ std.fs.path.sep_str ++ "fltk1.3" ++ std.fs.path.sep_str ++ "FL or " ++ usr_include ++ std.fs.path.sep_str ++ "FL. " ++
    "Install the system FLTK 1.3 packages: libfltk1.3-dev libx11-dev libxext-dev libxft-dev " ++
    "libfontconfig1-dev libxinerama-dev libxcursor-dev libxrender-dev libxfixes-dev";

/// The first layout whose FL/Fl.H exists AND whose Enumerations.H declares
/// the 1.3 series (FL_MAJOR_VERSION 1 / FL_MINOR_VERSION 3). /usr/include, which
/// holds both candidates, is a configure dependency, so installing the headers
/// invalidates a cached configuration that found none. A missing directory
/// cannot be one: the configure phase fails on it. Without the series check a
/// host carrying only FLTK 1.4 in /usr/include links 1.4 while the missing
/// message, the -Dfltk SBOM fallback and every doc claim 1.3.
fn findFltk(b: *std.Build) ?FltkLayout {
    std.Io.Dir.accessAbsolute(b.graph.io, usr_include, .{}) catch return null;
    b.dependOnDirectoryMetadata(b.graph.cwdRelativePath(usr_include));
    for (fltk_layouts) |layout| {
        const header = b.pathJoin(&.{ layout.include_dir, "FL", "Fl.H" });
        std.Io.Dir.accessAbsolute(b.graph.io, header, .{}) catch continue;
        if (!isFltk13(b, layout)) continue;
        return layout;
    }
    return null;
}

/// Whether the layout's Enumerations.H declares the 1.3 series. A layout
/// whose version does not parse counts as not-1.3: fltkVersion below then
/// stays the sole reporter for the selected layout, and findFltk's caller
/// fails configure on the missing-headers message instead of linking a
/// library no version check ever saw.
fn isFltk13(b: *std.Build, layout: FltkLayout) bool {
    const header_path = b.pathJoin(&.{ layout.include_dir, "FL", "Enumerations.H" });
    b.dependOnFileContents(b.graph.cwdRelativePath(header_path));
    const file = std.Io.Dir.openFileAbsolute(b.graph.io, header_path, .{}) catch return false;
    defer file.close(b.graph.io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(b.graph.io, &buf);
    const source = reader.interface.allocRemaining(b.allocator, .limited(64 << 10)) catch return false;
    defer b.allocator.free(source);
    const major = headerDefineValue(source, "FL_MAJOR_VERSION") orelse return false;
    const minor = headerDefineValue(source, "FL_MINOR_VERSION") orelse return false;
    const patch = headerDefineValue(source, "FL_PATCH_VERSION") orelse return false;
    _ = patch;
    return major == 1 and minor == 3;
}

/// The exact FLTK version the found headers declare, as "major.minor.patch",
/// or null when the header does not parse. The SBOM names this exact version
/// instead of the 1.3 series the probe accepts: CI pins 1.3.8-6.1build2, so a
/// series-only entry would describe a different library on every other host.
/// The header is a configure dependency, so installing a different FLTK
/// invalidates a cached configuration the way findFltk's directory does. A
/// found layout whose version does not parse fails configure: addSbom would
/// otherwise record the "1.3" series fallback for a library it could not
/// version, shipping an inventory that describes every 1.3 host identically
/// while the bytes differ.
fn fltkVersion(b: *std.Build, layout: FltkLayout) ?[]const u8 {
    const header_path = b.pathJoin(&.{ layout.include_dir, "FL", "Enumerations.H" });
    b.dependOnFileContents(b.graph.cwdRelativePath(header_path));
    const file = std.Io.Dir.openFileAbsolute(b.graph.io, header_path, .{}) catch return null;
    defer file.close(b.graph.io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(b.graph.io, &buf);
    const source = reader.interface.allocRemaining(b.allocator, .limited(64 << 10)) catch return null;
    defer b.allocator.free(source);
    const major = headerDefineValue(source, "FL_MAJOR_VERSION") orelse return null;
    const minor = headerDefineValue(source, "FL_MINOR_VERSION") orelse return null;
    const patch = headerDefineValue(source, "FL_PATCH_VERSION") orelse return null;
    return std.fmt.allocPrint(b.allocator, "{d}.{d}.{d}", .{ major, minor, patch }) catch null;
}

fn headerDefineValue(source: []const u8, name: []const u8) ?u32 {
    // Runtime concat: the macro names are call-site literals, but finding
    // one inside the header text is a runtime search, so build the needle
    // with the allocator-independent mem.print into a stack buffer.
    var needle_buf: [64]u8 = undefined;
    const needle = std.mem.print(&needle_buf, "#define {s}", .{name}) catch return null;
    const at = std.mem.find(u8, source, needle) orelse return null;
    var rest = source[at + needle.len ..];
    rest = std.mem.trimStart(u8, rest, " \t");
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

/// The exact Wasmer version the preflighted C-API header declares, as
/// "major.minor.patch", or null when it carries no WASMER_VERSION triple.
/// Upstream wasmer.h has carried WASMER_VERSION_MAJOR/MINOR/PATCH since the
/// C API's first releases, and the SBOM names this exact version instead of
/// a versionless component: a scanner cannot match a CVE against a component
/// with no version, so a versionless -Dhost inventory silently opts out of
/// vulnerability matching. The header is a configure dependency, so
/// installing a different Wasmer invalidates a cached configuration the way
/// fltkVersion's header does.
fn wasmerVersion(b: *std.Build, header_path: []const u8) ?[]const u8 {
    b.dependOnFileContents(b.graph.cwdRelativePath(header_path));
    const file = std.Io.Dir.openFileAbsolute(b.graph.io, header_path, .{}) catch return null;
    defer file.close(b.graph.io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(b.graph.io, &buf);
    const source = reader.interface.allocRemaining(b.allocator, .limited(64 << 10)) catch return null;
    defer b.allocator.free(source);
    const major = headerDefineValue(source, "WASMER_VERSION_MAJOR") orelse return null;
    const minor = headerDefineValue(source, "WASMER_VERSION_MINOR") orelse return null;
    const patch = headerDefineValue(source, "WASMER_VERSION_PATCH") orelse return null;
    return std.fmt.allocPrint(b.allocator, "{d}.{d}.{d}", .{ major, minor, patch }) catch null;
}

/// A directory holding only the layout's FL/. Putting /usr/include itself on
/// the path (the Debian layout) would put the host's libc headers ahead of
/// the ones Zig supplies for the target.
fn fltkIncludeDir(b: *std.Build, layout: FltkLayout) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    _ = wf.addCopyDirectory(b.graph.cwdRelativePath(b.pathJoin(&.{ layout.include_dir, "FL" })), "FL", .{});
    return wf.getDirectory();
}

// One warning set for src/gui/fltk_bridge.cpp, shared by the -Dfltk
// executable and the gate's check-cxx step: a check that runs in one and not
// the other means a warning can merge while the gate stays green. The FLTK
// headers reach the compiler as a system include, so their own warnings do
// not fail either compile.
//
// -Weverything is the whole clang set rather than the handful -Wall names,
// and the suppressions below are exactly the warnings the bridge does not yet
// compile clean under. -Wsign-conversion and the two implicit float
// conversions it implies fire in the font table lookup and the input
// replace; -Wold-style-cast is every C cast in the file;
// -Wunsafe-buffer-usage flags the pointer arithmetic the pixel blits are
// written as. -Wpadded is struct layout noise and -Wc++98-compat rejects
// the C++11 this file is pinned to. Drop a suppression when its findings
// are fixed, not before. The pre-c++14/17-compat, missing-prototypes,
// conversion, double-promotion and float-conversion suppressions were
// dropped: compiling without each is clean. The
// implicit-int-float-conversion suppression was dropped as subsumed by
// -Wno-implicit-float-conversion here. -Wused-but-marked-unused is
// not a finding in this file: glibc's clang _FORTIFY_SOURCE wrappers
// (bits/stdio2.h) are static __attribute__((__unused__)), so every
// fortified snprintf call trips it under the gate's build (verified:
// dropping it fails check-cxx with 12 errors on those wrappers, even
// though a bare zig c++ probe without fortify stays clean).
// -Wno-gcc-install-dir-libstdcxx silences a clang driver notice about
// which host GCC directory would be preferred, not a source finding;
// -Werror would otherwise promote it before any source is read.
// -Wdate-time is named explicitly although -Weverything already enables
// it: the shipped -Dfltk exe is the coarser gate besides check-cxx, and a
// `__DATE__`/`__TIME__` use must fail by name in both instead of by a
// warning-set side effect a future suppression could lift. The bridge
// carries checkout and toolchain paths in its DWARF and type strings
// (DW_AT_comp_dir, absolute libcxx headers), so every shipped compile
// names prefix maps stripping them; a debug (-O0) compile is exempt
// like the other artifacts, whose debug DWARF is path-dependent by
// design (see the `strip` notes on the native exes).
const fltk_bridge_cxx_flags = [_][]const u8{
    "-std=c++11",
    // -Wdate-time below names the reproducibility guard; it appears once.
    // _FORTIFY_SOURCE needs optimization to wrap the fortified libc calls
    // (glibc disables it at -O0); level 2 is the widely deployed setting.
    // A debug (-O0) compile simply compiles without the wrappers.
    "-D_FORTIFY_SOURCE=2",
    // Reproducibility: -Wdate-time turns any __DATE__/__TIME__ expansion in
    // the bridge into a warning (fatal under -Werror) instead of a wall-clock
    // stamp in the shipped FLTK executable. -ffile-prefix-map cannot name the
    // checkout here (this list is comptime and shared with check-cxx), so the
    // reproducible gate's stripped shipped artifacts remain the guard for
    // path leakage from this TU; do not add a per-build map without removing
    // the shared-list design.
    "-Wdate-time",
    "-fno-exceptions",
    "-Werror",
    "-Weverything",
    "-Wno-gcc-install-dir-libstdcxx",
    "-Wno-c++98-compat",
    "-Wno-padded",
    "-Wno-old-style-cast",
    "-Wno-unsafe-buffer-usage",
    "-Wno-sign-conversion",
    "-Wno-implicit-float-conversion",
    "-Wno-used-but-marked-unused",
};

comptime {
    if (!std.mem.eql(u8, package_version, @import("src/version.zig").string)) {
        @compileError("build.zig.zon version must match src/version.zig");
    }
    // Exact toolchain pin, enforced by the build itself so a bare
    // `zig build` cannot silently ship bytes a patch release produced.
    // `.minimum_zig_version` is only Zig's floor; tests/check.sh already
    // refuses any other version, and this makes the same refusal hold
    // outside the gate. Bump the zon field to move the project forward.
    if (!std.mem.eql(u8, builtin.zig_version_string, @import("build.zig.zon").minimum_zig_version)) {
        @compileError("zig " ++ builtin.zig_version_string ++ " cannot build this tree; install zig " ++ @import("build.zig.zon").minimum_zig_version ++ " (see build.zig.zon)");
    }
}

/// Counts the test declarations (`test "name" {`, anonymous `test {`, and
/// `test decl {`) under src/ that a `-Dtest-filter` would select, and reports
/// the total found. A filter that matches nothing is
/// otherwise a green build that ran no tests, after a full compile: the build
/// runner reports "run test success" with no test count, so only a
/// contributor re-reading their own filter spelling catches it.
///
/// Zig matches the filter against the qualified test name, which spells the
/// source path with dots and without the extension: `x86.decoder` selects the
/// tests in src/x86/decoder.zig, while `x86/decoder` and `log.zig` select
/// nothing named, silently. Each declaration is therefore matched against its
/// full qualified name (`<dotted path>.test.<name>`, or
/// `<dotted path>.decltest.<decl>` for `test decl`), not against the raw line:
/// a substring that occurs only before `test` in the line (`test` itself, or
/// leading whitespace) must not count. Anonymous `test {` declarations get a
/// synthetic name the compiler assigns (`<dotted path>.test_<n>`, in file
/// order) and always run under any filter, so they count as matched for every
/// filter, including one that names a different test or matches nothing:
/// filtering never excludes them (verified against `zig test` on this pinned
/// toolchain). They also mean a filter matching nothing still runs them, so
/// this check cannot promise a filtered run executed zero tests, only that
/// it selected at least one named test or an anonymous one.
///
/// The scan covers every file in src/ rather than the ones src/test_root.zig
/// reaches, which can only over-count: a filter that matches here matches a
/// reachable test, so the check fires only when the compiler would have run
/// nothing. A scan that finds no declarations at all, or hits an unreadable
/// file, reports the total as inconclusive (0) rather than failing, so a
/// change to the declaration syntax cannot turn this into a gate failure and
/// an unreadable file cannot read as "this filter matches nothing".
/// What a trimmed line opens, when it opens a test block: `test "name" {`,
/// anonymous `test {`, or `test decl {`. Null for anything else, including a
/// bare `test` prefix (an identifier starting with those letters).
const TestDeclKind = enum { named, anonymous, decl };

fn testDeclKind(rest: []const u8) ?TestDeclKind {
    if (!std.mem.startsWith(u8, rest, "test")) return null;
    const after = rest["test".len..];
    if (after.len == 0) return null;
    const c = after[0];
    if (c == '{') return .anonymous;
    if (c != ' ' and c != '\t') return null;
    const trimmed = std.mem.trimStart(u8, after, " \t");
    if (trimmed.len == 0) return null;
    if (trimmed[0] == '{') return .anonymous;
    if (trimmed[0] == '"') {
        if (std.mem.indexOfScalar(u8, trimmed[1..], '"') == null) return null;
        return .named;
    }
    if (!(std.ascii.isAlphabetic(trimmed[0]) or trimmed[0] == '_')) return null;
    var i: usize = 1;
    while (i < trimmed.len and (std.ascii.isAlphanumeric(trimmed[i]) or trimmed[i] == '_' or trimmed[i] == '.')) i += 1;
    const tail = std.mem.trimStart(u8, trimmed[i..], " \t");
    if (tail.len == 0 or tail[0] != '{') return null;
    return .decl;
}

/// The qualified name Zig hands the filter for one declaration, allocated
/// from `gpa`: `<dotted>.test.<name>`, `<dotted>.decltest.<decl>`, or
/// `<dotted>.test_<anon_index>` for an anonymous test. Null when the name
/// cannot be read back (an unterminated string, which isTestDecl already
/// rejects, or OOM); the caller then counts it as unmatched rather than
/// guessing, except that anonymous tests match unconditionally anyway.
fn qualifiedTestName(gpa: std.mem.Allocator, dotted: []const u8, kind: TestDeclKind, anon_index: usize, rest: []const u8) ?[]u8 {
    switch (kind) {
        .anonymous => return std.fmt.allocPrint(gpa, "{s}.test_{d}", .{ dotted, anon_index }) catch null,
        .named => {
            const after = std.mem.trimStart(u8, rest["test".len..], " \t");
            const name = after[1..];
            const close = std.mem.indexOfScalar(u8, name, '"') orelse return null;
            return std.fmt.allocPrint(gpa, "{s}.test.{s}", .{ dotted, name[0..close] }) catch null;
        },
        .decl => {
            const after = std.mem.trimStart(u8, rest["test".len..], " \t");
            var i: usize = 0;
            while (i < after.len and (std.ascii.isAlphanumeric(after[i]) or after[i] == '_' or after[i] == '.')) i += 1;
            return std.fmt.allocPrint(gpa, "{s}.decltest.{s}", .{ dotted, after[0..i] }) catch null;
        },
    }
}

fn testFilterMatches(b: *std.Build, filter: []const u8) struct { matched: usize, total: usize } {
    const io = b.graph.io;
    const gpa = b.allocator;
    b.dependOnDirectoryContents(b.path("src"));
    var matched: usize = 0;
    var total: usize = 0;
    var src = b.root.openDir(io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("warning: -Dtest-filter={s} check inconclusive: cannot open src/: {t}\n", .{ filter, err });
        return .{ .matched = 0, .total = 0 };
    };
    defer src.close(io);
    var walker = src.walk(gpa) catch |err| {
        std.debug.print("warning: -Dtest-filter={s} check inconclusive: cannot walk src/: {t}\n", .{ filter, err });
        return .{ .matched = 0, .total = 0 };
    };
    while (walker.next(io) catch |err| {
        std.debug.print("warning: -Dtest-filter={s} check inconclusive after {d} tests scanned: {t}\n", .{ filter, total, err });
        return .{ .matched = matched, .total = total };
    }) |entry| {
        if (entry.kind == .directory) b.dependOnDirectoryContents(b.path(b.pathJoin(&.{ "src", entry.path })));
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        b.dependOnFileContents(b.path(b.pathJoin(&.{ "src", entry.path })));
        const source = src.readFileAlloc(io, entry.path, gpa, .limited(4 << 20)) catch |err| {
            std.debug.print("warning: -Dtest-filter={s} check inconclusive: unreadable file {s}: {t}\n", .{ filter, entry.path, err });
            return .{ .matched = 0, .total = 0 };
        };
        defer gpa.free(source);

        // The path as it precedes a declared name: separators become dots and
        // the extension is dropped.
        const dotted = gpa.dupe(u8, entry.path[0 .. entry.path.len - ".zig".len]) catch |err| {
            std.debug.print("warning: -Dtest-filter={s} check inconclusive after {d} tests scanned: {t}\n", .{ filter, total, err });
            return .{ .matched = matched, .total = total };
        };
        defer gpa.free(dotted);
        for (dotted, 0..) |c, i| {
            if (c == '/') dotted[i] = '.';
        }

        var lines = std.mem.splitScalar(u8, source, '\n');
        var anon_index: usize = 0;
        while (lines.next()) |line| {
            const rest = std.mem.trimStart(u8, line, " \t");
            const kind = testDeclKind(rest) orelse continue;
            total += 1;
            // Anonymous tests always run (see the note above), so they match
            // every filter; assign their synthetic index in file order,
            // which is the order the compiler numbers them.
            if (kind == .anonymous) {
                matched += 1;
                anon_index += 1;
                continue;
            }
            const qualified = qualifiedTestName(gpa, dotted, kind, anon_index, rest) orelse continue;
            defer gpa.free(qualified);
            if (std.mem.find(u8, qualified, filter) != null) matched += 1;
        }
    }
    return .{ .matched = matched, .total = total };
}

/// The x86_64 target the FLTK bridge compiles for: the system FLTK libraries
/// require the host glibc symbol version.
fn fltkQuery(b: *std.Build) std.Target.Query {
    var query = queryForArch(.x86_64, null);
    query.glibc_version = b.graph.host.result.os.versionRange().gnuLibCVersion();
    return query;
}

fn queryForArch(arch: std.Target.Cpu.Arch, os_override: ?std.Target.Os.Tag) std.Target.Query {
    if (os_override) |os_tag| {
        if (os_tag == .macos and (arch == .aarch64 or arch == .x86_64)) {
            return .{ .cpu_arch = arch, .os_tag = .macos };
        }
    }
    return switch (arch) {
        .x86 => blk: {
            // Disable SIMD to match legacy 32-bit x86 target and avoid stack alignment
            // issues with Win32 binaries expecting 4-byte aligned stacks.
            const features = std.Target.x86.Feature;
            var disabled_features = std.Target.Cpu.Feature.Set.empty;
            disabled_features.addFeature(@backingInt(features.sse));
            disabled_features.addFeature(@backingInt(features.sse2));
            disabled_features.addFeature(@backingInt(features.avx));
            disabled_features.addFeature(@backingInt(features.avx2));

            break :blk std.Target.Query{
                .cpu_arch = .x86,
                .os_tag = .linux,
                // glibc, matching the x86_64 query below: Zig's default
                // musl ABI gives a dynamic binary needing
                // /lib/ld-linux.so.2's musl twin, absent on glibc hosts.
                // The static link still serves musl hosts.
                .abi = .gnu,
                .cpu_model = .{ .explicit = &std.Target.x86.cpu.pentium },
                .cpu_features_sub = disabled_features,
            };
        },
        .x86_64 => .{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            // glibc: the FLTK backend links system (glibc) shared libraries.
            // Zig's default musl ABI would produce a dynamic binary needing
            // /lib/ld-musl-x86_64.so.1, which is absent on glibc hosts.
            .abi = .gnu,
        },
        .wasm32 => .{
            .cpu_arch = .wasm32,
            .os_tag = .wasi,
        },
        .wasm64 => .{
            .cpu_arch = .wasm64,
            .os_tag = .wasi,
        },
        .aarch64 => .{
            .cpu_arch = .aarch64,
            .os_tag = .macos,
        },
        else => @panic("Unsupported architecture. Use x86, x86_64, aarch64, wasm32, or wasm64."),
    };
}

fn nameForArch(arch: std.Target.Cpu.Arch, os_tag: std.Target.Os.Tag) []const u8 {
    if (os_tag == .macos and arch == .x86_64) return "zine.x86_64-macos";
    return switch (arch) {
        .x86 => "zine.x86",
        .x86_64 => "zine.x86_64",
        .wasm32 => "zine.wasm32",
        .wasm64 => "zine.wasm64",
        .aarch64 => "zine.aarch64",
        else => "zine",
    };
}

/// `-ffile-prefix-map`/`-fdebug-prefix-map` arguments mapping the checkout
/// and the toolchain lib dir to `.`, for the C/C++ translation units Zig's
/// linker does not strip the way it strips the native exes. Both spellings
/// of the checkout are mapped: the compiler records the logical `$PWD`
/// (a symlinked checkout path) in DWARF, while the build runner's paths
/// are physical, so mapping only one spelling leaves the other in the
/// bytes (verified on this pinned toolchain: a physical map alone does
/// not rewrite a logical comp_dir, both maps together do). The lib dir
/// comes from `zig env`'s own report shape (`b.graph.zig_exe`'s parent's
/// `lib/`); an unresolvable spelling is skipped rather than failing a
/// build whose artifacts strip anyway. Caller frees the slice and
/// strings. A debug compile needs no maps (its DWARF is path-dependent
/// by design, see the `strip` notes), so the caller gates on optimize.
fn prefixMapFlags(b: *std.Build) []const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    errdefer flags.deinit(b.allocator);
    var seen: std.StringHashMap(void) = .init(b.allocator);
    defer seen.deinit();
    const add_map = struct {
        fn addMap(allocator: std.mem.Allocator, out: *std.ArrayList([]const u8), dedup: *std.StringHashMap(void), old: []const u8) !void {
            if (old.len == 0) return;
            const key = try std.fmt.allocPrint(allocator, "-ffile-prefix-map={s}=.", .{old});
            defer allocator.free(key);
            if (dedup.contains(key)) return;
            try dedup.put(key, {});
            try out.append(allocator, try allocator.dupe(u8, key));
            try out.append(allocator, try std.fmt.allocPrint(allocator, "-fdebug-prefix-map={s}=.", .{old}));
            try out.append(allocator, try std.fmt.allocPrint(allocator, "-fmacro-prefix-map={s}=.", .{old}));
        }
    }.addMap;
    // Physical checkout: realpath of the build root.
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (std.Io.Dir.cwd().realPathFile(b.graph.io, ".", &buf)) |len| {
        if (len > 0) add_map(b.allocator, &flags, &seen, buf[0..len]) catch {};
    } else |_| {}
    // Logical checkout: `$PWD`, which clang prefers for DW_AT_comp_dir
    // when it still names this directory. Validated against the physical
    // path so a stale `$PWD` from another directory maps nothing.
    if (b.graph.environ_map.get("PWD")) |pwd| {
        if (pwd.len > 0 and std.fs.path.isAbsolute(pwd)) {
            var pbuf: [std.posix.PATH_MAX]u8 = undefined;
            if (std.Io.Dir.realPathFileAbsolute(b.graph.io, pwd, &pbuf)) |plen| {
                const real = pbuf[0..plen];
                var rbuf: [std.posix.PATH_MAX]u8 = undefined;
                var same = false;
                if (std.Io.Dir.cwd().realPathFile(b.graph.io, ".", &rbuf)) |rlen| {
                    same = std.mem.eql(u8, real, rbuf[0..rlen]);
                } else |_| {}
                if (same) add_map(b.allocator, &flags, &seen, pwd) catch {};
            } else |_| {}
        }
    }
    // Toolchain lib dir: the parent of the zig executable's directory is
    // the install root; its `lib/` holds the stdlib and libcxx headers
    // absolute paths reach into DWARF and type strings.
    if (std.fs.path.dirname(b.graph.zig_exe)) |zig_dir| {
        if (std.fs.path.dirname(zig_dir)) |install_root| {
            const lib_dir = b.pathJoin(&.{ install_root, "lib" });
            add_map(b.allocator, &flags, &seen, lib_dir) catch {};
        }
    }
    return flags.toOwnedSlice(b.allocator) catch &.{};
}

fn addNativeExe(
    b: *std.Build,
    arch: std.Target.Cpu.Arch,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    toml_mod: *std.Build.Module,
    fltk: ?FltkLayout,
    embed_stubs: bool,
    web_assets: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const exe = b.addExecutable(.{
        .name = nameForArch(arch, target.result.os.tag),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = false,
            .imports = &.{
                .{ .name = "toml", .module = toml_mod },
            },
        }),
    });

    // DWARF records absolute source paths (DW_AT_comp_dir) and absolute
    // toolchain paths for std, so an unstripped artifact differs per
    // checkout directory and per host. Debug builds keep them.
    exe.root_module.strip = optimize != .debug;

    // Move the host binary to a high address so the low address
    // space (0x00400000+) is free for guest Win32 PEs.
    // On x86: 0x70000000 (same approach Wine uses)
    // On x86_64: 0x70000000 (same as x86, within the low 4GB for MAP_32BIT compat)
    // On macOS: Mach-O reserves the low 4GB (__PAGEZERO) and runs the guest
    // through the software interpreter, so no custom image_base is set.
    if (target.result.os.tag == .linux) {
        exe.image_base = 0x70000000;
    } else if (target.result.os.tag == .macos) {
        exe.root_module.link_libc = true;
    }

    // FLTK native GUI backend (optional). Originally x86-only because the
    // bridge targets the 32-bit build, but the x86_64 compat build links the
    // same C++ bridge against the system FLTK libs fine — and on 64-bit-only
    // hosts (no i386 FLTK packages) that is the only way to get the FLTK UI.
    if (fltk) |layout| {
        // shortcut: use the supported translation step; switch to the translate-c package before Zig 0.18.
        const bridge = b.addTranslateC(.{ .root_source_file = b.path("src/gui/fltk_bridge.h"), .target = target, .optimize = optimize });
        exe.root_module.addImport("fltk_bridge", bridge.createModule());
        // Shipped modes strip the Zig side but not the C++ TU's DWARF/type
        // strings, so the bridge needs its prefix maps whenever the exe
        // strips; a debug exe keeps paths by design.
        const bridge_flags = blk: {
            if (optimize == .debug) break :blk &fltk_bridge_cxx_flags;
            var combined: std.ArrayList([]const u8) = .empty;
            combined.appendSlice(b.allocator, &fltk_bridge_cxx_flags) catch break :blk &fltk_bridge_cxx_flags;
            combined.appendSlice(b.allocator, prefixMapFlags(b)) catch {};
            break :blk combined.toOwnedSlice(b.allocator) catch &fltk_bridge_cxx_flags;
        };
        exe.root_module.addCSourceFile(.{
            .file = b.path("src/gui/fltk_bridge.cpp"),
            .flags = bridge_flags,
        });
        exe.root_module.addIncludePath(b.path("src/gui"));
        exe.root_module.addSystemIncludePath(fltkIncludeDir(b, layout));
        if (layout.lib_dir) |dir| exe.root_module.addLibraryPath(b.graph.cwdRelativePath(dir));
        exe.root_module.addLibraryPath(b.graph.cwdRelativePath("/usr" ++ std.fs.path.sep_str ++ "lib"));
        // Debian/Ubuntu multiarch: system libs live in /usr/lib/<triplet>,
        // not /usr/lib. Probe each triplet the FLTK target could need
        // (x86_64 for the 64-bit bridge, i386 for the 32-bit exe) and add
        // only those present, so Arch's /usr/lib layout gains no bogus path.
        inline for ([_][]const u8{ "x86_64-linux-gnu", "i386-linux-gnu" }) |triplet| {
            const multiarch_lib = "/usr" ++ std.fs.path.sep_str ++ "lib" ++ std.fs.path.sep_str ++ triplet;
            if (std.Io.Dir.accessAbsolute(b.graph.io, multiarch_lib, .{})) |_| {
                exe.root_module.addLibraryPath(b.graph.cwdRelativePath(multiarch_lib));
            } else |_| {}
        }
        exe.root_module.linkSystemLibrary("fltk", .{});
        exe.root_module.linkSystemLibrary("fltk_images", .{});
        exe.root_module.linkSystemLibrary("X11", .{});
        exe.root_module.linkSystemLibrary("Xext", .{});
        exe.root_module.linkSystemLibrary("Xft", .{});
        exe.root_module.linkSystemLibrary("fontconfig", .{});
        exe.root_module.linkSystemLibrary("Xinerama", .{});
        exe.root_module.linkSystemLibrary("Xcursor", .{});
        exe.root_module.linkSystemLibrary("Xrender", .{});
        exe.root_module.linkSystemLibrary("Xfixes", .{});
        exe.root_module.linkSystemLibrary("pthread", .{});
        exe.root_module.link_libc = true;
        exe.root_module.link_libcpp = true;
        // Linking libc turns on stack canaries, read from fs:0x28. Host code
        // runs with FS on the guest TEB after setupFS, so every canary check
        // spanning the switch fails. The static build has none either.
        exe.root_module.stack_protector = false;
    }

    const options = b.addOptions();
    options.addOption(bool, "use_fltk", fltk != null);
    options.addOption(bool, "enable_browser_ui", false);
    options.addOption(bool, "embed_stubs", embed_stubs);
    exe.root_module.addOptions("build_options", options);
    exe.root_module.addOptions("web_assets", web_assets);

    return exe;
}

fn addWasmExe(
    b: *std.Build,
    arch: std.Target.Cpu.Arch,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    toml_mod: *std.Build.Module,
    embed_stubs: bool,
    enable_jit_host: bool,
    enable_browser_ui: bool,
) *std.Build.Step.Compile {
    const wasm_lib = b.addExecutable(.{
        .name = nameForArch(arch, target.result.os.tag),
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm_main.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = true,
            .imports = &.{
                .{ .name = "toml", .module = toml_mod },
            },
        }),
    });
    // Same reason as the native exes: keep checkout and toolchain paths
    // out of the installed module.
    wasm_lib.root_module.strip = optimize != .debug;
    wasm_lib.rdynamic = true;
    wasm_lib.initial_memory = 256 * 1024 * 1024;
    wasm_lib.max_memory = 2 * 1024 * 1024 * 1024;
    wasm_lib.export_memory = true;

    const wasm_options = b.addOptions();
    wasm_options.addOption(bool, "use_fltk", false);
    wasm_options.addOption(bool, "enable_jit_host", enable_jit_host);
    wasm_options.addOption(bool, "enable_browser_ui", enable_browser_ui);
    wasm_options.addOption(bool, "embed_stubs", embed_stubs);
    wasm_lib.root_module.addOptions("build_options", wasm_options);

    return wasm_lib;
}

// The web UI assets the build embeds, in the order their bytes are produced.
// The list, and what each entry is, live with the server that serves them.
const web_asset_list = @import("src/gui/web_asset_paths.zig");

/// "/win2k.css" carrying its content digest: "/win2k-<64 hex>.css".
fn hashedAssetUrl(allocator: std.mem.Allocator, name: []const u8, digest: [32]u8) ![]u8 {
    const ext = std.fs.path.extension(name);
    const stem = name[0 .. name.len - ext.len];
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.print("/{s}-{s}{s}", .{ stem, hex, ext });
}

/// A digested asset another one names by URL, and the name to write in its
/// place.
const DigestReference = struct {
    path: []const u8,
    url: []const u8,
};

/// The absolute form is rewritten first, so the bare pass cannot match the
/// path inside a URL the absolute pass already produced. Nothing else changes:
/// a digested URL still names the same asset, and its content is unchanged, so
/// a build with no edit serves the same names and the caches hold.
fn rewriteReference(allocator: std.mem.Allocator, content: []const u8, reference: DigestReference) ![]const u8 {
    const absolute_path = try allocator.print("/{s}", .{reference.path});
    const absolute = try replaceAll(allocator, content, absolute_path, reference.url);
    return replaceAll(allocator, absolute, reference.path, reference.url);
}

fn replaceAll(allocator: std.mem.Allocator, content: []const u8, needle: []const u8, replacement: []const u8) ![]const u8 {
    if (std.mem.find(u8, content, needle) == null) return content;
    return std.mem.replaceOwned(u8, allocator, content, needle, replacement);
}

/// The bytes an embedded text asset is served as: the source with its comments
/// removed. Comments are the largest single block of bytes on the critical path
/// that no visitor executes -- about half the stylesheet's compressed size and
/// a quarter of the script's -- so they are deleted here rather than in the
/// source files, which keep their explanations for the next reader. Only the
/// embedded copy is stripped: the disk branch in `web_ui.zig` serves the source
/// as written, so a build never changes what a checkout serves by path.
///
/// A stripper that could not tell a comment from a string would corrupt the
/// asset it is trying to shrink, so both walks track string, template and
/// (for script) regex context and copy those spans verbatim; a `//` or `/*`
/// inside one is data, not a comment. Anything the walk cannot classify is
/// copied through unchanged, which costs bytes but never changes meaning.
fn strippedAsset(allocator: std.mem.Allocator, path: []const u8, content: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, path, ".css")) return collapseLeadingWhitespace(allocator, try stripCssComments(allocator, content));
    if (std.mem.endsWith(u8, path, ".js")) return collapseLeadingWhitespace(allocator, try stripJsComments(allocator, content));
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".svg")) return collapseLeadingWhitespace(allocator, try stripHtmlComments(allocator, content));
    return content;
}

/// Collapse each line's leading spaces to nothing, and drop lines that held
/// only spaces (the blank lines the comment strippers leave where a comment
/// stood). Runs only on the comment-stripped copy, whose strippers already
/// copied every string, template and regex span verbatim but left the
/// indentation they walked past: in the stripped bytes no line begins inside
/// such a span (a span that does cannot occur: quoted strings end at their
/// newline and the assets' template literals are single-line; the document
/// has no `<pre>` or `<textarea>` content whose leading spaces render, and
/// the SVG favicon has no `<text>`), so
/// leading spaces are pure layout. A whitespace-only line's newline can go
/// with it without joining two tokens: the previous line's own newline is
/// kept, so at most one newline separates the neighbours, which is the
/// ASI-safe count for the script, ample whitespace for the stylesheet, and
/// a whitespace-collapsed text node for the document. Tabs at a line start
/// are left alone: neither asset indents with them, and a tab at a line
/// start in source is inside a literal the walker copied whole, so a line
/// holding only tabs keeps its newline here too.
fn collapseLeadingWhitespace(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
    defer out.deinit();
    var at_line_start = true;
    var pending_newline = false;
    for (content) |c| {
        if (at_line_start and c == ' ') continue;
        if (c == '\n') {
            // Hold the first newline of a run until a non-space byte
            // decides whether it separates two content lines; a run of
            // newlines (with only spaces between them, already skipped
            // above while `at_line_start` holds) collapses to that one.
            if (!pending_newline) pending_newline = true;
            at_line_start = true;
            continue;
        }
        if (pending_newline) {
            try out.writer.writeByte('\n');
            pending_newline = false;
        }
        try out.writer.writeByte(c);
        at_line_start = false;
    }
    if (pending_newline) try out.writer.writeByte('\n');
    return try out.toOwnedSlice();
}

/// Drop `/* ... */` comments, keeping the newlines they span so a line number in
/// either copy still names the same rule. `/*` inside a quoted string is data.
fn stripCssComments(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '"' or c == '\'') {
            const quote = c;
            try out.writer.writeByte(c);
            i += 1;
            while (i < content.len) {
                const s = content[i];
                try out.writer.writeByte(s);
                i += 1;
                if (s == '\\' and i < content.len) {
                    try out.writer.writeByte(content[i]);
                    i += 1;
                } else if (s == quote) break;
            }
        } else if (c == '/' and i + 1 < content.len and content[i + 1] == '*') {
            i += 2;
            while (i + 1 < content.len and !(content[i] == '*' and content[i + 1] == '/')) {
                if (content[i] == '\n') try out.writer.writeByte('\n');
                i += 1;
            }
            i += 2;
        } else {
            try out.writer.writeByte(c);
            i += 1;
        }
    }
    return try out.toOwnedSlice();
}

/// Drop `//` and `/* ... */` comments outside strings, template literals and
/// regex literals. Newlines inside a dropped comment are kept for the same
/// reason as the stylesheet's. Whether a `/` opens a regex is decided from the
/// previous significant token, the same rule a parser uses: after an operand
/// or a closing bracket it divides, anywhere else it opens a literal.
fn stripJsComments(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
    // Whether the last token emitted can end an expression, which is what
    // tells a division from a regex. `}` is ambiguous in the grammar, so it
    // counts as an operand end: the assets here close blocks with it and never
    // put a regex where a statement could not start one anyway, and treating
    // it as division only ever copies a literal through unshortened.
    var operand_end = false;
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '"' or c == '\'') {
            const quote = c;
            try out.writer.writeByte(c);
            i += 1;
            while (i < content.len) {
                const s = content[i];
                try out.writer.writeByte(s);
                i += 1;
                if (s == '\\' and i < content.len) {
                    try out.writer.writeByte(content[i]);
                    i += 1;
                } else if (s == quote or s == '\n') break;
            }
            operand_end = true;
        } else if (c == '`') {
            try out.writer.writeByte(c);
            i += 1;
            var depth: usize = 0;
            while (i < content.len) {
                const s = content[i];
                try out.writer.writeByte(s);
                i += 1;
                if (s == '\\' and i < content.len) {
                    try out.writer.writeByte(content[i]);
                    i += 1;
                } else if (depth == 0 and s == '$' and i < content.len and content[i] == '{') {
                    try out.writer.writeByte(content[i]);
                    i += 1;
                    depth = 1;
                } else if (depth > 0 and s == '{') {
                    depth += 1;
                } else if (depth > 0 and s == '}') {
                    depth -= 1;
                } else if (depth == 0 and s == '`') {
                    break;
                }
            }
            operand_end = true;
        } else if (c == '/' and i + 1 < content.len and content[i + 1] == '/') {
            i += 2;
            while (i < content.len and content[i] != '\n') i += 1;
        } else if (c == '/' and i + 1 < content.len and content[i + 1] == '*') {
            i += 2;
            while (i + 1 < content.len and !(content[i] == '*' and content[i + 1] == '/')) {
                if (content[i] == '\n') try out.writer.writeByte('\n');
                i += 1;
            }
            i += 2;
        } else if (c == '/' and !operand_end) {
            // A regex literal: copy to its closing `/`, honoring `[...]` classes
            // and escapes, then its flags. An unterminated one is copied as-is.
            try out.writer.writeByte(c);
            i += 1;
            var in_class = false;
            while (i < content.len) {
                const s = content[i];
                try out.writer.writeByte(s);
                i += 1;
                if (s == '\\' and i < content.len) {
                    try out.writer.writeByte(content[i]);
                    i += 1;
                } else if (s == '[') {
                    in_class = true;
                } else if (s == ']') {
                    in_class = false;
                } else if (s == '/' and !in_class) {
                    while (i < content.len and std.ascii.isAlphabetic(content[i])) {
                        try out.writer.writeByte(content[i]);
                        i += 1;
                    }
                    break;
                } else if (s == '\n') break;
            }
            operand_end = true;
        } else {
            try out.writer.writeByte(c);
            i += 1;
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') {
                // An identifier or number ends an operand, but the keywords that
                // precede one (`return /re/`) do not: they are spelled out, so a
                // following `/` still opens a literal.
                operand_end = !isJsKeywordBefore(content, i);
            } else if (c == ')' or c == ']' or c == '}') {
                operand_end = true;
            } else if (!std.ascii.isWhitespace(c)) {
                operand_end = false;
            }
        }
    }
    return try out.toOwnedSlice();
}

/// Whether the identifier ending at `end` is a keyword that cannot end an
/// operand. Only consulted for the `/` decision, and only the common ones the
/// assets use; an unlisted keyword merely leaves the following literal
/// unstripped around.
fn isJsKeywordBefore(content: []const u8, end: usize) bool {
    var start = end;
    while (start > 0 and (std.ascii.isAlphanumeric(content[start - 1]) or content[start - 1] == '_' or content[start - 1] == '$')) start -= 1;
    const word = content[start..end];
    const keywords = [_][]const u8{ "return", "typeof", "case", "delete", "void", "in", "of", "new", "instanceof", "yield", "await", "else", "do" };
    for (keywords) |keyword| {
        if (std.mem.eql(u8, word, keyword)) return true;
    }
    return false;
}

/// Drop `<!-- ... -->` comments. Nothing else in the document is text the
/// browser has to download to paint.
fn stripHtmlComments(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
    var i: usize = 0;
    while (i < content.len) {
        if (std.mem.startsWith(u8, content[i..], "<!--")) {
            if (std.mem.find(u8, content[i + 4 ..], "-->")) |rel| {
                i += 4 + rel + 3;
                continue;
            }
        }
        try out.writer.writeByte(content[i]);
        i += 1;
    }
    return try out.toOwnedSlice();
}

fn embeddedWebAssets(b: *std.Build) !*std.Build.Step.Options {
    const options = b.addOptions();
    const allocator = b.allocator;

    // An asset named by digest cannot change under one URL, so a rebuild that
    // edits it reaches the browser as a new URL and the old one stays cached.
    // That makes the digest part of the bytes that name the asset, so the
    // assets are walked in dependency order: each one's references are
    // rewritten with the digests of the entries already listed, and its digest
    // is taken over the rewritten bytes.
    var references: std.ArrayList(DigestReference) = .empty;

    inline for (web_asset_list.assets) |asset| {
        // The embedded copy is what every visitor downloads, so it is the one
        // stripped of comments; the file on disk keeps them (see
        // `strippedAsset`). The digest below is over these served bytes.
        // The source digest is carried alongside so the server can tell an
        // unedited disk copy from the stripped embedded one by hash alone:
        // comparing bytes never matches once comments are stripped, which
        // left the plain-name gzip fast path in `web_ui.zig` dead.
        const source = @embedFile("src/gui/" ++ asset.path);
        var source_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &source_digest, .{});
        options.addOption([32]u8, asset.path ++ "_source_digest", source_digest);
        var content: []const u8 = try strippedAsset(allocator, asset.path, source);
        for (references.items) |reference| {
            content = try rewriteReference(allocator, content, reference);
        }

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(content, &digest, .{});
        if (asset.digested_url) {
            try references.append(allocator, .{
                .path = asset.path,
                .url = try hashedAssetUrl(allocator, asset.path, digest),
            });
        }

        // Both representations are embedded: the server matches a request's
        // URL against the digest of the content it holds, and answers from the
        // content or the compressed variant of it. Holding only the compressed
        // bytes would leave it with no content to hash.
        options.addOption([]const u8, asset.path, content);
        options.addOption([32]u8, asset.path ++ "_digest", digest);
        if (asset.precompress) {
            var output = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
            defer output.deinit();
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var compressor = try std.compress.flate.Compress.init(&output.writer, &window, .gzip, .best);
            try compressor.writer.writeAll(content);
            try compressor.finish();
            options.addOption([]const u8, asset.path ++ "_gzip", output.written());
        }

        // The document is served under its own name: its URL cannot carry a
        // digest, because it is what names the assets that can. The option
        // name swaps '.' for '_' ("index_html") because Zig option fields
        // are identifiers; the plain `asset.path` option above already
        // carries the same bytes under "index.html".
        if (std.mem.eql(u8, asset.path, "index.html")) {
            options.addOption([]const u8, "index_html", content);
        }
    }
    return options;
}

// The zig-toml revision named below, as a full commit SHA. Every value in the
// SBOM is a transcription of something the tree already records, and the two a
// dependency bump would invalidate (this commit and the package version) are
// re-read from build.zig.zon at build time, so a bump cannot leave the
// inventory describing the dependency the build no longer uses.
const sbom_toml_commit = "4a13e49ce7d19ac2df8b87962d9f23c0f5dd5bdd";
const sbom_toml_version = "0.3.0";
// The Zig content hash build.zig.zon pins for that tarball, transcribed
// from the manifest and re-checked against it in addSbom. It is a Zig
// multihash (base58btc, not a hex SHA-256), so the inventory carries it
// as the zine:zigContentHash property rather than a SHA-256 hash entry a
// scanner would compare 64 hex characters against and never match.
const sbom_toml_hash = "toml-0.3.0-bV14BRmkAQDSILPPyXc31aAXPtJa1Uh8Frug3i6InAUc";

// The SHA-256 of the vendored VanJS repackaging, as hex. VanJS has no upstream
// version recorded in this tree (the vendored file is a re-wrap, so it matches
// no published artifact), which leaves its bytes the one third-party input
// nothing checks. Pinning the digest restores that: the vendored file's own
// header points here, the build refuses to configure on a mismatch, and the
// inventory carries the same value so a consumer can verify the shipped copy.
const sbom_vanjs_sha256 = "8070c4c7934b98ce80bd7aa604d98877cef2236c695a1e3203b5c180479ac82b";

// Test-only Python dependency (tests/requirements.txt, used by the inline
// clients in tests/test_msvc_cli.sh). Its exact pin and the two SHA-256 values
// below are transcribed from that manifest and re-checked against it on every
// configure, the same way the zig-toml pin above is re-checked against
// build.zig.zon: a bump in the manifest that leaves the inventory and these
// constants behind fails the build instead of shipping a stale record. The
// license is PyPI's declared value for this release (Apache-2.0); it is a
// transcription of the published metadata, not a guess.
const sbom_websocket_version = "1.9.2";
const sbom_websocket_sha256 = [_][]const u8{
    "0fcb57545848be86992e128218fd96dd87a6769ffdb1a968dff79632b85604d0",
    "e1a673830a9c7bfa47b1cd3d5e4178f4c9651d80a4eab02c9c23a1c3ec6250ce",
};

// Gate-only Python dependency (tests/requirements.txt, used by check_scripts
// in tests/check.sh to parse .github/workflows/ci.yml). Same discipline as
// the websocket-client pin above: exact version and both file hashes are
// transcribed from that manifest (sdist and cp312 manylinux x86_64 wheel)
// and re-checked on every configure. The license is PyPI's declared value
// for this release (MIT).
const sbom_pyyaml_version = "6.0.5";
const sbom_pyyaml_sha256 = [_][]const u8{
    "0a4ff1cc504d5eb9d6b29df2b701379809d9a98a6d30c09a0ae135feb9b3b5f4",
    "16aa9de7f6e3f71936a4bd131b00fe968a35c5964ae7a2af6395c69686860426",
};

/// CycloneDX 1.5 inventory of the third-party components behind a shipped
/// artifact. Downstream consumers and vulnerability scanners cannot recover
/// this by reading the manifests, so it is generated and installed next to the
/// binaries; `zig build sbom` writes it alone.
///
/// websocket-client and PyYAML are listed with scope "excluded":
/// tests/requirements.txt pins them with hashes, but nothing links either
/// into a shipped artifact.
///
/// The system libraries linked only under -Dfltk (FLTK 1.3 and the X11 stack
/// its bridge names) and under -Dhost (libwasmer) are undeclared system
/// dependencies: no version is pinned in-tree, they arrive from the host
/// package manager, and the FLTK binary is not covered by the
/// byte-identical-rebuild gate. They appear in the inventory only when the
/// build that produced this document actually links them, so a default
/// install never claims a component it does not contain — and a -Dfltk
/// install names the LGPL-licensed library a consumer would otherwise miss.
/// FLTK records the exact version its own headers declare (fltkVersion),
/// read at configure from the layout findFltk selected. The series the probe
/// accepts is still 1.3, but the inventory names the library that linked:
/// recording only the series would let a 1.3.8 host and a 1.3.9 host ship
/// byte-identical SBOMs for different libraries. Wasmer records the exact
/// version its preflighted header declares (wasmerVersion, the
/// WASMER_VERSION_MAJOR/MINOR/PATCH triple upstream wasmer.h carries) for
/// the same reason; its license is MIT, the grant upstream's LICENSE file
/// carries for the wasmer workspace, recorded here rather than guessed
/// only because the header that ships with the library does not restate it.
///
/// No timestamp and no serial number: the byte-identical rebuild gate compares
/// two builds of one commit, and a generated identity would differ between
/// them for no informational gain.
///
/// The Zig version is the compiler's own `zig_version_string`, so the
/// inventory names the toolchain that actually produced the bytes rather than
/// the one build.zig.zon asks for. tests/check.sh refuses to run the gate on
/// any other version, so a rebuild only reproduces the artifact when the two
/// agree, and the inventory is what tells a consumer whether it does.
fn addSbom(b: *std.Build, comptime include_fltk: bool, comptime include_wasmer: bool, fltk_exact_version: ?[]const u8, wasmer_exact_version: ?[]const u8) void {
    const zon = @embedFile("build.zig.zon");
    if (std.mem.find(u8, zon, sbom_toml_commit) == null) {
        std.log.err("build.zig.zon no longer pins zig-toml at {s}; update sbom_toml_commit and the SBOM in build.zig", .{sbom_toml_commit});
        @panic("SBOM dependency pin is stale");
    }
    // The package id in the manifest hash carries the dependency's own version
    // ("toml-0.3.0-<multihash>"), so the pin and the version are both read
    // from the manifest rather than from the fetched tree.
    if (std.mem.find(u8, zon, "toml-" ++ sbom_toml_version ++ "-") == null) {
        std.log.err("build.zig.zon no longer resolves zig-toml {s}; update sbom_toml_version and the SBOM in build.zig", .{sbom_toml_version});
        @panic("SBOM dependency version is stale");
    }
    if (std.mem.find(u8, zon, sbom_toml_hash) == null) {
        std.log.err("build.zig.zon no longer pins zig-toml hash {s}; update sbom_toml_hash and the SBOM in build.zig", .{sbom_toml_hash});
        @panic("SBOM dependency hash is stale");
    }

    var vendored_vanjs: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("src/gui/van.min.js"), &vendored_vanjs, .{});
    const vendored_vanjs_hex = std.fmt.bytesToHex(vendored_vanjs, .lower);
    if (!std.mem.eql(u8, &vendored_vanjs_hex, sbom_vanjs_sha256)) {
        std.log.err("src/gui/van.min.js hashes to {s}, not the {s} recorded as sbom_vanjs_sha256 in build.zig; a re-wrap or a hand edit has to restate the digest", .{ vendored_vanjs_hex, sbom_vanjs_sha256 });
        @panic("vendored VanJS digest is stale");
    }

    // websocket-client is test-only, but its record is kept honest the same
    // way: the exact pin and both hashes must still be the ones
    // tests/requirements.txt carries, or the inventory would describe a
    // release the manifest no longer installs.
    const requirements = @embedFile("tests/requirements.txt");
    if (std.mem.find(u8, requirements, "websocket-client==" ++ sbom_websocket_version) == null) {
        std.log.err("tests/requirements.txt no longer pins websocket-client at {s}; update sbom_websocket_version and the SBOM in build.zig", .{sbom_websocket_version});
        @panic("SBOM dependency pin is stale");
    }
    for (sbom_websocket_sha256) |digest| {
        if (std.mem.find(u8, requirements, digest) == null) {
            std.log.err("tests/requirements.txt no longer pins sha256 {s} for websocket-client; update sbom_websocket_sha256 and the SBOM in build.zig", .{digest});
            @panic("SBOM dependency pin is stale");
        }
    }
    if (std.mem.find(u8, requirements, "PyYAML==" ++ sbom_pyyaml_version) == null) {
        std.log.err("tests/requirements.txt no longer pins PyYAML at {s}; update sbom_pyyaml_version and the SBOM in build.zig", .{sbom_pyyaml_version});
        @panic("SBOM dependency pin is stale");
    }
    for (sbom_pyyaml_sha256) |digest| {
        if (std.mem.find(u8, requirements, digest) == null) {
            std.log.err("tests/requirements.txt no longer pins sha256 {s} for PyYAML; update sbom_pyyaml_sha256 and the SBOM in build.zig", .{digest});
            @panic("SBOM dependency pin is stale");
        }
    }

    const zine_ref = "pkg:generic/zine@" ++ package_version;
    const toml_ref = "pkg:github/sam701/zig-toml@" ++ sbom_toml_commit;
    // generic, not npm: the vendored bytes are a local repackaging that
    // matches no published artifact (see sbom_vanjs_sha256), so an npm purl
    // would name a package the inventory cannot verify against.
    const vanjs_ref = "pkg:generic/vanjs";
    const websocket_ref = "pkg:pypi/websocket-client@" ++ sbom_websocket_version;
    const pyyaml_ref = "pkg:pypi/PyYAML@" ++ sbom_pyyaml_version;
    // The caller fails configure when a linked FLTK's version does not
    // parse, so no shipped inventory reaches this fallback; it names the
    // series only for a document that lists no FLTK component at all.
    const fltk_version = fltk_exact_version orelse "1.3";
    // Runtime purl: fltk_version comes from the host headers at configure,
    // so the ref (and every fragment naming it) is formatted, not concatted.
    const fltk_ref = std.fmt.allocPrint(b.allocator, "pkg:generic/fltk@{s}", .{fltk_version}) catch @panic("out of memory");
    // The caller fails configure when a linked Wasmer's version does not
    // parse, so no shipped inventory reaches this fallback; it names no
    // version only for a document that lists no Wasmer component at all.
    const wasmer_version = wasmer_exact_version orelse "";
    // Runtime purl for the same reason as fltk_ref above.
    const wasmer_ref = std.fmt.allocPrint(b.allocator, "pkg:generic/wasmer@{s}", .{wasmer_version}) catch @panic("out of memory");

    // The system-library components and the dependency edges that name them:
    // assembled at runtime (not concatenated into the literal below) because
    // whether they belong in this document depends on the build options. Each
    // fragment ends with its own separator, so any combination stays valid
    // JSON: PyYAML is followed by a comma exactly when a system
    // component follows it, and the zine edge lists a system ref exactly when
    // that component is present. FLTK is LGPL-2.0-or-later with a
    // static-linking exception (its own license text,
    // /usr/share/doc/libfltk1.3-dev/copyright on Debian), so the SPDX id
    // names the LGPL grant a scanner keys on and a LicenseRef carries the
    // exception itself; Wasmer is MIT (upstream LICENSE), named so a
    // scanner keys on the grant instead of skipping a NOASSERTION entry.
    // Runtime formatting throughout: fltk_ref and fltk_version are
    // configure-time values, so the component cannot be a comptime concat.
    const fltk_component = std.fmt.allocPrint(
        b.allocator,
        "    {{\n" ++
            "      \"type\": \"library\",\n" ++
            "      \"bom-ref\": \"{s}\",\n" ++
            "      \"name\": \"fltk\",\n" ++
            "      \"version\": \"{s}\",\n" ++
            "      \"purl\": \"{s}\",\n" ++
            "      \"licenses\": [ {{ \"license\": {{ \"id\": \"LGPL-2.0-or-later\" }} }}, {{ \"expression\": \"LicenseRef-FLTK-static-linking-exception\" }} ],\n" ++
            "      \"externalReferences\": [\n" ++
            "        {{ \"type\": \"website\", \"url\": \"https://www.fltk.org\" }}\n" ++
            "      ],\n" ++
            "      \"properties\": [\n" ++
            "        {{ \"name\": \"zine:consumer\", \"value\": \"src/gui/fltk_bridge.cpp (only under -Dfltk)\" }},\n" ++
            "        {{ \"name\": \"zine:unpinnedSystemDependency\", \"value\": \"true\" }}\n" ++
            "      ]\n" ++
            "    }}{s}",
        .{ fltk_ref, fltk_version, fltk_ref, if (include_wasmer) ",\n" else "\n" },
    ) catch @panic("out of memory");
    const wasmer_component = std.fmt.allocPrint(
        b.allocator,
        "    {{\n" ++
            "      \"type\": \"library\",\n" ++
            "      \"bom-ref\": \"{s}\",\n" ++
            "      \"name\": \"wasmer\",\n" ++
            "      \"version\": \"{s}\",\n" ++
            "      \"purl\": \"{s}\",\n" ++
            "      \"licenses\": [ {{ \"license\": {{ \"id\": \"MIT\" }} }} ],\n" ++
            "      \"externalReferences\": [\n" ++
            "        {{ \"type\": \"website\", \"url\": \"https://wasmer.io\" }}\n" ++
            "      ],\n" ++
            "      \"properties\": [\n" ++
            "        {{ \"name\": \"zine:consumer\", \"value\": \"src/host_main.zig (only under -Dhost)\" }},\n" ++
            "        {{ \"name\": \"zine:unpinnedSystemDependency\", \"value\": \"true\" }}\n" ++
            "      ]\n" ++
            "    }}\n",
        .{ wasmer_ref, wasmer_version, wasmer_ref },
    ) catch @panic("out of memory");
    const zine_edge = blk: {
        const head = "    { \"ref\": \"" ++ zine_ref ++ "\", \"dependsOn\": [ \"" ++ toml_ref ++ "\", \"" ++ vanjs_ref ++ "\"";
        const wasmer_edge = std.fmt.allocPrint(b.allocator, ", \"{s}\"", .{wasmer_ref}) catch @panic("out of memory");
        const wasmer_tail: []const u8 = if (include_wasmer) wasmer_edge else "";
        if (include_fltk) {
            break :blk std.fmt.allocPrint(b.allocator, "{s}, \"{s}\"{s} ] }},\n", .{ head, fltk_ref, wasmer_tail }) catch @panic("out of memory");
        }
        break :blk std.fmt.allocPrint(b.allocator, "{s}{s} ] }},\n", .{ head, wasmer_tail }) catch @panic("out of memory");
    };

    const document =
        "{\n" ++
        "  \"bomFormat\": \"CycloneDX\",\n" ++
        "  \"specVersion\": \"1.5\",\n" ++
        "  \"version\": 1,\n" ++
        "  \"metadata\": {\n" ++
        "    \"tools\": {\n" ++
        "      \"components\": [\n" ++
        "        { \"type\": \"application\", \"name\": \"zine build\", \"version\": \"" ++ package_version ++ "\" },\n" ++
        "        { \"type\": \"application\", \"name\": \"zig\", \"version\": \"" ++ builtin.zig_version_string ++ "\", \"purl\": \"pkg:generic/zig@" ++ builtin.zig_version_string ++ "\" }\n" ++
        "      ]\n" ++
        "    },\n" ++
        "    \"component\": {\n" ++
        "      \"type\": \"application\",\n" ++
        "      \"bom-ref\": \"" ++ zine_ref ++ "\",\n" ++
        "      \"name\": \"zine\",\n" ++
        "      \"version\": \"" ++ package_version ++ "\",\n" ++
        "      \"purl\": \"" ++ zine_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"MIT\" } } ]\n" ++
        "    }\n" ++
        "  },\n" ++
        "  \"components\": [\n" ++
        // The only Zig package dependency, compiled into every executable.
        "    {\n" ++
        "      \"type\": \"library\",\n" ++
        "      \"bom-ref\": \"" ++ toml_ref ++ "\",\n" ++
        "      \"name\": \"zig-toml\",\n" ++
        "      \"version\": \"" ++ sbom_toml_version ++ "\",\n" ++
        "      \"purl\": \"" ++ toml_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"MIT\" } } ],\n" ++
        "      \"externalReferences\": [\n" ++
        "        { \"type\": \"vcs\", \"url\": \"https://github.com/sam701/zig-toml\" },\n" ++
        "        { \"type\": \"distribution\", \"url\": \"https://github.com/sam701/zig-toml/archive/" ++ sbom_toml_commit ++ ".tar.gz\" }\n" ++
        "      ],\n" ++
        "      \"properties\": [\n" ++
        "        { \"name\": \"zine:consumer\", \"value\": \"src/win32/advapi32/registry_config.zig\" },\n" ++
        "        { \"name\": \"zine:zigContentHash\", \"value\": \"" ++ sbom_toml_hash ++ "\" },\n" ++
        "        { \"name\": \"zine:licenseFile\", \"value\": \"share/licenses/zine/zig-toml.LICENSE\" }\n" ++
        "      ]\n" ++
        "    },\n" ++
        // Vendored, not fetched: src/gui/van.min.js carries the SPDX header
        // the license expression below is transcribed from, and the file's own
        // comment records that it is a repackaging rather than an upstream
        // artifact. No version: the tree does not record which one. The digest
        // is of the vendored bytes, so it identifies what ships even though the
        // upstream release it came from is not named, and addSbom re-checks it
        // against the file on every configure.
        "    {\n" ++
        "      \"type\": \"library\",\n" ++
        "      \"bom-ref\": \"" ++ vanjs_ref ++ "\",\n" ++
        "      \"name\": \"vanjs\",\n" ++
        "      \"purl\": \"" ++ vanjs_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"MIT\" } } ],\n" ++
        "      \"hashes\": [\n" ++
        "        { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_vanjs_sha256 ++ "\" }\n" ++
        "      ],\n" ++
        "      \"externalReferences\": [\n" ++
        "        { \"type\": \"website\", \"url\": \"https://vanjs.org\" }\n" ++
        "      ],\n" ++
        "      \"properties\": [\n" ++
        "        { \"name\": \"zine:vendored\", \"value\": \"src/gui/van.min.js\" },\n" ++
        "        { \"name\": \"zine:licenseFile\", \"value\": \"share/licenses/zine/van.LICENSE\" }\n" ++
        "      ]\n" ++
        "    },\n" ++
        // Test-only. The version and the two sha256 values are the ones
        // tests/requirements.txt pins; addSbom re-checks them against that
        // manifest above, so this transcription cannot drift from it. The
        // license is the release's declared PyPI license.
        "    {\n" ++
        "      \"type\": \"library\",\n" ++
        "      \"scope\": \"excluded\",\n" ++
        "      \"bom-ref\": \"" ++ websocket_ref ++ "\",\n" ++
        "      \"name\": \"websocket-client\",\n" ++
        "      \"version\": \"" ++ sbom_websocket_version ++ "\",\n" ++
        "      \"purl\": \"" ++ websocket_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"Apache-2.0\" } } ],\n" ++
        "      \"hashes\": [\n" ++
        "        { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_websocket_sha256[0] ++ "\" },\n" ++
        "        { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_websocket_sha256[1] ++ "\" }\n" ++
        "      ],\n" ++
        "      \"externalReferences\": [\n" ++
        "        { \"type\": \"distribution\", \"url\": \"https://pypi.org/project/websocket-client/" ++ sbom_websocket_version ++ "/\" }\n" ++
        "      ],\n" ++
        "      \"properties\": [\n" ++
        "        { \"name\": \"zine:consumer\", \"value\": \"tests/test_msvc_cli.sh\" },\n" ++
        "        { \"name\": \"zine:manifest\", \"value\": \"tests/requirements.txt\" }\n" ++
        "      ]\n" ++
        "    },\n" ++
        // Gate-only, like the websocket-client record above. The version
        // and the two sha256 values are the sdist and cp312 manylinux
        // x86_64 wheel hashes tests/requirements.txt pins; addSbom
        // re-checks them against that manifest above. The license is the
        // release's declared PyPI license.
        "    {\n" ++
        "      \"type\": \"library\",\n" ++
        "      \"scope\": \"excluded\",\n" ++
        "      \"bom-ref\": \"" ++ pyyaml_ref ++ "\",\n" ++
        "      \"name\": \"PyYAML\",\n" ++
        "      \"version\": \"" ++ sbom_pyyaml_version ++ "\",\n" ++
        "      \"purl\": \"" ++ pyyaml_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"MIT\" } } ],\n" ++
        "      \"hashes\": [\n" ++
        "        { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_pyyaml_sha256[0] ++ "\" },\n" ++
        "        { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_pyyaml_sha256[1] ++ "\" }\n" ++
        "      ],\n" ++
        "      \"externalReferences\": [\n" ++
        "        { \"type\": \"distribution\", \"url\": \"https://pypi.org/project/PyYAML/" ++ sbom_pyyaml_version ++ "/\" }\n" ++
        "      ],\n" ++
        "      \"properties\": [\n" ++
        "        { \"name\": \"zine:consumer\", \"value\": \"tests/check.sh (check_scripts)\" },\n" ++
        "        { \"name\": \"zine:manifest\", \"value\": \"tests/requirements.txt\" }\n" ++
        "      ]\n" ++
        "    }" ++ (if (include_fltk or include_wasmer) ",\n" else "\n");
    // System libraries, present only in a build that links them; see
    // fltk_component / wasmer_component above for how each block reads.
    // The tail joins the comptime document head to the runtime fragments
    // (fltk_component, zine_edge, the FLTK dependency line) with the
    // allocator, because ++ on a runtime slice is a comptime error.
    const fltk_dep = if (include_fltk)
        std.fmt.allocPrint(b.allocator, ",\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }}", .{fltk_ref}) catch @panic("out of memory")
    else
        "";
    const wasmer_dep = if (include_wasmer)
        std.fmt.allocPrint(b.allocator, ",\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }}", .{wasmer_ref}) catch @panic("out of memory")
    else
        "";
    const rest = std.fmt.allocPrint(b.allocator, "  ],\n  \"dependencies\": [\n{s}    {{ \"ref\": \"{s}\", \"dependsOn\": [] }},\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }},\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }},\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }}{s}{s}\n  ]\n}}\n", .{
        zine_edge, toml_ref, vanjs_ref, websocket_ref, pyyaml_ref, fltk_dep, wasmer_dep,
    }) catch @panic("out of memory");
    const document_full = std.fmt.allocPrint(b.allocator, "{s}{s}{s}{s}", .{
        document,
        if (include_fltk) fltk_component else "",
        if (include_wasmer) wasmer_component else "",
        rest,
    }) catch @panic("out of memory");

    const generated = b.addWriteFiles();
    const document_path = generated.add("zine.cdx.json", document_full);
    const install_document = b.addInstallFileWithDir(document_path, .prefix, "share/zine/sbom/zine.cdx.json");
    b.getInstallStep().dependOn(&install_document.step);
    const sbom_step = b.step("sbom", "Write the CycloneDX SBOM to the install prefix");
    sbom_step.dependOn(&install_document.step);
}

pub fn build(b: *std.Build) void {
    const web_assets = embeddedWebAssets(b) catch @panic("failed to embed Web UI assets");
    const arch = b.option(std.Target.Cpu.Arch, "arch", "Target architecture (x86, x86_64, aarch64, wasm32, or wasm64)");
    const os_override = b.option(std.Target.Os.Tag, "os", "Override target OS (e.g. macos with -Darch=x86_64)");
    const build_all = b.option(bool, "all", "Build all targets (x86 + x86_64 + wasm32 + wasm64)") orelse false;

    const use_fltk = b.option(bool, "fltk", "Enable FLTK native GUI backend (requires -Darch=x86_64)") orelse false;
    const build_host_early = b.option(bool, "host", "Build zine-host (wasmer wrapper with JIT support; needs /usr/include/wasmer.h, -lwasmer, and cc on PATH)") orelse false;
    const embed_stubs = !(b.option(bool, "external-stubs", "Load Win32 stubs from external DLLs instead of embedding them") orelse false);
    const enable_jit_host = b.option(bool, "jit_host", "Enable JIT host imports (requires zine-host or browser)") orelse false;
    const enable_browser_ui = b.option(bool, "browser_ui", "Enable browser WASM canvas/input/audio host imports (wasm32/wasm64)") orelse false;

    // safe by default: the artifacts `zig build` installs are the ones
    // users run, and Zig's default (debug) leaves them unoptimized and large.
    // -Doptimize=debug is still available for a debugging loop, and
    // --release=<mode> keeps its usual meaning.
    const optimize_opt = b.option(
        std.lang.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: safe)",
    );
    const release_opt: ?std.lang.Optimize = switch (b.graph.release_mode) {
        .off, .any => null,
        .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
    const optimize = optimize_opt orelse release_opt orelse .safe;
    const cli_test_step = b.step("test-cli", "Check native and wasm32 CLI output (wasm32 requires wasmtime)");

    const default_arch: std.Target.Cpu.Arch = if (b.graph.host.result.os.tag == .macos) b.graph.host.result.cpu.arch else .x86;
    const archs_to_build: []const std.Target.Cpu.Arch = if (build_all)
        &.{ .x86, .x86_64, .wasm32, .wasm64 }
    else if (arch) |a|
        @as([]const std.Target.Cpu.Arch, &.{a})
    else
        &.{default_arch};

    const fltk = findFltk(b);
    if (use_fltk) {
        if (arch) |a| if (a != .x86_64) {
            std.log.err("-Dfltk needs -Darch=x86_64: the bridge links the 64-bit system FLTK libraries, got -Darch={s}", .{@tagName(a)});
            @panic("unsupported -Dfltk target");
        };
        // Name the missing packages instead of failing later with a C
        // compiler error.
        if (fltk == null) {
            std.log.err(fltk_missing_message, .{});
            @panic("FLTK headers not installed");
        }
    }

    for (archs_to_build) |a| {
        const is_macos_host_default = (arch == null and !build_all and b.graph.host.result.os.tag == .macos);
        const target = if (is_macos_host_default)
            b.graph.host
        else
            b.resolveTargetQuery(if (use_fltk and a == .x86_64) fltkQuery(b) else queryForArch(a, os_override));

        const toml_dep = b.dependency("toml", .{
            .target = target,
            .optimize = optimize,
        });
        if (a == archs_to_build[0]) {
            const own_license = b.addInstallFileWithDir(b.path("LICENSE"), .prefix, "share/licenses/zine/LICENSE");
            b.getInstallStep().dependOn(&own_license.step);
            const toml_license = b.addInstallFileWithDir(toml_dep.path("LICENSE"), .prefix, "share/licenses/zine/zig-toml.LICENSE");
            b.getInstallStep().dependOn(&toml_license.step);
            // VanJS is vendored into the binary (van.min.js); shipping the full
            // license text alongside it keeps the attribution grant traceable.
            const van_license = b.addInstallFileWithDir(b.path("src/gui/van.LICENSE"), .prefix, "share/licenses/zine/van.LICENSE");
            b.getInstallStep().dependOn(&van_license.step);
            const fltk_exact = if (use_fltk and fltk != null) fltkVersion(b, fltk.?) else null;
            if (use_fltk and fltk != null and fltk_exact == null) {
                std.log.err("FLTK headers at {s} did not declare FL_MAJOR_VERSION/FL_MINOR_VERSION/FL_PATCH_VERSION; cannot record the linked version in the SBOM", .{fltk.?.include_dir});
                @panic("FLTK version unreadable");
            }
            const wasmer_header_path = b.pathJoin(&.{ usr_include, "wasmer.h" });
            const wasmer_exact = if (build_host_early) wasmerVersion(b, wasmer_header_path) else null;
            if (build_host_early and wasmer_exact == null) {
                std.log.err("{s} did not declare WASMER_VERSION_MAJOR/WASMER_VERSION_MINOR/WASMER_VERSION_PATCH; cannot record the linked version in the SBOM", .{wasmer_header_path});
                @panic("Wasmer version unreadable");
            }
            if (use_fltk and fltk != null and build_host_early) {
                addSbom(b, true, true, fltk_exact, wasmer_exact);
            } else if (use_fltk and fltk != null) {
                addSbom(b, true, false, fltk_exact, null);
            } else if (build_host_early) {
                addSbom(b, false, true, null, wasmer_exact);
            } else {
                addSbom(b, false, false, null, null);
            }
        }

        if (a == .wasm32 or a == .wasm64) {
            const wasm_lib = addWasmExe(b, a, target, optimize, toml_dep.module("toml"), embed_stubs, enable_jit_host, enable_browser_ui);
            b.installArtifact(wasm_lib);
            if (a == .wasm32 and !enable_jit_host and !enable_browser_ui) {
                const cli_test = b.addSystemCommand(&.{"bash"});
                cli_test.addFileArg(b.path("tests/test_cli.sh"));
                cli_test.addArgs(&.{ "zine " ++ package_version, "wasmtime", "run" });
                cli_test.addArtifactArg2(wasm_lib, .{});
                cli_test_step.dependOn(&cli_test.step);
            } else if (!build_all) {
                // Asking for wasm64 (or wasm32 + jit_host) alone means the CLI
                // suite has nothing it can run. Under -Dall the other targets
                // carry their own tests, so the untestable one is skipped
                // rather than failing the step it is not part of.
                const cli_test = b.addFail("test-cli requires a native or plain wasm32 target; wasm64 and jit_host need a custom runtime");
                cli_test_step.dependOn(&cli_test.step);
            }
        } else {
            // FLTK is only built for x86_64; -Dall also builds x86, which has no
            // FLTK bridge.
            const exe = addNativeExe(b, a, target, optimize, toml_dep.module("toml"), if (use_fltk and a == .x86_64) fltk else null, embed_stubs, web_assets);
            b.installArtifact(exe);
            const cli_test = b.addSystemCommand(&.{"bash"});
            cli_test.addFileArg(b.path("tests/test_cli.sh"));
            cli_test.addArg("zine " ++ package_version);
            cli_test.addArtifactArg2(exe, .{});
            cli_test_step.dependOn(&cli_test.step);

            // Only add run step for the default (x86) target. It runs the
            // compile artifact directly and does not depend on the install
            // step: `zig build run -Doptimize=debug` must not overwrite the
            // shipped-mode binary in zig-out/bin/ that scripts launch.
            // Without an explicit -Doptimize the run loop defaults to debug:
            // it compiles the same single-unit exe, so reusing the shipped
            // safe exe makes every edit-only loop pay the safe compile
            // (cold here: 45 s for safe vs 13 s for debug on zig build).
            // An explicit -Doptimize (or --release) selects that mode for
            // both install and run, so a timed/profiled run never silently
            // uses debug bytes; the startup line prints builtin.mode either
            // way. The run artifact is separate from the installed exe
            // only when its mode differs, so the common explicit-mode and
            // plain-install paths share one compile.
            if (a == default_arch and !build_all) {
                const run_step = b.step("run", "Run the app (without installing; defaults to -Doptimize=debug)");
                const run_optimize = optimize_opt orelse release_opt orelse std.lang.Optimize.debug;
                const run_exe = if (run_optimize == optimize) exe else blk: {
                    const run_target = if (is_macos_host_default) b.graph.host else b.resolveTargetQuery(queryForArch(a, os_override));
                    const run_toml = b.dependency("toml", .{ .target = run_target, .optimize = run_optimize });
                    break :blk addNativeExe(b, a, run_target, run_optimize, run_toml.module("toml"), null, embed_stubs, web_assets);
                };
                const run_cmd = b.addRunArtifact(run_exe);
                run_step.dependOn(&run_cmd.step);
                run_cmd.addPassthruArgs();
            }
        }
    }

    // -----------------------------------------------------------------------
    // DLL build: compile stubs as standalone Windows DLLs
    // Usage: zig build -Ddll=all     (builds all DLLs into zig-out/bin/dll/)
    //        zig build -Ddll=msvcrt  (builds just MSVCRT.dll)
    // -----------------------------------------------------------------------
    const dll_arg = b.option([]const u8, "dll", "Build Windows DLLs ('all' for all, or a name like 'msvcrt')");
    if (dll_arg) |arg| {
        const dll_target = b.resolveTargetQuery(.{
            .cpu_arch = .x86,
            .os_tag = .windows,
        });

        // Shared win32 module accessible via @import("win32") in DLL sources
        const win32_mod = b.createModule(.{
            .root_source_file = b.path("src/win32_dll_api.zig"),
            .target = dll_target,
            .optimize = optimize,
            .link_libc = true,
        });
        const win32_build_options = b.addOptions();
        win32_build_options.addOption(bool, "use_fltk", false);
        win32_build_options.addOption(bool, "enable_browser_ui", false);
        win32_mod.addOptions("build_options", win32_build_options);

        const dll_names = [_]struct { name: []const u8, src: []const u8 }{
            .{ .name = "msvcrt", .src = "src/dll/msvcrt_dll.zig" },
            .{ .name = "kernel32", .src = "src/dll/kernel32_dll.zig" },
            .{ .name = "advapi32", .src = "src/dll/advapi32_dll.zig" },
            .{ .name = "user32", .src = "src/dll/user32_dll.zig" },
            .{ .name = "gdi32", .src = "src/dll/gdi32_dll.zig" },
            .{ .name = "shell32", .src = "src/dll/shell32_dll.zig" },
            .{ .name = "ole32", .src = "src/dll/ole32_dll.zig" },
            .{ .name = "oleaut32", .src = "src/dll/oleaut32_dll.zig" },
            .{ .name = "comctl32", .src = "src/dll/comctl32_dll.zig" },
            .{ .name = "comdlg32", .src = "src/dll/comdlg32_dll.zig" },
            .{ .name = "winmm", .src = "src/dll/winmm_dll.zig" },
            .{ .name = "version", .src = "src/dll/version_dll.zig" },
            .{ .name = "shlwapi", .src = "src/dll/shlwapi_dll.zig" },
            .{ .name = "ntdll", .src = "src/dll/ntdll_dll.zig" },
            .{ .name = "imagehlp", .src = "src/dll/imagehlp_dll.zig" },
            .{ .name = "imm32", .src = "src/dll/imm32_dll.zig" },
            .{ .name = "setupapi", .src = "src/dll/setupapi_dll.zig" },
            .{ .name = "winspool", .src = "src/dll/winspool_dll.zig" },
            .{ .name = "mss32", .src = "src/dll/mss32_dll.zig" },
            .{ .name = "rpcrt4", .src = "src/dll/rpcrt4_dll.zig" },
            .{ .name = "ws2_32", .src = "src/dll/ws2_32_dll.zig" },
            .{ .name = "wsock32", .src = "src/dll/wsock32_dll.zig" },
            .{ .name = "d3d8", .src = "src/dll/d3d8_dll.zig" },
            .{ .name = "ddraw", .src = "src/dll/ddraw_dll.zig" },
            .{ .name = "dinput", .src = "src/dll/dinput_dll.zig" },
            .{ .name = "dinput8", .src = "src/dll/dinput8_dll.zig" },
            .{ .name = "dsound", .src = "src/dll/dsound_dll.zig" },
            .{ .name = "mspdb60", .src = "src/dll/mspdb60_dll.zig" },
            .{ .name = "msvcp60", .src = "src/dll/msvcp60_dll.zig" },
            .{ .name = "rcdll", .src = "src/dll/rcdll_dll.zig" },
            .{ .name = "mfc42", .src = "src/dll/mfc42_dll.zig" },
            .{ .name = "cards", .src = "src/dll/cards_dll.zig" },
            .{ .name = "icmp", .src = "src/dll/icmp_dll.zig" },
            .{ .name = "nddeapi", .src = "src/dll/nddeapi_dll.zig" },
            .{ .name = "vdmdbg", .src = "src/dll/vdmdbg_dll.zig" },
            .{ .name = "mag_hook", .src = "src/dll/mag_hook_dll.zig" },
        };

        const build_all_dlls = std.mem.eql(u8, arg, "true") or std.mem.eql(u8, arg, "all");

        // A name that matches nothing would otherwise build only the default
        // executable and report success, hiding a typo in a DLL name from a
        // release cut. Reject it and list the real names.
        if (!build_all_dlls) {
            for (dll_names) |entry| {
                if (std.mem.eql(u8, arg, entry.name)) break;
            } else {
                var names: [2048]u8 = undefined;
                var stream = std.Io.Writer.fixed(&names);
                for (dll_names, 0..) |entry, i| {
                    stream.print("{s}'{s}'", .{ if (i == 0) "" else ", ", entry.name }) catch break;
                }
                std.log.err("no DLL is named '{s}'. Names: all, {s}", .{ arg, stream.buffered() });
                @panic("unknown -Ddll name");
            }
        }

        for (dll_names) |entry| {
            if (build_all_dlls or std.mem.eql(u8, arg, entry.name)) {
                const dll = b.addLibrary(.{
                    .name = entry.name,
                    .linkage = .dynamic,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path(entry.src),
                        .target = dll_target,
                        .optimize = optimize,
                        .imports = &.{
                            .{ .name = "win32", .module = win32_mod },
                        },
                    }),
                });

                const dll_options = b.addOptions();
                dll_options.addOption(bool, "use_fltk", false);
                dll_options.addOption(bool, "enable_browser_ui", false);
                dll.root_module.addOptions("build_options", dll_options);
                dll.root_module.strip = optimize != .debug;

                // Install to bin/dll/ subdirectory
                const install_dll = b.addInstallArtifact(dll, .{
                    .dest_dir = .{ .override = .{ .custom = "bin/dll" } },
                });
                b.getInstallStep().dependOn(&install_dll.step);
            }
        }
    }

    // -----------------------------------------------------------------------
    // zine-host: native wrapper for running zine.wasm with JIT support
    // Uses the wasmer C API for WASI + custom JIT imports.
    // -----------------------------------------------------------------------
    const build_host = build_host_early;
    if (build_host) {
        // Fail configure with the dependency named, not translate-c's raw
        // FileNotFound. This is the same preflight the FLTK path does.
        const wasmer_header = b.pathJoin(&.{ usr_include, "wasmer.h" });
        std.Io.Dir.accessAbsolute(b.graph.io, wasmer_header, .{}) catch {
            std.log.err("Wasmer C API header not found at {s}. Install the Wasmer C API headers and library (provides -lwasmer), or drop -Dhost.", .{wasmer_header});
            @panic("Wasmer headers not installed");
        };
        const cc_found = std.process.run(b.allocator, b.graph.io, .{
            .argv = &.{ "cc", "--version" },
        }) catch std.process.RunResult{ .term = .{ .exited = 1 }, .stdout = "", .stderr = "" };
        if (!cc_found.term.success()) {
            std.log.err("system cc not found on PATH; zine-host links with cc, not Zig's linker. Install a C compiler, or drop -Dhost.", .{});
            @panic("cc not found");
        }
        // Zig 0.16's lld rejects the .sframe relocations in GCC 16's crt1.o
        // ("unhandled relocation type R_X86_64_PC64"), so compile host_main.zig
        // to an object with Zig and do the final link with the system cc.
        const host_obj = b.addObject(.{
            .name = "zine-host-obj",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/host_main.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        // The system linker does not add Zig compiler-rt (including stack probes).
        host_obj.bundle_compiler_rt = true;
        // An unstripped .o carries DW_AT_comp_dir per checkout; the shipped
        // zine-host is linked from this object by cc, so strip it in safe mode
        // like every other shipped artifact.
        host_obj.root_module.strip = optimize != .debug;
        const wasmer = b.addTranslateC(.{ .root_source_file = b.graph.cwdRelativePath(wasmer_header), .target = b.graph.host, .optimize = optimize });
        host_obj.root_module.addImport("wasmer", wasmer.createModule());
        host_obj.root_module.link_libc = true;
        // wasmer's pkg-config has stale build-machine paths (-L/build/.wasmer/lib
        // which doesn't exist here), so do NOT linkSystemLibrary("wasmer") on the
        // object — lld then fails on the missing library dir. The object only
        // needs the header (wasmer.h lives in /usr/include); the final link with
        // -lwasmer happens in the cc step below.
        host_obj.root_module.addSystemIncludePath(b.graph.cwdRelativePath(usr_include));

        const host_link = b.addSystemCommand(&.{ "cc", "-o" });
        const host_out = host_link.addOutputFileArg2("zine-host", .{});
        host_link.addArtifactArg2(host_obj, .{});
        // Hardening the native exes get from Zig's linker by default; zine-host
        // is linked by cc instead, so name them. -pie introduces ASLR the
        // 0x70000000 image-base exes avoid; host_main installs no guest FS
        // (no setupFS), so stack canaries are safe here unlike the FLTK exe.
        // The cc link is the one shipped artifact Zig's linker does not
        // produce, so it names reproducibility too, and the content-hash
        // build-id stays the default (it is a function of the bytes, so it
        // is deterministic; --build-id=none would only discard it).
        //
        // Compile-only flags at this link step are inert: clang warns
        // 'argument unused during compilation' for -fstack-protector-strong,
        // -D_FORTIFY_SOURCE=2, the prefix maps and -Wdate-time when the
        // step only consumes a finished object (verified with the host
        // clang) — no canary or fortified call is emitted and no path
        // rewritten. The hardening that acts at generation time is
        // therefore named on the Zig object above, where the code is
        // actually produced: `stack_protector` arms Zig's canaries for
        // every function (host_main installs no guest FS, unlike the
        // FLTK exe), and the FORTIFY macro is declared for the module's
        // C declarations. The prefix maps and -Wdate-time have no Zig
        // equivalent for a pure-Zig object — the shipped object is
        // stripped (see `strip` above), so no DWARF path survives into
        // zine-host, and Zig has no `__DATE__`/`__TIME__` builtin to
        // expand. The link keeps only what acts at link time: -pie,
        // full RELRO/BIND_NOW, non-exec stack.
        host_obj.root_module.stack_protector = true;
        host_obj.root_module.addCMacro("_FORTIFY_SOURCE", "2");
        host_link.addArgs(&.{ "-pie", "-Wl,-z,relro,-z,now", "-Wl,-z,noexecstack" });
        host_link.addArgs(&.{ "-lwasmer", "-lc" });
        const install_host = b.addInstallFileWithDir(host_out, .{ .custom = "bin" }, "zine-host");
        install_host.step.dependOn(&host_link.step);
        b.getInstallStep().dependOn(&install_host.step);
        const cli_test = b.addSystemCommand(&.{"bash"});
        cli_test.addFileArg(b.path("tests/test_cli.sh"));
        cli_test.addArg("zine-host " ++ package_version);
        cli_test.addFileArg(host_out);
        cli_test_step.dependOn(&cli_test.step);
    }

    // -----------------------------------------------------------------------
    // Test step: runs all unit tests via a unified root
    // -----------------------------------------------------------------------
    // Using a single test root under src/ ensures that ../foo imports
    // resolve correctly (individual files as module roots can't reach
    // parent directories).
    // -----------------------------------------------------------------------
    // Format check: fails any build/test while the tree deviates from
    // canonical zig fmt output. zig fmt is the language's de-facto formatter;
    // wiring its --check mode into install + test keeps unformatted code from
    // compiling anywhere (there is no other CI gate for this).
    // -----------------------------------------------------------------------
    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    b.getInstallStep().dependOn(&fmt_check.step);
    cli_test_step.dependOn(&fmt_check.step);

    const test_step = b.step("test", "Run unit tests");
    const test_filter = b.option([]const u8, "test-filter", "Run unit tests whose names contain this substring");
    // registry_config.zig is the one consumer of the pinned toml package and
    // src/test_root.zig reaches it, so the test root needs the same import the
    // shipped executables carry. Without it the parse path is unanalyzable
    // under `zig build test`.
    // A filtered run is the edit loop: it compiles the whole test root to run
    // a handful of tests, so it defaults to debug (measured cold: 3 s vs 39 s
    // for the safe compile of the same binary). An unfiltered run is the
    // gate, and keeps the shipped mode so tests whose behavior differs under
    // optimization still meet it. `-Doptimize=` and `--release=` override
    // either default, so an explicit release request never silently runs
    // debug bytes.
    const test_optimize = optimize_opt orelse release_opt orelse if (test_filter != null) .debug else optimize;
    const toml_test_dep = b.dependency("toml", .{
        .target = b.graph.host,
        .optimize = test_optimize,
    });
    if (test_filter) |filter| {
        const scan = testFilterMatches(b, filter);
        if (scan.matched == 0) {
            if (scan.total == 0) {
                std.debug.print(
                    "warning: no `test \"name\"` declaration found under src/, so -Dtest-filter={s} could not be checked\n",
                    .{filter},
                );
            } else {
                std.debug.print(
                    "error: -Dtest-filter={s} selects no named test among the {d} tests under src/ (anonymous `test {{}}` blocks always run and have no name to select)\n" ++
                        "a qualified test name, e.g. `x86.decoder`, contains it as a substring; run without -Dtest-filter, or pass a shorter one\n",
                    .{ filter, scan.total },
                );
                std.process.exit(1);
            }
        }
    }
    const t = b.addTest(.{
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_root.zig"),
            .target = b.graph.host,
            .optimize = test_optimize,
            .imports = &.{
                .{ .name = "toml", .module = toml_test_dep.module("toml") },
            },
        }),
    });
    // runner.zig (and anything importing it) reads build_options; provide
    // defaults matching a plain embedded-stubs native build.
    const test_options = b.addOptions();
    test_options.addOption(bool, "use_fltk", false);
    test_options.addOption(bool, "enable_browser_ui", false);
    test_options.addOption(bool, "embed_stubs", true);
    test_options.addOption(bool, "enable_jit_host", false);
    t.root_module.addOptions("build_options", test_options);
    t.root_module.addOptions("web_assets", web_assets);
    test_step.dependOn(&fmt_check.step);
    test_step.dependOn(&b.addRunArtifact(t).step);
    const test_binary_step = b.step("test-binary", "Install the unit test binary for collection checks");
    test_binary_step.dependOn(&fmt_check.step);
    test_binary_step.dependOn(&b.addInstallFileWithDir(t.getEmittedBin(), .prefix, "test").step);

    // Shipped-level exactness: the host test binary above proves bit
    // results only for the build machine's CPU. The D3D7 vector lanes
    // ship at baseline x86_64 (SSE, no FMA), pentium x86 (scalar x87
    // form) and wasm32; rebuild the same test root for the three shipped
    // levels in the shipped optimize mode and run only the lane/pool
    // exactness filters there, so a level-specific reassociation or
    // fusion fails the gate instead of a probe. The wasm32 binary runs
    // under Node's WASI (a gate preflight tool) through
    // tests/wasm_test_runner.mjs, so no wasmtime is required; the Zig
    // test runner executes natively where the target allows it and as a
    // WASI command where it does not. wasm64 ships the same @Vector
    // form but is deliberately not a leg here: its 64-bit WASI imports
    // need a custom runtime (see the `test-cli` note in README), so
    // Node's WASI preview1 cannot instantiate its test binary.
    const shipped_test_step = b.step("test-shipped", "Run D3D7 lane and fuzz-pool exactness tests at shipped x86_64-baseline, pentium, and wasm32 levels");
    // The lane/pool exactness these filters pin holds only in the shipped
    // mode: run in debug the pentium leg's scalar form fuses/reassociates
    // differently and the filters fail for a mode nobody ships, so an
    // ambient -Doptimize= (or --release=) must not silently re-target this
    // step. Pin it to the shipped mode unless the caller asked for one
    // explicitly; override with -Dshipped-optimize=<mode>.
    const shipped_optimize = b.option(
        std.lang.Optimize,
        "shipped-optimize",
        "Optimize mode for test-shipped (default: safe, the shipped mode)",
    ) orelse .safe;
    shipped_test_step.dependOn(&fmt_check.step);
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
        queryForArch(.x86, null),
    }) |lvl_query| {
        const lvl_target = b.resolveTargetQuery(lvl_query);
        const lvl_toml = b.dependency("toml", .{ .target = lvl_target, .optimize = shipped_optimize });
        const lvl_test = b.addTest(.{
            .filters = &.{ "mat4x4Multiply", "transformVec4", "transformDotSequential", "dotSequential", "getWVPMatrix", "pool claim" },
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/test_root.zig"),
                .target = lvl_target,
                .optimize = shipped_optimize,
                .imports = &.{
                    .{ .name = "toml", .module = lvl_toml.module("toml") },
                },
            }),
        });
        lvl_test.root_module.addOptions("build_options", test_options);
        lvl_test.root_module.addOptions("web_assets", web_assets);
        shipped_test_step.dependOn(&b.addRunArtifact(lvl_test).step);
    }
    {
        // wasm32 ships the same @Vector form (see the step comment above):
        // run its lane filters under Node's WASI. The pool-claim filter is
        // native-only: wasm32 here is single-threaded, so its threads
        // cannot spawn and the every-job-once claim is already pinned by
        // the two native levels above.
        const wasm_target = b.resolveTargetQuery(queryForArch(.wasm32, null));
        const wasm_toml = b.dependency("toml", .{ .target = wasm_target, .optimize = shipped_optimize });
        const wasm_test = b.addTest(.{
            .filters = &.{ "mat4x4Multiply", "transformVec4", "transformDotSequential", "dotSequential", "getWVPMatrix" },
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/test_root.zig"),
                .target = wasm_target,
                .optimize = shipped_optimize,
                .single_threaded = true,
                .imports = &.{
                    .{ .name = "toml", .module = wasm_toml.module("toml") },
                },
            }),
        });
        wasm_test.root_module.addOptions("build_options", test_options);
        wasm_test.root_module.addOptions("web_assets", web_assets);
        const wasm_run = b.addSystemCommand(&.{"bun"});
        wasm_run.addFileArg(b.path("tests/wasm_test_runner.mjs"));
        wasm_run.addArtifactArg(wasm_test);
        shipped_test_step.dependOn(&wasm_run.step);
    }

    // -----------------------------------------------------------------------
    // C++ check step: src/gui/fltk_bridge.cpp without the FLTK link
    // -----------------------------------------------------------------------
    // The gate compiles the bridge on its own, with the flags and include
    // paths the -Dfltk executable gives it and no link: the FLTK executable
    // pulls in X11, Xft and fontconfig, and a warning in one C++ file must not
    // require a display stack to find. The FLTK development headers are the
    // only requirement, and tests/check.sh check_cxx runs this step both
    // locally and in CI.
    // -----------------------------------------------------------------------
    const check_cxx_step = b.step("check-cxx", "Compile src/gui/fltk_bridge.cpp warning-free");
    check_cxx_step.dependOn(&fmt_check.step);
    if (fltk) |layout| {
        const cxx_check = b.addObject(.{
            .name = "fltk_bridge_check",
            .root_module = b.createModule(.{
                .target = b.resolveTargetQuery(fltkQuery(b)),
                .optimize = optimize,
            }),
        });
        // The check object carries the same DWARF the shipped bridge
        // would, so it compiles with the same prefix maps in shipped
        // modes; the warning set stays the shared one either way.
        const check_flags = blk: {
            if (optimize == .debug) break :blk &fltk_bridge_cxx_flags;
            var combined: std.ArrayList([]const u8) = .empty;
            combined.appendSlice(b.allocator, &fltk_bridge_cxx_flags) catch break :blk &fltk_bridge_cxx_flags;
            combined.appendSlice(b.allocator, prefixMapFlags(b)) catch {};
            break :blk combined.toOwnedSlice(b.allocator) catch &fltk_bridge_cxx_flags;
        };
        cxx_check.root_module.addCSourceFile(.{
            .file = b.path("src/gui/fltk_bridge.cpp"),
            .flags = check_flags,
        });
        cxx_check.root_module.addIncludePath(b.path("src/gui"));
        cxx_check.root_module.addSystemIncludePath(fltkIncludeDir(b, layout));
        cxx_check.root_module.link_libc = true;
        cxx_check.root_module.link_libcpp = true;
        check_cxx_step.dependOn(&cxx_check.step);
    } else {
        check_cxx_step.dependOn(&b.addFail(fltk_missing_message).step);
    }

    // -----------------------------------------------------------------------
    // Fuzz step: mutating fuzzer for the untrusted-input parsers
    // -----------------------------------------------------------------------
    // Each target takes the raw bytes a PE file supplies to the parser. The
    // step is separate from `test` so a normal gate stays fast; CI runs it
    // with a short budget, and the seed corpora are replayed under
    // `zig build test` (src/fuzz/replay.zig), which is where leaks and
    // assertion failures become hard failures.
    // -----------------------------------------------------------------------
    const fuzz_step = b.step("fuzz", "Fuzz the PE header, menu, dialog, icon, and import-descriptor walks, the string-table, resource, and export walks, the batch interpreter, the x86 decoder and the x86-to-WASM JIT translator, the MSVCRT printf/scanf and wide-string formatters, the guest SYSTEMTIME date/time formatters, the WebSocket JSON dispatch, and the path translation and the reverse base-relocation walk");
    const fuzz_seconds = b.option(u32, "fuzz-seconds", "Seconds each fuzz target runs") orelse 10;
    // Debug keeps the safety checks (integer overflow, bounds) that a
    // Release fuzzer would drop, so it stays the default. An explicit
    // -Doptimize=/--release= selects that mode instead, so a timed fuzz
    // run never silently measures debug bytes.
    const fuzz_optimize = optimize_opt orelse release_opt orelse .debug;
    const toml_fuzz_dep = b.dependency("toml", .{
        .target = b.graph.host,
        .optimize = fuzz_optimize,
    });
    const fuzz_exe = b.addExecutable(.{
        .name = "zine-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz_main.zig"),
            .target = b.graph.host,
            .optimize = fuzz_optimize,
            .imports = &.{
                .{ .name = "toml", .module = toml_fuzz_dep.module("toml") },
            },
        }),
    });
    const fuzz_build_options = b.addOptions();
    fuzz_build_options.addOption(u32, "fuzz_seconds", fuzz_seconds);
    fuzz_exe.root_module.addOptions("fuzz_options", fuzz_build_options);
    fuzz_step.dependOn(&fmt_check.step);
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_exe).step);
}
