# Zine implementation status

This page records what is implemented and verified in Zine's x86 CPU, PE loader,
Win32 compatibility layer, and FLTK and web GUIs. See
[ARCHITECTURE.md](ARCHITECTURE.md) for the design,
[API_COVERAGE.md](API_COVERAGE.md) for per-DLL coverage, [TODO.md](TODO.md) for
remaining work, and [CLI_STATUS.md](CLI_STATUS.md) for the MSVC tools.

Last verified: 2026-08-08 (native 158/0, native64 158/0, wasmtime 128/0, FLTK smoke
20/0). Treat these counts as a dated baseline. They have not been re-measured,
because the suites need external MSVC binaries under `MSVC_ROOT`.

## Verification state

| Suite | Result | Command |
|---|---|---|
| Native x86 (interpreter, web backend) | **158 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --native` |
| Native x86_64 (compat mode) | **158 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --native64` |
| WASM32 (wasmtime) | **128 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --wasmtime` |
| FLTK (x86_64, Xvfb) | **20 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/fltk_smoke.sh` |

Builds (Zig 0.17.1; do not pass `--` between `zig build` and `-D` flags):

```
zig build -Darch=x86        # native 32-bit interpreter, web backend → zine.x86
zig build -Darch=x86_64 -Dfltk   # native 64-bit compat + FLTK backend → zine.x86_64
zig build -Darch=aarch64 -Dos=linux # Linux aarch64 (GuestMemory interpreter) → zine.aarch64-linux
zig build -Darch=aarch64    # macOS Apple Silicon (GuestMemory interpreter) → zine.aarch64
zig build -Darch=x86_64 -Dos=macos # macOS Intel (32-bit compat mode) → zine.x86_64-macos
zig build -Darch=wasm32     # WASM build → zine.wasm32.wasm (no JIT imports; used by wasmtime/wasmer suites)
zig build -Darch=wasm32 -Djit_host=true   # WASM build with JIT host imports → zine.wasm32.wasm (for zine-host --jit)
zig build -Dhost      # zine-host: native wasmer wrapper (WASI + JIT imports)
```

The two wasm32 builds write the same `zig-out/bin/zine.wasm32.wasm`. Rebuild plain
(`zig build -Darch=wasm32`) before running the wasmtime/wasmer suites, and rebuild
with `-Djit_host=true` before testing the JIT path via zine-host.

## JIT x86-to-WASM execution (via zine-host)

The WASM build can JIT-compile x86 basic blocks to WASM and execute them through a
host runtime instead of the interpreter:

- `zine-host zine.wasm32.wasm -- --jit ./app.exe` runs the app with JIT execution.
  The interpreter handles control-flow instructions and any untranslated opcodes, so
  the JIT and the interpreter alternate per basic block.
- Blocks are compiled when first reached and cached in a 4096-entry direct-mapped
  table (`eip & 4095`, with the source bytes revalidated on every hit), then run
  again on later visits, which is how loops become hot blocks.
- Block entries are found from the interpreter's linear continuation: a branch target
  that differs from `eip + insn_len` is a block entry.
- State crosses in `JitCpuState`, which lives in WASM linear memory (GPRs, EIP,
  EFLAGS, FS base, mem_base).
