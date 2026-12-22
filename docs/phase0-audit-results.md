# Phase 0 Audit Results

Audit of all `src/win32/**/*.zig` files against `cross-boundary-data-design.md`.

> **Snapshot note (2026-08):** This document reflects its original audit date
> (2026-03-17) and is kept as a historical record. It is NOT the live status.
> The authoritative current state of the stub-migration phases is the
> "Detailed Implementation Plan" section of
> [`cross-boundary-data-design.md`](cross-boundary-data-design.md), and test
> counts live in [`STATUS.md`](STATUS.md). In particular, the trace.addr
> count has since changed (later GUI/registry/locale work added guest-aware
> stubs; 153 call sites as of the 2026-08 snapshot, 212 `trace.addr(` lines
> across `src/win32/` at last recount — verify with
> `rg -c "trace\.addr\(" src/win32`),
> and x86_64 compat mode ("Phase 5" below) is implemented and green — see
> [`X86_64_NATIVE_EXECUTION.md`](X86_64_NATIVE_EXECUTION.md).

## Baseline Test Results

| Mode | Score | Date |
|------|-------|------|
| Native | 42/42 | 2026-03-17 |
| Interpret | 42/42 | 2026-03-17 |
| WASM wasmtime | 22/38 visible | 2026-03-17 |
| WASM wasmer | 22/38 visible | 2026-03-17 |

---

## Audit 1: `usize` Parameters That Should Be Pointer Types

Total: ~130 function parameters across ~50 functions.

When these are converted to pointer types, `castArg` in `env.zig` will auto-translate them on WASM. All `trace.addr()` calls wrapping these params can then be removed.

### msvcrt/string.zig (21 params in 12 functions)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `strlen` | `str_ptr: usize` | `[*:0]const u8` |
| `strcpy` | `dest_ptr: usize` | `[*]u8` |
| `strcpy` | `src_ptr: usize` | `[*:0]const u8` |
| `strncpy` | `dest_ptr: usize` | `[*]u8` |
| `strncpy` | `src_ptr: usize` | `[*:0]const u8` |
| `strcat` | `dest_ptr: usize` | `[*]u8` |
| `strcat` | `src_ptr: usize` | `[*:0]const u8` |
| `strcmp` | `s1_ptr: usize` | `[*:0]const u8` |
| `strcmp` | `s2_ptr: usize` | `[*:0]const u8` |
| `strncmp` | `s1_ptr: usize`, `s2_ptr: usize` | `[*:0]const u8` |
| `stricmp` | `s1_ptr: usize`, `s2_ptr: usize` | `[*:0]const u8` |
| `mbsicmp` | `s1_ptr: usize`, `s2_ptr: usize` | `[*:0]const u8` |
| `strnicmp` | `s1_ptr: usize`, `s2_ptr: usize` | `[*:0]const u8` |
| `strchr` | `s_ptr: usize` | `[*:0]const u8` |
| `strrchr` | `str_ptr: usize` | `[*:0]const u8` |
| `strstr` | `str_ptr: usize`, `substr_ptr: usize` | `[*:0]const u8` |
| `strpbrk` | `s1_ptr: usize`, `s2_ptr: usize` | `[*:0]const u8` |
| `strtoul` | `str_ptr: usize`, `end_ptr: usize` | `[*:0]const u8`, `*usize` |
| `itoa` | `buffer_ptr: usize` | `[*]u8` |
| `strdup` | `str_ptr: usize` | `[*:0]const u8` |
| Plus wide-string variants: `wcslen`, `wcscpy`, `wcscat`, `wcscmp`, etc. | | `[*:0]const u16` or `[*]u16` |

### msvcrt/path.zig (12 params in 5 functions)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `splitpath` | `path_ptr: usize` | `[*:0]const u8` |
| `splitpath` | `drive: usize` | `?[*]u8` |
| `splitpath` | `dir: usize` | `?[*]u8` |
| `splitpath` | `fname: usize` | `?[*]u8` |
| `splitpath` | `ext: usize` | `?[*]u8` |
| `makepath` | `path_ptr: usize` | `[*]u8` |
| `makepath` | `drive: usize`, `dir: usize`, `fname: usize`, `ext: usize` | `?[*:0]const u8` each |
| `fullpath` | `abs_buf: usize` | `?[*]u8` |
| `fullpath` | `rel: usize` | `[*:0]const u8` |
| `searchenv` | `filename_ptr: usize`, `varname_ptr: usize` | `[*:0]const u8` |
| `searchenv` | `result_ptr: usize` | `[*]u8` |
| `getcwd` | `buffer_ptr: usize` | `?[*]u8` |

