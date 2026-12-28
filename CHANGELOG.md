# Releases and upgrades

`v1` (2026-03-22) marks the historical Win32 Compatibility Milestone; SemVer started at `0.2.0`. `0.2.0`, `0.8.0`, `0.15.0`, and `0.18.0` have no git tags (verify via `git tag -l`). `build.zig.zon` holds the current version; pin a commit to reproduce a build. No deprecation, support-window, or backport policy is documented.

Changes accumulate under `Unreleased`; `build.zig.zon` and `--version` advance on release with tag `v<version>`. Never edit published notes retroactively. `0.x` carries no compatibility promise; breaking changes take a minor bump.

### Unreleased

### 0.27.0 (2026-12-29)

#### Added

- Web UI: added the Windows 2000 Plus! Desktop Suite in a deferred `/extras.js` chunk (`4 KiB` gzip cap, zero pre-interactive bytes): Display Properties (`Appearance` with 8 classic/dark/accessible color schemes, `Background` with 5 HiDPI wallpapers, `Screen Saver & CRT` with live Starfield/3D Pipes/3D Marquee preview and 4 CRT filters, plus persistent `localStorage` restore), Analog Clock & Calendar flyout on `#taskbar-clock`, live Performance Monitor (`win2k.graph` FPS/dirty-rect KB/s + PNG screenshot export) with `#tray-perf` mini-meter, desktop context menu, Start `Settings` submenu, and `win2k.arrange` draggable/marquee desktop icons.

### 0.26.0 (2026-12-28)

#### Added

- Web UI: offloaded framebuffer diffing, SIMD BGRA-to-RGBA conversion, and WebSocket broadcasts to a dedicated async sender thread (`frameSenderLoop`) with `TCP_NODELAY`; switched binary screen frames to `FRM\0` dirty-rectangle RGBA updates and opaque desynchronized Canvas2D (`{ alpha: false, desynchronized: true }`), removing guest-thread frame-push stalls and client-side per-pixel JS swizzle loops.
- Demo website and Web UI: added DOOM Shareware v1.9 (`docs/site/doom.c`, PureDOOM Win32 GDI + `waveOut`), enabled drag-and-drop for any file onto the desktop, updated vendored `win2kcss` to `v0.15.0` (wiring `.win2k-monitor`, `taskbar()` auto-hide/multi-row resize, `screenSaver()` Starfield/Marquee/3D Pipes, and refreshed 16px/32px icons), and added `oxlint`/`oxfmt`/`bun lint`/`bun fmt` checks alongside `biome` and `bun check`.
- Performance (execution engine, loader, Win32, GUI): added lazy Win32 DLL registration (`LazyRegistrar`) and `O(1)` `DllIndex` (-29.5% native startup RSS, 2.57x `PATH`-200 startup); eliminated `O(N^2)` MSVCRT scans (`strchr`/`strpbrk`/`strtod`), single-threaded Win32 TLS/error/`CRITICAL_SECTION` lock contention, and >57% of non-trap `io_bench` syscalls (`openDetailed`, `closeFileDetailed`, zero-alloc `getEnvValueInto`, Linux `O_CLOEXEC`); added `BatEnv` arena (-99.6% allocs), cached INI section index, lock-free unseeded RNG, packed x86 `OpcodeDesc` tables, `.dword` `LazyFlags` fast paths, strictly-W^X JIT `compileBatch` (-71.6% `mprotect`) with 8192-slot tables, 32 B WASM `BlockIndex` + `compileBorrowed` (-99.9% allocs), multi-rect WebUI dirty bands, lazy WebUI buffers, and partial PE icon I/O.
- Tooling & benchmarks: added `sortie.yaml` + `scripts/sortie-setup.sh` for reproducible Linux VM benchmarking, `tests/performance/profile_linux.ts` (`perf`/`bpftrace`/`strace`/`callgrind`), Linux support + 7 new hot-subsystem sweeps (20 total) in `tests/performance/{bench_e2e,bench_scaling,generate_charts}.ts`, and the Linux campaign report & offline dashboard (`docs/performance/linux-campaign-report.md`, `docs/performance/campaign-linux/`).
- FLTK UI: every control, menu, dialog and message box is drawn as in Windows 2000 (11px UI font, 3D edges, focus rectangles, etched disabled text, scroll bar and combo arrows), at any screen scale. New widgets: editable and simple combo boxes, calendar, hot key, link, scroll bar, column header with sorting and resizing, tree lines, and a right-click menu in text fields. Message boxes, the title bar and programs without an icon use the win2kcss icons.
- FLTK UI: child controls follow the program's placement, stacking, visibility, enabled state, colors, fonts (`WM_SETFONT`), focus and pictures, and owner-drawn controls draw themselves (`WM_DRAWITEM`). The web page keeps its own layout.
- FLTK UI: the Open and Save As dialogs of Windows 2000 over the program's drives (`C:` and `Z:`), with file types, places, list and details views, new folders, renaming, and the questions about missing and existing files. Page Setup takes margins in inches or millimeters.
- FLTK UI: toolbars and rebars, image lists, the system image list (`SHGetFileInfo`), working scroll bars and trackbars, up-down controls with a buddy, size grips, menu bars in dialogs, and dialogs over dialogs. Lists and trees hold up to 4096 rows with icons, sorting, item data, callbacks and virtual rows.
- GDI text in the font that is selected, with its metrics, weight, slant, underline and strikeout; `DrawTextEx`; MSIMG32 (`AlphaBlend`, `TransparentBlt`, `GradientFill`), also as `GdiAlphaBlend` and so on.
- Accelerator tables (`LoadAccelerators`, `TranslateAccelerator`), so the shortcuts of a menu work, and control characters for Ctrl with a letter.
- `WM_INITMENU` and `WM_INITMENUPOPUP` before a menu opens (FLTK menu bar, every context menu), `WM_NOTIFY` for list views, tree views, tabs and links, list view columns, mouse capture, and per-thread message queues.
- USER32 `DrawIcon`, `DrawIconEx`, `InvertRect`, `DrawFrameControl` (push buttons), `DrawFocusRect`, `DefDlgProc`, `MessageBoxEx`, `ScrollWindowEx`; edit control messages `EM_GETHANDLE`, `EM_SETHANDLE`, `EM_GETMODIFY`, `EM_SETMODIFY` and, in the fields of a dialog, `EM_SETSEL`, `EM_REPLACESEL`, `EM_SETREADONLY` and `EM_LIMITTEXT`; COMDLG32 `GetFileTitle`, `PrintDlgEx`, `FindTextW`, `ReplaceTextW`; SHELL32 `ShellAboutA`; the Unicode path functions of SHLWAPI; MSVCP60 `std::string`; the texts of 27 common errors in `FormatMessage`.
- FLTK UI: MDI frames and child windows, property sheets and wizards, Browse for Folder, the Run dialog, tool tips, the date picker and month calendar, `ComboBoxEx32`, "Link Window", list views as icons, small icons, list and details with multiple selection, and the guest's own cursors.
- The clipboard: text formats and those a program registers, delayed rendering, viewers. In the FLTK UI it exchanges text with the host's, which a guest can read within 5 seconds of user input.
- Subclassing of system controls, `WM_CTLCOLOR*`, `WM_GETDLGCODE`, `WH_MSGFILTER`, `TabbedTextOut`, `ToUnicode`, `GetKeyNameText`, `SendInput` and DDEML handles (no server ever answers).
- GDI regions and clipping, pens, pattern brushes, arcs and curves. CARDS draws all faces and backs.
- MSSWCH and MSACM32, so the On-Screen Keyboard and ClipBook of Windows 2000 start.
- The window station `WinSta0` and its desktop `Default`, `GetTokenInformation`, `CheckTokenMembership` and `GetNumberFormat`. `NtQuerySystemInformation` lists the idle process and the guest with its CPU time, so Task Manager shows processes and its graphs.

#### Fixed

- FLTK UI: File > Open and Save As no longer end the program where the host's GTK chooser crashes, and show the program's file types.
- Notepad of Windows 2000 opens, saves and searches files, asks before it drops changed text, changes its font, and no longer ends when Word Wrap is switched. Notepad2 edits text.
- FLTK UI: an edit control always shows the scroll bars of its style, wraps by it, and shows no part of a line at its end. It has the caret from the start, and the focus returns to the program after a dialog closes. No key stays down when it is released over a dialog.
- `DrawText` breaks, clips, aligns and shortens as documented, `DrawEdge` knows `BF_SOFT`, `BF_FLAT` and `BF_MONO` and draws only the sides it is asked for, and `ExtTextOut` honors its steps and clipping.
- A key pressed on a system control of the main window no longer ends the program (Sound Recorder).
- A control holds 64 KB of text instead of 512 bytes, so a long text in a dialog shows and reads back whole.
- `LVM_GETITEM` answers a program that leaves `iSubItem` unset: Select Scheme of Notepad2 opens with the current scheme selected.
- FLTK UI: a one-line edit control uses the UI font, and a date field shows `M/D/YYYY`.
- The IP address control has its four parts in the FLTK UI. What the user enters there or in a hot key control reaches the program, and the key of `HKM_SETHOTKEY` shows.
- A program whose child windows paint themselves no longer repaints them 60 times a second while it is idle.
- Dialog templates with a menu, a class name, numbered titles or several controls without an id; icons with 1 to 32 bits per pixel; tabs in menu texts, which now align the accelerators.
- A menu bar added or removed at run time resizes the client area, and a status bar docks to its parent.

### 0.25.0 (2026-12-27)

#### Added

