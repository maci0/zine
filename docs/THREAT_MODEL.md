# Threat model

Last reviewed: 2026-12-11, against commit `da2bf57` (HEAD). Owner and review cadence
are organizational and are not recorded here.

This is the host process that loads and runs an untrusted 32-bit Windows PE.
The guest is the attacker. Anyone who can reach the native web UI, and anyone
who can influence the host process's environment or the files the guest reads,
is also one. There is no account system, no tenant boundary, and no network
service other than the optional web UI.

## Risk-ranked summary

| Rank | Risk | Why it is this high | State |
|---|---|---|---|
| 1 | Guest code runs with the host's privileges and can read and write the host filesystem and network | `Z:\` maps to the host root and absolute POSIX paths normalize anchored at `/` (`src/path_utils.zig:454`, `src/path_utils.zig:475`, `src/path_utils.zig:506`); Winsock opens real sockets (`src/win32/ws2_32/winsock.zig:311`, syscall wrapper `src/win32/ws2_32/winsock.zig:151`) | by design, documented, not a sandbox |
| 2 | Native web UI is unauthenticated and can launch a guest, read files, and set the clipboard | every client that connects is trusted; the only checks are `Host` (`src/gui/web_ui.zig:767`, `src/config.zig:128`) then `Origin` (`src/gui/web_ui.zig:753`) on the WebSocket upgrade (`src/gui/web_ui.zig:808`), and a request that omits either is accepted (`src/gui/web_ui.zig:767`, `src/gui/web_ui.zig:753`); any non-browser client can send a matching `Host`; the default bind is loopback (`src/config.zig:19`, `src/config.zig:20`) | mitigated only by the bind address and the `Host`/`Origin` checks (`65bb29a` added `Host`); concurrent WebSocket clients capped at 8 (`src/gui/web_ui.zig:42`, `src/gui/web_ui.zig:831`), handler threads capped at 16 (`src/gui/web_ui.zig:48`, `src/gui/web_ui.zig:321`) |
| 3 | ~~A guest can make a spawner read an arbitrary host file through a response-file argument~~ — narrowed in `6897ea1` | both spawners now anchor `@path` in `drive_c/` via `toHostPath` (`src/win32/msvcrt/process.zig:709`, `6897ea1`); the operator-argv trace read does the same (`src/main.zig:580`, `6897ea1`). An absolute POSIX or `Z:` name still reaches the host root via that anchor, as in rank 1 | read side effect only; no longer a CWD-relative host-file read |
| 4 | Guest-controlled input reaches executable mappings with no size cap below the address-space limit | `src/loader/module.zig:167` allocates `file_size` bytes and `src/loader/module.zig:212` maps `SizeOfImage`; files over `maxInt(u32)` are refused before allocation (`src/loader/module.zig:163`, `28052a8`); staging bytes are freed after section copy (`src/loader/module.zig:360`, `2e2cf89`) | bounds checks exist; no quota below 4 GiB |
| 5 | Shared host state is mutated from the guest and from web clients without a lock | the mapping, find-handle, wide-conversion, atom, class, menu, env, registry-value, INI-read, modal-dialog, module, window-info, hwnd-text, dialog-control-text, listbox/progress/up-down/dtp/tooltip/control-class tables and the cursor counter now lock, copy out, or atomically publish (`d5cc21c`, `9161cce`, `ff6c5af`, §5) | closed for the tables above; per-hwnd field writes after a slot claim remain per-call (a guest callback must never run under the spinlock) |
| 6 | ~~A `304 Not Modified` asset response omits `Content-Security-Policy`~~ — closed in `8502553` | `respondNotModified` now repeats the policy (`src/gui/web_ui.zig:1798`); error responses also carry the full header set (`src/gui/web_ui.zig:443`, applied at `src/gui/web_ui.zig:459`) | fixed; retained as history |
| 7 | ~~Guest dialog text parsed as HTML in web UI~~ — closed in `28052a8` | string dialog content becomes a text node, never `innerHTML` (`src/gui/app.js:572`); title also via `setGuestText` (`src/gui/app.js:563`, defined `src/gui/app.js:874`) | fixed; retained as history |
| 8 | ~~`CreateProcessA` forwards host loader variables a guest `putenv` set~~ — closed in `6897ea1` | both spawners now drop host loader variables by prefix (`LD_`/`DYLD_`, plus `GCONV_PATH`) case-insensitively (`isHostLoaderVar`, `src/win32/shared.zig:274`, `6897ea1`; widened from a name list in `65bb29a`; kernel sites `src/win32/kernel32/process.zig:1230` and `src/win32/kernel32/process.zig:1240`, MSVCRT sites `src/win32/msvcrt/process.zig:796` and `src/win32/msvcrt/process.zig:810`, `8b31979` for the original MSVCRT half) | fixed; retained as history. Non-loader host variables still pass (§2). Inherited operator `ZINE_*` entries are also hidden from the guest enumeration blocks (PEB/`envp`, `cac0680`): `guestEnvEntryHidden` (`src/win32/msvcrt/state.zig:41`, re-export `src/win32/msvcrt.zig:24`) skips them unless the guest overrode the name, applied when the loader builds both copies (`src/main.zig:664`, `src/main.zig:689`); named reads already stripped them since `4017923` |
| 9 | A guest can write a host INI through `WritePrivateProfileString*` | `writePrivateProfileValue` (`src/win32/kernel32/profile.zig:430`) writes the guest-named file as an idempotent upsert over the 16 KiB scratch buffer (`src/win32/kernel32/profile.zig:21`, `696cf91`; INI int prefix parse `parseIniInt` `src/win32/kernel32/profile.zig:175`, `8c5375b`; a file past the 16 KiB cap is now refused whole on rewrite instead of being truncated and losing its tail (`377ac60`, length check `src/win32/kernel32/profile.zig:460`); `O_TRUNC` rewrite open `src/win32/kernel32/profile.zig:479`) | by design, same trust as rank 1; no `Z:\` spelling needed |
| 10 | ~~Web UI upgrade accepted a forged `Host` header~~ — closed in `65bb29a` | `hostAllowed` (`src/gui/web_ui.zig:767`) delegates to `src/config.zig:128` (`hostHeaderEql` `src/config.zig:143`): a present `Host` must match the bound host and port exactly (case-folded name, exact port digits) or, on a loopback bind, a loopback alias; a missing `Host` is accepted, matching the `Origin` rule for HTTP/1.0 and non-browser clients. Refusals log `host not allowed` (`src/gui/web_ui.zig:809`, `65bb29a`) | fixed for DNS-rebinding/`Host`-pinning pages; a direct non-browser client can still send the bound host as `Host` and no `Origin` — rank 2 stands |

## 1. Attack surface inventory

Entry points that accept data from outside the process:

- **The guest PE.** `src/main.zig:104` takes the positional path, and
  `src/loader/registry.zig:318` loads it through
  `src/loader/module.zig:143`, which reads the whole file into memory
  (`src/loader/module.zig:167`). The bytes are untrusted: headers, import
  names, resources, and the code itself.
- **Batch scripts.** `src/bat.zig:164` reads a `.bat` up to 10 MiB
  (`src/bat.zig:176`) and `src/bat.zig:211` interprets it into an argv the
  emulator then executes. Only a whole command word counts as the
  `echo`/`rem` keyword (`src/bat.zig:228`, `3c9a15f`), so `remark.exe`
  stays a program rather than a comment. A `CALL` target is script
  (guest) text and is anchored in `drive_c/` via `toHostPath`, not
  resolved against the host working directory (`src/bat.zig:293`,
  `src/bat.zig:299`, `6897ea1`); `parseFile` keeps its host-path
  contract only for the operator's own `.bat` argument.
- **Host CLI and environment.** `src/main.zig:104` walks argv before any
  guest runs. `src/config.zig:265` reads and validates `ZINE_WEB_HOST`,
  `ZINE_WEB_PORT`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`,
  `ZINE_CWD`, and `ZINE_SEED`; `src/config.zig:329` warns on a `ZINE_*`
  name it does not recognize rather than honoring it (the default stands;
  startup does not fail). `src/log.zig:491` reads `ZINE_LOG_LEVEL`.
  `src/fuzz/seed.zig:20` reads `ZINE_FUZZ_SEED`, reached only from the
  fuzz harness (`src/fuzz_main.zig:141`), not from a `zine` run.
  The pre-config scan honours `-o`/`--output` only before the target
  positional (`src/clispec.zig:129`): a guest argument after the target
  is not consumed as a host output mode (`3c9a15f`).
- **The native web UI.** `serverLoop` (`src/gui/web_ui.zig:274`) binds
  from `config.web_server`, which defaults to `127.0.0.1:1995`
  (`src/config.zig:19`, `src/config.zig:20`). One thread serves each
  connection (`src/gui/web_ui.zig:327`); `handleClientInner`
  (`src/gui/web_ui.zig:777`) serves static assets and the `/ws` upgrade.
  The `/ws` upgrade is gated in order: `Host` (`src/gui/web_ui.zig:808`),
  `Origin` (`src/gui/web_ui.zig:813`), method, upgrade-requested, then the
  client cap (`src/gui/web_ui.zig:831`); a present `Host` must match the
  bound host/port or a loopback alias (`hostAllowed`,
  `src/gui/web_ui.zig:767`; predicate `src/config.zig:128`), and a present
  `Origin` must match the bound origin (`src/gui/web_ui.zig:753`); a
  missing `Host` or `Origin` is allowed (`src/gui/web_ui.zig:767`,
  `src/gui/web_ui.zig:753`, §2). Static (non-`/ws`) requests carry neither
  check (`src/gui/web_ui.zig:777`).
  Concurrent WebSocket clients are capped at 8 (`src/gui/web_ui.zig:42`,
  enforced at `src/gui/web_ui.zig:831`); concurrent handler threads are
  capped at 16 (`src/gui/web_ui.zig:48`, enforced at
  `src/gui/web_ui.zig:321`), which bounds slow-loris and connect-rate
  thread exhaustion but not per-connection message rate. Messages are
  dispatched in `dispatchSocketMessage` (`src/gui/web_ui.zig:1119`):
  `command`, `open_file` (`src/gui/web_ui.zig:1155`),
  `browse_directory` (`src/gui/web_ui.zig:1188`), `launch`
  (`src/gui/web_ui.zig:1197`), `text_sync`, and `clipboard_sync`
  (`src/gui/web_ui.zig:1345`, `src/gui/web_ui.zig:1356`), among others.
  Common-dialog builders were split to `src/gui/dialogs.js` in `8002a40`,
  loaded on first dialog use (`src/gui/app.js:471`: chunk state and queue,
  load at `src/gui/app.js:505`); they are a declared digested asset
  (`src/gui/web_asset_paths.zig:57`), so the static gate covers them like
  every other asset.
- **Guest filesystem calls.** `src/win32/host_io.zig:30` and
  `src/win32/posix_fs.zig:331` turn a guest path into a host
  `open`. `GetPrivateProfileString*` reads an INI the guest names
  through `host_io.open` (`src/win32/kernel32/profile.zig:446`,
  `src/win32/kernel32/profile.zig:123` via `readIniValueInto`
  `src/win32/kernel32/profile.zig:111`), capped at the 16 KiB scratch
  buffer (`src/win32/kernel32/profile.zig:21`).
  `WritePrivateProfileString*` (`stub_WritePrivateProfileStringA`
  `src/win32/kernel32/profile.zig:499`)
  writes the same guest-named file as an idempotent upsert over the
  16 KiB scratch buffer (`696cf91`, §6); INI integer values now parse
  by prefix and the wide twins are served (`8c5375b`, `parseIniInt`
  `src/win32/kernel32/profile.zig:175`). Concurrent guest-thread
  reads serialize on `ini_buf_mutex` and copy the value out before
  returning (`src/win32/kernel32/profile.zig:16`,
  `src/win32/kernel32/profile.zig:111`, `ff6c5af`). Since `377ac60` a
  rewrite of a file past the 16 KiB cap is refused whole before the
  `O_TRUNC` open (`src/win32/kernel32/profile.zig:460`,
  `src/win32/kernel32/profile.zig:479`), so the over-cap tail cannot
  be silently deleted by the upsert.