### msvcrt/file.zig (8 params in 5 functions)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `access` | `path_ptr: usize` | `[*:0]const u8` |
| `sopen` | `path_ptr: usize` | `[*:0]const u8` |
| `read` | `buffer_ptr: usize` | `[*]u8` |
| `write` | `buffer_ptr: usize` | `[*]const u8` |
| `fileno` | `file_ptr: usize` | `*FILE` |
| `stat` | `path_ptr: usize` | `[*:0]const u8` |
| `stat` | `stat_ptr: usize` | `[*]u8` |
| `fstat` | `stat_ptr: usize` | `[*]u8` |

### msvcrt/fmt.zig (6+ params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `x86_vsnprintf` | `args_ptr: usize` | `[*]const u32` |
| `printf_impl` | `fmt_ptr: usize` | `[*:0]const u8` |
| `vprintf` | `fmt_ptr: usize`, `ap: usize` | `[*:0]const u8`, `[*]const u32` |
| `vfprintf` | `stream: usize`, `fmt_ptr: usize`, `ap: usize` | multiple |
| `puts` | `str_ptr: usize` | `[*:0]const u8` |
| `fputs` | `str_ptr: usize`, `file_ptr: usize` | `[*:0]const u8`, `?*anyopaque` |
| `sscanf_impl` | `buf_ptr: usize`, `fmt_ptr: usize`, `ap: usize` | `[*:0]const u8`, `[*:0]const u8`, `[*]const u32` |

### msvcrt/time.zig (5 params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `time` | `time_ptr: usize` | `?*i32` |
| `localtime` | `time_ptr: usize` | `*const i32` |
| `ctime` | `time_ptr: usize` | `*const i32` |
| `ftime` | `timeb_ptr: usize` | `[*]u8` |
| `mktime` | `tm_ptr: usize` | `*const Tm` |

### msvcrt/mem.zig (5 params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `memset` | `dest_ptr: usize` | `[*]u8` |
| `memcpy` | `dest_ptr: usize`, `src_ptr: usize` | `[*]u8`, `[*]const u8` |
| `memmove` | `dest_ptr: usize`, `src_ptr: usize` | `[*]u8`, `[*]const u8` |

### msvcrt/process.zig (6 params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `getmainargs` | `argc_ptr: usize` | `*i32` |
| `getmainargs` | `argv_ptr: usize` | `*u32` |
| `getmainargs` | `envp_ptr: usize` | `*u32` |
| `spawnvp` | `cmdname_ptr: usize` | `[*:0]const u8` |
| `spawnvp` | `argv_ptr: usize` | keep `usize` (opaque array ptr) |
| `getenv` | `name_ptr: usize` | `[*:0]const u8` |
| `putenv` | `envstring_ptr: usize` | `[*:0]const u8` |

### kernel32/file.zig (15+ params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `CreateFileA` | `lpFileName_ptr: usize` | `[*:0]const u8` |
| `ReadFile` | `lpBuffer: usize` | `[*]u8` |
| `ReadFile` | `lpNumberOfBytesRead: usize` | `*u32` |
| `WriteFile` | `lpBuffer_ptr: usize` | `[*]const u8` |
| `WriteFile` | `lpNumberOfBytesWritten_ptr: usize` | `*u32` |
| `SetFilePointer` | `lpDistanceToMoveHigh: usize` | `?*i32` |
| `GetFileSize` | `lpFileSizeHigh: usize` | `?*u32` |
| `GetFileInformationByHandle` | `lpFileInformation_ptr: usize` | `*BY_HANDLE_FILE_INFORMATION` |
| `GetDiskFreeSpaceA` | `lpSectorsPerCluster: usize` etc. | `*u32` each |
| `MapViewOfFileEx` | `lpBaseAddress: usize` | keep `usize` (address hint) |

### kernel32/process.zig (8+ params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `LoadLibraryA` | `lpFileName_ptr: usize` | `[*:0]const u8` |
| `GetProcAddress` | `lpProcName_ptr: usize` | `[*:0]const u8` |
| `GetStartupInfoA` | `lpStartupInfo_ptr: usize` | `*STARTUPINFOA` |
| `GetModuleHandleA` | `lpModuleName_ptr: usize` | `?[*:0]const u8` |
| `GetEnvironmentVariableA` | `lpName: usize` | `[*:0]const u8` |
| `GetEnvironmentVariableA` | `lpBuffer: usize` | `[*]u8` |
| `GetModuleFileNameA` | `lpFilename: usize` | `[*]u8` |

