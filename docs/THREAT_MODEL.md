# Threat model

Last reviewed: 2026-12-07, against commit `36b0d70`. Owner and review cadence
are organizational and are not recorded here.

This is the host process that loads and runs an untrusted 32-bit Windows PE.
The guest is the attacker. Anyone who can reach the native web UI, and anyone
who can influence the host process's environment or the files the guest reads,
is also one. There is no account system, no tenant boundary, and no network
service other than the optional web UI.

## Risk-ranked summary

| Rank | Risk | Why it is this high | State |
|---|---|---|---|
| 1 | Guest code runs with the host's privileges and can read and write the host filesystem and network | `Z:\` maps to the host root and absolute POSIX paths pass through unnormalized (`src/path_utils.zig:425`, `src/path_utils.zig:469`); Winsock opens real sockets (`src/win32/ws2_32/winsock.zig:136`) | by design, documented, not a sandbox |
| 2 | Native web UI is unauthenticated and can launch a guest, read files, and set the clipboard | every client that connects is trusted; the only check is `Origin` on the WebSocket upgrade (`src/gui/web_ui.zig:619`), and a request that omits it is accepted (`src/gui/web_ui.zig:619`); the default bind is loopback (`src/config.zig:19`) | mitigated only by the bind address and an `Origin` check; concurrent WebSocket clients capped at 8 (`src/gui/web_ui.zig:32`, `src/gui/web_ui.zig:675`) |
| 3 | A guest can make the spawner read an arbitrary host file through a response-file argument | `src/win32/msvcrt/process.zig:667` opens `@path` and reads up to 4096 bytes; the bytes are discarded and the name and size are traced | no path restriction; read side effect only |
| 4 | Guest-controlled input reaches executable mappings with no size cap | `src/loader/module.zig:158` allocates `file_size` bytes and `src/loader/module.zig:203` maps `SizeOfImage` | bounds checks exist; no quota |
| 5 | Shared host state is mutated from the guest and from web clients without a registry lock | `src/loader/registry.zig:233` holds the module table with no lock field | open |
| 6 | ~~A `304 Not Modified` asset response omits `Content-Security-Policy`~~ — closed in `8502553` | `respondNotModified` now repeats the policy (`src/gui/web_ui.zig:1400`, header written at `src/gui/web_ui.zig:1409`); error responses also carry the full header set (`src/gui/web_ui.zig:342`, `src/gui/web_ui.zig:349`) | fixed; retained as history |

## 1. Attack surface inventory

Entry points that accept data from outside the process:

- **The guest PE.** `src/main.zig:265` takes the positional path, and
  `src/loader/module.zig:143` reads the whole file into memory
  (`src/loader/module.zig:158`). The bytes are untrusted: headers, import
  names, resources, and the code itself.
- **Batch scripts.** `src/bat.zig:164` reads a `.bat` up to 10 MiB
  (`src/bat.zig:176`) and `src/bat.zig:211` interprets it into an argv the
  emulator then executes.
