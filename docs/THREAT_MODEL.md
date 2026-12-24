# Threat model

Last reviewed: 2026-12-11, against commit `518abc3` (HEAD). Owner and review cadence
are organizational and are not recorded here.

The host process loads and runs untrusted 32-bit Windows PEs. Treat the guest,
anyone who can reach the native web UI, and anyone who can influence the host
environment or guest input files as attackers. Zine has no accounts or tenant
boundary. The optional web UI is its only network service.

## Risk-ranked summary

| Rank | Risk | Why it is this high | State |
|---|---|---|---|
| 1 | Guest code runs with the host's privileges and can read and write the host filesystem and network | `Z:\` maps to the host root and absolute POSIX paths normalize anchored at `/` (`src/path_utils.zig:452`, `src/path_utils.zig:475`, `src/path_utils.zig:506`); Winsock opens real sockets (`src/win32/ws2_32/winsock.zig:309`, syscall wrapper `src/win32/ws2_32/winsock.zig:151`) | by design, documented, not a sandbox |
| 2 | Native web UI is unauthenticated and can launch a guest, read files, and set the clipboard | every client that connects is trusted; the only checks are `Host` (`src/gui/web_ui.zig:791`, `src/config.zig:129`) then `Origin` (`src/gui/web_ui.zig:772`, `src/config.zig:99`) on the WebSocket upgrade (`src/gui/web_ui.zig:836`), a missing `Host` is refused and a missing `Origin` is accepted (`src/gui/web_ui.zig:791`, `src/gui/web_ui.zig:772`); any non-browser client can send a matching `Host`; the default bind is loopback (`src/config.zig:19`, `src/config.zig:20`) | mitigated only by the bind address and the `Host`/`Origin` checks (`04efddd` added `Host`; missing-`Host` refusal added since `243a1cd`, §7); concurrent WebSocket clients capped at 8 (`src/gui/web_ui.zig:42`), handler threads capped at 16 (`src/gui/web_ui.zig:48`, `src/gui/web_ui.zig:322`) |
| 3 | ~~A guest can make a spawner read an arbitrary host file through a response-file argument~~ — narrowed in `9ec7397` | both spawners now anchor `@path` in `drive_c/` via `toHostPath` (`src/win32/msvcrt/process.zig:709`, `9ec7397`); the operator-argv trace read does the same (`src/main.zig:580`, `9ec7397`). An absolute POSIX or `Z:` name still reaches the host root via that anchor, as in rank 1 | read side effect only; no longer a CWD-relative host-file read |
| 4 | Guest-controlled input reaches executable mappings; loader file is capped, zero `SizeOfImage` refused, asset allocations bounded per item and (for lazy D3D8/desktop icons) before allocation | `Module.load` refuses files past the 512 MiB loader cap and the u32 address-space bound before allocation (`max_pe_file_bytes`, `src/loader/module.zig:49`, check `src/loader/module.zig:172`, `a83d47a`) and refuses a zero `SizeOfImage` instead of panicking in mmap sizing (`src/loader/module.zig:216`, `91fcd24`, test `src/loader/module.zig:1114`); icon payloads cap at 64 KiB (`src/loader/icon_parser.zig:55`); D3D8 textures cap at 2048px edge and buffers at 64 MiB (`src/win32/d3d8.zig:172`, `src/win32/d3d8.zig:176` in `max_texture_bytes`/`max_buffer_bytes` at `src/win32/d3d8.zig:184`/`src/win32/d3d8.zig:176`), and the lazy `resourceData` path refuses a surface length past both caps before allocating (`src/win32/d3d8.zig:944`, `6634996`); desktop-icon re-encode caps at 64 KiB (`src/gui/pe_icon.zig:16`, checked `src/gui/pe_icon.zig:115`, `6634996`); owned DIBs cap per bitmap and in aggregate (`src/win32/gdi32/state.zig:350`, §1) | bounds checks exist; a 512 MiB PE still allocates whole; per-caller repeats of capped assets are not quota-accounted beyond the DIB aggregate |
| 5 | Shared host state is mutated from the guest and from web clients without a lock | the mapping, find-handle, wide-conversion, atom, class, menu, env, registry-value, INI-read/write, modal-dialog, module, window-info, hwnd-text, dialog-control-text, listbox/progress/up-down/dtp/tooltip/control-class tables and the cursor counter now lock, copy out, or atomically publish (`d385b94`, `37166de`, `986a613`, §5; INI read-modify-write serialized and published atomically, `a83d47a`, §1) | closed for the tables above; per-hwnd field writes after a slot claim remain per-call (a guest callback must never run under the spinlock) |
| 6 | ~~A `304 Not Modified` asset response omits `Content-Security-Policy`~~ — closed in `3677f18` | `respondNotModified` now repeats the policy (`src/gui/web_ui.zig:1826`); error responses also carry the full header set (`src/gui/web_ui.zig:472`, applied at `src/gui/web_ui.zig:479`) | fixed; retained as history |
| 7 | ~~Guest dialog text parsed as HTML in web UI~~ — closed in `7a4d54b` | string dialog content becomes a text node, never `innerHTML` (`src/gui/app.js:655`); title also via `setGuestText` (`src/gui/app.js:643`, defined `src/gui/app.js:958`) | fixed; retained as history |
| 8 | ~~`CreateProcessA` forwards host loader variables a guest `putenv` set~~ — closed in `9ec7397` | both spawners now drop host loader/runtime variables (prefix set `LD_`/`DYLD_`/`MALLOC_`/`GLIBC_`/`PYTHON`/`PERL`/`RUBY`/`_JAVA`/`GIT_`/`SSL_`/`OPENSSL_` etc. plus named exacts incl. `GCONV_PATH`, `src/win32/shared.zig:344`, widened since `9ec7397`; kernel sites `src/win32/kernel32/process.zig:1260`, `src/win32/kernel32/process.zig:1270`; MSVCRT sites `src/win32/msvcrt/process.zig:826`, `src/win32/msvcrt/process.zig:840`) | fixed; retained as history. Non-loader host variables still pass (§2). Inherited operator `ZINE_*` entries are also hidden from the guest enumeration blocks (PEB/`envp`, `d6494e1`): `guestEnvEntryHidden` (`src/win32/msvcrt/state.zig:41`, re-export `src/win32/msvcrt.zig:24`) skips them unless the guest overrode the name, applied when the loader builds both copies (`src/main.zig:666`, `src/main.zig:691`); named reads already stripped them since `2bec45e` |
| 9 | A guest can write a host INI through `WritePrivateProfileString*`/`WritePrivateProfileSection*` | `writePrivateProfileValue` (`src/win32/kernel32/profile.zig:537`) and the Section writer (`src/win32/kernel32/profile.zig:722`) write the guest-named file as an idempotent upsert/delete over the 16 KiB scratch buffer (`src/win32/kernel32/profile.zig:21`, `c97b40e`; `parseIniInt` `src/win32/kernel32/profile.zig:176`, `5a983c5`; a file past the cap is refused whole on rewrite (`ee57728`); publish is an exclusive `.zine-tmp` file renamed over the target under `ini_buf_mutex`, not a truncate of the live file (`rewriteIniFileLocked`, `src/win32/kernel32/profile.zig:495`, `a83d47a`; `35c5614` added the Section writer) | by design, same trust as rank 1; no `Z:\` spelling needed; cross-process writers are not serialized (in-process mutex only) |
| 10 | ~~Web UI upgrade accepted a forged or missing `Host` header~~ — closed in `04efddd`, missing-header refusal since `243a1cd` | `hostAllowed` (`src/gui/web_ui.zig:791`) delegates to `src/config.zig:129` (`hostHeaderEql` `src/config.zig:144`): a present `Host` must match the bound host and port exactly (case-folded name, exact port digits) or, on a loopback bind, a loopback alias; a missing `Host` returns false and the upgrade is refused (`src/gui/web_ui.zig:791`, test `src/gui/web_ui.zig:3007`). `Origin` absent still returns true (`src/gui/web_ui.zig:772`). Refusals log `host not allowed` (`src/gui/web_ui.zig:836`, `04efddd`) | fixed for DNS-rebinding/`Host`-pinning pages and header-stripping clients; a direct non-browser client can still send the bound host as `Host` and no `Origin` — rank 2 stands |

## 1. Attack surface inventory

Entry points that accept data from outside the process:

- **The guest PE.** `src/main.zig:105` takes the positional path, and
  `src/loader/registry.zig:308` loads it through
  `src/loader/module.zig:152`, which refuses a file past the 512 MiB loader
  cap before reading it whole (`src/loader/module.zig:49` cap,
  `src/loader/module.zig:172` check, `a83d47a`) and refuses a zero
  `SizeOfImage` (`src/loader/module.zig:216`, `91fcd24`). The bytes are
  untrusted: headers, import names, resources, and the code itself.
- **Batch scripts.** `src/bat.zig:173` (`parseFile`) reads a `.bat` up to
  10 MiB (`src/bat.zig:185`) and `src/bat.zig:220` (`runScript`) interprets
  it into an argv the emulator then executes. Only a whole command word
  counts as the `echo`/`rem` keyword (`src/bat.zig:228`, `069d197`), so
  `remark.exe` stays a program rather than a comment. A `CALL` target is
  script (guest) text and is anchored in `drive_c/` via `toHostPath`, not
  resolved against the host working directory (`src/bat.zig:293`,
  `src/bat.zig:301`, `9ec7397`); `parseFile` keeps its host-path
  contract only for the operator's own `.bat` argument.
- **Host CLI and environment.** `src/main.zig:105` walks argv before any
  guest runs. `src/config.zig:265` (`known_env_vars`) names the `ZINE_*`
  variables a run reads; `src/config.zig:318` (`warnUnknownVars`) warns on
  a `ZINE_*` name it does not recognize rather than honoring it (the
  default stands; startup does not fail). `src/log.zig:501` reads
  `ZINE_LOG_LEVEL`. `src/fuzz/seed.zig:20` reads `ZINE_FUZZ_SEED`, reached
  only from the fuzz harness (`src/fuzz_main.zig:139`), not from a `zine`
  run.
  The pre-config scan honours `-o`/`--output` only before the target
  positional (`src/clispec.zig:130`): a guest argument after the target
  is not consumed as a host output mode (`069d197`).
- **The updater.** `zine update` (`src/update.zig`) is the only code that
  makes outbound requests on the operator's behalf, and only when named as the
  command; no guest reaches it. It accepts `https` on port 443 of
  `github.com`, `api.github.com` and `*.githubusercontent.com`, redirects
  included (`trustedUri`), bounds the size of each download and the total time,
  and installs an archive only when its SHA-256 matches the release's
  `SHA256SUMS`. The sums come from the same release, so they catch a damaged
  download, not a compromised release: trust rests on the GitHub account.
  `GITHUB_TOKEN` goes to `api.github.com` alone. The tar reader is fuzzed
  (`src/fuzz/update.zig`).
- **The native web UI.** `serverLoop` (`src/gui/web_ui.zig:275`) binds
  from `config.web_server`, which defaults to `127.0.0.1:1995`
  (`src/config.zig:19`, `src/config.zig:20`). One thread serves each
  connection; `handleClientInner` (`src/gui/web_ui.zig:801`) serves static
  assets and the `/ws` upgrade.
  The `/ws` upgrade is gated in order: `Host` (`src/gui/web_ui.zig:836`),
  `Origin` (`src/gui/web_ui.zig:841`), method, upgrade-requested, then the
  client cap (`src/gui/web_ui.zig:859`); a present `Host` must match the
  bound host/port or a loopback alias (`hostAllowed`,
  `src/gui/web_ui.zig:791`; predicate `src/config.zig:129`), and a present
  `Origin` must match the bound origin (`src/gui/web_ui.zig:772`,
  predicate `src/config.zig:99`); a missing `Host` is refused and a
  missing `Origin` is allowed (`src/gui/web_ui.zig:791`,
  `src/gui/web_ui.zig:772`, §2). Static (non-`/ws`) requests carry neither
  check (`src/gui/web_ui.zig:801`).
  Concurrent WebSocket clients are capped at 8 (`src/gui/web_ui.zig:42`,
  enforced at `src/gui/web_ui.zig:859`); concurrent handler threads are
  capped at 16 (`src/gui/web_ui.zig:48`, enforced at
  `src/gui/web_ui.zig:322`), which bounds slow-loris and connect-rate
  thread exhaustion but not per-connection message rate. Messages are
  dispatched in `dispatchSocketMessage` (`src/gui/web_ui.zig:1147`):
  `command`, `open_file` (`src/gui/web_ui.zig:1184`),
  `browse_directory` (`src/gui/web_ui.zig:1219`), `launch`
  (`src/gui/web_ui.zig:1226`), `text_sync`, and `clipboard_sync`
  (`src/gui/web_ui.zig:1384`), among others.
  Common-dialog builders were split to `src/gui/dialogs.js` in `6e0026b`,
  loaded on first dialog use (`src/gui/app.js:535`: chunk state and queue
  in `queueDialogMessage`, `/dialogs.js` load at `src/gui/app.js:585`);
  they are a declared digested asset (`src/gui/web_asset_paths.zig:57`),
  and `dialogs.css` joined alongside (`src/gui/web_asset_paths.zig:63`,
  loaded at `src/gui/app.js:556`), so the static gate covers them like
  every other asset. The digested includeFiles path is the only
  shipped document (`document_option` deleted in `b42821b`; the
  `index.html` fetch is at `src/gui/web_ui.zig:959`). The bare-sibling fallback (`dial`+`ogs.js`,
  `src/gui/app.js:587`, `dialogSiblingUrl`) covers a checkout or test page serving `app.js`
  by source path where the digested URL does not exist; only a second
  load failure drops the queue and says so in the status line. The
  guest-control stylesheet followed the same pattern (`4242656`):
  `controls.css` (`src/gui/web_asset_paths.zig:70`) loads on first
  guest control (`ensureControlsCss`, `src/gui/app.js:72`, href at
  `src/gui/app.js:89`) with its own budget ceiling
  (`budget_controls_css`, `src/gui/web_ui.zig:2573`), deferred off the
  critical path like `dialogs.css`. Guest-control builds and fills now
  chain on one queue (`queueControlsBuild`/`queueControlsFill`,
  `src/gui/app.js:55`/`src/gui/app.js:66`) so a fill sent behind its
  `show_controls` is not dropped while the sheet is still loading;
  once the sheet has landed they run inline. A sheet failure resolves
  the wait and the controls open with base styles — availability over
  an unstyled-but-present control, no markup is parsed from the guest.
- **Guest filesystem calls.** `src/win32/host_io.zig:30` and
  `src/win32/posix_fs.zig:331` turn a guest path into a host
  `open`. `GetPrivateProfileString*` reads an INI the guest names
  through `host_io.open` (`src/win32/kernel32/profile.zig:446`,
  `src/win32/kernel32/profile.zig:123` via `readIniValueInto`
  `src/win32/kernel32/profile.zig:111`), capped at the 16 KiB scratch
  buffer (`src/win32/kernel32/profile.zig:21`).
  `WritePrivateProfileString*` (`stub_WritePrivateProfileStringA`
  `src/win32/kernel32/profile.zig:571`) and
  `WritePrivateProfileSection*` (`src/win32/kernel32/profile.zig:722`,
  `35c5614`)
  write the same guest-named file as an idempotent upsert/section-delete
  over the 16 KiB scratch buffer (`c97b40e`, §6); INI integer values now
  parse by prefix and the wide twins are served (`5a983c5`, `parseIniInt`
  `src/win32/kernel32/profile.zig:176`). Concurrent guest-thread reads
  (and now writes) serialize on `ini_buf_mutex` and copy the value out
  before returning (`src/win32/kernel32/profile.zig:16`,
  `src/win32/kernel32/profile.zig:112`, `986a613`; write path
  `src/win32/kernel32/profile.zig:537`). Since `ee57728` a rewrite of a
  file past the 16 KiB cap is refused whole (`src/win32/kernel32/profile.zig:478`),
  so the over-cap tail cannot be silently deleted by the upsert. Since
  `a83d47a` the publish is atomic: `rewriteIniFileLocked`
  (`src/win32/kernel32/profile.zig:495`) writes an exclusive
  `<file>.zine-tmp` and renames it over the target; a crash mid-write
  leaves the live file intact, and concurrent guest threads cannot
  interleave a read-modify-write. Cross-process writers are still not
  serialized.
- **Guest process and library loading.** `src/win32/kernel32/process.zig:181`
  (`LoadLibraryA`) loads a DLL from a guest path. `CreateProcessA`
  (`src/win32/kernel32/process.zig:1026`) spawns a child `zine`, capped at
  16 live children (`src/win32/kernel32/process.zig:885`, `reserveChildSlot`
  `src/win32/kernel32/process.zig:934`) and, on native
  Linux, as its own process-group leader (`pgid = 0` at
  `src/win32/kernel32/process.zig:1349`, `243a1cd`, §5). MSVCRT
  `spawnvp` (`src/win32/msvcrt/process.zig:578`) spawns through the
  native exec path (Linux `fork`/`execve` at
  `src/win32/msvcrt/process.zig:911`); its Linux path sets no new group
  (`243a1cd`, §5).
- **Guest assets (graphics/icons).** Icon payloads refuse past 64 KiB
  (`max_icon_bytes`, `src/loader/icon_parser.zig:55`, check
  `src/loader/icon_parser.zig:78`; the FLTK bridge re-checks before its
  fixed decode buffer, `src/gui/fltk_ui.zig:500`). D3D8 texture creation
  refuses past a 2048px edge (`src/win32/d3d8.zig:172`, `validTextureSize`
  `src/win32/d3d8.zig:700`) and buffer locks past 64 MiB
  (`src/win32/d3d8.zig:176`); the lazy surface path now refuses a
  guest-declared length past both caps before allocating
  (`resourceData`, `src/win32/d3d8.zig:944`, `6634996`). The eager
  surface path is renderer-frame sized, not guest-declared:
  `surfaceBufferBytes` (`src/win32/d3d8.zig:186`) derives the need
  from the current frame dimensions, capped at `framebuf_bytes`;
  `ensureSurfaceBuffer` (`src/win32/d3d8.zig:575`) grows or fails
  (`false` keeps the old buffer, allocation failure included), and
  `Present`/`Clear` refuse with `D3DERR_INVALIDCALL` while the
  buffer is too small instead of silently presenting a stale frame
  after a grow (callers `src/win32/d3d8.zig:595`,
  `src/win32/d3d8.zig:630`, `feb7f3f`) — an integrity fix, not a new
  guest-sized quota. DirectDraw display modes cap the edge:
  `SetDisplayMode` rejects zero or past-4096px width/height with
  `DDERR_INVALIDPARAMS` (`src/win32/ddraw.zig:576`, `feb7f3f`),
  keeping the old mode instead of poisoning later `Present` calls.
  GDI blits step by the 4-byte-padded DIB row stride
  (`dibStride`, `src/win32/gdi32/drawing.zig:11`; use
  `src/win32/gdi32/drawing.zig:70`) — a skew/render-correctness fix
  (`feb7f3f`), not a quota: the per-bitmap and aggregate DIB caps
  below still govern how much host memory a blit can touch. The web
  Desktop listing is a second icon entry point: `build`
  (`src/gui/desktop_icons.zig:15`) scans `drive_c/Desktop` and re-encodes
  each `.exe` icon via `extractIconBase64` (`src/gui/pe_icon.zig:20`),
  capped at 64 KiB before allocation (`src/gui/pe_icon.zig:16`, checked
  `src/gui/pe_icon.zig:115`, `6634996`); a missing Desktop now sends an
  empty listing (`src/gui/desktop_icons.zig:24`, `5a152de`). GDI owned
  DIBs refuse past 256 MiB per bitmap (`src/win32/gdi32/state.zig:350`)
  and past 256 MiB in aggregate (`src/win32/gdi32/state.zig:160`, charged
  in `registerDib` `src/win32/gdi32/state.zig:281`, `a83d47a`). These
  bound one allocation (and, for DIBs, the owned total); repeating a
  capped request is still possible up to the aggregate/host limits.
- **Guest timers and WASM heap.** `timeSetEvent` spawns one native
  thread per timer (`mmTimerThread`, `src/win32/winmm/multimedia.zig:166`,
  spawn `src/win32/winmm/multimedia.zig:345`); a killed thread whose slot
  is reissued now exits promptly by generation check instead of pinning
  its slot (`src/win32/winmm/multimedia.zig:177`, `31bc8bc`). On WASM,
  `HeapFree` returns the win32 header block to the guest heap at the
  correct offset/size (`src/win32/kernel32/mem.zig:466`, `1c91670`);
  freeing at the wrong offset previously leaked every block until the
  guest heap exhausted (availability, not disclosure).
- **Guest networking.** `src/win32/ws2_32/winsock.zig:309` exposes
  `socket`, `bind`, `listen`, `accept`, and `connect` as raw host syscalls;
  the syscall wrapper is `src/win32/ws2_32/winsock.zig:151` (sockets are
  `SOCK_CLOEXEC` at `src/win32/ws2_32/winsock.zig:152`, so they do not
  survive into a spawned child). `gethostbyname`
  (`src/win32/ws2_32/winsock.zig:969`) does real native DNS resolution.
  No allowlist, no egress policy.
- **Guest registry writes.** `RegSetValueEx*`/`RegSetValue*` now store into
  a bounded in-memory table, 256 values (`MAX_GUEST_REG_VALUES`,
  `src/win32/advapi32/registry.zig:316`, table `src/win32/advapi32/registry.zig:330`),
  under `registry_mutex` (`src/win32/advapi32/registry.zig:189`); they do
  not write host files. The table is per-process: a rerun starts empty.
- **The WASI host.** On wasm the same entry points exist, but filesystem
  reach is bounded by the host's preopens (`src/path_utils.zig:83`,
  `src/path_utils.zig:101`).
- **The fuzz harness.** `src/fuzz_main.zig:147` (`isSerial`) splits targets by
  thread-safety: `path` and `registry_lookup` run serially while the rest
  run in a CPU-sized pool (`isSerial`, `src/fuzz_main.zig:147`,
  `c10fccc`); the pool also carries
  `config_origin`, `text_conv`, `ini`, and `json_escape` harnesses
  (`src/fuzz_main.zig:101`, `ac52001`; `src/fuzz_main.zig:100`, `ac52001`;
  `src/fuzz_main.zig:102`, `cf2f062`;
  `src/fuzz_main.zig:103`, `0abbd85`), the last holding the guest-text
  JSON escapers to one decoded contract (§5); so a harness touching
  process-wide state must be named serial or it shares state with the
  pool. Two further pooled harnesses joined since (`4d5580d`):
  `wide_printf` (printf terminator/width contract,
  `src/fuzz_main.zig:104`, `src/fuzz/replay.zig:311`) and `datetime`
  (calendar/format contract, `src/fuzz_main.zig:105`,
  `src/fuzz/replay.zig:315`). Two more joined in `b5f2b01`: `demangle`
  (MSVC demangler scratch-compose contract over guest-chosen names,
  `src/fuzz_main.zig:106`, `src/fuzz/demangle.zig:1`) and `web_path`
  (static-asset path gate over raw request targets,
  `src/fuzz_main.zig:107`, `src/fuzz/web_path.zig:1`). Since `a83d47a`
  `ini_write` (`src/fuzz_main.zig:108`, replay
  `src/fuzz/replay.zig:322`) holds the atomic INI publish contract, and
  an `export` lookup harness over raw image bytes joined the suite
  (`src/fuzz_main.zig:91`); since `91fcd24` a `registry_lookup`
  harness joined as the second serial target (`isSerial`,
  `src/fuzz_main.zig:148`); the suite is 25 targets
  (`src/fuzz_main.zig:84`).

Inputs the code treats as trusted that arrive from outside:

- **Request headers.** `Host` (`src/gui/web_ui.zig:791`) and `Origin`
  (`src/gui/web_ui.zig:772`) are checked in that order on the upgrade
  (`src/gui/web_ui.zig:836`; `Host` check added in `04efddd`); a missing
  `Host` is refused (`hostAllowed` returns false with no header,
  `src/gui/web_ui.zig:791`, test `src/gui/web_ui.zig:3007`, added since
  `243a1cd`) while a missing `Origin` is accepted (`originAllowed`
  returns true with no header, `src/gui/web_ui.zig:772`). `Host` is
  refused when it is not the bound host plus
  configured port, or (on a loopback bind) a loopback alias with that
  port (`src/config.zig:129`); `Origin` is refused when it is not the
  bound origin (`src/config.zig:99`). No header is authenticated.
  `Accept-Encoding`
  only selects a precompressed body.
- **Filenames.** A guest path is translated, not authorized. `toHostPath`
  (`src/path_utils.zig:452`) sends `Z:` to `/` (`src/path_utils.zig:475`)
  and normalizes an absolute POSIX path anchored at `/`
  (`src/path_utils.zig:506`): `.`/`..`/`//` no longer pass through
  verbatim (`11bdb62`), so `/drive_c/x/../../etc/passwd` resolves to
  `/etc/passwd` rather than escaping `drive_c/` unresolved — the POSIX
  spelling still names any host path, it just cannot smuggle `..`
  segments past the anchor.
- **Child arguments.** Both spawners insert `--` before the spawned PE
  path, so a guest-chosen path or tail cannot be re-parsed as host
  options (`src/win32/kernel32/process.zig:1139`,
  `src/win32/msvcrt/process.zig:661`). The tail itself is forwarded; the
  kernel spawner's argv array is 16 (`src/win32/kernel32/process.zig:1135`).
  `SearchPathA` probes candidates through `toHostPath` so a guest name
  is anchored in `drive_c/` (or the host root for `Z:\`) instead of
  resolving verbatim against the host working directory
  (`src/win32/kernel32/file.zig:1038`, `9ec7397`); `SearchPathW` narrows
  the wide inputs and runs the narrow search, widening the hit
  (`src/win32/kernel32/file.zig:1182`, registered at
  `src/win32/kernel32.zig:398`). Wide named-object twins now narrow
  instead of reading UTF-16 as CP1252: `RemoveDirectoryW`
  (`src/win32/kernel32/path.zig:340`, registered `src/win32/kernel32.zig:408`,
  `7de37cb`), `CreateFileMappingW` (`src/win32/kernel32/file.zig:1957`,
  registered `src/win32/kernel32.zig:93`) and `OpenFileMappingW`
  (`src/win32/kernel32/file.zig:1944`, registered
  `src/win32/kernel32.zig:484`, backed by `stub_OpenFileMappingA` at
  `src/win32/kernel32/file.zig:1925`). Named kernel objects fold case/NFD
  (`eqlIgnoreCaseName` `src/text_utils.zig:264` via `findByNameLocked`
  `src/win32/kernel32/sync.zig:321`, `7de37cb`); `truncateUtf8`
  (`src/text_utils.zig:122`) now rejects overlong/surrogate heads by
  re-validating each accepted prefix (§5).

Surface added by build and deployment:

- `-Dexternal-stubs` makes the loader search `<exe>/dll` for stub DLLs
  (`src/runner.zig:86`). A stub planted there runs as the host.
- `-Dfltk` links a native GUI backend (`src/gui/renderer.zig:18`). It
  adds no network listener.
- `zig build sbom` emits a CycloneDX inventory (step at `build.zig:1319`,
  generator `addSbom` at `build.zig:1045`). It is a record of what shipped,
  not a control. Path reproducibility is named on the shipped artifacts:
  `prefixMapFlags` (`build.zig:433`) is applied to the combined
  native-exe compile (`build.zig:533`) and to `zine-host`'s compile
  options (`build.zig:1834`), mapping checkout paths out of recorded
  paths (`3a344cc` fixed the earlier inert link-step flags; the
  generation-time hardening is now on the Zig object — `stack_protector`
  and `_FORTIFY_SOURCE=2` at `build.zig:1654`, while the `cc` link keeps
  only `-pie`, full RELRO/BIND_NOW, and non-exec stack at
  `build.zig:1653`), so a build host path is not disclosed in the artifact.
- The gate's Python toolchain. `tests/check.sh:130` pins `python3` exactly
  in `.python-version` and refuses any other interpreter. CI provisions
  the environment with `uv venv` using the commit-pinned
  `astral-sh/setup-uv` action. `PYTHONHASHSEED=0` and
  `PYTHONDONTWRITEBYTECODE=1` are pinned in the gate (`tests/check.sh:34`)
  and CI (`.github/workflows/ci.yml:34`). PyYAML, which parses the
  workflow, is pinned in `tests/requirements.txt` with sha256 hashes
  beside `websocket-client`, installed in CI from that manifest with
  `--require-hashes`, and version-checked by the gate — refused at any
  other version by its preflight (`tests/check.sh` `check_scripts`) — a
  recorded gate input, not a
  control over shipped artifacts. The same pinning now covers the gate's
  `shellcheck` and `readelf`/binutils: CI installs SHA-512-verified pinned
  `.deb` archives (`.github/workflows/ci.yml:250`, `a636a22`) and
  `tests/check.sh:156` refuses any other installed package version, read
  from the install step's `version=` lines; `libfltk1.3-dev` joins them
  the same way (`.github/workflows/ci.yml:219`, `a636a22`). CI bounds uv requests with
  `UV_HTTP_TIMEOUT=30` and `UV_HTTP_RETRIES=2`. Since `efaaca8` the
  `shellcheck`/`binutils` `.deb` downloads carry the same 30-second
  timeout and two retries (`.github/workflows/ci.yml:260`,
  `.github/workflows/ci.yml:266`); the gate's required-tool list now
  names `head` and `dpkg-query`, which its version checks already used
  (`tests/check.sh:39`, `efaaca8`, `3b7aaf9`). Since `4c68c51` a host
  without `dpkg-query` (Arch, Fedora, Alpine) is checked against the
  tools' own upstream version lines with the Debian patch revision
  stripped, instead of failing with every version reading as none
  (`tests/check.sh:179`, `tests/check.sh:166`); building for a target
  with no platform backend now fails at compile time naming the
  supported hosts (`src/platform.zig:1`, `4c68c51`) instead of
  selecting the Linux x86 backend and failing later. Since `4be65f3`
  the gate pins `ZIG_GLOBAL_CACHE_DIR`/`ZIG_LOCAL_CACHE_DIR` inside the
  gitignored `.zig-cache/` (`tests/check.sh:60`), so an ambient or
  poisoned `~/.cache/zig` cannot change what a gate build reuses; a
  caller that sets either explicitly keeps its value. Dependency-
  update proposals arrive as reviewable pull requests, never as silent
  drift: Dependabot proposes weekly `github-actions` and `pip`
  (directory `/tests`) updates, capped at five open pull requests each,
  and merging still requires re-deriving the pip hashes in
  `tests/requirements.txt` and re-checking the SBOM pins in `build.zig`
  (`.github/dependabot.yml:1`, `631c447`). The SBOM now also names the
  linked Wasmer version from its preflighted header triple and fails
  configure when that triple does not parse (`build.zig:1396`,
  `build.zig:115`, `631c447`), and the gate's `check_sbom` step verifies
  the generated inventory including that triple (`tests/check.sh:1062`,
  `631c447`). The gate's `check_tests` step walks
  the static import graph from `src/test_root.zig` and fails on any
  tracked test-bearing source it does not reach, so a new test file
  nobody imports cannot pass silently (`tests/check.sh:944`, `850dbe7`).

## 2. Trust boundaries and data flow

**Operator to process.** The operator chooses the PE, the argv, and the
environment. `src/config.zig:265` validates shape (an address literal, a
non-zero port, a numeric clock) and rejects a malformed value; an unknown
`ZINE_*` name is warned about and ignored (`src/config.zig:318`). Nothing
here authorizes the operator against anyone else; the operator is the
trust root.

**Guest to host.** The transition where authority grows. Guest code
executes inside the host address space, and a stub call runs with the
host's uid, file descriptors, and network. On native targets guest
addresses are host addresses (`src/loader/env.zig:392`); that translation
is a correctness boundary, not a privilege boundary. There is no seccomp,
no namespace, and no drop of credentials. `src/platform/native.zig:1310`
sets `PR_SET_NO_NEW_PRIVS` on x86_64 Linux, which stops a later privilege
gain; it does not reduce the privileges the process already holds.

**Browser to web UI.** `hostAllowed` (`src/gui/web_ui.zig:791`, gate
`src/config.zig:129`) runs before `originAllowed` (`src/gui/web_ui.zig:772`,
gate `src/config.zig:99`) on the `/ws` upgrade (`src/gui/web_ui.zig:836`);
static asset requests carry neither check. Each compares against the
bound host and configured port (loopback bind also accepts the loopback
aliases). A missing `Host` is refused; a missing `Origin` is accepted
(HTTP/1.0 and non-browser clients). A web client that passes can do everything the
message list above allows, including `launch`.

**Web UI to guest.** `open_file` (`src/gui/web_ui.zig:1208`), `launch`
(`src/gui/web_ui.zig:1230`), and `browse_directory`
(`src/gui/web_ui.zig:1222`) are confined to `drive_c/` by
`virtualPathToDriveC` (`src/path_utils.zig:364`) and handed to
`deliverLaunch` (`src/gui/web_ui.zig:439`). The other message types
write shared renderer state that the guest later reads.

**Guest to host filesystem.** `toHostPath` (`src/path_utils.zig:452`) is
the single translation point. `C:` is anchored inside `drive_c/` so a
lexical `..` cannot escape it (a symlink inside `drive_c/` still
resolves through the host open - no canonicalization step exists in
`src/path_utils.zig`); `Z:` is anchored at `/` (`src/path_utils.zig:475`),
which confines it to the host root and no further. An absolute POSIX
path is normalized anchored at `/` (`src/path_utils.zig:506`), so `..`
cannot escape above `/` — but `/` is the host root, so any absolute
POSIX spelling still names host files.

**Guest to host network.** `src/win32/ws2_32/winsock.zig:151` issues the
host syscall with the guest's arguments. No translation, no policy.

**Guest to spawned child.** Both spawners filter `ZINE_*`.
`CreateProcessA` (`src/win32/kernel32/process.zig:1026`) copies the host
environment minus `ZINE_*` and re-adds only the parent's effective
settings from live globals (`ZINE_LOG_LEVEL` at
`src/win32/kernel32/process.zig:1246`; tracing, profiling, `ZINE_CWD`,
and a non-default web bind at `src/win32/kernel32/process.zig:1260`,
`1887f1f`; spawn at `src/win32/kernel32/process.zig:1350`). MSVCRT
`spawnvp` (`src/win32/msvcrt/process.zig:578`) drops `ZINE_*` the same way
(`src/win32/msvcrt/process.zig:825`, `src/win32/msvcrt/process.zig:839`)
and additionally drops host loader variables by prefix — every `LD_*` /
`DYLD_*` name plus `GCONV_PATH`, case-insensitive (`isHostLoaderVar`,
`d022a12` for the MSVCRT half; prefix filter `src/win32/shared.zig:344`,
widened from a name list in `04efddd`; sites at
`src/win32/msvcrt/process.zig:826` and `src/win32/msvcrt/process.zig:840`).
Since `9ec7397` `CreateProcessA` drops the same shared prefix filter
case-insensitively at both its inherited loop and its guest-override loop
(`src/win32/kernel32/process.zig:1260`,
`src/win32/kernel32/process.zig:1270`), so a guest `putenv` of a
loader variable no longer reaches a kernel-spawned child either
(§4). The `ZINE_*` drop in both spawners folds case the same way
(`src/win32/kernel32/process.zig:1259`, `src/win32/kernel32/process.zig:1269`;
`src/win32/msvcrt/process.zig:825`, `src/win32/msvcrt/process.zig:839`;
`04efddd`). A guest-set `ZINE_CWD` or `ZINE_TRACE` therefore
cannot reconfigure the child emulator through either path; non-`ZINE_*`,
non-loader host variables still pass through both. Both spawners then
re-add the parent's deterministic-run settings to the child-process env
only — `ZINE_SEED`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`
(`src/win32/kernel32/process.zig:1283`, `src/win32/msvcrt/process.zig:848`,
`2bec45e`) — and since `1887f1f` also re-adds the parent's effective
diagnostics and bind from live globals, never guest-set strings:
`ZINE_TRACE`/`ZINE_TRACE_INSN`/`ZINE_PROFILE` presence,
`ZINE_CWD`, and `ZINE_WEB_HOST`/`ZINE_WEB_PORT` when non-default
(`src/win32/kernel32/process.zig:1260`, `src/win32/msvcrt/process.zig:824`).
Guest-visible reads strip every inherited `ZINE_*`:
`getEnvValue` (`src/win32/kernel32/process.zig:758`, strip at
`src/win32/kernel32/process.zig:779`) and `GetEnvironmentStringsA`/`W`
(`src/win32/kernel32/process.zig:1426`, `src/win32/kernel32/process.zig:1469`)
skip them, folding case, and MSVCRT `getenv`
(`src/win32/msvcrt/process.zig:965`, strip at
`src/win32/msvcrt/process.zig:1000`) does the same, so
the propagated seed is not readable as a guest variable. A guest-set
`ZINE_*` override still wins over the inherited block on its own reads.
Since `d6494e1` the enumeration copies strip the same inherited entries:
`guestEnvEntryHidden` (`src/win32/msvcrt/state.zig:41`, name test
`isOperatorEnvEntry` at `src/win32/msvcrt/state.zig:33`, re-export
`src/win32/msvcrt.zig:24`) skips an inherited
`ZINE_*` entry unless the guest overrode that name, and the loader
applies it to both the PEB block and the guest `envp` copy
(`src/main.zig:666`, `src/main.zig:691`; MSVCRT `_environ` rebuild at
`src/win32/msvcrt/process.zig:377`). A guest that enumerates the block
therefore no longer learns the operator's `ZINE_*` settings (bind,
root, seed) that named reads already hid. Both spawners also anchor
the executable name through `toHostPath` before exec (`d6494e1`):
`CreateProcessA` at `src/win32/kernel32/process.zig:1030` and the
`spawnvp` sibling and fallback resolutions at
`src/win32/msvcrt/process.zig:700` and `src/win32/msvcrt/process.zig:670`,
so a `..\\..\\evil.exe` or absolute guest spelling anchors in
`drive_c/` instead of resolving against the host working directory.
Child argv is `[zine, \"--\", <path>]`
(`src/win32/kernel32/process.zig:1096`, `src/win32/msvcrt/process.zig:661`),
so a leading-dash guest name cannot be re-read as a `zine` flag.
Since `243a1cd` the kernel spawner also starts the child as its own
process-group leader (`pgid = 0`, `src/win32/kernel32/process.zig:1349`),
so `signalChildGroup` (`src/win32/kernel32/process.zig:22`, group kill
with single-pid fallback on `ESRCH`) can reap the child's helpers too
at `TerminateProcess` and on guest exit (section 5). The MSVCRT Linux path
still `fork`/`execve`s with no new group (section 1, section 6).

**Build to runtime.** `addSbom` (`build.zig:1045`) hashes the vendored
`src/gui/van.min.js` and refuses to build on drift against
the recorded digest (`build.zig:1064`). The zig-toml pin is checked the
same way (commit `build.zig:965`, hash `build.zig:972`, checks
`build.zig:1047`). A linked
FLTK whose headers declare no parseable version now fails configure
instead of entering the SBOM as the bare `1.3` series
(`build.zig:1390`), and a linked Wasmer whose header declares no
`WASMER_VERSION_*` triple fails configure the same way
(`build.zig:1396`, parser `build.zig:115`, `631c447`). The gate's PyYAML is pinned at 6.0.5 with both
wheel hashes re-checked against `tests/requirements.txt` at configure
time (`build.zig:1002`, `0895534`). The vendored VanJS SBOM entry is a
`generic` purl, not `npm`, because the repackaged bytes match no
published npm artifact for a scanner to verify against (`build.zig:1102`,
`e8b4c44`). The web assets are compiled
into the binary with their content hashes
(`respondStaticContent`, `src/gui/web_ui.zig:1771`, digest check inside; embedded lookup `embeddedByPath`
`src/gui/web_ui.zig:1680`), so a client fetches what the build embedded.

**Secrets.** The process reads no credential and stores none. Two things
carry operator data across a boundary: the host environment, which both
spawners forward minus `ZINE_*` (case-folded) and minus host loader
variables (`src/win32/shared.zig:344` prefix set incl. `LD_`/`DYLD_`, plus named exacts incl. `GCONV_PATH`) to the child process
(inherited loops at `src/win32/kernel32/process.zig:1259`,
`src/win32/msvcrt/process.zig:825`; loader drops at
`src/win32/kernel32/process.zig:1260`, `src/win32/kernel32/process.zig:1270`,
`src/win32/msvcrt/process.zig:826`, `src/win32/msvcrt/process.zig:840`)
and which guest-visible reads now filter outright — an inherited `ZINE_*`
name returns null / is skipped (`getEnvValue`
`src/win32/kernel32/process.zig:758`, strip
`src/win32/kernel32/process.zig:779`;
`GetEnvironmentStringsA`/`W` `src/win32/kernel32/process.zig:1426`,
`src/win32/kernel32/process.zig:1469`, strip
`src/win32/kernel32/process.zig:1426`; MSVCRT `getenv` strip
`src/win32/msvcrt/process.zig:1000`, `2bec45e`), so
`ZINE_SEED`/`ZINE_CWD` are not guest-readable; other non-`ZINE_*` host
variables still reach the guest via the inherited block; both spawners
drop host loader/runtime variables (`isHostLoaderVar`, `src/win32/shared.zig:344`,
`9ec7397`, widened from a name list in `04efddd`) — other non-`ZINE_*` secrets still reach
the child either way; and diagnostics. `trace.print` emits through
`log.emit` (`src/trace.zig:35`, `src/log.zig:413`), so trace records get
the same home redaction and control-character neutralization as log
records (`neutralizeControlChars`, `src/log.zig:268`). Since `04efddd`
DEL, C1 controls, and Unicode bidi controls are escaped (`\xNN` /
`\uXXXX` forms) and CR and LF are escaped too, so no guest byte can
terminate or reorder a log line; tab is not escaped. The
`USER`/`USERNAME`/`LOGNAME`/`EMAIL` values are redacted at the
env-tracing sites (`redactEnvValue`, `src/log.zig:362`), home paths are
redacted (`redactHome`, `src/log.zig:217`), and a response file is logged
by name and size only (`src/trace.zig:68`).

There is no database boundary, no service-to-service boundary, and no
tenant boundary.

## 3. Assets and impact

- **The host filesystem and the host user's credentials.** Reachable
  through `Z:\`, absolute POSIX paths, and guest file calls. Impact is
  reading or modifying anything the host user can, not a contained "data
  breach".
- **The host network position.** A guest socket connects, listens, and
  accepts as the host user (`src/win32/ws2_32/winsock.zig:309`).
- **The operator's environment.** A spawned child inherits the host
  environment minus `ZINE_*` (inherited loops at
  `src/win32/kernel32/process.zig:1259`, `src/win32/msvcrt/process.zig:825`),
  plus only the parent's effective `ZINE_LOG_LEVEL`, tracing/
  profiling presence, `ZINE_CWD`, non-default web bind, and
  `ZINE_SEED`/virtual-clock values (§2, `1887f1f`). Guest-visible
  reads strip inherited `ZINE_*` outright (`2bec45e`, §2); a guest program
  still sees every other non-`ZINE_*` secret the operator exported, in
  either process. Both spawners drop host loader variables
  (`isHostLoaderVar`, `src/win32/shared.zig:344`, `9ec7397`, §2); other
  secrets still pass.
- **Host compute and file descriptors.** One PE is mapped whole
  (`src/loader/module.zig:172`, `src/loader/module.zig:227`), one web
  client sends frames up to `max_ws_message_len`
  (`src/gui/web_ui.zig:537`); concurrent WebSocket clients are capped at
  8 (`src/gui/web_ui.zig:42`) and handler threads at 16
  (`src/gui/web_ui.zig:48`), and the guest can spawn 16 children
  (`src/win32/kernel32/process.zig:885`). Guest threads are likewise
  capped at 32 (`src/win32/thread_limits.zig:14`, `7f2cd85`). Exhausting these stalls the
  host process, not a quota bucket.
- **The operator's clipboard and terminal.** `clipboard_sync` writes the
  shared clipboard (`src/gui/web_ui.zig:1357`). Guest text in a log or
  trace record passes through `log.emit` (`src/log.zig:413`), which now
  escapes DEL, C1, bidi, CR, and newline (`neutralizeControlChars`,
  `src/log.zig:268`, `04efddd`), so a
  guest string cannot forge a log record that reads as a host record.
- **The emulator's own integrity.** Guest code and host stubs share one
  address space. A memory-safety fault in a stub is host code execution.

## 4. Threats per boundary

**Guest to host filesystem**

- Tampering and information disclosure: `Z:\...` and an absolute POSIX
  path reach the host root (`src/path_utils.zig:475`,
  `src/path_utils.zig:506`). `SearchPathA` previously ignored its path
  argument and probed a guest path verbatim against the host working
  directory; since `9ec7397` it probes through `toHostPath`, so a hit
  under `drive_c/` reads back as a `C:\` name and stays reopenable
  through the same translation (`src/win32/kernel32/file.zig:1038`).
- Tampering (concurrent guest threads, `d385b94`, extended `37166de`):
  the file-mapping slot/view/native-map tables, the find-handle pool,
  the shared wide-conversion buffer, the modal-dialog flags, the
  message-queue head/tail pair, the global-atom table and counter,
  the class table and registered-message counter, the menu table, the
  guest env-override and env-cache stores, the advapi32 registry
  handle/value tables, and the shared INI read buffer (later
  `ini_buf_mutex` + copy-out, `986a613`) were mutated by guest threads and read by the
  web-UI thread without synchronization; each now serializes or
  atomically publishes (§5). The module registry
  (`src/loader/registry.zig:260`) and the window-info table
  (`src/win32/user32.zig:640`) later closed the same way (§5). The
  `ShellExecute` title/name slices (`src/win32/shell32/shell.zig:231`)
  hold `wideToUtf8` results only for the synchronous `showMessageBox`
  call, so the shared-buffer race closed there by construction even
  though that call site took no copy-out. Two of the `d385b94` tables
  were later re-expressed without semantic change — the
  32-guest-thread cap moved to a dependency-free leaf
  (`src/win32/thread_limits.zig:14`, `7f2cd85`) — and guest dialog
  JSON escaping gained a fuzz harness holding all three escapers to one
  decoded contract (`src/fuzz/json_escape.zig:1`, `0abbd85`, §5). The
  Winsock static result buffers (`inet_ntoa`, hostent) gained
  `winsock_static_mutex` (`cd33641`, `src/win32/ws2_32/winsock.zig:854`).
- Denial of service: `Module.load` allocates and reads the whole file
  (`src/loader/module.zig:152`) and maps `SizeOfImage`
  (`src/loader/module.zig:227`). Files past the 512 MiB loader cap
  (`max_pe_file_bytes`, `src/loader/module.zig:49`) or the u32
  address-space bound are refused before allocation
  (`src/loader/module.zig:172`, `a83d47a`); below that cap, no quota.
  Icon, D3D8, and owned-DIB allocations carry their own caps (§1, §5).
  Header sizes are checked against both mappings
  (`src/loader/module.zig:249`); the staging copy is freed after section
  copy so it no longer doubles a loaded PE's resident bytes for its
  lifetime (`src/loader/module.zig:360`, `93ae3aa`).
- Elevation: a DLL the guest names is loaded and its entry point runs in
  the host (`LoadLibraryA`, `src/win32/kernel32/process.zig:181`; `DllMain`
  dispatch inside it). A `Z:\...` DLL path
  reaches the host root through `toHostPath`, so the `drive_c/`
  anchoring does not cover it.

**Guest to host process**

- Tampering: `CreateProcessA` re-executes the emulator with a
  guest-chosen path and a guest-chosen argument tail
  (`src/win32/kernel32/process.zig:1026`). The `--` separator
  (`src/win32/kernel32/process.zig:1350`) keeps the tail from being parsed
  as host options; the path is translated, the arguments are forwarded.
  MSVCRT `spawnvp` resolves a bare command name against its sibling
  directory through `toHostPath` (`src/win32/msvcrt/process.zig:700`),
  so a `..` in the guest argv[0] directory cannot escape `drive_c/`
  unresolved (`11bdb62`).
- Information disclosure (narrowed in `9ec7397`): an argument beginning
  with `@` makes the MSVCRT spawner read up to 4096 bytes through
  `toHostPath`, anchoring the name in `drive_c/` rather than the host
  working directory (`src/win32/msvcrt/process.zig:709`, `9ec7397`).
  The bytes are discarded; the fact of the read and its size are traced
  (response-file trace site, `src/win32/msvcrt/process.zig:726`). An absolute POSIX or `Z:` name
  still reaches the host root through that anchor (rank 1).
- Environment injection: a guest-set `ZINE_*` variable would configure a
  spawned child emulator (`ZINE_CWD` relocates its root, `ZINE_TRACE`
  dumps guest memory). Both spawners drop inherited and guest-set
  `ZINE_*` and re-add only the parent's effective settings from live
  globals — log level, tracing/profiling presence, `ZINE_CWD`, a
  non-default web bind (`1887f1f`), plus deterministic-run settings
  (`ZINE_SEED`/virtual clock, child-process env only, `2bec45e`, §2)
  (`src/win32/kernel32/process.zig:1246`,
  `src/win32/msvcrt/process.zig:788`). Inherited `ZINE_*` entries are also
  hidden from the guest enumeration blocks unless the guest overrode the
  name (`d6494e1`, §2). Host *loader* variables, once the
  gap `d022a12` closed on the MSVCRT path only, are now dropped on both
  paths from the shared prefix filter (`isHostLoaderVar`,
  `src/win32/shared.zig:344`, `9ec7397`; widened to the `LD_`/`DYLD_`
  prefix plus `GCONV_PATH` in `04efddd`, because an exact-name list
  silently misses unlisted loader knobs such as `LD_PROFILE`):
  MSVCRT `spawnvp` sites at `src/win32/msvcrt/process.zig:826` and
  `src/win32/msvcrt/process.zig:840`, `CreateProcessA` sites at
  `src/win32/kernel32/process.zig:1260` and
  `src/win32/kernel32/process.zig:1270`, because a forwarded
  `LD_PRELOAD` would load a guest library into the fresh child's host
  process before it starts. Other non-`ZINE_*` host variables still
  pass through both spawners. The executable name itself is anchored
  the same way (`d6494e1`): `CreateProcessA` resolves its target
  through `toHostPath` (`src/win32/kernel32/process.zig:1030`) and
  `spawnvp` resolves sibling and bare names through `toHostPath`
  (`src/win32/msvcrt/process.zig:700`, `src/win32/msvcrt/process.zig:670`),
  so a guest `..\\..\\evil.exe` spelling cannot resolve against the
  host working directory; an absolute POSIX or `Z:` spelling still
  anchors at the host root (rank 1).
- Denial of service: the child table is 16
  (`src/win32/kernel32/process.zig:885`) and the argv array is 16
  (`src/win32/kernel32/process.zig:1135`). Both fail closed once full.
  Closed/reaped slots recycle (`53b820b`): `releaseChildSlot` frees a
  failed-spawn reservation and `reapExitedChildren` polls unwaited
  children (`src/win32/kernel32/process.zig:942`,
  `src/win32/kernel32/process.zig:973`), so a guest that closes handles
  without waiting no longer pins entries to process exit. Handle
  wrap-aliasing is now bounded by construction (`243a1cd`): child,
  thread, and kernel-object handles derive their low bits from the
  claimed slot (`adoptReservedChild` `src/win32/kernel32/process.zig:948`,
  `handleForSlot` `src/win32/kernel32/process.zig:1558` via
  `claimThreadInfo` `src/win32/kernel32/process.zig:1587`,
  `kernelHandleForSlot` `src/win32/kernel32/sync.zig:231`), so a
  create/close loop cannot march a bare counter onto a live slot. The guest
  environment-override table is likewise bounded at 4096 names
  (`src/win32/msvcrt/state.zig:162`, `53b820b`): past the cap new names are
  refused while updates/deletes of stored names still work, so cycling
  distinct `putenv` names cannot grow the page-allocated list or slow
  every linear-scan lookup without bound. On guest exit both exit paths
  now reap still-running children instead of orphaning them as host
  zombies (`f984dfd`): `reapAllChildrenOnExit`
  (`src/win32/kernel32/process.zig:108`, SIGTERM then SIGKILL, called from
  `ExitProcess` at `src/win32/kernel32/process.zig:181` and MSVCRT
  `exit` at `src/win32/msvcrt/process.zig:443`); `posix_fs.open` marks
  non-Linux-raw fds close-on-exec (`markCloexec`,
  `src/win32/posix_fs.zig:37`, applied at `src/win32/posix_fs.zig:376`),
  so a guest fd no longer keeps a file or port alive inside a spawned
  child. A still-running child deliberately SIGTERMed at exit is a
  documented side effect of the reap, not a silent leak.
  `CreateProcessA`/`GetWindowThreadProcessId`
  report guest handle-derived ids, not the host pid
  (`src/win32/kernel32/process.zig:1341`, `src/win32/user32/window.zig:1803`,
  `2bec45e`) — information disclosure
  closed; the host pid still appears in host-side spawn logs (§8).

**Guest to host network**

- Information disclosure and spoofing: raw sockets, no egress policy,
  so a guest reaches anything the host can
  (`src/win32/ws2_32/winsock.zig:151`); `gethostbyname`
  (`src/win32/ws2_32/winsock.zig:970`) does real native DNS.
- Denial of service: no cap on sockets or connection rate. Sockets are
  `SOCK_CLOEXEC` (`src/win32/ws2_32/winsock.zig:155`), so they do not
  survive into a spawned child.

**Browser to web UI**

- Spoofing: no credential. Anyone who can open a TCP connection to the
  bind address and speak HTTP is a client (`src/gui/web_ui.zig:275`).
  A browser page from a foreign origin or naming a foreign `Host` is
  refused on `/ws` (`04efddd`, `src/gui/web_ui.zig:836`,
  `src/gui/web_ui.zig:841`); a missing `Host` is refused and a missing
  `Origin` is accepted, and
  static asset requests carry neither check (`src/gui/web_ui.zig:801`).
- Elevation: `launch` runs a PE the client names, confined to
  `drive_c/` (`src/gui/web_ui.zig:1230`, `deliverLaunch`
  `src/gui/web_ui.zig:411`).
- Tampering: `clipboard_sync` and `text_sync` overwrite shared state
  the guest reads (`src/gui/web_ui.zig:1346`, `src/gui/web_ui.zig:1357`).
  Dialog answers are type-checked before they reach the guest: a
  present-but-wrong-typed or out-of-range field is refused by name
  instead of silently taking the absent-field default
  (`optionalBool` `src/gui/web_ui.zig:739`, `jsonInt`
  `src/gui/web_ui.zig:552`, `parsePrintRequest` `src/gui/web_ui.zig:583`,
  `src/gui/web_ui.zig:676`, `f123797`; extended to `resize` `sizeType`,
  `wheel` `x`/`y`, `open_file` `dir`, `find_action` `replaceText` in
  `f8f4138`); absent fields still default.
  An `open_file` with no dialog waiting answers the same
  one-program-at-a-time error as `launch` (`src/gui/web_ui.zig:1184`).
- Denial of service: one frame is capped at `max_ws_message_len`
  (`src/gui/web_ui.zig:537`), one text payload at 64 KiB
  (`src/gui/web_ui.zig:521`), and `accept` gives up after repeated
  failures (`src/gui/web_ui.zig:275`, backoff via `acceptRetryDelayMs` at `src/gui/web_ui.zig:353`). One thread is spawned per
  connection up to 16 concurrent handlers (`src/gui/web_ui.zig:48`,
  `src/gui/web_ui.zig:322`); concurrent WebSocket clients are capped at
  8 (`src/gui/web_ui.zig:42`, `src/gui/web_ui.zig:859`). The guest-side
  edit cache is now bounded at the same 64 KiB before any growth
  allocation (`ee57728`, `src/gui/renderer.zig:232`), covering
  `WM_SETTEXT` and FLTK typing paths the `text_sync` cap never reached.
  There is still no message-rate limit.
- Header gap — closed in `3677f18`: error responses now carry the full
  security header set (`src/gui/web_ui.zig:472`, applied at
  `src/gui/web_ui.zig:479`) and a `304` repeats
  `Content-Security-Policy` too (`src/gui/web_ui.zig:1826`).
- Tampering (closed in `7a4d54b`): guest dialog strings are inserted as
  text nodes, never `innerHTML` (`src/gui/app.js:655`); dialog title and
  other guest labels go through `setGuestText` (`src/gui/app.js:958`).
  Element dialog content is appended as a DOM node built by the client
  (`src/gui/app.js:657`), not parsed from guest markup. Guest strings
  that cross as JSON to every client (menu text, file-dialog filter
  descriptions) now escape control bytes as `\u00XX` so a raw byte
  cannot corrupt the whole frame (`d022a12`, `src/win32/user32/menu.zig:296`,
  `src/win32/comdlg32/dialogs.zig:692`); the three escapers share one
  decoded contract, fuzz-held (`src/fuzz/json_escape.zig:1`, `0abbd85`).

**Guest to logs**

- Tampering: `trace.print` emits through `log.emit` (`src/trace.zig:35`,
  `src/log.zig:413`),
  so home redaction and control-character neutralization
  (`neutralizeControlChars`, `src/log.zig:268`) cover trace records too.
  Newline no longer survives neutralization — it is escaped as `\x0a`
  (`src/log.zig:268`, `3677f18`) — so a guest string cannot forge a
  host-looking log record; tab still survives. Since `04efddd` the
  multi-byte bidi controls (U+061C, U+200E..U+200F, U+202A..U+202E,
  U+2066..U+2069) and stray C1 bytes `0x80..0x9f` escape as `\xXX` per
  byte (`src/log.zig:268`, `src/log.zig:289`), CR is escaped too, so a
  guest name cannot reorder or invisibly alter the rendered record; DEL
  `0x7f` was already escaped. A trace buffer overflow
  keeps the fitting prefix and names the claimed length through
  `log.emit` (`889e0dc`, `src/trace.zig:42`); before it, `54c7ac9`'s
  fixed literal carried no guest data.

**Build to runtime**

- Benchmark verdicts as gate input: `check_bench`
  (`tests/check.sh:1404`) exercises eleven constructed wrong runs,
  listed at `tests/check.sh:1354`, against `tests/benchmark.sh`'s
  exact rank/fingerprint/median comparisons (`fingerprint()` at
  `tests/benchmark.sh:246`, rank-as-whole-token rule at
  `tests/benchmark.sh:310`); a stale/foreign-tagged binary, a forged
  rate line, a mid-run swap, or a hashless median is refused by name
  (`10351f4`, `08b3198`). A recorded verdict is gate evidence the
  harness re-derives each run, not a shipped control over artifacts.
- Tampering: a changed `van.min.js` or zig-toml pin fails the build
  (`build.zig:1064`, `build.zig:1045`). A linked FLTK with
  no parseable header version fails configure (`build.zig:1390`) rather
  than shipping a series-only SBOM record; a linked Wasmer with no
  `WASMER_VERSION_*` triple fails configure the same way
  (`build.zig:1396`, `631c447`). A stub DLL dropped beside an
  `-Dexternal-stubs` binary is loaded with no hash check (`src/runner.zig:86`).

## 5. Mitigations mapping

| Control | Where | Covers | Does not cover |
|---|---|---|---|
| Loopback bind by default | `src/config.zig:19`, `src/config.zig:20`; `isLoopback` at `src/config.zig:59` (parsed via `IpAddress`, so every loopback spelling classifies alike, `6f5f27d`) | remote attackers under the default configuration | a non-loopback `ZINE_WEB_HOST`; the bind is not authentication |
| Startup validation | `src/config.zig:265` | a malformed host, port, clock, or guest cwd | anything after startup; shape only |
| Unknown `ZINE_*` warning | `src/config.zig:318` | a misspelled knob passing silently | enforcement: the default stands and startup continues |
| `Host` + `Origin` allowlists | `Host`: `src/gui/web_ui.zig:791`, `src/config.zig:129`, checked first at `src/gui/web_ui.zig:836` (`04efddd`; missing-`Host` refusal since `243a1cd`, test `src/gui/web_ui.zig:3007`); `Origin`: `src/gui/web_ui.zig:772`, `src/config.zig:99`, at `src/gui/web_ui.zig:841`; non-loopback gate at `src/config.zig:106` | a DNS-rebinding page naming a foreign host, a browser page on another origin, or a header-omitting client opening `/ws` | a non-browser client can send the bound `Host` and no `Origin` (missing `Origin` accepted, `src/gui/web_ui.zig:772`); static asset requests carry neither check (`src/gui/web_ui.zig:801`); on a non-loopback bind only the bound host's own origin passes (`src/config.zig:106`) |
| Guest-visible `ZINE_*` + loader-prefix env strip (spawn side, case-folded) | `ZINE_*`: kernel `src/win32/kernel32/process.zig:1259`, `src/win32/kernel32/process.zig:1269`, MSVCRT `src/win32/msvcrt/process.zig:825`, `src/win32/msvcrt/process.zig:839`; loader prefix `LD_`/`DYLD_`+`GCONV_PATH` (`isHostLoaderVar`, `src/win32/shared.zig:344`, `04efddd`) at kernel `src/win32/kernel32/process.zig:1260`, `src/win32/kernel32/process.zig:1270`, MSVCRT `src/win32/msvcrt/process.zig:826`, `src/win32/msvcrt/process.zig:840` | a differently-cased `zine_cwd=` / `ld_preload=` spelling configuring the child emulator or loading a guest library into the fresh child host process (`04efddd`) | other non-`ZINE_*`, non-loader host variables; a future loader knob outside the `LD_`/`DYLD_` prefixes (only `GCONV_PATH` is named) |
| `virtualPathToDriveC` | `src/gui/web_ui.zig:1208`, `src/gui/web_ui.zig:1222`, `src/gui/web_ui.zig:1230`, `src/path_utils.zig:364` | `open_file`, `browse_directory`, `launch` | every other message type; the static-file branch |
| Declared-asset allowlist | `staticPathGate` (`src/gui/web_ui.zig:1651`), lookup `isDeclaredAsset` (`src/gui/web_ui.zig:1627`) | a request for a file under `src/gui/` that the build did not list (`assets` table, `src/gui/web_asset_paths.zig:45`); `..`/`%2e`/`%00` rejected first (`src/gui/web_ui.zig:1651`) | the disk path is still derived from the request and served by `respondAssetFromDisk` (`src/gui/web_ui.zig:1064`); safety is the lookup, not the prefix |
| Content hashing of web assets | `respondStaticContent` (`src/gui/web_ui.zig:1771`, digest check inside) (embedded lookup `embeddedByPath` `src/gui/web_ui.zig:1680`) | a stale or swapped embedded asset (digest mismatch is a 404) | assets served from disk in a dev tree via `respondAssetFromDisk` (`src/gui/web_ui.zig:1064`) |
| Security response headers | `src/gui/web_ui.zig:472`, `src/gui/web_ui.zig:1826` | clickjacking, sniffing, and script injection on asset responses; error responses too (`src/gui/web_ui.zig:472`, applied at `src/gui/web_ui.zig:479`); `304` repeats the policy (`src/gui/web_ui.zig:1826`) | asset CSP still allows `'unsafe-inline'` for styles (`staticCsp`, `src/gui/web_ui.zig:1766`) |
| `toHostPath` anchoring | `src/path_utils.zig:452`, `src/path_utils.zig:475`, `src/path_utils.zig:506` | `..` escaping `drive_c/` or `/` unresolved; absolute POSIX `.`/`..`/`//` smuggling (`11bdb62`) | `Z:` and absolute POSIX paths, which are anchored at the host root |
| Child-process cap | `src/win32/kernel32/process.zig:885`, `src/win32/kernel32/process.zig:1135` (guest-thread cap 32 at `src/win32/thread_limits.zig:14`, `7f2cd85`) | unbounded `CreateProcessA` | the 16 children that do run |
| Spawn separator and env filter | `src/win32/kernel32/process.zig:1350`, `src/win32/msvcrt/process.zig:661`; env filter at `src/win32/kernel32/process.zig:1259`, `src/win32/msvcrt/process.zig:825`; guest-visible `ZINE_*` strip at `src/win32/kernel32/process.zig:779`, `src/win32/msvcrt/process.zig:1000` (`2bec45e`); parent effective diagnostics/bind re-added from live globals (`1887f1f`) at `src/win32/kernel32/process.zig:1260`, `src/win32/msvcrt/process.zig:824`; seed/clock re-added to child-process env only at `src/win32/kernel32/process.zig:1283`, `src/win32/msvcrt/process.zig:848`; shared loader-var drop (`isHostLoaderVar`, `src/win32/shared.zig:344`, `9ec7397`) at `src/win32/kernel32/process.zig:1260`, `src/win32/kernel32/process.zig:1270`, `src/win32/msvcrt/process.zig:826`, `src/win32/msvcrt/process.zig:840` (`d022a12` for the MSVCRT half) | guest argv parsed as host flags; guest-set `ZINE_*` configuring the child emulator (both spawners, since `3677f18`; values re-added since `1887f1f` come from live globals, never guest strings); operator `ZINE_*` readable as guest variables (`2bec45e`); inherited operator `ZINE_*` readable by guest enumeration of the PEB/`envp` blocks (`d6494e1`, `src/win32/msvcrt/state.zig:41`, re-export `src/win32/msvcrt.zig:24`); host loader variables (`LD_PRELOAD` etc.) reaching a spawned child library-load on either path (`9ec7397`) | other non-`ZINE_*`, non-loader host environment still passes to the child and to guest reads |
| Guest env-override bound | `src/win32/msvcrt/state.zig:162` (`max_env_vars = 4096`, `53b820b`) | unbounded growth / linear-scan slowdown from cycling distinct `putenv` names | updates/deletes still work past the cap by design; the 4096 stored names still cost a scan |
| Child/thread slot recycling | `src/win32/kernel32/process.zig:942`, `src/win32/kernel32/process.zig:973`, `src/win32/kernel32/process.zig:1587` (`53b820b`); slot-derived handles (`243a1cd`): `adoptReservedChild` (`src/win32/kernel32/process.zig:948`), `handleForSlot` (`src/win32/kernel32/process.zig:1558`), `kernelHandleForSlot` (`src/win32/kernel32/sync.zig:231`) | handle/thread slots pinned for process lifetime by close-without-wait guests; zombie accumulation; a marching counter wrapping onto a live slot's handle/id | a still-running thread's slot is never recycled (`handle_closed` alone does not recycle, `src/win32/kernel32/process.zig:1604`); `DuplicateHandle` fakes keep a wrapping counter by design (no slot to derive from) |
| Child reap on guest exit + fd close-on-exec (`f984dfd`, group kill `243a1cd`) | `reapAllChildrenOnExit` (`src/win32/kernel32/process.zig:108`, called `src/win32/kernel32/process.zig:181`, `src/win32/msvcrt/process.zig:443`); kernel-spawned children lead their own group (`pgid = 0` `src/win32/kernel32/process.zig:1349`) and `signalChildGroup` (`src/win32/kernel32/process.zig:22`) kills `-pid` with single-pid fallback, used at reap (`src/win32/kernel32/process.zig:116`) and `TerminateProcess` (`src/win32/kernel32/process.zig:2175`, `src/win32/kernel32/process.zig:2191`); `markCloexec` (`src/win32/posix_fs.zig:37`, applied `src/win32/posix_fs.zig:376`) | still-running spawned children (and, for kernel spawns, their helper grandchildren) orphaned as host zombies after guest exit; guest fds inherited across `execve` keeping files/ports alive past their owner | MSVCRT Linux spawns set no new group (`fork`/`execve` path), so only the leader is signalled there; a deliberately still-running child is SIGTERMed (then SIGKILLed) at guest exit; non-Linux hosts rely on the raw-open `CLOEXEC` flags alone |
| WebSocket frame, client, and handler caps | `src/gui/web_ui.zig:537`, `src/gui/web_ui.zig:521`; client cap `src/gui/web_ui.zig:42` (enforced `src/gui/web_ui.zig:859`), handler cap `src/gui/web_ui.zig:48` (enforced `src/gui/web_ui.zig:322`) | an oversized `text_sync`; unbounded concurrent WebSocket clients and handler threads (thread/fd exhaustion, slow-loris) | message rate |
| Edit-cache bound (`ee57728`) | `max_edit_text_len` (`src/gui/renderer.zig:232`), checked before allocation in `setEditTextFromSliceLocked` (`src/gui/renderer.zig:304`) and on append in `editInsertChar` (`src/gui/renderer.zig:328`) | a guest `WM_SETTEXT` or FLTK typing growing the shared edit buffer without bound (the web `text_sync` 64 KiB cap did not cover those paths) | text at the 64 KiB cap is still held and synced; other renderer buffers keep their own checks |
| PE layout bounds | `src/loader/module.zig:249`, `src/loader/loader.zig:528` | header sizes and import names walking off the mapped image | the allocation and mapping themselves below the loader cap |
| PE file-size ceiling + zero-image refusal | `max_pe_file_bytes` (`src/loader/module.zig:49`), check `src/loader/module.zig:172` (loader `src/loader/module.zig:152`); zero `SizeOfImage` refused `src/loader/module.zig:216` (`91fcd24`, test `src/loader/module.zig:1114`) | a file past 512 MiB (or past the u32 address space) becoming a whole-file read or trapping `@intCast` (`7a4d54b` widened from the u32-only refusal in `a83d47a`); a zero `SizeOfImage` panicking host mmap sizing instead of reporting a bad PE | files up to 512 MiB still allocate whole; nonzero `SizeOfImage` mapping has no separate quota (`src/loader/module.zig:227`) |
| Guest asset-size caps (`a83d47a`, lazy bounds `6634996`, display-mode edge cap `feb7f3f`) | icon `src/loader/icon_parser.zig:55`; D3D8 `src/win32/d3d8.zig:172`, `src/win32/d3d8.zig:176` (`max_texture_bytes` `src/win32/d3d8.zig:184`), lazy `resourceData` pre-allocation refusal `src/win32/d3d8.zig:944` (test `src/win32/d3d8.zig:1388`), renderer-frame `ensureSurfaceBuffer`/`surfaceBufferBytes` `src/win32/d3d8.zig:575`/`src/win32/d3d8.zig:186` (grow-or-fail, `D3DERR_INVALIDCALL` while undersized), DirectDraw `SetDisplayMode` 4096px-edge refusal `src/win32/ddraw.zig:576`; desktop-icon re-encode `max_desktop_icon_bytes` `src/gui/pe_icon.zig:16` checked `src/gui/pe_icon.zig:115`; DIB per-bitmap `src/win32/gdi32/state.zig:350` and aggregate `src/win32/gdi32/state.zig:160` (charged `src/win32/gdi32/state.zig:281`) | one guest allocation (bitmap/texture/icon/buffer) exhausting host memory in a single call; a lazy surface/desktop icon allocating its full guest-declared length before any cap check; repeated owned DIBs exhausting past the aggregate | caps are per-item (aggregate only for owned DIBs); a guest can repeat capped requests up to host limits; 256 MiB aggregate is still a large host allocation |
| DLL-name fold scratch | `src/loader/registry.zig:21` | `name.len*3+1` wrapping on a 32-bit host and truncating onto another module's key (`7a4d54b`) | — |
| Dirent `reclen` guard | `src/loader/registry.zig:183`, `src/path_utils.zig:961` | a short `reclen` slicing before the name field or spinning the scan (`54083b7`) | — |
| Guest-text-as-text-node | `src/gui/app.js:655`, `src/gui/app.js:958` | guest dialog strings parsing as markup/HTML (`7a4d54b`) | element (non-string) dialog content is still appended as a node (`src/gui/app.js:657`) |
| Dialog-answer type validation | `optionalBool` (`src/gui/web_ui.zig:739`), `jsonInt` helpers (`src/gui/web_ui.zig:552`), `parsePageSetupRequest` (`src/gui/web_ui.zig:676`); extended `f8f4138` | a present-but-wrong-typed `bold`/`italic`/`matchCase`/`searchDown`, or an out-of-range `size`/`copies`/page-setup integer, silently becoming the default the guest then acts on (`f123797`, `f8f4138`) | absent fields still take the dialog defaults; other message types keep their own checks |
| `add_control` replay dedupe | `src/gui/app.js:1964` (`prior.remove()`, `ac96cf5` extended the dedupe to the queued build in `queueControlsBuild` at `src/gui/app.js:1961`; `cddc23e`, `a25424e`: a first `add_control` for an id replaces any replayed duplicate; `f0e4113` also removed the stale prior card before adding) | one id stacking duplicate visible controls on reconnect replay (`cddc23e`) | — |
| Mapping-table mutex | `mapping_mutex` (`src/win32/kernel32/file.zig:303`, `931e372`) | concurrent guest threads claiming one mapping slot twice or tearing a view entry mid-register (`d385b94`) | — |
| Find-handle mutex | find pool (`src/win32/kernel32/file.zig:1285`) | concurrent alloc/close of the 16-slot find pool (`d385b94`) | a `FindNextFile*` pointer held across another thread's close (caller-owned, `src/win32/kernel32/file.zig:1285`) |
| INI-read mutex + copy-out (`986a613`) | `ini_buf_mutex` (`src/win32/kernel32/profile.zig:16`), `readIniValueInto` (`src/win32/kernel32/profile.zig:111`) | concurrent guest threads overwriting the shared 16 KiB INI buffer between read and value copy; the returned slice is a copy into the caller's buffer, never a view of the shared buffer | the write path's own upsert still runs over the same scratch buffer (`src/win32/kernel32/profile.zig:21`) |
| INI oversize rewrite refusal + atomic publish (`ee57728`, `a83d47a`) | `writePrivateProfileValue` (`src/win32/kernel32/profile.zig:537`), length check `src/win32/kernel32/profile.zig:478`; publish via exclusive `.zine-tmp` + rename in `rewriteIniFileLocked` (`src/win32/kernel32/profile.zig:495`) under `ini_buf_mutex` (`src/win32/kernel32/profile.zig:16`); Section writer `src/win32/kernel32/profile.zig:722` (`35c5614`) shares the path | a >16 KiB INI truncated to the scratch buffer and rewritten, silently deleting keys past the cap (data loss by a guest write); a crash/concurrent guest-thread write tearing the live file mid-rewrite | files at or under the cap still rewrite whole; the cap itself is unchanged; cross-process writers are not serialized (in-process mutex only); a leftover `.zine-tmp` from a crash is not cleaned by the next write |
| MSVCRT `searchenv` candidate bound (`2ebe516`) | `src/win32/msvcrt/path.zig:224` | guest-controlled `dir` + `filename` lengths overflowing the fixed 1024-byte stack candidate buffer; an over-long candidate is skipped, not copied | a candidate that fits still probes the host filesystem through the normal translation (rank 1) |
| Batch/host PATH split by shape (`e980468`) | `splitPathValue` (`src/runner.zig:205`), `getWin32PathDirs` (`src/runner.zig:286`), host split (`src/runner.zig:246`); batch consumer (`src/main.zig:426`) | a guest `;`-separated PATH shredding drive letters or a POSIX host PATH merging one-char dirs `a:b` into one bogus entry; each guest entry is translated to a host path like every other guest path | an untranslatable entry is kept as written and logged (`src/runner.zig:199`), so it still searches a host-relative name |
| `sprintf`/`swprintf` output bound | `unboundedRoom` (`src/win32/msvcrt/fmt.zig:123`); contract fuzzed by `src/fuzz/wide_printf.zig` | a runaway width (`%2000000000d`) or an endless `%s` writing past guest memory into the host's | the guest's own memory after the buffer is still overwritten, as on Windows; a native guest shares the host's address space, so there the write ends at the first unmapped page |
| Wide guest-string scan bound (`e884767`) | `c_span_w` (`src/trace.zig:95`) | a 65536-element (128 KiB) wide scan window; now 32768 units = 64 KiB, the same byte ceiling as `c_span` | the scan still reads guest memory up to that ceiling per call |
| Wide-conversion mutex + copy-out | `src/win32/user32/window.zig:257`, `src/win32/user32/window.zig:273` | two guest threads overwriting each other's shared `wide_conv_buf` slice; `CreateWindowExW` class+title copies out (`src/win32/user32/window.zig:551`, `d385b94`) | single-slice callers that hold the result across a later conversion on the same thread; `ShellAboutW`'s two slices (`src/win32/shell32/shell.zig:206`) are consumed synchronously by one `showMessageBox` call, so no cross-call hold remains there |
| Guest-thread tables extended (`37166de`) | `global_atom_mutex` + atomic mint (`src/win32/kernel32/process.zig:2362`, atomic mint `src/win32/kernel32/process.zig:2374`), `env_vars_mutex` (`src/win32/msvcrt/state.zig:168`), `env_cache_mutex` (`src/win32/shared.zig:329`), `class_table_ex_mutex` (`src/win32/user32/class.zig:30`) + `reg_msg_mutex` (`src/win32/user32/class.zig:110`), `menu_mutex` (`src/win32/user32/menu.zig:11`), `class_table_mutex` (`src/win32/user32/window.zig:33`) | guest threads racing atom mint-and-insert, env append/read, class/menu registration, and registered-message numbering (`37166de`) | — |
| Module registry + window tables locked | `mutex` (`src/loader/registry.zig:260`): publish-only-under-lock with a re-check after `Module.load`, lock-free search under a snapshot, `modulesInLoadOrder` copies out; `window_info_mutex` + `snapshotWindowInfo`/`snapshotAllWindowInfo` (`src/win32/user32/state.zig:162`, re-export `src/win32/user32.zig:551`, snapshots `src/win32/user32/state.zig:196`, `src/win32/user32/state.zig:208`), `hwnd_text_mutex` + `copyHwndText`, `ctrl_text_mutex` + `copyCtrlText`, `listbox_mutex`/`progress_mutex`/`updown_mutex`/`dtp_mutex`/`tooltip_mutex`/`control_class_mutex` + copy-outs, `modal_dlgproc` atomic, `cursor_count` atomic RMW | concurrent `loadModule` corrupting the hash map or mapping one DLL twice; guest threads + web/FLTK thread tearing window-info/hwnd-text/control-class entries or double-claiming one slot | per-hwnd field writes after a slot claim (no guest callback under the spinlock, by design) |
| Stub calling convention recorded at registration | `conv` field (`src/loader/env.zig:45`), `registeredConvention` (`src/calling_convention.zig:42`), dispatch reads it (`src/loader/loader.zig:328`, `src/loader/loader.zig:423`); `isThiscallExport` (`src/calling_convention.zig:53`) reads the recorded `.thiscall` (name fallback only for raw exports) | registration and dispatch drifting on the cdecl/stdcall/thiscall split for a typed export (`3d0b2bc`) | raw/data exports with no recorded convention still fall back to DLL+name derivation (`src/calling_convention.zig:44`) |
| PE section write protection by characteristics (`48ade41`) | `protectImageSections` (`src/loader/loader.zig:264`, gate `Characteristics & SECTION_MEM_WRITE` at `src/loader/loader.zig:279`, `SECTION_MEM_WRITE` `src/pe.zig:90`); resource range always protected; table `addWritableSection` (`src/x86/memory.zig:445`), `pe_image_end` (`src/x86/memory.zig:67`), enforced `isWriteProtected` (`src/x86/memory.zig:526`) / `writeRangeAllowed` (`src/x86/memory.zig:478`); wired only in WASM (`src/wasm_main.zig:706`, child `src/wasm_main.zig:1030`) | a guest buffer overflow overwriting a non-writable image section (including `.rsrc` routinely marked writable) or a `.rsrc` section renamed to evade name-keyed protection; wrap-around `VirtualSize` leaving the image open (tests `src/loader/loader.zig:752`) | native `native_linear` path (`src/main.zig:154`, `src/x86/memory.zig:64`) never calls it and bypasses the check in `writeSlice`/`mutRange`, so native guests stay unprotected; no registered writable section leaves the WASM window unprotected by design (`src/loader/loader.zig:295` only sets `pe_image_end` when `registered > 0`) |
| Named-object fold + wide-twin narrowing (`7de37cb`) | `eqlIgnoreCaseName` (`src/text_utils.zig:264`) in `findByNameLocked` (`src/win32/kernel32/sync.zig:321`); `OpenFileMappingW`/`CreateFileMappingW` (`src/win32/kernel32/file.zig:1944`, `src/win32/kernel32/file.zig:1957`) narrowing to the CP1252 store; `RemoveDirectoryW` (`src/win32/kernel32/path.zig:340`); `truncateUtf8` overlong/surrogate re-validation (`src/text_utils.zig:122`) | byte-equality splitting one Windows object into two (NFC/NFD, case) so create/open miss each other; wide names read as narrow (first char + NUL) opening/removing the wrong object; overlong `C0 80` / surrogate `ED A0 80` heads surviving truncation as valid UTF-8 | folded identity is still a single host-wide namespace: any guest thread naming the folded twin reaches the same object (rank 1/5 trust) |
| Representability clamps (`01ee051`, `7cbe15e`, `c06059d`) | `GetLocalTime` clamp (`src/win32/kernel32/time.zig:95`), `FileTimeToSystemTime` reject (`src/win32/kernel32/time.zig:295`), virtual-clock install saturate (`src/runtime.zig:137`); MSVCRT `localtime64` clamp (`fillTmSigned`, `src/win32/msvcrt/time.zig:32`, `c06059d`) | a far-future/pre-epoch guest clock trapping the u16 cast (debug) or wrapping the year (release); a wild 64-bit `localtime64` input trapping the `tm_year` cast | other guest-visible numeric conversions outside this set |
| Modal-dialog atomics | `src/win32/user32/dialog.zig:16` | the web-UI cancel handler racing the guest dialog loop; result stored before the dismissed flag publishes it (`d385b94`); `modal_dlgproc` is now an atomic too | — |
| Guest-visible temp-name reservation (`518abc3`) | `_mktemp` exclusive-create probe (`src/win32/msvcrt/path.zig:22`, probe loop `src/win32/msvcrt/path.zig:61`, helper `src/win32/msvcrt/path.zig:366`); doc note `src/win32/msvcrt/path.zig:9` | a rerun whose reset counter re-hands a name an earlier run left on disk, so the guest opens and truncates a foreign file; probed candidates are bounded (`attempts < 10000`, then null) like `_tempnam` (`src/win32/msvcrt/path.zig:318`, its reservation `src/win32/msvcrt/path.zig:340`) | a guest that never creates the reserved name leaves the empty probe file (documented in the stub's partial-implementation note); a short `X` run saturates the namespace into a null return instead of spinning |
| Message-queue lock | `src/win32/user32/message.zig:2227`, `src/win32/user32/message.zig:2238` (`ac96cf5` queued deferred guest-control fills on the host side too, keyed by the control id) | `MsgWaitForMultipleObjects` tearing the head/tail comparison `PostMessage` writes under `pending_command_mutex` (`d385b94`) | — |
| Atomic counters | `src/win32/kernel32/file.zig:904` (temp suffix), `src/win32/user32/window.zig:426` (child hwnd); extended `931e372` (SCM service handles, allocated in `allocScHandle` `src/win32/advapi32/services.zig:145` via its atomic mint, imagelist handles `src/win32/comctl32/controls.zig:52`, comctl hwnds `src/win32/comctl32/controls.zig:153`, defer-window handles `src/win32/user32.zig:897`, capture hwnd `src/win32/user32/input.zig:49`, find hwnd/msg `src/win32/comdlg32/dialogs.zig:791`, `src/win32/comdlg32/dialogs.zig:800`) | duplicate temp-file suffixes, global atoms, child hwnds, service/imagelist/comctl handles, and find-dialog ids from concurrent guest threads (`d385b94`, `931e372`) | the 16-child table itself |
| MSVCRT errno per-thread slots (`931e372`) | `errno_threads` table (`src/win32/msvcrt/state.zig:74`, sized `MAX_GUEST_THREADS + 1`), `getErrno`/`setErrno` (`src/win32/msvcrt/state.zig:97`), `releaseErrnoForCurrentThread` (`src/win32/msvcrt/state.zig:109`) | guest threads overwriting one shared `errno` value (silent wrong-error propagation), and a recycled host thread id inheriting a stale slot | threads past the table fall back to the shared overflow slot (`src/win32/msvcrt/state.zig:74`); last-error state elsewhere keeps its own storage |
| Shared stub scratch guarded (`931e372`) | `mapping_mutex` (`src/win32/kernel32/file.zig:303`), MSVCRT path scratch (`src/win32/msvcrt/path.zig:155`), winsock `last_host_errno` atomic store (`src/win32/ws2_32/winsock.zig:72`) | concurrent guest threads tearing shared file-mapping/find/comdlg scratch, path buffers, and host-errno captures (`931e372`) | per-call caller-owned buffers and single-slice holds noted elsewhere |
| `GetStdHandle` selector rejection + symlink attributes (`f746cd5`) | `GetStdHandle` (`src/win32/kernel32/file.zig:812`, unknown selector gives `INVALID_HANDLE_VALUE` + `ERROR_INVALID_PARAMETER`); `fileAttributesForKind` (`src/win32/kernel32/file.zig:116`, symlink gives `FILE_ATTRIBUTE_REPARSE_POINT`) | an unknown standard-handle selector aliasing to stdin, letting a guest read/write a stream it never asked for; symlink attribute queries missing the reparse flag | the three valid selectors still map to host fds 0/1/2 by design |
| Instruction-trace enable coupling (`889e0dc`) | entry points set both trace flags (`src/main.zig:154`, `src/wasm_main.zig:109`); trace buffer serialized by `trace_mutex` (`src/trace.zig:32`) and overflow names claimed length (`src/trace.zig:42`) | `--trace-insn` silently emitting nothing (flag alone no-ops through `trace.print`), and concurrent trace records tearing the shared buffer | instruction tracing itself is unchanged; the flag remains a no-op without `enable_tracing` by design |
| Python pin + FLTK-version gate | `tests/check.sh:130`, `build.zig:1390`; gate-tool pins at `tests/check.sh:156` (`a636a22`) | an unpinned interpreter or gate tool (`shellcheck`, `readelf`/binutils) changing gate results; an unversioned FLTK shipping a series-only SBOM record (`0174bbb`) | a PyYAML copy other than the `tests/requirements.txt` pin parsing the workflow (`check_scripts` refuses any other version) |
| Resource string bounds | `src/win32/user32/resource.zig:192` | `LoadStringA` reading past a mapped image | other resource walks |
| Demangler compose bound (`b5f2b01`) | `src/win32/imagehlp.zig:83` (1024-byte out scratch, 512-byte parameter scratch, both checked before compose); fuzz-held at `src/fuzz/demangle.zig:1`, `src/fuzz_main.zig:106` | a guest-chosen decorated name composing past either scratch into adjacent host memory (release overflow with no panic) | verbatim fallback for unrecognized names; other fixed-scratch composers outside this pair |
| Log and trace hygiene | `src/log.zig:268` via `log.emit` `src/log.zig:413`; home redaction (`redactHome`, `src/log.zig:217`), identity redaction (`redactEnvValue`, `src/log.zig:362`); trace routes through it at `src/trace.zig:35`, overflow record named at `src/trace.zig:42` (`54c7ac9`, `889e0dc`); trace buffer serialized by `trace_mutex` (`src/trace.zig:32`, `889e0dc`) | home paths (incl. the NFD form, `src/log.zig:217`, `29e2e31`/`51f8c52` era) and control characters in log and trace records, including embedded newlines, DEL, C1, and bidi controls (`src/log.zig:268`, `src/log.zig:289`, `04efddd`); identity env values at the tracing sites (`src/log.zig:362`) | anything a stub prints outside `log.emit`/`trace.print` |
| Response-file trace hygiene | `trace.responseFile` (`src/trace.zig:68`, name+size only via `trace.print`) | the contents of a response file reaching the log | the read itself (`src/win32/msvcrt/process.zig:726`, `src/main.zig:580`); both now anchored via `toHostPath` (`9ec7397`) |
| Vendored-digest gate | `build.zig:965`, `build.zig:972`, `build.zig:1045`, `build.zig:1064`, `build.zig:1002`; VanJS `generic` purl at `build.zig:1102` (`e8b4c44`); Wasmer version transcribed from header triple (`build.zig:115`, `631c447`) | a drifted `van.min.js`, zig-toml pin, or PyYAML pin/wheel hash (`0895534`); a version-less Wasmer SBOM record | stub DLLs under `-Dexternal-stubs` |
| Linked-artifact hardening gate | `tests/check.sh:1279` | a native binary built with an interpreter segment or an executable stack; a failed rebuild no longer falls through to checking stale binaries (`tests/check.sh:1284`) | in-process guest execution; the deliberate absence of PIE/RELRO/stack protector (fixed image base, static link, no libc) |
| `PR_SET_NO_NEW_PRIVS` | `src/platform/native.zig:1310` | a later privilege gain on x86_64 Linux | the privileges already held; other targets |
| Winsock static-buffer mutex | `src/win32/ws2_32/winsock.zig:854` (`cd33641`) | guest threads racing `inet_ntoa`/`gethostbyname` static buffers and leaking one lazy guest allocation | the returned pointer is still caller-owned shared storage by Win32 contract; a later call on another thread overwrites it |
| `LoadBitmap` size bound | `src/win32/user32/resource.zig:378`; cap `src/win32/gdi32/state.zig:350` (`max_dib_bytes`, 256 MiB, `3a6c93b`) | an `RT_BITMAP` header claiming a huge allocation | other guest-geometry allocations that do not consult the cap |
| Dependabot proposals + SBOM/gate inventory (`631c447`) | `.github/dependabot.yml:1`; Wasmer version gate (`build.zig:1396`, parser `build.zig:115`); `check_sbom` (`tests/check.sh:1062`); `check_tests` import walk (`tests/check.sh:944`, `850dbe7`) | silent dependency drift (actions/pip propose as reviewable PRs, never auto-merge); an unversioned Wasmer shipping a version-less SBOM record; a test-bearing file unreachable from `src/test_root.zig` passing the gate silently | merging still needs human re-derivation of pip hashes and SBOM pins (`.github/dependabot.yml:1`); the walk follows every literal `@import` edge, conditional ones included (`tests/check.sh:991`) |
| Gate cache pin + fortify | `tests/check.sh:60` (`ZIG_GLOBAL_CACHE_DIR`/`ZIG_LOCAL_CACHE_DIR` inside the checkout, `4be65f3`); `-D_FORTIFY_SOURCE=2` at `build.zig:180`, `build.zig:1655` | an ambient or poisoned global Zig cache changing gate builds; unfortified libc calls in the FLTK bridge / `zine-host` link | a caller that sets either cache var explicitly (kept by design); fortify is inert at `-O0` |

No control carries the guest-to-host boundary. The loopback bind is the
single control between the web UI and the network, and it is an operator
setting.

## 6. Abuse cases

Each is what the code permits. None is demonstrated here.

- **Read the host's files through the guest.** A PE calls `CreateFileA`
  on `Z:\home\user\.ssh\id_rsa`. `toHostPath` maps it to
  `/home/user/.ssh/id_rsa` (`src/path_utils.zig:475`) and `host_io.open`
  opens it (`src/win32/host_io.zig:30`).
- **Load a host DLL through the guest.** A PE calls `LoadLibraryA` on a
  `Z:\...` path. `toHostPath` anchors it at `/`
  (`src/path_utils.zig:475`), the module loads, and its entry point runs
  in the host (`LoadLibraryA`, `src/win32/kernel32/process.zig:181`).
- **Read a host file through a response argument (narrowed).** A guest calls the
  MSVCRT spawner with `@/etc/passwd`. Since `9ec7397` the handler anchors
  the name through `toHostPath` (`src/win32/msvcrt/process.zig:709`), so
  a relative `@name` resolves under `drive_c/`, not the host working
  directory; an absolute POSIX name still names the host root file
  (rank 1). It reads up to 4096 bytes and discards them; the guest
  learns only that the read happened, via the trace. The operator's own
  argv gets the same anchored read once when tracing is on
  (`src/main.zig:580`).
- **Drive the web UI from another local user.** With the default
  loopback bind, any local process can connect, send `launch`, and run a
  PE under `drive_c/` (`src/gui/web_ui.zig:1226`). No `Origin` is
  required for a non-browser client; a present `Host` must match the
  bound host/port (`src/gui/web_ui.zig:791`), which any local client
  can send.
- **Expose the web UI.** `ZINE_WEB_HOST=0.0.0.0` binds every interface
  (`src/config.zig:41`). `originAllowed` then rejects browser origins
  other than the bound host's own (`src/config.zig:99`), but a client
  that sends no `Origin` is still accepted (`src/gui/web_ui.zig:772`).
- **Inherit the operator's environment.** A guest calls either spawner
  and the child program receives the exported host environment minus
  `ZINE_*`, other secrets included (`src/win32/kernel32/process.zig:1259`,
  `src/win32/msvcrt/process.zig:825`). The guest itself no longer reads
  inherited `ZINE_*` back (`2bec45e`, §2). Host loader variables a guest
  `putenv` set no longer ride along on either spawner (`9ec7397`,
  `isHostLoaderVar` `src/win32/shared.zig:344`; kernel sites
  `src/win32/kernel32/process.zig:1260`, `src/win32/kernel32/process.zig:1270`,
  MSVCRT sites
  `src/win32/msvcrt/process.zig:826`,
  `src/win32/msvcrt/process.zig:840`, §4); other secrets still pass.
- **Write a host file through a profile call.** A PE calls
  `WritePrivateProfileStringA` (or a `Section` write,
  `src/win32/kernel32/profile.zig:722`) naming any host path `host_io`
  resolves; the value upserts into that file (`writePrivateProfileValue`,
  `src/win32/kernel32/profile.zig:537`; stub
  `src/win32/kernel32/profile.zig:571`). Since `a83d47a` the publish is
  an exclusive `.zine-tmp` file renamed over the target
  (`rewriteIniFileLocked`, `src/win32/kernel32/profile.zig:495`), so a
  crash mid-write leaves the live file intact. Rerunning the same write
  leaves the file byte-identical (`c97b40e`) — idempotence bounds
  duplication, not reach. Files over the 16 KiB scratch buffer fail the
  call rather than truncating (`src/win32/kernel32/profile.zig:21`,
  `5a983c5`); since `ee57728` a rewrite of an oversize file is refused
  whole before the publish (`src/win32/kernel32/profile.zig:478`), so
  the tail past the cap cannot be silently deleted by the upsert.
- **Overwrite the clipboard.** A client sends `clipboard_sync`
  (`src/gui/web_ui.zig:1766`) and the guest reads the result back.
- **Exhaust the host.** A guest maps a PE whose `SizeOfImage` is large
  (`src/loader/module.zig:152`), opens sockets without limit
  (`src/win32/ws2_32/winsock.zig:309`), or holds handler threads open
  against the web UI (capped at 16 handlers, `src/gui/web_ui.zig:48`,
  and 8 WebSocket clients, `src/gui/web_ui.zig:42`). All stop at host
  resource limits only.
- **Leave children and fds behind (narrowed).** A guest that spawns a
  child and exits without waiting used to orphan the child as a host
  zombie and leak its open fds into the child across `execve`. Since
  `f984dfd` guest exit reaps still-running children
  (`src/win32/kernel32/process.zig:108`) and guest opens are
  close-on-exec (`src/win32/posix_fs.zig:37`); a child the guest meant
  to outlive it is now SIGTERMed at exit instead. Since `243a1cd` a
  kernel-spawned child's helpers die with it (`pgid = 0` at
  `src/win32/kernel32/process.zig:1349`, `signalChildGroup` at
  `src/win32/kernel32/process.zig:22`); an MSVCRT-spawned child's
  helpers are not in their own group and can still outlive the leader
  (section 5, child-reap row).
- **Overwrite image sections (WASM only, narrowed).** A guest buffer
  overflow aimed at a non-writable section now lands nowhere on WASM:
  `protectImageSections` (`src/loader/loader.zig:264`) keys on
  `Characteristics` (`src/pe.zig:90`), always protects the resource
  range, and `isWriteProtected` (`src/x86/memory.zig:526`) drops the
  write (`48ade41`). The same overflow on native still writes: the
  native guest sets `native_linear` (`src/main.zig:154`) and never
  registers sections, so rename/location evasion is moot there.
- **Alias a live handle by cycling create/close (closed).** A guest
  looping `CreateProcess`/`CreateThread`/kernel-object creation used
  to march a bare counter toward wrap-aliased handles/ids. Handles
  now derive low bits from the claimed slot (`243a1cd`, section 5
  slot-recycling row), so live handles stay distinct by construction.
- **Spawn outside `drive_c/` by spelling (narrowed).** A guest
  `CreateProcessA`/`spawnvp` name with dotdot components or an absolute
  POSIX spelling now anchors through `toHostPath` (`d6494e1`,
  `src/win32/kernel32/process.zig:1096`, `src/win32/msvcrt/process.zig:700`);
  only the rank-1 host-root spellings (`Z:`, absolute POSIX) still reach
  outside `drive_c/`.
- **Plant a stub DLL.** An `-Dexternal-stubs` build loads whatever is in
  `<exe>/dll` (`src/runner.zig:86`) and runs its entry point in-process.

## 7. Document quality

- `SECURITY.md` at the repository root names the currently supported release
  version, notes that no support-window or
  backport policy is documented (`README.md:42`), and gives the private
  reporting route. There is no dedicated security contact address in the
  repository, and none is invented here. README "Security fixes and
  migration" (`README.md:1046`) records past fixes and states the limits
  that are real: path normalization is not a sandbox, and host-path
  access remains available through other mappings.
- This file is the only threat model. Every `file:line` above was
  re-derived against `2d4a004` (HEAD; 37 commits past `243a1cd`).
  Security-relevant deltas in that pass: a missing `Host` header is now
  refused on `/ws` (missing `Origin` still accepted, §1–§2, §4–§5,
  test `src/gui/web_ui.zig:3007`); the PE loader cap is 512 MiB
  (`max_pe_file_bytes`, `src/loader/module.zig:49`, `a83d47a`); guest
  asset sizes are capped (icon/D3D8/DIB, `a83d47a`, §1, §5); INI writes
  publish atomically via `.zine-tmp` + rename and gained
  `WritePrivateProfileSection*` (`a83d47a`, `35c5614`, §1, §5–§6); the
  loader-variable filter widened to a prefix set plus named exacts
  (`src/win32/shared.zig:344`); checkout paths are mapped out of the
  shipped `zine-host` link (`build.zig:433`, `c378342`); and the fuzz
  suite grew `ini_write`/`export` targets (25 total,
  `src/fuzz_main.zig:84`, §1). The prior `243a1cd` derivation stands
  below. New since `8d85400`:
  characteristics-keyed section write protection (WASM only, native
  gap named in section 5) `48ade41`, WASM env-block sort `f6d3bb9`,
  named-object fold + wide-twin narrowing `7de37cb`, slot-derived
  handles + child process-group kill `243a1cd`. Since `dbd62fb`:
  a `Host` gate before `Origin` on `/ws` (`04efddd`, `src/gui/web_ui.zig:791`,
  `src/gui/web_ui.zig:836`, `src/config.zig:129`); loader vars drop by
  `LD_`/`DYLD_` prefix plus `GCONV_PATH`, not a name list (`04efddd`,
  `src/win32/shared.zig:344`) and the `ZINE_*` env filters fold case
  (`04efddd`); log neutralization escapes bidi controls and stray C1
  bytes (`04efddd`, `src/log.zig:268`); common-dialog builders moved to
  `src/gui/dialogs.js`, loaded on first use (`6e0026b`, §1); `arch_prctl`
  and FS setup use `std` syscall numbers (`af235fc`, no new entry
  point); native dialog keyboard handling and web a11y land (`8d85400`,
  no new entry point). The prior `dbd62fb` derivation stands below.
  Since `d4984db`: instruction tracing emits and names
  silent drops (`889e0dc`, §4–§5, §8); shared stub state is guarded
  against concurrent guest threads (`931e372`, §4–§5) and
  `GetStdHandle` rejects unknown selectors with symlink
  file attributes (`f746cd5`, §5); the Start menu refresh and Page
  Setup orientation land (`f0e4113`, no new entry point). The prior
  `75db284` derivation (19 commits past `4fb315c`) stands below. Since `8932787`: Dependabot proposes weekly
  `github-actions`/`pip` updates as reviewable PRs (`.github/dependabot.yml:1`,
  `631c447`); the SBOM names the linked Wasmer version and fails
  configure without its header triple (`build.zig:1396`, `631c447`), with
  a matching `check_sbom` gate (`tests/check.sh:1062`); `check_tests`
  fails on test-bearing sources unreachable from `src/test_root.zig`
  (`tests/check.sh:944`, `850dbe7`); concurrent INI reads serialize and
  copy out (`986a613`, §1, §4–§5); MSVCRT `searchenv` skips over-long
  candidates instead of overflowing its stack buffer (`2ebe516`, §5);
  guest and host PATH split by shape through one splitter (`e980468`,
  §5); `localtime64` clamps wild inputs (`c06059d`, §5); the wide
  guest-string scan is capped at 64 KiB (`e884767`, §5); and `4fb315c`
  trims whitespace-only lines from web UI embeds at build time
  (`collapseLeadingWhitespace`, `build.zig:692`), a content transform
  with no new entry point.
  Since `4fb315c` (re-derived here): operator `ZINE_*` entries are hidden
  from the guest PEB/`envp` enumeration blocks and spawn executable names
  anchor through `toHostPath` (`d6494e1`, §2, §4); guest exit reaps
  still-running children and guest fds are close-on-exec (`f984dfd`, §4–§6);
  the MSVC demangler compose is bounded and fuzzed (`b5f2b01`, targets
  `src/fuzz_main.zig:106` demangle, `src/fuzz_main.zig:107` web_path); FLTK host dialogs
  validate on submit and retain the dialog on error (`bbf7900`,
  `src/gui/fltk_bridge.cpp:1965`); the edit cache is bounded at 64 KiB and
  oversize INI rewrites are refused whole (`ee57728`, §4–§6).
  The prior `8932787` derivation stands below. Since `96cb2dc`: spawned children inherit the parent's effective
  diagnostics, `ZINE_CWD`, and non-default web bind from live globals
  on both spawn paths (`1887f1f`, §2, §4–§5); the USER32 window tables
  and Winsock static buffers gained mutexes (`cd33641`) and the module
  registry and remaining window tables were locked with copy-out reads
  (`8932787`, §5, rank 5); `LoadBitmapA` allocation is bounded by
  `max_dib_bytes` (`3a6c93b`, `src/win32/user32/resource.zig:378`,
  `src/win32/gdi32/state.zig:350`); the gate pins Zig caches inside the
  checkout (`4be65f3`, `tests/check.sh:60`) and the FLTK bridge and
  `zine-host` object gain `-D_FORTIFY_SOURCE=2` (`4be65f3`; `zine-host`
  corrected in `3a344cc`: compile-only flags at the finished-object link
  step were inert, so `stack_protector`/`_FORTIFY_SOURCE` moved to the
  Zig object at `build.zig:1654` and the link keeps `-pie`/RELRO/BIND_NOW
  at `build.zig:1653`); log records carry a thread id in
  the prefix (`9f44e39`, `src/log.zig:382`); CP1252 env names and BOM
  INI files are handled (`3a716c9`); guest view/RPC string leaks are
  released and close failures reported (`3974bf4`, `3c5d7d6`). Since
  `51f8c52`:
  guest paths and loader vars are confined at spawn boundaries —
  `SearchPathA`, both response-file reads, and the batch `CALL` target
  anchor via `toHostPath`, and both spawners drop the shared loader
  set (`9ec7397`, §1–§2, §4–§6, ranks 3 and 8); the renderer defaults
  to `none`, expanding environment strings only at the guest boundary
  (`3aeacd7`); truncated printf formats stop at the terminator and
  `wide_printf`/`datetime` fuzz harnesses joined the pool (`4d5580d`,
  §1); INI ints parse by prefix with wide twins served (`5a983c5`, §1);
  a chunk-failure watchdog script reports missing web UI chunks and
  is budget-capped (`a25424e`, `src/gui/watchdog.js:2`,
  `src/gui/web_ui.zig:2513`); the gate's non-Debian preflight and the
  compile-time unsupported-target failure land (`4c68c51`, §1, §5);
  `LVM_INSERTCOLUMNA` is convergent per index (`6242b4f`); OLE/FLS
  allocations recycle on free (`a126f6b`); PE staging bytes are freed
  at load (`93ae3aa`, §4); invalid sync handles and silent copy
  failures surface (`dec2af9`); host message dialogs draw in era style
  and offline dialog failures announce (`1140300`, `829928f`); dialog
  string class names are preserved and the message queue enqueue is
  unified (`b8963e1`); registry value names fold case-insensitively
  and config is served to the wide twins (`bea636c`). At `2bec45e`
  and before, the prior derivation stands: the shared guest-thread
  tables gained locks/atomics (`37166de`, §4–§5, rank 5) while the
  module registry and `window_info_table` were still unlocked; they
  later gained locks with copy-out reads (§5). Stub calling conventions
  are recorded at registration and read at dispatch (`3d0b2bc`, §5);
  dropped/truncated guest-to-browser frames and the faulting EIP now
  log (`ce930aa`, §8); representability clamps land for `GetLocalTime`,
  `FileTimeToSystemTime`, `fwrite` wrapping, SSE zero-divide, and
  `GetDlgItemInt` overflow, and date weekdays derive from the calendar
  (`01ee051`, `7cbe15e`, §5); wide registry names encode through CP1252
  without prefix aliasing (`e79be7f`, §5); reconnect replay caches
  checked/colour/list/edit state (`7edf694`, §5); offline web-UI
  choices no longer drop (`8e05613`); CI gate-tool downloads and the
  gate's required-tool list are bounded/declared (`efaaca8`, `3b7aaf9`,
  §1); export-table walks and the profiler dump shed redundant scans
  (`0c6d8e3`, `f83be78`, §5); and seeded `rand` replay, spawn env, and
  directory listings share one seed (`51f8c52`, §2). At `2bec45e`
  (19 commits past the prior `0abbd85` revision, `b2f152f`): both
  spawners propagate
  `ZINE_SEED`/virtual-clock to the child-process env only and
  guest-visible reads strip inherited `ZINE_*` (`2bec45e`, §2, §5);
  `CreateProcessA`/`GetWindowThreadProcessId` report guest ids, not
  the host pid (`2bec45e`, §4); wrong-typed optional WebSocket fields
  refuse by name beyond the dialog answers (`f8f4138`, §4–§5);
  `WritePrivateProfileString*` writes as an idempotent upsert
  (`c97b40e`, §1, §6); closed child/thread slots recycle and the guest
  env-override table is capped at 4096 (`53b820b`, §4–§5); and the
  gate's inline-script/bytecode extractors fail closed (`9c09554`, §1).
  Before `0abbd85`, since `8ac9491`: guest JSON escaping gained a
  third escaper and a shared-contract fuzz harness (`d022a12`,
  `0abbd85`, §4–§6); MSVCRT `spawnvp` drops host loader variables
  (`LD_PRELOAD`/`DYLD_*`) before `execve` while `CreateProcessA` then
  did not — recorded as a §4 threat at that time, closed in
  `9ec7397` above (`d022a12`, §2, §4); guest exits now log an outcome record without
  the trace gate and web connections carry a client id on connect,
  disconnect, and refusal (`54c7ac9`, §8); loopback classification is
  one parsed model (`6f5f27d`, §5); the gate pins `shellcheck`,
  binutils and FLTK packages by hash and bounds its pip fetch
  (`a636a22`, `6eee7b0`, §1, §5); the SBOM's VanJS entry is a `generic`
  purl and local PyYAML installs carry `--require-hashes` (`e8b4c44`,
  §2, §5); INI, text-conversion, and config-origin fuzz harnesses
  joined the pool (`cf2f062`, `ac52001`, §1); and the guest-thread cap
  moved to a dependency-free leaf with no semantic change (`7f2cd85`,
  `src/win32/thread_limits.zig:14`). Earlier derivations (`f40c083`,
  `e579dc0`, `c2cd2e3`): web dialog answers refuse a present-but-
  wrong-typed or out-of-range field instead of defaulting (`f123797`);
  the `-o` pre-scan stops at the target positional (`069d197`,
  `src/clispec.zig:130`) and batch `echo`/`rem` count only as whole
  words (`src/bat.zig:228`); absolute POSIX paths normalize anchored
  at `/` (`11bdb62`, `src/path_utils.zig:506`); MSVCRT `spawnvp`
  sibling resolution routes through `toHostPath`
  (`src/win32/msvcrt/process.zig:700`); HTTP handler threads are
  capped at 16 (`src/gui/web_ui.zig:48`, enforced at
  `src/gui/web_ui.zig:322`); `main` reads an operator `@arg` when
  tracing (`src/main.zig:580`, `9ec7397`); concurrent guest-thread tables gained
  locks/atomics (`d385b94`, §4–§5) while the module registry
  (`src/loader/registry.zig:260`) remained outside that pass (the
  `ShellExecute`/`ShellAboutW` slices were later read as
  synchronous-consumption, §4);
  and `trace.print` routes through `log.emit` (`src/trace.zig:35`)
  while the guest *registry* (advapi32) table is locked
  (`src/win32/advapi32/registry.zig:189`). Since `2d4a004` (prior review
  base): a zero `SizeOfImage` is refused instead of panicking host mmap
  sizing (`91fcd24`, `src/loader/module.zig:216`, §1, §5, rank 4); lazy
  D3D8 surface and desktop-icon allocations are bounded before
  allocation (`6634996`, `src/win32/d3d8.zig:944`, `src/gui/pe_icon.zig:16`,
  §1, §5); `controls.css` joined the deferred digested assets
  (`4242656`, `src/gui/web_asset_paths.zig:70`, §1); every guest-exit
  path and web rejection now logs with client correlation (`12a1303`,
  §8: entry returns `src/main.zig:830`, `src/x86/compat_thunks.zig:66`;
  `sendError` names its client at `src/gui/web_ui.zig:396` via
  `current_client_id` `src/gui/web_ui.zig:394`); benchmark verdicts
  refuse forged, empty, or hashless results (`10351f4`,
  `tests/benchmark.sh` — a recorded verdict is gate input, not a shipped
  control); the inert `zine-host` link-step hardening flags moved to the
  Zig object (`3a344cc`, `build.zig:1654`, §1, §5); WASM `HeapFree`
  returns blocks to the guest heap (`1c91670`,
  `src/win32/kernel32/mem.zig:466`, §1); killed winmm timer threads exit
  promptly on slot reissue (`31bc8bc`,
  `src/win32/winmm/multimedia.zig:177`, §1); and lenient web-UI default
  helpers were removed in favor of explicit rejection (`6d568bf`, §5).
  Since `31bc8bc` (this pass): `_mktemp` reserves its name with an
  exclusive-create probe before handing it to the guest (`518abc3`,
  `src/win32/msvcrt/path.zig:22`, §5), so a rerun cannot re-hand a
  left-behind name for truncation; benchmark rank/fingerprint/median
  verdicts are exact and the gate refuses forged, empty, or hashless
  benchmark runs (`08b3198`, gate `check_bench`
  `tests/check.sh:1354`, §4); deferred guest-control fills queue
  behind their build and strip a stray accelerator mark (`ac96cf5`,
  `queueControlsBuild`/`queueControlsFill` `src/gui/app.js:55`/
  `src/gui/app.js:66`, pushbutton/Static `&`-strip in `DialogControl`
  at `src/gui/app.js:1463`, §1, §5); D3D depth/shading and padded
  GDI blits are corrected (`feb7f3f`: padded row stride via
  `dibStride` `src/win32/gdi32/drawing.zig:11`, §1) with the eager
  D3D8 surface path grow-or-fail on the renderer frame and
  `SetDisplayMode` refusing a zero/oversized edge (`ensureSurfaceBuffer`
  `src/win32/d3d8.zig:575`, `SetDisplayMode`
  `src/win32/ddraw.zig:576`, §1, §5); the lean `index.html` document
  option was deleted (`b42821b`, the `document_option` constant in
  `src/gui/web_asset_paths.zig`), leaving
  the digested includeFiles path as the only shipped document;
  keyboard nested menus, sync hover, and FLTK separators land
  (`2c2e184`, no new entry point); winmm timer threads exit on slot
  reissue (`31bc8bc`, carried from the prior pass); the web-UI lean
  document list shrank with the deleted option (the `assets` table at
  `src/gui/web_asset_paths.zig:45`); deferred fills also land on the
  renderer host side (`queueControlsFill` chain above). The closure citations from
  `3677f18` (304/CSP, error headers, log newline, `CreateProcessA`
  env filter), `7a4d54b` (guest text as text nodes
  `src/gui/app.js:655` via `setGuestText` `src/gui/app.js:958`; PE
  `maxInt(u32)` refusal `src/loader/module.zig:172`; DLL-name fold
  scratch `src/loader/registry.zig:21`), `54083b7` (dirent `reclen`
  guard `src/loader/registry.zig:183`, `src/path_utils.zig:961`), and
  `cddc23e` (`add_control` replay dedupe `src/gui/app.js:1964`) retain
  their citations in §4–§5.