- The 2026-08-08 slice verified `sehtest` (SEH caught inside JIT'd code), `sehnest`
  (nested SEH), and `regapp` (registry read), all green with `--jit`. The `--jit`
  mode of `tests/test_msvc_cli.sh` runs the native interpreter path with JIT
  validation only and does not execute compiled blocks (see AGENTS.md), so those
  results came from the zine-host path above, not from that flag.
- Hot-block detection counts executions per block, logs live at the 10, 100, 1000, and
  10000 milestones, and prints a summary at the end of the run if the app returns
  normally.

That slice also fixed three bugs that silently mis-executed code:

- `translateAlu`/`translateGroup1` never computed CF and OF for ADD/SUB/CMP, so
  conditional branches on carry or overflow (`jae`/`jb`/`jo` and others) took wrong
  paths. One skipped a table-init loop and corrupted pioinfo.
- FS-relative memory operations ignored the segment base, so `mov fs:[0],esp` (SEH
  frame install) wrote to VA 0. `JitCpuState` now carries `fs_base`.
- Byte and word register operands loaded the full 32-bit register, so `cmp al, [mem]`
  compared the whole EAX. Register loads and stores now mask to 8/16 bits and preserve
  the untouched upper bits (AH/CH/DH/BH via offset 8).

The MSVC suite runs the CLI toolchain end to end (CL/LINK/RC/CVTRES/DUMPBIN/LIB and
others) plus the GUI app sections below. Startup checks that run the real binary and
check its output cover the remaining tools (NMAKE, MIDL, MC, UNDNAME, EDITBIN, and the
rest). The suite drives GUI apps against the web backend. `tests/fltk_smoke.sh`
verifies the FLTK backend: it compiles and runs the 20 self-exiting GUI apps under Xvfb
with `zine.x86_64 --fltk` and checks each app's `-check`/`-done` output (20/0 green).
The interactive dialogs (ChooseColor/ChooseFont/Print/PageSetup/Find) and the context
menu were verified on FLTK by hand under Xvfb.

## Implemented Windows GUI surface (web and FLTK backends)

Both backends share `src/gui/renderer.zig` (`src/gui/app.js` for web,
`src/gui/fltk_ui.zig` and `src/gui/fltk_bridge.{h,cpp}` for FLTK), so each Win32
operation is implemented once:

- Window and framebuffer: CreateWindowExA/SetWindowPos/MoveWindow, client-area
  derivation, title bar (SetWindowTextA), Win2K frame metrics.
- Control text: GetWindowTextA and WM_GETTEXT read back control text the same way for
  every control. A per-hwnd text store (the initial CreateWindowEx label plus
  SetWindowTextA updates) serves Button/Static children, dialog control texts, and the
  selected-item text of ListBox/ComboBox.
- Menus: parsed PE menu resources, Win2K-styled dropdowns, accelerator underlines, and
  `TrackPopupMenu` context menus (web popup / `Fl_Menu_Button`).
- Dialogs: DialogBoxParamA from PE dialog templates (DLU-to-pixel scaling), modal
  dialogs on FLTK, `WM_INITDIALOG`, control inventory and item text.
- Common controls: Button/Static, status bar (`msctls_statusbar32`), progress bar
  (`msctls_progress32`, min/max/value), edit controls.
- Clipboard: OpenClipboard/EmptyClipboard/GlobalAlloc/SetClipboardData (`CF_TEXT`)
  reach `renderer.setClipboard`, so the web UI and FLTK `Fl::copy` both receive real
  guest clipboard writes.
- Window icon: RT_ICON and RT_GROUP_ICON extraction (`loader/icon_parser.zig`),
  base64-encoded and shown in the title bar, taskbar, and favicon.
- File dialogs: GetOpenFileNameA and GetSaveFileNameA (web file upload via WS / native
  FLTK `Fl_Native_File_Chooser`) fill in the OPENFILENAMEA fields.
- Keyboard: TranslateMessage produces WM_CHAR (US layout, Shift handled), and
  GetKeyboardState/GetKeyState read renderer state. `GetAsyncKeyState` is registered to
  the same `GetKeyState` handler, so it reports the current key state without the
  low-bit "pressed since last call" semantics Win32 specifies. `PeekMessageA` is a
  one-shot synthetic sequence (activate, then commands, then paint), not a queued
  message pump.
- Mouse: clicks, moves, capture, and `WM_MOUSEWHEEL`.
- Timers: SetTimer/KillTimer with a background WM_TIMER dispatcher thread on native.
  WASI has no threads, so the message pump checks expiry inline and still delivers
  WM_TIMER.
- Edit controls: WM_CHAR insertion into the control buffer, WM_GETTEXT/GetWindowText
  read-back (edit control and main-window title), EM_SETSEL/EM_GETSEL/EM_REPLACESEL/
  EM_LIMITTEXT/EM_SETREADONLY, and WM_COPY. Text typed in a dialog reaches its edit
  control with `EN_CHANGE`; a control holds at most 512 bytes.
- RichEdit: detection of the `RichEdit20A`/`RICHEDIT`/`RichEdit` classes, which share
  the EDIT text code (real RichEdit is an EDIT superset), plus the RichEdit 2.0 EM_*
  messages: EM_EXGETSEL/EM_EXSETSEL (CHARRANGE), EM_GETSELTEXT, EM_GETTEXTRANGE
  (TEXTRANGE), EM_GETCHARFORMAT (CHARFORMAT), EM_SETCHARFORMAT, EM_SETBKGNDCOLOR,
  EM_SETTEXTMODE/EM_GETTEXTMODE, EM_GETTEXTEX (GETTEXTEX), and EM_GETTEXTLENGTHEX
  (GTL_NUMCHARS/NUMBYTES). The MSVC6 richedit.h message numbers (WM_USER + n) were
  verified against the SDK.
- Dialog keyboard navigation: IsDialogMessageA moves between WS_TABSTOP children on
  Tab/Shift+Tab, maps Enter to the default button (BS_DEFPUSHBUTTON) and Esc to
  IDCANCEL, and starts focus on the first tabstop.
- Focus routing: SetFocus/GetFocus track the focused hwnd, which receives the keyboard.
- Button activation: Space or Enter on a focused button sends WM_COMMAND (BN_CLICKED).
- Checkboxes and radio buttons: BM_* get/set-check, auto-toggle on click, WS_GROUP
  radio-group mutual exclusion.
- ListBox: LB_* messages (add/count/get text/selection/delete) go to the shared
  item-list operations. The web backend renders `.win2k-listbox`; FLTK uses an `Fl_...`
  list widget.
- ComboBox: CB_* messages. The web backend renders a dropdown and list; FLTK uses
  `Fl_Choice`.
- TabControl: TCM_* messages. The MSVC6 SDK uses `0x1307`/`0x130C` (TCIF_PARAM-era)
  numbers that differ from newer SDKs, and Zine handles them explicitly.
- ListView: LVM_* messages (columns/items/selection), shown as web table rows or an
  FLTK browser.
- TreeView: TVM_* messages (TVM_INSERTITEMA at 0x1100 with TVINSERTSTRUCT, TVM_GETITEMA
  with the TVITEM layout: index in `hItem` +4, output buffer `pszText` +16). The web
  backend renders `.win2k-treeview`; FLTK uses `Fl_Hold_Browser` with the items
  rendered flat.
- Header control: HDM_* messages (HDM_INSERTITEMA pszText at +8), shown as a web
  `.win2k-header` bar.
- UpDown, Trackbar, and DateTimePicker: msctls_updown32 (UDM_SETRANGE32/GETRANGE32/
  SETPOS/GETPOS, negative ranges handled), msctls_trackbar32
  (TBM_SETRANGE/GETRANGEMIN/MAX/SETPOS/GETPOS), and SysDateTimePick32
  (DTM_SETSYSTEMTIME/GETSYSTEMTIME with a SYSTEMTIME mirror; MSVC6 has GDT_VALID = 0,
  unlike modern SDKs). The web backend shows a range input, a value box, and date text;
  FLTK uses Fl_Slider, Fl_Spinner, and a box.
- MonthCal, Tooltip, and Animation: SysMonthCal32 (MCM_GETCURSEL/SETCURSEL/GETTODAY/
  SETTODAY with SYSTEMTIME), tooltips_class32 (TTM_ADDTOOLA captures the tip text;
  TTM_ACTIVATE/DELTOOL/SETMAXTIPWIDTH), and SysAnimate32 (ACM_OPEN/PLAY/STOP).
- WM_CTLCOLOR: brush color mapping (system colors and CreateSolidBrush), applied by the
  renderer on both backends.
- ChooseColor: ChooseColorA with a host color chooser (FLTK `Fl_Color_Chooser` / web
  color-picker overlay). The call blocks, and the dialog JSON is replayed to WS clients
  that reconnect.
- ChooseFont: ChooseFontA/W with a host font chooser (web font picker / FLTK modal with
  font list, size, bold/italic, and preview). OK writes back LOGFONT
  (lfFaceName/lfHeight/lfWeight/lfItalic), iPointSize, and nFontType. The stub reads the
  caller's initial LOGFONT unconditionally and honors CF_LIMITSIZE;
  CF_INITTOLOGFONTSTRUCT is not implemented.
- PrintDlg: PrintDlgA/W with a host print dialog (web page-range/copies form / FLTK
  modal). It writes back nFromPage/nToPage/nCopies, returns a dummy printer DC on
  PD_RETURNDC, and returns without any UI on PD_RETURNDEFAULT.
- FindText and ReplaceText: modeless Find/Replace dialogs (FindTextA/ReplaceTextA return
  a dialog hwnd and the app keeps pumping). Host actions (find_next / replace /
  replace_all / close) fill the caller's FINDREPLACEA (lpstrFindWhat/lpstrReplaceWith/
  Flags incl. FR_FINDNEXT/FR_DOWN/FR_MATCHCASE/FR_REPLACE*) and post the registered
  FINDMSGSTRING ("commdlg_FindReplace") to the owner. RegisterWindowMessageA dedups by
  name, so the app's and the stub's registrations agree.