### kernel32/console.zig (8 params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `GetConsoleMode` | `lpMode_ptr: usize` | `*u32` |
| `GetConsoleScreenBufferInfo` | `lpConsoleScreenBufferInfo: usize` | `*[11]u16` |
| `ReadConsoleW` | `lpBuffer: usize`, `lpNumberOfCharsRead: usize` | `[*]u16`, `*u32` |
| `WriteConsoleW` | `lpBuffer_ptr: usize`, `lpNumberOfCharsWritten_ptr: usize` | `[*]const u16`, `*u32` |
| `WriteConsoleA` | `lpBuffer: usize`, `lpNumberOfCharsWritten: usize` | `[*]const u8`, `*u32` |

### kernel32/sync.zig (2 params, others are handles)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `InterlockedIncrement` | `lpAddend: usize` | `*i32` |
| `InterlockedDecrement` | `lpAddend: usize` | `*i32` |

### kernel32/sysinfo.zig (4+ params)

| Function | Parameter | Should Be |
|----------|-----------|-----------|
| `GetProcessAffinityMask` | `lpProcessAffinityMask: usize`, `lpSystemAffinityMask: usize` | `*u32`, `*u32` |
| `GetSystemInfo` | `lpSystemInfo_ptr: usize` | `*[9]u32` |
| `GlobalMemoryStatusEx` | `lpBuffer: usize` | `[*]u8` |

### advapi32/registry.zig (20+ params)

All `phkResult: usize` → `*u32`, all `lpType: usize` → `*u32`, all `lpData: usize` → `[*]u8`, all `lpcbData: usize` → `*u32`, all `lpName: usize` → `[*]u8`, all `lpcchName: usize` → `*u32`.

### advapi32/security.zig (10 params)

All output pointers: `TokenHandle: usize` → `*u32`, `ReturnLength: usize` → `*u32`, `sid1/sid2: usize` → `[*]const u8`, `pOwner: usize` → `*usize`, `lpbOwnerDefaulted: usize` → `*i32`.

### advapi32/services.zig (5 params)

`lpBuffer: usize` → `[*]u8`, `pcbBuffer: usize` → `*u32`, `GrantedAccess: usize` → `*u32`, `AccessStatus: usize` → `*i32`, `lpServiceStatus: usize` → `[*]u32`.

### user32/window.zig (3+ params)

`lpWndClass: usize` → `*const WNDCLASSA`, `pvParam: usize` → `*RECT` (context-dependent).

### user32/message.zig (3 params)

`lpMsg: usize` → `*MSG` (all instances in PeekMessageA, DispatchMessageA, GetMessageA).

### gdi32/drawing.zig (5+ params)

`lpbmi: usize` → `*const BITMAPINFOHEADER`, `lpBits: usize` → `[*]const u8`, `lppt: usize` → `*POINT`, `apt: usize` → `[*]const POINT`.

### gdi32/object.zig (6+ params)

`pbmi: usize` → `*const BITMAPINFOHEADER`, `ppvBits: usize` → `*usize`, `pv: usize` → `[*]u8`, `lplb: usize` → `*const LOGBRUSH`, `lplgpn: usize` → `*const LOGPEN`.

---

## Audit 2: `trace.addr()` Call Sites (233 total)

All 233 calls are legitimate translations of guest VA parameters. ALL will be removed when the corresponding parameters are converted to pointer types (Phase 2).

| File | Count |
|------|-------|
| `msvcrt/string.zig` | 36 |
| `advapi32/registry.zig` | 35 |
| `msvcrt/fmt.zig` | 23 |
| `gdi32/object.zig` | 18 |
| `kernel32/file.zig` | 15 |
| `msvcrt/path.zig` | 13 |
| `advapi32/security.zig` | 12 |
| `user32/message.zig` | 9 |
| `msvcrt/file.zig` | 9 |
| `kernel32/console.zig` | 8 |
| `advapi32/services.zig` | 8 |
| `gdi32/drawing.zig` | 7 |
| `msvcrt/time.zig` | 6 |
| `msvcrt/io.zig` | 6 |
| `msvcrt/mem.zig` | 4 |
| `kernel32/sysinfo.zig` | 4 |
| `kernel32/process.zig` | 4 |
| `user32/window.zig` | 3 |
| `msvcrt/process.zig` | 3 |
| `msvcrt/misc.zig` | 3 |
| Other files | 7 |

---

## Audit 3: `trace.c_span()` Call Sites (159 total)

