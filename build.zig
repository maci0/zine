const std = @import("std");
const builtin = @import("builtin");
const package_version = @import("build.zig.zon").version;

/// Where a system FLTK 1.4 installation keeps its headers and libraries.
const FltkLayout = struct {
    include_dir: []const u8,
    /// null: the libraries are on the default linker search path.
    lib_dir: ?[]const u8,
    /// The version the headers declare, set on the layout findFltk returns.
    version: []const u8 = "",
};

/// Probed in order for FLTK 1.4.
/// On macOS: Homebrew Apple Silicon (/opt/homebrew), Homebrew Intel (/usr/local),
/// and MacPorts (/opt/local).
/// On Linux: /usr/local (source-built 1.4) and /usr/include (distro FLTK 1.4).
const usr_include = "/usr" ++ std.fs.path.sep_str ++ "include";
const fltk_layouts_macos = [_]FltkLayout{
    .{ .include_dir = "/opt/homebrew/opt/fltk/include", .lib_dir = "/opt/homebrew/opt/fltk/lib" },
    .{ .include_dir = "/usr/local/opt/fltk/include", .lib_dir = "/usr/local/opt/fltk/lib" },
    .{ .include_dir = "/opt/homebrew/include", .lib_dir = "/opt/homebrew/lib" },
    .{ .include_dir = "/usr/local/include", .lib_dir = "/usr/local/lib" },
    .{ .include_dir = "/opt/local/include", .lib_dir = "/opt/local/lib" },
};
const fltk_layouts_linux = [_]FltkLayout{
    .{ .include_dir = "/usr/local/include", .lib_dir = "/usr/local/lib" },
    .{ .include_dir = usr_include, .lib_dir = null },
};
const fltk_layouts = if (builtin.os.tag == .macos) fltk_layouts_macos else fltk_layouts_linux;

const fltk_missing_message = if (builtin.os.tag == .macos)
    "FLTK 1.4 headers not found under Homebrew (/opt/homebrew, /usr/local) or MacPorts (/opt/local). " ++
        "Install FLTK 1.4 with: brew install fltk"
else
    "FLTK 1.4 headers not found under /usr/local/include/FL or " ++ usr_include ++ std.fs.path.sep_str ++ "FL. " ++
        "Install FLTK 1.4 development packages (e.g. libfltk1.4-dev or build FLTK 1.4.5 from source into /usr/local) " ++
        "along with X11 dev packages (libx11-dev libxext-dev libxft-dev libfontconfig1-dev " ++
        "libxinerama-dev libxcursor-dev libxrender-dev libxfixes-dev; for -Darch=x86 add :i386 or lib32 equivalents)";

/// First layout whose FL/Fl.H exists and Enumerations.H declares FLTK 1.4.
/// Existing include dirs are registered as configure deps.
fn findFltk(b: *std.Build) ?FltkLayout {
    for (fltk_layouts) |layout| {
        std.Io.Dir.accessAbsolute(b.graph.io, layout.include_dir, .{}) catch continue;
        b.dependOnDirectoryMetadata(b.graph.cwdRelativePath(layout.include_dir));
        const header = b.pathJoin(&.{ layout.include_dir, "FL", "Fl.H" });
        std.Io.Dir.accessAbsolute(b.graph.io, header, .{}) catch continue;
        const enumerations = b.pathJoin(&.{ layout.include_dir, "FL", "Enumerations.H" });
        const version = declaredVersion(b, enumerations, "FL") orelse continue;
        if (!std.mem.startsWith(u8, version, "1.4.")) continue;
        var found = layout;
        found.version = version;
        return found;
    }
    return null;
}

const wasmer_header = usr_include ++ std.fs.path.sep_str ++ "wasmer.h";

/// Fails configure naming the missing -Dhost dependency before SBOM/translate-c.
fn requireWasmer(b: *std.Build) void {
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
}