- **Guest process and library loading.** `src/win32/kernel32/process.zig:180`
  loads a DLL from a guest path. `CreateProcessA`
  (`src/win32/kernel32/process.zig:1010`) spawns a child `zine`, capped at
  16 live children (`src/win32/kernel32/process.zig:869`) and, on native
  Linux, as its own process-group leader (`pgid = 0` at
  `src/win32/kernel32/process.zig:1319`, `da2bf57`, §5). MSVCRT
  `spawnvp` (`src/win32/msvcrt/process.zig:548`) spawns through the
  native exec path (`src/win32/msvcrt/process.zig:905`); its Linux path
  `fork`/`execve`s without setting a new group (`da2bf57`, §5).
- **Guest networking.** `src/win32/ws2_32/winsock.zig:311` exposes
  `socket`, `bind`, `listen`, `accept`, and `connect` as raw host syscalls;
  the syscall wrapper is `src/win32/ws2_32/winsock.zig:151` (sockets are
  `SOCK_CLOEXEC` at `src/win32/ws2_32/winsock.zig:155`, so they do not
  survive into a spawned child). `gethostbyname`
  (`src/win32/ws2_32/winsock.zig:970`) does real native DNS resolution.
  No allowlist, no egress policy.
- **Guest registry writes.** `RegSetValueEx*`/`RegSetValue*` now store into
  a bounded in-memory table, 256 values (`src/win32/advapi32/registry.zig:320`),
  under `registry_mutex` (`src/win32/advapi32/registry.zig:200`); they do
  not write host files. The table is per-process: a rerun starts empty.
- **The WASI host.** On wasm the same entry points exist, but filesystem
  reach is bounded by the host's preopens (`src/path_utils.zig:83`,
  `src/path_utils.zig:101`).
- **The fuzz harness.** `src/fuzz_main.zig:141` splits targets by
  thread-safety: `path` runs serially while the rest run in a CPU-sized
  pool (`src/fuzz_main.zig:148`, `3e31981`); the pool now also carries
  `config_origin`, `text_conv`, `ini`, and `json_escape` harnesses
  (`src/fuzz_main.zig:93`, `e50879f`; `src/fuzz_main.zig:94`, `e50879f`; `src/fuzz_main.zig:95`, `862632b`;
  `src/fuzz_main.zig:96`, `031f6fe`), the last holding the guest-text
  JSON escapers to one decoded contract (§5); so a harness touching
  process-wide state must be named serial or it shares state with the
  pool. Two further pooled harnesses joined since (`f3a3cfd`):
  `wide_printf` (printf terminator/width contract,
  `src/fuzz_main.zig:100`, `src/fuzz/replay.zig:311`) and `datetime`
  (calendar/format contract, `src/fuzz_main.zig:101`,
  `src/fuzz/replay.zig:315`). Two more joined in `45193ce`: `demangle`
  (MSVC demangler scratch-compose contract over guest-chosen names,
  `src/fuzz_main.zig:102`, `src/fuzz/demangle.zig:1`) and `web_path`
  (static-asset path gate over raw request targets,
  `src/fuzz_main.zig:103`, `src/fuzz/web_path.zig:1`).

Inputs the code treats as trusted that arrive from outside:

- **Request headers.** `Host` (`src/gui/web_ui.zig:767`) and `Origin`
  (`src/gui/web_ui.zig:753`) are checked when present, `Host` first
  (`src/gui/web_ui.zig:808`; `Host` check added in `65bb29a`); a request
  that omits either is accepted (each function returns `true` when its
  header is absent). `Host` is refused when it is not the bound host plus
  configured port, or (on a loopback bind) a loopback alias with that
  port (`src/config.zig:128`); `Origin` is refused when it is not the
  bound origin (`src/config.zig:99`). No header is authenticated.
  `Accept-Encoding`
  only selects a precompressed body.
- **Filenames.** A guest path is translated, not authorized. `toHostPath`
  (`src/path_utils.zig:452`) sends `Z:` to `/` (`src/path_utils.zig:475`)
  and normalizes an absolute POSIX path anchored at `/`
  (`src/path_utils.zig:506`): `.`/`..`/`//` no longer pass through
  verbatim (`5b9c395`), so `/drive_c/x/../../etc/passwd` resolves to
  `/etc/passwd` rather than escaping `drive_c/` unresolved — the POSIX
  spelling still names any host path, it just cannot smuggle `..`
  segments past the anchor.
- **Child arguments.** Both spawners insert `--` before the spawned PE
  path, so a guest-chosen path or tail cannot be re-parsed as host
  options (`src/win32/kernel32/process.zig:1061`,
  `src/win32/msvcrt/process.zig:631`). The tail itself is forwarded; the
  kernel spawner's argv array is 16 (`src/win32/kernel32/process.zig:1057`).
  `SearchPathA` probes candidates through `toHostPath` so a guest name
  is anchored in `drive_c/` (or the host root for `Z:\`) instead of
  resolving verbatim against the host working directory
  (`src/win32/kernel32/file.zig:1048`, `6897ea1`); `SearchPathW` narrows
  the wide inputs and runs the narrow search, widening the hit
  (`src/win32/kernel32/file.zig:1195`, registered at
  `src/win32/kernel32.zig:398`). Wide named-object twins now narrow
  instead of reading UTF-16 as CP1252: `RemoveDirectoryW`
  (`src/win32/kernel32/path.zig:340`, registered `src/win32/kernel32.zig:408`,
  `2757de0`), `CreateFileMappingW` (`src/win32/kernel32/file.zig:1957`,
  registered `src/win32/kernel32.zig:93`) and `OpenFileMappingW`
  (`src/win32/kernel32/file.zig:1944`, registered
  `src/win32/kernel32.zig:484`, backed by `stub_OpenFileMappingA` at
  `src/win32/kernel32/file.zig:1925`). Named kernel objects fold case/NFD
  (`eqlIgnoreCaseName` `src/text_utils.zig:231` via `findByNameLocked`
  `src/win32/kernel32/sync.zig:321`, `2757de0`); `truncateUtf8`
  (`src/text_utils.zig:122`) now rejects overlong/surrogate heads by
  re-validating each accepted prefix (§5).

Surface added by build and deployment:

- `-Dexternal-stubs` makes the loader search `<exe>/dll` for stub DLLs
  (`src/runner.zig:88`). A stub planted there runs as the host.
- `-Dfltk` links a native GUI backend (`src/gui/renderer.zig:18`). It
  adds no network listener.
- `zig build sbom` emits a CycloneDX inventory (step at `build.zig:1192`,
  generator `addSbom` at `build.zig:916`). It is a record of what shipped,
  not a control.
- The gate's Python toolchain. `tests/check.sh:105` pins `python3` exactly
  in `.python-version` and refuses any other interpreter (CI installs it
  with `actions/setup-python` pinned by commit SHA,
  `.github/workflows/ci.yml:159`); `PYTHONHASHSEED=0` and
  `PYTHONDONTWRITEBYTECODE=1` are pinned in the gate (`tests/check.sh:34`)
  and CI (`.github/workflows/ci.yml:34`). PyYAML, which parses the
  workflow, is pinned in `tests/requirements.txt` with sha256 hashes
  beside `websocket-client`, installed in CI from that manifest with
  `--require-hashes`, and version-checked by the gate — refused at any
  other version by its preflight (`tests/check.sh` `check_scripts`) — a
  recorded gate input, not a
  control over shipped artifacts. The same pinning now covers the gate's
  `shellcheck` and `readelf`/binutils: CI installs SHA-512-verified pinned
  `.deb` archives (`.github/workflows/ci.yml:250`, `8192d37`) and
  `tests/check.sh:128` refuses any other installed package version, read
  from the install step's `version=` lines; `libfltk1.3-dev` joins them
  the same way (`.github/workflows/ci.yml:219`, `8192d37`). CI's pip
  install is bounded (`--timeout 30 --retries 2`,
  `.github/workflows/ci.yml:177`, `a5d2d2a`), and since `4f59934` the
  `shellcheck`/`binutils` `.deb` downloads carry the same 30-second
  timeout and two retries (`.github/workflows/ci.yml:260`,
  `.github/workflows/ci.yml:266`); the gate's required-tool list now
  names `head` and `dpkg-query`, which its version checks already used
  (`tests/check.sh:39`, `4f59934`, `7275ce0`). Since `f4cf6ac` a host
  without `dpkg-query` (Arch, Fedora, Alpine) is checked against the
  tools' own upstream version lines with the Debian patch revision
  stripped, instead of failing with every version reading as none
  (`tests/check.sh:154`, `tests/check.sh:161`); building for a target
  with no platform backend now fails at compile time naming the
  supported hosts (`src/platform.zig:1`, `f4cf6ac`) instead of
  selecting the Linux x86 backend and failing later. Since `16e149f`
  the gate pins `ZIG_GLOBAL_CACHE_DIR`/`ZIG_LOCAL_CACHE_DIR` inside the
  gitignored `.zig-cache/` (`tests/check.sh:48`), so an ambient or
  poisoned `~/.cache/zig` cannot change what a gate build reuses; a
  caller that sets either explicitly keeps its value. Dependency-
  update proposals arrive as reviewable pull requests, never as silent
  drift: Dependabot proposes weekly `github-actions` and `pip`
  (directory `/tests`) updates, capped at five open pull requests each,
  and merging still requires re-deriving the pip hashes in
  `tests/requirements.txt` and re-checking the SBOM pins in `build.zig`
  (`.github/dependabot.yml:1`, `e6cc0d5`). The SBOM now also names the
  linked Wasmer version from its preflighted header triple and fails
  configure when that triple does not parse (`build.zig:1278`,
  `build.zig:90`, `e6cc0d5`), and the gate's `check_sbom` step verifies
  the generated inventory including that triple (`tests/check.sh:953`,
  `e6cc0d5`). The gate's `check_tests` step walks
  the static import graph from `src/test_root.zig` and fails on any
  tracked test-bearing source it does not reach, so a new test file
  nobody imports cannot pass silently (`tests/check.sh:867`, `9b8d0b0`).

## 2. Trust boundaries and data flow

**Operator to process.** The operator chooses the PE, the argv, and the
environment. `src/config.zig:265` validates shape (an address literal, a
non-zero port, a numeric clock) and rejects a malformed value; an unknown
`ZINE_*` name is warned about and ignored (`src/config.zig:329`). Nothing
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

**Browser to web UI.** `hostAllowed` (`src/gui/web_ui.zig:767`, gate
`src/config.zig:128`) runs before `originAllowed` (`src/gui/web_ui.zig:753`,
gate `src/config.zig:99`) on the `/ws` upgrade (`src/gui/web_ui.zig:808`);
static asset requests carry neither check. Each compares against the
bound host and configured port (loopback bind also accepts the loopback
aliases). A missing `Host` or `Origin` is accepted (HTTP/1.0 and
non-browser clients). A web client that passes can do everything the
message list above allows, including `launch`.

**Web UI to guest.** `open_file` (`src/gui/web_ui.zig:1155`), `launch`
(`src/gui/web_ui.zig:1197`), and `browse_directory`
(`src/gui/web_ui.zig:1188`) are confined to `drive_c/` by
`virtualPathToDriveC` (`src/path_utils.zig:364`) and handed to
`deliverLaunch` (`src/gui/web_ui.zig:410`). The other message types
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
`CreateProcessA` (`src/win32/kernel32/process.zig:1010`) copies the host
environment minus `ZINE_*` and re-adds only the parent's effective
settings from live globals (`ZINE_LOG_LEVEL` at
`src/win32/kernel32/process.zig:1246`; tracing, profiling, `ZINE_CWD`,
and a non-default web bind at `src/win32/kernel32/process.zig:1249`,
`92a279c`; spawn at `src/win32/kernel32/process.zig:1320`). MSVCRT
`spawnvp` (`src/win32/msvcrt/process.zig:548`) drops `ZINE_*` the same way
(`src/win32/msvcrt/process.zig:795`, `src/win32/msvcrt/process.zig:809`)
and additionally drops host loader variables by prefix — every `LD_*` /
`DYLD_*` name plus `GCONV_PATH`, case-insensitive (`isHostLoaderVar`,
`8b31979` for the MSVCRT half; prefix filter `src/win32/shared.zig:274`,
widened from a name list in `65bb29a`; sites at
`src/win32/msvcrt/process.zig:796` and `src/win32/msvcrt/process.zig:810`).
Since `6897ea1` `CreateProcessA` drops the same shared prefix filter
case-insensitively at both its inherited loop and its guest-override loop
(`src/win32/kernel32/process.zig:1230`,
`src/win32/kernel32/process.zig:1240`), so a guest `putenv` of a
loader variable no longer reaches a kernel-spawned child either
(§4). The `ZINE_*` drop in both spawners folds case the same way
(`src/win32/kernel32/process.zig:1229`, `src/win32/kernel32/process.zig:1239`;
`src/win32/msvcrt/process.zig:795`, `src/win32/msvcrt/process.zig:809`;
`65bb29a`). A guest-set `ZINE_CWD` or `ZINE_TRACE` therefore
cannot reconfigure the child emulator through either path; non-`ZINE_*`,
non-loader host variables still pass through both. Both spawners then
re-add the parent's deterministic-run settings to the child-process env
only — `ZINE_SEED`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`
(`src/win32/kernel32/process.zig:1283`, `src/win32/msvcrt/process.zig:848`,
`4017923`) — and since `92a279c` also re-adds the parent's effective
diagnostics and bind from live globals, never guest-set strings:
`ZINE_TRACE`/`ZINE_TRACE_INSN`/`ZINE_PROFILE` presence,
`ZINE_CWD`, and `ZINE_WEB_HOST`/`ZINE_WEB_PORT` when non-default
(`src/win32/kernel32/process.zig:1249`, `src/win32/msvcrt/process.zig:824`).
Guest-visible reads strip every inherited `ZINE_*`:
`getEnvValue` (`src/win32/kernel32/process.zig:742`, strip at
`src/win32/kernel32/process.zig:765`) and `GetEnvironmentStringsA`/`W`
(`src/win32/kernel32/process.zig:1390`, `src/win32/kernel32/process.zig:1433`)
skip them, folding case, and MSVCRT `getenv`
(`src/win32/msvcrt/process.zig:935`, strip at
`src/win32/msvcrt/process.zig:978`) does the same, so
the propagated seed is not readable as a guest variable. A guest-set
`ZINE_*` override still wins over the inherited block on its own reads.
Since `cac0680` the enumeration copies strip the same inherited entries:
`guestEnvEntryHidden` (`src/win32/msvcrt/state.zig:41`, name test
`isOperatorEnvEntry` at `src/win32/msvcrt/state.zig:33`, re-export
`src/win32/msvcrt.zig:24`) skips an inherited
`ZINE_*` entry unless the guest overrode that name, and the loader
applies it to both the PEB block and the guest `envp` copy
(`src/main.zig:664`, `src/main.zig:689`; MSVCRT `_environ` rebuild at
`src/win32/msvcrt/process.zig:377`). A guest that enumerates the block
therefore no longer learns the operator's `ZINE_*` settings (bind,
root, seed) that named reads already hid. Both spawners also anchor
the executable name through `toHostPath` before exec (`cac0680`):
`CreateProcessA` at `src/win32/kernel32/process.zig:1030` and the
`spawnvp` sibling and fallback resolutions at
`src/win32/msvcrt/process.zig:651` and `src/win32/msvcrt/process.zig:670`,
so a `..\\..\\evil.exe` or absolute guest spelling anchors in
`drive_c/` instead of resolving against the host working directory.
Child argv is `[zine, \"--\", <path>]`
(`src/win32/kernel32/process.zig:1061`, `src/win32/msvcrt/process.zig:631`),
so a leading-dash guest name cannot be re-read as a `zine` flag.
Since `da2bf57` the kernel spawner also starts the child as its own
process-group leader (`pgid = 0`, `src/win32/kernel32/process.zig:1319`),
so `signalChildGroup` (`src/win32/kernel32/process.zig:22`, group kill
with single-pid fallback on `ESRCH`) can reap the child's helpers too
at `TerminateProcess` and on guest exit (section 5). The MSVCRT Linux path
still `fork`/`execve`s with no new group (section 1, section 6).