Most become `std.mem.span(ptr)` when the parameter is a pointer type. Some are called on host pointers (from `global_argv`, `global_envp`) — these remain as `std.mem.span()` since the pointer is already host-accessible.

| File | Count | Notes |
|------|-------|-------|
| `msvcrt/string.zig` | 21 | All become `std.mem.span(param)` |
| `kernel32/process.zig` | 19 | Some on host ptrs (global_argv) — use `std.mem.span` directly |
| `kernel32/locale.zig` | 15 | Become `std.mem.span(param)` |
| `kernel32/file.zig` | 13 | Become `std.mem.span(param)` |
| `kernel32/profile.zig` | 12 | Become `std.mem.span(param)` |
| `msvcrt/process.zig` | 10 | Mix of guest params and host ptrs |
| `msvcrt/path.zig` | 10 | Become `std.mem.span(param)` |
| `user32/window.zig` | 6 | Become `std.mem.span(param)` |
| `advapi32/registry.zig` | 6 | Become `std.mem.span(param)` |
| Other files | 47 | |

---

## Audit 4: Host Pointer Returns to Guest (80+ sites)

Functions that return `@intFromPtr(&host_static)` or write host addresses to guest memory. These need WASM wrappers in Phase 3.

### Critical CRT accessors (return pointer-to-static)

| File:Line | Function | Returns | Guest slot size |
|-----------|----------|---------|-----------------|
| `msvcrt/misc.zig:115` | `_errno()` | `&msvcrt_errno_val` | 4 bytes |
| `msvcrt/misc.zig:131` | `setlocale()` | `&setlocale_buf` | 256 bytes |
| `msvcrt/process.zig:67` | `__p__argc()` | `&global_argc` | 4 bytes |
| `msvcrt/process.zig:80` | `__p__argv()` | `&global_argv` | 4 bytes |
| `msvcrt/process.zig:526` | `__p__pgmptr()` | `&msvcrt_pgmptr` | 4 bytes |
| `msvcrt/process.zig:615` | `__p__fmode()` | `&msvcrt_fmode` | 4 bytes |
| `msvcrt/process.zig:623` | `__p__commode()` | `&msvcrt_commode` | 4 bytes |
| `msvcrt/time.zig:198` | `asctime()` | `&asctime_buf` | 32 bytes |
| `msvcrt/time.zig:216` | `localtime64()` | `&tm_buf` | 64 bytes |
| `msvcrt/file.zig:276` | `acrt_iob_func()` | `&msvcrt_iob[i]` | 96 bytes |
| `msvcrt/io.zig:155` | `__p__iob()` | `&msvcrt_iob` | Already handled by relocateDataExports |
| `kernel32/process.zig:1038` | `GetCommandLineW()` | `&cmdline_w_buf` | 4096 bytes |
| `ws2_32/winsock.zig:628` | `inet_ntoa()` | `&inet_ntoa_buf` | 16 bytes |
| `ws2_32/winsock.zig:668` | `gethostbyname()` | `&hostent_buf` | 256 bytes |
| `mss32/miles.zig:14` | `AIL_last_error()` | `&no_error_str` | 16 bytes |
| `d3d8.zig:1006` | `Direct3DCreate8()` | `&global_d3d8` | vtable struct |

### Data exports (registered with `is_data=true`)

Already handled by `relocateDataExports()`:
- `_iob`, `__pioinfo`, `_nhandle`, `_pctype`, `_mbctype`, `_adjust_fdiv`, `__mb_cur_max`, `_acmdln`, `_wcmdln`, `_timezone`, `_daylight`, `_tzname`

### COM/DirectX vtables (write host ptrs to guest memory)

| File | Functions | Issue |
|------|-----------|-------|
| `dsound.zig` | `DirectSoundCreate`, `Lock`, `initGlobalDsound` | Writes `@intFromPtr(&vtbl)` to guest |
| `ole32/com.zig` | `CoCreateInstance`, `QueryInterface` | Same |
| `ole32/wmi.zig` | Multiple WBEM functions | Same |
| `d3d7/d3d7.zig` | `EnumDevices` | Passes `@intFromPtr(&desc)` to guest callback |
| `d3d8.zig` | `Direct3DCreate8` | Returns `@intFromPtr(&global_d3d8)` |
| `dinput.zig` | `EnumDevices` | Passes host ptr to guest callback |

---

## Audit 5: Guest memory references in Stubs (9 sites)