- OS sandboxing (`--sandbox`, `ZINE_SANDBOX`, `--sandbox-ro <path>`, `--sandbox-rw <path>`, `--sandbox-net`): confines native runs with Linux Landlock LSM (ABI v1-v6+, degrading handled rights to the running kernel's ABI) or macOS Seatbelt (`sandbox_init` SBPL v1). Defaults to `drive_c/` read-write, target executable directory read-only, and guest TCP networking blocked (permitting the active Web UI bind port), failing closed on unsupported kernels or missing paths.
- Web UI and demo site: updated vendored `win2kcss` to `v0.14.0`, wired `.win2k-gauge`/`.win2k-graph` in Task Manager Performance, `.win2k-combo` in Run, `.win2k-splitter` in Win32 API Explorer, and `.win2k-calendar` on the taskbar clock; migrated owned web scripts (`docs/` and `src/gui/`) from plain JS to TypeScript compiled via `scripts/build_web.ts` (Bun 1.5), with `bun check` and Biome linting (`biome.json`).

### 0.24.0 (2026-12-27)

#### Added

- Linux `aarch64` host support (`zig build -Darch=aarch64 -Dos=linux` -> `zine.aarch64-linux`, static `linux-aarch64-static` release archive): runs 32-bit Windows PEs through the software x86 interpreter with `GuestMemory` and Linux syscalls (`src/platform/native.zig`).
- Intel macOS (`x86_64-macos`) native 32-bit compatibility mode: runs 32-bit guest code directly using LDT CS/DS/FS descriptors (`i386_set_ldt`), Mach VM low-4GB mappings (`src/patch_macos_lowmem.zig`, `__TEXT` at `0x70000000`), and the shared signal fault handler (`src/platform/fault_handler.zig`, `src/platform/signal_context.zig`), matching `x86_64-linux`. `--interpret` remains available.
- Demo website: added four Win32 demos next to Plasma (`Bad Apple!!` 30 FPS bit-RLE video + IMA-ADPCM audio player, `Tunnel` 3D warped texture wormhole, `Voxel Space` Comanche-style 3D terrain flyover, and `Fire & 3D` Doom inferno with lit 3D torus and polyhedra), each with `waveOut` audio and Win2K icons.
- Win32: added `iphlpapi.dll` (`GetIpAddrTable`, `GetTcpTable`), `wininet.dll` (`InternetOpenA`/`W`, `InternetOpenUrlA`/`W`, `InternetReadFile`, `HttpQueryInfoA`/`W`, `InternetSetOptionA`/`W`, `InternetCloseHandle`), and `advapi32.dll` `Crypt*` hash stubs.
- Interpreter: added a two-tier x86 software execution engine across all hosts: a portable basic-block threaded bytecode engine (`src/x86/block_cache.zig`, `src/x86/block_cache/`) with flag-liveness elimination, accumulator forwarding, unrolled zero-BTB-mispredict self-loops, native SSE/SSE2 and fast-path x87 FP, bulk `REP`/SSE2 ops, direct block chaining, return-stack caching, and an exact 4 KiB-page SMC bitmap across 4 GiB (with WebAssembly 2.0 `simd128`/`bulk_memory`/`sign_ext`/`nontrapping_fptoint`); a W^X native `x86_64` (Linux/macOS) dynamic binary translator (`src/x86/native_jit.zig`, `src/x86/native_jit/`) with pinned GPR/XMM0-7, `FXSAVE`/`FXRSTOR` hardware 80-bit x87/SSE2 FP, two-bit flag liveness, non-serializing `LAHF`/`SETO`/`SAHF` flag guards, in-place `rel32` patching, inline `RET` hash dispatch, and an exact 4 KiB-page SMC table; and a W^X native `aarch64` (Linux/macOS `MAP_JIT`) dynamic binary translator (`src/x86/aarch64_jit.zig`, `src/x86/aarch64_jit/`) over `GuestMemory` with pinned W0-W7/V0-V7 registers, hardware NEON/FP, and exact 4 KiB-page SMC guards.

#### Fixed

- Win32: made `kernel32.dll::SignalObjectAndWait` hold the target event/semaphore lock across mutex release and marked parked manual-reset waiters satisfied on `SetEvent` before unlocking, eliminating lost-wakeup deadlocks on condition-variable barriers; routed `CreateThread` worker threads through the interpreter on native `x86`/`x86_64` when `--interpret` is active.
- Fixed WASM32 SEH exception dispatch: `teb.setupFS` no longer writes a host pointer to `teb_layout.thread_teb` when using guest memory, so `RaiseException` reads `FS:[0]` from the guest TEB and dispatches to guest `try`/`except` handlers.
- Win32: exported `kernel32.dll::GetLongPathNameA` and allowed 1-byte alignment on `user32.dll` rectangle utilities (`IntersectRect`, `UnionRect`, `SubtractRect`, `InflateRect`, `OffsetRect`, `CopyRect`, `EqualRect`, `SetRectEmpty`, `IsRectEmpty`, `PtInRect`) for packed Delphi records.

### 0.23.0 (2026-12-26)

#### Added

- Demo website: enabled Game Boy APU audio in `gbemu.exe` via `waveOut`, added a Win2K tray volume flyout with slider and mute control, and added the Holiday Island launcher (`HolidayIslandLauncher.exe`) under Programs -> Demos.
- Win32: added `AddFontMemResourceEx`/`RemoveFontMemResourceEx`, `GetDCOrgEx`, `GetBrushOrgEx`, `SetWindowOrgEx`/`GetWindowOrgEx`/`OffsetWindowOrgEx`, `GetViewportOrgEx`/`OffsetViewportOrgEx`, `GlobalFindAtomA`/`W`, `GetStringTypeExA`, `EnumCalendarInfoA`, `mciSendCommandA`/`mciGetErrorStringA`, `midiOutSetVolume`, and `CreateIcon`/`CreateIconIndirect`/`CreateIconFromResourceEx` stubs.
- Win32: added default Windows environment variables (`APPDATA`, `LOCALAPPDATA`, `USERPROFILE`, `HOMEDRIVE`, `HOMEPATH`, `SystemRoot`, `WINDIR`, `TEMP`, `TMP`) when unset on Linux, macOS, or WASI.
- Updated `win2kcss` to `v0.2.0` for both the embedded web UI and the demo website.

#### Fixed

- Win32: fixed Delphi VCL and multi-form apps (`HolidayIslandLauncher.exe`, `HOLIDAY32HD.EXE`): re-read `WNDPROC` after `WM_NCCREATE`, deliver synchronous `WM_SIZE` in `SetWindowPos`, paint visible child windows after the parent with DC viewport/window origins, give secondary top-level forms distinct handles with mouse hit-testing, provide a 1x1 stock bitmap on new DCs so `SelectObject` returns non-NULL, resolve imports without a `.dll` suffix (such as `WAVEMIX`), and return module guest addresses from `FindResource`/`SizeofResource` and `VirtualQuery` on WASM32.
- Fixed `--trace-api` null-pointer panic in `traceStub` on WASM32.
- Demo website: fixed Start menu banner/icon offsets, maximized window overflow on mobile viewports, and updated the Welcome version badge.

### 0.22.0 (2026-12-25)

#### Added

- The website is a Win2K desktop: windows move, resize and minimize, and several
  programs run at once. The API explorer, diagrams, source editor and command
  prompt are windows. Old links open the matching one.
- The web UI has a Start menu with a Programs submenu, and About, Shut Down and
  connection status dialogs.
- Zine has a new logo, icons and wallpaper. They replace the four-pane flag on the
  Start button.
- The FLTK window draws menus, buttons, tabs, lists, trackbars and message boxes in
  the Win2K style.
- The website and web UI share the Win2K theme from `win2kcss` v0.1.0, pinned as a
  Zig dependency and recorded in the CycloneDX SBOM.

#### Fixed

- The web UI hides the menu bar of a program without a menu, wraps long icon labels
  to two lines, and opens right-click menus at the pointer.
- The social preview image no longer draws window buttons over the name.
- The help text says that `--trace-insn` and `ZINE_TRACE_INSN` also trace API calls.

### 0.21.0 (2026-12-25)

Documentation and source comments are shorter. Programs run as they did in 0.20.0.

### 0.20.0 (2026-12-24)

#### Breaking changes

- `zine update` and `zine upgrade` are commands now. A program with such a name
  runs as `zine -- update` or `zine ./update`.

#### Added

- `zine update` (alias `upgrade`) installs the latest release over the running
  executable after checking it against `SHA256SUMS`, and keeps the old one as
  `<path>.prev`. `--check` only reports the latest release.
- The browser demo is a desktop with an icon per program. New are Minesweeper,
  Plasma, Libbet, SQLite, and the Tiny C Compiler with an editor that compiles
  and runs C in the page. Your own programs, also from a `.zip`, get icons too.
- MSVCRT `_strlwr` and `_fdopen`, and `_dup` on WASM.
- `DrawText` breaks lines and honors `DT_CENTER`, `DT_RIGHT`, `DT_VCENTER`,
  `DT_BOTTOM` and `DT_SINGLELINE`.

#### Fixed

- In the WASM and macOS builds, the DLLs a program links to get their
  `DllMain(DLL_PROCESS_ATTACH)` before the program starts, so their C runtime
  and static constructors are set up.
- `LoadLibrary` of a DLL with static constructors no longer crashes in those
  builds.
- A main window created at `CW_USEDEFAULT` no longer crashes zine.
- The browser demo swapped red and blue.

### 0.19.0 (2026-12-24)

No behavior changes since 0.18.0, which was never tagged or published. This
release ships the 0.18.0 changes below.

### 0.18.0 (2026-12-24)

#### Breaking changes

- `ExitThread` ends the calling thread, the main thread too: the process then
  runs until its last thread ends. A program that relied on the old behavior has
  to call `ExitProcess`.
- Many functions that do nothing now fail with the documented code instead of
  reporting success, among them mixer, aux, wave-in, MCI and joystick calls,
  unsupported display depths and `QueryInterface` for interfaces zine does not
  have. A program that stops there needs a fallback for the missing device.
- Inserting at a taken index moves the items there down, as on Windows, instead
  of replacing one: list and combo boxes, list views and their columns, tabs,
  headers and menus. `AppendMenu` always adds an item, and `InsertMenu` without
  `MF_BYPOSITION` reads its position as a command id. A program that ran its setup
  twice has to clear the control first, or use the message that sets an item.

#### Security fixes

- JIT-compiled code checks guest memory accesses as the interpreter does: a
  guest could reach zine's own memory or write to a read-only section.
- Calls that wrote past the guest's buffer no longer do:
  `IDirect3DDevice7::GetCaps` and `GetViewport`, `CryptAcquireContext`,
  `SHGetFileInfoA` and the find dialog.

#### Added

- KERNEL32: `PulseEvent`, `SuspendThread` and `ResumeThread` counts,
  `CREATE_SUSPENDED`; SHELL32: `CommandLineToArgvW`.
- MSVCRT: the whole `scanf` family, `%a`, `%n` and `%Z`, the 64-bit integer
  conversions, the maths functions with MSVC's `_CI*` intrinsics, the `__p_*`
  accessors, `_local_unwind2` and `_global_unwind2`.
- USER32: `WH_KEYBOARD`, `WH_GETMESSAGE` and `WH_CBT` hooks, window enumeration,
  `InsertMenuItemW`, `TrackPopupMenuEx`, indirect dialog templates and templates
  found by name.
- GDI32: drawable DIB sections, `GetDIBits`, `SetDIBits`, `CreateDIBitmap`, RLE
  and OS/2 DIBs, and every raster operation.
- DirectX: 256-color modes, surfaces and palettes; surface rectangles, color
  keys, scaling, mirroring and `GetDC`; Direct3D 3 and 7 vertex buffers.
  DirectSound mixes, loops and duplicates buffers.
- WINMM: `waveOut` plays at its own speed and tells the program when a block ends,
  by callback, event, window or thread message; `waveOutPause`, `waveOutRestart`,
  `waveOutBreakLoop`, `waveOutGetPosition`; `PlaySound` and `sndPlaySound` play
  WAV files, resources and images; multimedia timers fire under WASI.

#### Fixed

- Text typed in a dialog reaches the program, with `EN_CHANGE`.
- `_spawnvp` looks for its program beside the running one and in `PATH`, sets
  `errno`, and returns at once in the modes that do not wait.
- `PageSetupDlg` starts with the margins the program gives.
- macOS: calls on sockets fail with an error instead of ending the process,
  `FindFirstFile` returns a file's name as it is on disk, and `_close` reports a
  bad descriptor.
- Threads: programs with several threads no longer crash at random on x86_64,
  with `--fltk` included; threads get a TEB of their own; an abandoned mutex is
  reported; `Sleep` lasts the full interval under WASI.
- Exceptions: every guest exception reaches its handler, `__finally` blocks and
  C++ destructors run, catch blocks match types and can rethrow. Under the
  interpreter, division errors, breakpoints and illegal instructions do too.
- `CreateProcess` passes on the command line, environment, current directory,
  standard handles and inherited handles. A WASM child gets its own streams, TEB
  and resources, and its exit no longer ends the run.
- `FindFirstFile` patterns, `SearchPath`, INI calls, 64-bit file positions, and
  the last error of file and path calls follow Windows.
- `printf` and `sprintf` no longer cut their output at 4095 characters.
- x86_64 and `--interpret`: C runtime functions take and return `double` and
  64-bit values; `_chkstk`, `_EH_prolog`, `_setjmp3` and `longjmp` work.
- Interpreter: the x87 runs in 80-bit precision with rounding and precision
  control; INC and DEC keep CF; shift, rotate, BCD, string, MMX and SSE results
  match the CPU; the 67 prefix, LES, LDS, LAR, LSL and BOUND work.
- 32-bit x86 builds computed wrong `floor`, `ceil`, `round`, `sin`, `cos`, `tan`
  and `exp2` results.
- `--jit`: multiply, divide, carry, shift, rotate, string and 16-bit translations
  match the CPU, and `zine-host` starts under current Wasmer.
- Stubs in many DLLs remove the right number of argument bytes, wrong ordinals
  are corrected, and imports by ordinal from a DLL on disk resolve.
- Windows and messages: `MsgWaitForMultipleObjects`, `SetTimer` procedures, list
  and combo box errors, menu item info, wide text functions, `WM_NCDESTROY`,
  `IsWindow` and the complete `CREATESTRUCT` follow Windows.
- Dialogs: controls are windows that the guest can find and enumerate, and a
  nested dialog no longer closes the outer one. Menu states and status bar parts
  show on screen, also after a reload.
- FLTK: the window no longer deadlocks at startup; menus appear, controls can be
  clicked, and dialogs stay open until the program closes them.
- `--no-gui` no longer crashes for programs with a menu or a dialog.
- Web UI: frames reach the canvas again; Enter presses the focused dialog button
  instead of the default one; submenus open; radio groups are independent; a
  dialog comes back after the message box it opened; a new client gets the
  current frame and no longer resets the others.
- GDI text is no longer mirrored, DIB colors no longer have red and blue swapped,
  and `LineTo` leaves out the last pixel.
- DirectDraw programs no longer run out of surfaces, `WaitForVerticalBlank`
  waits, and DirectX and multimedia timer callbacks no longer crash on x86_64.
- Winsock `select` no longer waits its timeout twice when no socket becomes
  ready; sockets report addresses and Winsock error codes.
- Registry strings convert between the A and W calls, and the built-in `rc.exe`
  keeps control styles, icon ids and nested popups.

#### Performance

- Startup reads the module search paths once per import table instead of once
  per imported DLL: a guest importing ten built-in DLLs starts with a `PATH` of
  sixteen directories in about a quarter of the instructions.
- Waits on events, mutexes, semaphores, critical sections, threads, processes,
  timers, messages and dialogs block instead of using a core or waking every
  millisecond.
- Stretched 8 and 16 bpp blits are 2 to 4 times faster, and a guest that changes
  the palette after `Flip` runs at 60 instead of 30 frames per second.
- The browser demo no longer spins a core when the page is not cross-origin
  isolated, and stops audio and hidden-tab frame work when idle.

### 0.17.1 (2026-12-22)

#### Fixed

- Deferred `@import("toml")` in `src/win32/advapi32/registry_config.zig` behind
  an `init()`-registered loader callback so standalone external-stub DLL builds
  (`zig build -Ddll=all`) compile without a `toml` module dependency.
- Removed the stale `tests/requirements.txt` copy from the `reproducible` gate
  step in `tests/check.sh`.
- Kept the cached POSIX CWD in `src/path_utils.zig` coherent with direct writes
  to `current_directory` and `current_directory_len`, fixing `_mktemp` relative
  path resolution after direct CWD resets.

### 0.17.0 (2026-12-22)

#### Added

- Four-wave performance optimization campaign across the x86 interpreter,
  startup/RSS footprint (-97.8% native RSS, -80.5% wasm32 RSS), GDI/D3D7/display
  rendering, Unicode/text helpers, batch environment expansion (`O(N^2)` to
  `O(N)`), streaming PE dialog/menu/icon parsers, JIT compiler buffers, and
  Win32 filesystem/registry/resource paths, with Bun TypeScript benchmark
  harnesses, offline interactive charts, flamegraphs, and campaign report
  (`docs/performance/campaign-report.md`).
- Native FLTK GUI backend (`-Dfltk`) now targets FLTK 1.4 (1.4.5, dropping
  FLTK 1.3) and supports 32-bit Linux (`-Darch=x86`) and macOS (`aarch64` and
  `x86_64`, running the Cocoa event loop on the main thread and the guest
  interpreter on a worker thread).
- Updated vendored VanJS (`src/gui/van.min.js`) to 1.6.2.
- Replaced all Python gate, benchmark, and WebSocket test scripts with
  TypeScript using Bun built-ins, dropping Python, `uv`, `PyYAML`, and
  `websocket-client` from the repository and CI.
- Opt-in `-Dbrowser_ui=true` WASM build flag (`src/gui/browser_ui.zig`) adding
  seven `zine_ui` host imports for browser `<canvas>` framebuffer presentation,
  window titles, PCM audio streaming, keyboard/mouse input polling, and
  `Atomics.wait` sleep while leaving plain WASI builds unchanged.
- Interactive Win2K browser WASM sandbox on the GitHub Pages site (`docs/`)
  with a live Win32 GDI Peanut-GB emulator (`docs/site/gbemu.c`), open-source
  Game Boy presets (`2048.gb` and `tobu.gb`), on-screen controls, and local
  virtual `C:\` file loading.

#### Fixed

- Fixed `USER32` `postMessageTo` and `TranslateMessage` (`src/win32/user32/message.zig`)
  to bit-preserve signed `lParam` values (such as `WM_KEYUP` with transition bit
  31 set) instead of panicking on `@intCast` to `u32`/`isize`.
- Translated guest `lpBits` and `lpbmi` pointers in `GDI32` `SetDIBitsToDevice`
  and `StretchDIBits` (`src/win32/gdi32/drawing.zig`) using typed host pointers
  so GDI bitmap blits work under `GuestMemory` on WASM and macOS.

### 0.16.0 (2026-12-22)

#### Fixed

- Cleaned up `tests/` by removing orphaned Game Boy ROM fixtures, fixing a
  `pipefail` shellcheck warning in `tests/benchmark.sh`, expanding `NO_COLOR`
  and `ZINE_SEED` checks in `tests/test_cli.sh`, and adding `tests/README.md`.

### 0.15.0 (2026-12-22)

#### Added

- Native macOS (`aarch64` and `x86_64`) host support via `src/platform/macos.zig`
  and the `GuestMemory` x86 software interpreter (`runner.GuestImage`), with
  standalone `libSystem`-only macOS release packages in GitHub Actions.
- Win32 DLL API coverage index in `docs/API_COVERAGE.md` and per-DLL function
  tables under `docs/dlls/` covering all 37 embedded DLL modules.
- Switched JS/TS tooling (`check_web` syntax checking and WASM WASI test runner)
  from Node.js to Bun 1.5.x (`Bun.Transpiler` and built-in `node:wasi`, pinned
  in `.bun-version`).

### 0.14.0 (2026-12-22)

#### Performance

- ASCII filenames keep the same lowercase keys without Unicode normalization, speeding Linux DLL searches
  and other case-insensitive lookups. [Measurements](docs/performance/ascii-folding.md)
- Linux DLL searches skip a second scan when case-insensitive fallback finds
  the original directory, reducing startup I/O and CPU work.
  [Measurements](docs/performance/loader-startup.md)

#### Added

- GitHub Releases include static Linux x86 and x86_64 builds with SHA-256
  checksums, including for v0.13.0.

#### Fixed

- Built-in DLL handles retain stable export tables as DLLs register, fixing a
  `GetProcAddress` panic at MSVC 6 `CL.EXE` compile startup.
- MSVCRT aligns the wide command line on x86_64 and WASM. On x86_64, logging
  and Win32 stubs read the Linux thread ID without accessing host TLS while
  FS points to the guest thread.
- MSVCRT `_atoldbl` writes the 10-byte float MSVC 6 expects, fixing spurious
  C2177 errors on literals such as `1.0e30f`.
- MSVC 6 `LINK.EXE` can use `strncpy` on overlapping strings without a host
  panic during compile and link.

### 0.13.0 (2026-12-12)

#### Security fixes

- A PE with `SizeOfImage` zero now fails loading with `InvalidPELayout`
  instead of panicking the host while sizing the mapping.

#### Performance
- The web UI's render-blocking stylesheet no longer carries the guest-control rules (form controls, listbox/listview/treeview, tabs, header, status bar, progress, up-down, trackbar): they style controls the guest creates after connecting, so they moved to a deferred `controls.css` (about 1.0 KiB less gzip before first paint, win2k.css measured 5445 bytes gzip against 6492) that `app.js` appends on the first `custom_dialog`/`show_controls`/`add_control` message and waits for before building, so no control paints unstyled; a failed sheet never blocks the guest. The base button/edit rules stayed critical for message boxes and common dialogs; `controls.css` is digested, precompressed and cached immutable like `dialogs.css`.
- The web UI document no longer preloads `dialogs.css`: a preload fetched the common-dialog stylesheet (up to its 2 KiB gzip budget) on every first visit whether or not a guest ever opened a dialog, contradicting the note that such a visit paid no transfer for it. It now waits with `dialogs.js` on first dialog use exactly as `app.js` already appends it, so a visit that never opens a common dialog transfers nothing for it and the visit that does still finds it fetched or in flight.
- Native guest heaps (`raw_alloc`/`HeapAlloc`) now pop and push their per-size-class free stacks in O(1) instead of scanning the pooled table on every allocation, `GetProcAddress`'s result cache is hash-keyed instead of a linear scan to its cap, startup import resolution walks each loaded module once instead of re-resolving its predecessors per load, and the 32bpp framebuffer present is one bulk copy plus a strided alpha pass instead of a per-pixel loop.
- The web UI's common-dialog builders (file, font, print, page setup, find, color) now load as a separate digested script on first use instead of with the shell script, so a first visit transfers about 7.5 KiB less gzip before the UI is interactive (shell app.js now 18855 bytes gzip; the 7564-byte dialog chunk transfers only on first dialog use); the dialog chunk is gzip-precompressed, content-digested and cached immutable like the other scripts, and a message arriving while it loads is queued and shown when it lands, with a failed load reported in the status line instead of a missing dialog.
- 64/128-bit guest accesses (`read64`/`write64`/`read128`/`write128`, the SSE load/store path) now pay one translate, one bounds check and one native load instead of decomposing into per-dword accesses (four translates and four protection scans per 128-bit access), and a range straddling the buffer end or a protected section is refused whole instead of reading or storing a torn half.

#### Fixed
- The web UI's Desktop listing no longer reads `drive_c/Desktop` after closing it: debug builds aborted on the closed descriptor, and other builds failed the listing or, when another thread had reused the descriptor number, listed that descriptor's directory instead.
- `--profile` prints its report again: the profiler's one-shot guard discarded the report on every call (`enabled.swap(false)` returns the previous `true`, which the guard treated as already-dumped), and a report taken in a debug build now warns in the report itself not to quote its rates. The startup line now names the JIT mode that actually ran (`jit-host` for executed blocks, `jit-validate` for compile-only, on both the native and WASI builds), and the MSVC suite's `--zine-host` mode builds the wasm binary with `-Djit_host=true`, so it no longer measures the interpreter under a JIT label.
- The web UI no longer leaves three first-visit dead ends without a next step: the window title bar now falls back to "Zine" until the guest's first title arrives (the taskbar button and the FLTK window already did, leaving a blank navy bar beside a named button); an empty Desktop carries the same "add .exe, .com, .bat or .cmd files to drive_c/Desktop/ on the host, then reload" guidance the Start menu shows when it has no programs, instead of blank blue with the only hint hidden inside Start; and the tray volume popup aligns to the tray's right edge instead of 20px past it, where it clipped off-screen on narrow viewports. The common file dialog's "Look in" field also carries the full folder path as a tooltip beside the last-segment label it shows.
- The native (FLTK) window no longer forwards keystrokes aimed at a focused guest control to the guest: Tab and the arrows on a spinbutton, listbox, button or the menu bar now move focus and operate the control, as the web UI's host-chrome guard already did, instead of vanishing into the window with focus trapped there (WCAG 2.1.1, 2.4.3); the web canvas label also keeps both its halves (guest title and display size) whichever setter ran last, desktop icons speak their selection as `aria-selected` instead of a toggle press the two-step click never undoes, and the FLTK canvas name follows the guest title (WCAG 4.1.2).
- The web UI's guest combo (`select.win2k-combo`) now wears the era arrow well like the file dialog's select beside it, instead of the browser's stock arrow; the file selector button and the guest trackbar thumbs likewise declare `border-radius: 0` like the volume slider already did. The Start menu and file-dialog pending states say what is being read ("Reading the Desktop…", "Reading this folder…") instead of the generic "Please wait…".
- The web UI's remaining browser-default corners are squared into the era bevel model and its last bare-hex paints are tokenized: native text/date inputs, the editor well, both selects, and the WebKit slider thumbs (volume and guest trackbar) now declare `border-radius: 0` like the color swatch and combo well already did, instead of keeping the browser's rounded corner and knob; the common-dialog Places Bar gradient stops and the Start flag's four panes (inline in the taskbar, mirrored in `start.svg`) now read named tokens (`--sys-place-bar*`, `--zine-flag-*`) beside the caption and dk-shadow tokens they sat next to as literals. No colour or geometry changes.
- Web guest controls sent right behind the deferred `controls.css` build (`show_controls`/`custom_dialog`) no longer drop their fills: listbox and tab items, control text/color/checked updates and progress/slider/spinbutton values now queue behind the build in message order (with a synchronous fast path once the sheet is in), so a tab strip or list no longer opens empty and unusable by keyboard or screen reader (WCAG 2.1.1, 4.1.2); a plain pushbutton and static captions also drop the Win32 `&` accelerator marker on first render like the update path already did, instead of speaking and showing a stray marker.
- Documentation counts and stack/signal descriptions now match the tree: the embedded stub total is 37 (36 on native, plus `mspdb60` on WASM) with 36 standalone DLL sources (all but `mpr`), the fuzz suite lists its 29 targets including INI writing and registry lookup, the interpreter stack is PE-header-sized (64 KB–16 MB) rather than a fixed 1 MB, and the native signal handler covers SIGSEGV, SIGFPE, and SIGILL.
- SSE `MINPS`/`MAXPS` (and PD twins) now return the second operand when either lane is NaN, as hardware does, instead of erasing the NaN via Zig's `@min`/`@max`; x87 `FLD`/`FSTP` m80 now decode/encode real 80-bit extended precision (explicit integer bit, biased exponent) instead of reinterpreting the bytes as f64, so `1.0L` no longer reads back as `-0.0`; MSVCRT `sscanf` now implements `%f`/`%e`/`%g`/`%a` (float and, with `l`, double targets) sharing `atof`'s longest-prefix scan, instead of reporting the conversion unhandled and returning no match.
- MSVCRT `_open`/`_sopen` and `fopen` now honor their exclusive-create guards (`_O_EXCL`, mode `x`) instead of dropping them: a retry or replayed setup step that already created its file fails with `EEXIST`/null and leaves the first file's bytes intact instead of truncating and reopening them, and a failed `_open` now reports `EEXIST`/`ENOENT` instead of `-1` beside `errno` 0. `SHCreateDirectoryExW` is implemented as the idempotent mkdir-with-parents the shell API promises (already-existing, in any case spelling, is success) instead of a generic stub returning failure, so installer-style setup converges on rerun. MSVCRT `_mktemp` now reserves its filled name with exclusive create like `tempnam`: its counter resets every process, so a rerun previously handed back a name an earlier run left on disk for the guest to open and truncate; it now advances to a free name instead.
- The gate's static-analysis config no longer claims checks that never ran: `.shellcheckrc` enabled `avoid-negated-conditions`, which the pinned shellcheck 0.9.0 does not contain (`shellcheck --list-optional` lists only nine optional checks), so it was silently ignored like the four phantom enables already removed there; it is dropped and named with them. The FLTK bridge flags also carried `-Wdate-time` twice and now carry it once at its named reproducibility guard. `check_c` likewise no longer skips `src/gui/fltk_bridge.h` silently when it is missing: it fails by name, the way its empty-list cases already did, instead of passing while the header's C face went unanalyzed.
- KERNEL32 `WritePrivateProfileSectionA/W` now write the section instead of returning failure from a no-op stub: each `key=value` pair upserts by (section, key) under the profile lock and the file rewrites at most once only when its bytes change, so a guest retrying a setup/config write after an ambiguous failure converges on the same INI bytes instead of never landing (or, in a naive append, stacking duplicate lines); a null buffer deletes the section and re-deleting is a no-op. The single-key writer now holds the same lock across its whole read-modify-write, so two guest threads writing different keys to one file no longer lose one update to a stale-view rewrite.
- The CPU benchmark no longer accepts rates that measured no work, and two of its printed rates now count the work they claim (`tests/benchmark.sh`, `tests/cpubench_int.c`, `tests/cpubench_win32.c`): a run printing `0` on any rate was refused only when an A/A pair happened to run, so the default single-sample host path printed a success banner over four zeros — any zero rate is now refused in `run_once()` as inconclusive. The host memory test counted two ops per iteration while its `MB/s` formula already charged both the fill and the copy, doubling its printed bandwidth, and the Win32 string test counted four ops per iteration for three string operations (its `strcmp` has no counterpart in the PE), overstating host-vs-guest string rates by a third; a failed host allocation likewise divided by the previous test's elapsed instead of refusing. Leading-zero budgets and rates (`08`) are read decimal rather than tripping the octal rule, and binaries are re-fingerprinted after the rounds so a path replaced mid-run cannot pool two binaries' rates into one median.
- The FLTK wells that still read as stock FLTK now wear the same sunken white ground and navy selection as the web theme's controls: guest lists, trees, combos and spinners, the font dialog's face list and sunken preview well (was an engraved frame), the color chooser's ground, the native editor's well, the menu bar and context menus at the era 11px menu face, tab strips and panels on the face grey, and the trackbar's sunk track. The chooser's private mode list keeps the global palette; check and radio glyphs keep FLTK's own boxes, as before.
- The CPU benchmark's A/A noise floor now actually compares (`tests/benchmark.sh`): `aa_within()` concatenated both runs' rates into one awk stream, where the `NR == FNR` first-file idiom kept every record in the first-file branch, so identical runs and runs spread 1000x both read back as "agree within 2x" and a `0` rate (a run that did no counted work) compared as agreement too; the comparison now runs per rate with a zero rate refused as inconclusive, and the `check_bench` gate step proves all three verdicts (agreeing pair accepted, 1000x-spread pair inconclusive, zero-rate pair inconclusive). Both guest benches (`tests/cpubench_int.c`, `tests/cpubench_win32.c`) also no longer fold their dead-code sink into the counted ops: the sink adds up to 255 phantom ops, invisible at native speed but over 10% of the 100 ms interpreter PE's sieve count, so its printed iterations/sec now counts real iterations only.
- The CPU benchmark's rank tag, mid-run fingerprint and python-less median now decide what they name (`tests/benchmark.sh`, `tests/cpubench_win32.c`): the rank was matched as a substring, so a foreign tag with this run's rank as a prefix (`benchgate-extra` for rank `benchgate`) passed with A/A agreement over its rates -- the tag must now be the whole token; binaries were re-fingerprinted only when ROUNDS>1, so a path replaced during its single (default, A/A-path) run kept the header hash of the bytes it started as over rates from other bytes -- that check now runs every round count; and an even-round median without python3 printed the lower middle value flagged inexact on the `[median of N rounds]` line, where it read as the median -- it is now the exact `(a+b)/2`. The Win32 guest's Kops/s print also divided twice (up to 999 Kops/s dropped beside the true rate on the short-budget interpreter PE); it now divides the true per-second count once, like the host bench. The `check_bench` gate step proves all four verdicts against planted binaries.
- The CPU benchmark no longer banks a rate it did not read, prints a pass over a run that measured nothing, or hides a hashless fingerprint (`tests/benchmark.sh`): the rate on each result line is now read strictly as the one integer token immediately before the unit, so a forged `999 -50 Kops/s <rank>` line — which the old any-integer-field scan accepted on the 999 beside the negative printed rate, A/A agreement included — is refused by name; every reader (validation, rounds median, A/A) shares that anchored extraction. A run where all eight modes SKIPPED (no compiler, no zine, no guest PE) is refused with exit 1 instead of the success banner, since it measured nothing. And the run header's "fingerprints decide nothing" warning is read off the printed `NOHASH/` prefix: the flag it consulted was set inside a `$(...)` subshell and never reached the header, so size-only fingerprints silently looked like proof the bytes matched. The `check_bench` gate step proves the forged-rate and all-skipped verdicts against planted binaries.
- The CPU benchmark no longer calls two builds one, runs an all-zero budget, or drops a pooled round silently (`tests/benchmark.sh`, `tests/cpubench_int.c`, `tests/cpubench_win32.c`): binaries are re-fingerprinted after the rounds at every round count (the check ran only when `ZINE_BENCH_ROUNDS` exceeded 1) and across each A/A pair, so a supplied binary replaced between the two runs is refused as inconclusive instead of printing A/A agreement over two builds; a path missing at header time is fingerprinted `MISSING` rather than omitted, so deleting it cannot empty both fingerprints into a match; a round whose anchored extraction does not find the four rates `run_once()` accepted fails the mode instead of vanishing from the median; an all-zero leading-zero budget (`00`) is refused by name instead of normalising to 0 ms against a 0 ms wall floor; and an early refusal now keeps its exit status instead of the cleanup trap dying on an unbound wasm path and replacing it. Both guest benches' sieves fold one byte per iteration into their sink, so -O2 cannot collapse every run but the last. The `check_bench` gate step proves the self-swapping, `00`-budget and extra-line verdicts against planted binaries.
- The CPU benchmark no longer measures guest modes through inherited tracing, and the fuzz gate no longer reads its seconds budget as octal (`tests/benchmark.sh`, `tests/check.sh`): an exported `ZINE_TRACE`/`ZINE_TRACE_INSN`/`ZINE_PROFILE` reached every guest mode (and a spawned child inherits them), so guest rates ran with tracing or profiling inside the timed loops while host modes ran untraced, yet the run still printed `Benchmark complete.` -- such variables now refuse the run by name before any build, presence alone counting (an empty value is on in `config.zig` too), as the virtual-clock pair already did. `ZINE_FUZZ_SECONDS=08` likewise died on an unnamed octal arithmetic error and `010` read as 8 while the raw token reached `-Dfuzz-seconds=` verbatim; it is now decimal-normalised (`10#`) before the zero check and only the normalised value reaches zig. The `check_bench` gate step proves the traced-run refusal against a planted binary.
- The CPU benchmark no longer passes an all-zero host budget, times the host side in a different unit than the guest, or lets a sieve iteration die (`tests/benchmark.sh`, `tests/cpubench_int.c`, `tests/cpubench_win32.c`, `tests/check.sh`): `ZINE_BENCH_DURATION_MS=000` matched only the single-token `0` the dedicated case refused, so it normalised to a zero wall floor over zero guest work and the A/A pair agreed over rates measured from nothing with exit 0 — the host budget now goes through the same `positive_int()` as every other knob, which also caps knob tokens at nine digits so an overflowing budget cannot normalise into a small positive one beside a guest parse of the raw token. The host bench timed with CPU `clock()` while the Win32 guest times with wall-clock `GetTickCount64`, so under load the host loop ran past its budget in wall seconds it never charged and read high against every guest mode; it now times with monotonic wall time (`clock_gettime(CLOCK_MONOTONIC)`), the host twin of the guest clock. Both sieves were the one bench whose identical iterations had no per-iteration sink — a compiler may prove all but the last iteration dead — so each iteration now folds one byte of its result into a masked accumulator, like the memory and string tests. Wine, wasmtime and wasmer binaries are fingerprinted beside the PE they ran, so a runner upgrade between sessions no longer reads as a zine change, and every run now names its fixed, non-interleaved mode order. The `check_bench` gate step proves the all-zero-budget verdict against a planted binary.
- Shipped (non-debug) C++ bridge and `zine-host` compiles now map checkout and toolchain paths out of the bytes they emit (`-ffile-prefix-map`/`-fdebug-prefix-map`/`-fmacro-prefix-map` for both the physical checkout and a symlinked `$PWD` spelling, plus the toolchain lib dir), and the bridge names `-Wdate-time` explicitly so a `__DATE__`/`__TIME__` use fails in the shipped build and the warning-free check alike; the gate preflight now also names `dpkg-query` as a required tool instead of silently taking the version fallback when it is missing. The `zine-host` link's compile-only flags (`-fstack-protector-strong`, `_FORTIFY_SOURCE=2`, the prefix maps, `-Wdate-time`) were inert at a link step that only consumes a finished object — clang warns them unused there — so the canaries and fortify macro now attach to the Zig object where the code is generated, the link keeps only what acts at link time (PIE, full RELRO/BIND_NOW, non-exec stack, asserted by the `hardening` gate step whenever `zine-host` was built), and the gate derives its `BUILD_PATH_PREFIX_MAP` after moving to the checkout root so a subdirectory invocation maps the checkout rather than the caller's directory.
- Guest-controlled texture, buffer, bitmap, PE and icon sizes are now bounded before the host allocation they size: D3D8 creation refuses dimensions past the advertised 2048 texture caps and vertex/index buffers past 64 MiB (their backing store allocates lazily on Lock), the PE loader refuses files past a 512 MiB loader cap before reading them whole, GDI owned bitmaps share a 256 MiB aggregate cap on top of the per-bitmap cap, and the icon parser refuses RT_ICON payloads past the same 64 KiB the FLTK backend already enforced before allocating their base64 form. `WritePrivateProfileString` now rewrites INI files atomically (sibling temp file, checked close, rename) instead of truncating the destination first, so a failed write no longer leaves a torn profile behind.
- A timer expiry now delivers one `WM_TIMER` instead of two when the message pump and the timer dispatcher thread race for it: both producers claim the elapsed period under one lock (peek with `PM_NOREMOVE` claims nothing), so a guest is no longer double-fired for a single period.
- WASM-spawned child PEs and the native interpreter now size their buffer and stack from the PE header with the same overflow-checked arithmetic as the main WASM image (a child spawned with a multi-GB `SizeOfImage` previously truncated and wrapped its combined-buffer size, and the native interpreter had a fixed 1 MB stack regardless of `SizeOfStackReserve`); the guest thunk code area is now derived from the thunk table size (`THUNK_RESERVE_BYTES`) and its allocator refuses to write past the reserved area into the guest heap.
- ADVAPI32 `CryptAcquireContextA/W`/`CryptGenRandom` are now implemented (emulated CSP) drawing from the one seeded guest stream, so a guest nonce or IV drawn there replays byte-for-byte under `ZINE_SEED` instead of falling through to a success stub that left the buffer untouched; the replay seed banner (`guest seed:` / `virtual clock:`) now logs at WARN so it survives a quiet `ZINE_LOG_LEVEL` on the failing run's own output.
- The web UI's guest spinbuttons, font lists, and caption button now expose the state they paint: a guest range update moves the spinbutton's `aria-valuemin`/`max` and its keys clamp there (was a fixed 0/100), arrow keys in the file and font listboxes move `aria-selected` with the active descendant (was the old row announced selected), the maximize/restore caption button carries `aria-pressed` and `aria-expanded` beside its label flip, and an unknown font style name announces the restored style in the shared error region instead of silently snapping back (WCAG 4.1.2, 3.3.1, 4.1.3).
- The FLTK guest controls now wear the era typography and raised-button paint the web twin already had (`--font-ui` at 11px, sunken white edits, raised face buttons) instead of FLTK's stock 14px Helvetica defaults: every guest button, tab, list, tree, combo, progress bar, slider, spinner, date field, status-bar pane and dialog item is spelled at creation, and the native edit control's default size now matches the web `#edit-control` mono 13px. A guest `set_edit_font` still overrides the edit control where it arrives. No colour or geometry changes.
- Multithreaded guests no longer corrupt shared stub state: MSVCRT errno is now per guest thread (one failure no longer overwrites another before it is read, matching kernel32 last-error), handle counters (service-manager, image-list, status-bar, deferred window-pos, D3D8 resource, find-dialog) advance atomically so two threads cannot be handed the same handle, SetCapture swaps the capture window atomically, fopen builds its name/mode on the stack instead of shared statics, and the MSVCRT static-buffer formatters (localtime/ctime/asctime/localtime64/_fullpath/_getcwd/clock) fill under a mutex so concurrent calls cannot interleave a torn date, time or path; Winsock captured host errno is atomic so a failing call reports its own WSA code. Documented static-buffer aliasing after return is unchanged, as in MSVCRT on Windows.
- Log records now escape DEL, C1 controls (CSI included, raw or
  UTF-8-encoded), and Unicode bidi controls in guest-controlled text,
  not only C0 controls, so a guest file name or window title cannot
  drive the terminal or reorder the rendered record.
- Spawned child emulators no longer inherit any host loader variable:
  the `CreateProcessA`/`_spawnvp` env filter drops the whole `LD_`/
  `DYLD_` prefix (plus `GCONV_PATH`) instead of a fixed name list, so
  an unlisted knob (`LD_PROFILE`, `LD_USE_LD_SO`, `DYLD_ROOT_PATH`)
  cannot load a guest library into the child, and the `ZINE_` filter
  folds case like the guest-visible one. WebSocket upgrades also
  require a present `Host` header to name the bound host and port,
  closing the DNS-rebinding shape where the name resolves to loopback
  but is not loopback.
- The D3D7 software rasterizer now reads guest vertices at their real
  layout sizes and writes colors in the framebuffer's BGRA order:
  D3DLVERTEX records step 40 bytes with diffuse at +28 (was a fixed
  32-byte stride reading diffuse at +16, i.e. the normal's z), which
  garbled every vertex after the first and every untransformed
  triangle's color; vertex colors wrote R to byte 0 instead of
  byte 2, swapping red and blue on every drawn triangle. A Clear
  depth outside [0,1] (including NaN) now clamps instead of
  poisoning the depth buffer, IDirect3DDevice7 SetViewport/
  GetViewport reach the rasterizer like the viewport interface's
  did, and a surface requested at a zero-size viewport allocates
  nothing instead of a zero-length buffer a Flip would publish.
- The web UI's elapsed-time throttles (disconnected-notice rate limit, desktop double-click debounce, desktop-listing grace window) now read the monotonic `performance.now()` clock instead of wall-clock `Date.now()`, so an NTP step or manual clock change across the interval can no longer make the delta negative (notice/debounce suppressed indefinitely) or huge (suppression lapsing at once); the taskbar clock still shows local wall time.
- The FLTK backend now applies the guest edit-control font (`set_edit_font`: face lookup via `Fl::set_fonts`, size, bold/italic bits) and status-bar panes (`set_statusbar_parts`/`set_statusbar_text`: pane boxes laid out like the web flex panes, container-label fallback with no panes) instead of discarding them as unimplemented no-ops; audio (`setVolume`/`setAudioFormat`/`pushAudio`) remains unimplemented, needing a library FLTK does not carry.
- The `check_sbom` gate step now names each branch it skips (absent `wasmer.h`, absent FLTK headers, no installed license files) instead of passing silently, and a failed fuzz step's crash upload warns when it finds no crash files instead of ignoring the empty directory, so a preserved-nothing failure is visible in the log.
- CI no longer cancels a push-to-main run when a newer push lands (only pull-request runs cancel superseded attempts, so main keeps a completed run to bisect from), the `.apt-debs` cache key now names the shellcheck and binutils pins alongside the FLTK headers pin (a gate-tool bump previously restored the old archives under the unchanged FLTK key and re-downloaded the new ones on every run without ever saving them), the `reproducible` gate step copies `LICENSE` into its second-build tree and removes its scratch install trees on return instead of failing the second build on the missing installed license file and holding the trees until script exit, and `fixture_check.sh` reaps its private Xvfb server (kill plus wait, trap armed before launch) instead of signalling it and exiting.
- The `reproducible` gate step's second build now runs cold for real: it repoints `ZIG_LOCAL_CACHE_DIR`/`ZIG_GLOBAL_CACHE_DIR`/`ZIG_LOCAL_PKG_DIR` at the copied tree's empty scratch caches instead of inheriting the gate header's absolute pins into the main checkout (the copied build previously finished in 0.3 s reporting `cached` and compared files against themselves; cold rebuilds still agree byte-for-byte), the `zine-host` link's `-ffile-prefix-map` now fails configure on OOM instead of silently dropping the path map, and the FLTK bridge compile carries `-Wdate-time` so a `__DATE__`/`__TIME__` use fails instead of stamping the wall clock into the shipped executable.
- Module search paths and the guest environment cache no longer duplicate on a retried registration: re-adding a directory already searched (in any case or separator spelling) keeps one entry, and re-caching an environment name with the same value returns the same pointer without a second slot or copy, so a setup step re-run after an ambiguous failure ends in the state of running it once.
- Guest control text updates now route by control kind on both host UIs instead of overwriting the accessible name: a progress, slider, spinner, or date-picker update moves the value (or its spoken readout) and leaves the caption-derived name in place, a field takes the value, and an empty caption update no longer blanks a button — a screen reader previously announced such controls as their contents ("40", a bare date) or not at all (WCAG 4.1.2); the FLTK guest dialog gains the web dialog keyboard contract (Enter runs the BS_DEFPUSHBUTTON, Escape reports IDCANCEL, initial focus lands on the default button), and the tray volume slider opens speaking its percent ("100%") at a full 24px target with a forced-colors thumb edge.
- `GetStdHandle` now returns `INVALID_HANDLE_VALUE` with `ERROR_INVALID_PARAMETER` for an unknown selector instead of aliasing it to stdin, and file attributes (`GetFileAttributesA`/`W`, `FindFirstFileA`, `GetFileInformationByHandle`) report a symlink kind as `FILE_ATTRIBUTE_REPARSE_POINT` (0x400) through one shared `fileAttributesForKind` mapping instead of folding every non-directory into `FILE_ATTRIBUTE_NORMAL`.
- Copy, cross-device move, `WritePrivateProfileString`, and the resource compiler now report a failed destination close (and `_fcloseall` no longer counts failed streams as closed) instead of succeeding over buffered data the close dropped; a failed copy/move close deletes the partial destination and leaves the move source in place.
- Failed guest writes no longer report clean streams: MSVCRT `printf`/`vprintf`/`vfprintf` log the lost byte count and set `errno` (EIO), `vfprintf` also sets the stream error indicator like `fwrite`, and `_access`/`_unlink`/`rename` set `errno` (ENOENT/EACCES/EEXIST/EINVAL as applicable) instead of returning -1 beside `errno` 0; `CreatePipe`, `GetProcAddress` (load-order allocation failure) and `FindFirstFileA` (null/oversized path, exhausted find handles) set the matching last error instead of leaving a stale code, `CopyFile` and the CRT move fallback log when the partial destination cannot be deleted after a failed copy, and silent allocation failures in `setEnvVar`, the web reconnect cache, and the FLTK font/find dialog copies now log the dropped variable, replay entry, or dialog pick by name.
- Guest exit (`ExitProcess`/`exit`) now terminates and reaps tracked child processes instead of orphaning them on host exit; `_spawnvp` retries an interrupted wait and kills/reaps on wait failure instead of abandoning the child; guest files opened through the non-Linux path are marked close-on-exec so they are not inherited across `CreateProcess`; the cross-filesystem move fallback no longer double-closes its destination descriptor.
- The FLTK host palette now spells every era token once (`sys_shadow`, `sys_error` beside `sys_face`/`sys_sel`/`zine_accent`) instead of bare `fl_rgb_color` literals at the inactive-colour and font-error call sites, which read as stock FLTK greys/red and could drift from `--sys-shadow`/`--sys-error` in `win2k.css` unseen. No colour changes.
- The Open Graph card (`src/gui/assets/og.png`) now wears the era tokens the README logos, `docs/icon.svg`, and the favicon already wore: its title-bar ramp (122 off-palette navy-to-blue stops no other surface uses) is the caption's flat two stops with Zine's green slab at the title bar's left edge, as on a host dialog, and its wordmark and small print are solid caption navy; the green strip clipped at the card's foot, which read as a progress bar or footer band, moved to that edge. Nine palette colours cover the card where 130 did; no layout, copy, or geometry changed outside the bar.
- Web UI dialog dismissal and activation feedback: closing a dialog while disconnected now keeps the dialog on screen with a "Not connected" notice for the reconnect instead of hiding the question while the blocked guest hears nothing, a desktop-icon double-click sends the launch once instead of twice (second click plus `dblclick`), the file dialog sends a double-clicked file choice once, and small viewports size the window and dialogs against the dynamic viewport height so mobile browser chrome no longer covers the taskbar or the dialog buttons.
- `_utime`/`_futime` with a null times pointer now stamp the file with the current guest time in nanoseconds instead of epoch seconds read as nanoseconds (a 2024 clock stamped 1970-01-01), `GetDateFormatW`/`GetTimeFormatW` format dates and times (wide guests previously got a blank result from generic stubs), and `SetLocalTime`/`SetSystemTime` validate the wall fields (leap days, month and day ranges) with `ERROR_INVALID_PARAMETER` on bad input instead of unconditionally failing.
- MSVCRT `gmtime`/`_gmtime64`, `strftime`/`wcsftime`, `difftime`/`_difftime64`, `_strtime`/`_strdate`, `_mktime64` and `_ftime64`, and KERNEL32 `SystemTimeToTzSpecificLocalTime`/`TzSpecificLocalTimeToSystemTime` (plus `LocalFileTimeToFileTime` registration) are implemented on the UTC guest clock instead of falling through to generic zero stubs, so a guest formatting or converting a timestamp no longer gets an empty string, a zero span, or an untouched output across the 2038 boundary; `%Z`/`%z` report `UTC`/`+0000` matching the zero bias, and the named-zone pair validates calendar fields (Feb 29 on a non-leap year fails) as its unnamed twins do.
- The repository now carries its own MIT `LICENSE` (previously undeclared, so downstream consumers and scanners had no grant to trace), every install ships it as `share/licenses/zine/LICENSE`, and the SBOM's `zine` component and Wasmer entry record their declared MIT licenses instead of omitting the license or asserting `NOASSERTION`; the third-party table now names the `git+https` form of the `zig-toml` pin it already carried.
- Re-registering an existing handle now converges instead of stacking a duplicate entry: the control-class table (USER32), the GDI object table and the DC table upsert by handle in place, so a retried or replayed creation (window creation re-run, stock-object setup, GetDC) keeps one entry, does not exhaust the fixed tables, and does not survive a single destroy/delete as a resurrected shadow entry.
- The D3D7 vector transforms (`mat4x4Multiply`, `transformVec4`) now have bit-exact tests in the tiny- and huge-exponent bands their mid-band random draws never reached (products underflowing to subnormal/zero or overflowing to infinity), and the fuzz worker pool's claim counter (`src/fuzz/pool.zig`, extracted from `src/fuzz_main.zig`) has an every-job-once test across batch sizes and worker counts, so a fused, reassociated, or double-claimed lane or target fails `zig build test` instead of passing unnoticed. A new `test-shipped` gate step (`zig build test-shipped`, CI `test-shipped`) reruns those exactness tests compiled for the shipped instruction levels (baseline x86_64, pentium x86 and wasm32, ReleaseSafe) instead of only the build machine's CPU; the wasm32 leg runs its test binary under Node's WASI (a gate preflight tool) so no wasmtime is required, and the fused-term discriminators no longer assert an absolute `+0` on x86, where x87 register intermediates keep the `2^-24` residue the unfused sum rounds away elsewhere (the scalar-reference comparison still pins the order there).
- Log records now carry the emitting thread in the prefix (`[0.000 tf8fe]`), so interleaved records from the guest, web-handler and FLTK threads can be attributed and followed per thread; an over-long record is truncated with a `…[truncated]` marker instead of being lost behind a buffer-overflow line, and several silent drops now name themselves: full FLTK command queue, unparseable FLTK dialog/control/icon records, failed FLTK string copies, an over-long window title, unhandled guest exceptions (now fatal-level with the exception code), batch-environment load failure, and failed WASM child spawn setup steps.
- Every way a run ends now leaves the same `guest exited:` info record: the x86_64 compat entry-point return and the native x86 entry-point/compiler-pass returns log it like `ExitProcess`/`exit` already did, and the web UI now logs each client-message rejection it answers with an error frame (bad field, out-of-range value, oversize payload, non-text frame) under that client's id instead of leaving it visible only to the browser tab.
- Instruction tracing (`--trace-insn`, `ZINE_TRACE_INSN`) now actually emits: it set only `enable_instructions`, but instruction lines go through `trace.print`, which returns early unless `enable_tracing` is also set, so the flag alone (and the startup line's `trace=insn`) produced no instruction output at all. Both entry points now enable API tracing alongside it, as `--trace` already did. An over-long trace record likewise keeps the prefix that fit and names the claimed length (`…[truncated: record is N bytes, buffer holds M]`) instead of vanishing behind a bare `TRACE BUFFER TOO SMALL` line, and the remaining silent best-effort catches now name themselves: an interrupted web-UI accept backoff, an MSVCRT spawn child that still cannot be reaped after kill, and a web-UI accept that recovers after a run of failures (the first failure was already warned, but the recovery never closed the incident in the log).
- The `check_scripts` gate step now also parses the docs SVGs, checks tracked HTML for tag balance, and scans the shipped stylesheet for brace balance, so a malformed logo, a dropped close tag, or an unclosed CSS block fails the gate instead of shipping a broken page.
- The gate can no longer pass with tests silently absent: `check_tests` now counts anonymous (`test {`) and declaration (`test decl {`) blocks as well as named ones, fails on a tracked source it cannot read instead of treating it as test-free, and names every test-bearing file reached only transitively (seven were, mostly through `runner.zig`'s conditional stub imports, and now carry direct imports in `src/test_root.zig`); the `-Dtest-filter` zero-match check in `build.zig` counts the same spellings and treats an unreadable file as inconclusive instead of "matches nothing"; and `check_ci` now also fails on a workflow step the gate never runs and on a duplicated gate step name.
- Module search now splits the host `PATH` and a guest batch `PATH` by shape: a POSIX host entry that is one relative character (`a:b`) is two directories instead of one merged bogus entry, and a guest batch `PATH` (`C:\tools;D:\games`) keeps its drive colons and host-translates each entry instead of shredding every drive letter into separate search dirs; the 32-bit native target now requests the glibc ABI like the 64-bit one (no musl loader dependency on glibc hosts), and the FLTK build probes the `i386-linux-gnu` multiarch library directory as well as `x86_64-linux-gnu`.
- D3D7 software renderer honors the guest render states it advertised: face culling reads D3DRS_CULLMODE (22, default CCW) instead of the ZENABLE slot, depth compares use D3DRS_ZFUNC (default LESSEQUAL, so equal-depth redraws pass) with ZENABLE/ZWRITEENABLE honored, behind-camera vertices (w<0) are culled instead of wrapping on screen, a Clear before any draw sizes and clears the depth buffer instead of being overwritten by the far-plane fill, a zero-size resize keeps the old depth target, and SetViewport2/SetViewport now reach the rasterizer; the framebuffer channel order is fixed end to end (565 expansion to BGRA at full scale, D3D8 Present copies BGRA verbatim preserving alpha, and both presenters swap R/B once for their RGBA targets) and D3D8 viewport/render-state/Reset round-trip instead of being discarded.
- Web message boxes now expose `role="alertdialog"` (other dialogs stay `dialog`), so a screen reader announces the prompt as an alert that needs an answer (WCAG 4.1.2); the FLTK twin's guest-dialog edit, combo and list fields now take their accessible name from the static caption drawn beside them instead of a generic "Text input"/"List", matching the web dialog controls.
- Host UI feedback gaps closed on both twins: a guest copy in a browser with no Clipboard API now says so in the status line instead of leaving stale text to paste, an interrupted touch (`touchcancel`) releases the guest mouse button and a disconnected touch-drag names the drop instead of vanishing, the FLTK font dialog keeps open with an inline "Enter a size from 1 to 72." on a non-number instead of `atoi`-defaulting it to 10 and closing, and FLTK host message boxes grow to fit their wrapped text instead of clipping a long prompt at a fixed 96px with no way to read the rest.
- A spawned child emulator now inherits the parent's effective diagnostics and bind as well as its log level and deterministic-run settings: tracing (`--trace`/`ZINE_TRACE`), instruction tracing, profiling, a non-default `ZINE_WEB_HOST`/`ZINE_WEB_PORT`, and the WASI guest working directory (`ZINE_CWD`) propagate from the parent's live configuration on both spawn paths (`CreateProcessA` and MSVCRT `spawnvp`), instead of the child silently running untraced on the default loopback bind (or a different guest root under WASI) while its log level and seed/clock had matched. Values come from the parent's effective globals, never from guest-set environment variables; a default web bind is not re-sent.
- The inherited environment now reaches wide guests as UTF-8 widened to UTF-16 (`GetEnvironmentStringsW` and the PEB block sized and copied in code units, not one unit per byte), and MSVCRT `getenv` folds CP1252 case like the kernel32 lookup on the same store — an accented host name (`CAFÉ`) no longer reaches a wide guest as `CAFÃ©`, and a guest `putenv` override now shadows its inherited twin for a spawned child under either case.
- Environment lookups and INI files now handle non-ASCII text in the encoding their APIs use: the `getenv` cache and the inherited host environment block fold CP1252 case (an accented name set under one spelling no longer answers under another, and a UTF-8 host name matches its CP1252 guest spelling), `GetEnvironmentVariableW`/`GetCommandLineW` widen CP1252 bytes through the code page instead of returning C1 controls for bytes 0x80..0x9F, and a UTF-8 BOM at the head of an INI file no longer hides its first section from `GetPrivateProfile*`/`WritePrivateProfileString*`.
- `CheckDlgButton`/`IsDlgButtonChecked` and `CheckRadioButton` now read and write the button state the `BM_SETCHECK`/`BM_GETCHECK` messages already maintained (with radio-group unchecking and renderer sync) instead of discarding the value and always reporting unchecked; `GetClassNameA`/`W` report the class recorded at creation (`setControlClass`) instead of an empty string, and `GetWindowTextW`/`GetWindowTextLengthW` copy UTF-16 units from the same text source as their `A` twins instead of CP1252 bytes. A second (child) dialog created with `CreateDialogParam` now renders its controls instead of being ignored for now.
- Guest-memory file views no longer leak their range on every map: MapViewOfFile on WASM allocated from the fixed guest heap but UnmapViewOfFile never handed it back (and rejected/full-table maps leaked it too), so map/unmap cycles exhausted the heap for the process lifetime; unmap and every rejects path now free the range. RpcStringFreeA now releases the block UuidToStringA allocated instead of only nulling the caller slot, and CloseHandle/fclose now report a failed close (ERROR_WRITE_FAULT/EOF) instead of silent success over lost buffered data.
- MSVCRT `abs(INT_MIN)` no longer traps (safe builds) or depends on the host build mode (release wraps): the negation runs unsigned so the result wraps to `INT_MIN` like MSVC, and `labs`/`llabs` are registered with the same semantics; the UI volume slider's waveOut level now rounds to nearest (50% reports 0x8000, not 0x7FFF).
- Concurrent guest threads (and the web/FLTK UI thread) no longer race the module registry or the USER32 window/control tables: concurrent `LoadLibrary` calls serialize on a registry lock that never spans the file load (a losing race frees its duplicate mapping instead of corrupting the hash map or mapping one DLL twice), and the window-info, hwnd-text, dialog-text, listbox/progress/up-down/date-picker/tooltip/control-class stores serialize slot claims with copy-out reads, so a reader never borrows a torn entry or one another thread swap-removed; `modal_dlgproc` and the `ShowCursor` counter are atomic.
- The external-stubs `rpcrt4.dll` built by `zig build -Ddll=rpcrt4` now exports `UuidCreate`, `UuidToStringA`, and `RpcStringFreeA` (the same implementations the embedded stubs register) instead of an empty export table, so guests linked against the external DLL resolve those imports instead of failing to load.
- Import cycles between the platform, x86, kernel32 and gdi32 layers are broken by dependency-free handoff/state leaves (`platform/compat_handoff.zig`, `win32/kernel32/state.zig`, `win32/gdi32/state.zig`), and the shared `posix_fs` primitives moved from `win32/msvcrt/` to `win32/` beside `host_io.zig`, so no stub submodule imports its registering facade or another DLL's internals for shared state; guest-visible behavior is unchanged.
- The renderer backend now defaults to none instead of web: an entry point that never selects a backend (WASM, tests) no longer inherits a web server by default, the native entry point selects web explicitly for GUI-subsystem targets, and the startup line reports the selected backend by name (`fltk` no longer logs as `web`).
- `ExpandEnvironmentStringsA` now expands `%NAME%` through the guest environment (unknown names stay literal, null source fails with `ERROR_INVALID_PARAMETER`) instead of copying the source verbatim, and its `W` twin plus `SetEnvironmentVariableW` are wired to the same store instead of returning 0; `GetComputerNameA`/`W` now report one shared name with the documented required-size contract instead of always failing.
- The dialog resource parser no longer drops the first character of every string window-class name (e.g. `SysTabControl32` arrived as `ysTabControl32`): the already-read first code unit is handed to the string reader, as the title path already did.
- FLTK host message boxes and alerts are drawn in the era host style (face-colored window, Zine's green slab, wrapped text, push buttons) instead of FLTK's stock rounded dialog, matching the web message box; the file dialog's web frame now wears the slab its FLTK twin already wore.
- `UnDecorateSymbolName` no longer writes past its 1024-byte scratch on a long decorated name: the compose guard reserved the return type, calling convention, leaf and framing but not the rendered parameter list, so a long leaf plus a long parameter list overran the buffer (trapping in safe builds, corrupting the stack in release). New `demangle` and `web_path` fuzz targets cover the demangler and the web UI static-asset path gate, the two untrusted-input parsers previously without fuzz coverage.
- A truncated MSVCRT format string (a width, precision, or flag run ending at the terminator, e.g. `"%99"`) no longer walks the formatter past the NUL and formats whatever followed it on the host stack into the guest buffer; formatting stops at the terminator. New `wide_printf` and `datetime` fuzz targets cover the counted wide formatters and the guest `SYSTEMTIME` date/time formatters, the two guest-format parsers previously without fuzz coverage.
- Guest-controlled paths and environment no longer cross the host boundary verbatim: `CreateProcessA` drops host dynamic-loader variables (`LD_PRELOAD` and kin, case-insensitively) from both the host block and guest `putenv`/`SetEnvironmentVariable` overrides before spawning, matching the MSVCRT spawn path, so a guest cannot load a library into a child's host process; `SearchPathA` probes through the drive_c-anchored translation (and honors its path argument) instead of resolving names against the host working directory; guest `@response` files and batch `CALL` targets anchor in drive_c/ the same way, instead of opening verbatim host paths.
- `CoTaskMemFree` and `SysFreeString` now return their blocks to the shared heap (and `SysReAllocStringLen` frees the replaced BSTR) instead of leaking every allocation for the process lifetime, so COM/shell alloc/free cycles no longer advance the bump heap monotonically; `FlsAlloc` now recycles slots returned by `FlsFree` like `TlsAlloc` already did, instead of exhausting all 128 FLS slots for the life of the process.
- `GetPrivateProfileIntA` now reads the leading integer (`name=  -42x` is -42, saturating at the i32 edges) instead of returning the default for any value with trailing text, and its `W` twin, `CreateDirectoryW`, `GetTempPathW` and `OutputDebugStringW` now narrow or widen their strings instead of reading UTF-16 bytes as narrow text (each always saw the default, a one-character path, packed bytes, or a one-character trace). The `_acmdln` command line (native and WASM) now quotes arguments containing a blank or quote, so the CRT split returns the launched argv instead of extra arguments.
- A failed `app.js` chunk no longer leaves the web UI on "Zine is connecting…" in silence: the handler that reported a failed chunk lived in `app.js` itself, so if that chunk was the one that failed nothing ever said so. A small `watchdog.js`, deferred ahead of van and app and served under a digested immutable URL like them, reports a van/app load failure (or a chunk that loads but never starts the UI, after 15 s) in the status line and asks for a reload; `app.js` disarms it once its own handlers are attached.
- MSVCRT `_searchenv` no longer copies a PATH entry longer than its 1024-byte stack buffer into that buffer (skipping the entry instead), and `tmpnam` now uses its single-argument form (writing into the caller buffer and returning it) instead of reading a garbage second argument as the `_tempnam` prefix.
- Deterministic replay (`ZINE_SEED`/`ZINE_VIRTUAL_CLOCK_NS`) now covers the remaining guest-visible draws: MSVCRT `rand()` draws from the seeded guest stream instead of always restarting at the fixed LCG default, the MSVCRT spawn environment block is sorted like the startup block instead of hash order, and the web desktop-icon and directory listings sort readdir results by name instead of host filesystem order, so one seed replays the whole run byte-for-byte. Without a seed nothing changes.
- The README and app logos (`docs/logo-light.svg`, `docs/logo-dark.svg`, `docs/icon.svg`) now draw the favicon window (face, hilight, dk-shadow, caption navy and its gradient end, the green zine accent) in flat square era fills with the Win2K UI face, instead of the sky-blue/amber gradient four-pane mark with glow, glass rim, rounded corners, and tracked Inter-style wordmark, which matched no other Zine surface; the web UI, FLTK chrome, favicon, and `og.png` card already used the era tokens and are unchanged. The logo wordmark stack now continues past Tahoma to the same Linux fallbacks `--font-ui` names (`Noto Sans`, `DejaVu Sans`, `Liberation Sans`) instead of stopping at generic `sans-serif`, so the README header resolves to the UI face on a stock Linux desktop too.
- A debug-mode x86 build (`zig build -Doptimize=debug`, the unoptimized edit loop) now compiles: the thiscall shim's indirect jump takes the operand-size form the assembler accepts in debug mode (`jmp *%[target:P]`), instead of failing with "unknown use of instruction mnemonic without a size suffix" while the shipped `safe` build accepted the bare form. `zine --version` (native and WASI) now prints the optimization mode beside the version like `zine-host --version` already did, so a timing figure taken through the binary names the mode that produced it without a startup line.
- `zig build test` compiles again: the `LoadBitmapA` tests in `src/win32/user32/resource.zig` still named the `kernel32`/`gdi32` facades for the process-global state that moved to `kernel32/state.zig` and `gdi32/state.zig`, which failed the unit suite (and the `test` gate step) at compile time; the tests now read the state leaves directly, as the sibling tests beside them already did.
- The CPU benchmark's verdicts now prove what they measure (`tests/benchmark.sh`, `tests/cpubench_int.c`, `tests/cpubench_win32.c`): every result line carries a per-run rank tag baked via -DBENCH_RANK into the binaries this run builds (a rank in the environment names the tag on binaries supplied by path), and `run()` refuses a run whose four rate lines are not exactly the four cases, in order, all tagged — a stale or foreign binary at a supplied path, or one case printed four times, no longer passes on a grep count of rate-shaped lines, and supplied bench binaries are preserved instead of overwritten by the run's own build. A wall time under the guest budget is now INCONCLUSIVE (rates refused, exit 1, machine named) instead of FAILED, since load stretches wall time and only a guest clock ahead of the host wall clock can shrink it, so an unchanged build on a stepped-clock machine is no longer failed for its machine. The host modes run an A/A pair under `ZINE_BENCH_DURATION_MS` (the env budget the host bench now honours) and refuse rates when identical runs spread beyond 2x, and a new `check_bench` gate step (and CI job) proves the harness itself: unchanged binary accepted A/A, foreign-rank binary refused, instant tagged lines inconclusive. Mode 8 now builds `zine.wasm32.wasm` with `-Djit_host=true` before running under `zine-host --jit`, so its `JIT enabled` numbers execute JIT blocks instead of compiling them and interpreting — on the plain build `--jit` is compile-only (see `src/wasm_main.zig`).
- The CPU benchmark (`tests/benchmark.sh`, `tests/cpubench_int.c`) no longer reports numbers it did not measure or refuses ones it did: the host memory test's `memset`/`memcpy` loop was deleted at `-O2` as dead stores (the buffer was freed unread, so the loop timed only `clock()`), and now folds the final bytes into its result like the integer and string tests; the runner's wall-time floor is the modes' actual guest budgets in milliseconds instead of a fixed 1 s read from the phase-dependent `$SECONDS`, which refused a legitimate sub-second interpreted run about half the time; and a mode whose run is refused now makes the script exit 1 instead of printing a success banner over `FAILED` lines. Skipped modes (no compiler or runtime) still do not fail the run.
- The benchmark runner (`tests/benchmark.sh`) now refuses runs whose verdict would not mean what it says, and says what each run measured: an inherited `ZINE_VIRTUAL_CLOCK_NS`/`ZINE_CLOCK_STEP_NS` ends the run before any build (under a virtual clock the guest tick advances a fixed step per read, so rates read as per simulated millisecond — 207124 became 392 Kops/s in a check run — and a zero step never advances it at all); zero, negative or non-numeric guest budgets, batches, timeouts and round counts are refused by name instead of building a PE whose loops do no work and print zeros; mode 8 now builds the `-Djit_host=true` WASM separately (the plain build installed to the same path only validates JIT compilation while the interpreter executes, so its "JIT enabled" numbers timed the interpreter); every mode prints a fingerprint of the exact bytes and budgets it ran; and `ZINE_BENCH_ROUNDS` repeats a mode and reports the median beside its min/max spread (default 1 keeps the old single sample, which carries no noise floor). Both guest benches refuse a non-positive elapsed instead of dividing by a fallback budget.

- `RtlAllocateAndInitializeSid` (NTDLL) now stores all eight subauthorities and returns the SID pointer instead of dropping subauthorities 4–7 and returning `STATUS_SUCCESS` (0), which made every guest SID compare as `S-1-5-…-0-0-0-0` with a null pointer; the advapi32 twin already stored all eight. `SetCurrentDirectoryA`/`W` with a null path now fail with `ERROR_INVALID_PARAMETER` instead of returning 0 with no last error. `GetUserNameA`/`W`, `GetCurrentDirectoryA`/`W`, `GetWindowsDirectoryA`/`W`, and the CLI-spec `schema` renderer gained boundary tests at exactly `len+1` (copy succeeds) versus `len` (sizing return, nothing written), so a `>`/`>=` slip in the copy guard fails `zig build test` instead of passing unnoticed.

#### Performance

- The D3D7 triangle rasterizer hoists the per-triangle edge deltas, row terms and render states out of its per-pixel loop, D3D8 `Present` copies the frame with one `memcpy` and `Clear` fills with row copies instead of per-pixel loops, and the GDI ellipse scanline loops hoist their fixed radius conversions out of the row loop. Every hoisted expression keeps its original operands and order, so output bytes are unchanged.
- The DirectDraw scaled present steps source coordinates incrementally instead of dividing per pixel, the GDI ellipse computes each row's span once for fill and outline instead of twice, and the GDI DIB blit hoists its raster-op dispatch out of the per-pixel loop. Output bytes are unchanged.
- DirectSound applies a buffer unlock's volume/pan gains once instead of rebuilding them with `pow` per 64 KiB chunk, D3D7 triangle strips parse each interior vertex once instead of twice, `TextOutA` glyph rows write runs through one clipped span fill instead of a bounds test per pixel, GDI `Polygon` tests each edge's cheap y-range before its crossing division, and the scaled pixel loops in `StretchBlt` and the DirectDraw present bind their row bases once per row. Every expression keeps its original operands and order, so output bytes are unchanged.
- Web UI first-load bytes: the chunk-failure watchdog script now preloads at low priority (it only reports a failed chunk; first paint no longer competes with it for the first congestion window, and deferred execution order is unchanged), the social card image is re-encoded losslessly from an RGB PNG to a 130-colour palette PNG (9,822 to 3,455 bytes, pixel-identical), and `watchdog.js` and the SVG favicon carry precompressed gzip variants like the other scripts. A declared asset requested by its plain name (`/app.js`) now negotiates that same gzip variant when the file on disk matches the build, instead of transferring the source uncompressed; an edited file still serves from disk as before. Guest frames now copy once per frame into the reusable image buffer instead of twice (a fresh full-resolution slice plus a copy into the image), halving the per-frame copy and its allocation.
- Loaded PE modules no longer retain the raw file bytes for their lifetime: `Module.load` frees the staging buffer once the image is copied into guest memory and the parser reads headers from the mapped page, halving per-module memory. The interpreter profiler ticks EIP and opcode counters under one lock per instruction, and `FindFirstFile` folds each directory name once for its bounded selection and sort instead of per comparison. No guest-visible behavior changes.

- Native-call dispatch reads the 16-dword guest argument block with one address translation instead of sixteen per-dword bounds checks (`GuestMemory.readDwords`), and the nanosecond monotonic-clock readings (`monoNanoTimestamp`, `hostMonoNanoTimestamp`) use a raw `clock_gettime` on Linux like the millisecond form already did, instead of per-thread-TLS `std.Io.Timestamp.now` on the RDTSC/timer path. No guest-visible behavior changes.
- The web UI's embedded stylesheet and script now also drop their line-leading indentation at embed time, after the existing comment stripping, so a first visit transfers about 35 KiB of gzip instead of about 41 KiB; the sources on disk keep their indentation, and no guest-visible behavior changes. The same embed-time pass now also drops the whitespace-only lines left where stripped comments stood and collapses the document's line-leading indentation, about another 0.5 KiB of gzip off a first visit; the sources on disk are unchanged.
- The web UI reserves its opening layout before any script runs: the guest canvas carries `640x480` width/height attributes (overwritten by `set_resolution` when the guest reports its real size) instead of the 300x150 default, so the main window opens at guest size rather than jumping there when the socket connects, and the taskbar clock floors its box at the populated 66x21 instead of growing from 18x6 when the first time lands.
- `watchdog.js` and the favicon now carry precompressed gzip variants like the other critical assets (watchdog raw 1404 B to 745 B gzip, favicon 961 B to 457 B), and the 1200x630 social card is palette-encoded (9822 B to 3219 B, pixel-identical), so a first visit and a link preview transfer fewer bytes; no guest-visible behavior changes.

#### Fixed

- `-Dfltk` builds on Debian/Ubuntu again: the system libraries live in the multiarch directory (`/usr/lib/x86_64-linux-gnu`), which the build never searched, so every `linkSystemLibrary` failed with "unable to find dynamic system library" despite `libfltk1.3-dev` being installed; the directory is now added when present. The `tests/check.sh` gate likewise no longer demands `dpkg`/`apt`: on hosts without `dpkg-query` (Arch, Fedora, Alpine) it checks the pinned `shellcheck`/`binutils` upstream versions from the tools' own output instead of failing with every version reading as none. Building for a target with no platform backend (`src/platform.zig`: anything but x86/x86_64 Linux, WASI, and x86-windows stub DLLs) now fails at compile time naming the supported hosts, instead of selecting the Linux x86 backend and failing later or misbehaving silently.
- `FileTimeToSystemTime` now fails with `ERROR_INVALID_PARAMETER` for ticks above the last SYSTEMTIME-representable instant (30827-12-31 23:59:59.999) instead of wrapping the year past 30827 into a small year (or trapping the cast in debug builds), and `GetDateFormatA`'s long date prints the weekday the calendar gives the date instead of trusting the caller's `wDayOfWeek` field, which the usual zeroed-struct idiom leaves at Sunday for every date. A virtual clock installed past the largest i64-millisecond reading saturates at that cap instead of trapping the first millisecond read.
- Registry wide names no longer alias onto the wrong key: `RegCreateKeyExW`/`RegDeleteKeyW` truncated the subkey at the first character above U+00FF (a `€` or CJK character stored the printable prefix under a different key's identity and reported success), and every W name narrowed by low byte instead of CP1252, so `€` (U+20AC, CP1252 0x80) vanished where the A API stores byte 0x80. W names now encode through CP1252 and fail outright when a character has no CP1252 form, and key/value identity folds CP1252 case on both sides so an accented key created through A opens through W. `UnregisterClassA` truncates its name copy on a UTF-8 boundary like registration, and the web file dialog's type filter normalizes names to NFC before matching.
- Silent numeric corruption fixed at five guest-visible boundaries: MSVCRT `fwrite` now rejects a `size * count` product that wraps the 32-bit guest `usize` (it wrote the wrapped length with no error, where `fread` already rejected it); SSE `DIVPS`/`DIVPD` and `RCPPS`/`RCPSS`/`RSQRTPS`/`RSQRTSS` now produce IEEE results on a zero divisor (`x/±0` is `±Inf` with the sign of `x`, `0/0` is NaN, `rcp(-0)` is `-Inf`) instead of a fabricated `0` that a signed-zero check cannot tell from a real value; `GetLocalTime` saturates a virtual clock outside years 1601-30827 at the representable edge instead of trapping (debug) or wrapping the year (release); `GetDlgItemInt` reports an overflowing decimal (`4294967296`) as untranslated instead of wrapping it to `0` with `lpTranslated` set; and Shift+Tab in a dialog wraps modulo the tab-stop count in both directions, where the backward walk read past the collected children when the focused window was not a tab stop.
- Reconnecting web clients now replay checkbox/radio checked state, control background colour, listbox items and the shown edit control like sibling control updates (`updateControlText`/`addControl`/`updateControlValue`/`updateControlRange` already cached via `cacheControlUpdate`/`cacheReplace`): `set_control_checked`, `set_control_color` and `set_listbox_items` now go through `cacheControlUpdate`, and `showEditControl` stores its message with `cacheReplace` (owned copy) instead of a borrowed literal, so a client that connects after those updates still sees them instead of stale defaults.
- Built-in stub calling conventions are now fixed at registration (`BuiltinExport.conv`, decided by `isCdeclExport` — MSVCRT/MSVCP and USER32 `wsprintfA`/`wsprintfW` caller-pops, everything else callee-pops, explicit thiscall for C++ members) and read back by dispatch, instead of being re-derived from DLL+name at import time and hardcoded `stdcall` on the WASM no-handler path. A registration decision can no longer drift from dispatch, and the USER32 formatter exception lives in one place. The kernel32 environment test that compared an `EnvLookup` struct against a string literal (failing `zig build test` at compile time) now uses the existing `envValueForTest` view.
- Host Find/Replace and numeric dialogs no longer act on invalid input in silence: an empty Find search now says "Type text to find." in place (web) and keeps focus on the field (FLTK) instead of posting a no-op identical to a failed search, and the FLTK Print and Page Setup dialogs keep the offending field focused on a non-number or reversed page range instead of `atoi`-clamping it (typing `abc` printed page 1, `2x` printed page 2) and closing as if accepted, matching the web dialogs' inline errors.
- Web UI frames that drop or cut guest text now say so in the log instead of vanishing: a non-object WebSocket message logs its client id and length like the malformed-JSON and missing-`type` cases beside it, clipboard/edit/listbox/message-box text that exceeds its escape or frame buffer warns with the byte counts (and a typed message box that cannot fit logs an error before returning the default button, instead of leaving the guest thread's reason for proceeding invisible), and the unimplemented Group 5 halt now names the faulting instruction address instead of a literal `at EIP`.
- Wide-to-narrow conversions that took the low byte of each UTF-16 unit (`SetCurrentDirectoryW`, `WriteConsoleW`, `fwprintf`, `swscanf` narrowing, and the `ReadConsoleW` byte loop) now convert through CP1252/UTF-8 with surrogate pairs combined, so a directory or console string containing €, Cyrillic or CJK characters is no longer corrupted into unrelated bytes. Latin Extended Additional case mapping (U+1E00–U+1EFF) is present in `towlower`/`towupper` and case folding, CP1252-accented invalid-UTF-8 names fold (`CAFÉ.TXT` matches `café.txt`), and fixed text stores (current directory, exe directory, class names, diagnostics) truncate on UTF-8 code-point boundaries instead of splitting a character.
- Closing a still-running child-process or guest-thread handle now releases the handle and makes its registry slot reusable once the child is reaped or the thread finishes, instead of pinning one of the bounded table entries until process exit; a guest that closes handles without waiting still reaps its zombies through the WNOHANG reaper. The MSVCRT/kernel32 environment-variable override table is capped at 4096 entries (updates and deletes of stored names still work past the cap; new names are refused), so cycling distinct names through `putenv`/`SetEnvironmentVariable` cannot grow the page-allocated list without bound.
- The local test-dependency install documented in `AGENTS.md` and `CONTRIBUTING.md` now carries `--require-hashes`, so the sha256 pins in `tests/requirements.txt` are enforced locally as they are in CI instead of only when a reader passed the flag themselves; the SBOM's vendored VanJS entry now uses a `generic` purl instead of `npm`, since the repackaged bytes match no published npm artifact for a scanner to verify against.
- `UuidCreate` no longer reports success over stale bytes when the host entropy source fails: `guestRandomBytes` reports failure, the stub zeroes the UUID buffer and returns `RPC_S_UUID_LOCAL_ONLY` (1824), and a null UUID pointer returns the same failure instead of a silent no-op success. Directory-iteration failures in module search, case-insensitive path resolution, and `FindFirstFile` now log the directory and cause instead of reading as end-of-directory, a case-variant module-search directory closes on allocation failure instead of leaking its descriptor, and an `@response-file` trace dump logs open/read failures instead of dropping them.
- The gate's `shellcheck` and `readelf` (binutils) are now pinned exactly like `zig`/`node`/`python3`: CI installs them from SHA-512-verified pinned `.deb` archives instead of the runner image's ambient copies, and `tests/check.sh` refuses any other installed package version (read from the install step's `version=` lines, the one declaration), so a runner-image change cannot change what `check_shell` or `hardening` accept under a commit. The downloads installing those pins now carry the same 30-second timeout and two retries as the FLTK fetch and the pip install beside them (the `shellcheck` and `binutils` downloads previously ran unbounded and could hang a run to the job timeout with no step to blame), and the gate's preflight now names `head` and `dpkg-query` as required tools, which the version checks already used without declaring them.
- `sscanf` signed conversions now yield the exact minimum for an exact-magnitude input (`%d` of `-2147483648` is `LONG_MIN`, not one past it), `EM_GETTEXTEX` with a zero `cb` in its `GETTEXTEX` copies nothing instead of underflowing the copy bound and writing the whole edit text plus a NUL past the guest buffer, and `GetLocalTime` on a pre-epoch host clock reports the floor date and millisecond (1969-12-31 23:59:59.999 for -1 ms) instead of the epoch date with the fields disagreeing by a second.
- MSVCRT `localtime64` on a wild timestamp (past the years `tm_year` can hold) now clamps to the exact `tm_year` edges (`maxInt`/`minInt(i32)`) instead of trapping the civil-year cast in debug builds or wrapping it in release builds, and `ctime` widened `tm_year` before adding 1900 so a guest `struct tm` at the i32 edges prints its true year instead of overflowing.
- Pre-epoch guest clocks now agree across every reading: MSVCRT `time`/`time64` and the `_utime` "now" stamp floor-divide their nanoseconds (`-0.5s` is `-1`), as do the virtual-clock millisecond readings, instead of truncating toward zero and reporting the epoch for half a second before it. `SleepEx(INFINITE)` waits without a finite duration instead of sleeping 49.7 days, a `select` timeout with no descriptors sleeps its exact microseconds instead of rounding up to whole milliseconds, and a `WM_TIMER` delivered through the message pump advances by whole periods from its scheduled fire time, so a late poll no longer drifts every later firing.
- Web UI dialog answers no longer substitute a default for a field the client sent with the wrong type: `page_setup_chosen` margins/paper/orientation, `font_chosen` bold/italic and `find_action` matchCase/searchDown now refuse a present-but-wrong-typed value by name (as `print_chosen` copies already did) instead of silently searching, printing or laying out with a value the client never chose. An absent optional field still takes its default. The same refusal now covers `open_file` dir, `find_action` replaceText, `wheel` x/y and `resize` sizeType, and an `open_file` with no dialog waiting answers the same one-program-at-a-time error as `launch` instead of dropping the choice silently.
- Remaining sub-24px targets and unnamed native controls: web checkbox/radio labels, list/tree/file/font rows and the up-down spinbutton now carry a 24px minimum target (WCAG 2.5.8), and the FLTK tab strip, list, tree and dialog listbox gained accessible names plus selection callbacks so keyboard users can operate them, and a finished FLTK dialog now takes initial focus instead of leaving Tab behind the modal.
- Guest registry writes now land: `RegSetValueExA`/`W` and `RegSetValueA`/`W` store the value in a bounded guest table (256 values) instead of reporting success and dropping it, `RegQueryValueExA`/`W` and `RegQueryValueA`/`W` read a guest-written value back before the embedded config, `RegDeleteValueA`/`W` remove only the guest override, and `RegDeleteKeyA`/`W` drop a key's guest values with its created-key record. Rerunning the same setup step stores the same value in the same slot and reads back the same bytes; a key created this run also opens again through `RegOpenKeyExA`/`W` instead of reporting not-found. Writes to unknown handles now fail with `ERROR_FILE_NOT_FOUND` instead of a false success. The handle-to-path lookup also scans recycled slots, so the first stored handle resolves like any other.
- A replayed `add_control` no longer stacks a duplicate control in the web UI: the reconnect replay (and a guest re-add of one id) delivers the same cached message twice, and the handler appended a second element each time while the id index kept only the newest, leaving the first visible and unreachable. The handler now drops the live control with that id before adding, so one id shows one control however many times the message arrives.
- `LVM_INSERTCOLUMNA` no longer bumps a process-global column counter on every call: the insert is keyed by its (control, index) natural key, so a guest retry or rerun of the same setup step at an existing index returns that index without stacking a duplicate column, and a second list view no longer inherits indices from the first.
- Indexed inserts into the shared item-list controls are now natural-key upserts like `LVM_INSERTCOLUMNA`: `LB_INSERTSTRING`, `CB_INSERTSTRING`, `LVM_INSERTITEMA` and `TCM_INSERTITEMA` at an existing index replace that slot's text instead of shifting a second copy in, so a guest retry or rerun of the same setup step keeps one row/tab per index; an index at or past the end still appends, and append forms (`LB_ADDSTRING`/`CB_ADDSTRING`, `TVM_INSERTITEMA`, `AppendMenu*` separators) still stack legitimate duplicates. `AppendMenuA`/`W` likewise replace a popup item already present under the same command id instead of stacking a second entry under one id. `HDM_INSERTITEMA` is now the same indexed upsert (its wParam index names the column slot and is returned, instead of appending a copy), and `InsertMenuA`/`InsertMenuItemA` now record into the tracked popup-menu table keyed by position (`MF_BYPOSITION`/fByPosition) or command id (`MF_BYCOMMAND`), instead of reporting success and dropping the item, so a rerun replaces the one item at that index/id.
- `WritePrivateProfileStringA`/`W` now store the value in the named INI file instead of reporting success and dropping it, and the write is an upsert on its (section, key) natural key: rerunning the same setup step rewrites the one existing line in place, a null value deletes the key line, and a write that finds the value already stored leaves the file untouched, so a guest retry or rerun cannot stack a duplicate line or lose the value on the read-backed `GetPrivateProfileString` paths.
- `CharLower`/`CharUpper` A/W and `CharLowerBuff`/`CharUpperBuff` A/W now fold CP1252/Unicode case (`CharLowerW(U+00C9)` is U+00E9, astral pairs map whole) instead of ASCII only, `Char*Buff*` no longer no-op, `CharNextW`/`CharPrevW` step over surrogate pairs, and `MultiByteToWideChar`/`WideCharToMultiByte` accept CP_UTF8 (65001) instead of failing every non-CP1252 code page. MSVCRT `_memicmp` folds CP1252 letters. `GetStringTypeW`/`A` no longer classify every code point above U+00FF as a letter: Unicode spaces (U+2003, U+3000, U+00A0) report `C1_SPACE`, non-ASCII decimal digits report `C1_DIGIT`, Latin-1/Cyrillic/Greek letters carry their case, symbols report only `C1_DEFINED`, and lone surrogates report no flags; the `A` variant decodes CP1252 bytes first. `FindFirstFile`/`FindNextFile` narrow names are cut on a UTF-8 boundary instead of splitting a multi-byte character at byte 259. `IsCharAlphaW` now recognizes caseless scripts (CJK, kana, Hangul, Hebrew, Arabic).
- Host file I/O no longer reads a signal interruption as data loss: the raw Linux write, read, pwrite, and the CopyFile/move copy loops retry on EINTR instead of failing the guest's write, so a signal delivered during a stub call cannot turn a successful transfer into a short one. `TerminateProcess` now reports a child it could not reap after SIGKILL instead of recording a clean exit over a live process, MSVCRT `_write` sets errno EIO beside its -1 return, and a WASM spawn that runs out of memory copying an argument fails the spawn rather than handing the child an empty argument. Startup warnings for unknown and web-only `ZINE_*` variables, untranslatable `PATH` entries, and a missing external-stub DLL directory name their cause instead of staying silent.
- Documentation counts and environment-variable references now match the tree: the Zig line count in the layout section and the ZINE_SEED row in the environment table were missing or stale.
- Freed guest heap blocks are recycled instead of leaking for the process lifetime: MSVCRT `free`, `HeapFree`/`LocalFree`/`GlobalFree`, `FreeEnvironmentStringsA/W`, and WASM thread stacks now return their blocks to a bounded exact-size free list (`HeapReAlloc` growth frees its source), and native `VirtualFree(MEM_RELEASE)` unmaps the region `VirtualAlloc` mapped (tracked in a capped table) instead of only zeroing it. A guest that alloc/free-cycles no longer consumes the bump heaps or the guest address space monotonically.
- More handle/thread leaks are closed: MSVCRT `realloc` now frees its old block on both heaps (every growing realloc leaked its source), a failed WebSocket handshake deregisters the client it registered so the 8-slot broadcast table cannot fill with dead entries, web-UI handler threads are capped at 16 concurrent, a reissued `timeSetEvent` slot detaches the previous timer thread instead of pinning its stack, the browser closes its old socket before reconnecting instead of arming parallel reconnect chains, and the platform `spawnThread` helper detaches its fire-and-forget thread.
- A guest trackbar in the web UI now wears the era slider the volume control already had (sunken inset track, square raised thumb) instead of the browser's stock rounded slider, the Look-in folder glyph's two golds and the menu drop shadows are named tokens, and a selected desktop icon dims without a saturation lift that repainted its colors; the stylesheet gzip budget rises to 14 KiB for the missing slider paint.
- The web UI's native widgets and link previews now wear the same Win2K tokens as the chrome around them: the color dialog's swatch well is squared into the sunken edit frame, text selection and Firefox scrollbars take the sys highlight and face colors, `color-scheme: light` keeps the date/combo dropdowns out of a dark browser default, and `og:image` names a dedicated 1200x630 card in the era bevel model instead of upscaling the 16px favicon. The native FLTK host dialogs (colour, font, print, page setup, find) now carry the same green accent slab as the web host titlebar, and the "What works" list drops its stale test and utility counts for the dated record in `docs/STATUS.md` / `docs/CLI_STATUS.md`.
- The remaining host surfaces now carry the same mark and the stray icon paints are named: the Start menu and the tray volume popup wear the `--zine-accent` slab the Start button and status line already had, the desktop monitor glyph shows the green bar the favicon, program and cartridge glyphs show, and the cartridge buttons' magenta is `--sys-cart-button` beside the accent token instead of a bare hex in `gb.svg` and its inlined twin. Guest menus and windows keep the era tokens untouched.

#### Added

- The `reproducible` gate step now copies `LICENSE` into its second-build tree (the install step ships it, so the copy build failed before comparing bytes), and the shipped-mode compile break in `src/main.zig` (a `[*]u16` where `utf8ToWide` takes a slice) is fixed, so the two-build comparison runs again; the Build section now states that `-Doptimize=debug` artifacts keep absolute checkout paths in DWARF by design and only shipped (stripped) modes are byte-identical across checkouts.
- The FLTK probe now accepts only the 1.3 series its headers declare (`FL_MAJOR_VERSION` 1 / `FL_MINOR_VERSION` 3): a host carrying only FLTK 1.4 in `/usr/include` previously linked 1.4 while the missing-headers message, the `-Dfltk` SBOM fallback and the docs still claimed 1.3, and now fails configure naming the 1.3 packages instead. The `-Dhost` SBOM entry now names the Wasmer version its preflighted header declares (the `WASMER_VERSION_*` triple) with its MIT license instead of a versionless `NOASSERTION` component a scanner cannot CVE-match, and a header without the triple fails configure like the FLTK one; a new `check_sbom` gate step validates the shipped inventory itself (valid CycloneDX, refs resolving, no `NOASSERTION`, pins matching their manifests, system entries naming their header versions), and Dependabot (`.github/dependabot.yml`) watches the SHA-pinned actions and the hash-pinned pip manifest so updates arrive as reviewable PRs instead of silent staleness.
- WASM guest threads now start on the stack their PE header reserves (`SizeOfStackReserve`, floored at 64KB and capped at 16MB) instead of a fixed 64KB that overflowed into the image below, and the TEB stack bounds on WASM name that stack so `_chkstk` fires at the real edge instead of never; DllMain calls on WASM reuse one guest stack allocation per guest memory instead of leaking the never-rewinding heap cursor on every `LoadLibrary`.
- `ZINE_SEED` seeds guest-visible randomness (`UuidCreate`) from one stream, so a run replays byte-for-byte from its seed together with `ZINE_VIRTUAL_CLOCK_NS`; under a virtual clock file stamps and file indexes come from the simulated clock instead of the host's atime, ctime, and inode. Unset, draws keep host secure randomness and file metadata stays real. A spawned child emulator now inherits the seed and virtual clock, `CreateProcess` reports guest handle-derived ids instead of the host pid, `GetWindowThreadProcessId` reports the same guest ids, and operator `ZINE_*` settings are no longer readable as guest environment variables.

#### Fixed

- Web UI first paint: the render-blocking stylesheet and the deferred scripts are preloaded at high priority, and the nine small SVG icons (Start, favicon, file-dialog and desktop) are inlined as `data:` URIs instead of separate requests, so a first visit makes two fewer requests and no icon request on any later one. Inlining adds about 2.5 KiB compressed on the critical path and removes the per-icon requests entirely. The script's stock icons are plain `utf8,` SVG named once (`folderIconSrc`/`fileIconSrc`) instead of repeated base64, which brings `app.js` back inside its gzip transfer budget. The favicon is now named by digest like the stylesheet and scripts, so a repeat visit serves it `immutable` instead of revalidating a 961-byte file whose bytes cannot change under that name; the deferred `app.js` preload is low priority so it does not compete with the render-blocking stylesheet for the first congestion window, and titlebar drags and window-edge resizes coalesce to one style write per animation frame.
- Documentation counts and toolchain references now match the tree: the unit-test total, the Zig line count, the `trace.addr()` call-site counts in the cross-boundary and phase-0 audits, and the Zig version named in `STATUS.md` and the 0.17 migration audit.
- D3D7 matrix transforms on the 32-bit x86 build now use the sequential scalar dot product instead of the `@Vector` form: with SSE disabled for the pentium target, the vector form scalarized through x87, where register-resident 80-bit intermediates made transform results depend on the caller's register allocation (measured up to 68 of 40000 lanes off by an ulp from the scalar product, varying by inlining shape). The x86_64 and WASM builds keep the vector form, bit-identical to the scalar product there; a residual ≤1 ulp x87 variance in Debug pentium shapes is inherent to f32 on that target.
- Portability fixes: `getStackBounds` now returns the `[stack]` mapping that contains the calling frame instead of the first `[stack]` in `/proc/self/maps` (a spawned thread previously got the main thread's stack range in its guest TEB), `_spawnvp` joins a sibling executable with the host path API after normalizing guest separators instead of a literal `dir/name` concatenation, and `build.zig` builds its FLTK/Wasmer system paths from the host separator. The supported-host matrix (x86/x86_64 Linux, WASI) is now stated at the top of the README.
- `CreateFile` `CREATE_NEW` now fails with `ERROR_FILE_EXISTS` over an existing file (exclusive create) and `TRUNCATE_EXISTING` fails with `ERROR_FILE_NOT_FOUND` over a missing one, instead of both silently opening or creating it; `GetTempFileName` with `uUnique=0` and CRT `tempnam` probe with exclusive create so a rerun never reissues a temp name left by an earlier run, CRT `rename` refuses to overwrite an existing destination instead of replacing it, and kernel32 `MoveFile`/`MoveFileEx` now fail with `ERROR_FILE_EXISTS` over an existing destination unless `MOVEFILE_REPLACE_EXISTING` is passed (previously both silently replaced it, and `MoveFileEx` ignored the flag entirely).
- Web UI diagnostics now name the connection: every WebUI and WebSocket log record carries the per-connection id handed out at accept (`client N`), so a failed handshake, a malformed frame and a failed file read from the same browser tab can be followed through one log; a failed broadcast registration and a failed handshake flush now log instead of being dropped silently. The `--profile` report's lines carry a `profiler:` prefix, so a captured log separates the report from the run's own records.
- Web UI dead-client and bad-message drops now log on the server side, not only to the browser tab: a broadcast that drops a client records the socket, opcode, byte count and write error, a message with a missing, non-string or unknown `type` records the client id and the refused type, and the static-asset path records an over-long asset path and a failed buffer allocation (with the byte count) instead of closing the connection silently.
- Case-insensitive name comparison now case-folds by code point (final sigma, capital sharp s, Kelvin and Angstrom signs, Armenian, Cherokee, and the astral Deseret/Osage/Adlam/Medefaidrin/Old Hungarian/Warang Citi pairs) instead of by UTF-16 leading surrogate, which had made two different astral letters sharing a surrogate compare equal. Comparisons also decompose both sides canonically, so an NFC name and its NFD spelling ("café.txt" from a guest, `café.txt` from a macOS-created file) match, and the ASCII-only lowercase filename fallbacks in the file stubs fold per code point through the same helper. The virtual current directory truncates on a code point boundary. Resource JSON emission replaces invalid UTF-8 bytes with U+FFFD instead of writing bytes no JSON parser accepts.
- Web UI hardening: error and 304 responses now carry the same security headers as 200s (CSP included on the 304), inline script handlers are gone so script-src no longer needs unsafe-inline, and WebSocket clients are capped at 8 concurrent connections. Guest text can no longer forge log records (newlines are escaped with the other control characters), and a kernel-spawned child no longer inherits the operator ZINE_* environment.
- Web UI script-load failures are now reported in the status line even when `van.min.js` itself is the chunk that failed (the error handler is registered before `van` is dereferenced), and the titlebar, taskbar, file-dialog back/up and Places icons carry explicit `width`/`height` so they do not shift layout while loading.
- The web UI font dialog frame now JSON-escapes the font face name like the other dialog frames, so a name containing a quote or backslash no longer corrupts the `open_font_dialog` message.

- `FindFirstFile`/`FindNextFile` enumerate a directory in case-insensitive name order instead of host `getdents64` order, so the same directory contents produce the same guest-visible sequence on every host and filesystem -- a replay no longer depends on creation order or filesystem hashing. Directories with more than 512 matches still enumerate the first 512 in that order, selected as the smallest names without staging every match in memory.
- Handle-close leaks are fixed: `CloseHandle` now releases a find-search handle (previously only `FindClose` did, so 16 `CloseHandle` closes exhausted the search pool), `RegCloseKey` frees its handle-table slot so open/close cycles recycle instead of filling the table once for the process, a dead web-UI broadcast client closes its socket fd instead of leaking it and its blocked handler thread, and an expired `timeSetEvent` timer clears its thread handle instead of leaving a corpse for the next occupant of the slot to detach.

- Web UI input validation: a `mousedown`/`mouseup` whose `button` is present but not an integer in range, and a `print_chosen` whose `copies` is present but not an integer in range, are now refused with an `error` frame naming the field. Both used to fall back to the field's default, delivering a left click or one copy for a request that named a different button or count. A `mousemove` still ignores `button`, and an absent field keeps its default.

- Message boxes now ask the question the guest asked: `MessageBoxA`/`MessageBoxW` show the buttons `uType` names (OK/Cancel, Yes/No, Abort/Retry/Ignore, ...) instead of always OK, block until the user answers, and return that button's id (Escape and the titlebar close answer Cancel, Enter answers the default button) instead of always returning `IDOK` at once. A pending prompt is replayed to a reconnecting web client so it can still be answered.
- Web UI connection and launch feedback: a disconnect backs off (1 s doubling to a 15 s ceiling) and names the reconnect attempt instead of retrying every second with the same text, a reconnection is confirmed in the status line instead of silently clearing the notice, launching a desktop or Start-menu program says it is opening (or that nothing was started while disconnected, or that the host cannot start a second program) instead of doing nothing visibly, and the taskbar button now toggles minimize the way Win2K does and names the window "Zine" until the guest sends a title.
- Web UI small viewports: the main window and dialogs are clamped to the viewport with dialog content scrolling inside them, the Font dialog's 420px minimum is dropped below 520px, and a guest resolution change fits the canvas into the open window instead of pinning it to the guest's pixel size, so a wide guest no longer pushes the title bar and close button off a phone screen.
- Web UI disconnected canvas input and find-dialog close: a canvas click, keystroke, wheel or touch while the socket is down now says so in the status line (throttled, so a drag does not rewrite it per event) instead of vanishing silently, and closing the modeless Find/Replace dialog drops only its own reconnect cache, so a reconnecting client is not handed a closed find window and a modal prompt cached behind it survives.
- Web UI touch and disconnected feedback: titlebar drags and window-edge resizing use pointer events (with wider edge hit areas below 520px) instead of mouse-only handlers a finger cannot drive, commands, Close and file-dialog Open/browse while disconnected say so in the status line or inline error instead of vanishing silently, and a second click on an already-selected desktop icon or file-dialog row opens it instead of requiring a double-click.
- Web UI choices made while disconnected are no longer dropped in silence: picking from a guest context menu (which blocks the guest thread until answered) keeps the menu up and names the drop, so the pick lands on reconnect instead of freezing the guest behind an empty desktop; tray volume and mute changes name the drop; a guest dialog button pressed offline neither closes nor cancels; and the host font, print, page-setup and file dialogs hide on their OK choice like the color dialog already did, instead of staying open until the guest answers.
- `FileTimeToDosDateTime` and `DosDateTimeToFileTime` convert real packed DOS dates (1980-2107, two-second resolution) instead of returning failure, and `GetTickCount64` reads the same monotonic clock as `GetTickCount` without its 49.7-day wrap.
- MSVCRT `localtime`, `ctime`, and `localtime64` break down pre-1970 instants to their real civil date, and `mktime` accepts negative results inside the signed 32-bit `time_t` range, so `localtime`/`mktime` round-trip before the epoch instead of clamping to 1970-01-01.
- `FindFirstFileA`/`FindNextFileA` and `GetFileInformationByHandle` stamp `WIN32_FIND_DATA` and `BY_HANDLE_FILE_INFORMATION` times from the host `stat` (creation, access, write) instead of leaving them at 1601-01-01, and `GetFileTime` clamps an out-of-range `mtime` to the nearest FILETIME edge instead of failing.
- Web UI accessibility (WCAG 2.2 AA): the guest canvas is a keyboard stop, the window no longer uses `role="application"`, the taskbar gained its region landmark, and the status bar and file-dialog folder readout are live `status` regions. Title bars and the file-dialog Places bar now keep white text at or above 4.5:1, caption buttons, push buttons and common-dialog toolbar buttons meet the 24x24 CSS px target minimum, and edit/list controls gained a visible focus ring including in forced-colors mode. The guest context menu is a real menu (role, names, arrow keys, Enter/Space, focus return), the taskbar context menu takes keyboard focus and Escape returns it, the font dialog lists are operable with arrows/Home/End through `aria-activedescendant`, the up-down control is a keyboard spinbutton, and the file-dialog name and type fields carry accessible names. Keyboard strokes aimed at host chrome (dialog buttons, menus, listboxes, the spinbutton, desktop icons) no longer forward to the guest, so Tab and the arrows move focus instead of vanishing into the window; the date-time pick is a native date input named from its caption instead of an inert text box; and the font, print, page-setup, find and file-dialog fields carry their visible labels natively. The browser harness in `tests/gui_file_dialog.html` covers these contracts. A second pass wired each message box's text as the dialog's description, raised the Find/Replace fields to the 24px target floor, gave the caption buttons a focus ring that reads on their own face (with a forced-colors ring on the pressed state), named the guest tab panel for the active tab, and let a progress bar speak its percent; the FLTK progress bar and date pick got the same percent and name treatment. A third pass lands dialogs on their default button instead of the titlebar close button, moves focus to the taskbar button on minimize, speaks the volume percent and muted state, adds a skip link to the application display, fills selected rows in forced-colors mode, and lets labels wrap under raised text spacing. A fourth pass marks the file dialog's current place with `aria-current` (and a bold underlined label, not tint alone), names the display size in the canvas label and announces resolution changes in a live region, keeps keys aimed at the in-window controls surface on that chrome instead of forwarding them to the guest, shows the caption-button ring on programmatic focus too, and darkens Zine's green slab (web and FLTK) plus the FLTK disabled-text gray to clear their contrast floors. A fifth pass makes nested taskbar context-menu submenus keyboard-walkable (their group headers are focusable menu items, and arrows walk the grouped rows in document order), keeps `aria-expanded` honest for hover-opened menu-bar dropdowns, and draws FLTK menu separators as dividers instead of dropping them.

#### Changed

- The web UI static-file path frees each request's read buffer instead of retaining it in the connection arena until disconnect, and the script's section banner comments were dropped so `app.js` is back inside its gzip transfer budget.
- `zine-host` (`-Dhost`) preflights Wasmer/`cc` at configure with the missing dependency named, strips its object in shipped modes like every other artifact, and links with PIE, full RELRO, and a non-executable stack, with stack canaries and `_FORTIFY_SOURCE=2` on the Zig object it links; its undeclared system dependencies and exclusion from the byte-identical-rebuild gate are documented in Build. The FLTK bridge compiles with the same `_FORTIFY_SOURCE=2` in optimized modes. The gate (`tests/check.sh`) and CI pin Zig's global/local/package caches inside the checkout, so an ambient `ZIG_GLOBAL_CACHE_DIR` or a poisoned global cache cannot change what a build reuses.
- A filtered unit-test run (`zig build test -Dtest-filter=...`) now defaults to a debug-mode compile instead of the shipped `safe` mode, since it compiles the whole test root to run a handful of tests (measured cold on this tree: 3 s against 39 s). The unfiltered run keeps the shipped mode, and `-Doptimize=` overrides either default.
- The gate's new `check_tests` step fails when a source holding `test` blocks is not reached by any import from `src/test_root.zig`, instead of letting its tests run nowhere under a green suite; `zig build run` no longer installs first, so a debug-mode run cannot overwrite the shipped-mode binary in `zig-out/bin/`; and the `--profile` report header and the startup line now carry the build's optimization mode, so a timing figure names the mode that produced it.
- `zig build run --release=<mode>` and a filtered `zig build test --release=<mode>` now run that mode instead of silently falling back to debug, and `zig build fuzz` honours an explicit `-Doptimize=`/`--release=` (debug stays the default) and prints its mode beside the seed, so a timed figure names the bytes it measured.
- `zig build run` without `-Doptimize` now defaults to a debug-mode compile of its own artifact (installing nothing) instead of reusing the shipped safe exe, so the edit loop does not pay the safe compile on every edit; `-Doptimize=` selects the run mode explicitly, and `zine-host --version` names its build mode beside the version like the guest startup line.
- `tests/check.sh reproducible` now also rebuilds the wasm32, wasm64 and external-stub DLL artifacts twice and compares them byte for byte, so a checkout-path leak into a shipped wasm or DLL artifact fails the gate instead of passing unnoticed.
- The gate now also compiles the inline Python websocket clients and parses the workflow YAML and menu JSON (), holds the C declaration-after-statement warning on every tracked C source except the one file whose mixed declarations need it, and drops the redundant C++ implicit-int-float-conversion suppression.
- The gate prints each step's elapsed time beside its name, lists the steps a first failure leaves unrun, and fails a file-list step that finds nothing to check instead of passing on an empty list. CI's build cache key now covers `build.zig` and the web-asset list as well as `build.zig.zon`, the fuzz-crash upload runs only when the fuzz step fails, and the gate now shellchecks the workflow's inline `run:` blocks (the zig-version extractor, the cache-key digest and the sudo apt install) alongside the tracked scripts. Those blocks now declare the runner's `GITHUB_OUTPUT`/`RUNNER_OS` in the checked preamble instead of excluding `SC2154` wholesale, so a misspelled runner variable still fails; and `check_scripts` rejects duplicate keys in the workflow YAML and menu JSON, which the plain parsers silently resolved to the last value.
- The gate's `node` is pinned exactly in `.nvmrc` (CI installs it with `actions/setup-node` pinned by commit SHA); a mismatched node refuses the gate like a mismatched zig.
- The gate's `python3` is likewise pinned exactly in `.python-version` (CI installs it with `actions/setup-python` pinned by commit SHA); a mismatched interpreter refuses the gate, and a `-Dfltk` configure now fails when the found FLTK headers declare no parseable version instead of recording the `1.3` series in the SBOM.
- CI verifies the SHA-512 of the pinned `libfltk1.3-dev` .deb against the noble/universe index before installing it, so a poisoned cache entry cannot change the FLTK headers under a commit; the .deb cache key now reads that version from the install step instead of restating it, and `build.zig.zon`'s package paths include `tests/requirements.txt`, which the build embeds, so a packaged build configures from its own file list.
- The SBOM now records `websocket-client`'s declared Apache-2.0 license and re-checks its exact pin and both SHA-256 hashes against `tests/requirements.txt` on every configure, so the inventory cannot drift from the manifest it transcribes; a `-Dfltk` or `-Dhost` install also lists the system FLTK 1.3 / libwasmer it actually links.
- The SBOM's FLTK entry now names the exact version the found headers declare (read from `FL_MAJOR_VERSION`/`FL_MINOR_VERSION`/`FL_PATCH_VERSION` at configure, as CI's pinned `1.3.8` here) instead of the `1.3` series alone, carries the SPDX `LGPL-2.0-or-later` id scanners key on beside the static-linking `LicenseRef`, and the `zig-toml` entry carries `build.zig.zon`'s Zig content hash as its SHA-256 hash; the `-Dhost` Wasmer entry stays versionless and `NOASSERTION`, because the preflighted header records neither in-tree.
- The gate's PyYAML is now declared like the other Python dependencies: `check_scripts` refuses a copy other than the exact `6.0.4` pinned with sha256 hashes in `tests/requirements.txt` (CI installs that manifest with `--require-hashes` after `setup-python`), the SBOM lists it with scope `excluded` beside `websocket-client`, and the `zig-toml` entry's Zig multihash moves out of the `SHA-256` hash slot into a `zine:zigContentHash` property, since a base58btc multihash is not a 64-hex SHA-256 a scanner can compare.
- The web UI's own notices now carry Zine's mark: `--zine-accent` (the green bar already in `favicon.svg`/`exe.svg`/`gb.svg`) stamps the status line as a left slab and the Start button under the flag, so host chrome reads as Zine's rather than as a stock Win2K window. Guest windows keep the era tokens untouched. The host's waiting and connection lines speak in the era's voice ("Zine is connecting…", "Please wait…") in place of the generic web "Loading...".
- Host dialogs (message boxes and the common dialogs) now wear the same `--zine-accent` slab on their title bar, so a Zine-owned prompt reads as Zine's at a glance while a guest dialog keeps the untouched era bar; the served icons' caption highlight follows `--sys-title-grad` instead of the classic gradient end the CSS darkened for contrast, and the document's theme color is the active caption navy with Open Graph/Twitter cards naming the favicon window, which the server now serves from the build at `/assets/favicon.svg` (the inlined desktop and program icons take the same `--sys-title-grad` caption highlight as the served `assets/` files, instead of the classic gradient end).
- The launch notice now ends in the same ellipsis character as the connecting and waiting lines, so no host message trails three dots; the Places Bar state tints are tokens beside the bar gradient instead of bare rgba values in the item rules, and the FLTK progress fill takes the era navy through fl_rgb_color instead of a packed literal marked approximate.

- The web UI document now preloads its deferred scripts, so discovery no longer waits until the end of the body; the file-dialog toolbar and Places icons carry `width`/`height` matching their rendered size; and canvas `mousemove`/`touchmove` forwards are coalesced to one send per animation frame instead of a layout read and a socket write per event.
- Titlebar drags, window-edge resizes and viewport resizes in the web UI now read layout once per gesture or frame instead of per pointer event (the canvas fit no longer zeroes the canvas before measuring it), apply one coalesced position/size write per animation frame instead of a style write per pointer event, and `tests/gui_file_dialog.html` carries the elements `app.js` dereferences at load so the harness runs at all.

### 0.12.0 (2026-12-07)

#### Fixed

- `-Dfltk` builds again: it finds the FLTK 1.3 headers in Debian's `/usr/include/FL` as well as Arch's `/usr/include/fltk1.3/FL`, and compiles with glibc's fortify wrappers.
- The x86_64 FLTK build no longer aborts with `buffer overflow detected` at startup. Linking libc turned on stack canaries, which read `fs:0x28` and broke once FS moved to the guest TEB.
- `_except_handler3` stores an `EXCEPTION_POINTERS` pointer at `[EBP-14h]`, where `GetExceptionCode()` reads it, and no longer overwrites the SEH frame's Next link at `[EBP-10h]`. An exception whose first `__except` filter declined used to send the dispatcher down a broken chain, which crashed the x86_64 build (MSVC 6 `DUMPBIN /DISASM`).
- On WASM, `LoadStringA` and `LoadStringW` find strings in the executable's own resources, so MSVC 6 `CL` prints its banner and usage again. The module handle reached them translated as if it were a pointer.
- `LoadLibrary` looks up a bare DLL name such as `MSDIS110.DLL` along the search path instead of only in the current directory.
- An `-Dexternal-stubs` build no longer hangs at startup: a DLL that imports itself (the stub `kernel32.dll` imports `KERNEL32.dll`) sent import resolution into endless recursion.
- `printf` and friends take a `*` width or precision from the argument list, `%.*s` cuts its string, and `%c` honours its width. A `*` was read as an unknown conversion, so the rest of the spec printed as text (`%-*s` printed `s`).
- The raster app icons (`docs/icon.png`, `docs/icon.ico`, `docs/icon.icns`) are re-rendered from `docs/icon.svg`, so the packaged icon carries the same face, caption, and green-accent window as the favicon and logos instead of the old sky-blue/amber gradient mark; the FLTK host dialogs spell their era type size and bevel boxes through one helper instead of FLTK's stock 14px defaults.

#### Added

- MSVCP60 `std::ostrstream`: the constructor, destructors, `operator<<` for characters, strings, and the integer types, `ends`, and `setw`, on the MSVC 6 object layout. Imports declared `__thiscall` receive the guest's `ECX` as `this`. With it, MSVC 6 `DUMPBIN /DISASM` prints decoded instructions instead of raw bytes.

### 0.11.0 (2026-12-07)

#### Breaking changes

- Building now requires Zig 0.17.1. Install it from https://ziglang.org/download/; the gate refuses 0.17.0.

#### Fixed

- A program started with `_spawnvp` receives its arguments split the way the Windows CRT splits a command line, so MSVC 6 `LINK /DLL /EXPORT:` no longer fails with `LNK1104` on its quoted response file. The arguments and environment strings handed to the child are also NUL-terminated instead of relying on the bytes that follow them.
- `REP MOVS` and `REP STOS` with `ECX=0` no longer panic under `--interpret` when ESI or EDI is 0.
- On x86_64, MSVC 6 `CL` no longer crashes with exit 139 while loading `C1.DLL`. Every API call reserved about 80 KiB of logging buffers on the guest's stack, which overflowed the 128 KiB stack a DLL entry point runs on.
- `_unlink`, `remove`, and `rename` delete and rename files instead of reporting success without doing anything, so the MSVC compiler no longer leaves its `000000ex`, `000000gl`, `000000in`, and `000000sy` intermediate files behind.
- A child emulator started with `_spawnvp` logs at the parent's level, so `--quiet` also silences it.
- `sscanf` and `swscanf` accept the `h`, `l`, `ll`, `I32`, and `I64` length modifiers and the `%u` and `%o` conversions, and `%i` reads `0x` hex and leading-`0` octal. MSVC 6 `LINK /VERSION:0.0`, which CMake passes on every link, no longer fails with `LNK1147`.

### 0.10.0 (2026-11-13)

#### Fixed

- The browser UI looks up a guest control by its id instead of scanning the document on every update, and paints only the newest frame per display refresh instead of blitting every frame the host pushes.
- `GlobalAddAtomA` and `GlobalAddAtomW` return the same atom for the same string, so a guest that adds an atom twice compares the two results equal.
- The browser UI marks the row or tab a click chooses, and radio buttons inside one group box now clear each other instead of staying checked together.
- A progress bar, up-down, trackbar, or date control created after its table is full no longer shares state with the first control of that kind, and destroying a focused window returns keyboard focus to the main window.
- Bound x86 prefix decoding at the 15-byte encoding limit, so a section of repeated prefix bytes no longer overflows the instruction length the block scan and the JIT add to their offset.
- The browser UI is operable from the keyboard and named for assistive technology. Menus, the Start menu, dialogs, the file list and the volume popup take focus, expose their state, and return focus when they close, and the Win2000 palette meets the WCAG 2.2 AA contrast floor, including under a forced-colors theme.
- A program launched with `_spawnvp` can no longer pass its own arguments as emulator options, and a `ZINE_*` variable it sets no longer reconfigures the child emulator. The child keeps the operator's settings.
- The C and C++ compile checks now run clang's full warning set, so a warning outside the handful `-Wall` names fails the gate. Warnings the sources do not yet compile clean under stay suppressed, each named.
- ChooseFont derives a point size from an `lfHeight` past about 29.8 million without the `i32` product wrapping negative and clamping the size to 1pt.
- CreateDIBSection and GetObject allocate and report the padded scan-line stride for 1bpp and 4bpp bitmaps, which previously came out as zero bytes.
- A D3D8 surface lock whose rectangle ends on the surface edge is rejected instead of returning a pointer one row past the buffer.
- A list, tree or tab strip in the browser UI is reachable and operable from the keyboard, and choosing a row moves its selected state for assistive technology. A combo box takes its accessible name from the caption beside it.

### 0.9.0 (2026-10-27)

#### Breaking changes

- Building now requires Zig 0.17.0. Use `-Doptimize=debug|safe|fast|small` with the renamed optimization modes; the default remains `safe`.

#### Fixed

- Generate FLTK and Wasmer C bindings through build translation steps. Match the host glibc when linking FLTK system libraries and include Zig compiler-rt when linking the Wasmer host with the system linker. Existing runtime limitations are documented in [the migration audit](docs/zig-0.17-migration.md).

### 0.8.0 (2026-10-27)

#### Fixed

- Fix x86 guest startup crashes caused by USER32 formatter stack cleanup, packed font and system-metric records, and heap reallocation losing its contents. Add the keyboard and BSTR APIs required by HxD and the ANSI font enumeration entry point required by hgb.
- Bound D3D8 capability and adapter-identifier writes to their SDK structure sizes and give surfaces their own method layout, preserving the guest stack. Keep vertex, index, and texture storage separate so mesh data survives resource locks. Resolve mixed-case directory components when loading installed games. Preserve host PATH entries until module search paths have been copied, and reject unsupported PE architectures or unaligned image bases before mapping.

### 0.7.0 (2026-10-15)

#### Added

- `zine schema` prints a CLI Spec 0.3 document and needs no config, no credentials, and no guest. `zine schema <command>` returns that document filtered to the command. `zine -- schema` runs a file named schema.
- `-o` / `--output` accept `auto`, `text`, or `json` before the target. `auto` stays text on a pipe, and guest stdout is unchanged. `--version` prints `{"version":"0.7.0"}` when JSON mode is explicit. A usage exit (2) then ends with an error object on stderr when JSON mode is explicit.

### 0.6.0 (2026-10-14)

### 0.5.0 (2026-09-29)

#### Added

- Every `--help` now ends with the exit-status contract, so a script knows what
  a status means without reading the source: 0 the guest reported success, 1 the
  target could not be run or the guest exited with that status, 2 a usage error.
  The same three statuses were already used by `zine`, `zine-host`, and the
  WASI entry point; only the wording was missing.
- `--argv0=<name>` is listed in the help of every build, beside
  `--argv0 <name>`. Every parser accepted both spellings, but only the WASI
  `--help` said so, and only for `--jit-max-eip`.

#### Fixed
- `CharToOemA` and `OemToCharA` copied the whole source string into `lpszDst`,
  which Win32 gives one byte, so a guest holding the character on its own stack
  frame had its frame overwritten past the character. Both convert one
  character now and return it, as Win32 specifies.
  `CharToOemBuffA` and `OemToCharBuffA` filled the caller's whole destination
  with `cchDstLength` bytes, reading past the end of a shorter source string;
  they stop at the source terminator or the destination size, whichever comes
  first, and return the number of characters converted.
- `GetFullPathNameA` returned the length of the *input* name from its sizing
  call, so a guest following the two-call pattern sized a buffer for `foo.txt`
  and never got the resolved `C:\...` path. It measures the resolved path, and
  a buffer too small now returns the required size rather than copying the
  unresolved name back as a success. `GetFullPathNameW` resolves like its `A`
  twin instead of echoing a relative name, `GetLongPathNameW` reports the size
  needed when given no destination and fails on a short one, and
  `SetCurrentDirectoryW`/`GetLongPathNameW` translate their input guest
  address, which the `W` path stubs elsewhere already did.
- `GetTempPathA` demanded one byte more than the path it writes, so the exact
  3-byte buffer was rejected and a caller that retried on the returned size
  never got a result.
- `FindClose` returned TRUE for a handle that named no search, hiding a double
  close behind a success the guest could not check. It returns FALSE and sets
  `ERROR_INVALID_HANDLE`, as `CloseHandle` already did.
- `RegEnumKeyExA` wrote its two-byte subkey name without checking
  `lpcchName`, storing a NUL past the end of a one-character buffer and
  reporting `ERROR_SUCCESS`. A buffer that short now returns
  `ERROR_MORE_DATA`.
- `GetDiskFreeSpaceA`, `GetFileSizeEx`, `GetFileSize` and `GetClassNameA`
  dereferenced their `usize` out-pointers without translating the guest
  address, so on the WASM builds they wrote to the wrong place. They go
  through `trace.addr` like the sibling stubs.
- The WASI `--help` said `--` stops option processing. A leading `--` is the
  separator wasmtime forwards, so it deliberately does not; the help now says
  so.
- A guest whose `SizeOfImage` was large enough to wrap the WASM build's
  combined image+stack+heap buffer got a much smaller allocation than the
  image needs, and the buffer was then written at the untruncated offsets. The
  size is computed in u64 and an image with no 32-bit address is refused.
- A base-relocation block declaring a `VirtualAddress` near the top of the
  address space, or an import thunk table near it, wrapped the u32 sum that
  located the patch target and the IAT range. Both are now computed in u64, so
  the entry is dropped rather than patching a word the block never named.
- A `.rsrc` section whose `VirtualSize` wrapped left the rest of the image
  outside the write-protected window. The section bounds are now checked
  against the image before the carve-outs are built.
- The web UI served any readable file under `src/gui/`, which holds the
  server's own source and the FLTK bridge, to any request that named it. The
  request path is now a lookup in the embedded-asset list.
- In the web UI, Escape dismissed the Find and Replace dialog with the modal
  `cancel_dialog` instead of the `find_action` close its Cancel button sends,
  so the guest kept the dialog registered. Both now dismiss through the
  dialog's own handler. A window dragged past the edge of the page also took
  its titlebar, the only handle that moves it, out of reach; dragging and
  resizing now keep it on screen. Host errors are shown in the words the host
  wrote for the person at the keyboard, without an "API Error:" label in
  front of them.
- `zig build -Darch=x86_64` no longer fails to compile: two `log.err` calls in
  the compat-mode thunk path passed no argument tuple, and a module's entry
  point was annotated `?u32` while the field it initializes is `?usize`, which
  only compiled where `usize` is 32 bits.
- `RegisterWindowMessageW`, `RegisterClipboardFormatA` and
  `RegisterClipboardFormatW` minted a fresh id on every call and kept no name,
  so a guest that registers the same string twice never got the same id back
  and every `==` on the result failed. All four entry points now share one name
  table and one id space, as Win32 specifies, and `RegisterClipboardFormatW`
  decodes its UTF-16 name instead of reading it as ANSI. A name longer than the
  table entry keeps its id for that call rather than aliasing every other name
  sharing the prefix.
- Menu item state was keyed by the packed value `(hMenu << 16) | uId`, so a
  menu handle above `0xFFFF` collided with a lower handle's ids. The key is now
  the pair. A full table also rewrote the last live entry, reporting one item's
  flags as another's; the state is now simply absent, which reads back as no
  flags set. The same overflow aliasing is gone from listbox state, where the
  17th listbox was handed the first one's items and cursor.
- `FindFirstFileW` and `FindNextFileW` reported `cFileName` one UTF-16 unit per
  byte, so enumerating a directory holding `café.txt` handed the guest `cafÃ©`
  and a name it could not reopen. Both now widen the host name from UTF-8.
- Listbox items, tooltip text, popup menu item text, and recorded window class
  names were cut at a byte boundary, which can land inside a UTF-8 sequence and
  store undecodable text. They cut on a character boundary now, and a class
  name too long for the table is dropped rather than truncated into a different
  name that would answer for another control.
- `zine-host --help` enumerated four of the `ZINE_*` settings the module reads
  and presented the list as the whole set. It now names none of them, because
  the module's own `--help` is what lists them.
- `--quiet` silences the GUI backends. The web UI and the FLTK backend printed
  their startup banner with a raw write to stderr, so a run promised to report
  "only warnings and errors" still announced itself, and the web UI repeated
  the URL the startup line already carries. The banner is gone; the URL is in
  the startup line, which honors the log level. The same raw writes on the
  failure paths (a bind that fails, a client request that errors) now go
  through the log, so they carry its level, its timestamp, and its color
  policy.
- A number in an `.rc` script longer than its field could reach, a coordinate
  or a `#define` value of 4294967296 bytes, aborted the resource compiler
  with an integer overflow. Numbers now saturate at the field's maximum, and a
  coordinate or point size that does not fit the format it is written into
  clamps to that field's range.
- The native `--help` listed no `ZINE_CWD` while the native build validated it
  and pointed a rejected value at `--help` for the accepted values. It is
  listed now, with the note that only the WASI build consults it.
- `ZINE_WEB_HOST` and `ZINE_WEB_PORT` under a WASI run were read by no code
  path, and the misspelling check stayed quiet because the names are known. A
  WASI run that finds either set logs `ignoring <name>: this build has no web
  server`, so exporting it for a native run no longer leaves a run with no web
  UI and no explanation.
- The startup line reports the active log level and guest working directory
  alongside the version, mode, and web address, on both the native and the
  WASI build, so the resolved configuration is readable from the run itself.
- `GetStockObject` ignored a failed registration and returned a handle no
  lookup resolves. It reports the failure the way every other object creator
  does now.
- The build failed to compile the unit tests, the x86_64 executable, and the
  `zine-host` help: an ignored `registerDc` result, a `@TypeOf` of a struct
  field, and a `log.err` call with no argument tuple.

### 0.4.0 (2026-09-28)

### 0.3.0 (2026-09-27)

#### Breaking and migration

- `zig build test -Dtest-filter=<substring>` now fails at configure time when
  the filter matches no test. The compiler reported a filter matching nothing
  as `run test success` with no test count, so a mistyped filter was a green
  build that ran nothing after a full compile. The filter matches the
  qualified test name, which spells the source path with dots and without the
  extension, so `x86.decoder` selects the tests in `src/x86/decoder.zig` while
  `x86/decoder` and `log.zig` select none and are now refused by name.
- The unit suite runs with diagnostics at their quietest level. The loader,
  stub and parser tests drive the deliberate failure paths, and the suite
  emitted around 1400 lines of expected warnings and errors that buried a real
  failure among them. `ZINE_LOG_LEVEL` raises the level as before.
- The build now fails when `src/gui/van.min.js` does not hash to the digest
  recorded as `sbom_vanjs_sha256` in `build.zig`. The vendored VanJS copy is a
  re-wrap, so no upstream release names it, and nothing checked its bytes; the
  digest is now recorded, checked on every configure, and written into the
  shipped SBOM. Re-wrapping or hand-editing the file means restating
  `sha256sum src/gui/van.min.js` in the same edit.
- The build now requires exactly the Zig version pinned in `build.zig.zon`
  (`.minimum_zig_version`), where a newer patch release used to pass the
  version check. The shipped binaries are produced by that compiler, and a
  patch release is free to change codegen, so builds on a newer Zig were not
  comparable with CI or with a release. Bump the field in `build.zig.zon` to
  move the project forward.
- `zig build -Ddll=<name>` now fails and lists the valid names when `<name>`
  matches no stub. It used to build only the default executable, install
  nothing extra and report success, so a typo in a DLL name could reach a
  release cut unnoticed.
- Guest ANSI strings are decoded as CP1252, the Windows default code page,
  instead of being passed through as UTF-8. Window titles, dialog and menu text,
  and PE string-table resources with non-ASCII bytes now render as on Win98,
  which changes text that previously displayed as raw UTF-8 or mojibake.
  Guests that store UTF-8 in an ANSI field still need to convert it themselves.
- Web UI dialog answers are validated before they reach the guest.
  `font_chosen` refuses a point size below 1, and `page_setup_chosen` refuses
  an integer too large for the field instead of answering with the default
  margin or paper size. Both answer with the existing `{"type":"error"}`
  envelope naming the field.
- Web UI commands that name a guest file must send a relative path with no
  drive letter, backslash, NUL, or `.`/`..` component. Anything else, and any
  path with more than 128 components, is refused instead of being resolved:
  upload and launch answer `Invalid path`, and a directory listing comes back
  empty. Frontends that sent absolute or drive-qualified paths must send paths
  relative to the virtual C: root.
- `UnmapViewOfFile` now releases the view even when the writeback fails. It
  still reports `ERROR_WRITE_FAULT` and leaves the file unchanged, but a guest
  that hit a permanent flush failure used to strand the view, and once 64 of
  them were stranded `MapViewOfFile` failed for the rest of the session.
- `SetEnvironmentVariableA` and `_putenv` reuse the entry a delete emptied, so
  a guest cycling one variable's value no longer adds an entry to the override
  list per cycle. A name that is deleted and then set again still resolves to
  the new value.
- `_spawnvp` and `_spawnl` no longer leak the argv and environment strings they
  build for the child; they are released once the child has been reaped.
- `ZINE_WEB_HOST`, `ZINE_WEB_PORT`, and `ZINE_CWD` are validated at startup
  on every build. An empty or malformed address, port, or working directory
  exits with status 2 before the guest loads, matching how `ZINE_LOG_LEVEL`
  already behaved. Unset the variable, or give it a valid value, in launch
  scripts and runtime environment configuration. The resolved web address is
  printed at startup. Only the WASI build uses an accepted `ZINE_CWD`.
  `ZINE_TRACE`, `ZINE_TRACE_INSN`, and `ZINE_PROFILE` are read the same way
  on every build: any value, including empty, enables the toggle.
- A `ZINE_*` environment variable that names no setting now logs a warning and
  is otherwise ignored. A misspelled knob is the one misconfiguration a run
  cannot detect on its own: the value is never read, so the default holds and
  nothing else misbehaves. The valid names are the table under
  [Runtime diagnostics](docs/USER_GUIDE.md#runtime-diagnostics).
- A non-loopback `ZINE_WEB_HOST` exposes the emulator screen and accepts
  synthetic input from the network. It logs a warning and restricts accepted
  WebSocket origins to that address, so a browser reaching the UI through
  another hostname is refused with HTTP 403.
- `zig build` builds **ReleaseSafe**. At 0.2.0 it used Zig's Debug default, so
  the installed binaries are faster and carry no DWARF. Pass
  `zig build -Doptimize=Debug` for a debugging loop and debugger symbols;
  `--release=fast` and `--release=small` still select their own modes.
- `-Dfltk` requires `-Darch=x86_64`, as the 0.2.0 notes already say, and is now
  rejected during configuration with that requirement named, instead of failing
  later in the C compiler or linker. The bridge still looks for FLTK only in the
  Debian and Ubuntu 1.3 layout and names the packages when they are missing.
- The web UI's static paths answer `405` with `Allow: GET, HEAD` for any method
  other than `GET` or `HEAD`, and `/ws` answers `405` with `Allow: GET` for
  anything else, so a frontend that posts to an asset path gets a refusal
  instead of the file. Every non-file response is
  `text/plain; charset=utf-8` carrying the reason; the JSON `error` frame stays
  on the WebSocket side. Routes and message types are specified in
  [`docs/WEB_UI_PROTOCOL.md`](docs/WEB_UI_PROTOCOL.md).
- A Web UI `print_chosen` message whose `from`, `to`, or `copies` is below 1,
  and a `context_menu_select` whose `id` does not fit the guest's u32 result,
  are answered with an `error` frame and ignored. Pages are 1-based and a copy
  count below 1 is not a request; the menu id used to be truncated, so a large
  id selected a different item than the client asked for. A `command` or
  `listbox_select` id outside its range was already refused this way.
  `page_setup_chosen` also refuses a `paperW` or `paperH` below 1 and an
  `orientation` other than 0 or 1.
- A web UI mouse message with `button` 1 (middle click) is dropped instead of
  being delivered as a primary-button press, which used to click wherever the
  user scrolled. Only `button` 0 and 2 reach the guest. A frontend that needs
  the middle button has to keep it to itself until the guest window uses one.
- A web UI `wheel` message may carry `x` and `y`; both default to 0, so an
  older frontend keeps working, and a `WM_MOUSEWHEEL` now lands under the
  pointer the user scrolled at instead of at the window origin.
- `zig build -Darch=wasm32` and `-Darch=wasm64` compile again. The JIT host
  loop registered the SMC flush hook against a host instance that no longer
  existed, so the WASI targets failed to build.
- Wide (`W`) API strings convert as whole code points instead of one truncated
  byte per UTF-16 unit. Text set through `SetDlgItemTextW`, `MessageBoxW`,
  `AppendMenuW`, the status bar, or a window title keeps its characters when a
  string is longer than the stub's buffer (the cut now lands on a character
  boundary), an unpaired surrogate becomes U+FFFD rather than blanking the whole
  string, and a filename passed to a `W` file or module API is encoded per code
  point rather than losing everything above U+00FF.
- Case-insensitive path fallback folds case per code point, so a guest opening
  `CAFÉ.TXT` finds `café.txt` on disk. Names that are not valid UTF-8 keep the
  previous byte comparison, since the host filesystem accepts arbitrary bytes.
- `LCMapStringW`, `LCMapStringEx` and `CompareStringW` honor the locale they
  are given for the letter I, which Turkish and Azerbaijani case differently:
  `I` lowercases to dotless `ı` and `i` uppercases to dotted `İ`. They
  previously discarded the locale and used the Unicode default mapping, so
  Turkish text was folded and sorted as if it were English, and `İ` and `ı`
  never compared equal under `NORM_IGNORECASE`. `LCMapStringEx` now reads its
  `lpLocaleName` (`tr-TR`, `tr_TR`, `tr`); a null or unrecognized name uses
  the emulated default locale, as before. The ANSI (`A`) entry points are
  unchanged, because CP1252 encodes neither `İ` nor `ı`.
- Bitmap and pixel-buffer sizes are computed in 64 bits and rejected past a
  documented cap, so `CreateCompatibleBitmap` or `CreateDIBSection` with a
  guest-supplied dimension whose `width * height * bpp` passes 4 GB returns
  failure instead of aborting the emulator on an overflow. `CreateDIBSection`
  also negates a negative `biHeight` in 64 bits, so `biHeight = INT32_MIN` no
  longer traps. A DIB created with `biBitCount` below 32 is read and written
  within its own allocation: the pixel slice is bounded by the recorded buffer
  length, where it was previously taken as four bytes per pixel regardless of
  the guest's bit count.
- `BitBlt` refuses a source DIB below 8 bits per pixel rather than dividing by
  a zero bytes-per-pixel, and `LineTo`/`Rectangle` and `Polygon` carry their
  line-walk and scanline interpolation in 64-bit arithmetic, so a line across
  the full coordinate range and a polygon edge spanning a wide x range no
  longer overflow. `Ellipse` fills its boundary pixels instead of stopping one
  column short of the outline it draws. A font `lfHeight` of `INT32_MIN` or a
  value past 16M clamps to a height the text metrics can be derived from.
- `fread` refuses a `size * count` product that does not fit the host's address
  space (reachable on the 32-bit build with two 64K arguments) and reports it
  through the stream error indicator, like `fwrite` already did.
- `SizeofResource` bounds its resource-directory walk by the mapped image
  length and does the end-offset sum in 64 bits, so a data directory pointing
  past the module's own mapping is rejected instead of read. A malformed
  import descriptor whose name RVA wraps the 32-bit add is skipped rather than
  resolved from offset 0 of the image.
- A DirectSound format with a zero `nBlockAlign` or `nAvgBytesPerSec` now gets
  the values the sample rate and bit depth imply, so the play cursor advances
  instead of freezing for the life of the buffer.
- The DirectSound play cursor now banks its position (sub-byte remainder
  included) on Play/Stop/poll instead of recomputing from the original start
  and wrapping modulo the buffer size: a non-looping buffer stops at the end
  instead of wrapping to 0 and reporting still-playing, Stop/Play resumes
  instead of restarting, and a slow rate polled faster than one byte per poll
  accumulates instead of flooring to a frozen cursor.
- A UTF-16 string in a dialog resource keeps the character that follows an
  unpaired high surrogate, which was consumed and dropped.
- `printf` `%e`, `%E`, `%g`, and `%G` print the exponent form C specifies
  (`%e` of 12345 is `1.234500e+04`, not `12345.000000`) with `%g` choosing
  between the two styles and dropping trailing fractional zeros, and the
  floating-point conversions honour the field width like the integer ones.
  `nan` and `inf` are unchanged.

#### Security fixes

- Inherited operator `ZINE_*` variables no longer reach the guest verbatim:
  the PEB environment block and the guest `envp` block built for
  `__getmainargs` now skip them (case-insensitively), matching the existing
  `getenv` refusal, so a guest enumerating its environment cannot read the
  operator's emulator settings (including `ZINE_WEB_HOST`/`ZINE_WEB_PORT`
  overrides) that only the host process should see. A guest-set `ZINE_*`
  override remains the guest's own variable. MSVCRT `spawnvp`'s fallback
  resolution and a batch file's `PATH` entries now go through the same
  drive-anchored `toHostPath` translation as every other loader path, so a
  guest `..\..\evil.exe` or a batch `PATH` entry cannot make the host
  search or load a DLL/EXE from a host directory verbatim.

- Guest-controlled lengths and counts stay inside the buffers they name.
  `FormatMessageA` with `FORMAT_MESSAGE_ALLOCATE_BUFFER` allocates the length of
  the message it is formatting instead of a fixed 256 bytes, so a long source
  string no longer overruns the allocation. GDI32 blits are bounded by the
  DIB's own allocation rather than by `width * height * 4`, which a DIB narrower
  than 32 bits per pixel overstates, and `CreateDIBSection` and
  `SetDIBitsToDevice` compute their geometry in 64-bit, so a `biHeight` of
  `INT32_MIN` or a wrapping width fails the call instead of trapping or
  advertising a bitmap larger than its buffer. DirectDraw clips `Blt`, `BltFast`
  and `Flip` to the surface buffer, so a source rectangle or a surface
  declaration larger than the viewport no longer copies, reads or publishes
  memory past the surface.
- The `.res` writer sizes its output from the resource counts the parser can
  hold. A `.rc` file with many long strings, dialogs, menus or icons wrote past
  the fixed stack buffers instead of producing a resource file.
- `SizeofResource` stops its resource-directory scan at the end of the mapped
  image, and the export-directory bounds in the module loader and the import
  name lookup are checked in 64-bit. A module whose directory sizes or RVAs wrap
  the 32-bit addition no longer reads past its own mapping.

- The linked native executables are checked for a static link and a
  non-executable stack, in a `hardening` gate step and in CI. The other usual
  controls are absent by design and stay absent: the images load at a fixed
  `0x70000000` so the low addresses stay free for guest PEs, which rules out
  PIE; a static binary has no dynamic relocations for RELRO or `BIND_NOW`; and
  Zig's stack protector needs libc, whose dynamic loader would give up the
  self-contained artifact. ReleaseSafe bounds checks carry the rest.
- `LoadStringA`/`LoadStringW` read the PE string table only inside the mapped
  image and inside the block's declared size. A module whose resource
  directory or string lengths point past its own mapping returns an empty
  string instead of reading host memory beyond it. A module handle that names
  no loaded module now yields an empty string as well, where the lookup
  previously read whatever the address held.
- The host home directory is redacted from every diagnostic before it reaches
  stderr, so a trace pasted into a bug report no longer carries the local
  account name. A run whose environment has neither `HOME` nor `USERPROFILE`
  records paths unchanged.
- An environment variable whose value is the operator's identity (`USER`,
  `USERNAME`, `LOGNAME`, `EMAIL`) is traced as `<redacted>`, so a guest that
  reads `USER` does not write the account name into the trace. Every other
  variable, including `HOME` and the path variables, is recorded unchanged.
- `SetClipboardData` traces the size of a CF_TEXT transfer, not the text. The
  clipboard carries whatever the user last copied, which is rarely what a bug
  report needs.
- A response file (`@file`) is traced by name and size, not by content. The
  arguments it expands are traced individually, and the file itself holds
  whatever the caller's toolchain put in it, absolute paths naming the local
  account among them.
- `GetPrivateProfileStringA` traces the size of the value it returns, not the
  value. An INI file holds the user's own settings, and `GetPrivateProfileSectionA`
  already recorded only a byte count.
- Web UI file uploads resolve strictly inside `drive_c/` rather than through
  prefix matching, so a crafted directory or file name cannot retarget the
  write.
- Every web UI asset response carries `Referrer-Policy: no-referrer`, and the
  content security policy adds `object-src 'none'; base-uri 'none';
  frame-ancestors 'none'`. A `304 Not Modified` repeats
  `X-Content-Type-Options`, `X-Frame-Options`, and `Referrer-Policy` alongside
  the `ETag`, but not `Content-Security-Policy`. A cache that treats a
  revalidated response as a full header replacement can therefore end up
  serving the asset without the policy. Proxies or frontends that rewrite
  these headers still need to keep them.

#### Added

- `ZINE_WEB_HOST` (default `127.0.0.1`) and `ZINE_WEB_PORT` (default `1995`)
  for the native web UI, and `ZINE_CWD` for the WASI guest working directory.
- `ZINE_VIRTUAL_CLOCK_NS` and `ZINE_CLOCK_STEP_NS` drive the guest clock from a
  fixed start instead of the host clocks, so two runs of the same guest that
  issue the same calls in the same order see the same time values.
- `tests/check.sh` and `CONTRIBUTING.md` describing the single pre-PR gate.
- A `reproducible` step in that gate: it builds both native executables twice,
  the second time from a copy of the sources at a different path, and requires
  every installed file to be byte-identical. CI runs it after the four
  architecture builds, so a build that starts recording the checkout
  directory, the host or the clock in the artifact fails the gate instead of
  shipping two different binaries from one commit.
- `docs/THREAT_MODEL.md`, a risk ranking of the host process.
- A transfer budget for the four precompressed web UI assets, checked by
  `zig build test`, so the bytes a visitor downloads cannot grow unnoticed.
- A CycloneDX 1.5 SBOM of every third-party component behind a shipped
  artifact, installed to `share/zine/sbom/zine.cdx.json` by `zig build` and
  writable on its own with `zig build sbom`. It is generated from the pinned
  manifests, and the build fails if the inventory no longer matches the
  `zig-toml` pin, so a dependency bump cannot ship a stale list. Its
  `metadata.tools` also names the Zig version that compiled the artifact, read
  from the compiler rather than from `build.zig.zon`, so the installed files
  say whether the toolchain needed to reproduce them is the one in use.
- Named gate steps in `tests/check.sh`: `bash tests/check.sh --list` prints
  them and `bash tests/check.sh <name>` runs one, so a single check no longer
  means running the whole gate.
- A `check_web` step in that gate: every tracked JavaScript file is parsed
  before a merge. `src/gui/app.js` is embedded into the wasm artifact and
  served to a browser, and nothing else in the gate read it, so a syntax error
  there shipped and surfaced only as a page that does not run.
- `zine --quiet` (`-q`) raises the log level to `warn` for one run, on native and
  WASI, so a chatty environment can be quieted without rewriting
  `ZINE_LOG_LEVEL`.
- `--jit-max-eip` on the WASI build takes its value as a separate argument,
  like `--argv0`, in addition to `--jit-max-eip=<u32>`. The separate-argument
  spelling reported "requires a value" and exited 2 even when a value followed.

#### Fixed

- The web UI's content-addressed assets are served again, and the icons join
  them. The document named each asset by its digest (`/win2k-<digest>.css`),
  and the server looked that name up to the compressed bytes, whose digest is
  not the one the URL carries, so every digested request answered 404 and the
  page loaded unstyled and inert. A digested name now resolves to the content
  it names, checked against the digest in the URL. The nine icons in
  `src/gui/assets/` are embedded and digested like the scripts, so they are
  served `immutable` and cost a reload no request and no round trip, instead of
  a revalidation each on a URL that cannot change. The one list of what is
  embedded, and which of it is precompressed, is
  `src/gui/web_asset_paths.zig`, read by the build and the server alike.
- `ZINE_VIRTUAL_CLOCK_NS` and `ZINE_CLOCK_STEP_NS` are read by the WASI build
  as well as the native one. The WASI `--help` listed both, and the README
  listed both without a build qualifier, but only the native entry point parsed
  them, so a WASI run on a simulated clock silently used the host clocks. A
  rejected value on either build now names the setting, the values it accepts,
  and `zine --help`, like every other usage error; before, the startup
  diagnostics were the only ones without that hint.
- The `check_c` step of that gate reported success on a C source that does not
  compile. It runs inside `if ! ...`, which suspends `errexit`, so a failing
  compile in the loop over the sources did not stop it and the step exited on
  the status of the last compile. It now returns the collected status, and the
  same guard covers the new `check_web` step.
- The guest argv/envp block can no longer be written past. `__getmainargs`
  copied the host command line and environment into a fixed 256 KB guest block
  with no capacity check, so a long command line or a large environment wrote
  into whatever the guest heap placed after it. Arguments and environment
  entries that do not fit are now dropped, the first argument that does not fit
  ends the list, and both losses are logged.
- A block the JIT cannot compile is no longer marked as compiled for the rest
  of the run. `compile` took the "already compiled" mark before the work that
  can fail, and that mark is what gates a compile attempt, so one failed
  translation silenced the block permanently on `zine --jit`.
- Closing a dialog no longer strands the JSON the web UI replays to
  reconnecting clients. The cached copy was dropped without being freed, and
  the next dialog had nothing left to free, so a guest that cycled dialogs
  leaked one string per cycle.
- A `.bat`/`.cmd` target runs on the WASI builds. Resolving `%~dp0` asked for
  `realpath`, which WASI has no call for, so every batch file there exited with
  `cannot open batch file`. The path is now used as spelled when the host
  cannot canonicalize it, and a relative one expands to the drive-relative
  `C:\` form rather than `C:name`.
- A preopened WASI directory no longer claims a path that merely starts with its
  name: with `/home/user` preopened, `Z:\home\username\file.txt` was read as
  `name/file.txt` inside `/home/user`. The match ends on a component boundary
  and the longest matching preopen wins.
- The web UI's content-addressed stylesheet and scripts are served again. The
  document names each asset by its digest (`/win2k-<digest>.css`), and those
  names exist only inside the build, so the server answered the document's own
  requests for them with 404 and the page loaded unstyled and inert. A digested
  URL now resolves to the bytes this build embedded, and one no build produced
  stays a 404.
- The batch interpreter treats a NUL byte in a `.bat`/`.cmd` file as the end
  of that line, the way the C string the line becomes would, and a line whose
  first token is an empty quoted string runs nothing instead of handing an
  empty program name to the launcher. A fuzz harness covers both
  (`src/fuzz/bat.zig`).
- `ctime` prints the day of month space-padded to two columns and the clock
  fields without a sign, so the epoch reads `Thu Jan  1 00:00:00 1970` instead
  of `Thu Jan +1 +0:+0:+0 1970`.
- A `SetDIBitsToDevice` destination rectangle that starts at or past the surface
  edge is clipped to an empty span instead of trapping the emulator on a
  negative span width, and the `SetDIBitsToDevice` line count saturates rather
  than overflowing its `int` return.
- `wcstol` and `_wtoi` saturate on a digit run that overflows `int`, matching
  the narrow `strtoul` and `atoi`, and `wcstol` falls back to base 10 for a
  radix outside 2..36 instead of trapping the conversion.
- `strtol` and `atoi` saturate at the `long` edges on an overflowing digit
  run instead of wrapping through a bit-cast, so `strtol("99999999999")` is
  `LONG_MAX` and `strtol("-99999999999")` is `LONG_MIN`; `atof` consumes the
  longest valid numeric prefix like `strtod`, so `atof("3.5abc")` and
  `atof("  -2.5xyz")` parse instead of returning zero.
- The `printf` float conversions (`%f`, `%e`, `%g`) round the exact binary
  value ties-to-even instead of the shortest decimal repr, so `%.2f` of
  2.675 prints `2.67`, `%.0f` of 2.5 prints `2`, and `%.20f` of 0.1 shows the
  stored value rather than padded zeros.
- The web UI's font dialog applies the chosen face, size, and style again. The
  OK button ran its handler instead of registering it, so the dialog never
  closed and the guest never saw the selection.
- Enter in any web UI dialog now runs that dialog's action button, as it does
  on Windows. Typing a name in the Open or Save dialog and pressing Enter opens
  it, and the Print, Page Setup, Font, color, and Find dialogs submit the same
  way as clicking their button.
- An empty file name in the web UI's Open and Save dialog is reported in the
  dialog instead of leaving the button with nothing to do.
- The web UI's Open and Save dialog shows a pending state while a folder is
  being listed, instead of leaving the folder just left on screen under the new
  name, where opening an entry would have read it from the wrong directory.
- A new web UI session clears the window and taskbar icons. The reset looked for
  an element that does not exist, so the previous guest's icon stayed in the
  titlebar and the taskbar.
- A web UI status message that goes away on a timer no longer takes down a
  newer message with it. A disconnect or a failed asset load now stays on
  screen instead of disappearing a few seconds later.
- A module already loaded from one file is no longer served for a request that
  resolves to a different file with the same name. Loading a second `foo.dll`
  from another directory now fails with `ModuleAlreadyLoaded` instead of
  handing the guest the first image under the second's name.
- A `resize` `sizeType` and a `listbox_select` `id`/`index` outside the range
  the callbacks take are refused with an error frame instead of being narrowed,
  which on a 32-bit host (wasm32) trapped and took the emulator down. Frontends
  send values inside those ranges.
- `IDirectDrawSurface::Release` and `IDirectSoundBuffer::Release` now return
  the surface pixel buffer and sound buffer to the emulator, and the freed
  slots are reused. A guest that creates and releases surfaces or sound
  buffers in a loop no longer strands one buffer per surface or runs the
  fixed pools dry.
- `DestroyWindow` releases the per-window listbox, progress bar, up-down, and
  date-time picker state, and each of those tables is now bounds-checked. A
  guest that creates more controls than fit no longer writes past the end of
  the table.
- On WASI, `_spawnvp` no longer strands the child process environment and its
  128 MB child address space after each child exits. A guest that spawns
  helpers repeatedly no longer exhausts module memory.
- A WASI spawn whose child path does not fit next to the main executable's
  directory fails with a logged error instead of being joined past the end of
  the destination buffer.
- `strtoul` and `atoi` report a bare `0` (or `00`) as a complete conversion.
  With radix `0` the leading octal digit was consumed but not counted as parsed,
  so `end` stayed at the start of the string. Callers that loop on `*end` to
  advance past a parsed number now advance past the digit.
- A dialog control whose class name holds a quote, a backslash, or a control
  character is escaped like the other dialog strings, so the frontend parses the
  dialog instead of dropping the whole resource. Parsed class names are also
  released, which a malformed resource used to leak on every parse.
- Web UI `error` frames are parseable again. A rejection that names a field
  (`resize`, `color_selected`, a missing `type`) embedded its quotes unescaped,
  so the browser dropped the frame and the reason never reached the status bar.
- A web UI request for a path that names a directory answers 404 with the usual
  plain-text body instead of closing the connection with no response.
- `localtime64` fills a real `struct tm` instead of returning zeroes, reads its
  argument as a 64-bit `time_t`, and clamps negative input to the epoch.
- `select` timeouts and `poll` convert a guest `timeval` to whole milliseconds
  or nanoseconds by rounding up, so a sub-millisecond wait no longer becomes a
  non-blocking wait.
- `WaitForSingleObject` honors a finite timeout when the handle is a mutex
  instead of blocking until the mutex is released, and a host sleep covers its
  full interval when a signal cuts it short, so a guest `Sleep` no longer
  returns early.
- Web desktop Start button, common dialogs, and modal dismissal behave
  consistently across the desktop, the taskbar, and Escape.
- A top-level menu caption in the web UI opens its dropdown on a tap as well as
  on a hover, and the dropdown a tap opened closes on a click elsewhere, so the
  guest menu bar is usable on a touch screen.
- Activating a desktop icon or a Start menu entry with nothing able to start
  the program reports it in the status bar instead of leaving the click with no
  visible result.
- The web UI serves the document, stylesheet, and both scripts over one
  keep-alive connection instead of closing the socket after every asset.
  A revalidated asset answers `304` on that same connection.
- A web UI script that fails to load reports it in the status bar instead of
  leaving the page on "Connecting..." with no working interface.
- Guest input no longer aborts the runtime through arithmetic traps: `sscanf`
  clamps digit runs that overrun the target type, D3D triangle rasterization
  drops triangles with non-finite screen coordinates instead of failing to
  convert them, `GetLocaleInfoA`/`W` fail on a negative buffer size, and
  `Ellipse`, `ExtTextOutA`, `time`, and `_ftime` compute in a wide enough type
  to cover extreme rectangles, a pre-1970 clock, and dates past 2038.
- `GetSystemMetrics` answers the real `SM_CXMINTRACK` through `SM_CYCURSOR`
  indices, so a scrollbar or icon sized from them is not half-scale.
- `IsCharLowerA`/`W`, `IsCharUpperA`/`W`, `IsCharAlphaA`/`W` and
  `IsCharAlphaNumericA`/`W` each test their own class, and `IsCharUpperA` and
  `IsCharAlphaW` resolve instead of failing to import.
- `GetPixel` reports `CLR_INVALID` outside the surface, `SelectObject` returns
  the previous object (NULL when there was none), and `SetDIBitsToDevice` with
  `cLines == 0` copies the whole bitmap and returns the lines transferred.
- `GetVersionExA`/`W` fail with `ERROR_INVALID_PARAMETER` instead of writing
  past a caller-supplied struct that is too small.
- `_snprintf`/`_vsnprintf` report truncation with -1, and `_snwprintf`/
  `_vsnwprintf` format into a wide buffer instead of the narrow one.
- The synthetic export table no longer overlaps each jump thunk's target with
  the next thunk, and its `SizeOfImage` lands at the optional-header offset a
  guest reads.
- A PE section whose `VirtualAddress + VirtualSize` wraps, or a resource
  directory whose entry counts overflow or run past the image, is rejected
  instead of producing a reversed slice or an out-of-bounds read.
- A target file that is not a usable PE reports a plain-language cause and a
  hint instead of the loader's internal error name.
- The native and WASI `--help` option lists lost a stray blank line, and the
  WASI-only `--jit-max-eip` is documented as the u32 it accepts (decimal or 0x
  hex).
- The web Open and Save dialog filters the file list by the guest's
  "Files of type" patterns, and says "This folder is empty." or "No files
  match the selected type." when there is nothing to list.
- The web Print dialog reports a page range that ends before it starts instead
  of handing that range to the guest.
- The web Font dialog applies a style typed into its style box, as its font and
  size boxes already did.
- Web dialogs are clamped to the viewport, so a narrow window no longer forces
  the page to scroll sideways.
- The web window's maximize button switches to a restore glyph and label once
  the window is maximized.
- The web Start menu waits briefly for the desktop listing, then names an empty
  Desktop the way the rest of the interface names it; the note now also says
  where programs come from (`drive_c/Desktop/` on the host, then reload), and a
  host with no `drive_c/Desktop` at all now sends that empty listing instead of
  sending nothing, so the menu no longer sits on "Please wait…" until reopened.
- The native (FLTK) Page Setup dialog now names the margin unit the way the
  web dialog already did ("Margins (0.001 in):"); the value was carried in the
  guest's page-setup request all along but dropped at the FLTK boundary, so a
  margin typed there was a guess at the guest's scale.
- The x86 shift overflow flag is defined for a count of 1 (`shl`: the top bit of
  the result XOR CF, `shr`: the sign bit the shift moved out) and pinned to 0 for
  any other count, so a guest that branches on `OF` after a shift reads a
  defined value.
- A PE image that needs more writable-section entries than the protection table
  holds is rejected at load with `PE write-protection table overflow`, instead
  of dropping a section and silently discarding the guest's writes to it.
- File and stream I/O failures report the error instead of reading as success or
  EOF: `CopyFileA`/`CopyFileW` return FALSE with `ERROR_WRITE_FAULT` on every
  host failure, including the open and create steps and on the non-Linux
  branch, a host read error in a file mapping sets `ERROR_READ_FAULT` rather
  than zero-filling, and MSVCRT sets the stream error indicator that `ferror`
  reports. `ReadFile`, `WriteFile`, `WriteConsoleA`/`W`, and `ReadConsoleW` now
  set `ERROR_READ_FAULT`/`ERROR_WRITE_FAULT` and report a byte count of zero on
  failure instead of leaving the caller's count untouched, `SetEndOfFile` says
  which of its two host steps failed, and a `fwrite` over the 256 MB limit sets
  the stream error rather than reading as a short write. `fputc`, `putchar`,
  `fprintf`, `fwprintf`, and `fputs` log a dropped write, `freopen` abandons the
  reopen when the old stream cannot be closed, and `RC` reports a truncated
  `.res` instead of leaving a partial file for the next build step to link.
- A Winsock failure names itself. `WSAGetLastError`/`WSASetLastError` were
  stubs that always returned or discarded 0, so a refused connection, an
  unreachable host, and a bad argument were the same `SOCKET_ERROR` to the
  guest. Every failing socket call now records the Winsock code its host errno
  maps to, `send` on a target without real sockets reports failure instead of
  claiming the bytes went out, and a loadable module that is shorter than its
  own size table is rejected at load rather than parsed from an uninitialized
  buffer.
- The guest argv array is read as 32-bit pointers on a 64-bit host (x86_64 and
  wasm64) rather than as host-width values, which on wasm64 straddled the array
  elements and gave the guest a wrong command line. The host stack range is read
  from a streamed `/proc/self/maps`, so it no longer depends on the `[stack]`
  mapping fitting in one read.
- A JIT block cache entry is reused only while the guest bytes at its entry EIP
  are the bytes it was compiled from, so a guest that patches its own code, or a
  region that is unmapped and remapped at the same address, no longer runs a
  stale translation. A module already mapped is reused when a later
  `LoadLibrary` names it as a path (`bin/GAME.DLL` finds `game.dll`), so one
  file no longer gets two module bases with separate writable data.
- Keyboard state, pointer deltas, the timer table, and the web UI's socket sends
  are taken under their locks, so a second GUI thread or a web command cannot
  read a half-rewritten keyboard map, lose a mouse delta, or race the cached
  dialog JSON.
- The Win32 thread registry, the sync-object table, the `GetProcAddress` cache,
  the command line, and the child-process table are read and written under
  their own locks, and a child slot stays reserved across the host `spawn` that
  the mutex cannot cover. A guest with two threads calling `CreateProcess`,
  `GetProcAddress`, `GetCommandLineA`, or waiting on a synchronization object
  no longer has two calls claim the same slot, read a half-published thread or
  object entry, or receive a command line pointer that a racing thread has
  already freed.

### 0.2.0 (2026-09-18)

#### Breaking build and runtime requirements and migration

- Zig **0.16.0** replaces **0.15.2** as the minimum toolchain. Upgrade Zig before
  rebuilding; the source now uses the 0.16 process and I/O APIs.
- Empty or unknown `ZINE_LOG_LEVEL` values now stop native and WASI startup
  with status 2, including `--help` and `--version`. At `v1`, native builds
  silently ignored invalid values and WASI ignored the variable entirely.
  Unset it to retain the default, or use `fatal`, `error` (alias `err`), `warn`,
  `info`, or `trace`. Replace empty assignments and unsupported values such as
  `debug` in launch scripts and runtime environment settings. WASI now honors
  valid levels too; unset the variable to retain its previous unfiltered logs.
- For the native FLTK GUI, use `zig build -Darch=x86_64 -Dfltk` instead of the
  old x86 `zig build -Dfltk` recipe, then run `zig-out/bin/zine.x86_64 --fltk`.
  Guest executables remain 32-bit Windows PEs.
- WASI guest heap reservations increase from 32 MiB to 512 MiB for the main
  executable and from 16 MiB to 128 MiB for each spawned child. Hosts with
  memory limits sized for `v1` can now fail to load the same guest. Raise the
  runtime's memory allowance to cover these reservations plus PE images,
  stacks, and runtime overhead; the module's 2 GiB maximum is unchanged.

#### Security fixes and migration

- Guest file operations, library loading, and child-process launching now
  normalize C-drive parent-directory components within `drive_c/` instead of
  passing them through to the host filesystem. Relative paths resolve against
  the virtual working directory. Move required guest files under `drive_c/`
  and update guest paths rather than relying on traversal above the drive root.
  This is path normalization, not a guest sandbox: host-path access remains
  available through other mappings.
- The native web UI now rejects WebSocket requests with foreign `Origin`
  headers with HTTP 403. Previously, any browser origin could connect. Open
  the UI at `http://127.0.0.1:1995`, `http://localhost:1995`, or
  `http://[::1]:1995`; browser frontends on another hostname, scheme, or port
  are no longer accepted. Non-browser clients without an Origin header remain
  accepted; the origin check is not authentication.

#### Added

- Native x86_64 FLTK support and expanded Win32 controls and common dialogs.
- Per-application `registry.toml` overrides with `app:<MODULE>:<KEY>` sections.
  Existing global sections remain usable; overrides take precedence for the
  matching executable basename.
- `GetDateFormatA` and `GetTimeFormatA`, with DateTimePicker controls seeded
  from the clock.
- Folder selection in open and save dialogs.
- Precompressed Web UI assets and ETag revalidation for unchanged files.

#### Fixed

- `--help`/`-h` and `--version`/`-v` once again write to stdout on WASI and
  `zine-host`, preserving shell capture and piping after the Zig migration.
  Native informational commands no longer attempt guest memory setup or emit
  null-page mapping warnings. Invalid options still return status 2 on stderr.
  Failed writes to stdout now return status 1 instead of silently succeeding;
  scripts must handle output errors when redirecting these commands.
- `zine-host` now returns status 1 for unrecognized traps escaping WASM `_start`
  and propagates recognized WASI `proc_exit` codes in the range 0–255. At `v1`,
  both traps and nonzero guest exits could return host status 0. Scripts using
  `set -e` or `&&` now stop on these failures; handle the nonzero status and
  check stderr rather than treating incomplete guest output as success.
- Win32 `MulDiv` rounds to nearest instead of truncating, and `lstrcmpiW`
  preserves non-ASCII UTF-16 units rather than truncating them to bytes.
- TLS allocation and thread-value access are serialized.
- x86 shift instructions preserve carry flags.
- Decode cache entries are matched against the full instruction bytes.
- Pre-1970 file timestamps are preserved.
- Non-ASCII UTF-16 registry names and menu labels are no longer truncated to
  ASCII bytes.
- `FlushFileBuffers` reports host sync failures instead of returning success.