- PageSetupDlg: PageSetupDlgA/W with a host page-setup dialog (web margin/orientation
  form / FLTK modal). It writes back rtMargin and ptPaperSize in the caller's units
  (thousandths of an inch or 1/100 mm, per the PSD_ units flags) and sets PSD_MARGINS;
  PSD_RETURNDEFAULT returns without any UI.

The suite has these GUI sections, which all compile via CL, link, and run cleanly:
`GUI` (smoke), `GDI`, `DLG`, `MENU`, `MBX`, `CCTL`, `DLGT`, `CXT`, `SZ`, `CHAR`,
`TIMER`, `EDIT`, `DLGKB`, `FOCKEY`, `BTNKEY`, `CHK`, `RADGRP`, `LST`, `COMBO`,
`TAB`, `CLR`, `LV`, `TREE`, `HDR`, `CC`, `CF`, `RICH`, `GWT`, `PD`, `FT`,
`PS`, `UDT`, `MTA`. The Bun WebSocket helper `tests/scripts/ws_dialog.ts` answers the
dialogs of the `CC` color-chooser, `CF` font-chooser, `PD` print-chooser, `FT`
find-dialog, and `PS` page-setup checks.

## Native x86_64 compat chain (native64 mode)

The x86_64 build runs the 32-bit guest ABI. That took bare syscalls in posix_fs,
host_io, the loader, msvcrt, and kernel32, fork/exec for spawns, the 32-bit `MSG`
layout, FS-base switching around `pthread_create` (host code always keeps its own FS
base), and preserving EAX in `callWndProcSafe`. As of 2026-08-08 it is fully green:
`--native64` passes the whole CLI suite (158/0), including LINK.EXE (ReadSymbolTable)
and LIB.EXE (which spawns link.exe). That slice fixed two root causes:

- On native64, `callComparator` (qsort/bsearch) called 32-bit guest comparators as
  64-bit function pointers, so the CPU misdecoded the 32-bit machine code in long mode
  (LINK "Internal error during ReadSymbolTable"). It now goes through
  `callCompat32_4`. The EnumSystemLocalesA/W and DirectDraw EnumDisplayModes callbacks
  had the same latent bug and got the same fix.
- RCDLL's std.Io openFile/close hit TLS (`%fs:0x308`) inside the compat dispatch
  context. The `.rc` and `.res` paths now use raw `host_io`/`posix_fs` calls. The
  `NAME ICON` path in the same function still reads the `.ico` through
  `std.Io.Dir.cwd().openFile(runtime.io(), ...)`, so `RC.EXE /I` with an icon still
  touches TLS.

## Other implemented subsystems (summary)

- Per-app registry overrides: `app:<MODULE>:<KEY>` sections in `registry.toml` are
  served only when the launched executable (by basename) queries the key, and shadow the
  global value. Verified: REGAPP.EXE reads its override in all three modes.
- WASM SEH dispatch: `RaiseException` walks the guest's FS:[0] chain (guest memory via
  the TEB, recorded as `teb.teb_base_addr`), runs guest `_except_handler3`
  handlers/filters through a nested x86-interpreter run on the app's own stack, and on
  accept redirects the suspended interpreter into the `__except` block. Tests cover a
  `__try/__except` accept and a nested decline that continues the walk, including under
  the JIT.