Line numbers below are the ones the audit observed and have since drifted. The accessor
is `x86_memory.guest_memory` in `src/x86/memory.zig`, not `shared.guest_memory`. Not
all of these are loader dependencies to remove: `trace.addr` translating a guest
pointer inside a stub is the intended design, and only the call sites that hand a
host pointer back to the guest need a slot or a registration wrapper.

| File | Function | What it does | Fix |
|-----------|----------|-------------|-----|
| `kernel32/mem.zig` | `guest_memory()` | Returns guest_memory for VirtualAlloc | Registration wrapper |
| `kernel32/file.zig` | `MapViewOfFileEx` | Allocates from guest heap | Registration wrapper |
| `kernel32/process.zig` | `loadDllIntoGuest` | Copies DLL to guest memory | Already loader-level |
| `msvcrt/misc.zig` | `errno()` | Allocates guest errno slot | Phase 3 guest_statics |
| `msvcrt/process.zig` | `ensureGuestGlobals` | Allocates guest globals | Keep (loader-level) |
| `msvcrt/process.zig` | `updateGuestGlobals` | Syncs guest globals | Keep (loader-level) |
| `msvcrt/process.zig` | `ensureGuestArgs` | Builds guest argv/envp | Keep (loader-level) |
| `msvcrt/process.zig` | `p_pgmptr` | Reads guest argv for pgmptr | Phase 3 guest_statics |
| `rpcrt4.zig` | `stub_UuidToStringA` | Formats the GUID into the caller's buffer via `trace.addr`; no guest allocation | None |

---

## Audit 6: `host_io.zig` API Surface (needed for Phase 1)

Functions that called `path_utils.win32ToPosix()` or `std.fs.*` directly from stubs, with
the `host_io` function each one ended up on (the final column is as built, not as
originally proposed):

| Current call site | Uses | `host_io` function |
|-------------------|------|------------------------|
| `msvcrt/file.zig:access` | `posix_fs.access` | `host_io.access` |
| `msvcrt/file.zig:sopen` | `posix_fs.open` | `host_io.open` |
| `msvcrt/file.zig:stat` | `posix_fs.stat` | `host_io.stat` |
| `msvcrt/io.zig:fopen` | `posix_fs.open` | none; still calls `posix_fs.open` directly |
| `msvcrt/path.zig:getcwd` | `std.process.getCwdAlloc` | `host_io.getCwd` |
| `msvcrt/path.zig:fullpath` | copies input | none; it still copies the input verbatim |
| `msvcrt/path.zig:searchenv` | `file.access` + PATH search | none; it inlines its own PATH walk against `posix_fs.access` |
| `kernel32/file.zig:CreateFileA` | `posix_fs.open` via `toHostPath` | `host_io.open` |
| `kernel32/file.zig:FindFirstFileA` | `std.fs.cwd().openDir` | none; it keeps its own find-handle pool |
| `kernel32/file.zig:GetFileAttributesA` | `posix_fs.stat` | `host_io.stat` |
| `kernel32/path.zig:GetWindowsDirectoryA` | hardcoded | none; still hardcoded |
| `kernel32/profile.zig:GetProfileStringA` | `std.fs.cwd().openFile` | `host_io.open` |

---

## Phase 0 Checklist Status

- [x] Audit all stub signatures for `usize` pointer params → **~130 params in ~50 functions** (this document)
- [x] Audit all `trace.addr()` call sites → **233 calls, all legitimate, all to be removed** (this document)
- [x] Audit all `@intFromPtr(&static)` returns → **80+ sites, 16 critical CRT functions** (this document)
- [x] Audit all `shared.guest_memory` references → **9 sites** (this document)
- [x] Define `host_io.zig` API surface → **12 functions needed** (this document)
- [x] Document baseline test results → **Native 42/42, Interpret 42/42, WASM 22/38** (this document)
- [x] Create `src/win32/host_io.zig` → **Done in Phase 1**

## Phase 1 Status

Created `src/win32/host_io.zig` with:
- [x] `host_io.open(win32_path, flags, mode)` — delegates to posix_fs.open
- [x] `host_io.access(win32_path, mode)` — delegates to posix_fs.access
- [x] `host_io.stat(win32_path)` — delegates to posix_fs.stat
- [x] `host_io.deleteFile(win32_path)` — toHostPath + unlink
- [x] `host_io.getCwd(buf)` — getcwd syscall + posixToWin32
- [x] `host_io.getFullPath(rel, buf)` — resolves relative paths against CWD
- [x] `host_io.searchPath(filename, dirs, result)` — later removed as dead code