/// Parses "major.minor.patch" from <prefix>_MAJOR_VERSION/_MINOR_/_PATCH_ (FLTK)
/// or <prefix>_VERSION_MAJOR/_MINOR/_PATCH (Wasmer), or null on parse failure.
/// Registers the header as a configure dep so upgrades invalidate the cache.
fn declaredVersion(b: *std.Build, header_path: []const u8, comptime prefix: []const u8) ?[]const u8 {
    b.dependOnFileContents(b.graph.cwdRelativePath(header_path));
    const file = std.Io.Dir.openFileAbsolute(b.graph.io, header_path, .{}) catch return null;
    defer file.close(b.graph.io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(b.graph.io, &buf);
    const source = reader.interface.allocRemaining(b.allocator, .limited(64 << 10)) catch return null;
    defer b.allocator.free(source);
    var parts: [3]u32 = undefined;
    inline for (&parts, .{ "MAJOR", "MINOR", "PATCH" }) |*part, name| {
        part.* = headerDefineValue(source, prefix ++ "_" ++ name ++ "_VERSION") orelse
            headerDefineValue(source, prefix ++ "_VERSION_" ++ name) orelse return null;
    }
    return b.fmt("{d}.{d}.{d}", .{ parts[0], parts[1], parts[2] });
}

fn headerDefineValue(source: []const u8, name: []const u8) ?u32 {
    // The header text is searched at runtime, so the needle is built at runtime
    // too, with the allocator-independent mem.print into a stack buffer.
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

/// A directory holding only the layout's FL/. Putting /usr/include itself on
/// the path (the Debian layout) would put the host's libc headers ahead of
/// the ones Zig supplies for the target.
fn fltkIncludeDir(b: *std.Build, layout: FltkLayout) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    _ = wf.addCopyDirectory(b.graph.cwdRelativePath(b.pathJoin(&.{ layout.include_dir, "FL" })), "FL", .{});
    return wf.getDirectory();
}

// One warning set for src/gui/fltk_bridge.cpp, shared by the -Dfltk
// executable and the gate's check-cxx step: a warning only one of them reports
// could merge past the gate. The FLTK headers reach the compiler as a system
// include, so their own warnings do not fail either compile.
//
// -Weverything is the whole clang set rather than the handful -Wall names,
// and the suppressions below are exactly the warnings the bridge does not yet
// compile clean under. -Wsign-conversion and the two implicit float
// conversions it implies fire in the font table lookup and the input
// replace; -Wold-style-cast is every C cast in the file;
// -Wunsafe-buffer-usage flags the pointer arithmetic the pixel blits are
// written as. -Wpadded is struct layout noise and -Wc++98-compat rejects
// the C++11 this file is pinned to. Drop a suppression only when its findings
// are fixed. -Wno-implicit-float-conversion also covers
// implicit-int-float-conversion. -Wused-but-marked-unused is not a finding in
// this file: glibc's clang _FORTIFY_SOURCE wrappers (bits/stdio2.h) are static
// __attribute__((__unused__)), so every fortified snprintf call trips it (12
// errors under check-cxx, none in a build without fortify).
// -Wno-gcc-install-dir-libstdcxx silences a clang driver notice about which
// host GCC directory would be preferred; -Werror would promote it before any
// source is read. -Wdate-time is named explicitly although -Weverything enables
// it, so a later suppression cannot lift the ban on `__DATE__`/`__TIME__`. The
// bridge carries checkout and toolchain paths in its DWARF and type strings
// (DW_AT_comp_dir, absolute libcxx headers), so every shipped compile
// names prefix maps stripping them; a debug (-O0) compile is exempt
// like the other artifacts, whose debug DWARF is path-dependent by
// design (see the `strip` notes on the native exes).
const fltk_bridge_cxx_flags = [_][]const u8{
    "-std=c++11",
    // _FORTIFY_SOURCE needs optimization to wrap the fortified libc calls
    // (glibc disables it at -O0); level 2 is the widely deployed setting.
    // A debug (-O0) compile has no wrappers.
    "-D_FORTIFY_SOURCE=2",
    // -Wdate-time (fatal under -Werror) keeps a `__DATE__`/`__TIME__`
    // wall-clock stamp out of the shipped FLTK executable. -ffile-prefix-map
    // cannot name the checkout here, because this list is comptime and shared
    // with check-cxx. The reproducible gate's stripped shipped artifacts guard
    // against path leakage from this TU; do not add a per-build map without
    // removing the shared-list design.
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
    // Exact toolchain pin, enforced by the build so a bare `zig build` cannot
    // ship bytes another patch release produced. `.minimum_zig_version` is only
    // a floor to Zig; tests/check.sh refuses any other version, and this
    // refuses it outside the gate too. Bump the zon field to move the project
    // forward.
    if (!std.mem.eql(u8, builtin.zig_version_string, @import("build.zig.zon").minimum_zig_version)) {
        @compileError("zig " ++ builtin.zig_version_string ++ " cannot build this tree; install zig " ++ @import("build.zig.zon").minimum_zig_version ++ " (see build.zig.zon)");
    }
}

/// What a trimmed line opens, when it opens a test block: anonymous `test {`,
/// `test "name" {`, or `test decl {`. Null for anything else, including a
/// bare `test` prefix (an identifier starting with those letters).
const TestDecl = union(enum) { anonymous, named: []const u8, decl: []const u8 };

fn testDecl(line: []const u8) ?TestDecl {
    if (!std.mem.startsWith(u8, line, "test")) return null;
    const after = line["test".len..];
    const rest = std.mem.trimStart(u8, after, " \t");
    if (rest.len == 0) return null;
    if (rest[0] == '{') return .anonymous;
    if (rest.len == after.len) return null;
    if (rest[0] == '"') {
        const close = std.mem.indexOfScalar(u8, rest[1..], '"') orelse return null;
        return .{ .named = rest[1..][0..close] };
    }
    if (!(std.ascii.isAlphabetic(rest[0]) or rest[0] == '_')) return null;
    var i: usize = 1;
    while (i < rest.len and (std.ascii.isAlphanumeric(rest[i]) or rest[i] == '_' or rest[i] == '.')) i += 1;
    if (!std.mem.startsWith(u8, std.mem.trimStart(u8, rest[i..], " \t"), "{")) return null;
    return .{ .decl = rest[0..i] };
}

/// Counts the test declarations (`test "name" {`, anonymous `test {`, and
/// `test decl {`) under src/ that a `-Dtest-filter` would select, and reports
/// the total found. A filter that matches nothing otherwise passes after a full
/// compile: the build runner reports "run test success" with no test count.
///
/// Zig matches the filter against the qualified test name, which spells the
/// source path with dots and without the extension: `x86.decoder` selects the
/// tests in src/x86/decoder.zig, while `x86/decoder` and `log.zig` select no
/// named test. Each declaration is therefore matched against its
/// full qualified name (`<dotted path>.test.<name>`, or
/// `<dotted path>.decltest.<decl>` for `test decl`), not against the raw line:
/// a substring that occurs only before `test` in the line (`test` itself, or
/// leading whitespace) must not count. Anonymous `test {` declarations get a
/// synthetic name the compiler assigns (`<dotted path>.test_<n>`, in file
/// order) and always run under any filter, so they count as matched for every
/// filter, including one that names a different test or matches nothing:
/// filtering never excludes them (verified against `zig test` on this pinned
/// toolchain). This check therefore only establishes that a filtered run
/// selected at least one named test or an anonymous one.
///
/// The scan covers every file in src/ rather than the ones src/test_root.zig
/// reaches, which can only over-count: a filter that matches here matches a
/// reachable test, so the check fires only when the compiler would have run
/// nothing. A scan that finds no declarations at all, or hits an unreadable
/// file, reports the total as inconclusive (0) rather than failing, so neither
/// a change to the declaration syntax nor an unreadable file is reported as a
/// filter that matches nothing.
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
        std.mem.replaceScalar(u8, dotted, '/', '.');

        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const decl = testDecl(std.mem.trimStart(u8, line, " \t")) orelse continue;
            total += 1;
            const qualified = switch (decl) {
                // Anonymous tests always run (see the note above), so they
                // match every filter.
                .anonymous => {
                    matched += 1;
                    continue;
                },
                .named => |name| b.fmt("{s}.test.{s}", .{ dotted, name }),
                .decl => |name| b.fmt("{s}.decltest.{s}", .{ dotted, name }),
            };
            defer gpa.free(qualified);
            if (std.mem.find(u8, qualified, filter) != null) matched += 1;
        }
    }
    return .{ .matched = matched, .total = total };
}

/// Target query for FLTK builds: on Linux hosts targeting Linux, pin the
/// glibc version to the host so the system FLTK shared libraries link cleanly.
fn fltkQuery(b: *std.Build, arch: std.Target.Cpu.Arch, os_override: ?std.Target.Os.Tag) std.Target.Query {
    var query = queryForArch(arch, os_override);
    if (query.os_tag == .linux and b.graph.host.result.os.tag == .linux) {
        query.glibc_version = b.graph.host.result.os.versionRange().gnuLibCVersion();
    }
    return query;
}

fn queryForArch(arch: std.Target.Cpu.Arch, os_override: ?std.Target.Os.Tag) std.Target.Query {
    if (os_override) |os_tag| {
        if (os_tag == .macos and (arch == .aarch64 or arch == .x86_64)) {
            return .{ .cpu_arch = arch, .os_tag = .macos };
        }
        if (os_tag == .linux and arch == .aarch64) {
            return .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu };
        }
    }
    return switch (arch) {
        .x86 => .{
            .cpu_arch = .x86,
            .os_tag = .linux,
            // glibc, matching the x86_64 query below: Zig's default
            // musl ABI gives a dynamic binary needing
            // /lib/ld-linux.so.2's musl twin, absent on glibc hosts.
            // The static link still serves musl hosts.
            .abi = .gnu,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.pentium },
            // Disable SIMD to match legacy 32-bit x86 target and avoid stack alignment
            // issues with Win32 binaries expecting 4-byte aligned stacks.
            .cpu_features_sub = std.Target.x86.featureSet(&.{ .sse, .sse2, .avx, .avx2 }),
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
            .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .simd128 }),
        },
        .wasm64 => .{
            .cpu_arch = .wasm64,
            .os_tag = .wasi,
            .cpu_features_add = std.Target.wasm.featureSet(&.{ .bulk_memory, .sign_ext, .nontrapping_fptoint, .simd128 }),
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
    if (os_tag == .linux and arch == .aarch64) return "zine.aarch64-linux";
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
/// are physical, so mapping only one spelling leaves the other in the bytes
/// (verified on this pinned toolchain). The lib dir comes from `zig env`'s own
/// report shape (`b.graph.zig_exe`'s parent's `lib/`); an unresolvable spelling
/// is skipped rather than failing a build whose artifacts strip anyway. A debug
/// compile needs no maps (its DWARF is path-dependent by design, see the
/// `strip` notes), so the caller gates on optimize.
fn prefixMapFlags(b: *std.Build) []const []const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    // Physical checkout: realpath of the build root.
    var physical_buf: [std.posix.PATH_MAX]u8 = undefined;
    const physical = physical_buf[0 .. std.Io.Dir.cwd().realPathFile(b.graph.io, ".", &physical_buf) catch 0];
    addPrefixMaps(b, &flags, physical);
    // Logical checkout: `$PWD`, which clang prefers for DW_AT_comp_dir
    // when it still names this directory. Validated against the physical
    // path so a stale `$PWD` from another directory maps nothing.
    const pwd = b.graph.environ_map.get("PWD") orelse "";
    if (std.fs.path.isAbsolute(pwd) and !std.mem.eql(u8, pwd, physical)) {
        var real_buf: [std.posix.PATH_MAX]u8 = undefined;
        const real = real_buf[0 .. std.Io.Dir.realPathFileAbsolute(b.graph.io, pwd, &real_buf) catch 0];
        if (real.len > 0 and std.mem.eql(u8, real, physical)) addPrefixMaps(b, &flags, pwd);
    }
    // Toolchain lib dir: the parent of the zig executable's directory is
    // the install root; its `lib/` holds the stdlib and libcxx headers
    // absolute paths reach into DWARF and type strings.
    if (std.fs.path.dirname(b.graph.zig_exe)) |zig_dir| {
        if (std.fs.path.dirname(zig_dir)) |install_root| addPrefixMaps(b, &flags, b.pathJoin(&.{ install_root, "lib" }));
    }
    return flags.items;
}

