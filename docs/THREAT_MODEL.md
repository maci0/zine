# Threat model

Last reviewed: 2026-12-07, against commit `15bd0a1`. Owner and review cadence
are organizational and are not recorded here.

This is the host process that loads and runs an untrusted 32-bit Windows PE.
The guest is the attacker. Anyone who can reach the native web UI, and anyone
who can influence the host process's environment or the files the guest reads,
is also one. There is no account system, no tenant boundary, and no network
service other than the optional web UI.

## Risk-ranked summary

| Rank | Risk | Why it is this high | State |
|---|---|---|---|
| 1 | Guest code runs with the host's privileges and can read and write the host filesystem and network | `Z:\` maps to the host root and absolute POSIX paths pass through unnormalized (`src/path_utils.zig:425`, `src/path_utils.zig:445`); Winsock opens real sockets (`src/win32/ws2_32/winsock.zig:136`) | by design, documented, not a sandbox |
| 2 | Native web UI is unauthenticated and can launch a guest, read files, and set the clipboard | every client that connects is trusted (`src/gui/web_ui.zig:584`); the only check is `Origin`, and a request that omits it is accepted (`src/gui/web_ui.zig:562`); the default bind is loopback (`src/config.zig:19`) | mitigated only by the bind address and an `Origin` check |
| 3 | A guest can make the spawner read an arbitrary host file through a response-file argument | `src/win32/msvcrt/process.zig:639` opens `@path` and reads up to 4096 bytes; the bytes are discarded and the name and size are traced | no path restriction; read side effect only |
| 4 | Guest-controlled input reaches executable mappings with no size cap | `src/loader/module.zig:158` allocates `file_size` bytes and `src/loader/module.zig:203` maps `SizeOfImage` | bounds checks exist; no quota |
| 5 | Shared host state is mutated from the guest and from web clients without a registry lock | `src/loader/registry.zig:223` holds the module table in an unlocked hashmap | open |
| 6 | A `304 Not Modified` asset response omits `Content-Security-Policy` | the 200 path sets it (`src/gui/web_ui.zig:1300`); the 304 repeats the other security headers but not the policy (`src/gui/web_ui.zig:1332`) | documented in README, accepted residual |

## 1. Attack surface inventory

Entry points that accept data from outside the process:

- **The guest PE.** `src/main.zig:266` takes the positional path, and
  `src/loader/module.zig:143` reads the whole file into memory
  (`src/loader/module.zig:158`). The bytes are untrusted: headers, import
  names, resources, and the code itself.
- **Batch scripts.** `src/bat.zig:159` reads a `.bat` up to 10 MiB and
  `src/bat.zig:194` interprets it into an argv the emulator then executes.
