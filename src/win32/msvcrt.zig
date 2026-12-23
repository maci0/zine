//! MSVCRT.dll (Microsoft C Runtime) implementation.
//!
//! This module provides a subset of the standard C runtime library functions
//! required by Win32 applications, including memory management, string
//! manipulation, file I/O, and process control.

const std = @import("std");
const env = @import("../loader/env.zig");
const io = @import("msvcrt/io.zig");
const trace = @import("../trace.zig");

/// Process-global state lives in msvcrt/state.zig so submodules read it without
/// importing this module, which imports them.
pub const releaseErrnoForCurrentThread = @import("msvcrt/state.zig").releaseErrnoForCurrentThread;

const string = @import("msvcrt/string.zig");
const process = @import("msvcrt/process.zig");
const mem = @import("msvcrt/mem.zig");
const math = @import("msvcrt/math.zig");
const misc = @import("msvcrt/misc.zig");
const path = @import("msvcrt/path.zig");
const except = @import("msvcrt/except.zig");
const time_mod = @import("msvcrt/time.zig");
const file = @import("msvcrt/file.zig");
const fmt = @import("msvcrt/fmt.zig");

/// Registers MSVCRT built-in exports in the environment.
/// Implementation status: Partially implemented
pub fn register(environment: *env.Environment) !void {
    io.initPioinfo();
    try process.registerVariables(environment, m);
    try environment.addBuiltinDataExport(m, "_iob", io.get_iob_guest_addr(), @sizeOf(@TypeOf(io.msvcrt_iob)));
    try environment.addBuiltinDataExport(m, "__pioinfo", io.get_pioinfo_guest_addr(), @sizeOf(@TypeOf(io.pioinfo)));

    try registerNamed(environment, process, &.{
        "__wgetmainargs", "__getmainargs", "exit",        "_exit",  "_XcptFilter", "_initterm",      "_initterm_e", "__set_app_type", "_set_app_type",
        "_spawnvp",       "abort",         "_crt_atexit", "getenv", "_putenv",     "_beginthreadex",
    });
    try registerNamed(environment, mem, &.{
        "malloc", "calloc", "realloc", "free", "memset", "memcpy", "memmove", "memcmp", "_memicmp",
    });
    try registerNamed(environment, string, &.{
        "strlen",      "strcpy",    "strncpy",  "strcat",  "strncat", "strcmp",    "strncmp",    "_stricmp", "_strnicmp", "strchr",   "strrchr",  "strstr",
        "strpbrk",     "strcspn",   "strtok",   "_strdup", "_wcsdup", "atoi",      "_itoa",      "_ultoa",   "strtoul",   "strtol",   "_atoi64",  "_strtoi64",
        "_strtoui64",  "_i64toa",   "_ui64toa", "atof",    "wcslen",  "wcscpy",    "wcsncpy",    "wcscat",   "wcscmp",    "wcsncmp",  "_wcsicmp", "_wcsnicmp",
        "wcschr",      "_wcsupr",   "wcstol",   "_wtoi",   "_wtoi64", "_wcstoi64", "_wcstoui64", "_i64tow",  "_ui64tow",  "isalnum",  "isalpha",  "isdigit",
        "isxdigit",    "isspace",   "isprint",  "ispunct", "isupper", "islower",   "tolower",    "toupper",  "iswctype",  "towlower", "towupper", "_isctype",
        "_ismbcspace", "_mbsinc",   "_mbsicmp", "_mbccpy", "_mbclen", "_mbsdec",   "_strupr",    "_atoldbl", "iswspace",  "iswdigit", "wcsrchr",  "iswalpha",
        "wcstoul",     "iswxdigit", "wcsstr",   "_wcslwr", "_itow",   "iscntrl",
    });
    try registerNamed(environment, path, &.{
        "_getcwd", "_searchenv", "tmpnam", "_tempnam", "_mktemp", "_splitpath", "_makepath", "_fullpath", "_getdcwd", "_wsplitpath",
    });
    try registerNamed(environment, file, &.{
        "__acrt_iob_func", "_access",        "_sopen",          "_read",   "_write", "_lseek",     "_close",    "_tell",      "_chsize", "_filelength", "_fstat",
        "_stat",           "_get_osfhandle", "_open_osfhandle", "_unlink", "rename", "_findfirst", "_findnext", "_findclose", "_fileno",
    });
    try registerNamed(environment, io, &.{
        "_setmode",  "fopen",   "fclose", "fread",  "fwrite", "fseek",   "ftell", "fgetc",   "getchar",    "putchar", "fputc", "ungetc", "fflush",
        "_flushall", "setvbuf", "rewind", "ferror", "feof",   "freopen", "fgets", "_fsopen", "_fcloseall",
    });
    try registerNamed(environment, fmt, &.{
        "__stdio_common_vfprintf", "__stdio_common_vsprintf", "__stdio_common_vfscanf", "__stdio_common_vsscanf", "puts", "fputs",
        "vprintf",                 "vfprintf",                "_vsnprintf",             "_vsnwprintf",
    });
    try registerNamed(environment, misc, &.{
        "mbtowc", "setlocale", "localeconv", "qsort", "bsearch", "_errno", "rand", "srand", "abs", "labs", "llabs",
    });
    try registerNamed(environment, except, &.{
        "_except_handler3", "_local_unwind2", "_global_unwind2",
    });
    try registerNamed(environment, time_mod, &.{
        "asctime",     "_time64",  "_localtime64", "_gmtime64", "_mktime64", "_ftime64", "_ftime", "time",    "localtime", "gmtime", "difftime",
        "_difftime64", "strftime", "_strtime",     "_strdate",  "_tzset",    "ctime",    "_utime", "_futime", "clock",     "mktime", "wcsftime",
    });
    try registerNamed(environment, math, &.{
        "_controlfp", "__setusermatherr", "ceil", "floor", "modf", "frexp", "ldexp",
    });

    // Names that differ from their function's.
    inline for (.{
        .{ "_spawnv", process.spawnvp },                             .{ "_onexit", onexit },                       .{ "__CxxFrameHandler", @import("msvcrt/cxxeh.zig").CxxFrameHandler },
        .{ "??2@YAPAXI@Z", mem.malloc },                             .{ "??3@YAXPAX@Z", mem.free },                .{ "_strcmpi", string.stricmp },
        .{ "atol", string.atoi },                                    .{ "_ltoa", string.itoa },                    .{ "_configure_narrow_argv", process.set_app_type },
        .{ "_initialize_narrow_environment", process.set_app_type }, .{ "_set_new_mode", process.set_app_type },   .{ "_set_invalid_parameter_handler", process.set_app_type },
        .{ "_wtol", string.wtoi },                                   .{ "remove", file.unlink },                   .{ "getc", io.fgetc },
        .{ "putc", io.fputc },                                       .{ "__p__iob", io.p_iob },                    .{ "_open", file.sopen },
        .{ "_ismbcalnum", string.isalnum },                          .{ "_ismbcdigit", string.isdigit },           .{ "_ismbcalpha", string.isalpha },
        .{ "_mbscspn", string.strcspn },                             .{ "_mbsstr", string.strstr },                .{ "_mbschr", string.strchr },
        .{ "_mbsrchr", string.strrchr },                             .{ "_mbsncmp", string.strncmp },              .{ "_mbscmp", string.strcmp },
        .{ "_mbsnbcpy", string.strncpy },                            .{ "_mbsnbcmp", string.strncmp },             .{ "_mbsnbicmp", string.strnicmp },
        .{ "_mbspbrk", string.strpbrk },                             .{ "_mbstok", string.strtok },                .{ "_mbstrlen", string.strlen },
        .{ "_mbctolower", string.tolower },                          .{ "_mbctoupper", string.toupper },           .{ "_mbslwr", string.strlwr },
        .{ "_mbsupr", string.strupr },                               .{ "__doserrno", misc.errno },                .{ "_flsbuf", io.fputc },
        .{ "_filbuf", io.fgetc },                                    .{ "_CxxThrowException", CxxThrowException }, .{ "?terminate@@YAXXZ", terminate },
        .{ "_ltow", string.itow },                                   .{ "wcscoll", string.wcscmp },
    }) |alias| try environment.addBuiltinExportComptime(m, alias[0], alias[1]);
    // Unsupported: these report failure, or nothing where there is none to report.
    inline for (.{
        "signal", "__dllonexit", "strerror", "_strerror", "tmpfile", "__unDName", "_wcsrev", "_popen", "wcstok",
    }) |name| try environment.addBuiltinExportComptime(m, name, misc.stub_ignore_ptr);
    inline for (.{
        "_purecall", "_seh_longjmp_unwind", "_getch",      "_isatty",              "_dup",   "_dup2",   "_chdir", "_chdrive", "_ismbblead", "_mbsspn",
        "_setmbcp",  "_getmbcp",            "_adj_fdiv_r", "??1type_info@@UAE@XZ", "wcsspn", "_pclose", "_pipe",  "wcstod",
    }) |name| try environment.addBuiltinExportComptime(m, name, misc.stub_ignore_i32);
    inline for (.{
        "_lock", "_unlock", "_amsg_exit",
    }) |name| try environment.addBuiltinExportComptime(m, name, misc.stub_noop1);
    inline for (.{
        "_cexit",
    }) |name| try environment.addBuiltinExportComptime(m, name, misc.stub_noop0);
    inline for (.{
        "_swab",
    }) |name| try environment.addBuiltinExportComptime(m, name, misc.stub_noop3);

    // Variadic functions take a translated guest stack va_list as the last
    // argument, after the number of parameters given here.
    inline for (.{
        .{ "printf", fmt.printf, 1 },   .{ "fprintf", fmt.fprintf, 2 },      .{ "fwprintf", fmt.fwprintf, 2 }, .{ "_snprintf", fmt.snprintf, 3 },
        .{ "sprintf", fmt.sprintf, 2 }, .{ "swprintf", fmt.swprintf, 2 },    .{ "sscanf", fmt.sscanf, 2 },     .{ "fscanf", fmt.fscanf, 2 },
        .{ "scanf", fmt.scanf, 1 },     .{ "_snwprintf", fmt.snwprintf, 3 }, .{ "swscanf", fmt.swscanf, 2 },
    }) |variadic| try environment.addBuiltinExportComptimeVA(m, variadic[0], variadic[1], variadic[2]);

    // Raw: outside native x86 the dispatchers serve these and _ftol by name
    // (RegisterHelper in x86/thunks.zig), since no host call can.
    try environment.addBuiltinExport(m, "_EH_prolog", @intFromPtr(except.stub_EH_prolog));
    try environment.addBuiltinExport(m, "_setjmp3", @intFromPtr(except.setjmp3));
    try environment.addBuiltinExport(m, "longjmp", @intFromPtr(except.longjmp));
    try environment.addBuiltinExport(m, "_ftol", @intFromPtr(math.ftol));
    // Each maths function under its own name and as MSVC's x87 intrinsic.
    inline for (comptime std.meta.fieldNames(@TypeOf(math.intrinsics))) |name| {
        const function = @field(math.intrinsics, name);
        try environment.addBuiltinExport(m, name, math.intrinsicEntry(function));
        try environment.addBuiltinExportComptime(m, name["_CI".len..], function);
    }
}