fn addPrefixMaps(b: *std.Build, flags: *std.ArrayList([]const u8), old: []const u8) void {
    if (old.len == 0) return;
    for ([_][]const u8{ "file", "debug", "macro" }) |kind| {
        flags.append(b.allocator, b.fmt("-f{s}-prefix-map={s}=.", .{ kind, old })) catch @panic("OOM");
    }
}

/// The bridge's compile flags. Shipped modes strip the Zig side but not the
/// C++ TU's DWARF/type strings, so they add the prefix maps; a debug compile
/// keeps paths by design.
fn fltkBridgeFlags(b: *std.Build, optimize: std.lang.Optimize) []const []const u8 {
    if (optimize == .debug) return &fltk_bridge_cxx_flags;
    return std.mem.concat(b.allocator, []const u8, &.{ &fltk_bridge_cxx_flags, prefixMapFlags(b) }) catch @panic("OOM");
}

fn addLibraryPathIfPresent(b: *std.Build, module: *std.Build.Module, dir: []const u8) void {
    std.Io.Dir.accessAbsolute(b.graph.io, dir, .{}) catch return;
    module.addLibraryPath(b.graph.cwdRelativePath(dir));
}

fn addNativeExe(
    b: *std.Build,
    arch: std.Target.Cpu.Arch,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    toml_mod: *std.Build.Module,
    win2kcss_mod: *std.Build.Module,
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
                .{ .name = "win2kcss", .module = win2kcss_mod },
            },
        }),
    });

    // DWARF records absolute source paths (DW_AT_comp_dir) and absolute
    // toolchain paths for std, so an unstripped artifact differs by checkout
    // directory and by host. Debug builds keep them.
    exe.root_module.strip = optimize != .debug;

    // Move the host binary to a high address so the low address
    // space (0x00400000+) is free for guest Win32 PEs.
    // On x86: 0x70000000 (same approach Wine uses)
    // On x86_64: 0x70000000 (same as x86, within the low 4GB for MAP_32BIT compat)
    // On macOS: Mach-O reserves the low 4GB (__PAGEZERO) and runs the guest
    // through the software interpreter, so no custom image_base is set.
    // Move the host binary to a high address so the low address
    // space (0x00400000+) is free for guest Win32 PEs.
    // On Linux x86/x86_64: 0x70000000 (same approach Wine uses).
    // On Linux aarch64 and macOS aarch64: guest runs through GuestMemory.
    // On macOS x86_64: keep __TEXT at 0x100000000 (above 4 GiB) and reserve
    // header padding for `patch_macos_lowmem` to shrink __PAGEZERO to 0x1000
    // and append __ZINE_LOW.
    if (target.result.os.tag == .linux and (arch == .x86 or arch == .x86_64)) {
        exe.image_base = 0x70000000;
    } else if (target.result.os.tag == .macos) {
        exe.root_module.link_libc = true;
        if (arch == .x86_64) {
            exe.pagezero_size = 0x70000000;
            exe.headerpad_size = 0x100;
        }
    }

    // FLTK native GUI backend (optional, supported on Linux x86/x86_64 and macOS).
    if (fltk) |layout| {
        // shortcut: use the supported translation step; switch to the translate-c package before Zig 0.18.
        const bridge = b.addTranslateC(.{ .root_source_file = b.path("src/gui/fltk_bridge.h"), .target = target, .optimize = optimize });
        exe.root_module.addImport("fltk_bridge", bridge.createModule());
        exe.root_module.addCSourceFile(.{
            .file = b.path("src/gui/fltk_bridge.cpp"),
            .flags = fltkBridgeFlags(b, optimize),
        });
        exe.root_module.addIncludePath(b.path("src/gui"));
        exe.root_module.addSystemIncludePath(fltkIncludeDir(b, layout));
        exe.root_module.linkSystemLibrary("fltk", .{});
        exe.root_module.linkSystemLibrary("fltk_images", .{});
        exe.root_module.link_libc = true;
        exe.root_module.link_libcpp = true;

        if (layout.lib_dir) |dir| {
            if (arch == .x86 and std.mem.eql(u8, dir, "/usr/local/lib")) addLibraryPathIfPresent(b, exe.root_module, "/usr/local/lib32");
            exe.root_module.addLibraryPath(b.graph.cwdRelativePath(dir));
        }
        if (target.result.os.tag == .macos) {
            exe.root_module.linkFramework("Cocoa", .{});
        } else {
            // 32-bit Linux FLTK library paths: Arch uses /usr/lib32,
            // Debian/Ubuntu multiarch uses /usr/lib/i386-linux-gnu, and
            // 32-bit hosts use /usr/lib.
            const system_dirs: []const []const u8 = if (arch == .x86)
                &.{ "/usr/lib/i386-linux-gnu", "/usr/lib32", "/usr/lib" }
            else if (arch == .aarch64)
                &.{ "/usr/lib/aarch64-linux-gnu", "/usr/lib" }
            else
                &.{ "/usr/lib/x86_64-linux-gnu", "/usr/lib" };
            for (system_dirs) |dir| addLibraryPathIfPresent(b, exe.root_module, dir);
            for ([_][]const u8{ "X11", "Xext", "Xft", "fontconfig", "Xinerama", "Xcursor", "Xrender", "Xfixes", "pthread" }) |name| {
                exe.root_module.linkSystemLibrary(name, .{});
            }
            // Linking libc turns on stack canaries, read from fs:0x28. Host code
            // runs with FS on the guest TEB after setupFS, so every canary check
            // spanning the switch fails. The static build has none either.
            exe.root_module.stack_protector = false;
        }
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
    const absolute = try std.mem.replaceOwned(u8, allocator, content, absolute_path, reference.url);
    return std.mem.replaceOwned(u8, allocator, absolute, reference.path, reference.url);
}