- MSVCRT stdio: `fflush`/`_flushall`/`setvbuf`/`_fcloseall`/`freopen` are implemented
  with real return codes. Writes go unbuffered to the file descriptor, so a flush only
  reports success; `_fcloseall` closes dynamic streams; `freopen` closes and reopens.
- Win32 API layers: KERNEL32, MSVCRT, USER32, GDI32, NTDLL, COMDLG32, ADVAPI32 (registry
  via `registry.toml`), SHELL32, COMCTL32, SHLWAPI, DDRAW/D3D7, D3D8, DSOUND, DINPUT(8),
  WINMM, WS2_32/WSOCK32, OLEAUT32, MSS32, MFC42 (ordinal dummy stubs), IMAGEHLP, RPCRT4,
  and the remaining stub modules (37 in total, mspdb60 WASM-only). See
  `ARCHITECTURE.md` for the module map.
- MSVC CLI toolchain: CL, LINK, RC (including `NAME ICON "file.ico"`, which produces
  RT_ICON and RT_GROUP_ICON), CVTRES, DUMPBIN, LIB, NMAKE, UNDNAME, EDITBIN, MIDL, MC,
  and more. `.bat`/`.cmd` wrappers (VCVARS32.BAT) are parsed natively. See
  `CLI_STATUS.md`.
- PE loading: imports and relocations, resource trees (dialogs, menus, icons, string
  tables, version), and DLL mode. `zig build -Ddll=all` builds 36 stub DLLs as real
  Windows DLLs; the 37th embedded module, `mpr`, has no external DLL entry point in
  `build.zig`.
- x86 core: interpreter with decode cache, SSE/SSE2, x87 FPU, and an x86-to-WASM JIT
  compiler with end-to-end host execution via `zine-host` / `-Djit_host=true` (see the
  JIT section above). Native `--jit` validates compilation while the interpreter
  executes; it does not run the compiled blocks.

## Known remaining and deferred work

These items are open; [`TODO.md`](TODO.md) has the prioritized list.

- WASM JIT coverage: the JIT executes straight-line blocks end to end (sehtest SEH,
  sehnest nested SEH, and regapp registry were all green under `zine-host --jit` in the
  2026-08-08 slice, not re-measured since), but blocks with instructions the translator
  does not handle yet fall back to the interpreter. The main remaining JIT work is wider
  instruction coverage and hot-block pre-warming.
- WASI timer delivery: WASI is single-threaded and has no dispatcher thread, so a timer
  fires when the guest pumps messages. WASM builds run GUI apps headless (renderer
  backend `.none`) unless built with `-Dbrowser_ui`, so WM_TIMER delivery through the
  message loop can be verified on WASI too, and the TIMER suite section is not skipped
  there.
- wasmtime text-mode stdio is no longer a gap: `fopen("r")` and `fgets` read back
  through a byte-at-a-time `host_io` translation, and the STD suite section asserts it
  in every mode, wasmtime included.
- DirectX and GDI rendering that is unsupported: textures, lights and materials of
  Direct3D 3/7 (primitives are drawn in their vertex colors), state blocks and vertices
  passed one by one (both fail), YUV and compressed DirectDraw surfaces, overlays, pens
  wider than a pixel or dashed (drawn thin and solid), and pattern or hatched brushes.
  Setting a texture, light, material, pen or brush succeeds, because guests give up when
  it fails; reading a light or material back fails. Direct3D 8 draws only what the guest
  writes into the back buffer or clears, although its draw calls succeed. The interfaces
  `IDirect3D`, `IDirect3D2` and `IDirect3DTexture` fail with `E_NOINTERFACE`. GDI
  keeps no clip region, mapping mode or palette, and `GetDeviceCaps` reports 1024x768
  whatever the mode.
- Audio and input that is unsupported: the system sounds of `PlaySound`, MIDI (succeeds
  silently), 3D and ADPCM sound buffers, Miles digital output, mixer, aux, wave-in, MCI
  and joystick devices (all fail as absent).
- zine-host CLI toolchain: CL.EXE reaches the C1.DLL spawn under zine-host, but the child
  spawn fails because of an older spawn/file gap in zine-host that is unrelated to the
  JIT.