**Build to runtime.** `addSbom` (`build.zig:925`) hashes the vendored
`src/gui/van.min.js` and refuses to build on drift against
the recorded digest (`build.zig:946`). The zig-toml pin is checked the
same way (commit `build.zig:845`, hash `build.zig:852`, checks
`build.zig:927`). A linked
FLTK whose headers declare no parseable version now fails configure
instead of entering the SBOM as the bare `1.3` series
(`build.zig:1272`), and a linked Wasmer whose header declares no
`WASMER_VERSION_*` triple fails configure the same way
(`build.zig:1278`, parser `build.zig:90`, `e6cc0d5`). The gate's PyYAML is pinned at 6.0.1 with both
wheel hashes re-checked against `tests/requirements.txt` at configure
time (`build.zig:972`, `6869bdc`). The vendored VanJS SBOM entry is a
`generic` purl, not `npm`, because the repackaged bytes match no
published npm artifact for a scanner to verify against (`build.zig:982`,
`e90863c`). The web assets are compiled
into the binary with their content hashes
(`respondStaticContent`, `src/gui/web_ui.zig:1742`, digest check
`src/gui/web_ui.zig:1743`; embedded lookup `embeddedByPath`
`src/gui/web_ui.zig:1651`), so a client fetches what the build embedded.

**Secrets.** The process reads no credential and stores none. Two things
carry operator data across a boundary: the host environment, which both
spawners forward minus `ZINE_*` (case-folded) and minus host loader
variables (`LD_`/`DYLD_` prefix, `GCONV_PATH`) to the child process
(inherited loops at `src/win32/kernel32/process.zig:1229`,
`src/win32/msvcrt/process.zig:795`; loader drops at
`src/win32/kernel32/process.zig:1230`, `src/win32/kernel32/process.zig:1240`,
`src/win32/msvcrt/process.zig:796`, `src/win32/msvcrt/process.zig:810`)
and which guest-visible reads now filter outright — an inherited `ZINE_*`
name returns null / is skipped (`getEnvValue`
`src/win32/kernel32/process.zig:742`, strip
`src/win32/kernel32/process.zig:765`;
`GetEnvironmentStringsA`/`W` `src/win32/kernel32/process.zig:1390`,
`src/win32/kernel32/process.zig:1433`, strip
`src/win32/kernel32/process.zig:1409`; MSVCRT `getenv` strip
`src/win32/msvcrt/process.zig:978`, `4017923`), so
`ZINE_SEED`/`ZINE_CWD` are not guest-readable; other non-`ZINE_*` host
variables still reach the guest via the inherited block; both spawners
drop host loader variables (`isHostLoaderVar`, `src/win32/shared.zig:274`,
`6897ea1`, widened in `65bb29a`) — other non-`ZINE_*` secrets still reach
the child either way; and diagnostics. `trace.print` emits through
`log.emit` (`src/trace.zig:35`, `src/log.zig:413`), so trace records get
the same home redaction and control-character neutralization as log
records (`neutralizeControlChars`, `src/log.zig:258`). Since `65bb29a`
DEL, C1 controls, and Unicode bidi controls are escaped (`\xNN` /
`\uXXXX` forms) and CR and LF are escaped too, so no guest byte can
terminate or reorder a log line; tab is not escaped. The
`USER`/`USERNAME`/`LOGNAME`/`EMAIL` values are redacted at the
env-tracing sites (`redactEnvValue`, `src/log.zig:352`), home paths are
redacted (`redactHome`, `src/log.zig:207`), and a response file is logged
by name and size only (`src/trace.zig:68`).

There is no database boundary, no service-to-service boundary, and no
tenant boundary.

## 3. Assets and impact