- Claims to re-check next time: every `file:line` above, the `toHostPath`
  cases, the web UI message list, `originAllowed` on a non-loopback
  bind, the response-file reads (both), whether `trace.print` still
  routes through `log.emit`, the WebSocket client cap
  (`src/gui/web_ui.zig:42`) and handler cap (`src/gui/web_ui.zig:48`),
  whether both spawners still filter `ZINE_*` (child env and
  guest-visible reads) and whether both spawners still drop host
  loader variables from the shared prefix filter (`isHostLoaderVar`,
  `src/win32/shared.zig:344`, `src/win32/kernel32/process.zig:1260`,
  `src/win32/msvcrt/process.zig:826`), whether
  `WritePrivateProfileString*`/`Section*` still writes through `host_io`
  (`writePrivateProfileValue` `src/win32/kernel32/profile.zig:537`,
  atomic publish `src/win32/kernel32/profile.zig:495`), whether web
  dialog
  answers still refuse wrong-typed present fields (`src/gui/web_ui.zig:739`),
  whether the `-o` pre-scan still stops at the target positional
  (`src/clispec.zig:130`), whether per-hwnd field writes after a slot claim (the residual in
  §5, module-registry row) remain unguarded by design, whether WASM
  section write protection still keys on `Characteristics`
  (`src/loader/loader.zig:264`) and whether the native `native_linear`
  path still skips it (`src/main.zig:154`), whether kernel-spawned
  children still lead their own group (`src/win32/kernel32/process.zig:1349`)
  while MSVCRT Linux spawns do not, whether named-object lookup still
  folds (`src/win32/kernel32/sync.zig:321`), and whether stub dispatch
  still reads the convention recorded at registration
  (`src/loader/env.zig:45`, `src/calling_convention.zig:42`), whether
  `_mktemp` still reserves before returning
  (`src/win32/msvcrt/path.zig:61`) and whether `check_bench` still
  exercises its eleven constructed wrong runs
  (`tests/check.sh:1354`).