/// The bytes an embedded text asset is served as: the source with its comments
/// removed. Comments are about half the stylesheet's compressed size and a
/// quarter of the script's. Only the embedded copy is stripped: the disk branch
/// in `web_ui.zig` serves the source as written, so a build never changes what
/// a checkout serves by path.
///
/// Both walks track string, template and (for script) regex context and copy
/// those spans verbatim; a `//` or `/*` inside one is data, not a comment.
/// Anything the walk cannot classify is copied through unchanged, which costs
/// bytes but never changes meaning.
fn strippedAsset(allocator: std.mem.Allocator, path: []const u8, content: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, path, ".css")) return collapseLeadingWhitespace(allocator, try stripCssComments(allocator, content));
    if (std.mem.endsWith(u8, path, ".js")) return collapseLeadingWhitespace(allocator, try stripJsComments(allocator, content));
    if (std.mem.endsWith(u8, path, ".html") or std.mem.endsWith(u8, path, ".svg")) return collapseLeadingWhitespace(allocator, try stripHtmlComments(allocator, content));
    return content;
}

/// Collapse each line's leading spaces to nothing, and drop lines that held
/// only spaces (the blank lines the comment strippers leave where a comment
/// stood). Runs only on the comment-stripped copy, where leading spaces are
/// pure layout because no line begins inside a string, template or regex:
/// quoted strings end at their newline, the assets' template literals are
/// single-line, the document has no `<pre>` or `<textarea>` content whose
/// leading spaces render, and the SVG favicon has no `<text>`. A
/// whitespace-only line's newline can go too without joining two tokens: the
/// previous line's newline is kept, so one newline separates the neighbours,
/// which is safe for ASI in the script and for whitespace in the stylesheet and
/// the document. Tabs at a line start are left alone: neither asset indents
/// with them, and a tab at a line start in source is inside a literal the
/// walker copied whole, so a line holding only tabs keeps its newline here too.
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
            pending_newline = true;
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

/// Copies the byte at `i`, and the byte it escapes when it is a backslash.
fn copyChar(out: *std.Io.Writer, content: []const u8, i: *usize) !u8 {
    const c = content[i.*];
    const len: usize = if (c == '\\' and i.* + 1 < content.len) 2 else 1;
    try out.writeAll(content[i.*..][0..len]);
    i.* += len;
    return c;
}

/// Skips the `/* ... */` comment at `i`, copying the newlines it spans.
fn skipBlockComment(out: *std.Io.Writer, content: []const u8, i: *usize) !void {
    i.* += 2;
    while (i.* + 1 < content.len and !std.mem.startsWith(u8, content[i.*..], "*/")) : (i.* += 1) {
        if (content[i.*] == '\n') try out.writeByte('\n');
    }
    i.* += 2;
}

