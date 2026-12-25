# Zine TODO

Open items in priority order. See [`STATUS.md`](STATUS.md) for implementation status.

Verified baseline (2026-08-08), with every suite green: native 158/0, native64
158/0, wasmtime 128/0, FLTK smoke 20/0. It has not been re-measured since; see the
note in [`STATUS.md`](STATUS.md).

## GUI (web and FLTK backends)

Only FLTK audio playback remains. The common dialogs (Open/Save, Color, Font,
Print, Page Setup, Find/Replace), standard and common controls, menus, dialogs,
clipboard, icons, timers, input, focus, and window-text APIs work on both backends
(`--native` 158/0, `--wasmtime` 128/0, FLTK 20/0 under Xvfb).

- [ ] FLTK audio playback. `setAudioFormat` and `pushAudio` in
      `src/gui/fltk_ui.zig` are no-ops. Playback needs an audio library, which
      FLTK does not include ([`FLTK_PLAN.md`](FLTK_PLAN.md)).

## native64 (x86_64 compat)

Fully green (158/0). The 2026-08-08 slice fixed LINK.EXE's ReadSymbolTable by
routing callComparator through compat mode, and the TLS crash on the LIB spawn path
by moving RCDLL file I/O to raw syscalls.

## WASM

- [ ] JIT instruction coverage. Translate more opcodes (SSE, x87, string ops, and
      so on) so that fewer blocks fall back to the interpreter, and compile hot
      blocks ahead of time at startup.
- [ ] The CLI toolchain under zine-host. CL.EXE fails when it spawns C1.DLL, because
      of an older spawn/file gap in zine-host that is unrelated to the JIT.
      wasmtime is unaffected.

## MSVCRT / stdio

`fflush`/`_flushall`/`setvbuf`/`_fcloseall`/`freopen` are implemented (2026-08-08
slice), and no stdio gap remains. Reading back with `fopen("r")` and `fgets` goes
through `host_io` one byte at a time. The STD suite section asserts the written
lines in every mode, so a wasmtime regression fails the suite.

## Long term and infrastructure (not GUI-blocking)

- [x] JIT x86-to-WASM block execution, end to end (2026-08-08 slice). Blocks compile,
      execute via zine-host/wasmer, and re-run as hot blocks (sehtest, sehnest, and
      regapp are green under `--jit`). The remaining coverage and pre-warming work is
      in the WASM section above.
- [ ] Browser JavaScript glue for the JIT (`WebAssembly.instantiate` for compiled
      blocks). The JIT host imports (`jit.jit_compile`/`jit.jit_call`) are ready; a
      browser runtime would provide them instead of zine-host.
- [ ] Threaded dispatch optimization for the interpreter.