## 8. Response readiness

Note only. No infrastructure is proposed here.

- Diagnostics for an investigation: `log.warn` and `log.err` on stderr
  (`log.err` `src/log.zig:480`, `log.warn` `src/log.zig:484`), API and
  instruction tracing
  through `ZINE_TRACE` and `ZINE_TRACE_INSN` (`src/main.zig:150`,
  `889e0dc`: entry points set both trace flags together, and
  `enable_instructions` alone emits nothing), and
  profiling through `ZINE_PROFILE` and `--profile` (`src/main.zig:156`).
  A web client is now correlated by client id: connect/disconnect log
  at info (`src/gui/web_ui.zig:893`, `src/gui/web_ui.zig:941`,
  `54c7ac9`), refusals log the client id and reason (WebSocket upgrade
  refused/host+origin at `src/gui/web_ui.zig:836`, `src/gui/web_ui.zig:841`,
  clients-full at `src/gui/web_ui.zig:859`;
  static-asset refusals via `respondStatus` paths in `handleClientInner`),
  non-text frames are rejected with client id and opcode
  (`src/gui/web_ui.zig:917`, `12a1303`), every `sendError` validation
  rejection joins the operator log with its client id
  (`src/gui/web_ui.zig:395`, threadlocal `current_client_id`
  `src/gui/web_ui.zig:394`, `12a1303`), and a malformed
  JSON message logs its
  client id and length (`src/gui/web_ui.zig:1148`). Guest exits log an
  outcome record at info without the trace gate (`54c7ac9`,
  `src/win32/kernel32/process.zig:150`,
  `src/win32/msvcrt/process.zig:476`; entry-point returns log at
  `src/main.zig:830` and `src/x86/compat_thunks.zig:66`, `12a1303`).
  Since `ce930aa`, frames the
  renderer drops for buffer size name the kind and byte counts at warn
  (`src/gui/renderer.zig:48`), and an
  unimplemented Group 5 halt logs the faulting EIP at err
  (`src/x86/execute.zig:2331`). Since `9f44e39` every record carries
  the emitting thread id in its prefix (`src/log.zig:389`), so records
  from the guest, web-handler, and FLTK threads can be separated after
  the fact. Still absent: peer address,
  connection count and duration; a WebSocket command has no
  per-command record except the dropped-frame warns above. A spawned
  child logs a pid and a handle and no path
  (`src/win32/kernel32/process.zig:1350`); its argv is traced only
  when `ZINE_TRACE` is on (`src/win32/kernel32/process.zig:1180`).
- Path from a reported vulnerability to a shipped fix: `SECURITY.md`
  now documents the reporting route and the supported version.
  `CONTRIBUTING.md` covers the release procedure. README "Security
  fixes and migration" (`README.md:1046`) is a record of past fixes, not
  a process.
