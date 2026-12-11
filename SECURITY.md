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
`src/path_utils.zig:477`, `src/path_utils.zig:508`), open real network
sockets (`src/win32/ws2_32/winsock.zig:311`), and spawn child processes
(`src/win32/kernel32/process.zig:1030`). That is by design and is not a
sandbox — see `docs/THREAT_MODEL.md`. Spawned children do not outlive a
guest exit: still-running children are reaped on exit
(`src/win32/kernel32/process.zig:88`) and guest file descriptors are
close-on-exec (`src/win32/posix_fs.zig:37`); operator `ZINE_*`
environment entries are hidden from the guest's environment blocks
(`src/win32/msvcrt.zig:41`).

The optional native web UI is unauthenticated. Its `Host` check
(`src/gui/web_ui.zig:767`, `src/config.zig:128`) and `Origin` check
(`src/gui/web_ui.zig:753`) reject browser pages naming another host or
origin; a client that sends neither header is accepted. Concurrent
WebSocket clients are capped at 8 (`src/gui/web_ui.zig:42`) and handler
threads at 16 (`src/gui/web_ui.zig:48`). The default bind is loopback
(`src/config.zig:19`). Do not expose it to a network you do not trust.

Records of past fixes live under "Security fixes" and "Security fixes and
migration" in `README.md` (`README.md:612`, `README.md:998`). The threat model in
`docs/THREAT_MODEL.md` carries the file references for every boundary above.