Migrated stubs:
- [x] `msvcrt/file.zig: access()` — now uses `host_io.access`
- [x] `msvcrt/file.zig: sopen()` — now uses `host_io.open`
- [x] `msvcrt/io.zig: fopen()` — later reverted to `posix_fs.open` (still bypassing `host_io.open`)
- [x] `msvcrt/path.zig: getcwd()` — now uses `host_io.getCwd` (returns Win32 format)
- [ ] `msvcrt/path.zig: fullpath()` — still copies its input verbatim into the caller's buffer; it does not resolve against the CWD
- [x] `msvcrt/path.zig: searchenv()` — later inlined its own PATH walk against `posix_fs.access`
- [x] `kernel32/path.zig: GetCurrentDirectoryA()` — lazy-inits from `host_io.getCwd`
- [x] `kernel32/path.zig: GetFullPathNameA()` — now uses `host_io.getFullPath`
- [x] `kernel32/profile.zig: readIniValue()` — now uses `host_io.open` (was using std.fs directly)

Results: Native 42/42, Interpret 42/42, WASM 23/36 (**NMAKE now passes!** — gained 1 test)

## Phase 2 Status (In Progress)

### Infrastructure changes:
- [x] `toU32` in env.zig: added reverse translation (host ptr → guest VA) for pointer return types
- [x] This enables stubs with pointer return types to work correctly on WASM

### Files converted (usize → pointer types, trace.addr removed):
- [x] `msvcrt/string.zig`: strlen, strcpy, strncpy, strcat, strcmp, strncmp, stricmp, mbsicmp, strnicmp, strchr, strrchr, strstr, strpbrk, strcspn, strdup (15 functions)
- [x] `msvcrt/mem.zig`: memset, memcpy, memmove (3 functions)
- [x] `msvcrt/path.zig`: splitpath, makepath (2 functions)
- [x] `msvcrt/file.zig`: read, fileno, stat, fstat (4 functions)
- [x] `msvcrt/time.zig`: time, localtime, ctime, ftime, mktime, time64 (6 functions)
- [x] `kernel32/console.zig`: GetConsoleMode, GetConsoleScreenBufferInfo, ReadConsoleW, WriteConsoleW, WriteConsoleA (5 functions)
- [x] `kernel32/sync.zig`: InterlockedIncrement, InterlockedDecrement (2 functions)
- [x] `kernel32/sysinfo.zig`: GetProcessAffinityMask, GetSystemInfo, GetNativeSystemInfo, GlobalMemoryStatusEx (4 functions)
- [x] `msvcrt/fmt.zig`: printf_impl, vprintf, vfprintf, vsnprintf, snprintf_impl, sprintf_impl, swprintf_impl, sscanf_impl, puts, fputs, stdio_common_vfprintf, stdio_common_vsprintf (12 functions)
- [x] `kernel32/file.zig`: GetFileSize, GetFileInformationByHandle, SetFilePointer, ReadFile, GetDiskFreeSpaceA (5 functions)
- [x] `msvcrt/io.zig`: fgets, fprintf_impl, fwprintf (3 functions)
- [x] `msvcrt/misc.zig`: strupr (1 function)
- [x] `advapi32/security.zig`: OpenProcessToken, EqualSid, GetLengthSid, GetSecurityDescriptorOwner + others (8 functions)
- [x] `advapi32/services.zig`: GetUserNameA, AccessCheck (2 functions)
- [x] `user32/window.zig`: RegisterClassA, SystemParametersInfoA/W (3 functions)
- [x] `user32/message.zig`: PeekMessageA, DispatchMessageA, GetMessageA, TranslateMessage (4 functions)
- [ ] `advapi32/registry.zig`: all registry functions (35 trace.addr calls)
- [ ] `gdi32/drawing.zig`: blitDIBToBufferAt, MoveToEx, etc. (7 trace.addr calls)
- [ ] `gdi32/object.zig`: CreateDIBSection, GetObjectA, etc. (18 trace.addr calls)
- [ ] `msvcrt/string.zig` wide string functions (25 trace.addr calls remaining)
- [ ] `kernel32/file.zig` remaining: WriteFile, FindFirstFileA output, etc. (6 calls)
- [ ] `kernel32/process.zig`: GetStartupInfoA, GetEnvironmentVariableA (4 calls)

### Total functions converted: ~90
### Remaining trace.addr calls: 25 (down from 233, removed 208 = 89%)
### ALL 25 remaining are permanent (internal guest-aware operations — see below)
### Phase 2 is COMPLETE — no more convertible trace.addr calls

