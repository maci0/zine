# Security policy

## Supported versions

Only the latest release receives security fixes (currently 0.21.0 in `build.zig.zon` / `src/version.zig`). No support window or backports are provided ([CHANGELOG.md](CHANGELOG.md)).

## Reporting a vulnerability

Open a private vulnerability report on GitHub (no public issues, no public PoCs, no dedicated email). Include:

- version or commit (`git rev-parse HEAD`);
- minimized guest binary, script, or request;
- host target (`x86`, `x86_64`, `wasm32`, `wasm64`) and observed effect (crash, host file access, unexpected network/process activity).

## Scope and boundaries

Zine runs untrusted 32-bit Windows PEs with host-user privileges by default (`docs/THREAT_MODEL.md`); opt-in `--sandbox` / `ZINE_SANDBOX` confines native runs via Linux Landlock or macOS Seatbelt (`src/sandbox.zig`):

- Filesystem: `Z:\` and absolute POSIX paths resolve from `/` (`win32ToPosix`, `toHostPath` in `src/path_utils.zig`).
- Network: guests open real sockets (`src/win32/ws2_32/winsock.zig`).
- Processes: guests spawn host processes (`CreateProcessA`, `src/win32/kernel32/process.zig`). Live children are reaped on exit (`reapAllChildrenOnExit`), and guest fds are close-on-exec (`markCloexec`, `src/win32/posix_fs.zig`). KERNEL32 children lead their own process group (`signalChildGroup` reaps helpers); MSVCRT helpers are not killed as a group.
- Environment: operator `ZINE_*` vars are hidden from guest env blocks (`guestEnvEntryHidden`, `src/win32/msvcrt/state.zig`). Guest-set loader/runtime vars (`isHostLoaderVar`, `src/win32/shared.zig`: `LD_*`, `DYLD_*`, `GCONV_PATH`, etc.) are stripped before child launch.
- INI writes use an exclusive temp file renamed over the target (`rewriteIniFileLocked`, `src/win32/kernel32/profile.zig`), never truncating in place.

The optional native web UI is unauthenticated and binds loopback by default (`default_host`, `src/config.zig`); do not expose it to untrusted networks.

- `hostAllowed` runs before `originAllowed` (`src/gui/web_ui.zig`, `src/config.zig`): missing `Host` is refused; missing `Origin` is accepted (any non-browser client sending the bound `Host` is trusted).
- Caps: 8 WebSocket clients (`max_ws_clients`), 16 handler threads (`max_ws_handlers`).
- Log neutralization escapes DEL, C1, Unicode bidi, CR, and LF (`neutralizeControlChars`, `src/log.zig`); tab is preserved.

Past fixes: [CHANGELOG.md](CHANGELOG.md) ("Security fixes" / "Security fixes and migration"). Full file references: `docs/THREAT_MODEL.md`.
