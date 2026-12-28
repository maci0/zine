# Zine implementation status

Implemented and verified state of Zine's x86 CPU, PE loader, Win32 layer, and FLTK/web GUIs. See [ARCHITECTURE.md](ARCHITECTURE.md), [API_COVERAGE.md](API_COVERAGE.md), [TODO.md](TODO.md), and [CLI_STATUS.md](CLI_STATUS.md).

Last verified: 2026-08-08 (dated baseline; re-measurement requires external MSVC binaries under `MSVC_ROOT`).

## Verification state

| Suite | Result | Command |
|---|---|---|
| Native x86 (interpreter, web backend) | **158 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --native` |
| Native x86_64 (compat mode) | **158 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --native64` |
| WASM32 (wasmtime) | **128 PASS / 0 FAIL** | `SKIP_BUILD=1 ./tests/test_msvc_cli.sh --wasmtime` |
| FLTK (x86_64, Xvfb), 2026-12-28 | 18 PASS / 2 FAIL (`dlgt_app`, `clr_gui`) | `SKIP_BUILD=1 ./tests/fltk_smoke.sh` |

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

Both wasm32 builds write `zig-out/bin/zine.wasm32.wasm`: rebuild plain (`zig build -Darch=wasm32`) for wasmtime/wasmer suites, or with `-Djit_host=true` for `zine-host --jit`.

## JIT x86-to-WASM execution (via zine-host)

- `zine-host zine.wasm32.wasm -- --jit ./app.exe` compiles x86 basic blocks to WASM and runs them via the host runtime, alternating per block with the interpreter for control flow and untranslated opcodes.
- Blocks cache in a 4096-entry direct-mapped table (`eip & 4095`, source bytes revalidated per hit); branch targets differing from `eip + insn_len` mark block entries.
- State crosses via `JitCpuState` in WASM linear memory (GPRs, EIP, EFLAGS, `fs_base`, `mem_base`).
- 2026-08-08 slice: `sehtest` (SEH in JIT), `sehnest` (nested SEH), and `regapp` (registry read) passed under `zine-host --jit` (native `--jit` validates compilation only; see `AGENTS.md`).
- Hot-block counters log at 10/100/1000/10000 hits and print a summary on normal exit.
- Fixed in that slice: CF/OF calculation in `translateAlu`/`translateGroup1` (ADD/SUB/CMP), FS-relative memory ops via `JitCpuState.fs_base`, and 8/16-bit register masking preserving upper bits (AH/CH/DH/BH at offset 8).

The MSVC suite tests CLI tools end-to-end (`CL`/`LINK`/`RC`/`CVTRES`/`DUMPBIN`/`LIB`, etc.), startup checks (`NMAKE`, `MIDL`, `MC`, `UNDNAME`, `EDITBIN`, etc.), and GUI apps against the web backend. `tests/fltk_smoke.sh` runs 20 self-exiting GUI apps under Xvfb with `zine.x86_64 --fltk`; common dialogs, menus and the controls of Notepad, Notepad2, Calculator, Minesweeper, Task Manager, Sound Recorder, PuTTY and PuTTYgen were checked by eye under Xvfb on 2026-12-28.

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
  `TrackPopupMenu` context menus. `WM_INITMENU` and `WM_INITMENUPOPUP` come before a menu
  opens; accelerator tables (LoadAccelerators, TranslateAccelerator) work.
- Dialogs: DialogBoxParamA from PE dialog templates (DLU-to-pixel scaling), modal
  dialogs on FLTK, `WM_INITDIALOG`, control inventory and item text.
- Common controls: Button/Static, status bar (`msctls_statusbar32`), progress bar
  (`msctls_progress32`, min/max/value), edit controls.
- Clipboard: OpenClipboard/EmptyClipboard/GlobalAlloc/SetClipboardData (`CF_TEXT`)
  reach `renderer.setClipboard`, so the web UI and FLTK `Fl::copy` both receive real
  guest clipboard writes.
- Window icon: RT_ICON and RT_GROUP_ICON extraction (`loader/icon_parser.zig`),
  base64-encoded and shown in the title bar, taskbar, and favicon.
- GDI text: with FLTK, in the selected font of the host (CP1252 characters, no rotation),
  measured by the same glyphs (`gui/font_sheet.zig`); otherwise in a built-in 5x7 font.
  DrawText/DrawTextEx break, align, clip, and shorten.