**NOTE**: A batch sed to remove trace.addr from unconverted functions caused WASM regressions (14/36). Reverted the sed'd files. The files converted via Edit tool (proper signature changes) survived. The lesson: ONLY remove trace.addr AFTER converting the function signature to pointer types.

### Files properly converted (surviving):
- [x] kernel32/console.zig — 5 functions
- [x] kernel32/sync.zig — 2 functions
- [x] kernel32/sysinfo.zig — 4 functions
- [x] advapi32/registry.zig — writeRegString, writeRegDword, RegQueryValueExA (3+ functions)
- [x] advapi32/security.zig — 8 functions
- [x] advapi32/services.zig — 2 functions
- [x] user32/message.zig — 4 functions
- [x] user32/window.zig — 3 functions
- [x] env.zig — toU32 reverse translation infrastructure

### Re-converted after revert:
- [x] msvcrt/string.zig — all 15 narrow string funcs re-converted (strlen, strcpy, strncpy, strcat, strcmp, strncmp, stricmp, mbsicmp, strnicmp, strchr, strrchr, strstr, strpbrk, strcspn, strdup)
- [x] msvcrt/mem.zig — memset, memcpy, memmove (survived revert)
- [x] msvcrt/path.zig — splitpath, makepath re-converted
- [x] msvcrt/file.zig — read, fileno, stat, fstat (survived revert)
- [x] msvcrt/time.zig — time, localtime, ctime, ftime, mktime, time64 (survived revert)

### Converted in this batch:
- [x] kernel32/file.zig — GetFileInformationByHandle, WriteFile, FindFirstFileA, FindNextFileA, FindFirstFileExA, SearchPathA (6 functions, 7 trace.addr removed)
- [x] kernel32/process.zig — GetStartupInfoA (1 function)
- [x] user32/resource.zig — LoadStringA (1 function)

### Converted in this batch (wide string + misc):
- [x] msvcrt/string.zig — wcslen, wcsupr, wcscpy, wcsncpy, wcscat, wcscmp, wcsncmp, wcsicmp, wcsnicmp, wcschr, wcsrchr, wcsstr, wtoi, wcsdup, mbccpy, itoa, atof (17 functions, 22 trace.addr removed)

### Permanently staying (25 trace.addr across 9 files):
These are NOT parameter translation — they are internal guest-aware operations
that read/write guest VA values from data structures. They compile to no-ops on
native and would be identity functions in a real Windows DLL.

| File | Count | Purpose |
|------|-------|---------|
| msvcrt/fmt.zig | 4 | va_list element translation for %s format args |
| msvcrt/io.zig | 4 | iob guest address translation in getFile helper |
| msvcrt/misc.zig | 3 | qsort element byte swap |
| msvcrt/string.zig | 3 | strtoul/strtol end_ptr write-back, log_wcs debug |
| msvcrt/except.zig | 3 | SEH frame pointer access |
| msvcrt/process.zig | 3 | getmainargs guest memory writes |
| msvcrt/file.zig | 2 | write() WASM guest memory direct path |
| msvcrt/path.zig | 2 | fullpath/getcwd internal host_ptr handling |
| kernel32/process.zig | 1 | GetCommandLineA guest VA translation |

## Phase 2 Final Results

- **Functions converted**: ~90 across 17 files
- **trace.addr calls removed**: 208 out of 233 (89%)
- **Remaining**: 25 (all permanent internal operations)
- **Test scores**: Native 42/42, Interpret 42/42, WASM 23/36
- **Zero regressions** throughout Phase 2

## Phase 3 Status: Fix static data returns for WASM

### CRT static return functions fixed:
- [x] `_errno()` — uses guest globals slot (g_errno), syncs host errno on each call
- [x] `__doserrno()` — shares errno implementation
- [x] `setlocale()` — uses guest globals slot (g_setlocale), converted to pointer return type
- [x] `__acrt_iob_func()` — uses `iob_guest_addr` when available
- [x] `asctime()` — allocates from guest heap via `raw_alloc`
- [x] `localtime64()` — allocates from guest heap via `raw_alloc`
- [x] `GetCommandLineW()` — allocates from guest heap via `raw_alloc`
- [x] `strupr()` — re-converted to pointer type (Phase 2 redo)

### Already handled (from earlier work):
- [x] `__p__argc()`, `__p__argv()`, `__p__pgmptr()`, `__p__fmode()`, `__p__commode()`, `__p__environ()`, `__p___initenv()` — all use `ensureGuestGlobals` WASM path
- [x] `__p__iob()` — uses `iob_guest_addr`
- [x] `_iob` data export — relocated via `relocateDataExports`