- **The host filesystem and the host user's credentials.** Reachable
  through `Z:\`, absolute POSIX paths, and guest file calls. Impact is
  reading or modifying anything the host user can, not a contained "data
  breach".
- **The host network position.** A guest socket connects, listens, and
  accepts as the host user (`src/win32/ws2_32/winsock.zig:311`).
- **The operator's environment.** A spawned child inherits the host
  environment minus `ZINE_*` (inherited loops at
  `src/win32/kernel32/process.zig:1229`, `src/win32/msvcrt/process.zig:795`),
  plus only the parent's effective `ZINE_LOG_LEVEL`, tracing/
  profiling presence, `ZINE_CWD`, non-default web bind, and
  `ZINE_SEED`/virtual-clock values (§2, `92a279c`). Guest-visible
  reads strip inherited `ZINE_*` outright (`4017923`, §2); a guest program
  still sees every other non-`ZINE_*` secret the operator exported, in
  either process. Both spawners drop host loader variables
  (`isHostLoaderVar`, `src/win32/shared.zig:274`, `6897ea1`, §2); other
  secrets still pass.
- **Host compute and file descriptors.** One PE is mapped whole
  (`src/loader/module.zig:167`, `src/loader/module.zig:212`), one web
  client sends frames up to `max_ws_message_len`
  (`src/gui/web_ui.zig:508`); concurrent WebSocket clients are capped at
  8 (`src/gui/web_ui.zig:42`) and handler threads at 16
  (`src/gui/web_ui.zig:48`), and the guest can spawn 16 children
  (`src/win32/kernel32/process.zig:869`). Guest threads are likewise
  capped at 32 (`src/win32/thread_limits.zig:14`, `68e2b57`). Exhausting these stalls the
  host process, not a quota bucket.
- **The operator's clipboard and terminal.** `clipboard_sync` writes the
  shared clipboard (`src/gui/web_ui.zig:1356`). Guest text in a log or
  trace record passes through `log.emit` (`src/log.zig:413`), which now
  escapes DEL, C1, bidi, CR, and newline (`neutralizeControlChars`,
  `src/log.zig:258`, `65bb29a`), so a
  guest string cannot forge a log record that reads as a host record.
- **The emulator's own integrity.** Guest code and host stubs share one
  address space. A memory-safety fault in a stub is host code execution.

## 4. Threats per boundary

**Guest to host filesystem**

- Tampering and information disclosure: `Z:\...` and an absolute POSIX
  path reach the host root (`src/path_utils.zig:475`,
  `src/path_utils.zig:506`). `SearchPathA` previously ignored its path
  argument and probed a guest path verbatim against the host working
  directory; since `6897ea1` it probes through `toHostPath`, so a hit
  under `drive_c/` reads back as a `C:\` name and stays reopenable
  through the same translation (`src/win32/kernel32/file.zig:1048`).
- Tampering (concurrent guest threads, `d5cc21c`, extended `9161cce`):
  the file-mapping slot/view/native-map tables, the find-handle pool,
  the shared wide-conversion buffer, the modal-dialog flags, the
  message-queue head/tail pair, the global-atom table and counter,
  the class table and registered-message counter, the menu table, the
  guest env-override and env-cache stores, the advapi32 registry
  handle/value tables, and the shared INI read buffer (later
  `ini_buf_mutex` + copy-out, `ff6c5af`) were mutated by guest threads and read by the
  web-UI thread without synchronization; each now serializes or
  atomically publishes (§5). The module registry
  (`src/loader/registry.zig:270`) and the window-info table
  (`src/win32/user32.zig:640`) later closed the same way (§5). The
  `ShellExecute` title/name slices (`src/win32/shell32/shell.zig:231`)
  hold `wideToUtf8` results only for the synchronous `showMessageBox`
  call, so the shared-buffer race closed there by construction even
  though that call site took no copy-out. Two of the `d5cc21c` tables
  were later re-expressed without semantic change — the
  32-guest-thread cap moved to a dependency-free leaf
  (`src/win32/thread_limits.zig:14`, `68e2b57`) — and guest dialog
  JSON escaping gained a fuzz harness holding all three escapers to one
  decoded contract (`src/fuzz/json_escape.zig:1`, `031f6fe`, §5). The
  Winsock static result buffers (`inet_ntoa`, hostent) gained
  `winsock_static_mutex` (`b746d7b`, `src/win32/ws2_32/winsock.zig:854`).
- Denial of service: `Module.load` allocates and reads the whole file
  (`src/loader/module.zig:167`) and maps `SizeOfImage`
  (`src/loader/module.zig:212`). Files over `maxInt(u32)` are refused
  before allocation (`src/loader/module.zig:163`); below that, no quota.
  Header sizes are checked against both mappings
  (`src/loader/module.zig:235`); the staging copy is freed after section
  copy so it no longer doubles a loaded PE's resident bytes for its
  lifetime (`src/loader/module.zig:360`, `2e2cf89`).
- Elevation: a DLL the guest names is loaded and its entry point runs in
  the host (`LoadLibraryA`, `src/win32/kernel32/process.zig:180`; `DllMain`
  dispatch inside it). A `Z:\...` DLL path
  reaches the host root through `toHostPath`, so the `drive_c/`
  anchoring does not cover it.

**Guest to host process**

- Tampering: `CreateProcessA` re-executes the emulator with a
  guest-chosen path and a guest-chosen argument tail
  (`src/win32/kernel32/process.zig:1010`). The `--` separator
  (`src/win32/kernel32/process.zig:1320`) keeps the tail from being parsed
  as host options; the path is translated, the arguments are forwarded.
  MSVCRT `spawnvp` resolves a bare command name against its sibling
  directory through `toHostPath` (`src/win32/msvcrt/process.zig:651`),
  so a `..` in the guest argv[0] directory cannot escape `drive_c/`
  unresolved (`5b9c395`).
- Information disclosure (narrowed in `6897ea1`): an argument beginning
  with `@` makes the MSVCRT spawner read up to 4096 bytes through
  `toHostPath`, anchoring the name in `drive_c/` rather than the host
  working directory (`src/win32/msvcrt/process.zig:709`, `6897ea1`).
  The bytes are discarded; the fact of the read and its size are traced
  (response-file trace site, `src/win32/msvcrt/process.zig:726`). An absolute POSIX or `Z:` name
  still reaches the host root through that anchor (rank 1).
- Environment injection: a guest-set `ZINE_*` variable would configure a
  spawned child emulator (`ZINE_CWD` relocates its root, `ZINE_TRACE`
  dumps guest memory). Both spawners drop inherited and guest-set
  `ZINE_*` and re-add only the parent's effective settings from live
  globals — log level, tracing/profiling presence, `ZINE_CWD`, a
  non-default web bind (`92a279c`), plus deterministic-run settings
  (`ZINE_SEED`/virtual clock, child-process env only, `4017923`, §2)
  (`src/win32/kernel32/process.zig:1246`,
  `src/win32/msvcrt/process.zig:788`). Inherited `ZINE_*` entries are also
  hidden from the guest enumeration blocks unless the guest overrode the
  name (`cac0680`, §2). Host *loader* variables, once the
  gap `8b31979` closed on the MSVCRT path only, are now dropped on both
  paths from the shared prefix filter (`isHostLoaderVar`,
  `src/win32/shared.zig:274`, `6897ea1`; widened to the `LD_`/`DYLD_`
  prefix plus `GCONV_PATH` in `65bb29a`, because an exact-name list
  silently misses unlisted loader knobs such as `LD_PROFILE`):
  MSVCRT `spawnvp` sites at `src/win32/msvcrt/process.zig:796` and
  `src/win32/msvcrt/process.zig:810`, `CreateProcessA` sites at
  `src/win32/kernel32/process.zig:1230` and
  `src/win32/kernel32/process.zig:1240`, because a forwarded
  `LD_PRELOAD` would load a guest library into the fresh child's host
  process before it starts. Other non-`ZINE_*` host variables still
  pass through both spawners. The executable name itself is anchored
  the same way (`cac0680`): `CreateProcessA` resolves its target
  through `toHostPath` (`src/win32/kernel32/process.zig:1030`) and
  `spawnvp` resolves sibling and bare names through `toHostPath`
  (`src/win32/msvcrt/process.zig:651`, `src/win32/msvcrt/process.zig:670`),
  so a guest `..\\..\\evil.exe` spelling cannot resolve against the
  host working directory; an absolute POSIX or `Z:` spelling still
  anchors at the host root (rank 1).
- Denial of service: the child table is 16
  (`src/win32/kernel32/process.zig:869`) and the argv array is 16
  (`src/win32/kernel32/process.zig:1057`). Both fail closed once full.
  Closed/reaped slots recycle (`1827437`): `releaseChildSlot` frees a
  failed-spawn reservation and `reapExitedChildren` polls unwaited
  children (`src/win32/kernel32/process.zig:942`,
  `src/win32/kernel32/process.zig:973`), so a guest that closes handles
  without waiting no longer pins entries to process exit. Handle
  wrap-aliasing is now bounded by construction (`da2bf57`): child,
  thread, and kernel-object handles derive their low bits from the
  claimed slot (`adoptReservedChild` `src/win32/kernel32/process.zig:948`,
  `handleForSlot` `src/win32/kernel32/process.zig:1558` via
  `claimThreadInfo` `src/win32/kernel32/process.zig:1587`,
  `kernelHandleForSlot` `src/win32/kernel32/sync.zig:231`), so a
  create/close loop cannot march a bare counter onto a live slot. The guest
  environment-override table is likewise bounded at 4096 names
  (`src/win32/msvcrt/state.zig:162`, `1827437`): past the cap new names are
  refused while updates/deletes of stored names still work, so cycling
  distinct `putenv` names cannot grow the page-allocated list or slow
  every linear-scan lookup without bound. On guest exit both exit paths
  now reap still-running children instead of orphaning them as host
  zombies (`74fda84`): `reapAllChildrenOnExit`
  (`src/win32/kernel32/process.zig:107`, SIGTERM then SIGKILL, called from
  `ExitProcess` at `src/win32/kernel32/process.zig:161` and MSVCRT
  `exit` at `src/win32/msvcrt/process.zig:443`); `posix_fs.open` marks
  non-Linux-raw fds close-on-exec (`markCloexec`,
  `src/win32/posix_fs.zig:37`, applied at `src/win32/posix_fs.zig:376`),
  so a guest fd no longer keeps a file or port alive inside a spawned
  child. A still-running child deliberately SIGTERMed at exit is a
  documented side effect of the reap, not a silent leak.
  `CreateProcessA`/`GetWindowThreadProcessId`
  report guest handle-derived ids, not the host pid
  (`src/win32/kernel32/process.zig:1341`, `src/win32/user32/window.zig:1803`,
  `4017923`) — information disclosure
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
  bind address and speak HTTP is a client (`src/gui/web_ui.zig:274`).
  A browser page from a foreign origin or naming a foreign `Host` is
  refused on `/ws` (`65bb29a`, `src/gui/web_ui.zig:808`,
  `src/gui/web_ui.zig:813`); a missing `Host`/`Origin` is accepted, and
  static asset requests carry neither check (`src/gui/web_ui.zig:777`).
- Elevation: `launch` runs a PE the client names, confined to
  `drive_c/` (`src/gui/web_ui.zig:1197`, `deliverLaunch`
  `src/gui/web_ui.zig:410`).
- Tampering: `clipboard_sync` and `text_sync` overwrite shared state
  the guest reads (`src/gui/web_ui.zig:1345`, `src/gui/web_ui.zig:1356`).
  Dialog answers are type-checked before they reach the guest: a
  present-but-wrong-typed or out-of-range field is refused by name
  instead of silently taking the absent-field default
  (`optionalBool` `src/gui/web_ui.zig:720`, `jsonInt`
  `src/gui/web_ui.zig:523`, `parsePrintRequest` `src/gui/web_ui.zig:564`,
  `src/gui/web_ui.zig:657`, `486dc37`; extended to `resize` `sizeType`,
  `wheel` `x`/`y`, `open_file` `dir`, `find_action` `replaceText` in
  `bc6049d`); absent fields still default.
  An `open_file` with no dialog waiting answers the same
  one-program-at-a-time error as `launch` (`src/gui/web_ui.zig:1184`).
- Denial of service: one frame is capped at `max_ws_message_len`
  (`src/gui/web_ui.zig:508`), one text payload at 64 KiB
  (`src/gui/web_ui.zig:492`), and `accept` gives up after repeated
  failures (`src/gui/web_ui.zig:305`, backoff via `acceptRetryDelayMs` at `src/gui/web_ui.zig:352`). One thread is spawned per
  connection up to 16 concurrent handlers (`src/gui/web_ui.zig:48`,
  `src/gui/web_ui.zig:321`); concurrent WebSocket clients are capped at
  8 (`src/gui/web_ui.zig:42`, `src/gui/web_ui.zig:831`). The guest-side
  edit cache is now bounded at the same 64 KiB before any growth
  allocation (`377ac60`, `src/gui/renderer.zig:198`), covering
  `WM_SETTEXT` and FLTK typing paths the `text_sync` cap never reached.
  There is still no message-rate limit.
- Header gap — closed in `8502553`: error responses now carry the full
  security header set (`src/gui/web_ui.zig:443`, applied at
  `src/gui/web_ui.zig:459`) and a `304` repeats
  `Content-Security-Policy` too (`src/gui/web_ui.zig:1798`).
- Tampering (closed in `28052a8`): guest dialog strings are inserted as
  text nodes, never `innerHTML` (`src/gui/app.js:572`); dialog title and
  other guest labels go through `setGuestText` (`src/gui/app.js:874`).
  Element dialog content is appended as a DOM node built by the client
  (`src/gui/app.js:561`), not parsed from guest markup. Guest strings
  that cross as JSON to every client (menu text, file-dialog filter
  descriptions) now escape control bytes as `\u00XX` so a raw byte
  cannot corrupt the whole frame (`8b31979`, `src/win32/user32/menu.zig:284`,
  `src/win32/comdlg32/dialogs.zig:621`); the three escapers share one
  decoded contract, fuzz-held (`src/fuzz/json_escape.zig:1`, `031f6fe`).

**Guest to logs**

- Tampering: `trace.print` emits through `log.emit` (`src/trace.zig:35`,
  `src/log.zig:413`),
  so home redaction and control-character neutralization
  (`neutralizeControlChars`, `src/log.zig:258`) cover trace records too.
  Newline no longer survives neutralization — it is escaped as `\x0a`
  (`src/log.zig:258`, `8502553`) — so a guest string cannot forge a
  host-looking log record; tab still survives. Since `65bb29a` the
  multi-byte bidi controls (U+061C, U+200E..U+200F, U+202A..U+202E,
  U+2066..U+2069) and stray C1 bytes `0x80..0x9f` escape as `\xXX` per
  byte (`src/log.zig:258`, `src/log.zig:289`), CR is escaped too, so a
  guest name cannot reorder or invisibly alter the rendered record; DEL
  `0x7f` was already escaped. A trace buffer overflow
  keeps the fitting prefix and names the claimed length through
  `log.emit` (`430dbfa`, `src/trace.zig:42`); before it, `cc8ccc4`'s
  fixed literal carried no guest data.

**Build to runtime**

- Tampering: a changed `van.min.js` or zig-toml pin fails the build
  (`build.zig:946`, `build.zig:925`). A linked FLTK with
  no parseable header version fails configure (`build.zig:1272`) rather
  than shipping a series-only SBOM record; a linked Wasmer with no
  `WASMER_VERSION_*` triple fails configure the same way
  (`build.zig:1278`, `e6cc0d5`). A stub DLL dropped beside an
  `-Dexternal-stubs` binary is loaded with no hash check (`src/runner.zig:88`).

## 5. Mitigations mapping

| Control | Where | Covers | Does not cover |
|---|---|---|---|
| Loopback bind by default | `src/config.zig:19`, `src/config.zig:20`; `isLoopback` at `src/config.zig:59` (parsed via `IpAddress`, so every loopback spelling classifies alike, `60970ab`) | remote attackers under the default configuration | a non-loopback `ZINE_WEB_HOST`; the bind is not authentication |
| Startup validation | `src/config.zig:265` | a malformed host, port, clock, or guest cwd | anything after startup; shape only |
| Unknown `ZINE_*` warning | `src/config.zig:329` | a misspelled knob passing silently | enforcement: the default stands and startup continues |
| `Host` + `Origin` allowlists | `Host`: `src/gui/web_ui.zig:767`, `src/config.zig:128`, checked first at `src/gui/web_ui.zig:808` (`65bb29a`); `Origin`: `src/gui/web_ui.zig:753`, `src/config.zig:99`, at `src/gui/web_ui.zig:813`; non-loopback gate at `src/config.zig:106` | a DNS-rebinding page naming a foreign host, or a browser page on another origin, opening `/ws` | a client that sends neither header (accepted by both helpers); a non-browser client can send the bound `Host` and no `Origin`; static asset requests carry neither check (`src/gui/web_ui.zig:777`); on a non-loopback bind only the bound host's own origin passes (`src/config.zig:106`) |
| Guest-visible `ZINE_*` + loader-prefix env strip (spawn side, case-folded) | `ZINE_*`: kernel `src/win32/kernel32/process.zig:1229`, `src/win32/kernel32/process.zig:1239`, MSVCRT `src/win32/msvcrt/process.zig:795`, `src/win32/msvcrt/process.zig:809`; loader prefix `LD_`/`DYLD_`+`GCONV_PATH` (`isHostLoaderVar`, `src/win32/shared.zig:274`, `65bb29a`) at kernel `src/win32/kernel32/process.zig:1230`, `src/win32/kernel32/process.zig:1240`, MSVCRT `src/win32/msvcrt/process.zig:796`, `src/win32/msvcrt/process.zig:810` | a differently-cased `zine_cwd=` / `ld_preload=` spelling configuring the child emulator or loading a guest library into the fresh child host process (`65bb29a`) | other non-`ZINE_*`, non-loader host variables; a future loader knob outside the `LD_`/`DYLD_` prefixes (only `GCONV_PATH` is named) |
| `virtualPathToDriveC` | `src/gui/web_ui.zig:1155`, `src/gui/web_ui.zig:1188`, `src/gui/web_ui.zig:1197`, `src/path_utils.zig:364` | `open_file`, `browse_directory`, `launch` | every other message type; the static-file branch |
| Declared-asset allowlist | `staticPathGate` (`src/gui/web_ui.zig:1622`), lookup `isDeclaredAsset` (`src/gui/web_ui.zig:1598`) | a request for a file under `src/gui/` that the build did not list (`src/gui/web_asset_paths.zig:38`); `..`/`%2e`/`%00` rejected first (`src/gui/web_ui.zig:1622`) | the disk path is still derived from the request and served by `respondAssetFromDisk` (`src/gui/web_ui.zig:1035`); safety is the lookup, not the prefix |
| Content hashing of web assets | `respondStaticContent` (`src/gui/web_ui.zig:1742`, digest check `src/gui/web_ui.zig:1743`) (embedded lookup `embeddedByPath` `src/gui/web_ui.zig:1651`) | a stale or swapped embedded asset (digest mismatch is a 404) | assets served from disk in a dev tree via `respondAssetFromDisk` (`src/gui/web_ui.zig:1035`) |
| Security response headers | `src/gui/web_ui.zig:443`, `src/gui/web_ui.zig:1798` | clickjacking, sniffing, and script injection on asset responses; error responses too (`src/gui/web_ui.zig:443`, applied at `src/gui/web_ui.zig:459`); `304` repeats the policy (`src/gui/web_ui.zig:1798`) | asset CSP still allows `'unsafe-inline'` for styles (`staticCsp`, `src/gui/web_ui.zig:1737`) |
| `toHostPath` anchoring | `src/path_utils.zig:452`, `src/path_utils.zig:475`, `src/path_utils.zig:506` | `..` escaping `drive_c/` or `/` unresolved; absolute POSIX `.`/`..`/`//` smuggling (`5b9c395`) | `Z:` and absolute POSIX paths, which are anchored at the host root |
| Child-process cap | `src/win32/kernel32/process.zig:869`, `src/win32/kernel32/process.zig:1057` (guest-thread cap 32 at `src/win32/thread_limits.zig:14`, `68e2b57`) | unbounded `CreateProcessA` | the 16 children that do run |
| Spawn separator and env filter | `src/win32/kernel32/process.zig:1320`, `src/win32/msvcrt/process.zig:631`; env filter at `src/win32/kernel32/process.zig:1229`, `src/win32/msvcrt/process.zig:795`; guest-visible `ZINE_*` strip at `src/win32/kernel32/process.zig:765`, `src/win32/msvcrt/process.zig:978` (`4017923`); parent effective diagnostics/bind re-added from live globals (`92a279c`) at `src/win32/kernel32/process.zig:1249`, `src/win32/msvcrt/process.zig:824`; seed/clock re-added to child-process env only at `src/win32/kernel32/process.zig:1283`, `src/win32/msvcrt/process.zig:848`; shared loader-var drop (`isHostLoaderVar`, `src/win32/shared.zig:274`, `6897ea1`) at `src/win32/kernel32/process.zig:1230`, `src/win32/kernel32/process.zig:1240`, `src/win32/msvcrt/process.zig:796`, `src/win32/msvcrt/process.zig:810` (`8b31979` for the MSVCRT half) | guest argv parsed as host flags; guest-set `ZINE_*` configuring the child emulator (both spawners, since `8502553`; values re-added since `92a279c` come from live globals, never guest strings); operator `ZINE_*` readable as guest variables (`4017923`); inherited operator `ZINE_*` readable by guest enumeration of the PEB/`envp` blocks (`cac0680`, `src/win32/msvcrt/state.zig:41`, re-export `src/win32/msvcrt.zig:24`); host loader variables (`LD_PRELOAD` etc.) reaching a spawned child library-load on either path (`6897ea1`) | other non-`ZINE_*`, non-loader host environment still passes to the child and to guest reads |
| Guest env-override bound | `src/win32/msvcrt/state.zig:162` (`max_env_vars = 4096`, `1827437`) | unbounded growth / linear-scan slowdown from cycling distinct `putenv` names | updates/deletes still work past the cap by design; the 4096 stored names still cost a scan |
| Child/thread slot recycling | `src/win32/kernel32/process.zig:942`, `src/win32/kernel32/process.zig:973`, `src/win32/kernel32/process.zig:1587` (`1827437`); slot-derived handles (`da2bf57`): `adoptReservedChild` (`src/win32/kernel32/process.zig:948`), `handleForSlot` (`src/win32/kernel32/process.zig:1558`), `kernelHandleForSlot` (`src/win32/kernel32/sync.zig:231`) | handle/thread slots pinned for process lifetime by close-without-wait guests; zombie accumulation; a marching counter wrapping onto a live slot's handle/id | a still-running thread's slot is never recycled (`handle_closed` alone does not recycle, `src/win32/kernel32/process.zig:1604`); `DuplicateHandle` fakes keep a wrapping counter by design (no slot to derive from) |
| Child reap on guest exit + fd close-on-exec (`74fda84`, group kill `da2bf57`) | `reapAllChildrenOnExit` (`src/win32/kernel32/process.zig:107`, called `src/win32/kernel32/process.zig:161`, `src/win32/msvcrt/process.zig:443`); kernel-spawned children lead their own group (`pgid = 0` `src/win32/kernel32/process.zig:1319`) and `signalChildGroup` (`src/win32/kernel32/process.zig:22`) kills `-pid` with single-pid fallback, used at reap (`src/win32/kernel32/process.zig:116`) and `TerminateProcess` (`src/win32/kernel32/process.zig:2175`, `src/win32/kernel32/process.zig:2191`); `markCloexec` (`src/win32/posix_fs.zig:37`, applied `src/win32/posix_fs.zig:376`) | still-running spawned children (and, for kernel spawns, their helper grandchildren) orphaned as host zombies after guest exit; guest fds inherited across `execve` keeping files/ports alive past their owner | MSVCRT Linux spawns set no new group (`fork`/`execve` path), so only the leader is signalled there; a deliberately still-running child is SIGTERMed (then SIGKILLed) at guest exit; non-Linux hosts rely on the raw-open `CLOEXEC` flags alone |
| WebSocket frame, client, and handler caps | `src/gui/web_ui.zig:508`, `src/gui/web_ui.zig:492`; client cap `src/gui/web_ui.zig:42` (enforced `src/gui/web_ui.zig:831`), handler cap `src/gui/web_ui.zig:48` (enforced `src/gui/web_ui.zig:321`) | an oversized `text_sync`; unbounded concurrent WebSocket clients and handler threads (thread/fd exhaustion, slow-loris) | message rate |
| Edit-cache bound (`377ac60`) | `max_edit_text_len` (`src/gui/renderer.zig:198`), checked before allocation in `setEditTextFromSliceLocked` (`src/gui/renderer.zig:272`) and on append in `editInsertChar` (`src/gui/renderer.zig:312`) | a guest `WM_SETTEXT` or FLTK typing growing the shared edit buffer without bound (the web `text_sync` 64 KiB cap did not cover those paths) | text at the 64 KiB cap is still held and synced; other renderer buffers keep their own checks |
| PE layout bounds | `src/loader/module.zig:235`, `src/loader/loader.zig:528` | header sizes and import names walking off the mapped image | the allocation and mapping themselves; no size quota below 4 GiB |
| PE file-size ceiling | `src/loader/module.zig:163` | a >4 GiB file becoming a >4 GiB read or trapping `@intCast` (`28052a8`) | files up to 4 GiB still allocate whole |
| DLL-name fold scratch | `src/loader/registry.zig:21` | `name.len*3+1` wrapping on a 32-bit host and truncating onto another module's key (`28052a8`) | — |
| Dirent `reclen` guard | `src/loader/registry.zig:183`, `src/path_utils.zig:1169` | a short `reclen` slicing before the name field or spinning the scan (`2ce02d6`) | — |
| Guest-text-as-text-node | `src/gui/app.js:559`, `src/gui/app.js:856` | guest dialog strings parsing as markup/HTML (`28052a8`) | element (non-string) dialog content is still appended as a node (`src/gui/app.js:561`) |
| Dialog-answer type validation | `optionalBool` (`src/gui/web_ui.zig:720`), `jsonInt` helpers (`src/gui/web_ui.zig:523`), `parsePageSetupRequest` (`src/gui/web_ui.zig:657`); extended `bc6049d` | a present-but-wrong-typed `bold`/`italic`/`matchCase`/`searchDown`, or an out-of-range `size`/`copies`/page-setup integer, silently becoming the default the guest then acts on (`486dc37`, `bc6049d`) | absent fields still take the dialog defaults; other message types keep their own checks |
| `add_control` replay dedupe | `src/gui/app.js:1806`, `src/gui/app.js:1809` (`d704568`, `8db3090`: a first `add_control` for an id replaces any replayed duplicate; `3ae073f` also removed the stale prior card before adding) | one id stacking duplicate visible controls on reconnect replay (`d704568`) | — |
| Mapping-table mutex | `mapping_mutex` (`src/win32/kernel32/file.zig:303`, `973cff5`) | concurrent guest threads claiming one mapping slot twice or tearing a view entry mid-register (`d5cc21c`) | — |
| Find-handle mutex | find pool (`src/win32/kernel32/file.zig:1285`) | concurrent alloc/close of the 16-slot find pool (`d5cc21c`) | a `FindNextFile*` pointer held across another thread's close (caller-owned, `src/win32/kernel32/file.zig:1285`) |
| INI-read mutex + copy-out (`ff6c5af`) | `ini_buf_mutex` (`src/win32/kernel32/profile.zig:16`), `readIniValueInto` (`src/win32/kernel32/profile.zig:111`) | concurrent guest threads overwriting the shared 16 KiB INI buffer between read and value copy; the returned slice is a copy into the caller's buffer, never a view of the shared buffer | the write path's own upsert still runs over the same scratch buffer (`src/win32/kernel32/profile.zig:21`) |
| INI oversize rewrite refusal (`377ac60`) | `writePrivateProfileValue` (`src/win32/kernel32/profile.zig:430`), length check before the `O_TRUNC` rewrite at `src/win32/kernel32/profile.zig:460` | a >16 KiB INI truncated to the scratch buffer and rewritten, silently deleting keys past the cap (data loss by a guest write) | files at or under the cap still rewrite whole; the cap itself is unchanged |
| MSVCRT `searchenv` candidate bound (`555e4c8`) | `src/win32/msvcrt/path.zig:217` | guest-controlled `dir` + `filename` lengths overflowing the fixed 1024-byte stack candidate buffer; an over-long candidate is skipped, not copied | a candidate that fits still probes the host filesystem through the normal translation (rank 1) |
| Batch/host PATH split by shape (`ab20c81`) | `splitPathValue` (`src/runner.zig:205`), `getWin32PathDirs` (`src/runner.zig:286`), host split (`src/runner.zig:246`); batch consumer (`src/main.zig:426`) | a guest `;`-separated PATH shredding drive letters or a POSIX host PATH merging one-char dirs `a:b` into one bogus entry; each guest entry is translated to a host path like every other guest path | an untranslatable entry is kept as written and logged (`src/runner.zig:299`), so it still searches a host-relative name |
| Wide guest-string scan bound (`bfc4ff8`) | `c_span_w` (`src/trace.zig:95`) | a 65536-element (128 KiB) wide scan window; now 32768 units = 64 KiB, the same byte ceiling as `c_span` | the scan still reads guest memory up to that ceiling per call |
| Wide-conversion mutex + copy-out | `src/win32/user32/window.zig:257`, `src/win32/user32/window.zig:271` | two guest threads overwriting each other's shared `wide_conv_buf` slice; `CreateWindowExW` class+title copies out (`src/win32/user32/window.zig:551`, `d5cc21c`) | single-slice callers that hold the result across a later conversion on the same thread; `ShellAboutW`'s two slices (`src/win32/shell32/shell.zig:206`) are consumed synchronously by one `showMessageBox` call, so no cross-call hold remains there |
| Guest-thread tables extended (`9161cce`) | `global_atom_mutex` + atomic mint (`src/win32/kernel32/process.zig:2260`, atomic mint `src/win32/kernel32/process.zig:2255`), `env_vars_mutex` (`src/win32/msvcrt/state.zig:168`), `env_cache_mutex` (`src/win32/shared.zig:329`), `class_table_ex_mutex` (`src/win32/user32/class.zig:30`) + `reg_msg_mutex` (`src/win32/user32/class.zig:110`), `menu_mutex` (`src/win32/user32/menu.zig:11`), `class_table_mutex` (`src/win32/user32/window.zig:33`) | guest threads racing atom mint-and-insert, env append/read, class/menu registration, and registered-message numbering (`9161cce`) | — |
| Module registry + window tables locked | `mutex` (`src/loader/registry.zig:270`): publish-only-under-lock with a re-check after `Module.load`, lock-free search under a snapshot, `modulesInLoadOrder` copies out; `window_info_mutex` + `snapshotWindowInfo`/`snapshotAllWindowInfo` (`src/win32/user32/state.zig:162`, re-export `src/win32/user32.zig:551`, snapshots `src/win32/user32/state.zig:196`, `src/win32/user32/state.zig:208`), `hwnd_text_mutex` + `copyHwndText`, `ctrl_text_mutex` + `copyCtrlText`, `listbox_mutex`/`progress_mutex`/`updown_mutex`/`dtp_mutex`/`tooltip_mutex`/`control_class_mutex` + copy-outs, `modal_dlgproc` atomic, `cursor_count` atomic RMW | concurrent `loadModule` corrupting the hash map or mapping one DLL twice; guest threads + web/FLTK thread tearing window-info/hwnd-text/control-class entries or double-claiming one slot | per-hwnd field writes after a slot claim (no guest callback under the spinlock, by design) |
| Stub calling convention recorded at registration | `conv` field (`src/loader/env.zig:45`), `registeredConvention` (`src/calling_convention.zig:42`), dispatch reads it (`src/loader/loader.zig:328`, `src/loader/loader.zig:423`); `isThiscallExport` (`src/calling_convention.zig:53`) reads the recorded `.thiscall` (name fallback only for raw exports) | registration and dispatch drifting on the cdecl/stdcall/thiscall split for a typed export (`ca00371`) | raw/data exports with no recorded convention still fall back to DLL+name derivation (`src/calling_convention.zig:44`) |
| PE section write protection by characteristics (`28fc127`) | `protectImageSections` (`src/loader/loader.zig:264`, gate `Characteristics & SECTION_MEM_WRITE` at `src/loader/loader.zig:279`, `SECTION_MEM_WRITE` `src/pe.zig:90`); resource range always protected; table `addWritableSection` (`src/x86/memory.zig:444`), `pe_image_end` (`src/x86/memory.zig:67`), enforced `isWriteProtected` (`src/x86/memory.zig:453`) / `writeRangeAllowed` (`src/x86/memory.zig:478`); wired only in WASM (`src/wasm_main.zig:706`, child `src/wasm_main.zig:1030`) | a guest buffer overflow overwriting a non-writable image section (including `.rsrc` routinely marked writable) or a `.rsrc` section renamed to evade name-keyed protection; wrap-around `VirtualSize` leaving the image open (tests `src/loader/loader.zig:752`) | native `native_linear` path (`src/main.zig:737`, `src/x86/memory.zig:64`) never calls it and bypasses the check in `writeSlice`/`mutRange`, so native guests stay unprotected; no registered writable section leaves the WASM window unprotected by design (`src/loader/loader.zig:295` only sets `pe_image_end` when `registered > 0`) |
| Named-object fold + wide-twin narrowing (`2757de0`) | `eqlIgnoreCaseName` (`src/text_utils.zig:231`) in `findByNameLocked` (`src/win32/kernel32/sync.zig:321`); `OpenFileMappingW`/`CreateFileMappingW` (`src/win32/kernel32/file.zig:1944`, `src/win32/kernel32/file.zig:1957`) narrowing to the CP1252 store; `RemoveDirectoryW` (`src/win32/kernel32/path.zig:340`); `truncateUtf8` overlong/surrogate re-validation (`src/text_utils.zig:122`) | byte-equality splitting one Windows object into two (NFC/NFD, case) so create/open miss each other; wide names read as narrow (first char + NUL) opening/removing the wrong object; overlong `C0 80` / surrogate `ED A0 80` heads surviving truncation as valid UTF-8 | folded identity is still a single host-wide namespace: any guest thread naming the folded twin reaches the same object (rank 1/5 trust) |
| Representability clamps (`f639182`, `460122a`, `46fbaac`) | `GetLocalTime` clamp (`src/win32/kernel32/time.zig:95`), `FileTimeToSystemTime` reject (`src/win32/kernel32/time.zig:295`), virtual-clock install saturate (`src/runtime.zig:137`); MSVCRT `localtime64` clamp (`fillTmSigned`, `src/win32/msvcrt/time.zig:32`, `46fbaac`) | a far-future/pre-epoch guest clock trapping the u16 cast (debug) or wrapping the year (release); a wild 64-bit `localtime64` input trapping the `tm_year` cast | other guest-visible numeric conversions outside this set |
| Modal-dialog atomics | `src/win32/user32/dialog.zig:16` | the web-UI cancel handler racing the guest dialog loop; result stored before the dismissed flag publishes it (`d5cc21c`); `modal_dlgproc` is now an atomic too | — |
| Message-queue lock | `src/win32/user32/message.zig:2155`, `src/win32/user32/message.zig:2166` | `MsgWaitForMultipleObjects` tearing the head/tail comparison `PostMessage` writes under `pending_command_mutex` (`d5cc21c`) | — |
| Atomic counters | `src/win32/kernel32/process.zig:911`, `src/win32/user32/window.zig:406`; extended `973cff5` (service handles `src/win32/advapi32/services.zig:75`, imagelist handles `src/win32/comctl32/controls.zig:29`, comctl hwnds `src/win32/comctl32/controls.zig:119`, defer-window handles `src/win32/user32.zig:867`, capture hwnd `src/win32/user32/input.zig:49`, find hwnd/msg `src/win32/comdlg32/dialogs.zig:793`, `src/win32/comdlg32/dialogs.zig:789`) | duplicate temp-file suffixes, global atoms, child hwnds, service/imagelist/comctl handles, and find-dialog ids from concurrent guest threads (`d5cc21c`, `973cff5`) | the 16-child table itself |
| MSVCRT errno per-thread slots (`973cff5`) | `errno_threads` table (`src/win32/msvcrt/state.zig:74`, sized `MAX_GUEST_THREADS + 1`), `getErrno`/`setErrno` (`src/win32/msvcrt/state.zig:97`), `releaseErrnoForCurrentThread` (`src/win32/msvcrt/state.zig:109`) | guest threads overwriting one shared `errno` value (silent wrong-error propagation), and a recycled host thread id inheriting a stale slot | threads past the table fall back to the shared overflow slot (`src/win32/msvcrt/state.zig:74`); last-error state elsewhere keeps its own storage |
| Shared stub scratch guarded (`973cff5`) | `mapping_mutex` (`src/win32/kernel32/file.zig:303`), MSVCRT path scratch (`src/win32/msvcrt/path.zig:155`), winsock `last_host_errno` atomic store (`src/win32/ws2_32/winsock.zig:72`) | concurrent guest threads tearing shared file-mapping/find/comdlg scratch, path buffers, and host-errno captures (`973cff5`) | per-call caller-owned buffers and single-slice holds noted elsewhere |
| `GetStdHandle` selector rejection + symlink attributes (`c2f3701`) | `GetStdHandle` (`src/win32/kernel32/file.zig:812`, unknown selector gives `INVALID_HANDLE_VALUE` + `ERROR_INVALID_PARAMETER`); `fileAttributesForKind` (`src/win32/kernel32/file.zig:116`, symlink gives `FILE_ATTRIBUTE_REPARSE_POINT`) | an unknown standard-handle selector aliasing to stdin, letting a guest read/write a stream it never asked for; symlink attribute queries missing the reparse flag | the three valid selectors still map to host fds 0/1/2 by design |
| Instruction-trace enable coupling (`430dbfa`) | entry points set both trace flags (`src/main.zig:152`, `src/wasm_main.zig:109`); trace buffer serialized by `trace_mutex` (`src/trace.zig:32`) and overflow names claimed length (`src/trace.zig:42`) | `--trace-insn` silently emitting nothing (flag alone no-ops through `trace.print`), and concurrent trace records tearing the shared buffer | instruction tracing itself is unchanged; the flag remains a no-op without `enable_tracing` by design |
| Python pin + FLTK-version gate | `tests/check.sh:105`, `build.zig:1272`; gate-tool pins at `tests/check.sh:128` (`8192d37`) | an unpinned interpreter or gate tool (`shellcheck`, `readelf`/binutils) changing gate results; an unversioned FLTK shipping a series-only SBOM record (`7809f93`) | a PyYAML copy other than the `tests/requirements.txt` pin parsing the workflow (`check_scripts` refuses any other version) |
| Resource string bounds | `src/win32/user32/resource.zig:192` | `LoadStringA` reading past a mapped image | other resource walks |
| Demangler compose bound (`45193ce`) | `src/win32/imagehlp.zig:83` (1024-byte out scratch, 512-byte parameter scratch, both checked before compose); fuzz-held at `src/fuzz/demangle.zig:1`, `src/fuzz_main.zig:102` | a guest-chosen decorated name composing past either scratch into adjacent host memory (release overflow with no panic) | verbatim fallback for unrecognized names; other fixed-scratch composers outside this pair |
| Log and trace hygiene | `src/log.zig:258` via `log.emit` `src/log.zig:413`; home redaction (`redactHome`, `src/log.zig:207`), identity redaction (`redactEnvValue`, `src/log.zig:352`); trace routes through it at `src/trace.zig:35`, overflow record named at `src/trace.zig:42` (`cc8ccc4`, `430dbfa`); trace buffer serialized by `trace_mutex` (`src/trace.zig:32`, `430dbfa`) | home paths (incl. the NFD form, `src/log.zig:130`, `ab3cabe`/`3cfff55` era) and control characters in log and trace records, including embedded newlines, DEL, C1, and bidi controls (`src/log.zig:258`, `src/log.zig:289`, `65bb29a`); identity env values at the tracing sites (`src/log.zig:352`) | anything a stub prints outside `log.emit`/`trace.print` |
| Response-file trace hygiene | `trace.responseFile` (`src/trace.zig:68`, name+size only via `trace.print`) | the contents of a response file reaching the log | the read itself (`src/win32/msvcrt/process.zig:726`, `src/main.zig:580`); both now anchored via `toHostPath` (`6897ea1`) |
| Vendored-digest gate | `build.zig:845`, `build.zig:852`, `build.zig:925`, `build.zig:946`, `build.zig:972`; VanJS `generic` purl at `build.zig:982` (`e90863c`); Wasmer version transcribed from header triple (`build.zig:90`, `e6cc0d5`) | a drifted `van.min.js`, zig-toml pin, or PyYAML pin/wheel hash (`6869bdc`); a version-less Wasmer SBOM record | stub DLLs under `-Dexternal-stubs` |
| Linked-artifact hardening gate | `tests/check.sh:1170` | a native binary built with an interpreter segment or an executable stack; a failed rebuild no longer falls through to checking stale binaries (`tests/check.sh:1229`) | in-process guest execution; the deliberate absence of PIE/RELRO/stack protector (fixed image base, static link, no libc) |
| `PR_SET_NO_NEW_PRIVS` | `src/platform/native.zig:1310` | a later privilege gain on x86_64 Linux | the privileges already held; other targets |
| Winsock static-buffer mutex | `src/win32/ws2_32/winsock.zig:854` (`b746d7b`) | guest threads racing `inet_ntoa`/`gethostbyname` static buffers and leaking one lazy guest allocation | the returned pointer is still caller-owned shared storage by Win32 contract; a later call on another thread overwrites it |
| `LoadBitmap` size bound | `src/win32/user32/resource.zig:378`; cap `src/win32/gdi32/state.zig:242` (`max_dib_bytes`, 256 MiB, `8516f43`) | an `RT_BITMAP` header claiming a huge allocation | other guest-geometry allocations that do not consult the cap |
| Dependabot proposals + SBOM/gate inventory (`e6cc0d5`) | `.github/dependabot.yml:1`; Wasmer version gate (`build.zig:1278`, parser `build.zig:90`); `check_sbom` (`tests/check.sh:953`); `check_tests` import walk (`tests/check.sh:867`, `9b8d0b0`) | silent dependency drift (actions/pip propose as reviewable PRs, never auto-merge); an unversioned Wasmer shipping a version-less SBOM record; a test-bearing file unreachable from `src/test_root.zig` passing the gate silently | merging still needs human re-derivation of pip hashes and SBOM pins (`.github/dependabot.yml:1`); the walk can over-count reachability through conditional imports (`tests/check.sh:796`, noted at `tests/check.sh:864`) |
| Gate cache pin + fortify | `tests/check.sh:48` (`ZIG_GLOBAL_CACHE_DIR`/`ZIG_LOCAL_CACHE_DIR` inside the checkout, `16e149f`); `-D_FORTIFY_SOURCE=2` at `build.zig:145`, `build.zig:1514` | an ambient or poisoned global Zig cache changing gate builds; unfortified libc calls in the FLTK bridge / `zine-host` link | a caller that sets either cache var explicitly (kept by design); fortify is inert at `-O0` |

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
  in the host (`LoadLibraryA`, `src/win32/kernel32/process.zig:161`).