const m = "MSVCRT.dll";

/// Registers functions of `module` under their exported names, which add only
/// leading underscores.
fn registerNamed(environment: *env.Environment, comptime module: type, comptime names: []const []const u8) !void {
    inline for (names) |name| {
        try environment.addBuiltinExportComptime(m, name, @field(module, std.mem.trimStart(u8, name, "_")));
    }
}

// Faithful implementations — Tier 6: C++ Exception Handling

/// _onexit: register an exit handler. Returns the function pointer on success.
fn onexit(func: usize) callconv(.c) usize {
    // We don't actually track exit handlers, but return non-NULL (success)
    // so the CRT doesn't treat this as a fatal initialization failure.
    return func;
}

/// _CxxThrowException: C++ throw implementation
/// Raises a Win32 SEH exception with code 0xE06D7363 ("msc") so the
/// MSVC C++ exception handler (__CxxFrameHandler) can process it.
/// The SEH handler in the app's code does the actual catch/unwind.
fn CxxThrowException(pExceptionObject: usize, pThrowInfo: usize) callconv(.c) void {
    if (trace.enable_tracing) trace.print("MSVCRT: _CxxThrowException(object={x}, info={x})\n", .{ pExceptionObject, pThrowInfo });
    // MSVC C++ exception: code = 0xE06D7363, 3 parameters:
    // [0] = magic (0x19930520), [1] = pExceptionObject, [2] = pThrowInfo
    const kernel32_error = @import("kernel32/error.zig");
    const cxxeh = @import("msvcrt/cxxeh.zig");
    var local_args: [3]u32 = undefined;
    const args = kernel32_error.guestLocal([3]u32, &local_args);
    args.* = cxxeh.throwArguments(pExceptionObject, pThrowInfo);
    kernel32_error.RaiseException(cxxeh.cxx_exception, 1, 3, kernel32_error.guestAddress(args));
    // If RaiseException returns, the SEH handler handled it via RtlUnwind+longjmp.
    // The handler already transferred control to the catch block.
    // This return path is a no-op — the caller's code is no longer on the real
    // execution path (the catch block took over).
}

/// ?terminate@@YAXXZ: C++ std::terminate()
/// Called when exception handling fails or unexpected exception
fn terminate() callconv(.c) void {
    if (trace.enable_tracing) trace.print("MSVCRT: terminate() — aborting\n", .{});
    process.exit(3);
}