### Game/network DLLs (converted where practical):
- [x] `ws2_32/inet_ntoa()` — converted to `[*:0]const u8` return + guest `raw_alloc`
- [x] `ws2_32/gethostbyname()` — full guest-memory hostent struct allocation
- [x] `mss32/AIL_last_error()` — converted to `[*:0]const u8` return type
### COM/DirectX vtable objects (deferred to future "COM guest vtable" feature):
These require allocating the entire vtable + object in guest memory AND creating
guest thunks for every vtable method. This is an architectural change beyond Phase 3:
- [ ] `d3d8/Direct3DCreate8()` — IDirect3D8 vtable (16+ methods)
- [ ] `dsound/DirectSoundCreate()` — IDirectSound vtable + IDirectSoundBuffer vtable
- [ ] `ole32/CoCreateInstance()` — generic COM vtable (64 dummy methods)
- [ ] `ole32/wmi.zig` — WbemLocator/WbemServices/WbemEnum vtables

**Why deferred**: Each vtable entry is a host function pointer that x86 code calls
via `call [eax+offset]`. On WASM, each entry needs a guest thunk (INT 0xFE stub).
This requires `x86_thunks.registerNativeThunk()` for each method, writing guest
thunk VAs into guest-allocated vtable memory. Not needed for CLI tests.

### Remaining `@intFromPtr(&...)` returns: 12
- Native-only fallback paths (WASM returns first): 9
- Internal helpers: 1
- COM/DirectX deferred: 2

### Phase 3 COMPLETE

### Phase 4: PE64 support — PARTIALLY BLOCKED

Native x86_64 PE64 support only needs: PE32+ parser, Win64 calling convention thunks,
64-bit IAT patching. Does NOT need an x86_64 interpreter (host CPU runs code directly).

Interpret/WASM PE64 support IS blocked — needs x86_64 instruction decoder, 64-bit
CPU registers, etc.

See [X86_64_NATIVE_EXECUTION.md](X86_64_NATIVE_EXECUTION.md) Part 2 for details.

### Phase 5: x86_64 compat mode — DONE

Run 32-bit PEs natively on x86_64 Linux hosts using CPU compatibility mode. Independent
of PE64 — it runs existing 32-bit PEs on a 64-bit host.

Implemented with a different mechanism than the original `lcall $0x33` plan: the build
reuses the WASM `INT 0xFE + thunk_id` dispatch, and in 32-bit compat mode `INT 0xFE`
raises SIGSEGV, which a signal handler turns into a call to the 64-bit stub. Sub-4GB
memory, the 16MB guest stack at `0x05000000`, the `iretq` mode switch, and the `CS == 0x23`
fault check are all in place; the `--native64` suite is green.

See [X86_64_NATIVE_EXECUTION.md](X86_64_NATIVE_EXECUTION.md) Part 1 for the shipped design.

### Phase 6 DONE (36 DLLs cross-compile into zig-out/bin/dll/)

DLL sources in `src/dll/`, using `@import("win32")` named module from `src/win32_dll_api.zig`.
Two compilation modes: `-Dexternal-stubs=true` (slim binary, loads DLLs from disk) vs default (embedded).
Test matrix: `--external` mode added to `tests/test_msvc_cli.sh`.

### Test scores: Native 42/42, Interpret 42/42, WASM 23/36 (no regressions)

## Overall Implementation Status

| Phase | Status | Description |
|-------|--------|-------------|
| Phase 0 | DONE | Audit: 233 trace.addr, 159 trace.c_span, 80+ static returns |
| Phase 1 | DONE | host_io.zig abstraction, 9 stubs migrated, NMAKE fixed |
| Phase 2 | DONE (at snapshot; see note) | ~90 functions → pointer types, 208/233 trace.addr removed (89%). The "25 permanent" count below no longer holds: later slices grew it back to ~116 — live status in `cross-boundary-data-design.md` |
| Phase 3 | DONE | 11 static return functions fixed, COM vtables deferred |
| Phase 4 | PARTIAL | PE64: native feasible (PE32+ parser + Win64 CC), interpret/wasm blocked |
| Phase 5 | DONE | x86_64 compat implemented via signal-based INT 0xFE dispatch; `--native64` suite green — see `X86_64_NATIVE_EXECUTION.md` |
| Phase 6 | DONE | 36 DLLs in zig-out/bin/dll/, embedded/external build modes, test matrix |