- **Read a host file through a response argument (narrowed).** A guest calls the
  MSVCRT spawner with `@/etc/passwd`. Since `6897ea1` the handler anchors
  the name through `toHostPath` (`src/win32/msvcrt/process.zig:709`), so
  a relative `@name` resolves under `drive_c/`, not the host working
  directory; an absolute POSIX name still names the host root file
  (rank 1). It reads up to 4096 bytes and discards them; the guest
  learns only that the read happened, via the trace. The operator's own
  argv gets the same anchored read once when tracing is on
  (`src/main.zig:580`).
- **Drive the web UI from another local user.** With the default
  loopback bind, any local process can connect, send `launch`, and run a
  PE under `drive_c/` (`src/gui/web_ui.zig:1198`). No `Origin` is
  required for a non-browser client; a present `Host` must match the
  bound host/port (`src/gui/web_ui.zig:767`), which any local client
  can send.
- **Expose the web UI.** `ZINE_WEB_HOST=0.0.0.0` binds every interface
  (`src/config.zig:41`). `originAllowed` then rejects browser origins
  other than the bound host's own (`src/config.zig:99`), but a client
  that sends no `Origin` is still accepted (`src/gui/web_ui.zig:753`).
- **Inherit the operator's environment.** A guest calls either spawner
  and the child program receives the exported host environment minus
  `ZINE_*`, other secrets included (`src/win32/kernel32/process.zig:1229`,
  `src/win32/msvcrt/process.zig:795`). The guest itself no longer reads
  inherited `ZINE_*` back (`4017923`, §2). Host loader variables a guest
  `putenv` set no longer ride along on either spawner (`6897ea1`,
  `isHostLoaderVar` `src/win32/shared.zig:274`; kernel sites
  `src/win32/kernel32/process.zig:1230`, `src/win32/kernel32/process.zig:1240`,
  MSVCRT sites
  `src/win32/msvcrt/process.zig:796`,
  `src/win32/msvcrt/process.zig:810`, §4); other secrets still pass.
