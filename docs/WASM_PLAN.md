# WASM target: running Win32 PE binaries in the browser

> Status: the WASI CLI, the in-process child PE path, JIT host execution, and a
> browser-hosted build that runs the interpreter all ship. JIT execution in the
> browser does not. Status checked 2026-09-27; the browser parts were checked again
> on 2026-12-25. [`STATUS.md`](STATUS.md) is the canonical record of what is
> implemented; the unchecked boxes below are the work that is left.

## Goal

Run unmodified 32-bit Windows PEs in the browser with Win32 API stubs, the x86
interpreter on `wasm32-wasi`, and the x86-to-WASM JIT. The stubs replace hardware
and kernel emulation. CheerpX skips the same work one layer lower, at Linux
syscalls.

## Current status

| Component | Status |
|-----------|--------|
| Platform abstraction (`platform/`) | ✅ Complete |
| WASM entry point (`wasm_main.zig`) | ✅ Complete |
| x86 interpreter core (`x86/`) | ✅ Complete |
| PE loader + import thunking for WASM | ✅ Complete |
| BSS zero-initialization | ✅ Complete |
| .rsrc write protection | ✅ Complete |
| In-process child PE execution (`_spawnvp`) | ✅ Complete |
| TEB/PEB initialization for WASM | ✅ Complete |
| Win32 stub registration for WASM | ✅ Complete (37 stub modules; 36 on every target plus `mspdb60`, WASM only) |
| x87 FPU instructions | ⚠️ Partial |
| SSE/SSE2 instructions | ⚠️ Partial (`src/x86/sse.zig`) |
| x86-to-WASM JIT compiler | ✅ Working (`src/jit/`; blocks execute end-to-end via a host runtime) |
| JIT host execution (zine-host) | ✅ Working (`--jit` via `zine-host`; SEH/nested-SEH/registry behavior verified manually, not gated by an automated test) |
| JIT host execution (browser) | ⬚ Not implemented |
| Browser JS host frontend | ⚠️ Partial (`docs/site/` runs a `-Dbrowser_ui=true` build of `zine.wasm32.wasm` in a Web Worker and provides framebuffer, title, input, and audio; web UI menus, controls, and dialogs are missing. The page in `src/gui/` still drives a native zine process over WebSocket) |
| Basic block caching | ⚠️ Partial ([`JIT.md`](JIT.md#jit-block-caching-strategy-partial): interpreter decode cache 1024-entry hash-indexed; JIT block caches fixed 4096-entry with no trace linking) |

### Test results

Current pass/fail counts per mode are tracked in [`STATUS.md`](STATUS.md)
(last verified 2026-08-08: native 158/0, native64 158/0, wasmtime 128/0).
The historical baseline at the time this plan was written:

```
Mode          Pass  Total  Notes
──────────────────────────────────────────────────
native         42    42    Full MSVC 6.0 toolchain
interpret      42    42    x86 software interpreter
wasmtime       23    36    WASI CLI (wasmtime 29+)
wasmer         23    36    WASI CLI (wasmer 7+)
```

Passing WASM tools: LINK, CVPACK, CVTRES, BSCMAKE, MIDL, MC, PREP, PROFILE,
PLIST, REBASE, VCSPAWN, UNDNAME, BIND, MAKEHM, UUIDGEN, UNDNAME-demangle,
DUMPBIN-exports.

## Architecture overview

### WASI CLI (wasmtime / wasmer)

```
┌─────────────────────────────────────────────────────┐
│  WASI Runtime (wasmtime / wasmer)                   │
│  ┌───────────────────────────────────────────────┐  │
│  │  zine.wasm32.wasm (Zig → wasm32-wasi)                │  │
│  │  ┌─────────────────────────────────────────┐  │  │
│  │  │  PE Loader (module.zig, loader.zig)     │  │  │
│  │  │  - Parse PE headers                     │  │  │
│  │  │  - Map sections into combined buffer    │  │  │
│  │  │  - Zero-fill BSS regions                │  │  │
│  │  │  - Apply base relocations               │  │  │
│  │  │  - Resolve imports → INT 0xFE thunks    │  │  │
│  │  │  - Protect .rsrc from buffer overflows  │  │  │
│  │  └──────────────┬──────────────────────────┘  │  │
│  │  ┌──────────────▼──────────────────────────┐  │  │
│  │  │  x86 Software Interpreter               │  │  │
│  │  │  - Decode-and-dispatch loop             │  │  │
│  │  │  - Lazy EFLAGS                          │  │  │
│  │  │  - INT 0xFE thunk dispatch              │  │  │
│  │  │  - _EH_prolog emulation                 │  │  │
│  │  │  - In-process child PE execution        │  │  │
│  │  └──────────────┬──────────────────────────┘  │  │
│  │  ┌──────────────▼──────────────────────────┐  │  │
│  │  │  Win32 API Stubs (37 modules)            │  │  │
│  │  │  kernel32, user32, gdi32, msvcrt, ...   │  │  │
│  │  │  (platform-agnostic via platform layer) │  │  │
│  │  └─────────────────────────────────────────┘  │  │
│  └───────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

### JIT pipeline (executing via zine-host)

```
x86 PE  →  [zine JIT compiler]  →  WASM module bytes
                                         │
           ┌─────────────────────────────▼─────────────────┐
           │  Host Runtime                                  │
           │  browser: WebAssembly.instantiate()            │
           │  zine-host: wasmer C API                       │
           │  ┌──────────────────────────────────────────┐  │
           │  │  Compiled WASM block                     │  │
           │  │  - Imports shared linear memory           │  │
           │  │  - Reads CPU state from JitCpuState       │  │
           │  │  - Executes straight-line x86 ops         │  │
           │  │  - Writes CPU state back                  │  │
           │  │  - Returns to interpreter for branches    │  │
           │  └──────────────────────────────────────────┘  │
           └────────────────────────────────────────────────┘
```

The JIT compiler (`src/jit/`) translates x86 basic blocks into standalone WASM
modules. Each module:
- imports its memory from `"env" "memory"` (shared linear memory);
- exports a `"run"` function with no parameters and no result;
- loads and saves CPU state in memory, in a prologue and epilogue around
  `JitCpuState` (64-byte struct);
- keeps `mem_base` in a local to translate guest addresses to WASM linear addresses.

See [JIT usage](JIT.md#usage) for compile-only mode and the
`-Djit_host=true` build option required for host execution.

### Target: browser-hosted

The diagram shows the target. The build that ships today,
`zig build -Darch=wasm32 -Dbrowser_ui=true`, adds the 7 `zine_ui` imports declared in
`src/gui/browser_ui.zig` to the WASI binary (framebuffer, window title, audio, input,
sleep). `docs/site/wasi_worker.js` provides them with an in-memory file system, and
`.github/workflows/pages.yml` publishes the result. It has no JIT and no IndexedDB.

```
┌─────────────────────────────────────────────────────┐
│  Browser                                            │
│  ┌───────────────────────────────────────────────┐  │
│  │  JavaScript Host                              │  │
│  │  - WebAssembly.Module instantiation           │  │
│  │  - JIT: compile + instantiate x86→WASM blocks │  │
│  │  - Canvas/WebGL for rendering                 │  │
│  │  - Keyboard/mouse event forwarding            │  │
│  │  - File system (IndexedDB / virtual FS)       │  │
│  │  - Audio (Web Audio API)                      │  │
│  └──────────────┬────────────────────────────────┘  │
│                 │ WASM imports/exports               │
│  ┌──────────────▼────────────────────────────────┐  │
│  │  zine.wasm32.wasm (same binary as CLI)               │  │
│  │  - PE Loader + x86 Interpreter + JIT          │  │
│  │  - Win32 API Stubs                            │  │
│  └───────────────────────────────────────────────┘  │
└─────────────────────────────────────────────────────┘
```

### Memory layout (WASM combined buffer)

[`MEMORY_LAYOUT.md`](MEMORY_LAYOUT.md) specifies the regions of the combined buffer,
their sizes, and the guest-to-host address translation.

A child PE that `_spawnvp` loads gets its own combined buffer. `base_addr` is the
PE's preferred `ImageBase` for every image, relocatable or not, and the interpreter
translates from it.

## In-process child PE execution

MSVC wrappers (DUMPBIN, LIB, EDITBIN) call `_spawnvp("link.exe", argv)`. On native
this spawns a child `zine`. On WASM the child runs in process (`spawnChild` in
`src/wasm_main.zig`):

1. Translate the parent's argv to host strings and resolve the PE path (Win32 to
   POSIX).
2. Save the parent's guest memory, main module, argv, command line, thunk state, and
   TEB base.
3. Load the PE, allocate a fresh combined buffer, resolve imports and thunks, and
   publish argv and the command line.
4. Run a new CPU instance. `ExitProcess`/`exit()` sets `cpu.halted` and stores the
   exit code.
5. Restore the saved state, also when the child fails, so that it cannot corrupt the
   parent. The current directory is not part of the saved state.

## WASI runtime compatibility

| Runtime | Version | Exit Codes | Filesystem | Status |
|---------|---------|-----------|------------|--------|
| **wasmtime** | 29+ | 0-125 only; ≥126 mapped to 1 | `--dir=. --dir=/` preopens (`.` first sets the WASI CWD; `/` grants absolute-path access) | Primary test target |
| **wasmer** | 7+ | 0-255 faithfully | `--volume HOST:GUEST` mounts | Fully working |

### Exit code behavior

Zine truncates the code of a Win32 `ExitProcess(N)` to `u8` (`N & 0xFF`) for WASI
`proc_exit`. Runtimes handle codes ≥126 differently:

```
ExitProcess(1000)  →  1000 & 0xFF = 232
  wasmtime:  proc_exit(232) → ERROR → host sees rc=1
  wasmer:    proc_exit(232) → host sees rc=232
```

The test suite adjusts the expected codes per runtime with `WASM_EXIT_MAX`.

### Running

```bash
# Build
zig build -Darch=wasm32

# wasmtime
wasmtime --dir=. zig-out/bin/zine.wasm32.wasm -- path/to/program.exe

# wasmtime with JIT compile-only validation
wasmtime --dir=. zig-out/bin/zine.wasm32.wasm -- --jit path/to/program.exe

# wasmer
wasmer run --volume "$(pwd):$(pwd)" --volume . zig-out/bin/zine.wasm32.wasm -- \
    "$(pwd)/path/to/program.exe"

# Build with JIT host imports (for zine-host or browser)
zig build -Darch=wasm32 -Djit_host=true

# Build zine-host native wrapper
zig build -Dhost
```

## Build targets

| Command | Output | Notes |
|---------|--------|-------|
| `zig build` | `zig-out/bin/zine.x86` | Native x86 Linux binary |
| `zig build -Darch=wasm32` | `zig-out/bin/zine.wasm32.wasm` | WASI binary, works with wasmtime/wasmer |
| `zig build -Darch=wasm32 -Djit_host=true` | `zig-out/bin/zine.wasm32.wasm` | WASI + JIT host extern imports (same path; rebuild before switching suites) |
| `zig build -Dhost` | `zig-out/bin/zine-host` | Native wasmer wrapper (WASI + JIT imports) |
| `zig build test` | (none) | Unit tests (host architecture) |

The `--jit` runtime flag works with the standard WASM build in compile-only mode.
Only the execution of JIT blocks needs the `-Djit_host=true` build flag, and with it a
host that provides the `jit_compile`/`jit_call`/`jit_reset_blocks` imports (zine-host
or a browser runtime). All three are required at instantiation; see
`src/jit/host_wasm.zig`.

## Known limitations

### Architecture

| Limitation | Impact | Status |
|-----------|--------|--------|
| **CL.EXE child process** | CL.EXE spawns C1.DLL/C2.DLL as child processes | ✅ Fixed: CL boots C1.DLL and spawns LINK.EXE (see `CLI_STATUS.md`); only the zine-host wrapper still has a spawn gap |
| **Child PE argv** | DUMPBIN/LIB/EDITBIN spawn LINK.EXE via `_spawnvp`; child needs argv | ✅ Fixed: in-process child execution passes argv; suite green on wasmtime |
| **Partial x87 FPU** | FNINIT/FNSTCW/FLDCW + many ops decoded but not all executed | Blocks float-heavy apps |
| **Partial SSE** | Basic SSE support in `sse.zig` | Sufficient for MSVC6 targets |
| **Header-sized stack** | Deeply recursive programs may overflow a small `SizeOfStackReserve` | The stack is `pe.guestStackReserve` on the PE header (floored at 64 KB, capped at 16 MB); raise the header value, not a constant |

Block caching is implemented; see `decode_cache.zig` and the status table above.

### Platform

| Limitation | Impact |
|-----------|--------|
| **Single-threaded** | `CreateThread` runs the start routine synchronously, so the guest sees one thread |
| **No GUI rendering under WASI** | A WASI runtime has no browser attached, so GUI apps run without a display. A `-Dbrowser_ui=true` build draws in the browser page that hosts it, and the native web backend renders over WebSocket |
| **No file persistence** | WASI preopened dirs only |
| **No networking** | Winsock stubs are minimal |
| **No audio** | DirectSound/WinMM stubs produce audio only in a `-Dbrowser_ui=true` build |
| **Memory ceiling: 2 GB** | WASM linear memory limit |

### Interpreter performance

These figures are historical. They were measured on an earlier tree with no record
of the hardware, guest budget, or rerun command, and cannot be reproduced from this
repository. Do not quote them as current rates; rerun `tests/benchmark.sh` (modes
5-8) for present numbers.

| Metric | Value |
|--------|-------|
| Sieve benchmark (WASM/wasmtime) | ~330 iter/s (stale, see above) |
| Sieve benchmark (WASM/wasmer) | ~425 iter/s (stale, see above) |
| Sieve benchmark (native interpret) | ~441 iter/s (stale, see above) |
| Sieve benchmark (native direct) | ~150K iter/s (stale, see above) |
| Estimated overhead | ~300-450x vs native (stale, see above) |

## Implementation plan

### Phase 1: platform abstraction (complete)
### Phase 2: x86 interpreter core (complete)
### Phase 3: x87 FPU instructions (partial)
### Phase 4: browser-hosted WASM (partial)

The demo at `docs/site/` loads `zine.wasm32.wasm` in a page, with the browser
supplying the host imports, and runs guests in the interpreter. Menus, controls, and
dialogs are not drawn there, and message boxes return their default answer. The other
browser page (`src/gui/index.html`, `app.js`), which the native build serves, is
complete, but it drives a native zine process over WebSocket. The JIT glue is open in
phase 6.

### Phase 5: testing and hardening (in progress)

- [x] Run MSVC CLI tools through the interpreter (counts tracked in [`STATUS.md`](STATUS.md))
- [x] Run MSVC CLI tools through WASM (counts tracked in [`STATUS.md`](STATUS.md))
- [x] Fix BSS zero-initialization for WASM
- [x] Fix .rsrc write protection
- [x] Implement in-process _spawnvp for child PE execution
- [x] Fix _EH_prolog emulation in interpreter mode
- [x] Fix DLL search path (host PATH fallback)
- [x] Fix POSIX path heuristic for MSVC option args
- [x] Fix child PE argv passing (CRT __getmainargs cache)
- [x] Fix CL.EXE child process execution (C1.DLL/C2.DLL)
- [x] Profile interpreter hot spots (`--profile` / `ZINE_PROFILE`, `src/profiler.zig`)
- [x] Create browser demo page (`src/gui/index.html` + `app.js`, embedded in native builds and served over HTTP/WebSocket by the zine process)

### Phase 6: JIT compiler (in progress)

- [x] WASM binary emitter (`emitter.zig`)
- [x] x86 instruction translation (`translate.zig`, `compiler.zig`)
- [x] JitCpuState struct (state-via-memory transfer)
- [x] Memory import + function export in generated modules
- [x] Prologue/epilogue (load/store registers + EFLAGS)
- [x] mem_base translation (guest VA to WASM linear address)
- [x] Control flow detection (stop at branches and let the interpreter handle them)
- [x] WASM guest host bindings over `jit_compile`/`jit_call`
- [x] zine-host skeleton (wasmer C API)
- [x] Benchmark mode 8 (zine-host + JIT)
- [x] Implement zine-host wasmer C API integration (WASI + JIT host in `src/host_main.zig`; end-to-end via `zine-host --jit`)
- [ ] Browser JS JIT glue (WebAssembly.instantiate for compiled blocks)
- [x] Hot block detection and execution counting (per-block counters in a 4096-entry direct-mapped table; live milestone logs and an end-of-run top-8 report)
- [x] JIT invalidation on code page writes (SMC hook: `stub_common.smc_invalidate_cache` calls `flushJitCache`)

### Phase 7: optimization (not started)
