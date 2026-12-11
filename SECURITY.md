# Security policy

## Supported versions

Only the latest release receives security fixes. The current release is
0.12.0 (`build.zig.zon`, `src/version.zig:6`). There is no documented
support-window or security-backport policy (`README.md:42`): a fix lands on
the current development version and, when needed, is accompanied by a new
release — older releases are not patched.

## Reporting a vulnerability

Report privately. Open a private vulnerability report on the GitHub
repository instead of a public issue, and include:

- the affected version or, better, the commit (`git rev-parse HEAD`);
- the guest binary, script, or request that triggers it, minimized;
- the host target (`x86`, `x86_64`, `wasm32`, `wasm64`) and the observed
  effect (host crash, host file read/write, unexpected network or process
  behaviour).

There is no dedicated security contact address in this repository. The
private-report route above is the reporting path; do not publish proof-of-
concept exploit code in a public issue.

## What this project is and is not

Zine loads and runs an untrusted 32-bit Windows PE in the host process. The
guest runs with the host user's privileges: it can read and write the host
filesystem (`Z:\` and absolute POSIX paths are anchored at the host root,
`src/path_utils.zig:475`, `src/path_utils.zig:506`), open real network
sockets (`src/win32/ws2_32/winsock.zig:309`, syscall wrapper
`src/win32/ws2_32/winsock.zig:151`), and spawn child processes
(`src/win32/kernel32/process.zig:1026`). That is by design and is not a
sandbox — see `docs/THREAT_MODEL.md`. Spawned children do not outlive a
guest exit: still-running children are reaped on exit
(`src/win32/kernel32/process.zig:108`) and guest file descriptors are
close-on-exec (`src/win32/posix_fs.zig:37`); kernel-spawned children
lead their own process group so their helpers are reaped with them
(`src/win32/kernel32/process.zig:1349`, `src/win32/kernel32/process.zig:23`),
while MSVCRT-spawned helpers are not group-killed; operator `ZINE_*`
environment entries are hidden from the guest's environment blocks
(`src/win32/msvcrt/state.zig:41`). Host loader and runtime variables set
via guest `putenv` are dropped before a spawned child starts
(`isHostLoaderVar`, `src/win32/shared.zig:344`: `LD_*`/`DYLD_*` and other
loader/runtime prefixes plus named exacts such as `GCONV_PATH`). INI
writes publish by an exclusive temp file renamed over the target, not by
truncating the live file (`rewriteIniFileLocked`,
`src/win32/kernel32/profile.zig:495`).

The optional native web UI is unauthenticated. Its `Host` check
(`src/gui/web_ui.zig:772`, predicate `src/config.zig:129`) runs before
its `Origin` check (`src/gui/web_ui.zig:753`, predicate
`src/config.zig:99`) and rejects browser pages naming another host or
from another origin, including forged `Host` headers; a request with no
`Host` header is refused, while a request with no `Origin` is accepted,
so any non-browser client that sends the bound `Host` is trusted. Guest
strings reaching the log or trace escape DEL, C1, and Unicode bidi
controls as well as CR and LF (`neutralizeControlChars`,
`src/log.zig:268`); tab is not escaped. Concurrent WebSocket clients
are capped at 8 (`src/gui/web_ui.zig:42`) and handler threads at 16
(`src/gui/web_ui.zig:48`). The default bind is loopback
(`src/config.zig:19`). Do not expose it to a network you do not trust.

Records of past fixes live under "Security fixes" and "Security fixes and
migration" in `README.md` (`README.md:639`, `README.md:1025`). The threat model in
`docs/THREAT_MODEL.md` carries the file references for every boundary above.