- **Write a host file through a profile call.** A PE calls
  `WritePrivateProfileStringA` naming any host path `host_io` resolves;
  the value upserts into that file (`writePrivateProfileValue`,
  `src/win32/kernel32/profile.zig:430`; stub
  `src/win32/kernel32/profile.zig:499`). Rerunning the same write leaves
  the file byte-identical (`696cf91`) — idempotence bounds duplication,
  not reach. Files over the 16 KiB scratch buffer fail the call rather
  than truncating (`src/win32/kernel32/profile.zig:21`, `8c5375b`); since `377ac60` a rewrite of an oversize file is refused whole before the truncate-open (`src/win32/kernel32/profile.zig:460`), so the tail past the cap cannot be silently deleted by the upsert.
- **Overwrite the clipboard.** A client sends `clipboard_sync`
  (`src/gui/web_ui.zig:1356`) and the guest reads the result back.
- **Exhaust the host.** A guest maps a PE whose `SizeOfImage` is large
  (`src/loader/module.zig:159`), opens sockets without limit
  (`src/win32/ws2_32/winsock.zig:311`), or holds handler threads open
  against the web UI (capped at 16 handlers, `src/gui/web_ui.zig:48`,
  and 8 WebSocket clients, `src/gui/web_ui.zig:42`). All stop at host
  resource limits only.
