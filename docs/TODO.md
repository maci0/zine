# Zine — TODO / Remaining Work

Open items in priority order. See [`STATUS.md`](STATUS.md) for implementation status.

Verified baseline (2026-08-08): native **158/0**, native64 **158/0**,
wasmtime **128/0**, FLTK smoke **20/0** — all suites green. Not re-measured
since; see the note in [`STATUS.md`](STATUS.md).

## GUI (web + FLTK backends)

Only FLTK audio playback remains; common dialogs (Open/Save, Color, Font, Print,
Page Setup, Find/Replace), standard/common controls, menus, dialogs, clipboard,
icons, timers, input, focus, and window-text APIs work on both backends
(`--native` 158/0, `--wasmtime` 128/0, FLTK 20/0 under Xvfb).

- [ ] **FLTK audio playback** — `setAudioFormat` and `pushAudio` in
      `src/gui/fltk_ui.zig` are no-ops; needs an external audio library
      ([`FLTK_PLAN.md`](FLTK_PLAN.md)).

## native64 (x86_64 compat)

Fully green (158/0) — LINK.EXE ReadSymbolTable and the LIB spawn-path TLS
crash were fixed in the 2026-08-08 slice (callComparator compat routing +
RCDLL raw-syscall file IO).

## WASM

- [ ] **JIT instruction coverage**: broaden translated opcodes (SSE, x87,
      string ops, etc.) so fewer blocks fall back to interpreter; add hot-block
      pre-warming at startup.
- [ ] **zine-host CLI toolchain**: CL.EXE hits a pre-existing spawn/file gap in
      zine-host when spawning C1.DLL (unrelated to JIT; wasmtime unaffected).

## MSVCRT / stdio

`fflush`/`_flushall`/`setvbuf`/`_fcloseall`/`freopen` are implemented
(2026-08-08 slice). No remaining stdio gap: `fopen("r")` + `fgets` read-back
goes through `host_io` a byte at a time, and the STD suite section asserts the
written lines on every mode, so a wasmtime regression fails the suite.

## Long-term / infra (not GUI-blocking)

- [x] JIT x86→WASM block execution end-to-end (2026-08-08 slice) — blocks
      compile, execute via zine-host/wasmer, and re-run as hot blocks
      (sehtest/sehnest/regapp green under `--jit`). See WASM section above
      for the remaining coverage/pre-warming items.
- [ ] Browser JS JIT glue (`WebAssembly.instantiate` for compiled blocks) —
      the JIT host imports (`jit.jit_compile`/`jit.jit_call`) are ready; a
      browser runtime would provide them instead of zine-host.
- [ ] Threaded dispatch optimization for the interpreter.