- **Host CLI and environment.** `src/main.zig:117` walks argv before any guest
  runs. `src/config.zig:184` reads and validates `ZINE_WEB_HOST`,
  `ZINE_WEB_PORT`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`, and
  `ZINE_CWD`; `src/config.zig:260` warns on a `ZINE_*` name it does not
  recognize rather than honoring it (the default stands; startup does not
  fail). `src/log.zig:332` reads `ZINE_LOG_LEVEL`. `src/fuzz/seed.zig:20`
  reads `ZINE_FUZZ_SEED`, reached only from the fuzz harness
  (`src/fuzz_main.zig:92`), not from a `zine` run.
- **The native web UI.** `serverLoop` (`src/gui/web_ui.zig:195`) binds from
  `config.web_server`, which defaults to `127.0.0.1:1995`
  (`src/config.zig:19`, `src/config.zig:20`). One thread serves each
  connection (`src/gui/web_ui.zig:237`); `handleClientInner`
  (`src/gui/web_ui.zig:629`) serves static assets and the `/ws` upgrade.
  Concurrent WebSocket clients are capped at 8 (`src/gui/web_ui.zig:32`,
  enforced at `src/gui/web_ui.zig:675`); HTTP connections are not capped.
  Messages are dispatched in `handleSocketMessage`
  (`src/gui/web_ui.zig:879`): `command` (`src/gui/web_ui.zig:903`),
  `open_file` (`src/gui/web_ui.zig:913`), `browse_directory`
  (`src/gui/web_ui.zig:935`), `launch` (`src/gui/web_ui.zig:944`),
  `text_sync` (`src/gui/web_ui.zig:1045`), and `clipboard_sync`
  (`src/gui/web_ui.zig:1056`), among others.
- **Guest filesystem calls.** `src/win32/host_io.zig:30` and
  `src/win32/msvcrt/posix_fs.zig:322` turn a guest path into a host `open`.
  `src/win32/kernel32/profile.zig:14` reads an INI the guest names through
  `host_io.open` (`src/win32/kernel32/profile.zig:23`), capped at the 16 KiB
  scratch buffer (`src/win32/kernel32/profile.zig:12`).
- **Guest process and library loading.** `src/win32/kernel32/process.zig:116`
  loads a DLL from a guest path and runs its entry point
  (`src/win32/kernel32/process.zig:172`). `CreateProcessA`
  (`src/win32/kernel32/process.zig:840`) spawns a child `zine`, capped at 16
  live children (`src/win32/kernel32/process.zig:727`). MSVCRT `spawnvp`
  (`src/win32/msvcrt/process.zig:524`) spawns through the native exec path.
- **Guest networking.** `src/win32/ws2_32/winsock.zig:296` exposes `socket`,
  `bind`, `listen`, `accept`, and `connect` as raw host syscalls; the syscall
  wrapper is `src/win32/ws2_32/winsock.zig:136` (sockets are `SOCK_CLOEXEC`,
  `src/win32/ws2_32/winsock.zig:137`, so they do not survive into a spawned
  child). `gethostbyname` (`src/win32/ws2_32/winsock.zig:930`) does real
  native DNS resolution. No allowlist, no egress policy.
- **The WASI host.** On wasm the same entry points exist, but filesystem reach
  is bounded by the host's preopens (`src/path_utils.zig:82`,
  `src/path_utils.zig:95`).

Inputs the code treats as trusted that arrive from outside:

- **Request headers.** `Origin` is checked when present
  (`src/gui/web_ui.zig:619`); a request that omits it is accepted (the
  function returns `true` when no `Origin` header is found). No other header
  is authenticated. `Accept-Encoding` only selects a precompressed body.
- **Filenames.** A guest path is translated, not authorized. `toHostPath`
  (`src/path_utils.zig:425`) sends `Z:` to `/` and passes an absolute POSIX
  path through unchanged and unnormalized (`src/path_utils.zig:469`).
- **Child arguments.** Both spawners insert `--` before the spawned PE path,
  so a guest-chosen path or tail cannot be re-parsed as host options
  (`src/win32/kernel32/process.zig:937`, `src/win32/msvcrt/process.zig:607`).
  The tail itself is forwarded; the kernel spawner's argv array is 16
  (`src/win32/kernel32/process.zig:933`).

Surface added by build and deployment:

- `-Dexternal-stubs` makes the loader search `<exe>/dll` for stub DLLs
  (`src/runner.zig:79`). A stub planted there runs as the host.
- `-Dfltk` links a native GUI backend (`src/gui/renderer.zig:16`). It adds no
  network listener.
- `zig build sbom` emits a CycloneDX inventory (`build.zig:566`). It is a
  record of what shipped, not a control.

## 2. Trust boundaries and data flow

**Operator to process.** The operator chooses the PE, the argv, and the
environment. `src/config.zig:184` validates shape (an address literal, a
non-zero port, a numeric clock) and rejects a malformed value; an unknown
`ZINE_*` name is warned about and ignored (`src/config.zig:260`). Nothing here
authorizes the operator against anyone else; the operator is the trust root.

**Guest to host.** The transition where authority grows. Guest code executes
inside the host address space, and a stub call runs with the host's uid, file
descriptors, and network. On native targets guest addresses are host
addresses (`src/loader/env.zig:335`); that translation is a correctness
boundary, not a privilege boundary. There is no seccomp, no namespace, and no
drop of credentials. `src/platform/native.zig:1254` sets
`PR_SET_NO_NEW_PRIVS` on x86_64 Linux, which stops a later privilege gain; it
does not reduce the privileges the process already holds.

**Browser to web UI.** `originAllowed` (`src/gui/web_ui.zig:619`) is the
only check, and it compares `Origin` against the bound host and port
(`src/config.zig:92`). A missing `Origin` is accepted. A web client that
passes can do everything the message list above allows, including `launch`.

**Web UI to guest.** `open_file` (`src/gui/web_ui.zig:913`), `launch`
(`src/gui/web_ui.zig:944`), and `browse_directory`
(`src/gui/renderer.zig:968`) are confined to `drive_c/` by
`virtualPathToDriveC`. The other message types write shared renderer state
that the guest later reads.

**Guest to host filesystem.** `toHostPath` (`src/path_utils.zig:425`) is the
single translation point. `C:` is anchored inside `drive_c/` so `..` cannot
escape it; `Z:` is anchored at `/` (`src/path_utils.zig:425`), which confines
it to the host root and no further. An absolute POSIX path skips
normalization entirely (`src/path_utils.zig:469`).

**Guest to host network.** `src/win32/ws2_32/winsock.zig:136` issues the host
syscall with the guest's arguments. No translation, no policy.

**Guest to spawned child.** Both spawners now filter the environment.
`CreateProcessA` (`src/win32/kernel32/process.zig:840`) copies the host
environment minus `ZINE_*` and re-adds only the parent's effective
`ZINE_LOG_LEVEL` (`src/win32/kernel32/process.zig:1012`,
`src/win32/kernel32/process.zig:1016`, spawn at `src/win32/kernel32/process.zig:1018`) —
the same shape MSVCRT `spawnvp` has always had (`src/win32/msvcrt/process.zig:723`,
`src/win32/msvcrt/process.zig:737`, `src/win32/msvcrt/process.zig:742`). A
guest-set `ZINE_CWD` or `ZINE_TRACE` therefore cannot reconfigure the child
emulator through either path; non-`ZINE_*` host variables still pass through.

**Build to runtime.** `build.zig:460` hashes the vendored
`src/gui/van.min.js` and refuses to build on drift against
`sbom_vanjs_sha256` (`build.zig:423`). The zig-toml pin is checked the same
way (`build.zig:447`, `build.zig:454`). The web assets are compiled into the
binary with their content hashes (`src/gui/web_ui.zig:747`), so a client
fetches what the build embedded.

**Secrets.** The process reads no credential and stores none. Two things
carry operator data across a boundary: the host environment, which both
spawners forward minus `ZINE_*` (`src/win32/kernel32/process.zig:1012`,
`src/win32/msvcrt/process.zig:723`) — non-`ZINE_*` secrets still reach the
child; and diagnostics. `trace.print` emits through `log.emit`
(`src/trace.zig:23`), so trace records get the same home redaction and
control-character neutralization as log records (`src/log.zig:258`). The
values of `USER`, `USERNAME`, `LOGNAME`, and `EMAIL` are redacted at the
env-tracing sites (`src/log.zig:240`), and a response file is logged by name
and size only (`src/trace.zig:30`).

There is no database boundary, no service-to-service boundary, and no tenant
boundary.

## 3. Assets and impact

- **The host filesystem and the host user's credentials.** Reachable through
  `Z:\`, absolute POSIX paths, and guest file calls. Impact is reading or
  modifying anything the host user can, not a contained "data breach".
- **The host network position.** A guest socket connects, listens, and accepts
  as the host user (`src/win32/ws2_32/winsock.zig:10`).
- **The operator's environment.** A spawned child inherits the host
  environment minus `ZINE_*` (`src/win32/kernel32/process.zig:1012`,
  `src/win32/msvcrt/process.zig:723`); a guest program in that child sees
  every non-`ZINE_*` secret the operator exported.
- **Host compute and file descriptors.** One PE is mapped whole
  (`src/loader/module.zig:158`, `src/loader/module.zig:203`), one web client
  sends frames up to `max_ws_message_len` (`src/gui/web_ui.zig:407`); concurrent
  WebSocket clients are capped at 8 (`src/gui/web_ui.zig:32`) but HTTP
  connections are not, and the guest can spawn 16 children
  (`src/win32/kernel32/process.zig:727`). Exhausting these stalls the host
  process, not a quota bucket.
- **The operator's clipboard and terminal.** `clipboard_sync` writes the
  shared clipboard (`src/gui/web_ui.zig:1056`). Guest text in a log or trace
  record passes through `log.emit` (`src/log.zig:258`), which now escapes
  newline as well as other controls (`src/log.zig:185`), so a guest string
  cannot forge a log record that reads as a host record.
- **The emulator's own integrity.** Guest code and host stubs share one address
  space. A memory-safety fault in a stub is host code execution.

## 4. Threats per boundary

**Guest to host filesystem**

- Tampering and information disclosure: `Z:\...` and an absolute POSIX path
  reach the host root (`src/path_utils.zig:425`, `src/path_utils.zig:469`).
  `SearchPathA` ignores its path argument (`src/win32/kernel32/file.zig:773`)
  and probes a guest path with `access` after separator rewriting only
  (`src/win32/kernel32/file.zig:784`).
- Denial of service: `Module.load` allocates and reads the whole file
  (`src/loader/module.zig:158`) and maps `SizeOfImage`
  (`src/loader/module.zig:203`) with no upper bound. Header sizes are checked
  against both mappings (`src/loader/module.zig:216`).
- Elevation: a DLL the guest names is loaded and its entry point runs in the
  host (`src/win32/kernel32/process.zig:172`). A `Z:\...` DLL path reaches
  the host root through `toHostPath`, so the `drive_c/` anchoring does not
  cover it.

**Guest to host process**

- Tampering: `CreateProcessA` re-executes the emulator with a guest-chosen
  path and a guest-chosen argument tail
  (`src/win32/kernel32/process.zig:840`). The `--` separator
  (`src/win32/kernel32/process.zig:937`) keeps the tail from being parsed as
  host options; the path is translated, the arguments are forwarded.
- Information disclosure: an argument beginning with `@` makes the MSVCRT
  spawner open that host path directly with no translation and read up to
  4096 bytes (`src/win32/msvcrt/process.zig:667`). The bytes are discarded;
  the fact of the read and its size are traced
  (`src/win32/msvcrt/process.zig:681`, `src/win32/msvcrt/process.zig:689`).
- Environment injection: a guest-set `ZINE_*` variable would configure a
  spawned child emulator (`ZINE_CWD` relocates its root, `ZINE_TRACE` dumps
  guest memory). Both spawners now drop inherited and guest-set `ZINE_*`
  and re-add only the parent's effective log level
  (`src/win32/kernel32/process.zig:1012`, `src/win32/msvcrt/process.zig:723`).
  Non-`ZINE_*` host variables still pass through.
- Denial of service: the child table is 16
  (`src/win32/kernel32/process.zig:727`) and the argv array is 16
  (`src/win32/kernel32/process.zig:933`). Both fail closed once full.

**Guest to host network**

- Information disclosure and spoofing: raw sockets, no egress policy, so a
  guest reaches anything the host can (`src/win32/ws2_32/winsock.zig:136`);
  `gethostbyname` (`src/win32/ws2_32/winsock.zig:930`) does real native DNS.
- Denial of service: no cap on sockets or connection rate. Sockets are
  `SOCK_CLOEXEC` (`src/win32/ws2_32/winsock.zig:137`), so they do not survive
  into a spawned child.

**Browser to web UI**

- Spoofing: no credential. Anyone who can open a TCP connection to the bind
  address and speak HTTP is a client (`src/gui/web_ui.zig:195`).
- Elevation: `launch` runs a PE the client names, confined to `drive_c/`
  (`src/gui/web_ui.zig:944`).
- Tampering: `clipboard_sync` and `text_sync` overwrite shared state the
  guest reads (`src/gui/web_ui.zig:1045`, `src/gui/web_ui.zig:1056`).
- Denial of service: one frame is capped at `max_ws_message_len`
  (`src/gui/web_ui.zig:407`), one text payload at 64 KiB
  (`src/gui/web_ui.zig:391`), and `accept` gives up after repeated failures
  (`src/gui/web_ui.zig:249`). One thread is spawned per connection and
  concurrent WebSocket clients are capped at 8
  (`src/gui/web_ui.zig:32`, `src/gui/web_ui.zig:675`), but HTTP connections
  are uncapped and there is still no message-rate limit.
- Header gap — closed in `8502553`: error responses now carry the full
  security header set (`src/gui/web_ui.zig:342`, `src/gui/web_ui.zig:349`)
  and a `304` repeats `Content-Security-Policy` too
  (`src/gui/web_ui.zig:1400`).

**Guest to logs**

- Tampering: `trace.print` emits through `log.emit` (`src/trace.zig:23`),
  so home redaction and control-character neutralization
  (`src/log.zig:258`) cover trace records too. Newline no longer survives
  neutralization — it is escaped as `\x0a` (`src/log.zig:185`, `8502553`) —
  so a guest string cannot forge a host-looking log record; tab still
  survives. A trace buffer overflow prints a fixed literal to stderr without
  guest data (`src/trace.zig:18`).

**Build to runtime**

- Tampering: a changed `van.min.js` or zig-toml pin fails the build
  (`build.zig:460`, `build.zig:447`). A stub DLL dropped beside an
  `-Dexternal-stubs` binary is loaded with no hash check (`src/runner.zig:79`).

## 5. Mitigations mapping

| Control | Where | Covers | Does not cover |
|---|---|---|---|
| Loopback bind by default | `src/config.zig:19`, `src/config.zig:20`; `isLoopback` at `src/config.zig:53` | remote attackers under the default configuration | a non-loopback `ZINE_WEB_HOST`; the bind is not authentication |
| Startup validation | `src/config.zig:184` | a malformed host, port, clock, or guest cwd | anything after startup; shape only |
| Unknown `ZINE_*` warning | `src/config.zig:260` | a misspelled knob passing silently | enforcement: the default stands and startup continues |
| `Origin` allowlist | `src/gui/web_ui.zig:619`, `src/config.zig:92` | a browser page on another origin opening `/ws` | a client that sends no `Origin` (accepted by `originAllowed`); on a non-loopback bind only the bound host's own origin passes (`src/config.zig:99`) |
| `virtualPathToDriveC` | `src/gui/web_ui.zig:913`, `src/gui/web_ui.zig:944`, `src/gui/renderer.zig:1016` | `open_file`, `browse_directory`, `launch` (`browse_directory` via `listDirectory` at `src/gui/renderer.zig:968`, which resolves through the same function) | every other message type; the static-file branch |
| Declared-asset allowlist | `src/gui/web_ui.zig:1275` | a request for a file under `src/gui/` that the build did not list (`src/gui/web_asset_paths.zig:29`) | the disk path is still derived from the request and served by `respondAssetFromDisk` (`src/gui/web_ui.zig:818`); safety is the lookup, not the prefix |
| Content hashing of web assets | `src/gui/web_ui.zig:1313`, `src/gui/web_ui.zig:1287` | a stale or swapped embedded asset (digest mismatch is a 404) | assets served from disk in a dev tree via `respondAssetFromDisk` (`src/gui/web_ui.zig:818`) |
| Security response headers | `src/gui/web_ui.zig:1345`, `src/gui/web_ui.zig:1400` | clickjacking, sniffing, and script injection on asset responses; error responses too (`src/gui/web_ui.zig:342`, applied at `src/gui/web_ui.zig:349`); `304` repeats the policy (`src/gui/web_ui.zig:1400`) | asset CSP still allows `'unsafe-inline'` for styles (`src/gui/web_ui.zig:1340`) |
| `toHostPath` anchoring | `src/path_utils.zig:425`, `src/path_utils.zig:469` | `..` escaping `drive_c/` or `/` | `Z:` and absolute POSIX paths, which are anchored at the host root |
| Child-process cap | `src/win32/kernel32/process.zig:727`, `src/win32/kernel32/process.zig:933` | unbounded `CreateProcessA` | the 16 children that do run |
| Spawn separator and env filter | `src/win32/kernel32/process.zig:937`, `src/win32/msvcrt/process.zig:607`; env filter at `src/win32/kernel32/process.zig:1012`, `src/win32/msvcrt/process.zig:723` | guest argv parsed as host flags; guest-set `ZINE_*` configuring the child emulator (both spawners, since `8502553`) | non-`ZINE_*` host environment still passes to the child |
| WebSocket frame and client caps | `src/gui/web_ui.zig:407`, `src/gui/web_ui.zig:391`; client cap `src/gui/web_ui.zig:32` (enforced `src/gui/web_ui.zig:675`) | an oversized `text_sync`; unbounded concurrent WebSocket clients (thread/fd exhaustion) | unbounded HTTP connections; message rate |
| PE layout bounds | `src/loader/module.zig:216`, `src/loader/loader.zig:532` | header sizes and import names walking off the mapped image | the allocation and mapping themselves; no size quota |
| Resource string bounds | `src/win32/user32/resource.zig:186` | `LoadStringA` reading past a mapped image | other resource walks |
| Log and trace hygiene | `src/log.zig:258` via `src/log.zig:240`; trace routes through it at `src/trace.zig:23` | home paths and control characters in log and trace records, including embedded newlines (`src/log.zig:185`); identity env values at the tracing sites (`src/log.zig:240`) | anything a stub prints outside `log.emit`/`trace.print` |
| Response-file trace hygiene | `src/trace.zig:30` | the contents of a response file reaching the log | the read itself (`src/win32/msvcrt/process.zig:667`) |
| Vendored-digest gate | `build.zig:447`, `build.zig:454`, `build.zig:460` | a drifted `van.min.js` or zig-toml pin | stub DLLs under `-Dexternal-stubs` |
| Linked-artifact hardening gate | `tests/check.sh:288` | a native binary built with an interpreter segment or an executable stack | in-process guest execution; the deliberate absence of PIE/RELRO/stack protector (fixed image base, static link, no libc) |
| `PR_SET_NO_NEW_PRIVS` | `src/platform/native.zig:1254` | a later privilege gain on x86_64 Linux | the privileges already held; other targets |

No control carries the guest-to-host boundary. The loopback bind is the single
control between the web UI and the network, and it is an operator setting.

## 6. Abuse cases

Each is what the code permits. None is demonstrated here.

- **Read the host's files through the guest.** A PE calls `CreateFileA` on
  `Z:\home\user\.ssh\id_rsa`. `toHostPath` maps it to `/home/user/.ssh/id_rsa`
  (`src/path_utils.zig:425`) and `host_io.open` opens it
  (`src/win32/host_io.zig:30`).
- **Load a host DLL through the guest.** A PE calls `LoadLibraryA` on a
  `Z:\...` path. `toHostPath` anchors it at `/`
  (`src/path_utils.zig:425`), the module loads, and its entry point runs in
  the host (`src/win32/kernel32/process.zig:172`).
- **Read a host file through a response argument.** A guest calls the MSVCRT
  spawner with `@/etc/passwd`. `src/win32/msvcrt/process.zig:667` opens it and
  reads up to 4096 bytes. The bytes are discarded; the guest learns only that
  the read happened, via the trace.
- **Drive the web UI from another local user.** With the default loopback
  bind, any local process can connect, send `launch`, and run a PE under
  `drive_c/` (`src/gui/web_ui.zig:944`). No `Origin` is required for a
  non-browser client.
- **Expose the web UI.** `ZINE_WEB_HOST=0.0.0.0` binds every interface
  (`src/config.zig:41`). `originAllowed` then rejects browser origins other
  than the bound host's own (`src/config.zig:99`), but a client that sends no
  `Origin` is still accepted (`src/gui/web_ui.zig:619`).
- **Inherit the operator's environment.** A guest calls either spawner and
  the child program receives the exported host environment minus `ZINE_*`,
  other secrets included (`src/win32/kernel32/process.zig:1012`,
  `src/win32/msvcrt/process.zig:723`).
- **Overwrite the clipboard.** A client sends `clipboard_sync`
  (`src/gui/web_ui.zig:1056`) and the guest reads the result back.
- **Exhaust the host.** A guest maps a PE whose `SizeOfImage` is large
  (`src/loader/module.zig:203`), opens sockets without limit
  (`src/win32/ws2_32/winsock.zig:296`), or opens unbounded HTTP connections
  to the web UI (the 8-client cap covers WebSockets only,
  `src/gui/web_ui.zig:32`). All stop at host resource limits only.
- **Plant a stub DLL.** An `-Dexternal-stubs` build loads whatever is in
  `<exe>/dll` (`src/runner.zig:79`) and runs its entry point in-process.

## 7. Document quality

- `SECURITY.md` now exists at the repository root: it names the supported
  version (the latest release, 0.12.0), notes that no support-window or
  backport policy is documented (`README.md:29`), and gives the private
  reporting route. There is no dedicated security contact address in the
  repository, and none is invented here. README "Security fixes and migration"
  (`README.md:815`) records past fixes and states the limits that are real:
  path normalization is not a sandbox, and host-path access remains available
  through other mappings.
- This file is the only threat model. Every `file:line` above was re-derived
  against `36b0d70`. The prior revision (against `15bd0a1`) had drifted in
  four places `8502553` closed, recorded here so the next re-derivation
  checks them first: a `304` omitted `Content-Security-Policy` — it now
  repeats the policy (`src/gui/web_ui.zig:1400`); error responses carried no
  security headers — they now carry the full set (`src/gui/web_ui.zig:342`);
  guest newlines forged log records — they are now escaped
  (`src/log.zig:185`); and `CreateProcessA` inherited the host environment
  whole — it now filters `ZINE_*` like MSVCRT spawn
  (`src/win32/kernel32/process.zig:1012`). `8722c6c` also correlated web UI
  logs by client id (see §8). Earlier still: `trace.print` bypassed log
  redaction (now `src/trace.zig:23`), and a cited module-registry mutex does
  not exist — the registry holds its tables unlocked
  (`src/loader/registry.zig:233`, no lock in that file).
- Claims to re-check next time: every `file:line` above, the `toHostPath`
  cases, the web UI message list, `originAllowed` on a non-loopback bind, the
  response-file read, whether `trace.print` still routes through
  `log.emit`, the WebSocket client cap (`src/gui/web_ui.zig:32`), and whether
  both spawners still filter `ZINE_*`.

## 8. Response readiness

Note only. No infrastructure is proposed here.

- Diagnostics for an investigation: `log.warn` and `log.err` on stderr
  (`src/log.zig:309`, `src/log.zig:314`), API and instruction tracing through
  `ZINE_TRACE` and `ZINE_TRACE_INSN` (`src/main.zig:106`), and profiling
  through `ZINE_PROFILE` and `--profile` (`src/main.zig:152`). A web client
  is now correlated by client id (`8722c6c`): failures log
  `WebUI: client {d}: ...` (`src/gui/web_ui.zig:272`,
  `src/gui/web_ui.zig:650`) and a malformed JSON message logs its client id
  and length (`src/gui/web_ui.zig:881`). Still absent: peer address,
  connection count and duration; the `403` from a rejected `Origin` remains
  silent (`src/gui/web_ui.zig:660`); a WebSocket command has no per-command
  record. A spawned child logs a pid and a handle and no path
  (`src/win32/kernel32/process.zig:1036`); its argv is traced only when
  `ZINE_TRACE` is on (`src/win32/kernel32/process.zig:977`).
- Path from a reported vulnerability to a shipped fix: `SECURITY.md` now
  documents the reporting route and the supported version.
  `CONTRIBUTING.md` covers the release procedure. README "Security fixes and
  migration" (`README.md:815`) is a record of past fixes, not a process.
