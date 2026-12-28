# Zine architecture

Zine runs 32-bit Windows PEs on Linux (x86/x86_64/aarch64), macOS (aarch64/x86_64), and
WebAssembly. It resolves their imports to built-in Win32 stubs and renders their GUIs
over WebSocket or, optionally, with FLTK 1.4 (Linux x86/x86_64/aarch64, macOS).

## High-level overview

![Zine architecture: abstraction layers](diagrams/architecture-layers.svg)

![Guest address space and Win32 thunk dispatch](diagrams/memory-and-thunk-dispatch.svg)

## Build targets

The build system (`build.zig`) supports seven target combinations:

| Target | Architecture | Description |
|--------|-------------|-------------|
| **x86** (x86/x86_64 Linux default) | `i386-linux` | Native 32-bit. Image base `0x70000000` leaves low space (`0x00400000+`) free for guest PEs. SSE/SSE2/AVX/AVX2 disabled to preserve 4-byte stack alignment; do not re-enable. |
| **x86_64** | `x86_64-linux` | 32-bit compat mode (`CS=0x23`), guest memory in low 4 GB (`MAP_32BIT`). API calls use `INT 0xFE` → SIGSEGV dispatch to 64-bit Zig stubs. |
| **aarch64-linux** (`-Darch=aarch64 -Dos=linux`) | `aarch64-linux-gnu` | `zine.aarch64-linux` (static ELF). Software interpreter with `GuestMemory` (`runner.GuestImage`), `INT 0xFE` thunks, Linux syscalls (`src/platform/native.zig`). |
| **aarch64** (Apple Silicon default) | `aarch64-macos` | `zine.aarch64` (links `/usr/lib/libSystem.B.dylib` only). Software interpreter with `GuestMemory` (`runner.GuestImage`), `INT 0xFE` thunks, 16 KB page alignment, W^X-safe RW mappings (`src/platform/macos.zig`). |
| **x86_64-macos** (`-Darch=x86_64 -Dos=macos`) | `x86_64-macos` | `zine.x86_64-macos` (links `/usr/lib/libSystem.B.dylib` only). 32-bit compat mode via LDT CS/DS/FS (`i386_set_ldt`), Mach VM low-4GB mappings (`src/patch_macos_lowmem.zig`, `__TEXT` at `0x70000000`), and `INT 0xFE` → SIGSEGV dispatch (`src/platform/fault_handler.zig`). |
| **wasm32** | `wasm32-wasi` | Software interpreter under WASI. Memory: 256 MB initial, 2 GB max. |
| **wasm64** | `wasm64-wasi` | Experimental 64-bit WASI build of `wasm_main.zig`; same interpreter path, not in test suites. |

## Subsystems

### 1. Entry points

#### Native: [`src/main.zig`](../src/main.zig)

The native entry point parses the CLI:
- `-t`, `--trace`, `--trace-insn`: API and instruction tracing
- `--trace-api`: API tracing only
- `-i`, `--interpret`: software x86 interpreter
- `--jit`: x86-to-WASM JIT (validates on native; executes with `-Djit_host=true` and a JIT host)
- `--profile`: report hot code pages, opcodes, and stub calls
- `-q`, `--quiet`: warnings and errors only on stderr
- `--argv0 <name>` / `--argv0=<name>`: override guest `argv[0]`
- `-o`, `--output <auto|text|json>` (or `=<fmt>`): diagnostic format (`auto` stays text on pipes)
- `schema`: print the CLI Spec and exit (`zine -- schema` runs a file named `schema`)
- `update`, `upgrade`: install the latest release (`--check` reports only)
- `--fltk`: native FLTK GUI instead of the web UI
- `--no-gui`: no GUI, even for GUI-subsystem apps
- `-h`, `--help` / `-v`, `--version`: help / version
- `--`: end of zine options

The environment variables are `ZINE_LOG_LEVEL`, `ZINE_TRACE`, `ZINE_TRACE_INSN`, `ZINE_PROFILE`, `ZINE_WEB_HOST`, `ZINE_WEB_PORT`, `ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`, `ZINE_CWD`, `ZINE_SEED`, and `NO_COLOR`.

The entry point also preprocesses `.bat`/`.cmd` files (`bat.zig`), derives `PATH`/`argv`/`envp` from them, installs the `SIGSEGV`/`SIGFPE`/`SIGILL` signal handlers (SEH and AppCompat shims), loads modules and imports, and detects `IMAGE_SUBSYSTEM_WINDOWS_GUI`.

There are three native execution modes: direct native execution (default on x86; x86_64 Linux and x86_64 macOS run in 32-bit compat mode via thunks), the interpreter (`--interpret`; default on aarch64 Linux and aarch64 macOS), and JIT-validated interpretation (`--jit`; executing compiled blocks needs `-Djit_host=true` with `jit_compile`/`jit_call`).

#### WASM: [`src/wasm_main.zig`](../src/wasm_main.zig)

The WASM entry point runs under WASI (e.g. `wasmtime`) and uses the interpreter by default. `--jit` executes compiled blocks when the host provides `jit_compile`/`jit_call`, as `zine-host` does. A `-Dbrowser_ui=true` build runs in a browser worker instead (see [`WASM_PLAN.md`](WASM_PLAN.md)). The combined buffer is laid out as `[PE image] [stack (SizeOfStackReserve, 64KB–16MB)] [thunks (24 KB, THUNK_RESERVE_BYTES)] [heap (SizeOfHeapReserve, 128MB–512MB)]`, which keeps the thunks past `SizeOfImage`.

### 2. PE parser

[`src/pe.zig`](../src/pe.zig) defines the PE/COFF (Common Object File Format) data structures (`IMAGE_DOS_HEADER`, `IMAGE_NT_HEADERS32`, `IMAGE_SECTION_HEADER`, etc.) and the `PEParser` struct, which parses PE files from raw byte buffers. The parser validates the MZ (Mark Zbikowski, the DOS signature `0x5A4D`) and PE signatures, extracts the section headers, and has accessors for the NT headers and sections.

[`src/pe_resources.zig`](../src/pe_resources.zig) declares the three-level resource directory structs (Type → Name → Language) and the `RT_*` constants. `Module.getResource()` in `src/loader/module.zig` walks them to extract icons, menus, dialogs, and other embedded resources.

### 3. Module loader

The loader in [`src/loader/`](../src/loader/) consists of eight modules: four core modules, `json_utils.zig`, and three resource parsers:

| Module | Responsibility |
|--------|---------------|
| [module.zig](../src/loader/module.zig) | Loads a PE file from disk, maps it into memory via `platform.mmap`, copies section data, and applies base relocations if the image was loaded at a non-preferred address. |
| [registry.zig](../src/loader/registry.zig) | Maintains a name → `Module*` mapping and search path list. Handles DLL (Dynamic Link Library) search order. `modulesInLoadOrder` and `findModuleByName` read the insertion-ordered list rather than the map, so import resolution and a name two modules share resolve the same way on every run. |
| [env.zig](../src/loader/env.zig) | The `Environment` struct ties together the module registry and built-in stub exports. Provides `resolveExport()` which first checks built-in stubs (our verified implementations), then falls back to PE DLLs loaded from disk. Also contains `addBuiltinExportComptime()`, which registers a comptime thunk handler as a builtin export and fixes the calling convention at registration via `isCdeclExport` in [`src/calling_convention.zig`](../src/calling_convention.zig): MSVCRT/MSVCP modules and USER32 `wsprintfA`/`wsprintfW` are cdecl, everything else is stdcall unless registered thiscall. |
| [loader.zig](../src/loader/loader.zig) | Walks the PE import directory, resolves each function by name or ordinal, and patches the IAT (Import Address Table). On native targets, writes host function addresses directly. On WASM, allocates `INT 0xFE` thunk stubs in guest memory. The `DllMain` (`DLL_PROCESS_ATTACH`) call for a loaded PE DLL is made in [kernel32/process.zig](../src/win32/kernel32/process.zig) (`LoadLibraryA`, or `attachStaticImports` for linked DLLs of guests in guest memory), not here. |
| [json_utils.zig](../src/loader/json_utils.zig) | Shared JSON reader for the resource parsers (dialog, icon, menu). |
| [dialog_parser.zig](../src/loader/dialog_parser.zig), [icon_parser.zig](../src/loader/icon_parser.zig), [menu_parser.zig](../src/loader/menu_parser.zig) | Parsers for PE dialog, icon, and menu resources. |

#### Import resolution flow

```mermaid
flowchart TD
    A[PE Import Directory] --> B{For each DLL import}
    B --> C[Load dependency via Registry]
    C --> D{For each function}
    D --> E{Import by name or ordinal?}
    E -->|Name| F[resolveExport: Builtin stubs → PE DLLs]
    E -->|Ordinal| G[resolveExport with ordinal_N key]
    F --> H{Found?}
    G --> H
    H -->|Yes, Native| I["Patch IAT with host address"]
    H -->|Yes, WASM| J["Write INT 0xFE thunk code\nRegister thunk handler"]
    H -->|No| K["Patch to not_implemented\nRegister as unresolved"]
```

### 4. x86 emulation engine

The software interpreter in [`src/x86/`](../src/x86/) is the default on WASM and aarch64 (Linux/macOS) and runs on x86/x86_64 with `--interpret`. On WASM, `--jit` with a supporting JIT host executes compiled blocks instead.

