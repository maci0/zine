# `msvcrt.dll` API Coverage

- **Registration module:** `src/win32/msvcrt.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/msvcrt_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 307 (Full: 21, Partial: 227, Stub / No-op: 47, Data: 12)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_timezone` | data | Data export | `src/win32/msvcrt.zig:83` (`exportAddr(g_base, process.g_timezone, &state.msvcrt_timezone)`) |
| `_daylight` | data | Data export | `src/win32/msvcrt.zig:84` (`exportAddr(g_base, process.g_daylight, &state.msvcrt_daylight)`) |
| `_tzname` | data | Data export | `src/win32/msvcrt.zig:85` (`exportAddr(g_base, process.g_tzname, &state.msvcrt_tzname)`) |
| `__p__timezone` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1192` (`process.p_timezone`) |
| `__p__daylight` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1199` (`process.p_daylight`) |
| `__p__tzname` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1206` (`process.p_tzname`) |
| `_adjust_fdiv` | data | Data export | `src/win32/msvcrt.zig:89` (`exportAddr(g_base, process.g_adjust_fdiv, &state.msvcrt_adjust_fdiv)`) |
| `__mb_cur_max` | data | Data export | `src/win32/msvcrt.zig:90` (`exportAddr(g_base, process.g_mb_cur_max, &state.msvcrt_mb_cur_max)`) |
| `_iob` | data | Data export | `src/win32/msvcrt.zig:91` (`io.get_iob_guest_addr()`) |
| `__pioinfo` | data | Data export | `src/win32/msvcrt.zig:92` (`io.get_pioinfo_guest_addr()`) |
| `_nhandle` | data | Data export | `src/win32/msvcrt.zig:93` (`exportAddr(g_base, process.g_nhandle, &io.nhandle)`) |
| `_acmdln` | data | Data export | `src/win32/msvcrt.zig:94` (`exportAddr(g_base, process.g_acmdln, &state.msvcrt_acmdln)`) |
| `_wcmdln` | data | Data export | `src/win32/msvcrt.zig:95` (`exportAddr(g_base, process.g_wcmdln, &state.msvcrt_wcmdln)`) |
| `__wgetmainargs` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1222` (`process.wgetmainargs`) |
| `__getmainargs` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:423` (`process.getmainargs`) |
| `exit` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:465` (`process.exit`) |
| `_exit` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:465` (`process.exit`) |
| `_XcptFilter` | cdecl | Stub | `src/win32/msvcrt/process.zig:1091` (`process.stub_XcptFilter`) |
| `_initterm` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1098` (`process.initterm`) |
| `_initterm_e` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1140` (`process.initterm_e`) |
| `_controlfp` | cdecl | Partially implemented | `src/win32/msvcrt/math.zig:6` (`math.controlfp`) |
| `__set_app_type` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `_set_app_type` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `__setusermatherr` | cdecl | Stub | `src/win32/msvcrt/math.zig:13` (`math.stub_setusermatherr`) |
| `__p__fmode` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1167` (`process.p_fmode`) |
| `__p__commode` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1174` (`process.p_commode`) |
| `__p___initenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1181` (`process.p_initenv`) |
| `__p__pgmptr` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1062` (`process.p_pgmptr`) |
| `__p___argc` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:243` (`process.p_argc`) |
| `__p___argv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:250` (`process.p_argv`) |
| `__p__environ` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:262` (`process.p_environ`) |
| `__p__wenviron` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:262` (`process.p_environ`) |
| `_spawnvp` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:570` (`process.spawnvp`) |
| `_spawnv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:570` (`process.spawnvp`) |
| `signal` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `__dllonexit` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_onexit` | cdecl | Partially implemented | `src/win32/msvcrt.zig:429` (`onexit`) |
| `_purecall` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_seh_longjmp_unwind` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `__CxxFrameHandler` | cdecl | Partially implemented | `src/win32/msvcrt.zig:124` (`@import("msvcrt/cxxeh.zig").CxxFrameHandler`) |
| `malloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:9` (`mem.malloc`) |
| `calloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:24` (`mem.calloc`) |
| `realloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:40` (`mem.realloc`) |
| `free` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:35` (`mem.stub_free`) |
| `??2@YAPAXI@Z` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:9` (`mem.malloc`) |
| `??3@YAXPAX@Z` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:35` (`mem.stub_free`) |
| `strlen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:9` (`string.strlen`) |
| `strcpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:24` (`string.strcpy`) |
| `strncpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:33` (`string.strncpy`) |
| `strcat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:44` (`string.strcat`) |
| `strncat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:53` (`string.strncat`) |
| `strcmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:62` (`string.strcmp`) |
| `strncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:68` (`string.strncmp`) |
| `_stricmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:78` (`string.stricmp`) |
| `_strcmpi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:78` (`string.stricmp`) |
| `_strnicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:112` (`string.strnicmp`) |
| `strchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:128` (`string.strchr`) |
| `strrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:136` (`string.strrchr`) |
| `strstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:144` (`string.strstr`) |
| `strpbrk` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:152` (`string.strpbrk`) |
| `strcspn` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:159` (`string.strcspn`) |
| `strtok` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:1065` (`string.strtok`) |
| `_strdup` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:164` (`string.strdup`) |
| `_wcsdup` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:178` (`string.wcsdup`) |
| `memset` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:50` (`mem.memset`) |
| `memcpy` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:55` (`mem.memcpy`) |
| `memmove` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:60` (`mem.memmove`) |
| `memcmp` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:66` (`mem.memcmp`) |
| `_memicmp` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:75` (`mem.memicmp`) |
| `atoi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:325` (`string.atoi`) |
| `atol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:325` (`string.atoi`) |
| `_itoa` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:184` (`string.itoa`) |
| `_ltoa` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:184` (`string.itoa`) |
| `_ultoa` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:184` (`string.itoa`) |
| `strtoul` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:226` (`string.strtoul`) |
| `strtol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:316` (`string.strtol`) |
| `strerror` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `atof` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:986` (`string.atof`) |
| `abort` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1256` (`process.abort`) |
| `_crt_atexit` | cdecl | Stub | `src/win32/msvcrt/process.zig:1260` (`process.stub_crt_atexit`) |
| `__acrt_iob_func` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:480` (`file.acrt_iob_func`) |
| `__stdio_common_vfprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:995` (`fmt.stdio_common_vfprintf`) |
| `__stdio_common_vsprintf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:1002` (`fmt.stdio_common_vsprintf`) |
| `__stdio_common_vfscanf` | cdecl | Stub | `src/win32/msvcrt/fmt.zig:1010` (`fmt.stdio_common_vfscanf`) |
| `_configure_narrow_argv` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `_initialize_narrow_environment` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `_set_new_mode` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `_set_invalid_parameter_handler` | cdecl | Stub | `src/win32/msvcrt/process.zig:1213` (`process.stub_set_app_type`) |
| `asctime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:293` (`time_mod.asctime`) |
| `_time64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:340` (`time_mod.time64`) |
| `_localtime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:357` (`time_mod.localtime64`) |
| `_gmtime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:400` (`time_mod.gmtime64`) |
| `_mktime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:254` (`time_mod.mktime64`) |
| `_ftime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:439` (`time_mod.ftime64`) |
| `pow` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:67` (`math.pow`) |
| `_strerror` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `wcslen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:336` (`string.wcslen`) |
| `wcscpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:378` (`string.wcscpy`) |
| `wcsncpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:387` (`string.wcsncpy`) |
| `wcscat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:395` (`string.wcscat`) |
| `wcscmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:403` (`string.wcscmp`) |
| `wcsncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:409` (`string.wcsncmp`) |
| `_wcsicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:417` (`string.wcsicmp`) |
| `_wcsnicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:427` (`string.wcsnicmp`) |
| `wcschr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:447` (`string.wcschr`) |
| `_wcsupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:344` (`string.wcsupr`) |
| `wcstol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:542` (`string.wcstol`) |
| `_wtoi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:563` (`string.wtoi`) |
| `_wtol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:563` (`string.wtoi`) |
| `_access` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:40` (`file.access`) |
| `_getcwd` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:279` (`path.getcwd`) |
| `_sopen` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:103` (`file.sopen`) |
| `_read` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:155` (`file.read`) |
| `_write` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:179` (`file.write`) |
| `_lseek` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:205` (`file.lseek`) |
| `_close` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:215` (`file.close`) |
| `_tell` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:255` (`file.tell`) |
| `_chsize` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:267` (`file.chsize`) |
| `_filelength` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:296` (`file.filelength`) |
| `_fstat` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:344` (`file.fstat`) |
| `_getch` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_stat` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:321` (`file.stat`) |
| `_get_osfhandle` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:467` (`file.get_osfhandle`) |
| `_open_osfhandle` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:473` (`file.open_osfhandle`) |
| `_isatty` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_unlink` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:57` (`file.unlink`) |
| `_dup` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_dup2` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_chdir` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_chdrive` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `remove` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:57` (`file.unlink`) |
| `rename` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:78` (`file.rename`) |
| `_searchenv` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:223` (`path.searchenv`) |
| `_setmode` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:396` (`io.setmode`) |
| `fopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:442` (`io.fopen`) |
| `fclose` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:576` (`io.fclose`) |
| `fread` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:725` (`io.fread`) |
| `fwrite` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:774` (`io.fwrite`) |
| `fseek` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:811` (`io.fseek`) |
| `ftell` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:861` (`io.ftell`) |
| `fgetc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:929` (`io.fgetc`) |
| `getc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:929` (`io.fgetc`) |
| `getchar` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:955` (`io.getchar`) |
| `putchar` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:980` (`io.putchar`) |
| `fputc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:961` (`io.fputc`) |
| `putc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:961` (`io.fputc`) |
| `puts` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:718` (`fmt.puts`) |
| `fputs` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:747` (`fmt.fputs`) |
| `ungetc` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `fflush` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:616` (`io.fflush`) |
| `_flushall` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:659` (`io._flushall`) |
| `setvbuf` | cdecl | Stub | `src/win32/msvcrt/io.zig:671` (`io.setvbuf`) |
| `rewind` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:831` (`io.rewind`) |
| `ferror` | cdecl | Fully implemented | `src/win32/msvcrt/io.zig:844` (`io.ferror`) |
| `feof` | cdecl | Fully implemented | `src/win32/msvcrt/io.zig:853` (`io.feof`) |
| `freopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:712` (`io.freopen`) |
| `fgets` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:886` (`io.fgets`) |
| `_fsopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:435` (`io.fsopen`) |
| `_fcloseall` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:682` (`io._fcloseall`) |
| `__p__iob` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:321` (`io.p_iob`) |
| `printf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:260` (`fmt.printf`) |
| `vprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:540` (`fmt.vprintf`) |
| `fprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:262` (`io.fprintf`) |
| `fwprintf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:1033` (`io.fwprintf`) |
| `vfprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:555` (`fmt.vfprintf`) |
| `_vsnprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:583` (`fmt.vsnprintf`) |
| `_snprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:266` (`fmt.snprintf`) |
| `sprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:267` (`fmt.sprintf`) |
| `swprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:268` (`fmt.swprintf`) |
| `sscanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:269` (`fmt.sscanf`) |
| `tmpfile` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_pctype` | data | Data export | `src/win32/msvcrt.zig:273` (`exportAddr(g_base, process.g_pctype_ptr, &state.msvcrt_pctype_ptr)`) |
| `__p__pctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:638` (`string.p_pctype`) |
| `isalnum` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:651` (`string.isalnum`) |
| `isalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:660` (`string.isalpha`) |
| `isdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:671` (`string.isdigit`) |
| `isxdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:709` (`string.isxdigit`) |
| `isspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:698` (`string.isspace`) |
| `isprint` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:718` (`string.isprint`) |
| `ispunct` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:727` (`string.ispunct`) |
| `isupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:680` (`string.isupper`) |
| `islower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:689` (`string.islower`) |
| `_open` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:103` (`file.sopen`) |
| `tolower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:745` (`string.tolower`) |
| `toupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:753` (`string.toupper`) |
| `iswctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:805` (`string.iswctype`) |
| `towlower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:860` (`string.towlower`) |
| `towupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:845` (`string.towupper`) |
| `mbtowc` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:364` (`misc.mbtowc`) |
| `setlocale` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:334` (`misc.setlocale`) |
| `_isctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:736` (`string.isctype`) |
| `_ismbcspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:868` (`string.ismbcspace`) |
| `_ismbcalnum` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:651` (`string.isalnum`) |
| `_ismbcdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:671` (`string.isdigit`) |
| `_ismbcalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:660` (`string.isalpha`) |
| `_ismbblead` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_mbscspn` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:159` (`string.strcspn`) |
| `_mbsspn` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_mbsstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:144` (`string.strstr`) |
| `_mbsinc` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:876` (`string.mbsinc`) |
| `_mbschr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:128` (`string.strchr`) |
| `_mbsrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:136` (`string.strrchr`) |
| `_mbsncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:68` (`string.strncmp`) |
| `_mbscmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:62` (`string.strcmp`) |
| `_mbsicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:98` (`string.mbsicmp`) |
| `_mbsnbcpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:33` (`string.strncpy`) |
| `_mbsnbcmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:68` (`string.strncmp`) |
| `_mbsnbicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:112` (`string.strnicmp`) |
| `_mbspbrk` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:152` (`string.strpbrk`) |
| `_mbstok` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:1065` (`string.strtok`) |
| `_mbccpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:885` (`string.mbccpy`) |
| `_mbclen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:890` (`string.mbclen`) |
| `_mbsdec` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:895` (`string.mbsdec`) |
| `_mbstrlen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:9` (`string.strlen`) |
| `_mbctolower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:745` (`string.tolower`) |
| `_mbctoupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:753` (`string.toupper`) |
| `_mbctype` | data | Data export | `src/win32/msvcrt.zig:320` (`exportAddr(g_base, process.g_mbctype_array, &state.msvcrt_mbctype)`) |
| `_mbslwr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:1031` (`string.strlwr`) |
| `_mbsupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:1043` (`string.strupr`) |
| `_strupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:1043` (`string.strupr`) |
| `_setmbcp` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_getmbcp` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_EH_prolog` | cdecl | Partially implemented | `src/win32/msvcrt.zig:333` (`@intFromPtr(except.stub_EH_prolog)`) |
| `_setjmp3` | cdecl | Partially implemented | `src/win32/msvcrt.zig:334` (`@intFromPtr(except.setjmp3)`) |
| `longjmp` | cdecl | Partially implemented | `src/win32/msvcrt.zig:335` (`@intFromPtr(except.longjmp)`) |
| `qsort` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:284` (`misc.qsort`) |
| `bsearch` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:293` (`misc.bsearch`) |
| `tmpnam` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:354` (`path.tmpnam`) |
| `_tempnam` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:319` (`path.tempnam`) |
| `_mktemp` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:22` (`path.mktemp`) |
| `_splitpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:82` (`path.splitpath`) |
| `_makepath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:122` (`path.makepath`) |
| `_fullpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:188` (`path.fullpath`) |
| `getenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:957` (`process.getenv`) |
| `_putenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1032` (`process.putenv`) |
| `_errno` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:315` (`misc.errno`) |
| `__doserrno` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:315` (`misc.errno`) |
| `_except_handler3` | cdecl | Fully implemented | `src/win32/msvcrt/except.zig:126` (`except.except_handler3`) |
| `_ftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:156` (`time_mod.ftime`) |
| `time` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:63` (`time_mod.time`) |
| `localtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:76` (`time_mod.localtime`) |
| `gmtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:92` (`time_mod.gmtime`) |
| `difftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:103` (`time_mod.difftime`) |
| `_difftime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:109` (`time_mod.difftime64`) |
| `strftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:492` (`time_mod.strftime`) |
| `_strtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:691` (`time_mod.strtime`) |
| `_strdate` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:703` (`time_mod.strdate`) |
| `_tzset` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:148` (`time_mod.tzset`) |
| `ctime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:119` (`time_mod.ctime`) |
| `rand` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:42` (`misc.rand`) |
| `srand` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:27` (`misc.srand`) |
| `ceil` | cdecl | Partially implemented | `src/win32/msvcrt/math.zig:54` (`math.ceil`) |
| `floor` | cdecl | Partially implemented | `src/win32/msvcrt/math.zig:59` (`math.floor`) |
| `_ftol` | cdecl | Partially implemented | `src/win32/msvcrt.zig:366` (`@intFromPtr(math.ftol)`) |
| `_flsbuf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:961` (`io.fputc`) |
| `_filbuf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:929` (`io.fgetc`) |
| `_utime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:202` (`time_mod.stub_utime`) |
| `_futime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:219` (`time_mod.stub_futime`) |
| `_osver` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `__unDName` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_atoldbl` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:996` (`string.atoldbl`) |
| `_adj_fdiv_r` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_findfirst` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:405` (`file.findfirst`) |
| `_findnext` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:435` (`file.findnext`) |
| `_findclose` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:455` (`file.findclose`) |
| `__p___wargv` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `__p__wpgmptr` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `??1type_info@@UAE@XZ` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_CxxThrowException` | cdecl | Partially implemented | `src/win32/msvcrt.zig:439` (`CxxThrowException`) |
| `?terminate@@YAXXZ` | cdecl | Partially implemented | `src/win32/msvcrt.zig:454` (`terminate`) |
| `_wcsrev` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `wcsspn` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_snwprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:386` (`fmt.snwprintf`) |
| `_pclose` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_popen` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `iswspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:830` (`string.iswspace`) |
| `iswdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:835` (`string.iswdigitW`) |
| `wcsrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:455` (`string.wcsrchr`) |
| `iswalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:825` (`string.iswalpha`) |
| `wcstoul` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:558` (`string.wcstoul`) |
| `iswxdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:840` (`string.iswxdigitW`) |
| `_pipe` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `swscanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt.zig:396` (`fmt.swscanf`) |
| `wcsstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:463` (`string.wcsstr`) |
| `_vsnwprintf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:633` (`fmt.vsnwprintf`) |
| `_wcslwr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:350` (`string.wcslwr`) |
| `_getdcwd` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:279` (`path.getcwd`) |
| `_itow` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:184` (`string.itoa`) |
| `wcstok` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_ltow` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:184` (`string.itoa`) |
| `_wsplitpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:82` (`path.splitpath`) |
| `wcstod` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `wcscoll` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:403` (`string.wcscmp`) |
| `abs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:387` (`misc.abs`) |
| `labs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:397` (`misc.labs`) |
| `llabs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:402` (`misc.llabs`) |
| `clock` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:269` (`time_mod.clock`) |
| `_lock` | cdecl | Stub | `src/win32/msvcrt/misc.zig:410` (`misc.stub_noop1`) |
| `_unlock` | cdecl | Stub | `src/win32/msvcrt/misc.zig:410` (`misc.stub_noop1`) |
| `iscntrl` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:903` (`string.iscntrl`) |
| `_cexit` | cdecl | Stub | `src/win32/msvcrt/misc.zig:408` (`misc.stub_noop0`) |
| `_amsg_exit` | cdecl | Stub | `src/win32/msvcrt/misc.zig:410` (`misc.stub_noop1`) |
| `_swab` | cdecl | Stub | `src/win32/msvcrt/misc.zig:412` (`misc.stub_noop3`) |
| `mktime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:229` (`time_mod.mktime`) |
| `wcsftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:656` (`time_mod.wcsftime`) |
| `_fileno` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:246` (`file.fileno`) |
| `_beginthreadex` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:487` (`process.beginthreadex`) |
