# Zine TODO

Open items in priority order (see [`STATUS.md`](STATUS.md)).

Verified baseline (2026-08-08, not re-measured since): native 158/0, native64 158/0, wasmtime 128/0. FLTK smoke: 18/2 on 2026-12-28 (`dlgt_app`, `clr_gui` fail).

## GUI (web and FLTK backends)

Only FLTK audio remains; common dialogs (Open/Save, Color, Font, Print, Page Setup, Find/Replace), standard/common controls, menus, dialogs, clipboard, icons, timers, input, focus, and window-text APIs work on both backends (`--native` 158/0, `--wasmtime` 128/0, FLTK 18/2 under Xvfb).
The FLTK UI alone has control placement, owner drawing, toolbars, icons in lists, host fonts, and the Windows 2000 file dialog ([`STATUS.md`](STATUS.md)).

- [ ] FLTK audio playback: `setAudioFormat`/`pushAudio` (`src/gui/fltk_ui.zig`) are no-ops; FLTK lacks an audio library ([`FLTK_PLAN.md`](FLTK_PLAN.md)).

## native64 (x86_64 compat)

Green (158/0). The 2026-08-08 slice fixed `LINK.EXE` `ReadSymbolTable` (`callComparator` via compat mode) and the LIB spawn TLS crash (RCDLL file I/O on raw syscalls).

## WASM

- [ ] JIT instruction coverage: translate more opcodes (SSE, x87, string ops) to reduce interpreter fallbacks, and pre-compile hot blocks at startup.
- [ ] CLI toolchain under `zine-host`: `CL.EXE` fails spawning `C1.DLL` due to a spawn/file gap in `zine-host` (unrelated to JIT; `wasmtime` is unaffected).

## MSVCRT / stdio

`fflush`/`_flushall`/`setvbuf`/`_fcloseall`/`freopen` are implemented (2026-08-08 slice); no stdio gap remains. `fopen("r")`/`fgets` read via `host_io` byte-by-byte; STD suite assertions guard against regressions.

## Long term and infrastructure (not GUI-blocking)

- [x] End-to-end JIT x86-to-WASM block execution (2026-08-08 slice): blocks compile, run via `zine-host`/wasmer, and re-run hot (`sehtest`, `sehnest`, `regapp` green under `--jit`).
- [ ] Browser JS glue for JIT (`WebAssembly.instantiate` for compiled blocks) to replace `zine-host` on `jit.jit_compile`/`jit.jit_call`.
- [ ] Threaded dispatch optimization for the interpreter.
