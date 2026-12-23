# `msvcrt.dll` API Coverage

- **Registration module:** `src/win32/msvcrt.zig`
- **Standalone DLL (`-Ddll=all`):** `src/dll/msvcrt_dll.zig`
- **Target availability:** Linux x86/x86_64, macOS aarch64/x86_64, WASI wasm32/wasm64
- **Total exports:** 358 (Full: 71, Partial: 230, Stub / No-op: 44, Data: 13)

Back to [API_COVERAGE.md](../API_COVERAGE.md).

## Exported Functions and Symbols

| Export | Kind | Status | Implementation |
|--------|------|--------|----------------|
| `_timezone` | data | Data export | `src/win32/msvcrt.zig:82` (`exportAddr(g_base, process.g_timezone, &state.msvcrt_timezone)`) |
| `_daylight` | data | Data export | `src/win32/msvcrt.zig:83` (`exportAddr(g_base, process.g_daylight, &state.msvcrt_daylight)`) |
| `_tzname` | data | Data export | `src/win32/msvcrt.zig:84` (`exportAddr(g_base, process.g_tzname, &state.msvcrt_tzname)`) |
| `__p__timezone` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1254` (`process.p_timezone`) |
| `__p__daylight` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1259` (`process.p_daylight`) |
| `__p__tzname` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1264` (`process.p_tzname`) |
| `_adjust_fdiv` | data | Data export | `src/win32/msvcrt.zig:88` (`exportAddr(g_base, process.g_adjust_fdiv, &state.msvcrt_adjust_fdiv)`) |
| `__mb_cur_max` | data | Data export | `src/win32/msvcrt.zig:89` (`exportAddr(g_base, process.g_mb_cur_max, &state.msvcrt_mb_cur_max)`) |
| `_iob` | data | Data export | `src/win32/msvcrt.zig:90` (`io.get_iob_guest_addr()`) |
| `__pioinfo` | data | Data export | `src/win32/msvcrt.zig:91` (`io.get_pioinfo_guest_addr()`) |
| `_nhandle` | data | Data export | `src/win32/msvcrt.zig:92` (`exportAddr(g_base, process.g_nhandle, &io.nhandle)`) |
| `_acmdln` | data | Data export | `src/win32/msvcrt.zig:93` (`exportAddr(g_base, process.g_acmdln, &state.msvcrt_acmdln)`) |
| `_wcmdln` | data | Data export | `src/win32/msvcrt.zig:94` (`exportAddr(g_base, process.g_wcmdln, &state.msvcrt_wcmdln)`) |
| `__initenv` | data | Data export | `src/win32/msvcrt.zig:96` (`exportAddr(g_base, process.g_initenv, &state.msvcrt_initenv)`) |
| `__wgetmainargs` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1275` (`process.wgetmainargs`) |
| `__getmainargs` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:507` (`process.getmainargs`) |
| `exit` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:549` (`process.exit`) |
| `_exit` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:549` (`process.exit`) |
| `_XcptFilter` | cdecl | Stub | `src/win32/msvcrt/process.zig:1130` (`process.stub_XcptFilter`) |
| `_initterm` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1137` (`process.initterm`) |
| `_initterm_e` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1218` (`process.initterm_e`) |
| `_controlfp` | cdecl | Partially implemented | `src/win32/msvcrt/math.zig:4` (`math.controlfp`) |
| `__set_app_type` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `_set_app_type` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `__setusermatherr` | cdecl | Stub | `src/win32/msvcrt/math.zig:11` (`math.stub_setusermatherr`) |
| `__p__fmode` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1237` (`process.p_fmode`) |
| `__p__commode` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1242` (`process.p_commode`) |
| `__p___initenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1247` (`process.p_initenv`) |
| `__p__pgmptr` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1101` (`process.p_pgmptr`) |
| `__p___argc` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:302` (`process.p_argc`) |
| `__p___argv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:307` (`process.p_argv`) |
| `__p__environ` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:319` (`process.p_environ`) |
| `__p__wenviron` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:339` (`process.p_wenviron`) |
| `_spawnvp` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:653` (`process.spawnvp`) |
| `_spawnv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:653` (`process.spawnvp`) |
| `signal` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `__dllonexit` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_onexit` | cdecl | Partially implemented | `src/win32/msvcrt.zig:122` (`onexit`) |
| `_purecall` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_seh_longjmp_unwind` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `__CxxFrameHandler` | cdecl | Partially implemented | `src/win32/msvcrt.zig:125` (`@import("msvcrt/cxxeh.zig").CxxFrameHandler`) |
| `malloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:8` (`mem.malloc`) |
| `calloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:23` (`mem.calloc`) |
| `realloc` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:39` (`mem.realloc`) |
| `free` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:34` (`mem.stub_free`) |
| `??2@YAPAXI@Z` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:8` (`mem.malloc`) |
| `??3@YAXPAX@Z` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:34` (`mem.stub_free`) |
| `strlen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:9` (`string.strlen`) |
| `strcpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:16` (`string.strcpy`) |
| `strncpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:25` (`string.strncpy`) |
| `strcat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:36` (`string.strcat`) |
| `strncat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:45` (`string.strncat`) |
| `strcmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:63` (`string.strcmp`) |
| `strncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:67` (`string.strncmp`) |
| `_stricmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:73` (`string.stricmp`) |
| `_strcmpi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:73` (`string.stricmp`) |
| `_strnicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:96` (`string.strnicmp`) |
| `strchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:113` (`string.strchr`) |
| `strrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:121` (`string.strrchr`) |
| `strstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:129` (`string.strstr`) |
| `strpbrk` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:137` (`string.strpbrk`) |
| `strcspn` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:144` (`string.strcspn`) |
| `strtok` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:937` (`string.strtok`) |
| `_strdup` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:149` (`string.strdup`) |
| `_wcsdup` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:163` (`string.wcsdup`) |
| `memset` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:49` (`mem.memset`) |
| `memcpy` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:56` (`mem.memcpy`) |
| `memmove` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:58` (`mem.memmove`) |
| `memcmp` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:64` (`mem.memcmp`) |
| `_memicmp` | cdecl | Partially implemented | `src/win32/msvcrt/mem.zig:78` (`mem.memicmp`) |
| `atoi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:338` (`string.atoi`) |
| `atol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:338` (`string.atoi`) |
| `_itoa` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:169` (`string.itoa`) |
| `_ltoa` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:169` (`string.itoa`) |
| `_ultoa` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:175` (`string.ultoa`) |
| `strtoul` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:229` (`string.strtoul`) |
| `strtol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:314` (`string.strtol`) |
| `_atoi64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:333` (`string.atoi64`) |
| `_strtoi64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:323` (`string.strtoi64`) |
| `_strtoui64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:328` (`string.strtoui64`) |
| `_i64toa` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:188` (`string.i64toa`) |
| `_ui64toa` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:193` (`string.ui64toa`) |
| `strerror` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `atof` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:868` (`string.atof`) |
| `abort` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1293` (`process.abort`) |
| `_crt_atexit` | cdecl | Stub | `src/win32/msvcrt/process.zig:1297` (`process.stub_crt_atexit`) |
| `__acrt_iob_func` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:460` (`file.acrt_iob_func`) |
| `__stdio_common_vfprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:1088` (`fmt.stdio_common_vfprintf`) |
| `__stdio_common_vsprintf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:1097` (`fmt.stdio_common_vsprintf`) |
| `__stdio_common_vfscanf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:1105` (`fmt.stdio_common_vfscanf`) |
| `__stdio_common_vsscanf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:1114` (`fmt.stdio_common_vsscanf`) |
| `_configure_narrow_argv` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `_initialize_narrow_environment` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `_set_new_mode` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `_set_invalid_parameter_handler` | cdecl | Stub | `src/win32/msvcrt/process.zig:1269` (`process.stub_set_app_type`) |
| `asctime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:294` (`time_mod.asctime`) |
| `_time64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:331` (`time_mod.time64`) |
| `_localtime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:374` (`time_mod.localtime64`) |
| `_gmtime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:382` (`time_mod.gmtime64`) |
| `_mktime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:258` (`time_mod.mktime64`) |
| `_ftime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:397` (`time_mod.ftime64`) |
| `_strerror` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `wcslen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:349` (`string.wcslen`) |
| `wcscpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:391` (`string.wcscpy`) |
| `wcsncpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:400` (`string.wcsncpy`) |
| `wcscat` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:408` (`string.wcscat`) |
| `wcscmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:416` (`string.wcscmp`) |
| `wcsncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:420` (`string.wcsncmp`) |
| `_wcsicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:424` (`string.wcsicmp`) |
| `_wcsnicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:432` (`string.wcsnicmp`) |
| `wcschr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:452` (`string.wcschr`) |
| `_wcsupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:357` (`string.wcsupr`) |
| `wcstol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:487` (`string.wcstol`) |
| `_wtoi` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:513` (`string.wtoi`) |
| `_wtol` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:513` (`string.wtoi`) |
| `_wtoi64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:509` (`string.wtoi64`) |
| `_wcstoi64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:499` (`string.wcstoi64`) |
| `_wcstoui64` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:504` (`string.wcstoui64`) |
| `_i64tow` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:198` (`string.i64tow`) |
| `_ui64tow` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:203` (`string.ui64tow`) |
| `_access` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:57` (`file.access`) |
| `_getcwd` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:268` (`path.getcwd`) |
| `_sopen` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:117` (`file.sopen`) |
| `_read` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:168` (`file.read`) |
| `_write` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:192` (`file.write`) |
| `_lseek` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:223` (`file.lseek`) |
| `_close` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:233` (`file.close`) |
| `_tell` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:273` (`file.tell`) |
| `_chsize` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:282` (`file.chsize`) |
| `_filelength` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:311` (`file.filelength`) |
| `_fstat` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:340` (`file.fstat`) |
| `_getch` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_stat` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:326` (`file.stat`) |
| `_get_osfhandle` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:447` (`file.get_osfhandle`) |
| `_open_osfhandle` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:453` (`file.open_osfhandle`) |
| `_isatty` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_unlink` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:73` (`file.unlink`) |
| `_dup` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_dup2` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_chdir` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_chdrive` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `remove` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:73` (`file.unlink`) |
| `rename` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:93` (`file.rename`) |
| `_searchenv` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:212` (`path.searchenv`) |
| `_setmode` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:441` (`io.setmode`) |
| `fopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:487` (`io.fopen`) |
| `fclose` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:591` (`io.fclose`) |
| `fread` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:731` (`io.fread`) |
| `fwrite` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:776` (`io.fwrite`) |
| `fseek` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:813` (`io.fseek`) |
| `ftell` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:861` (`io.ftell`) |
| `fgetc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:925` (`io.fgetc`) |
| `getc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:925` (`io.fgetc`) |
| `getchar` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:949` (`io.getchar`) |
| `putchar` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:974` (`io.putchar`) |
| `fputc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:955` (`io.fputc`) |
| `putc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:955` (`io.fputc`) |
| `puts` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:754` (`fmt.puts`) |
| `fputs` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:782` (`fmt.fputs`) |
| `ungetc` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:285` (`io.ungetc`) |
| `fflush` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:621` (`io.fflush`) |
| `_flushall` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:668` (`io._flushall`) |
| `setvbuf` | cdecl | Stub | `src/win32/msvcrt/io.zig:680` (`io.setvbuf`) |
| `rewind` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:831` (`io.rewind`) |
| `ferror` | cdecl | Fully implemented | `src/win32/msvcrt/io.zig:844` (`io.ferror`) |
| `feof` | cdecl | Fully implemented | `src/win32/msvcrt/io.zig:853` (`io.feof`) |
| `freopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:718` (`io.freopen`) |
| `fgets` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:881` (`io.fgets`) |
| `_fsopen` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:480` (`io.fsopen`) |
| `_fcloseall` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:691` (`io._fcloseall`) |
| `__p__iob` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:367` (`io.p_iob`) |
| `printf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:573` (`fmt.printf`) |
| `vprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:591` (`fmt.vprintf`) |
| `fprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/io.zig:989` (`io.fprintf`) |
| `fwprintf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:1028` (`io.fwprintf`) |
| `vfprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:611` (`fmt.vfprintf`) |
| `_vsnprintf` | cdecl | Fully implemented | `src/win32/msvcrt/fmt.zig:630` (`fmt.vsnprintf`) |
| `_snprintf` | variadic (cdecl) | Fully implemented | `src/win32/msvcrt/fmt.zig:658` (`fmt.snprintf`) |
| `sprintf` | variadic (cdecl) | Fully implemented | `src/win32/msvcrt/fmt.zig:729` (`fmt.sprintf`) |
| `swprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:674` (`fmt.swprintf`) |
| `sscanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:797` (`fmt.sscanf`) |
| `fscanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:830` (`fmt.fscanf`) |
| `scanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:845` (`fmt.scanf`) |
| `tmpfile` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_pctype` | data | Data export | `src/win32/msvcrt.zig:286` (`exportAddr(g_base, process.g_pctype_ptr, &state.msvcrt_pctype_ptr)`) |
| `__p__pctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:563` (`string.p_pctype`) |
| `isalnum` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:582` (`string.isalnum`) |
| `isalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:587` (`string.isalpha`) |
| `isdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:594` (`string.isdigit`) |
| `isxdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:616` (`string.isxdigit`) |
| `isspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:609` (`string.isspace`) |
| `isprint` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:621` (`string.isprint`) |
| `ispunct` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:626` (`string.ispunct`) |
| `isupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:599` (`string.isupper`) |
| `islower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:604` (`string.islower`) |
| `_open` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:117` (`file.sopen`) |
| `tolower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:636` (`string.tolower`) |
| `toupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:644` (`string.toupper`) |
| `iswctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:696` (`string.iswctype`) |
| `towlower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:746` (`string.towlower`) |
| `towupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:731` (`string.towupper`) |
| `mbtowc` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:380` (`misc.mbtowc`) |
| `setlocale` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:334` (`misc.setlocale`) |
| `localeconv` | cdecl | Fully implemented | `src/win32/msvcrt/misc.zig:357` (`misc.localeconv`) |
| `_isctype` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:631` (`string.isctype`) |
| `_ismbcspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:754` (`string.ismbcspace`) |
| `_ismbcalnum` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:582` (`string.isalnum`) |
| `_ismbcdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:594` (`string.isdigit`) |
| `_ismbcalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:587` (`string.isalpha`) |
| `_ismbblead` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_mbscspn` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:144` (`string.strcspn`) |
| `_mbsspn` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_mbsstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:129` (`string.strstr`) |
| `_mbsinc` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:762` (`string.mbsinc`) |
| `_mbschr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:113` (`string.strchr`) |
| `_mbsrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:121` (`string.strrchr`) |
| `_mbsncmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:67` (`string.strncmp`) |
| `_mbscmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:63` (`string.strcmp`) |
| `_mbsicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:79` (`string.mbsicmp`) |
| `_mbsnbcpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:25` (`string.strncpy`) |
| `_mbsnbcmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:67` (`string.strncmp`) |
| `_mbsnbicmp` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:96` (`string.strnicmp`) |
| `_mbspbrk` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:137` (`string.strpbrk`) |
| `_mbstok` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:937` (`string.strtok`) |
| `_mbccpy` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:771` (`string.mbccpy`) |
| `_mbclen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:776` (`string.mbclen`) |
| `_mbsdec` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:781` (`string.mbsdec`) |
| `_mbstrlen` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:9` (`string.strlen`) |
| `_mbctolower` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:636` (`string.tolower`) |
| `_mbctoupper` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:644` (`string.toupper`) |
| `_mbctype` | data | Data export | `src/win32/msvcrt.zig:334` (`exportAddr(g_base, process.g_mbctype_array, &state.msvcrt_mbctype)`) |
| `_mbslwr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:913` (`string.strlwr`) |
| `_mbsupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:920` (`string.strupr`) |
| `_strupr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:920` (`string.strupr`) |
| `_setmbcp` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_getmbcp` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_EH_prolog` | cdecl | Partially implemented | `src/win32/msvcrt.zig:343` (`@intFromPtr(except.stub_EH_prolog)`) |
| `_setjmp3` | cdecl | Partially implemented | `src/win32/msvcrt.zig:344` (`@intFromPtr(except.setjmp3)`) |
| `longjmp` | cdecl | Partially implemented | `src/win32/msvcrt.zig:345` (`@intFromPtr(except.longjmp)`) |
| `qsort` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:284` (`misc.qsort`) |
| `bsearch` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:293` (`misc.bsearch`) |
| `tmpnam` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:350` (`path.tmpnam`) |
| `_tempnam` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:315` (`path.tempnam`) |
| `_mktemp` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:23` (`path.mktemp`) |
| `_splitpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:74` (`path.splitpath`) |
| `_makepath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:111` (`path.makepath`) |
| `_fullpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:177` (`path.fullpath`) |
| `getenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1004` (`process.getenv`) |
| `_putenv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:1079` (`process.putenv`) |
| `_errno` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:315` (`misc.errno`) |
| `__doserrno` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:315` (`misc.errno`) |
| `_except_handler3` | cdecl | Fully implemented | `src/win32/msvcrt/except.zig:106` (`except.except_handler3`) |
| `_local_unwind2` | cdecl | Fully implemented | `src/win32/msvcrt/except.zig:150` (`except.local_unwind2`) |
| `_global_unwind2` | cdecl | Fully implemented | `src/win32/msvcrt/except.zig:161` (`except.global_unwind2`) |
| `_ftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:157` (`time_mod.ftime`) |
| `time` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:63` (`time_mod.time`) |
| `localtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:75` (`time_mod.localtime`) |
| `gmtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:91` (`time_mod.gmtime`) |
| `difftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:102` (`time_mod.difftime`) |
| `_difftime64` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:108` (`time_mod.difftime64`) |
| `strftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:450` (`time_mod.strftime`) |
| `_strtime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:583` (`time_mod.strtime`) |
| `_strdate` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:594` (`time_mod.strdate`) |
| `_tzset` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:149` (`time_mod.tzset`) |
| `ctime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:133` (`time_mod.ctime`) |
| `rand` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:42` (`misc.rand`) |
| `srand` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:27` (`misc.srand`) |
| `ceil` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:63` (`math.ceil`) |
| `floor` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:69` (`math.floor`) |
| `modf` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:80` (`math.modf`) |
| `frexp` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:86` (`math.frexp`) |
| `ldexp` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:93` (`math.ldexp`) |
| `_ftol` | cdecl | Partially implemented | `src/win32/msvcrt.zig:381` (`@intFromPtr(math.ftol)`) |
| `_CIpow` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:99` (`math.pow`) |
| `pow` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:99` (`math.pow`) |
| `_CIfmod` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:75` (`math.fmod`) |
| `fmod` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:75` (`math.fmod`) |
| `_CIatan2` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:191` (`math.atan2`) |
| `atan2` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:191` (`math.atan2`) |
| `_CIsqrt` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:132` (`math.sqrt`) |
| `sqrt` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:132` (`math.sqrt`) |
| `_CIsin` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:137` (`math.sin`) |
| `sin` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:137` (`math.sin`) |
| `_CIcos` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:146` (`math.cos`) |
| `cos` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:146` (`math.cos`) |
| `_CItan` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:155` (`math.tan`) |
| `tan` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:155` (`math.tan`) |
| `_CIasin` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:164` (`math.asin`) |
| `asin` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:164` (`math.asin`) |
| `_CIacos` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:173` (`math.acos`) |
| `acos` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:173` (`math.acos`) |
| `_CIatan` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:182` (`math.atan`) |
| `atan` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:182` (`math.atan`) |
| `_CIexp` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:200` (`math.exp`) |
| `exp` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:200` (`math.exp`) |
| `_CIlog` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:209` (`math.log`) |
| `log` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:209` (`math.log`) |
| `_CIlog10` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:218` (`math.log10`) |
| `log10` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:218` (`math.log10`) |
| `_CIsinh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:227` (`math.sinh`) |
| `sinh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:227` (`math.sinh`) |
| `_CIcosh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:236` (`math.cosh`) |
| `cosh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:236` (`math.cosh`) |
| `_CItanh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:245` (`math.tanh`) |
| `tanh` | cdecl | Fully implemented | `src/win32/msvcrt/math.zig:245` (`math.tanh`) |
| `_flsbuf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:955` (`io.fputc`) |
| `_filbuf` | cdecl | Partially implemented | `src/win32/msvcrt/io.zig:925` (`io.fgetc`) |
| `_utime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:203` (`time_mod.stub_utime`) |
| `_futime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:220` (`time_mod.stub_futime`) |
| `_osver` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `__unDName` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_atoldbl` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:878` (`string.atoldbl`) |
| `_adj_fdiv_r` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_findfirst` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:387` (`file.findfirst`) |
| `_findnext` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:416` (`file.findnext`) |
| `_findclose` | cdecl | Partially implemented | `src/win32/msvcrt/file.zig:435` (`file.findclose`) |
| `__p___wargv` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:334` (`process.p_wargv`) |
| `__p__wpgmptr` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `??1type_info@@UAE@XZ` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_CxxThrowException` | cdecl | Partially implemented | `src/win32/msvcrt.zig:403` (`CxxThrowException`) |
| `?terminate@@YAXXZ` | cdecl | Partially implemented | `src/win32/msvcrt.zig:404` (`terminate`) |
| `_wcsrev` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `wcsspn` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_snwprintf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:693` (`fmt.snwprintf`) |
| `_pclose` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `_popen` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `iswspace` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:716` (`string.iswspace`) |
| `iswdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:721` (`string.iswdigitW`) |
| `wcsrchr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:460` (`string.wcsrchr`) |
| `iswalpha` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:711` (`string.iswalpha`) |
| `wcstoul` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:494` (`string.wcstoul`) |
| `iswxdigit` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:726` (`string.iswxdigitW`) |
| `_pipe` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `swscanf` | variadic (cdecl) | Partially implemented | `src/win32/msvcrt/fmt.zig:811` (`fmt.swscanf`) |
| `wcsstr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:468` (`string.wcsstr`) |
| `_vsnwprintf` | cdecl | Partially implemented | `src/win32/msvcrt/fmt.zig:680` (`fmt.vsnwprintf`) |
| `_wcslwr` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:363` (`string.wcslwr`) |
| `_getdcwd` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:302` (`path.getdcwd`) |
| `_itow` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:182` (`string.itow`) |
| `wcstok` | cdecl | No-op fallback | `src/win32/msvcrt/misc.zig:110` (`misc.stub_ignore_ptr`) |
| `_ltow` | cdecl | Fully implemented | `src/win32/msvcrt/string.zig:182` (`string.itow`) |
| `_wsplitpath` | cdecl | Partially implemented | `src/win32/msvcrt/path.zig:79` (`path.wsplitpath`) |
| `wcstod` | cdecl | Stub | `src/win32/msvcrt/misc.zig:102` (`misc.stub_ignore_i32`) |
| `wcscoll` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:416` (`string.wcscmp`) |
| `abs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:403` (`misc.abs`) |
| `labs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:413` (`misc.labs`) |
| `llabs` | cdecl | Partially implemented | `src/win32/msvcrt/misc.zig:418` (`misc.llabs`) |
| `clock` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:270` (`time_mod.clock`) |
| `_lock` | cdecl | Stub | `src/win32/msvcrt/misc.zig:426` (`misc.stub_noop1`) |
| `_unlock` | cdecl | Stub | `src/win32/msvcrt/misc.zig:426` (`misc.stub_noop1`) |
| `iscntrl` | cdecl | Partially implemented | `src/win32/msvcrt/string.zig:789` (`string.iscntrl`) |
| `_cexit` | cdecl | Stub | `src/win32/msvcrt/misc.zig:424` (`misc.stub_noop0`) |
| `_amsg_exit` | cdecl | Stub | `src/win32/msvcrt/misc.zig:426` (`misc.stub_noop1`) |
| `_swab` | cdecl | Stub | `src/win32/msvcrt/misc.zig:428` (`misc.stub_noop3`) |
| `mktime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:241` (`time_mod.mktime`) |
| `wcsftime` | cdecl | Partially implemented | `src/win32/msvcrt/time.zig:550` (`time_mod.wcsftime`) |
| `_fileno` | cdecl | Fully implemented | `src/win32/msvcrt/file.zig:264` (`file.fileno`) |
| `_beginthreadex` | cdecl | Partially implemented | `src/win32/msvcrt/process.zig:570` (`process.beginthreadex`) |