- File dialogs: GetOpenFileNameA/W and GetSaveFileNameA/W fill in the OPENFILENAME fields.
  The web page uploads a file. FLTK shows the Windows 2000 dialog over `C:\` and `Z:\` and
  honors title, folder, filters, default extension, and the flags for missing and existing
  files; it picks one file.
- Keyboard: TranslateMessage produces WM_CHAR (US layout, with Shift and Control), and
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
  control with `EN_CHANGE`; a control holds at most 64 KB, of which
  the web page lets the user type 512 characters.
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
  item-list operations, up to 4096 rows. The web backend renders `.win2k-listbox`; FLTK
  uses a `Fl_Hold_Browser` for lists and trees.
- ComboBox: CB_* messages. The web backend renders a dropdown and list; FLTK has
  the drop-down list and the one with a field.
- TabControl: TCM_* messages. The MSVC6 SDK uses `0x1307`/`0x130C` (TCIF_PARAM-era)
  numbers that differ from newer SDKs, and Zine handles them explicitly.
- ListView: LVM_* messages (columns/items/selection), shown as web table rows or an
  FLTK browser with columns, icons, sorting, and virtual rows.
- TreeView: TVM_* messages (TVM_INSERTITEMA at 0x1100 with TVINSERTSTRUCT, TVM_GETITEMA
  with the TVITEM layout: index in `hItem` +4, output buffer `pszText` +16). The web
  backend renders `.win2k-treeview`; FLTK draws lines, buttons,
  and icons.
- Header control: HDM_* messages (HDM_INSERTITEMA pszText at +8), shown as a web
  `.win2k-header` bar.
- UpDown, Trackbar, and DateTimePicker: msctls_updown32 (UDM_SETRANGE32/GETRANGE32/
  SETPOS/GETPOS, negative ranges handled), msctls_trackbar32
  (TBM_SETRANGE/GETRANGEMIN/MAX/SETPOS/GETPOS), and SysDateTimePick32
  (DTM_SETSYSTEMTIME/GETSYSTEMTIME with a SYSTEMTIME mirror; MSVC6 has GDT_VALID = 0,
  unlike modern SDKs). The web backend shows a range input, a value box, and date text;
  FLTK has a trackbar with ticks, arrows beside the buddy, and a field without a drop-down.
- MonthCal, Tooltip, and Animation: SysMonthCal32 (MCM_GETCURSEL/SETCURSEL/GETTODAY/
  SETTODAY with SYSTEMTIME), tooltips_class32 (TTM_ADDTOOLA captures the tip text;
  TTM_ACTIVATE/DELTOOL/SETMAXTIPWIDTH), and SysAnimate32 (ACM_OPEN/PLAY/STOP).
- FLTK only: controls stand where the program puts them, with its fonts (WM_SETFONT),
  stacking, focus, disabled state, pictures, and WM_DRAWITEM; toolbars, rebars, image
  lists, and the system image list (SHGetFileInfo); scroll bars of windows and controls;
  menu bars in dialogs, dialogs over dialogs, and the size grip.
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
- FindText and ReplaceText: modeless Find/Replace dialogs (FindTextA/W and ReplaceTextA/W return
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
  and the remaining stub modules (38 in total, mspdb60 WASM-only). See
  `ARCHITECTURE.md` for the module map.
- MSVC CLI toolchain: CL, LINK, RC (including `NAME ICON "file.ico"`, which produces
  RT_ICON and RT_GROUP_ICON), CVTRES, DUMPBIN, LIB, NMAKE, UNDNAME, EDITBIN, MIDL, MC,
  and more. `.bat`/`.cmd` wrappers (VCVARS32.BAT) are parsed natively. See
  `CLI_STATUS.md`.
- PE loading: imports and relocations, resource trees (dialogs, menus, icons, string
  tables, version), and DLL mode. `zig build -Ddll=all` builds 37 stub DLLs as real
  Windows DLLs; the 38th embedded module, `mpr`, has no external DLL entry point in
  `build.zig`.
- x86 core: interpreter with decode cache, SSE/SSE2, x87 FPU, and an x86-to-WASM JIT
  compiler with end-to-end host execution via `zine-host` / `-Djit_host=true` (see the
  JIT section above). Native `--jit` validates compilation while the interpreter
  executes; it does not run the compiled blocks.

## Known remaining and deferred work

Open items (prioritized in [`TODO.md`](TODO.md)):

- **WASM JIT coverage**: straight-line blocks execute end-to-end (`sehtest`, `sehnest`, `regapp` green under `zine-host --jit` on 2026-08-08); unhandled opcodes fall back to the interpreter. Remaining work: wider opcode coverage and hot-block pre-warming.
- **WASI timers**: single-threaded WASI delivers `WM_TIMER` inline during message pumping (WASM builds run headless `.none` unless `-Dbrowser_ui`; `TIMER` suite runs on WASI too).
- **DirectX / GDI unsupported**: D3D 3/7 textures, lights, materials (primitives use vertex colors), state blocks, single-vertex calls (fail); YUV/compressed DirectDraw surfaces and overlays; wide/dashed pens (drawn thin/solid) and pattern/hatched brushes (setters succeed so guests continue; light/material getters fail). D3D8 draws only direct back-buffer writes/clears (draw calls succeed). `IDirect3D`, `IDirect3D2`, `IDirect3DTexture` return `E_NOINTERFACE`. GDI omits clip regions, mapping modes, palettes; `GetDeviceCaps` always reports 1024×768.
- **Audio / input unsupported**: `PlaySound` system sounds, MIDI (no-op success), 3D/ADPCM buffers, Miles digital output, mixer, aux, wave-in, MCI, joystick (fail as absent).
- **`zine-host` CLI toolchain**: `CL.EXE` fails spawning `C1.DLL` due to a spawn/file gap in `zine-host` (unrelated to JIT).