| Module | Responsibility |
|--------|---------------|
| [cpu.zig](../src/x86/cpu.zig) | CPU state: 8 GPRs (General Purpose Registers: EAX, ECX, EDX, EBX, ESP, EBP, ESI, EDI), EIP (Extended Instruction Pointer), segment registers, lazy EFLAGS (CPU status flags register), FPU (Floating Point Unit) state, and guest memory reference. Provides inline typed accessors for 8/16/32-bit register operations and stack push/pop. |
| [decoder.zig](../src/x86/decoder.zig) | Instruction decoder. Reads opcode bytes, prefixes, ModR/M (addressing mode byte), SIB (Scale-Index-Base byte), displacement, and immediates from the code stream. Produces a compact `Instruction` struct (~28 bytes) using flat `OpKind`/register/memory fields instead of tagged unions, optimized for cache-friendly decode caching. |
| [decode_cache.zig](../src/x86/decode_cache.zig) | Instruction decode cache (inspired by Blink's `OpCache`). A 1024-entry hash-indexed cache that maps guest EIP addresses to previously decoded instructions, eliminating redundant decoding in loops. Validated by EIP tag, fetch length, and every fetched byte. |
| [block_cache.zig](../src/x86/block_cache.zig), [`block_cache/`](../src/x86/block_cache/) | Portable Tier 1 basic-block threaded bytecode engine (direct-threaded `sw: switch` on native hosts, reducible `.dispatch` loop on WebAssembly). Submodules hold IR/cache/pool (`ir.zig`), liveness/fusion compiler (`compiler.zig`), guarded memory/loop helpers (`mem_ops.zig`), extended integer/SSE2/x87 FP ops (`fp_ops.zig`), unrolled zero-BTB-mispredict self-loops (`hot_loop.zig`), and unit tests (`tests.zig`); uses an exact 4 KiB-page SMC bitmap across 4 GiB. |
| [native_jit.zig](../src/x86/native_jit.zig), [`native_jit/`](../src/x86/native_jit/) | Tier 2 W^X native `x86_64` (Linux and macOS) dynamic binary translator for `--interpret` (`native_linear`). Submodules hold slab/pool/page-SMC state (`state.zig`), x86_64 encoder/FXSAVE trampoline (`emitter.zig`), block/loop translator with two-bit flag liveness (`compiler.zig`), bulk `REP`/SSE2 helpers (`helpers.zig`), and unit tests (`tests.zig`). Compiles into a 4 MiB `RW` -> `RX` slab with pinned GPR/XMM0–7, hardware x87/SSE2/RFLAGS, in-place `rel32` patching, and an exact 4 KiB-page SMC table across 4 GiB. |
| [aarch64_jit.zig](../src/x86/aarch64_jit.zig), [`aarch64_jit/`](../src/x86/aarch64_jit/) | Tier 2 W^X native `aarch64` (Linux `mprotect` and macOS `MAP_JIT` + `pthread_jit_write_protect_np`) dynamic binary translator over `GuestMemory`. Submodules hold slab/pool/page-SMC state (`state.zig`), ARM64 encoder/trampoline (`emitter.zig`), block translator with carry-polarity tracking (`compiler.zig`), and unit tests (`tests.zig`). Pins EAX–EDI to W0–W7 and XMM0–7 to V0–V7 with hardware NEON/FP, bounds/write-protect guards, and an exact 4 KiB-page SMC table across 4 GiB. |
| [execute.zig](../src/x86/execute.zig) | Main interpreter loop. Dispatches to `native_jit.zig` (`x86_64` `native_linear`), `aarch64_jit.zig` (`aarch64` `GuestMemory`), or `block_cache.zig` when tracing and profiling are off; uses the per-instruction decode-cached loop for tracing, profiling, and fallbacks. Dispatches `INT 0xFE` to the thunk table and delegates FPU/SSE fallbacks to `fpu.zig`/`sse.zig`. |
| [sse.zig](../src/x86/sse.zig) | SSE/SSE2/MMX instruction execution. Handles all SIMD instructions dispatched from `execute.zig`. Prefix byte determines variant (none=PS/MMX, 66=PD/XMM integer, F3=SS, F2=SD). |
| [flags.zig](../src/x86/flags.zig) | Lazy EFLAGS computation. Defers CF (Carry), ZF (Zero), SF (Sign), OF (Overflow), PF (Parity) flag calculations until read, recording the operation type and operands. |
| [fpu.zig](../src/x86/fpu.zig) | x87 FPU state (ST(0)–ST(7) floating-point register stack, control/status words) and arithmetic, with the control word's rounding and precision and the status word's exception flags. |
| [exception.zig](../src/x86/exception.zig) | Exceptions that guest instructions raise under the interpreter (`#DE`, `#UD`, `#BP`, `#BR`, `#MF`, jumps to unmapped addresses). Builds `EXCEPTION_RECORD` + `CONTEXT` on the guest stack and runs the handlers of the `FS:[0]` chain as guest code; `INT 0xFD` at their return address brings the disposition back. |
| [memory.zig](../src/x86/memory.zig) | `GuestMemory` struct, which translates guest virtual addresses to host buffer offsets. Provides inline `read8/16/32`, `write8/16/32`, and `readSlice`/`writeSlice`. Supports `native_linear` mode for direct host memory access when using `--interpret` on native targets. |
| [thunks.zig](../src/x86/thunks.zig) | Thunk dispatch table. Maps thunk IDs to handlers. On `INT 0xFE`, reads the 4-byte thunk ID from the code stream and calls the registered handler with the CPU state. Also manages the native import registry for stdcall (callee-cleans-stack calling convention) parameter cleanup. |
| [compat_thunks.zig](../src/x86/compat_thunks.zig) | x86_64 compatibility mode thunk pool (Linux and Intel macOS). Allocates `INT 0xFE` stubs in a 256KB executable pool in the low 4GB. When the SIGSEGV handler (`platform/fault_handler.zig`) detects `CD FE`, `dispatchFromSignal()` reads 32-bit args from the guest stack, calls 64-bit Zig stubs, and writes results back via `signal_context.ucontext_t`. Also provides `enterCompatMode()`/`callCompat32()` using `iretq` to switch CS to `platform.compatCs()`. |
| [compat_abi.zig](../src/x86/compat_abi.zig) | Native adapters for pointer slots in the guest's fixed 32-bit ABI on 64-bit hosts: pointer outputs are staged in host-sized slots, then copied back as exactly four bytes so adjacent guest memory is never overwritten. |

#### Thunk mechanism (WASM, aarch64, and x86_64 compat mode)

On WASM, aarch64 (Linux/macOS), and x86_64 (Linux/macOS), a guest cannot call a Win32 stub by jumping to its native function pointer. All use the same `INT 0xFE + thunk_id` mechanism:

1. During import resolution, each stub gets a thunk slot written into guest memory: `CD FE` (`INT 0xFE`, a software interrupt) followed by a 4-byte thunk ID.
2. The PE's IAT is patched to point to this thunk code.
3. When the guest x86 code executes `CALL [IAT_entry]`, it jumps to the thunk.
4. On WASM and aarch64 (`platform.uses_guest_memory`), the interpreter's `INT 0xFE` handler reads the thunk ID and dispatches to the registered Zig function. On x86_64 Linux and Intel macOS, `INT 0xFE` in 32-bit compat mode triggers SIGSEGV; `platform/fault_handler.zig` detects `CD FE` at the faulting IP, reads the thunk ID, and calls `compat_thunks.dispatchFromSignal()`.
5. The dispatcher reads the 32-bit arguments from the guest stack, calls the stub function, writes the return value to EAX, and adjusts ESP for stdcall cleanup. On x86_64 it does so through the ucontext (RAX, RSP, and RIP, which it sets to the return address).

On WASM and macOS, thunks live in a dedicated 24 KB region past the PE image and stack in the `GuestMemory` combined buffer (see [`MEMORY_LAYOUT.md`](MEMORY_LAYOUT.md) and [`memory-and-thunk-dispatch.svg`](diagrams/memory-and-thunk-dispatch.svg)). On x86_64 Linux they live in a 256 KB executable pool mapped with `MAP_32BIT`, so that their addresses fit in 32-bit IAT slots (~2-5 µs per call).

### 5. Win32 API stubs

The Win32 API is implemented in [`src/win32/`](../src/win32/) by 38 embedded stub modules: 37 registered on every target, plus `mspdb60` on WASM only. Of the 38, 37 have a standalone DLL source under `src/dll/`, including `mspdb60`. `mpr` has none, so `-Dexternal-stubs` builds do not produce an `mpr.dll`. `rcdll` is registered on every target because the real RCDLL.DLL fails to compile DIALOG templates on native.

Each registered module exports a `register()` function that adds its exports to the `Environment`. Two entries in the table below are not registered modules of their own: `display_surface.zig` holds state shared by `ddraw` and `d3d7`, and `d3d7/d3d7.zig` has the interfaces that `ddraw.zig` hands out through `QueryInterface`. Unresolved functions fall back to `not_implemented`, which prints a diagnostic and ends the process (native: `std.process.exit(1)`; WASM: trap).

| Category | Stubs |
|----------|-------|
| **CRT (C Runtime)** | `msvcrt.zig` (argc/argv/envp, malloc/free, stdio, string functions) |
| **Kernel** | `kernel32.zig` (process, memory, file I/O, heap, threading, registry), `ntdll.zig` (NT system information queries) |
| **User Interface** | `user32.zig`, `comctl32.zig`, `comdlg32.zig`, `shell32.zig` |
| **Graphics** | `gdi32.zig` (GDI, the Graphics Device Interface), `msimg32.zig` (blends, gradients), `ddraw.zig` (DirectDraw), `d3d7/d3d7.zig` (Direct3D 3/7 interfaces reached via DirectDraw's `QueryInterface`, with a software rasterizer), `d3d8.zig` (Direct3D 8), `display_surface.zig` (the primary surface and display mode that ddraw and d3d7 present through) |
| **Audio/Input** | `dsound.zig` (DirectSound), `winmm.zig` (Windows Multimedia), `dinput.zig` (DirectInput), `dinput8.zig` (DirectInput8), `mss32.zig` (Miles Sound System) |
| **Security/RPC** | `advapi32.zig`, `rpcrt4.zig` (RPC, Remote Procedure Call), `ole32.zig` (OLE, Object Linking and Embedding), `oleaut32.zig` (OLE Automation) |
| **Networking** | `wsock32.zig`, `ws2_32.zig`, `icmp.zig` |
| **Other** | `imm32.zig`, `version.zig`, `winspool.zig`, `setupapi.zig`, `shlwapi.zig`, `msvcp60.zig`, `mpr.zig`, `nddeapi.zig`, `imagehlp.zig`, `mfc42.zig`, `cards.zig`, `vdmdbg.zig`, `mag_hook.zig`, `rcdll.zig`; `mspdb60.zig` (WASM-only) |

#### Calling convention

[`src/calling_convention.zig`](../src/calling_convention.zig) defines `WINAPI` as `.winapi` on x86/x86_64 (stdcall on 32-bit, Win64 on 64-bit) and as `.c` on all other targets (WASM, ARM, etc.). The alias hides the difference between stdcall, where the callee pops the arguments, and cdecl, where the caller does.

The same file names the three guest conventions a built-in import can have (`Convention`: `cdecl`, `stdcall`, `thiscall`). A `thiscall` export is registered with `addBuiltinExportComptimeCC(..., .thiscall)` and takes `this` as its first parameter; its decorated name must say `__thiscall` (`isThiscallName`). Every dispatcher hands the guest's `ECX` to it as that parameter and pops the stack arguments only: native x86 through a naked shim in `env.zig`, the other modes through `thunks.callStub`.

### 6. TEB (Thread Environment Block), PEB (Process Environment Block), and the FS segment register

[`src/teb_layout.zig`](../src/teb_layout.zig) holds the structure layouts (`TEB`, `PEB`, `NT_TIB`, `CONTEXT`, `EXCEPTION_RECORD`, ...) and the host-visible TEB state (`teb_fs_selector`, `teb_base_addr`, the thread-local `thread_teb`). It imports nothing but `std`, because the host signal handler in `src/platform/native.zig` reads and writes that state, and a layout module that imported `src/platform.zig` would close an import cycle. [`src/win32/teb.zig`](../src/win32/teb.zig) owns the allocation and FS-segment setup that do need the platform layer.

#### What is the FS segment register?

Windows NT points FS at the per-thread TEB, so an instruction like `mov eax, [fs:0x30]` reads a thread-local OS field without a global or a function call. The other segments have a flat base of 0 in 32-bit protected mode.

| Access | Offset | TEB Field | Used By |
|--------|--------|-----------|---------|
| `FS:[0x00]` | 0x00 | `ExceptionList` | SEH (Structured Exception Handling) chain head |
| `FS:[0x04]` | 0x04 | `StackBase` | Stack overflow detection (MSVC `_chkstk`) |
| `FS:[0x08]` | 0x08 | `StackLimit` | Stack overflow detection |
| `FS:[0x18]` | 0x18 | `Self` | TEB self-pointer (`NtCurrentTeb()`) |
| `FS:[0x20]` | 0x20 | `ClientId.UniqueProcess` | `GetCurrentProcessId()` |
| `FS:[0x24]` | 0x24 | `ClientId.UniqueThread` | `GetCurrentThreadId()` |
| `FS:[0x30]` | 0x30 | `ProcessEnvironmentBlock` | PEB pointer (heap, image base, params) |
| `FS:[0x34]` | 0x34 | `LastErrorValue` | `GetLastError()` / `SetLastError()` |

#### TEB/PEB initialization

Zine allocates a page-aligned TEB struct, fills in the fields guests read, and creates a PEB with `RTL_USER_PROCESS_PARAMETERS` (command line, environment block in UTF-16, current directory).

`StackBase`/`StackLimit` name the guest stack of each mode. The interpreter stack sits at `0x05000000` and takes its size from the PE header (`SizeOfStackReserve` clamped to 64 KB–16 MB by `pe.guestStackReserve`). The x86_64 compat guest stack is a fixed 16 MB at the same address, but there the bounds name a wide span (`0x7FFF0000` down to `0x00100000`) that covers every low-4GB mapping, because several host stacks serve the guest and the CRT compares against `StackLimit`. The bounds must not be zero: MSVC compilers (e.g. `cl.exe` / `c1.dll`) check the span to detect stack overflow and abort with error C1063 when it is zero. `initTEB` seeds the fields from the host stack bounds returned by `platform.getStackBounds`, and the mode setup in `main.zig` then overwrites them as above.

#### Configuring FS on each platform

| Platform | Mechanism | Details |
|----------|-----------|---------|
| **Native x86 (32-bit)** | `set_thread_area` syscall | Allocates a GDT (Global Descriptor Table) entry via syscall 243 (`__NR_set_thread_area`), sets its base address to the TEB, and loads the resulting selector into the FS register. |
| **Native x86_64 (64-bit)** | `modify_ldt` | `setupFS` writes an LDT (Local Descriptor Table) entry based at the thread's TEB through the `modify_ldt` syscall (154); every thread has its own. The selector is loaded only while 32-bit code runs. Host code finds its thread-locals through FS too, so the signal handler puts the host base back first (`wrfsbase`, or `arch_prctl(ARCH_SET_FS)` on hosts without it), and `callCompat32`, `enterCompatMode` and the handler's return load the selector again. |
| **WASM & macOS (interpreter)** | `cpu.fs_base` field | No hardware segment register is configured. The interpreter's `resolveSegmentAddress(.fs, offset)` adds `cpu.fs_base + offset` to compute the effective address. The FS base is set to the TEB guest address during CPU initialization. |

### 7. Platform abstraction

[`src/platform.zig`](../src/platform.zig) selects a backend from [`src/platform/`](../src/platform/) at comptime. It wraps the OS-specific functions and exposes comptime capability flags (`is_native`, `is_wasm`, `is_macos`, `is_x86`, `is_x86_64`, `wide_host`, `uses_guest_memory`, `host_pointers_fit_u32`, `case_insensitive_fs`):

| API | Linux (`native.zig`) | macOS (`macos.zig`) | WASM (`wasm.zig`) |
|-----|----------------------|---------------------|-------------------|
| `mmap`/`munmap` | Linux `mmap`/`munmap` syscalls (`MAP_32BIT` on x64) | Darwin `mmap`/`munmap` (16 KB aligned, W^X-safe RW) | Zig allocator (page-aligned) |
| `fileId` | `statx` device + inode | `fstatat` device + inode | Returns `null` (path fallback) |
| `fsync` | Raw `linux.fsync` | `std.c.fsync` | No-op |
| `setupFS` | `modify_ldt` or `set_thread_area` | No-op (interpreter uses `cpu.fs_base`) | No-op (interpreter uses `cpu.fs_base`) |
| `spawnThread` | `std.Thread.spawn` (detached) | `std.Thread.spawn` (detached) | Always returns `false` |
| `yield`/`sleep`/`Mutex` | `std.Thread` + `linux.nanosleep` | `std.Thread` + `std.c.nanosleep` | No-ops / no-op mutex |
| `readExceptionList` | Reads `FS:0` on x86 | Returns `0xFFFFFFFF` | Returns `0xFFFFFFFF` |
| `guest_process_id` | Fixed `4` | Fixed `4` | Fixed `4` |
| `getStackBounds` | `/proc/self/maps` `[stack]` | Returns zeros (guest stack in `GuestMemory`) | Returns zeros |
| `installSegfaultHandler` | `sigaction(SIGSEGV, SIGFPE, SIGILL)` | No-op | No-op |
| `pipe`/`dup` | `pipe2(CLOEXEC)` / `fcntl(DUPFD_CLOEXEC)` | `std.c.pipe` + `FD_CLOEXEC` / `DUPFD_CLOEXEC` | Returns `error.SystemResources` |
| `lseek` | `linux.lseek` / `llseek` | `std.c.lseek` | WASI `fd_seek` |
| `exitProcess` | `exit_group` / `std.process.exit` | `std.process.exit` | `std.process.exit` |
| `timestamp` | `clock_gettime(CLOCK_REALTIME)` | `std.c.clock_gettime(.REALTIME)` | Returns `0` |
| `mprotect`/`mprotectExec` | Linux `mprotect` | `std.c.mprotect` (RW; no-op for exec under W^X) | No-op |

### 8. GUI / renderer

The code in [`src/gui/`](../src/gui/) shows Win32 GUI applications in a web browser (web backend) or in a native FLTK window (FLTK backend, see [`FLTK_PLAN.md`](FLTK_PLAN.md)). WASM builds with `-Dbrowser_ui=true` draw into the page that hosts them (`browser_ui.zig`). All backends share the functions in `renderer.zig`; the diagram below shows the web path.

#### Backend architecture

```
┌─────────────────────────┐
│   Win32 Stubs           │   user32: CreateWindow, SetWindowText, ...
│  (ddraw, gdi32, d3d8)   │   ddraw/d3d8: framebuffer writes
└───────────┬─────────────┘
            │ writes to
            ▼
┌─────────────────────────┐
│    renderer.zig          │   Framebuffer (BGRA — Blue/Green/Red/Alpha)
│    Shared API surface    │   Fixed 4 MB surface (1024×1024 pixels);
│                          │   up to 4096 per axis, scaled down to fit
│                          │   State caching (menu, title, dialogs, audio)
└───────────┬─────────────┘
            │ delegates to
            ▼
┌─────────────────────────┐
│    web_ui.zig            │   HTTP (Hypertext Transfer Protocol) server
│    WebSocket transport   │   on ZINE_WEB_HOST:ZINE_WEB_PORT
│                          │   Serves static files from src/gui/
│                          │   Pushes frames + JSON (JavaScript Object Notation)
└───────────┬─────────────┘
            │ WebSocket
            ▼
┌─────────────────────────┐
│    Browser Frontend      │   index.html + app.js + win2k.css
│    Canvas + Win2K theme  │   Renders framebuffer on <canvas>
│    (win2k.css)           │   Renders menus, dialogs, controls
│                          │   Web Audio API for sound playback
└─────────────────────────┘
```

- Framebuffer: one shared BGRA buffer. DirectDraw/D3D8 locks write into it, dirty frames go out as binary WebSocket messages, and the page presents them via `requestAnimationFrame`.
- JSON messages carry the window chrome (title, menus, dialogs, status bar, controls), which the page renders with the Win2K CSS theme.
- Input: the browser sends keyboard and mouse events as JSON, and the server dispatches them to the Win32 callbacks.
- Audio: the page plays `AUD`-prefixed binary WebSocket messages through the Web Audio API.
- Reconnection: the latest state (resolution, menu, title, dialogs, controls) is cached and replayed to new clients.
- Static assets: the build embeds the HTML, CSS, and JS. It gzips 9 text assets ahead of time (document, scripts, stylesheets, favicon; `og.png` stays identity) and gives all but the document content-digested URLs (`/win2k-<digest>.css`, `Cache-Control: public, max-age=31536000, immutable`; a wrong digest is a 404). Icons are inlined as `data:` URIs. The build rewrites the document and script to use the digested names, so their own digests cover the names they reference. Responses negotiate gzip via `Accept-Encoding` and send ETags specific to the representation, plus `Vary: Accept-Encoding`; the document is always revalidated. `src/gui/web_asset_paths.zig` lists the assets, and [`WEB_UI_PROTOCOL.md`](WEB_UI_PROTOCOL.md) lists the routes and messages.

### 9. Signal handling and SEH (native)

On native Linux, Zine installs a `SIGSEGV`/`SIGFPE`/`SIGILL` handler that does the following:

1. SIGFPE recovery: it skips divide-by-zero instructions in game code and clears the result registers.
2. Bad function pointer recovery: when EIP (the instruction pointer) is in an invalid range, it walks the stack to find a plausible return address in app code and continues there.
3. NULL pointer AppCompat shims: it detects common NULL-pointer dereference patterns (`mov [eax], ...` where EAX=0) and skips the instruction, matching Windows behavior for some buggy games.
4. SEH dispatch: it reads the exception chain from `FS:0`, builds `EXCEPTION_RECORD` and `CONTEXT` structs, and walks the handler chain. The `ExceptionContinueExecution` and `ExceptionContinueSearch` dispositions are supported.

`SetUnhandledExceptionFilter` records the guest's handler pointer but nothing invokes it: an exception that escapes the chain prints `Unhandled exception, terminating.` and exits.

### 10. Auxiliary modules

| Module | Path | Purpose |
|--------|------|---------|
| **runner.zig** | [`src/runner.zig`](../src/runner.zig) | Shared PE loading and execution pipeline used by both native and WASM entry points. Handles stub registration, search path setup, import resolution, basic block scanning, and the JIT execution loop. |
| **runtime.zig** | [`src/runtime.zig`](../src/runtime.zig) | Process-global singletons (`std.Io`, allocator, environment, main-exe dir) for code that cannot take parameters: Win32 stubs called from guest code, signal handlers, and thunks. Guest time also goes through it: `installVirtualClock` swaps the wall and monotonic readings for a fixed cursor (`ZINE_VIRTUAL_CLOCK_NS`), `pauseOrAdvance` charges a guest wait or a host-waiting poll to that cursor instead of blocking the host, and `hostMonoNanoTimestamp` keeps emulator instrumentation on the real clock. |
| **bat.zig** | [`src/bat.zig`](../src/bat.zig) | Parses `.bat`/`.cmd` launcher scripts, expands `%VARIABLE%` references, and extracts the final command to execute. |
| **log.zig** | [`src/log.zig`](../src/log.zig) | Structured diagnostic logging with colored level prefixes (`[FATAL]`, `[ERROR]`, `[WARN]`, `[INFO]`, `[TRACE]`). Auto-detects TTY for color; respects `NO_COLOR` env var. Redacts the host home directory (`HOME`/`USERPROFILE`) from every record, and `redactEnvValue` withholds the value of the identity variables (`USER`, `USERNAME`, `LOGNAME`, `EMAIL`) from environment traces. |
| **config.zig** | [`src/config.zig`](../src/config.zig) | Runtime configuration read from `ZINE_*` environment variables at startup. Validates each value before use and exits with status 2 on a rejected one. Owns the web UI bind address (`ZINE_WEB_HOST`, `ZINE_WEB_PORT`), the URL printed at startup, the CSP `connect-src` origin, and the WebSocket origin allowlist. Also parses the guest clock settings (`ZINE_VIRTUAL_CLOCK_NS`, `ZINE_CLOCK_STEP_NS`) that `main` hands to `runtime.installConfiguredClock`, the instrumentation toggles (`ZINE_TRACE`, `ZINE_TRACE_INSN`, `ZINE_PROFILE`), the guest randomness seed (`ZINE_SEED`), and the guest working directory (`ZINE_CWD`). A `ZINE_*` name that matches none of these is reported at startup instead of ignored. |
| **trace.zig** | [`src/trace.zig`](../src/trace.zig) | Conditional debug printing. Activated by `--trace`, `--trace-api`, `--trace-insn` flags or `ZINE_TRACE`/`ZINE_TRACE_INSN` environment variables. |
| **profiler.zig** | [`src/profiler.zig`](../src/profiler.zig) | Lightweight profiling: EIP heat map (per-4KB page), opcode frequency table, and stub call counters. Activated by `--profile` flag or `ZINE_PROFILE` environment variable. |
| **path_utils.zig** | [`src/path_utils.zig`](../src/path_utils.zig) | Converts between POSIX and Win32 paths (`drive_c/... ↔ C:\...`). |
| **platform.zig** | [`src/platform.zig`](../src/platform.zig) | Native and WASM backends for memory, threading, and process services. `guest_process_id` is the fixed id `GetCurrentProcessId` reports on every backend, so guest output does not carry the host's pid. |

## Memory layout (native x86)

```
0x00000000 ┌──────────────────────┐
           │ Mapped NULL page     │ ← AppCompat: allows controlled NULL derefs
0x00001000 ├──────────────────────┤
           │                      │
0x00400000 ├──────────────────────┤
           │ Guest PE image       │ ← PE loaded at its preferred ImageBase
           │ (.text, .data, etc.) │
           │ Import Address Table │ ← Patched with host stub addresses
0x00700000 ├──────────────────────┤
           │                      │
0x70000000 ├──────────────────────┤
           │ Zine host binary     │ ← Placed high to avoid collision with guest PEs
           │                      │
           └──────────────────────┘
```

On WASM, the interpreter operates on a single combined buffer allocated at startup:

```
preferred_base
     │
     ▼
     ┌──────────────────────┐
     │ PE image (SizeOfImage)│ ← Copied from the loaded PE; sections fully preserved
     │ .text, .data, .rdata │
     │ Import Address Table │ ← Patched with thunk addresses (not host pointers)
     ├──────────────────────┤
     │ Stack (SizeOfStackReserve, 64 KB–16 MB) │ ← ESP starts near the top of this region
     ├──────────────────────┤
     │ Thunks (24 KB)       │ ← INT 0xFE stubs (CD FE + 4-byte ID), filled with 0xCC
     ├──────────────────────┤
     │ Heap (128-512 MB)   │ ← Guest heap for VirtualAlloc, HeapAlloc, malloc, etc.
     └──────────────────────┘
```

`GuestMemory.base_addr` is the PE's preferred `ImageBase` from the Optional Header, so all absolute addresses in guest x86 code resolve correctly.

## Data flow: startup sequence

```mermaid
sequenceDiagram
    participant CLI as CLI Args
    participant Main as main.zig
    participant Env as Environment
    participant Reg as Registry
    participant Mod as Module
    participant Loader as loader.zig
    participant Stubs as Win32 Stubs
    participant TEB as win32/teb.zig
    participant EP as Entry Point

    CLI->>Main: Parse arguments
    Main->>Env: Environment.init()
    Main->>Stubs: Register 37 embedded stub modules (38 on WASM, 0 with -Dexternal-stubs)
    Main->>Reg: Add search paths (cwd, exe dir)
    Main->>Reg: loadModule(target.exe)
    Reg->>Mod: Module.load() — parse PE, mmap, relocate
    Mod-->>Reg: Module*
    loop Until all imports resolved
        Main->>Loader: resolveImports() for each module
        Loader->>Env: resolveExport(dll, func)
        Env-->>Loader: BuiltinExport or PE export
        Loader->>Mod: Patch IAT entry
    end
    Main->>TEB: initTEB() — allocate TEB/PEB, set stack bounds
    Main->>TEB: setupFS() — configure FS segment register
    Main->>EP: Jump to entry point (native) or run interpreter (WASM)
```

## Testing

The `test` build step runs the unit tests embedded in the interpreter, loader, JIT, and Win32 stub modules:

```bash
zig build test
```

`src/test_root.zig` has the authoritative list of tested modules. They include `x86/{compat_abi,compat_thunks,flags,memory,fpu,host_math,cpu,decoder,decode_cache,exception,execute,sse,thunks}.zig`, `jit/{compiler,host}.zig`, `loader/{json_utils,menu_parser,module,registry,loader,env}.zig`, `fuzz/{replay,seed}.zig`, `profiler.zig`, `clispec.zig`, `config.zig`, `runtime.zig`, `log.zig`, `path_utils.zig`, `text_utils.zig`, `nfd.zig`, `bat.zig`, `pe.zig`, `runner.zig`, `ansi.zig`, `unicase.zig`, `gui/web_ui.zig`, and many `win32/` modules.

## Directory structure

```
zine/
├── build.zig               # Build configuration (x86, x86_64, aarch64, wasm32, wasm64)
├── build.zig.zon            # Zig package manifest
├── docs/                    # Documentation & interactive GitHub Pages site
│   ├── index.html           # Website: a Win2K desktop with the demo and API explorer (docs/site/)
│   ├── API_COVERAGE.md      # Win32 DLL export summary (per-DLL tables in docs/dlls/)
│   ├── ARCHITECTURE.md      # This file (SVG diagrams in docs/diagrams/)
│   ├── README.md            # Index of the docs directory
│   ├── USER_GUIDE.md        # Build options, diagnostics, virtual clock, fuzzing
│   ├── CLI_STATUS.md        # CLI functionality status
│   ├── cross-boundary-data-design.md # Cross-boundary data handling architecture
│   ├── DX_VTABLES.md        # DirectX COM vtable layouts
│   ├── FLTK_PLAN.md         # FLTK native GUI plan
│   ├── JIT.md               # JIT compiler architecture
│   ├── MEMORY_LAYOUT.md     # Combined-buffer GuestMemory layout (WASI & macOS)
│   ├── STATUS.md            # Current implementation & verification status
│   ├── THREAT_MODEL.md      # Attack surface, trust boundaries, risks
│   ├── TODO.md              # Remaining work / task tracking
│   ├── WASM_PLAN.md         # WASM porting plan
│   ├── WEBGPU_TRANSLATION.md # DirectDraw/D3D -> WebGPU translation guide
│   ├── WEB_UI_PROTOCOL.md   # Web UI HTTP routes and WebSocket messages
│   └── X86_64_NATIVE_EXECUTION.md # x86_64 native execution notes
├── drive_c/                 # Virtual C: drive for guest apps (local, gitignored)
├── src/
│   ├── main.zig             # Native entry point
│   ├── wasm_main.zig        # WASM entry point
│   ├── host_main.zig        # zine-host entry point (wasmer wrapper with JIT)
│   ├── test_root.zig        # Unified test root (imports all tested modules)
│   ├── fuzz_main.zig        # Fuzz target entry point (zig build fuzz), mutation stream seeded by ZINE_FUZZ_SEED
│   ├── win32_dll_api.zig    # Public API surface for standalone DLL builds
│   ├── runner.zig           # Shared PE loading and execution pipeline
│   ├── pe.zig               # PE format structures and parser
│   ├── pe_resources.zig     # PE resource directory structures
│   ├── bat.zig              # .bat/.cmd file parser
│   ├── trace.zig            # Conditional tracing output
│   ├── log.zig              # Structured diagnostic logging with colored prefixes
│   ├── config.zig           # ZINE_* runtime configuration and validation
│   ├── path_utils.zig       # POSIX ↔ Win32 path conversion
│   ├── text_utils.zig       # Shared text encoding and UTF helpers
│   ├── ansi.zig             # CP1252 (ANSI code page) conversion and UTF-8 truncation
│   ├── unicase.zig          # Case mapping tables, locale-sensitive where the language differs
│   ├── nfd.zig              # Canonical decomposition for case-insensitive name comparison
│   ├── clispec.zig          # CLI Spec document (`zine schema`) and -o/--output handling
│   ├── update.zig           # `zine update`: release lookup, checksum, tar member, atomic replace
│   ├── platform.zig         # Platform abstraction (re-export)
│   ├── runtime.zig          # Process-global Io/allocator/env + exe dir
│   ├── profiler.zig         # Profiling (EIP heat map, opcodes, stubs)
│   ├── version.zig          # Single source of truth for version string
│   ├── teb_layout.zig       # Dependency-free TEB/PEB/TIB layouts and TEB globals
│   ├── json_escape.zig      # JSON string escaping shared by gui/win32/loader (src-level leaf below renderer)
│   ├── calling_convention.zig # WINAPI alias + recorded-convention derivation (loader/x86/win32 leaf)
│   ├── platform/
│   │   ├── native.zig       # Linux-specific implementation
│   │   ├── macos.zig        # macOS (aarch64/x86_64) implementation
│   │   ├── wasm.zig         # WASM/WASI implementation
│   │   ├── signal_context.zig # Host REG indices and glibc-compatible ucontext_t types
│   │   ├── seh_state.zig    # SEH handoff leaf shared by signal handler, interpreter, stubs
│   │   ├── interpreter_handoff.zig # Interpreter<->stub handoff leaf (special-stub addrs, filter runner, thread releases)
│   │   └── compat_handoff.zig # Compat-pool range + signal dispatcher handoff leaf (signal handler never imports x86/compat_thunks)
│   ├── x86/
│   │   ├── block_cache.zig  # Tier 1 portable basic-block threaded bytecode engine (+ block_cache/)
│   │   ├── native_jit.zig   # Tier 2 W^X native x86_64 Linux/macOS dynamic binary translator (+ native_jit/)
│   │   ├── aarch64_jit.zig  # Tier 2 W^X native aarch64 Linux/macOS dynamic binary translator (+ aarch64_jit/)
│   │   ├── cpu.zig          # CPU state struct
│   │   ├── compat_abi.zig   # 32-bit pointer-slot adapters for 64-bit hosts
│   │   ├── compat_thunks.zig # x86_64 compat mode thunk pool & signal dispatcher
│   │   ├── decode_cache.zig # Instruction decode cache (1024-entry, hash-indexed)
│   │   ├── decoder.zig      # Instruction decoder (compact Instruction struct)
│   │   ├── exception.zig    # Interpreter exceptions on the guest's SEH chain
│   │   ├── execute.zig      # Interpreter main loop (with branch fusion)
│   │   ├── flags.zig        # Lazy EFLAGS
│   │   ├── fpu.zig          # x87 FPU
│   │   ├── host_math.zig    # Math functions of the x86 host, in place of compiler_rt's
│   │   ├── memory.zig       # Guest memory abstraction
│   │   ├── sse.zig          # SSE/SSE2/MMX instruction execution
│   │   └── thunks.zig       # INT 0xFE thunk dispatch
│   ├── loader/
│   │   ├── env.zig          # Environment (stubs + registry)
│   │   ├── loader.zig       # Import resolution (LoadLibraryA drives the DllMain call)
│   │   ├── module.zig       # PE loading, memory mapping & resource walks
│   │   ├── registry.zig     # Module name → Module* map
│   │   ├── json_utils.zig   # Shared JSON reader for the resource parsers
│   │   ├── dialog_parser.zig # PE dialog resource parser
│   │   ├── icon_parser.zig  # PE icon resource parser
│   │   └── menu_parser.zig  # PE menu resource parser
│   ├── jit/
│   │   ├── compiler.zig     # x86-to-WASM JIT compiler
│   │   ├── translate.zig    # JIT translation helpers (operand load/store, effective address)
│   │   ├── emitter.zig      # WASM binary emitter
│   │   ├── host.zig         # JIT-host interface and CPU state transfer
│   │   ├── host_wasm.zig    # WASM-side JIT host imports
│   │   └── wasm.zig         # WASM constants and opcodes
│   ├── win32/               # Win32 API stub implementations (38 embedded modules, 37 standalone DLLs)
│   │   ├── shared.zig       # Shared utilities, allocators, generic N-arg stubs
│   │   ├── teb.zig          # TEB/PEB allocation and FS segment setup
│   │   ├── thread_limits.zig # MAX_GUEST_THREADS leaf sizing TLS/last-error tables + thread registry
│   │   ├── constants.zig    # Shared Win32 constant definitions
│   │   ├── civil_time.zig    # Gregorian/UTC calendar arithmetic
│   │   ├── host_io.zig      # I/O abstraction layer (native/WASM)
│   │   ├── posix_fs.zig     # POSIX fs primitives + Win32 path translation (shared by kernel32/msvcrt/rcdll via host_io)
│   │   ├── ordinals.zig     # Ordinal-to-name mapping
│   │   ├── kernel32.zig, kernel32/   # Process, memory, file I/O, sync, time (+ state.zig globals leaf)
│   │   ├── msvcrt.zig, msvcrt/       # C runtime (io, math, mem, string, process)
│   │   ├── user32.zig, user32/       # Window mgmt, messaging, dialogs, input, menus, the system controls (edit, hotkey, rows, scroll, spin, toolbar, owner_draw)
│   │   ├── gdi32.zig, gdi32/         # Graphics Device Interface (dc, object, drawing, font)
│   │   ├── msimg32.zig               # AlphaBlend, TransparentBlt, GradientFill of gdi32
│   │   ├── ntdll.zig, ntdll/         # NT system information queries
│   │   ├── advapi32.zig, advapi32/   # Registry, security, services
│   │   ├── comdlg32.zig, comdlg32/  # Common dialogs (+ file_browser.zig, the folders behind the FLTK file dialog)
│   │   ├── ddraw.zig                 # DirectDraw COM vtable emulation
│   │   ├── dsound.zig                 # DirectSound COM vtable stubs
│   │   ├── d3d8.zig                   # Direct3D 8 COM vtable stubs
│   │   ├── d3d7/d3d7.zig, d3d7/rasterizer.zig, d3d7/state.zig # Direct3D 3/7 interfaces (via ddraw) + software rasterizer
│   │   ├── display_surface.zig          # Primary surface + display mode shared by ddraw and d3d7
│   │   ├── dinput.zig               # DirectInput COM vtable stubs
│   │   ├── dinput8.zig               # DirectInput8 stubs
│   │   ├── shell32.zig, shell32/     # Shell API stubs, system image list (icons.zig, icons.bin)
│   │   ├── comctl32.zig, comctl32/   # Common controls stubs
│   │   ├── ole32.zig, ole32/         # OLE/COM stubs
│   │   ├── oleaut32.zig              # OLE Automation stubs
│   │   ├── mss32.zig, mss32/         # Miles Sound System stubs
│   │   ├── winmm.zig, winmm/         # Windows Multimedia stubs
│   │   ├── ws2_32.zig, ws2_32/       # Winsock 2 stubs
│   │   ├── wsock32.zig               # Winsock 1 stubs
│   │   ├── rpcrt4.zig                # RPC runtime (UUID generation)
│   │   ├── imagehlp.zig              # Symbol demangling
│   │   ├── mfc42.zig                 # MFC ordinal stubs
│   │   ├── mspdb60.zig               # MRE/PDB stubs (WASM only)
│   │   ├── rcdll.zig                 # Resource compiler stubs (STRINGTABLE + DIALOG)
│   │   ├── imm32.zig, version.zig, winspool.zig, setupapi.zig
│   │   ├── shlwapi.zig, mpr.zig
│   │   ├── msvcp60.zig, msvcp60/     # C++ runtime (string, strstream)
│   │   └── nddeapi.zig, cards.zig, icmp.zig, vdmdbg.zig, mag_hook.zig
│   ├── gui/
│   │   ├── renderer.zig     # Rendering API surface & state cache
│   │   ├── desktop_icons.zig # Desktop directory listing (icon bytes via pe_icon.zig)
│   │   ├── pe_icon.zig      # Raw-bytes PE icon extraction for the desktop (fuzzable)
│   │   ├── web_ui.zig       # WebSocket server & HTTP file serving
│   │   ├── web_asset_paths.zig # The embedded-and-precompressed asset list
│   │   ├── fltk_ui.zig      # FLTK native GUI backend
│   │   ├── fltk_bridge.h/.cpp # C/C++ bridge to FLTK 1.4 widgets
│   │   ├── font_sheet.zig   # Glyphs of host fonts, for GDI text
│   │   ├── app.js           # Frontend JavaScript
│   │   ├── index.html       # Frontend HTML
│   │   ├── win2k.css        # Windows 2000 theme CSS
│   │   ├── menu.json        # Guest menu data
│   │   ├── van.min.js       # Vendored JS runtime, SHA-256 pinned in build.zig
│   │   ├── van.LICENSE      # VanJS license, shipped alongside the vendored copy
│   │   └── assets/          # SVGs used by the frontend
│   ├── fuzz/                 # Fuzz harnesses for untrusted-input parsers (31 targets in src/fuzz_main.zig)
│   │   ├── pe.zig, resource.zig, export.zig, imports.zig, menu.zig, dialog.zig, icon.zig, loadstring.zig, bat.zig, rc.zig, decode.zig, jit.zig, jit_compile.zig, pe_icon.zig, printf_fmt.zig, wide_printf.zig, path.zig, reloc.zig, web_ws.zig, text_conv.zig, codepage.zig, config_origin.zig, ini.zig, json_escape.zig, datetime.zig, demangle.zig, web_path.zig, ini_write.zig, registry_lookup.zig
│   │   └── mutation.zig, replay.zig, seed.zig, pool.zig
│   └── dll/                 # Standalone DLL build sources (zig build -Ddll=all)
│       ├── msvcrt_dll.zig, kernel32_dll.zig, user32_dll.zig, ...
│       └── dll_common.zig   # Shared DLL build utilities
├── tests/                   # Test data (PE files, scripts)
└── tools/                   # MSVC compiler test toolchain (local, gitignored)
```

## Glossary

| Term | Meaning |
|------|---------|
| **cdecl / stdcall / thiscall** | x86 calling conventions: caller cleans stack (`cdecl`), callee cleans stack (`stdcall`, Win32 default), or `this` passed in `ECX` (`thiscall`, MSVC C++ members). |
| **FS / TEB / PEB / TIB** | `FS:` segment points to the Thread Environment Block (`TEB`), starting with `NT_TIB` (SEH chain, stack bounds) and linking the Process Environment Block (`PEB`). |
| **GDT / LDT** | x86 hardware descriptor tables; Linux x86 sets the guest's `FS` via `set_thread_area` (GDT) and Linux x86_64 via `modify_ldt` (LDT); there `arch_prctl` or `wrfsbase` only restores the host's FS base. |
| **IAT** | Import Address Table inside a PE image, patched by the loader to point to Win32 stubs or `INT 0xFE` thunk slots. |
| **ModR/M / SIB** | x86 instruction encoding bytes specifying register/memory operands and scaled-index-base addressing. |
| **PE / COFF / RVA** | Windows Portable Executable format built on COFF; RVAs are offsets relative to `ImageBase`. |
| **SEH** | Structured Exception Handling; per-thread handler chain rooted at `FS:[0]`. |
| **WASI** | WebAssembly System Interface used by `wasm32` and `wasm64` builds. |

## References

### PE format and Windows internals
- [Microsoft PE Format Specification](https://learn.microsoft.com/en-us/windows/win32/debug/pe-format): official PE/COFF reference
- [Microsoft Win32 API Reference](https://learn.microsoft.com/en-us/windows/win32/api/): documentation for all Win32 API functions
- [TEB / TIB Structure (Wikipedia)](https://en.wikipedia.org/wiki/Win32_Thread_Information_Block): layout of the Thread Environment Block
- [Structured Exception Handling (SEH)](https://learn.microsoft.com/en-us/cpp/cpp/structured-exception-handling-c-cpp): how Windows exception handling works
- [Matt Pietrek, Inside Windows (MSDN Magazine)](https://bytepointer.com/resources/pietrek_in_depth_windows_pe.htm): an older, detailed article on PE internals

### x86 architecture
- [Intel 64 and IA-32 Software Developer Manuals](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html): authoritative x86/x86_64 instruction set reference
- [x86 Instruction Set Reference (Félix Cloutier)](https://www.felixcloutier.com/x86/): searchable HTML version of the Intel manuals
- [x86 Opcode and Instruction Reference](http://ref.x86asm.net/): compact opcode tables

### WebAssembly
- [WebAssembly Specification](https://webassembly.github.io/spec/): the official WASM spec
- [WASI Documentation](https://wasi.dev/): WebAssembly System Interface
- [Wasmtime Runtime](https://wasmtime.dev/): the WASI runtime used for Zine's WASM target

### Zig language
- [Zig Language Reference](https://ziglang.org/documentation/master/): official Zig documentation
- [Zig Standard Library](https://ziglang.org/documentation/master/std/): std library API reference