/// Drop `/* ... */` comments, keeping the newlines they span so a line number in
/// either copy still names the same rule. `/*` inside a quoted string is data.
fn stripCssComments(allocator: std.mem.Allocator, content: []const u8) ![]const u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(allocator, content.len);
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '"' or c == '\'') {
            try out.writer.writeByte(c);
            i += 1;
            while (i < content.len) {
                const s = try copyChar(&out.writer, content, &i);
                if (s == c) break;
            }
        } else if (c == '/' and i + 1 < content.len and content[i + 1] == '*') {
            try skipBlockComment(&out.writer, content, &i);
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
            try out.writer.writeByte(c);
            i += 1;
            while (i < content.len) {
                const s = try copyChar(&out.writer, content, &i);
                if (s == c or s == '\n') break;
            }
            operand_end = true;
        } else if (c == '`') {
            try out.writer.writeByte(c);
            i += 1;
            var depth: usize = 0;
            while (i < content.len) {
                const s = try copyChar(&out.writer, content, &i);
                if (depth == 0 and s == '$' and i < content.len and content[i] == '{') {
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
            try skipBlockComment(&out.writer, content, &i);
        } else if (c == '/' and !operand_end) {
            // A regex literal: copy to its closing `/`, honoring `[...]` classes
            // and escapes, then its flags. An unterminated one is copied as-is.
            try out.writer.writeByte(c);
            i += 1;
            var in_class = false;
            while (i < content.len) {
                const s = try copyChar(&out.writer, content, &i);
                if (s == '[') {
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

/// Drop `<!-- ... -->` comments.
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
        // Only the embedded copy, which every visitor downloads, is stripped of
        // comments (see `strippedAsset`). The digest below is over these served
        // bytes. The source digest is carried alongside so the server can match
        // an unedited disk copy to the stripped embedded one by hash; their
        // bytes never compare equal.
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

        // Both representations are embedded: the server matches a request's URL
        // against the digest of the content it holds, and answers with the
        // content or its compressed variant.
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
        // digest, because it names the assets that can. The option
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
const sbom_win2kcss_version = "0.12.0";
const sbom_win2kcss_sha256 = "e167fc361cf4af8d6692247b05e0484af747e72a83c915a43795184ab76bde4b";

// The SHA-256 of the vendored VanJS repackaging, as hex. VanJS has no upstream
// version recorded in this tree (the vendored file is a re-wrap, so it matches
// no published artifact), so the digest is what checks its bytes: the build
// refuses to configure on a mismatch, and the inventory carries the same value
// so a consumer can verify the shipped copy. The vendored file's header points
// here.
const sbom_vanjs_sha256 = "8136cb3c24633cbbb26b0dc7154a739d532ef9a0c4f8dd32bb4df752f99ae4c5";

/// A library a build links from the host, as the SBOM describes it.
const SystemLibrary = struct {
    name: []const u8,
    version: []const u8,
    /// Entries of the CycloneDX `licenses` array.
    licenses: []const u8,
    website: []const u8,
    consumer: []const u8,
};

/// CycloneDX 1.5 inventory of the third-party components behind a shipped
/// artifact. Downstream consumers and vulnerability scanners cannot recover
/// this by reading the manifests, so it is generated and installed next to the
/// binaries; `zig build sbom` writes it alone.
///
/// The system libraries linked only under -Dfltk (FLTK 1.4 and X11/Cocoa)
/// and under -Dhost (libwasmer) are undeclared system dependencies: no version
/// is pinned in-tree, they arrive from the host package manager, and the FLTK
/// binary is not covered by the byte-identical-rebuild gate. They appear in
/// the inventory only when the build that produced this document actually
/// links them, so a default install never claims a component it does not
/// contain, and a -Dfltk install names its LGPL-licensed library. Each records
/// the exact version its own header declares (declaredVersion).
///
/// No timestamp and no serial number: the byte-identical rebuild gate compares
/// two builds of one commit, and a generated identity would differ between
/// them.
///
/// The Zig version is the compiler's own `zig_version_string`, so the inventory
/// names the toolchain that produced the bytes, not the one build.zig.zon asks
/// for. A rebuild reproduces the artifact only when the two agree.
fn addSbom(b: *std.Build, system_libraries: []const SystemLibrary) void {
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

    const zine_ref = "pkg:generic/zine@" ++ package_version;
    const toml_ref = "pkg:github/sam701/zig-toml@" ++ sbom_toml_commit;
    const win2kcss_ref = "pkg:github/maci0/win2kcss@v" ++ sbom_win2kcss_version;
    // generic, not npm: the vendored bytes are a local repackaging that
    // matches no published artifact (see sbom_vanjs_sha256), so an npm purl
    // would name a package the inventory cannot verify against.
    const vanjs_ref = "pkg:generic/vanjs";

    // The system-library fragments: each starts with the comma that separates
    // it from the entry before it, so any number of them stays valid JSON.
    var components: []const u8 = "";
    var zine_edge: []const u8 = "";
    var edges: []const u8 = "";
    for (system_libraries) |library| {
        const ref = b.fmt("pkg:generic/{s}@{s}", .{ library.name, library.version });
        components = b.fmt("{s},\n" ++
            "    {{\n" ++
            "      \"type\": \"library\",\n" ++
            "      \"bom-ref\": \"{s}\",\n" ++
            "      \"name\": \"{s}\",\n" ++
            "      \"version\": \"{s}\",\n" ++
            "      \"purl\": \"{s}\",\n" ++
            "      \"licenses\": [ {s} ],\n" ++
            "      \"externalReferences\": [\n" ++
            "        {{ \"type\": \"website\", \"url\": \"{s}\" }}\n" ++
            "      ],\n" ++
            "      \"properties\": [\n" ++
            "        {{ \"name\": \"zine:consumer\", \"value\": \"{s}\" }},\n" ++
            "        {{ \"name\": \"zine:unpinnedSystemDependency\", \"value\": \"true\" }}\n" ++
            "      ]\n" ++
            "    }}", .{ components, ref, library.name, library.version, ref, library.licenses, library.website, library.consumer });
        zine_edge = b.fmt("{s}, \"{s}\"", .{ zine_edge, ref });
        edges = b.fmt("{s},\n    {{ \"ref\": \"{s}\", \"dependsOn\": [] }}", .{ edges, ref });
    }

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
        // the license expression below is transcribed from, and its own comment
        // records that it is a repackaging. No version: the tree does not
        // record which upstream release it came from. The digest identifies the
        // vendored bytes, and addSbom re-checks it against the file on every
        // configure.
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
        "    {\n" ++
        "      \"type\": \"library\",\n" ++
        "      \"bom-ref\": \"" ++ win2kcss_ref ++ "\",\n" ++
        "      \"name\": \"win2kcss\",\n" ++
        "      \"version\": \"" ++ sbom_win2kcss_version ++ "\",\n" ++
        "      \"purl\": \"" ++ win2kcss_ref ++ "\",\n" ++
        "      \"licenses\": [ { \"license\": { \"id\": \"MIT\" } } ],\n" ++
        "      \"hashes\": [ { \"alg\": \"SHA-256\", \"content\": \"" ++ sbom_win2kcss_sha256 ++ "\" } ],\n" ++
        "      \"externalReferences\": [\n" ++
        "        { \"type\": \"vcs\", \"url\": \"https://github.com/maci0/win2kcss\" },\n" ++
        "        { \"type\": \"distribution\", \"url\": \"https://github.com/maci0/win2kcss/releases/download/v" ++ sbom_win2kcss_version ++ "/win2kcss-" ++ sbom_win2kcss_version ++ ".tar.gz\" }\n" ++
        "      ],\n" ++
        "      \"properties\": [\n" ++
        "        { \"name\": \"zine:consumer\", \"value\": \"src/gui/web_ui.zig\" },\n" ++
        "        { \"name\": \"zine:vendored\", \"value\": \"src/gui/win2kcss\" },\n" ++
        "        { \"name\": \"zine:licenseFile\", \"value\": \"share/licenses/zine/win2kcss.LICENSE\" }\n" ++
        "      ]\n" ++
        "    }";
    const document_full = b.fmt("{s}{s}\n" ++
        "  ],\n" ++
        "  \"dependencies\": [\n" ++
        "    {{ \"ref\": \"" ++ zine_ref ++ "\", \"dependsOn\": [ \"" ++ toml_ref ++ "\", \"" ++ vanjs_ref ++ "\", \"" ++ win2kcss_ref ++ "\"{s} ] }},\n" ++
        "    {{ \"ref\": \"" ++ toml_ref ++ "\", \"dependsOn\": [] }},\n" ++
        "    {{ \"ref\": \"" ++ vanjs_ref ++ "\", \"dependsOn\": [] }},\n" ++
        "    {{ \"ref\": \"" ++ win2kcss_ref ++ "\", \"dependsOn\": [] }}{s}\n" ++
        "  ]\n" ++
        "}}\n", .{ document, components, zine_edge, edges });

    const generated = b.addWriteFiles();
    const document_path = generated.add("zine.cdx.json", document_full);
    const install_document = b.addInstallFileWithDir(document_path, .prefix, "share/zine/sbom/zine.cdx.json");
    b.getInstallStep().dependOn(&install_document.step);
    const sbom_step = b.step("sbom", "Write the CycloneDX SBOM to the install prefix");
    sbom_step.dependOn(&install_document.step);
}

/// Builds the `win2kcss` module embedding the vendored dist assets served under `/win2kcss/`.
fn createWin2kcssModule(b: *std.Build) *std.Build.Module {
    const assets = [_]struct { path: []const u8, content_type: []const u8 }{
        .{ .path = "css/tokens.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/core.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/shell.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/cursors.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/extras.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/controls.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/dialogs.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/pickers.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "css/explorer.min.css", .content_type = "text/css; charset=utf-8" },
        .{ .path = "js/global.min.js", .content_type = "application/javascript; charset=utf-8" },
    };
    const wf = b.addWriteFiles();
    var src: std.ArrayList(u8) = .empty;
    src.appendSlice(b.allocator,
        \\pub const File = struct { path: []const u8, content_type: []const u8, bytes: []const u8 };
        \\pub const files = [_]File{
        \\
    ) catch @panic("OOM");
    for (assets) |a| {
        _ = wf.addCopyFile(b.path(b.fmt("src/gui/win2kcss/{s}", .{a.path})), a.path);
        src.appendSlice(b.allocator, b.fmt("    .{{ .path = \"{s}\", .content_type = \"{s}\", .bytes = @embedFile(\"{s}\") }},\n", .{ a.path, a.content_type, a.path })) catch @panic("OOM");
    }
    src.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return b.createModule(.{ .root_source_file = wf.add("win2kcss.zig", src.items) });
}

/// A test binary over src/test_root.zig, which reaches registry_config.zig, the
/// one consumer of the pinned toml package: without that import the parse path
/// is unanalyzable under `zig build test`.
fn addRootTest(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    filters: []const []const u8,
    build_options: *std.Build.Step.Options,
    web_assets: *std.Build.Step.Options,
) *std.Build.Step.Compile {
    const toml_dep = b.dependency("toml", .{ .target = target, .optimize = optimize });
    const win2kcss_mod = createWin2kcssModule(b);
    const t = b.addTest(.{
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_root.zig"),
            .target = target,
            .optimize = optimize,
            .single_threaded = if (target.result.cpu.arch == .wasm32) true else null,
            .imports = &.{
                .{ .name = "toml", .module = toml_dep.module("toml") },
                .{ .name = "win2kcss", .module = win2kcss_mod },
            },
        }),
    });
    t.root_module.addOptions("build_options", build_options);
    t.root_module.addOptions("web_assets", web_assets);
    if (target.result.os.tag == .macos and target.result.cpu.arch == .x86_64) {
        t.root_module.link_libc = true;
        t.pagezero_size = 0x70000000;
        t.headerpad_size = 0x100;
    }
    return t;
}

/// Host build tool that patches `x86_64-macos` executables so the low 2 GiB
/// address space is reservable and free for native 32-bit compat guests.
fn addMacosLowMemPatcher(b: *std.Build) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "patch-macos-lowmem",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/patch_macos_lowmem.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
}

fn patchMacosX64Binary(b: *std.Build, patcher: *std.Build.Step.Compile, exe: *std.Build.Step.Compile, out_name: []const u8) std.Build.LazyPath {
    const run = b.addRunArtifact(patcher);
    run.addFileArg(exe.getEmittedBin());
    return run.addOutputFileArg(out_name);
}

/// Runs the CLI suite as part of `step`. `args` are the version line to expect
/// and a runner, if any; the caller appends the program under test.
fn addCliTest(b: *std.Build, step: *std.Build.Step, args: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"bash"});
    run.addFileArg(b.path("tests/test_cli.sh"));
    run.addArgs(args);
    step.dependOn(&run.step);
    return run;
}

pub fn build(b: *std.Build) void {
    const web_assets = embeddedWebAssets(b) catch @panic("failed to embed Web UI assets");
    const arch = b.option(std.Target.Cpu.Arch, "arch", "Target architecture (x86, x86_64, aarch64, wasm32, or wasm64)");
    const os_override = b.option(std.Target.Os.Tag, "os", "Override target OS (e.g. macos with -Darch=x86_64, linux with -Darch=aarch64)");
    const build_all = b.option(bool, "all", "Build all targets (x86 + x86_64 + wasm32 + wasm64)") orelse false;

    const use_fltk = b.option(bool, "fltk", "Enable FLTK native GUI backend (Linux x86/x86_64 and macOS)") orelse false;
    const build_host = b.option(bool, "host", "Build zine-host (wasmer wrapper with JIT support; needs /usr/include/wasmer.h, -lwasmer, and cc on PATH)") orelse false;
    if (build_host) requireWasmer(b);
    const embed_stubs = !(b.option(bool, "external-stubs", "Load Win32 stubs from external DLLs instead of embedding them") orelse false);
    const enable_jit_host = b.option(bool, "jit_host", "Enable JIT host imports (requires zine-host or browser)") orelse false;
    const enable_browser_ui = b.option(bool, "browser_ui", "Enable browser WASM canvas/input/audio host imports (wasm32/wasm64)") orelse false;

    // safe by default: users run the artifacts `zig build` installs, and Zig's
    // default (debug) leaves them unoptimized and large. -Doptimize=debug is
    // still available for a debugging loop, and --release=<mode> keeps its
    // usual meaning.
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
    const macos_lowmem_patcher = addMacosLowMemPatcher(b);

    const default_arch: std.Target.Cpu.Arch = if (b.graph.host.result.os.tag == .macos or
        (b.graph.host.result.os.tag == .linux and b.graph.host.result.cpu.arch == .aarch64))
        b.graph.host.result.cpu.arch
    else
        .x86;
    const archs_to_build: []const std.Target.Cpu.Arch = if (build_all)
        &.{ .x86, .x86_64, .wasm32, .wasm64 }
    else if (arch) |a|
        @as([]const std.Target.Cpu.Arch, &.{a})
    else
        &.{default_arch};

    const fltk = findFltk(b);
    if (use_fltk) {
        if (arch) |a| if (a == .wasm32 or a == .wasm64) {
            std.log.err("-Dfltk is only supported on native targets (x86, x86_64, aarch64), got -Darch={s}", .{@tagName(a)});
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
        const is_host_default = (arch == null and os_override == null and !build_all and
            (b.graph.host.result.os.tag == .macos or
                (b.graph.host.result.os.tag == .linux and b.graph.host.result.cpu.arch == .aarch64)));
        const is_native_target = (a != .wasm32 and a != .wasm64);
        const target = if (is_host_default)
            b.graph.host
        else
            b.resolveTargetQuery(if (use_fltk and is_native_target) fltkQuery(b, a, os_override) else queryForArch(a, os_override));

        const toml_dep = b.dependency("toml", .{
            .target = target,
            .optimize = optimize,
        });
        if (a == archs_to_build[0]) {
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("LICENSE"), .prefix, "share/licenses/zine/LICENSE").step);
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(toml_dep.path("LICENSE"), .prefix, "share/licenses/zine/zig-toml.LICENSE").step);
            // VanJS and win2kcss are vendored into the binary; shipping their
            // license texts alongside keeps the attribution grants traceable.
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/gui/van.LICENSE"), .prefix, "share/licenses/zine/van.LICENSE").step);
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/gui/win2kcss/LICENSE"), .prefix, "share/licenses/zine/win2kcss.LICENSE").step);
            var system_libraries: std.ArrayList(SystemLibrary) = .empty;
            if (use_fltk) system_libraries.append(b.allocator, .{
                .name = "fltk",
                .version = fltk.?.version,
                // LGPL-2.0-or-later with a static-linking exception (its own
                // license text, /usr/share/doc/libfltk1.3-dev/copyright on
                // Debian): the SPDX id names the grant a scanner keys on, the
                // LicenseRef the exception.
                .licenses = "{ \"license\": { \"id\": \"LGPL-2.0-or-later\" } }, { \"expression\": \"LicenseRef-FLTK-static-linking-exception\" }",
                .website = "https://www.fltk.org",
                .consumer = "src/gui/fltk_bridge.cpp (only under -Dfltk)",
            }) catch @panic("OOM");
            if (build_host) {
                const version = declaredVersion(b, wasmer_header, "WASMER") orelse {
                    std.log.err("{s} did not declare WASMER_VERSION_MAJOR/WASMER_VERSION_MINOR/WASMER_VERSION_PATCH; cannot record the linked version in the SBOM", .{wasmer_header});
                    @panic("Wasmer version unreadable");
                };
                system_libraries.append(b.allocator, .{
                    .name = "wasmer",
                    .version = version,
                    .licenses = "{ \"license\": { \"id\": \"MIT\" } }",
                    .website = "https://wasmer.io",
                    .consumer = "src/host_main.zig (only under -Dhost)",
                }) catch @panic("OOM");
            }
            addSbom(b, system_libraries.items);
        }

        if (a == .wasm32 or a == .wasm64) {
            const wasm_lib = addWasmExe(b, a, target, optimize, toml_dep.module("toml"), embed_stubs, enable_jit_host, enable_browser_ui);
            b.installArtifact(wasm_lib);
            if (a == .wasm32 and !enable_jit_host and !enable_browser_ui) {
                addCliTest(b, cli_test_step, &.{ "zine " ++ package_version, "wasmtime", "run" }).addArtifactArg2(wasm_lib, .{});
            } else if (!build_all) {
                // Asking for wasm64 (or wasm32 + jit_host) alone means the CLI
                // suite has nothing it can run. Under -Dall the other targets
                // carry their own tests, so the untestable one is skipped
                // rather than failing the step it is not part of.
                cli_test_step.dependOn(&b.addFail("test-cli requires a native or plain wasm32 target; wasm64 and jit_host need a custom runtime").step);
            }
        } else {
            const win2kcss_mod = createWin2kcssModule(b);
            const exe = addNativeExe(b, a, target, optimize, toml_dep.module("toml"), win2kcss_mod, if (use_fltk) fltk else null, embed_stubs, web_assets);
            const is_macos_x64 = target.result.os.tag == .macos and a == .x86_64;
            if (is_macos_x64) {
                const patched = patchMacosX64Binary(b, macos_lowmem_patcher, exe, nameForArch(a, target.result.os.tag));
                b.getInstallStep().dependOn(&b.addInstallFileWithDir(patched, .bin, nameForArch(a, target.result.os.tag)).step);
                addCliTest(b, cli_test_step, &.{"zine " ++ package_version}).addFileArg(patched);
            } else {
                b.installArtifact(exe);
                addCliTest(b, cli_test_step, &.{"zine " ++ package_version}).addArtifactArg2(exe, .{});
            }

            // Only add run step for the default target. It runs the
            // compile artifact directly and does not depend on the install
            // step: `zig build run -Doptimize=debug` must not overwrite the
            // shipped-mode binary in zig-out/bin/ that scripts launch.
            // Without an explicit -Doptimize the run step defaults to debug,
            // which compiles faster (cold `zig build`: 13 s for debug, 45 s for
            // safe). An explicit -Doptimize (or --release) selects that mode
            // for both install and run, so a timed or profiled run never uses
            // debug bytes by accident; the startup line prints builtin.mode
            // either way. The run artifact is separate from the installed exe
            // only when its mode differs, so the common explicit-mode and
            // plain-install paths share one compile.
            if (a == default_arch and !build_all) {
                const run_step = b.step("run", "Run the app (without installing; defaults to -Doptimize=debug)");
                const run_optimize = optimize_opt orelse release_opt orelse std.lang.Optimize.debug;
                const run_exe = if (run_optimize == optimize) exe else blk: {
                    const run_toml = b.dependency("toml", .{ .target = target, .optimize = run_optimize });
                    break :blk addNativeExe(b, a, target, run_optimize, run_toml.module("toml"), win2kcss_mod, if (use_fltk) fltk else null, embed_stubs, web_assets);
                };
                if (is_macos_x64) {
                    const patched_run = patchMacosX64Binary(b, macos_lowmem_patcher, run_exe, "zine.x86_64-macos-run");
                    const run_cmd = std.Build.Step.Run.create(b, "run zine.x86_64-macos");
                    run_cmd.addFileArg(patched_run);
                    run_step.dependOn(&run_cmd.step);
                    run_cmd.addPassthruArgs();
                } else {
                    const run_cmd = b.addRunArtifact(run_exe);
                    run_step.dependOn(&run_cmd.step);
                    run_cmd.addPassthruArgs();
                }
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
        const dll_options = b.addOptions();
        dll_options.addOption(bool, "use_fltk", false);
        dll_options.addOption(bool, "enable_browser_ui", false);
        win32_mod.addOptions("build_options", dll_options);

        // Each is built from src/dll/<name>_dll.zig.
        const dll_names = [_][]const u8{
            "msvcrt",   "kernel32", "advapi32", "user32",   "gdi32",   "shell32", "ole32",    "oleaut32",
            "comctl32", "comdlg32", "winmm",    "version",  "shlwapi", "ntdll",   "imagehlp", "imm32",
            "setupapi", "winspool", "mss32",    "rpcrt4",   "ws2_32",  "wsock32", "d3d8",     "ddraw",
            "dinput",   "dinput8",  "dsound",   "mspdb60",  "msvcp60", "rcdll",   "mfc42",    "cards",
            "icmp",     "nddeapi",  "vdmdbg",   "mag_hook",
        };

        const build_all_dlls = std.mem.eql(u8, arg, "true") or std.mem.eql(u8, arg, "all");

        // A name that matches nothing would otherwise build only the default
        // executable and report success. Reject it and list the real names.
        if (!build_all_dlls) {
            for (dll_names) |name| {
                if (std.mem.eql(u8, arg, name)) break;
            } else {
                var names: [2048]u8 = undefined;
                var stream = std.Io.Writer.fixed(&names);
                for (dll_names, 0..) |name, i| {
                    stream.print("{s}'{s}'", .{ if (i == 0) "" else ", ", name }) catch break;
                }
                std.log.err("no DLL is named '{s}'. Names: all, {s}", .{ arg, stream.buffered() });
                @panic("unknown -Ddll name");
            }
        }

        for (dll_names) |name| {
            if (build_all_dlls or std.mem.eql(u8, arg, name)) {
                const dll = b.addLibrary(.{
                    .name = name,
                    .linkage = .dynamic,
                    .root_module = b.createModule(.{
                        .root_source_file = b.path(b.fmt("src/dll/{s}_dll.zig", .{name})),
                        .target = dll_target,
                        .optimize = optimize,
                        .imports = &.{
                            .{ .name = "win32", .module = win32_mod },
                        },
                    }),
                });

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
    if (build_host) {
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
        // Do NOT linkSystemLibrary("wasmer") on the object: wasmer's pkg-config
        // names a build-machine path that does not exist here
        // (-L/build/.wasmer/lib), and lld fails on the missing library dir. The
        // object only needs the header (wasmer.h lives in /usr/include); the
        // final link with -lwasmer happens in the cc step below.
        host_obj.root_module.addSystemIncludePath(b.graph.cwdRelativePath(usr_include));

        const host_link = b.addSystemCommand(&.{ "cc", "-o" });
        const host_out = host_link.addOutputFileArg2("zine-host", .{});
        host_link.addArtifactArg2(host_obj, .{});
        // The native exes get this hardening from Zig's linker by default;
        // zine-host is linked by cc instead, so name it. -pie gives ASLR, which
        // the 0x70000000 image-base exes avoid. The content-hash build-id stays
        // the default: it is a function of the bytes, so it is deterministic.
        //
        // Compile-only flags are inert at this link step (clang warns 'argument
        // unused during compilation' for -fstack-protector-strong,
        // -D_FORTIFY_SOURCE=2, the prefix maps and -Wdate-time). The Zig object
        // above names the hardening that acts at code generation:
        // `stack_protector` arms Zig's canaries for every function, which is
        // safe here because host_main installs no guest FS (no setupFS), unlike
        // the FLTK exe, and the FORTIFY macro is declared for the module's C
        // declarations. The prefix maps and -Wdate-time have no Zig equivalent
        // and need none: the shipped object is stripped (see `strip` above),
        // and Zig has no `__DATE__`/`__TIME__` builtin.
        host_obj.root_module.stack_protector = true;
        host_obj.root_module.addCMacro("_FORTIFY_SOURCE", "2");
        host_link.addArgs(&.{ "-pie", "-Wl,-z,relro,-z,now", "-Wl,-z,noexecstack" });
        host_link.addArgs(&.{ "-lwasmer", "-lc" });
        const install_host = b.addInstallFileWithDir(host_out, .{ .custom = "bin" }, "zine-host");
        install_host.step.dependOn(&host_link.step);
        b.getInstallStep().dependOn(&install_host.step);
        addCliTest(b, cli_test_step, &.{"zine-host " ++ package_version}).addFileArg(host_out);
    }

    // -----------------------------------------------------------------------
    // Test step: runs all unit tests via a unified root
    // -----------------------------------------------------------------------
    // A single test root under src/ lets ../foo imports resolve; individual
    // files as module roots cannot reach parent directories.
    // -----------------------------------------------------------------------
    // Format check: fails any build/test while the tree deviates from
    // canonical zig fmt output. The install and test steps depend on it.
    // -----------------------------------------------------------------------
    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon" }),
        .check = true,
    });
    b.getInstallStep().dependOn(&fmt_check.step);
    cli_test_step.dependOn(&fmt_check.step);

    const test_step = b.step("test", "Run unit tests");
    const test_filter = b.option([]const u8, "test-filter", "Run unit tests whose names contain this substring");
    // A filtered run is the edit loop: it compiles the whole test root to run
    // a handful of tests, so it defaults to debug (measured cold: 3 s vs 39 s
    // for the safe compile of the same binary). An unfiltered run is the
    // gate, and keeps the shipped mode so tests whose behavior differs under
    // optimization still meet it. `-Doptimize=` and `--release=` override
    // either default, so an explicit release request never runs debug bytes.
    const test_optimize = optimize_opt orelse release_opt orelse if (test_filter != null) .debug else optimize;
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
    // runner.zig (and anything importing it) reads build_options; provide
    // defaults matching a plain embedded-stubs native build.
    const test_options = b.addOptions();
    test_options.addOption(bool, "use_fltk", false);
    test_options.addOption(bool, "enable_browser_ui", false);
    test_options.addOption(bool, "embed_stubs", true);
    test_options.addOption(bool, "enable_jit_host", false);
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    const t = addRootTest(b, b.graph.host, test_optimize, filters, test_options, web_assets);
    test_step.dependOn(&fmt_check.step);
    if (b.graph.host.result.os.tag == .macos and b.graph.host.result.cpu.arch == .x86_64) {
        const patched_t = patchMacosX64Binary(b, macos_lowmem_patcher, t, "test");
        const run_t = std.Build.Step.Run.create(b, "run test");
        run_t.addFileArg(patched_t);
        test_step.dependOn(&run_t.step);
    } else {
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
    const test_binary_step = b.step("test-binary", "Install the unit test binary for collection checks");
    test_binary_step.dependOn(&fmt_check.step);
    const test_bin_target = if (arch) |a| b.resolveTargetQuery(queryForArch(a, os_override)) else b.graph.host;
    const test_bin_compile = if (arch != null)
        addRootTest(b, test_bin_target, test_optimize, filters, test_options, web_assets)
    else
        t;
    const test_bin_file = if (test_bin_target.result.os.tag == .macos and test_bin_target.result.cpu.arch == .x86_64)
        patchMacosX64Binary(b, macos_lowmem_patcher, test_bin_compile, "test")
    else
        test_bin_compile.getEmittedBin();
    test_binary_step.dependOn(&b.addInstallFileWithDir(test_bin_file, .prefix, "test").step);

    // Shipped-level exactness: the host test binary above proves bit
    // results only for the build machine's CPU. The D3D7 vector lanes
    // ship at baseline x86_64 (SSE, no FMA), pentium x86 (scalar x87
    // form) and wasm32; rebuild the same test root for the three shipped
    // levels in the shipped optimize mode and run only the lane/pool
    // exactness filters there, so a level-specific reassociation or fusion
    // fails the gate. The wasm32 binary runs under Bun's `node:wasi` through
    // tests/wasm_test_runner.mjs, so no wasmtime is required. wasm64 ships the
    // same @Vector form but is not a leg here: its 64-bit WASI imports need a
    // custom runtime (see the `test-cli` note in README), so `node:wasi`
    // preview1 cannot instantiate its test binary.
    const shipped_test_step = b.step("test-shipped", "Run D3D7 lane, fuzz-pool exactness and guest code tests at shipped x86_64-baseline, pentium, and wasm32 levels");
    // The lane/pool exactness these filters pin holds only in the shipped mode:
    // in debug the pentium leg's scalar form fuses/reassociates differently and
    // the filters fail. An ambient -Doptimize= (or --release=) therefore does
    // not apply to this step; override it with -Dshipped-optimize=<mode>.
    const shipped_optimize = b.option(
        std.lang.Optimize,
        "shipped-optimize",
        "Optimize mode for test-shipped (default: safe, the shipped mode)",
    ) orelse .safe;
    shipped_test_step.dependOn(&fmt_check.step);
    const shipped_filters = [_][]const u8{
        "mat4x4Multiply",  "transformVec4",          "transformDotSequential", "dotSequential",              "getWVPMatrix",
        // These call guest code, which the x86_64 `zig build test` cannot.
        "RtlUnwind calls", "RaiseException returns", "_except_handler3 runs",  "__CxxFrameHandler destroys",
    };
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
        queryForArch(.x86, null),
    }) |lvl_query| {
        const lvl_test = addRootTest(b, b.resolveTargetQuery(lvl_query), shipped_optimize, &(shipped_filters ++ [_][]const u8{ "pool claim", "x86." }), test_options, web_assets);
        shipped_test_step.dependOn(&b.addRunArtifact(lvl_test).step);
    }
    {
        // wasm32 ships the same @Vector form (see the step comment above):
        // run its lane filters under `node:wasi`, and what only the interpreter
        // runs. The pool-claim filter is native-only: wasm32 here is
        // single-threaded, so its threads cannot spawn and the every-job-once
        // claim is already pinned by the two native levels above.
        const wasm_test = addRootTest(b, b.resolveTargetQuery(queryForArch(.wasm32, null)), shipped_optimize, &(shipped_filters ++ [_][]const u8{"interpreted threads and callbacks"}), test_options, web_assets);
        const wasm_run = b.addSystemCommand(&.{"bun"});
        wasm_run.addFileArg(b.path("tests/wasm_test_runner.mjs"));
        wasm_run.addArtifactArg(wasm_test);
        shipped_test_step.dependOn(&wasm_run.step);
    }

    // -----------------------------------------------------------------------
    // C++ check step: src/gui/fltk_bridge.cpp without the FLTK link
    // -----------------------------------------------------------------------
    // The gate compiles the bridge on its own, with the flags and include paths
    // the -Dfltk executable gives it. Without a link it needs only the FLTK
    // development headers, not X11, Xft or fontconfig, and tests/check.sh
    // check_cxx runs this step both locally and in CI.
    // -----------------------------------------------------------------------
    const check_cxx_step = b.step("check-cxx", "Compile src/gui/fltk_bridge.cpp warning-free");
    check_cxx_step.dependOn(&fmt_check.step);
    if (fltk) |layout| {
        const cxx_target = if (b.graph.host.result.os.tag == .macos)
            b.graph.host
        else
            b.resolveTargetQuery(fltkQuery(b, .x86_64, null));
        const cxx_check = b.addObject(.{
            .name = "fltk_bridge_check",
            .root_module = b.createModule(.{
                .target = cxx_target,
                .optimize = optimize,
            }),
        });
        cxx_check.root_module.addCSourceFile(.{
            .file = b.path("src/gui/fltk_bridge.cpp"),
            .flags = fltkBridgeFlags(b, optimize),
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
    // -Doptimize=/--release= selects that mode instead, so a timed fuzz run
    // never measures debug bytes by accident.
    const fuzz_optimize = optimize_opt orelse release_opt orelse .debug;
    const toml_fuzz_dep = b.dependency("toml", .{
        .target = b.graph.host,
        .optimize = fuzz_optimize,
    });
    const win2kcss_fuzz_mod = createWin2kcssModule(b);
    const fuzz_exe = b.addExecutable(.{
        .name = "zine-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz_main.zig"),
            .target = b.graph.host,
            .optimize = fuzz_optimize,
            .imports = &.{
                .{ .name = "toml", .module = toml_fuzz_dep.module("toml") },
                .{ .name = "win2kcss", .module = win2kcss_fuzz_mod },
            },
        }),
    });
    const fuzz_build_options = b.addOptions();
    fuzz_build_options.addOption(u32, "fuzz_seconds", fuzz_seconds);
    fuzz_exe.root_module.addOptions("fuzz_options", fuzz_build_options);
    fuzz_exe.root_module.addOptions("web_assets", web_assets);
    fuzz_step.dependOn(&fmt_check.step);
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_exe).step);
}
