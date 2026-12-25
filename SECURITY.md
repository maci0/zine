# Security policy

## Supported versions

Only the latest release receives security fixes (currently 0.21.0; `build.zig.zon`, `src/version.zig:6`). No support window or backports are documented (`README.md:42`); older releases receive no patches.

## Reporting a vulnerability

Open a private GitHub vulnerability report (no public issues, no public PoC exploits, no dedicated security email). Include:

- version or commit (`git rev-parse HEAD`);
- minimized guest binary, script, or request;
- host target (`x86`, `x86_64`, `wasm32`, `wasm64`) and observed effect (crash, host file access, unexpected network/process activity).

## Scope and boundaries

Zine runs untrusted 32-bit Windows PEs with host-user privileges and is not a sandbox (`docs/THREAT_MODEL.md`):

- Filesystem: `Z:\` and absolute POSIX paths hit the host root (`src/path_utils.zig:475`, `:506`).
- Network: real sockets (`src/win32/ws2_32/winsock.zig:309`, syscall wrapper `:151`).
- Processes: spawns children (`src/win32/kernel32/process.zig:1026`), reaped on guest exit (`:108`), with close-on-exec guest FDs (`src/win32/posix_fs.zig:37`). Kernel-spawned children lead their own process group so helpers are reaped too (`src/win32/kernel32/process.zig:1349`, `:23`); MSVCRT-spawned helpers are not group-killed.
- Environment: operator `ZINE_*` vars are hidden from guest env blocks (`src/win32/msvcrt/state.zig:41`). Guest `putenv` host loader/runtime vars (`isHostLoaderVar`, `src/win32/shared.zig:344`: `LD_*`/`DYLD_*` and exacts like `GCONV_PATH`) are stripped before spawning children.
- INI writes: atomic rename from exclusive temp file, not in-place truncation (`rewriteIniFileLocked`, `src/win32/kernel32/profile.zig:495`).

Optional native web UI is unauthenticated (default loopback bind, `src/config.zig:19`; do not expose to untrusted networks):

- `Host` check (`src/gui/web_ui.zig:791`, `src/config.zig:129`) runs before `Origin` check (`src/gui/web_ui.zig:772`, `src/config.zig:99`). Missing `Host` is refused; missing `Origin` is accepted, so non-browser clients sending the bound `Host` are trusted.
- Limits: 8 concurrent WebSocket clients (`src/gui/web_ui.zig:42`), 16 handler threads (`:48`).
- Logging: guest strings escape DEL, C1, Unicode bidi, CR, and LF (`neutralizeControlChars`, `src/log.zig:268`); tab is not escaped.

Past fixes: "Security fixes" / "Security fixes and migration" in `README.md` (`:653`, `:1046`). Full boundary references: `docs/THREAT_MODEL.md`.