- **Leave children and fds behind (narrowed).** A guest that spawns a
  child and exits without waiting used to orphan the child as a host
  zombie and leak its open fds into the child across `execve`. Since
  `74fda84` guest exit reaps still-running children
  (`src/win32/kernel32/process.zig:107`) and guest opens are
  close-on-exec (`src/win32/posix_fs.zig:37`); a child the guest meant
  to outlive it is now SIGTERMed at exit instead. Since `da2bf57` a
  kernel-spawned child's helpers die with it (`pgid = 0` at
  `src/win32/kernel32/process.zig:1319`, `signalChildGroup` at
  `src/win32/kernel32/process.zig:22`); an MSVCRT-spawned child's
  helpers are not in their own group and can still outlive the leader
  (section 5, child-reap row).
- **Overwrite image sections (WASM only, narrowed).** A guest buffer
  overflow aimed at a non-writable section now lands nowhere on WASM:
  `protectImageSections` (`src/loader/loader.zig:264`) keys on
  `Characteristics` (`src/pe.zig:90`), always protects the resource
  range, and `isWriteProtected` (`src/x86/memory.zig:453`) drops the
  write (`28fc127`). The same overflow on native still writes: the
  native guest sets `native_linear` (`src/main.zig:737`) and never
  registers sections, so rename/location evasion is moot there.
- **Alias a live handle by cycling create/close (closed).** A guest
  looping `CreateProcess`/`CreateThread`/kernel-object creation used
  to march a bare counter toward wrap-aliased handles/ids. Handles
  now derive low bits from the claimed slot (`da2bf57`, section 5
  slot-recycling row), so live handles stay distinct by construction.
- **Spawn outside `drive_c/` by spelling (narrowed).** A guest
  `CreateProcessA`/`spawnvp` name with dotdot components or an absolute
  POSIX spelling now anchors through `toHostPath` (`cac0680`,
  `src/win32/kernel32/process.zig:1079`, `src/win32/msvcrt/process.zig:651`);
  only the rank-1 host-root spellings (`Z:`, absolute POSIX) still reach
  outside `drive_c/`.
- **Plant a stub DLL.** An `-Dexternal-stubs` build loads whatever is in
  `<exe>/dll` (`src/runner.zig:88`) and runs its entry point in-process.

## 7. Document quality

- `SECURITY.md` now exists at the repository root: it names the supported
  version (the latest release, 0.12.0), notes that no support-window or
  backport policy is documented (`README.md:42`), and gives the private
  reporting route. There is no dedicated security contact address in the
  repository, and none is invented here. README "Security fixes and
  migration" (`README.md:1012`) records past fixes and states the limits
  that are real: path normalization is not a sandbox, and host-path
  access remains available through other mappings.