- **Host CLI and environment.** `src/main.zig:117` walks argv before any guest
  runs. `src/config.zig:184` reads and validates `ZINE_WEB_HOST`,
  `ZINE_WEB_PORT`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`, and
  `ZINE_CWD`; `src/config.zig:260` warns on a `ZINE_*` name it does not
  recognize rather than honoring it (the default stands; startup does not
  fail). `src/log.zig:312` reads `ZINE_LOG_LEVEL`. `src/fuzz/seed.zig:20`
  reads `ZINE_FUZZ_SEED`, reached only from the fuzz harness
  (`src/fuzz_main.zig:78`), not from a `zine` run.
- **The native web UI.** `src/gui/web_ui.zig:160` binds from
  `config.web_server`, which defaults to `127.0.0.1:1995`
  (`src/config.zig:19`, `src/config.zig:20`). One connection serves static
  assets and the `/ws` upgrade (`src/gui/web_ui.zig:584`,
  `src/gui/web_ui.zig:602`). Messages are dispatched in
  `handleSocketMessage` (`src/gui/web_ui.zig:805`): `command`
  (`src/gui/web_ui.zig:829`), `open_file` (`src/gui/web_ui.zig:839`),
  `browse_directory` (`src/gui/web_ui.zig:861`), `launch`
  (`src/gui/web_ui.zig:870`), `text_sync` (`src/gui/web_ui.zig:971`), and
  `clipboard_sync` (`src/gui/web_ui.zig:982`), among others.
- **Guest filesystem calls.** `src/win32/host_io.zig:30` and
  `src/win32/msvcrt/posix_fs.zig:322` turn a guest path into a host `open`.
  `src/win32/kernel32/profile.zig:14` reads an INI the guest names through
  `host_io.open` (`src/win32/kernel32/profile.zig:23`), capped at the 16 KiB
  scratch buffer (`src/win32/kernel32/profile.zig:12`).
- **Guest process and library loading.** `src/win32/kernel32/process.zig:116`
  loads a DLL from a guest path and runs its entry point
  (`src/win32/kernel32/process.zig:172`). `CreateProcessA`
  (`src/win32/kernel32/process.zig:882`) spawns a child `zine`, capped at 16
  live children (`src/win32/kernel32/process.zig:769`). MSVCRT `spawnvp`
  (`src/win32/msvcrt/process.zig:497`) spawns through the native exec path.
- **Guest networking.** `src/win32/ws2_32/winsock.zig:293` exposes `socket`,
  `bind`, `listen`, `accept`, and `connect` as raw host syscalls
  (`src/win32/ws2_32/winsock.zig:136`). No allowlist, no egress policy.
- **The WASI host.** On wasm the same entry points exist, but filesystem reach
  is bounded by the host's preopens (`src/path_utils.zig:71`).

Inputs the code treats as trusted that arrive from outside:

- **Request headers.** `Origin` is checked when present
  (`src/gui/web_ui.zig:562`); a request that omits it is accepted
  (`src/gui/web_ui.zig:569`). No other header is authenticated.
  `Accept-Encoding` only selects a precompressed body.
- **Filenames.** A guest path is translated, not authorized. `toHostPath`
  sends `Z:` to `/` (`src/path_utils.zig:425`) and passes an absolute POSIX
  path through unchanged and unnormalized (`src/path_utils.zig:445`).
- **Child arguments.** Both spawners insert `--` before the spawned PE path,
  so a guest-chosen path or tail cannot be re-parsed as host options
  (`src/win32/kernel32/process.zig:979`, `src/win32/msvcrt/process.zig:580`).
  The tail itself is forwarded (`src/win32/kernel32/process.zig:984`).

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
drop of credentials. `src/platform/native.zig:1252` sets
`PR_SET_NO_NEW_PRIVS` on x86_64 Linux, which stops a later privilege gain; it
does not reduce the privileges the process already holds.

**Browser to web UI.** `src/gui/web_ui.zig:562` is the only check, and it
compares `Origin` against the bound host and port (`src/config.zig:92`). A
missing `Origin` is accepted (`src/gui/web_ui.zig:569`). A web client that
passes can do everything the message list above allows, including `launch`.

**Web UI to guest.** `open_file` (`src/gui/web_ui.zig:852`), `launch`
(`src/gui/web_ui.zig:874`), and `browse_directory`
(`src/gui/renderer.zig:988`) are confined to `drive_c/` by
`virtualPathToDriveC`. The other message types write shared renderer state
that the guest later reads.

**Guest to host filesystem.** `toHostPath` (`src/path_utils.zig:401`) is the
single translation point. `C:` is anchored inside `drive_c/` so `..` cannot
escape it (`src/path_utils.zig:434`); `Z:` is anchored at `/`
(`src/path_utils.zig:425`), which confines it to the host root and no further.
An absolute POSIX path skips normalization entirely (`src/path_utils.zig:445`).

**Guest to host network.** `src/win32/ws2_32/winsock.zig:136` issues the host
syscall with the guest's arguments. No translation, no policy.

**Guest to spawned child.** Two different paths. `CreateProcessA` spawns with
argv only (`src/win32/kernel32/process.zig:1041`), so the child inherits the
host process environment unchanged, `ZINE_*` included. MSVCRT `spawnvp`
builds a filtered environment: it drops every inherited and guest-set
`ZINE_*` variable (`src/win32/msvcrt/process.zig:696`,
`src/win32/msvcrt/process.zig:710`) and re-adds only the parent's effective
log level (`src/win32/msvcrt/process.zig:715`), because a guest-set
`ZINE_CWD` or `ZINE_TRACE` would otherwise reconfigure the child emulator.

**Build to runtime.** `build.zig:460` hashes the vendored
`src/gui/van.min.js` and refuses to build on drift against
`sbom_vanjs_sha256` (`build.zig:423`). The zig-toml pin is checked the same
way (`build.zig:447`, `build.zig:454`). The web assets are compiled into the
binary with their content hashes (`src/gui/web_ui.zig:1266`), so a client
fetches what the build embedded.

**Secrets.** The process reads no credential and stores none. Two things
carry operator data across a boundary: the host environment, which a
kernel-spawned child inherits whole (`src/win32/kernel32/process.zig:1041`)
and which MSVCRT spawn forwards minus `ZINE_*`
(`src/win32/msvcrt/process.zig:696`); and diagnostics. `trace.print` emits
through `log.emit` (`src/trace.zig:23`), so trace records get the same home
redaction and control-character neutralization as log records
(`src/log.zig:263`). The values of `USER`, `USERNAME`, `LOGNAME`, and `EMAIL`
are redacted at the env-tracing sites (`src/log.zig:220`), and a response
file is logged by name and size only (`src/trace.zig:30`).

There is no database boundary, no service-to-service boundary, and no tenant
boundary.

## 3. Assets and impact

- **The host filesystem and the host user's credentials.** Reachable through
  `Z:\`, absolute POSIX paths, and guest file calls. Impact is reading or
  modifying anything the host user can, not a contained "data breach".
- **The host network position.** A guest socket connects, listens, and accepts
  as the host user (`src/win32/ws2_32/winsock.zig:10`).
- **The operator's environment.** A `CreateProcessA` child inherits it whole
  (`src/win32/kernel32/process.zig:1041`); a guest program in that child sees
  every secret the operator exported.
- **Host compute and file descriptors.** One PE is mapped whole
  (`src/loader/module.zig:158`, `src/loader/module.zig:203`), one web client
  sends frames up to `max_ws_message_len` (`src/gui/web_ui.zig:350`), and the
  guest can spawn 16 children (`src/win32/kernel32/process.zig:769`).
  Exhausting these stalls the host process, not a quota bucket.
- **The operator's clipboard and terminal.** `clipboard_sync` writes the
  shared clipboard (`src/gui/web_ui.zig:982`). Guest text in a log or trace
  record passes through `log.emit` (`src/log.zig:263`), which strips control
  characters except newline and tab (`src/log.zig:185`); a guest string can
  still forge log lines with an embedded newline.
- **The emulator's own integrity.** Guest code and host stubs share one address
  space. A memory-safety fault in a stub is host code execution.

## 4. Threats per boundary

**Guest to host filesystem**

- Tampering and information disclosure: `Z:\...` and an absolute POSIX path
  reach the host root (`src/path_utils.zig:425`, `src/path_utils.zig:445`).
  `SearchPathA` ignores its path argument (`src/win32/kernel32/file.zig:764`)
  and probes a guest path with `access` after separator rewriting only
  (`src/win32/kernel32/file.zig:781`).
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
  (`src/win32/kernel32/process.zig:882`). The `--` separator
  (`src/win32/kernel32/process.zig:979`) keeps the tail from being parsed as
  host options; the path is translated, the arguments are forwarded.
- Information disclosure: an argument beginning with `@` makes the MSVCRT
  spawner open that host path directly with no translation and read up to
  4096 bytes (`src/win32/msvcrt/process.zig:639`). The bytes are discarded;
  the fact of the read and its size are traced
  (`src/win32/msvcrt/process.zig:654`).
- Environment injection: a guest-set `ZINE_*` variable would configure a
  spawned child emulator (`ZINE_CWD` relocates its root, `ZINE_TRACE` dumps
  guest memory). MSVCRT spawn drops them
  (`src/win32/msvcrt/process.zig:696`); kernel spawn inherits the operator
  environment and does not consult guest-set variables at all.
- Denial of service: the child table is 16
  (`src/win32/kernel32/process.zig:769`) and the argv array is 16
  (`src/win32/kernel32/process.zig:975`). Both fail closed once full.

**Guest to host network**

- Information disclosure and spoofing: raw sockets, no egress policy, so a
  guest reaches anything the host can (`src/win32/ws2_32/winsock.zig:136`).
- Denial of service: no cap on sockets or connection rate.

**Browser to web UI**

- Spoofing: no credential. Anyone who can open a TCP connection to the bind
  address and speak HTTP is a client (`src/gui/web_ui.zig:223`).
- Elevation: `launch` runs a PE the client names, confined to `drive_c/`
  (`src/gui/web_ui.zig:870`).
- Tampering: `clipboard_sync` and `text_sync` overwrite shared state the
  guest reads (`src/gui/web_ui.zig:971`, `src/gui/web_ui.zig:982`).
- Denial of service: one frame is capped at `max_ws_message_len`
  (`src/gui/web_ui.zig:350`), one text payload at 64 KiB
  (`src/gui/web_ui.zig:334`), and `accept` gives up after repeated failures
  (`src/gui/web_ui.zig:183`). One thread is spawned per connection
  (`src/gui/web_ui.zig:194`) and nothing caps the number of concurrent
  clients or the rate of messages.
- Header gap: plain error responses carry only `Content-Type` and `Allow`
  (`src/gui/web_ui.zig:296`), and a `304` repeats every security header
  except `Content-Security-Policy` (`src/gui/web_ui.zig:1332`).

**Guest to logs**

- Tampering: `trace.print` now emits through `log.emit` (`src/trace.zig:23`),
  so home redaction and control-character neutralization
  (`src/log.zig:263`) cover trace records too — the earlier revision's claim
  that `trace.print` bypassed both no longer holds. Residual: newline and
  tab survive neutralization (`src/log.zig:185`), so a guest string can still
  forge additional log lines. A trace buffer overflow prints a fixed literal
  to stderr without guest data (`src/trace.zig:18`).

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
| `Origin` allowlist | `src/gui/web_ui.zig:562`, `src/config.zig:92` | a browser page on another origin opening `/ws` | a client that sends no `Origin` (`src/gui/web_ui.zig:569`); on a non-loopback bind only the bound host's own origin passes (`src/config.zig:99`) |
| `virtualPathToDriveC` | `src/gui/web_ui.zig:852`, `src/gui/web_ui.zig:874`, `src/gui/renderer.zig:988` | `open_file`, `browse_directory`, `launch` | every other message type; the static-file branch |
| Declared-asset allowlist | `src/gui/web_ui.zig:719`, `src/gui/web_ui.zig:1201` | a request for a file under `src/gui/` that the build did not list (`src/gui/web_asset_paths.zig:29`) | the disk path is still derived from the request (`src/gui/web_ui.zig:724`); safety is the lookup, not the prefix |
| Content hashing of web assets | `src/gui/web_ui.zig:1266` | a stale or swapped embedded asset (digest mismatch is a 404) | assets served from disk in a dev tree (`src/gui/web_ui.zig:748`) |
| Security response headers | `src/gui/web_ui.zig:1300` | clickjacking, sniffing, and script injection on asset responses | error responses (`src/gui/web_ui.zig:296`) and the `Content-Security-Policy` on a `304` (`src/gui/web_ui.zig:1332`) |
| `toHostPath` anchoring | `src/path_utils.zig:425`, `src/path_utils.zig:434` | `..` escaping `drive_c/` or `/` | `Z:` and absolute POSIX paths, which are anchored at the host root |
| Child-process cap | `src/win32/kernel32/process.zig:769`, `src/win32/kernel32/process.zig:975` | unbounded `CreateProcessA` | the 16 children that do run |
| Spawn separator and env filter | `src/win32/msvcrt/process.zig:580`, `src/win32/msvcrt/process.zig:696` | guest argv parsed as host flags; guest-set `ZINE_*` configuring the child emulator | the kernel-spawned child, which inherits the full host environment (`src/win32/kernel32/process.zig:1041`) |
| WebSocket frame cap | `src/gui/web_ui.zig:350`, `src/gui/web_ui.zig:334` | an oversized `text_sync` | many clients, many frames |
| PE layout bounds | `src/loader/module.zig:216`, `src/loader/loader.zig:532` | header sizes and import names walking off the mapped image | the allocation and mapping themselves; no size quota |
| Resource string bounds | `src/win32/user32/resource.zig:186` | `LoadStringA` reading past a mapped image | other resource walks |
| Log and trace hygiene | `src/log.zig:263` via `src/log.zig:238`; trace routes through it at `src/trace.zig:23` | home paths and control characters in log and trace records; identity env values at the tracing sites (`src/log.zig:220`) | embedded newlines (`src/log.zig:185`); anything a stub prints outside `log.emit`/`trace.print` |
| Response-file trace hygiene | `src/trace.zig:30` | the contents of a response file reaching the log | the read itself (`src/win32/msvcrt/process.zig:639`) |
| Vendored-digest gate | `build.zig:447`, `build.zig:454`, `build.zig:460` | a drifted `van.min.js` or zig-toml pin | stub DLLs under `-Dexternal-stubs` |
| Linked-artifact hardening gate | `tests/check.sh:254` | a native binary built with an interpreter segment or an executable stack | in-process guest execution; the deliberate absence of PIE/RELRO/stack protector (fixed image base, static link, no libc) |
| `PR_SET_NO_NEW_PRIVS` | `src/platform/native.zig:1252` | a later privilege gain on x86_64 Linux | the privileges already held; other targets |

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
  spawner with `@/etc/passwd`. `src/win32/msvcrt/process.zig:639` opens it and
  reads up to 4096 bytes. The bytes are discarded; the guest learns only that
  the read happened, via the trace.
- **Drive the web UI from another local user.** With the default loopback
  bind, any local process can connect, send `launch`, and run a PE under
  `drive_c/` (`src/gui/web_ui.zig:870`). No `Origin` is required.
- **Expose the web UI.** `ZINE_WEB_HOST=0.0.0.0` binds every interface
  (`src/config.zig:41`). `originAllowed` then rejects browser origins other
  than the bound host's own (`src/config.zig:99`), but a client that sends no
  `Origin` is still accepted (`src/gui/web_ui.zig:569`).
- **Inherit the operator's environment.** A guest calls `CreateProcessA` and
  the child program receives the exported host environment, secrets included
  (`src/win32/kernel32/process.zig:1041`).
- **Overwrite the clipboard.** A client sends `clipboard_sync`
  (`src/gui/web_ui.zig:982`) and the guest reads the result back.
- **Exhaust the host.** A guest maps a PE whose `SizeOfImage` is large
  (`src/loader/module.zig:203`) or opens sockets without limit
  (`src/win32/ws2_32/winsock.zig:293`). Both stop at host resource limits only.
- **Plant a stub DLL.** An `-Dexternal-stubs` build loads whatever is in
  `<exe>/dll` (`src/runner.zig:79`) and runs its entry point in-process.

## 7. Document quality

- `SECURITY.md` now exists at the repository root: it names the supported
  version (the latest release, 0.12.0), notes that no support-window or
  backport policy is documented (`README.md:29`), and gives the private
  reporting route. There is no dedicated security contact address in the
  repository, and none is invented here. README "Security fixes and migration"
  (`README.md:787`) records past fixes and states the limits that are real:
  path normalization is not a sandbox, and host-path access remains available
  through other mappings.
- This file is the only threat model. Every `file:line` above was re-derived
  against `15bd0a1`. The prior revision (against `97150cd`) had drifted:
  `trace.print` bypassed log redaction — it now emits through `log.emit`
  (`src/trace.zig:23`); the kernel spawner's environment inheritance was
  stated for both spawners — MSVCRT spawn now filters `ZINE_*`
  (`src/win32/msvcrt/process.zig:696`); and the build, module, and
  response-file line references had moved. It also cited a module-registry
  mutex; the registry holds its tables unlocked
  (`src/loader/registry.zig:223`, no lock in that file).
- Claims to re-check next time: every `file:line` above, the `toHostPath`
  cases, the web UI message list, `originAllowed` on a non-loopback bind, the
  response-file read, and whether `trace.print` still routes through
  `log.emit`.

## 8. Response readiness

Note only. No infrastructure is proposed here.

- Diagnostics for an investigation: `log.warn` and `log.err` on stderr
  (`src/log.zig:289`, `src/log.zig:294`), API and instruction tracing through
  `ZINE_TRACE` and `ZINE_TRACE_INSN` (`src/main.zig:106`), and profiling
  through `ZINE_PROFILE` and `--profile` (`src/main.zig:153`). A web client
  is barely logged: peer address, connection count, and duration are absent,
  a malformed JSON message logs only its length
  (`src/gui/web_ui.zig:806`), and the `403` from a rejected `Origin` is
  silent (`src/gui/web_ui.zig:602`). A WebSocket command has no per-command
  record. A spawned child logs a pid and a handle and no path
  (`src/win32/kernel32/process.zig:1059`); its argv is traced only when
  `ZINE_TRACE` is on (`src/win32/kernel32/process.zig:1018`).
- Path from a reported vulnerability to a shipped fix: `SECURITY.md` now
  documents the reporting route and the supported version.
  `CONTRIBUTING.md` covers the release procedure. README "Security fixes and
  migration" (`README.md:787`) is a record of past fixes, not a process.
