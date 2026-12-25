# Security policy

## Supported versions

Only the latest release receives security fixes. It is currently 0.21.0 (`build.zig.zon`, `src/version.zig`). The project documents no support window and no backports ([CHANGELOG.md](CHANGELOG.md)); older releases receive no patches.

## Reporting a vulnerability

Open a private vulnerability report on the GitHub repository. Do not open a public issue, and do not publish a proof-of-concept exploit. There is no dedicated security email address. Include:

- the version or commit (`git rev-parse HEAD`);
- the guest binary, script, or request that triggers the problem, minimized;
- the host target (`x86`, `x86_64`, `wasm32`, `wasm64`) and the observed effect (crash, host file access, unexpected network or process activity).

## Scope and boundaries

Zine runs untrusted 32-bit Windows PEs with the privileges of the host user. It is not a sandbox (`docs/THREAT_MODEL.md`):

- Filesystem: `Z:\` and absolute POSIX paths resolve from the host root (`win32ToPosix` and `toHostPath` in `src/path_utils.zig`).
- Network: guests open real sockets (`src/win32/ws2_32/winsock.zig`).
- Processes: guests spawn host processes (`CreateProcessA` in `src/win32/kernel32/process.zig`). Children still running when the guest exits are reaped (`reapAllChildrenOnExit`), and guest file descriptors are close-on-exec (`markCloexec` in `src/win32/posix_fs.zig`). Children spawned through KERNEL32 lead their own process group, so their helpers are reaped with them (`signalChildGroup`). Helpers spawned through MSVCRT are not killed as a group.
- Environment: the operator's `ZINE_*` variables are hidden from the guest's environment blocks (`guestEnvEntryHidden` in `src/win32/msvcrt/state.zig`). Host loader and runtime variables that a guest sets with `putenv` are dropped before a child starts (`isHostLoaderVar` in `src/win32/shared.zig`: prefixes such as `LD_*` and `DYLD_*`, and exact names such as `GCONV_PATH`).
- INI writes go to an exclusive temporary file that is renamed over the target, so the live file is never truncated in place (`rewriteIniFileLocked` in `src/win32/kernel32/profile.zig`).

The optional native web UI has no authentication. It binds loopback by default (`default_host` in `src/config.zig`); do not expose it to an untrusted network.

- The `Host` check (`hostAllowed`) runs before the `Origin` check (`originAllowed`); both are in `src/gui/web_ui.zig` and `src/config.zig`. A request without `Host` is refused. A request without `Origin` is accepted, so any non-browser client that sends the bound `Host` is trusted.
- At most 8 WebSocket clients (`max_ws_clients`) and 16 handler threads (`max_ws_handlers`) run at once.
- Guest strings in the log have DEL, C1, and Unicode bidi controls escaped, as well as CR and LF (`neutralizeControlChars` in `src/log.zig`). Tab is not escaped.

[CHANGELOG.md](CHANGELOG.md) lists past fixes under "Security fixes" and "Security fixes and migration". `docs/THREAT_MODEL.md` has the file references for every boundary above.