- This file is the only threat model. Every `file:line` above was
  re-derived against `da2bf57` (HEAD; 4 commits past the `df142ef`
  derivation, which itself stands at `3ae073f`). New since `df142ef`:
  characteristics-keyed section write protection (WASM only, native
  gap named in section 5) `28fc127`, WASM env-block sort `9c244e1`,
  named-object fold + wide-twin narrowing `2757de0`, slot-derived
  handles + child process-group kill `da2bf57`. Since `11526bc`:
  a `Host` gate before `Origin` on `/ws` (`65bb29a`, `src/gui/web_ui.zig:767`,
  `src/gui/web_ui.zig:808`, `src/config.zig:128`); loader vars drop by
  `LD_`/`DYLD_` prefix plus `GCONV_PATH`, not a name list (`65bb29a`,
  `src/win32/shared.zig:274`) and the `ZINE_*` env filters fold case
  (`65bb29a`); log neutralization escapes bidi controls and stray C1
  bytes (`65bb29a`, `src/log.zig:258`); common-dialog builders moved to
  `src/gui/dialogs.js`, loaded on first use (`8002a40`, §1); `arch_prctl`
  and FS setup use `std` syscall numbers (`0cc56d2`, no new entry
  point); native dialog keyboard handling and web a11y land (`df142ef`,
  no new entry point). The prior `11526bc` derivation stands below.
  Since `8617b74`: instruction tracing emits and names
  silent drops (`430dbfa`, §4–§5, §8); shared stub state is guarded
  against concurrent guest threads (`973cff5`, §4–§5) and
  `GetStdHandle` rejects unknown selectors with symlink
  file attributes (`c2f3701`, §5); the Start menu refresh and Page
  Setup orientation land (`3ae073f`, no new entry point). The prior
  `edeb3a7` derivation (19 commits past `1d68b34`) stands below. Since `f992e34`: Dependabot proposes weekly
  `github-actions`/`pip` updates as reviewable PRs (`.github/dependabot.yml:1`,
  `e6cc0d5`); the SBOM names the linked Wasmer version and fails
  configure without its header triple (`build.zig:1278`, `e6cc0d5`), with
  a matching `check_sbom` gate (`tests/check.sh:953`); `check_tests`
  fails on test-bearing sources unreachable from `src/test_root.zig`
  (`tests/check.sh:867`, `9b8d0b0`); concurrent INI reads serialize and
  copy out (`ff6c5af`, §1, §4–§5); MSVCRT `searchenv` skips over-long
  candidates instead of overflowing its stack buffer (`555e4c8`, §5);
  guest and host PATH split by shape through one splitter (`ab20c81`,
  §5); `localtime64` clamps wild inputs (`46fbaac`, §5); the wide
  guest-string scan is capped at 64 KiB (`bfc4ff8`, §5); and `1d68b34`
  trims whitespace-only lines from web UI embeds at build time
  (`build.zig:597`), a content transform with no new entry point.
  Since `1d68b34` (re-derived here): operator `ZINE_*` entries are hidden
  from the guest PEB/`envp` enumeration blocks and spawn executable names
  anchor through `toHostPath` (`cac0680`, §2, §4); guest exit reaps
  still-running children and guest fds are close-on-exec (`74fda84`, §4–§6);
  the MSVC demangler compose is bounded and fuzzed (`45193ce`, targets
  `src/fuzz_main.zig:102`, `src/fuzz_main.zig:103`); FLTK host dialogs
  validate on submit and retain the dialog on error (`740128f`,
  `src/gui/fltk_bridge.cpp:1965`); the edit cache is bounded at 64 KiB and
  oversize INI rewrites are refused whole (`377ac60`, §4–§6).
  The prior `f992e34` derivation stands below. Since `b4b4bb4`: spawned children inherit the parent's effective
  diagnostics, `ZINE_CWD`, and non-default web bind from live globals
  on both spawn paths (`92a279c`, §2, §4–§5); the USER32 window tables
  and Winsock static buffers gained mutexes (`b746d7b`) and the module
  registry and remaining window tables were locked with copy-out reads
  (`f992e34`, §5, rank 5); `LoadBitmapA` allocation is bounded by
  `max_dib_bytes` (`8516f43`, `src/win32/user32/resource.zig:378`,
  `src/win32/gdi32/state.zig:242`); the gate pins Zig caches inside the
  checkout (`16e149f`, `tests/check.sh:48`) and the FLTK bridge and
  `zine-host` link gain `-D_FORTIFY_SOURCE=2` (`16e149f`,
  `build.zig:145`, `build.zig:1514`); log records carry a thread id in
  the prefix (`f28340e`, `src/log.zig:382`); CP1252 env names and BOM
  INI files are handled (`82e2579`); guest view/RPC string leaks are
  released and close failures reported (`15a02af`, `7b0c346`). Since
  `3cfff55`:
  guest paths and loader vars are confined at spawn boundaries —
  `SearchPathA`, both response-file reads, and the batch `CALL` target
  anchor via `toHostPath`, and both spawners drop the shared loader
  set (`6897ea1`, §1–§2, §4–§6, ranks 3 and 8); the renderer defaults
  to `none`, expanding environment strings only at the guest boundary
  (`57205f0`); truncated printf formats stop at the terminator and
  `wide_printf`/`datetime` fuzz harnesses joined the pool (`f3a3cfd`,
  §1); INI ints parse by prefix with wide twins served (`8c5375b`, §1);
  a chunk-failure watchdog script reports missing web UI chunks and
  is budget-capped (`8db3090`, `src/gui/watchdog.js:2`,
  `src/gui/web_ui.zig:2513`); the gate's non-Debian preflight and the
  compile-time unsupported-target failure land (`f4cf6ac`, §1, §5);
  `LVM_INSERTCOLUMNA` is convergent per index (`ae3a104`); OLE/FLS
  allocations recycle on free (`8253345`); PE staging bytes are freed
  at load (`2e2cf89`, §4); invalid sync handles and silent copy
  failures surface (`98baedd`); host message dialogs draw in era style
  and offline dialog failures announce (`583fed5`, `1211c03`); dialog
  string class names are preserved and the message queue enqueue is
  unified (`eeac3bf`); registry value names fold case-insensitively
  and config is served to the wide twins (`e38fb27`). At `4017923`
  and before, the prior derivation stands: the shared guest-thread
  tables gained locks/atomics (`9161cce`, §4–§5, rank 5) while the
  module registry and `window_info_table` were still unlocked; they
  later gained locks with copy-out reads (§5). Stub calling conventions
  are recorded at registration and read at dispatch (`ca00371`, §5);
  dropped/truncated guest-to-browser frames and the faulting EIP now
  log (`1155adf`, §8); representability clamps land for `GetLocalTime`,
  `FileTimeToSystemTime`, `fwrite` wrapping, SSE zero-divide, and
  `GetDlgItemInt` overflow, and date weekdays derive from the calendar
  (`f639182`, `460122a`, §5); wide registry names encode through CP1252
  without prefix aliasing (`eea45f9`, §5); reconnect replay caches
  checked/colour/list/edit state (`4c4db01`, §5); offline web-UI
  choices no longer drop (`8058890`); CI gate-tool downloads and the
  gate's required-tool list are bounded/declared (`4f59934`, `7275ce0`,
  §1); export-table walks and the profiler dump shed redundant scans
  (`0777acf`, `aa764b2`, §5); and seeded `rand` replay, spawn env, and
  directory listings share one seed (`3cfff55`, §2). At `4017923`
  (19 commits past the prior `031f6fe` revision, `c9357e1`): both
  spawners propagate
  `ZINE_SEED`/virtual-clock to the child-process env only and
  guest-visible reads strip inherited `ZINE_*` (`4017923`, §2, §5);
  `CreateProcessA`/`GetWindowThreadProcessId` report guest ids, not
  the host pid (`4017923`, §4); wrong-typed optional WebSocket fields
  refuse by name beyond the dialog answers (`bc6049d`, §4–§5);
  `WritePrivateProfileString*` writes as an idempotent upsert
  (`696cf91`, §1, §6); closed child/thread slots recycle and the guest
  env-override table is capped at 4096 (`1827437`, §4–§5); and the
  gate's inline-script/bytecode extractors fail closed (`2fd19f2`, §1).
  Before `031f6fe`, since `c318be7`: guest JSON escaping gained a
  third escaper and a shared-contract fuzz harness (`8b31979`,
  `031f6fe`, §4–§6); MSVCRT `spawnvp` drops host loader variables
  (`LD_PRELOAD`/`DYLD_*`) before `execve` while `CreateProcessA` then
  did not — recorded as a §4 threat at that time, closed in
  `6897ea1` above (`8b31979`, §2, §4); guest exits now log an outcome record without
  the trace gate and web connections carry a client id on connect,
  disconnect, and refusal (`cc8ccc4`, §8); loopback classification is
  one parsed model (`60970ab`, §5); the gate pins `shellcheck`,
  binutils and FLTK packages by hash and bounds its pip fetch
  (`8192d37`, `a5d2d2a`, §1, §5); the SBOM's VanJS entry is a `generic`
  purl and local PyYAML installs carry `--require-hashes` (`e90863c`,
  §2, §5); INI, text-conversion, and config-origin fuzz harnesses
  joined the pool (`862632b`, `e50879f`, §1); and the guest-thread cap
  moved to a dependency-free leaf with no semantic change (`68e2b57`,
  `src/win32/thread_limits.zig:14`). Earlier derivations (`9c73f4a`,
  `40fd9f8`, `36b0d70`): web dialog answers refuse a present-but-
  wrong-typed or out-of-range field instead of defaulting (`486dc37`);
  the `-o` pre-scan stops at the target positional (`3c9a15f`,
  `src/clispec.zig:129`) and batch `echo`/`rem` count only as whole
  words (`src/bat.zig:228`); absolute POSIX paths normalize anchored
  at `/` (`5b9c395`, `src/path_utils.zig:506`); MSVCRT `spawnvp`
  sibling resolution routes through `toHostPath`
  (`src/win32/msvcrt/process.zig:651`); HTTP handler threads are
  capped at 16 (`src/gui/web_ui.zig:48`, enforced at
  `src/gui/web_ui.zig:321`); `main` reads an operator `@arg` when
  tracing (`src/main.zig:580`, `6897ea1`); concurrent guest-thread tables gained
  locks/atomics (`d5cc21c`, §4–§5) while the module registry
  (`src/loader/registry.zig:270`) remained outside that pass (the
  `ShellExecute`/`ShellAboutW` slices were later read as
  synchronous-consumption, §4);
  and `trace.print` routes through `log.emit` (`src/trace.zig:35`)
  while the guest *registry* (advapi32) table is locked
  (`src/win32/advapi32/registry.zig:200`). The closure citations from
  `8502553` (304/CSP, error headers, log newline, `CreateProcessA`
  env filter), `28052a8` (guest text as text nodes
  `src/gui/app.js:559` via `setGuestText` `src/gui/app.js:856`; PE
  `maxInt(u32)` refusal `src/loader/module.zig:163`; DLL-name fold
  scratch `src/loader/registry.zig:21`), `2ce02d6` (dirent `reclen`
  guard `src/loader/registry.zig:183`, `src/path_utils.zig:1169`), and
  `d704568` (`add_control` replay dedupe `src/gui/app.js:1806`) retain
  their citations in §4–§5.
- Claims to re-check next time: every `file:line` above, the `toHostPath`
  cases, the web UI message list, `originAllowed` on a non-loopback
  bind, the response-file reads (both), whether `trace.print` still
  routes through `log.emit`, the WebSocket client cap
  (`src/gui/web_ui.zig:42`) and handler cap (`src/gui/web_ui.zig:48`),
  whether both spawners still filter `ZINE_*` (child env and
  guest-visible reads) and whether both spawners still drop host
  loader variables from the shared prefix filter (`isHostLoaderVar`,
  `src/win32/shared.zig:274`, `src/win32/kernel32/process.zig:1230`,
  `src/win32/msvcrt/process.zig:796`), whether
  `WritePrivateProfileString*` still writes through `host_io`
  (`writePrivateProfileValue` `src/win32/kernel32/profile.zig:430`,
  `O_TRUNC` rewrite `src/win32/kernel32/profile.zig:479`), whether web
  dialog
  answers still refuse wrong-typed present fields (`src/gui/web_ui.zig:720`),
  whether the `-o` pre-scan still stops at the target positional
  (`src/clispec.zig:129`), whether per-hwnd field writes after a slot claim (the residual in
  §5, module-registry row) remain unguarded by design, whether WASM
  section write protection still keys on `Characteristics`
  (`src/loader/loader.zig:264`) and whether the native `native_linear`
  path still skips it (`src/main.zig:737`), whether kernel-spawned
  children still lead their own group (`src/win32/kernel32/process.zig:1319`)
  while MSVCRT Linux spawns do not, whether named-object lookup still
  folds (`src/win32/kernel32/sync.zig:321`), and whether stub dispatch
  still reads the convention recorded at registration
  (`src/loader/env.zig:45`, `src/calling_convention.zig:42`).

## 8. Response readiness

Note only. No infrastructure is proposed here.

- Diagnostics for an investigation: `log.warn` and `log.err` on stderr
  (`log.err` `src/log.zig:480`, `log.warn` `src/log.zig:484`), API and
  instruction tracing
  through `ZINE_TRACE` and `ZINE_TRACE_INSN` (`src/main.zig:150`,
  `430dbfa`: entry points set both trace flags together, and
  `enable_instructions` alone emits nothing), and
  profiling through `ZINE_PROFILE` and `--profile` (`src/main.zig:156`).
  A web client is now correlated by client id: connect/disconnect log
  at info (`src/gui/web_ui.zig:866`, `src/gui/web_ui.zig:914`,
  `cc8ccc4`), refusals log the client id and reason (WebSocket upgrade
  refused/host+origin at `src/gui/web_ui.zig:809`, `src/gui/web_ui.zig:814`,
  clients-full at `src/gui/web_ui.zig:831` (log line `src/gui/web_ui.zig:833`);
  static-asset refusals at `src/gui/web_ui.zig:967`),
  and a malformed
  JSON message logs its
  client id and length (`src/gui/web_ui.zig:1121`). Guest exits log an
  outcome record at info without the trace gate (`cc8ccc4`,
  `src/win32/kernel32/process.zig:149`,
  `src/win32/msvcrt/process.zig:446`). Since `1155adf`, frames the
  renderer drops for buffer size name the kind and byte counts at warn
  (`src/gui/renderer.zig:48`, `src/gui/renderer.zig:708`,
  `src/gui/renderer.zig:830`, `src/gui/renderer.zig:1090`), and an
  unimplemented Group 5 halt logs the faulting EIP at err
  (`src/x86/execute.zig:2316`). Since `f28340e` every record carries
  the emitting thread id in its prefix (`src/log.zig:382`), so records
  from the guest, web-handler, and FLTK threads can be separated after
  the fact. Still absent: peer address,
  connection count and duration; a WebSocket command has no
  per-command record except the dropped-frame warns above. A spawned
  child logs a pid and a handle and no path
  (`src/win32/kernel32/process.zig:1341`); its argv is traced only
  when `ZINE_TRACE` is on (`src/win32/kernel32/process.zig:1082`).
- Path from a reported vulnerability to a shipped fix: `SECURITY.md`
  now documents the reporting route and the supported version.
  `CONTRIBUTING.md` covers the release procedure. README "Security
  fixes and migration" (`README.md:1012`) is a record of past fixes, not
  a process.
