# Executing Windows applications natively from a 64-bit Zine process

> Status: Part 1 (32-bit PEs on x86_64) is implemented and green via signal-based
> `INT 0xFE` dispatch, checked 2026-09-27. The 158/0 `--native64` count is the dated
> 2026-08-08 baseline in [`STATUS.md`](STATUS.md), not a run from that date. The
> earlier sections keep the original problem analysis for reference; items they call
> "Missing" are done unless the checklist says otherwise. Part 2 (64-bit PEs) remains
> unimplemented.

Zine targets 32-bit Windows executables. On its `x86_64` build, native PE execution has
two cases:
1. Running a 32-bit Windows executable natively.
2. Running a 64-bit Windows executable natively.

This document covers the architecture, requirements, and missing pieces of both.

## Part 1: executing 32-bit x86 applications on x86_64 Zine

32-bit PE code crashes when it runs in the 64-bit submode of long mode, because the CPU
fetches and decodes it under 64-bit rules.

### The problem: CS segment and mode switch

An x86_64 CPU executes 32-bit x86 instructions natively in its compatibility mode. That
mode is active while the code segment (CS) has its `L` (Long) bit at `0` and its `D`
(Default operation size) bit at `1`. On Linux, the standard 32-bit user-space code
segment is `0x23` (Index 4, RPL 3), and the 64-bit code segment is `0x33` (Index 6,
RPL 3).

On an `x86` build, `src/main.zig` does:
```zig
const entry_point = @as(EntryPointFn, @ptrFromInt(ep));
entry_point(); // 64-bit call
```
On an `x86_64` build this fails because `CS` remains `0x33`. The x86_64 branch
now calls `compat_thunks.enterCompatMode` instead, which switches `CS` to `0x23`
before jumping to the PE's entry point, and back to `0x33` when the guest calls one of
Zine's Win32 API stubs (see [Implementation status](#implementation-status) below).

## What is missing in the Zine codebase

### 1. 32-bit addressable memory (`mmap`)

All guest allocations (the PE image, its heap, its stack) must reside in the lower 4GB of
the address space so that 32-bit pointers can reference them.
- Current state: `mmap` uses `MAP_FIXED_NOREPLACE` to try the PE's preferred address (e.g., `0x00400000`), which often succeeds. On x86_64 Linux it also sets `MAP_32BIT` for every non-fixed allocation, so anonymous guest maps land in the low 4GB. Fixed-address mappings skip the flag because the address is already known.
- Missing: nothing for the low-4GB requirement itself. The remaining work is an audit of call sites that still assume 32-bit host pointers.

### 2. A 32-bit compatible stack

Linux allocates the stack of the native 64-bit Zine host in high memory (e.g.,
`0x7FFFFFF...`), where a 32-bit program's `ESP` cannot point.
- Current state: `main.zig` maps a 16MB guest stack at `0x05000000` with `MAP_FIXED` and pushes an exit stub as the return address before entering 32-bit mode. `platform/native.zig` lowers `MAP_FIXED` to `MAP_FIXED_NOREPLACE`, with a non-fixed fallback that keeps `MAP_32BIT`.
- Missing: nothing. See [Bootstrapping and mode transition](#bootstrapping-and-mode-transition) below.

### 3. The 64-to-32 context switch trampoline

A plain `call` to the entry point does not work. Loading the 32-bit `CS` register takes a
far jump, a far return (`lret`), or `iretq`.
- Missing: nothing. `compat_thunks.enterCompatMode` builds this frame and executes `iretq`; the sequence below shows its conceptual form.

```asm
// Conceptual 64 -> 32 transition
pushq $0x2B         // 32-bit SS
pushq %rcx          // Guest 32-bit ESP
pushq $0x202        // RFLAGS (interrupts enabled)
pushq $0x23         // 32-bit CS
pushq %rax          // Guest 32-bit EIP (entry point)
iretq               // Pops the above, switches to 32-bit mode
```

### 4. The 32-to-64 thunk mechanism (Win32 API stubs)

A 32-bit application that calls a Win32 API (e.g., `kernel32.dll!GetVersion`) cannot
directly call a 64-bit Zine stub function pointer.
- Current state: on the native `x86` build, the IAT is patched with direct pointers to the Zine `.winapi` host functions. On `wasm32`, the software interpreter traps `INT 0xFE` thunks.
- Missing: nothing. The steps below are the original sketch. What shipped is the variant of step 2 that uses `INT 0xFE` and a signal handler, described under [Implementation status](#implementation-status).
  1. Patch the IAT with pointers to trampolines placed in low memory.
  2. The trampoline executes a transition instruction to get back to 64-bit mode (e.g., a far call to `0x33:ThunkHandler_64`, or a software interrupt mapped via a custom signal handler, or `syscall`).
  3. A 64-bit marshalling function reads the 32-bit arguments from the 32-bit guest stack.
  4. The 64-bit Zine Zig function is called.
  5. The return value is placed in `EAX`, and execution switches back to 32-bit mode and resumes.

### 5. FS segment setup (TEB)

- Current state: `platform.setupFS` on x86_64 writes an LDT entry for the TEB with `modify_ldt`, one per thread, and guest code runs with that selector in `FS`. `arch_prctl(ARCH_SET_FS)` or `wrfsbase` restores the host's own FS base when control returns to 64-bit code.
- Missing: nothing. The TEB memory must be allocated in the lower 4GB, and it is.

### 6. Signal handling (SIGSEGV/SIGFPE)

- Current state: `sigsegvHandler` sees 64-bit registers on an x86_64 build. It detects `CD FE` at the faulting IP and dispatches to `compat_thunks`. A `CS == 0x23` fault that is not a thunk falls through to SEH dispatch, for which the handler fills the integer, `Eip`, `Esp`, and `EFlags` fields of `teb.CONTEXT` from the 64-bit `ucontext_t`.
- Missing: the segment, floating-point, and debug fields of `teb.CONTEXT`, which stay zero.

## Implementation status

### Phase 5: signal-based INT 0xFE dispatch (implemented)

`INT 0xFE + thunk_id` dispatch replaced the original `lcall`/`lret` sketch. It
reuses the thunk model of the WASM build and interpreter and needs no GDT changes:
1. On x86_64, `INT 0xFE` in compat mode (`CS=0x23`) raises SIGSEGV.
2. The signal handler detects `CD FE`, reads the 4-byte thunk ID, and calls `compat_thunks.dispatchFromSignal()`.
3. The dispatcher reads the 32-bit arguments from the guest stack (`RSP` in the ucontext), calls the 64-bit Zig stub, writes `RAX`, adjusts `RSP` (stdcall), and advances `RIP` to resume compat mode (~2-5 µs per call).

Key files:

| File | Change |
|------|--------|
| `src/x86/compat_thunks.zig` | New: 256KB thunk pool (MAP_32BIT), signal dispatcher, iretq entry trampoline |
| `src/platform/native.zig` | INT 0xFE detection at top of SIGSEGV handler |
| `src/loader/loader.zig` | `importAddress` x86_64 branch allocates INT 0xFE stubs in compat pool |
| `src/x86/thunks.zig` | `ThunkEntry.native_addr` widened to `usize`, added `getEntry()` |
| `src/main.zig` | Initializes compat pool, allocates a 16MB guest stack, uses `iretq` to enter PE |
| `src/win32/teb.zig` | TEB allocated via `platform.mmap` (MAP_32BIT) on x86_64 |

### Checklist

#### Memory management below 4GB

- [x] `platform.mmap` uses `MAP_32BIT` on x86_64, so every non-fixed guest mmap lands in the low 4GB (`src/platform/native.zig`, `flags.@"32BIT"` assignment; fixed mappings skip the flag)
- [x] `teb.zig` allocates the TEB via `platform.mmap` on x86_64 (ensures < 4GB)
- [x] The PEB and ProcessParameters are allocated via `win32/shared.zig:raw_alloc` (uses platform.mmap)

#### Thunking and stubs

- [x] `compat_thunks.zig` has a 256KB executable pool in the low 4GB for `INT 0xFE` stubs
- [x] `allocThunk(thunk_id)` writes `CD FE + u32` and returns the 32-bit address for the IAT
- [x] `allocData(src, size)` copies data exports into the pool for 32-bit guest access
- [x] The x86_64 branch of `loader.zig:importAddress` registers native thunks and allocates compat stubs
- [x] In `thunks.zig`, `ThunkEntry.native_addr` is widened to `usize` and `registerNativeThunk` takes `usize`

#### Bootstrapping and mode transition

- [x] The 16MB guest stack is allocated via `platform.mmap` (MAP_FIXED at `0x05000000`)
- [x] The exit stub is pushed on the guest stack as the return address
- [x] The `iretq` trampoline switches to CS=0x23, SS=0x2B to enter 32-bit compat mode
- [x] In `main.zig`, the entry point and `_InvokeCompilerPass@12` both use compat mode on x86_64

#### Signal handling

- [x] `sigsegvHandler` detects `CD FE` at the faulting IP and dispatches to `compat_thunks`
- [x] `dispatchFromSignal` reads the 32-bit guest stack, calls the 64-bit stub, and writes EAX/ESP/EIP in the ucontext
- [x] A CS=0x23 check for non-thunk faults lets compat-mode guest faults fall through to SEH dispatch instead of exiting
- [ ] Full 32-bit CONTEXT extraction from the 64-bit ucontext is future work

## Part 2: executing 64-bit x86_64 applications on x86_64 Zine

Running 64-bit Windows applications natively on a 64-bit Linux host needs no switch between
32-bit and 64-bit mode, but it raises other significant problems:

### 1. 64-bit PE parsing and definition

- Current state: `pe.zig` only defines `IMAGE_NT_HEADERS32` and 32-bit specific structures.
- Missing: `IMAGE_NT_HEADERS64` and support for the `PE32+` format (Magic = `0x20B`). `IMAGE_OPTIONAL_HEADER64` has a slightly different field layout, particularly for 64-bit pointers (e.g., `ImageBase` is `u64`).

### 2. Calling convention mismatches

The most significant hurdle is the difference between the Windows x64 calling convention
and the System V AMD64 ABI, which Linux and Zig use natively.
- Windows x64: arguments in `RCX`, `RDX`, `R8`, `R9`. Float arguments in `XMM0-XMM3`. Caller-allocated 32-byte shadow space on the stack. Registers `RBX`, `RBP`, `RDI`, `RSI`, `R12-R15` are non-volatile (callee-saved).
- System V: arguments in `RDI`, `RSI`, `RDX`, `RCX`, `R8`, `R9`. No default shadow space. Registers `RBX`, `RBP`, `R12-R15` are non-volatile.
- Missing: Zine's stubs already declare `callconv(w32cc.WINAPI)`, which `src/calling_convention.zig` maps to `.winapi` (= Win64) on x86_64, so the convention itself is handled. The remaining work is to audit the function-pointer typedefs in `loader/env.zig` and every stub for hardcoded 32-bit types, and to ensure that Zig allocates the 32-byte shadow space when a Win64 stub calls back into native code (callbacks in the GUI and event loops).

### 3. SEH exception handling (64-bit)

- Current state: `sigsegvHandler`/`teb.zig` only support 32-bit SEH through the `FS:0` list.
- Missing: 64-bit table-based SEH via `IMAGE_DIRECTORY_ENTRY_EXCEPTION` (`.pdata`) and unwind codes (`.rdata`), which requires a full stack unwinder.

### 4. PEB and TEB structures

- Current state: `teb.zig` defines the 32-bit `TEB`/`PEB` accessed via `FS`.
- Missing: the 64-bit `TEB64`/`PEB64` accessed via `GS` (`GS:0x60` for PEB) using `arch_prctl(ARCH_SET_GS)`.

### 5. Memory allocation

- Current state: the loader implicitly assumes 32-bit space limits.
- Missing: an audit of hardcoded 32-bit assumptions (stack limits, image bases, allocations) for 64-bit addresses.

## Implementation plan and checklist for 64-bit applications

### Phase 1: PE32+ parsing and loading
- [ ] Define `IMAGE_NT_HEADERS64`, `IMAGE_OPTIONAL_HEADER64`, and 64-bit relocation types in `src/pe.zig`.
- [ ] Refactor `loader/module.zig` to detect `PE32` or `PE32+` from the Magic value (`0x10B` or `0x20B`) and parse the matching optional header.
- [ ] Implement 64-bit Import Address Table (IAT) patching. 64-bit thunk entries are 8 bytes (`IMAGE_THUNK_DATA64`).
- [ ] Ensure image loading correctly applies 64-bit base relocations if the preferred base is unavailable.

### Phase 2: calling convention and API stubs
- [x] `src/calling_convention.zig` already defines `WINAPI` as `.winapi`, which is Win64 on x86_64.
- [ ] Audit `loader/env.zig` to ensure function pointers for unresolved stubs match the `.Win64` calling convention.
- [ ] Review all 37 Win32 stub modules (36 standalone DLL sources in `build.zig` under `src/dll/`, plus `mpr`, which has no standalone DLL) to ensure no hardcoded 32-bit types are used where pointers or handle-sized integers should scale to 64-bit.
- [ ] Ensure Zig correctly allocates 32-byte shadow space when Zine's `.Win64` functions call back into native Windows code (e.g., callbacks in GUI/Event loops).

### Phase 3: TEB, PEB, and GS segment
- [ ] Define `TEB64` and `PEB64` structures (with 64-bit pointers and correct padding) in `src/win32/teb.zig`.
- [ ] Update `platform/native.zig` to implement `setupGS()` using `arch_prctl(ARCH_SET_GS)`.
- [ ] Modify the Zine bootstrapper to allocate and initialize the 64-bit PEB/TEB and bind it to the `GS` register for 64-bit apps.

### Phase 4: table-based SEH exception handling
- [ ] Define `IMAGE_RUNTIME_FUNCTION_ENTRY` and UWOP (Unwind Operation) structures from the `.pdata` and `.rdata` specifications.
- [ ] Write a stack unwinder (`unwind64.zig`) that walks the 64-bit stack frame by frame and interprets UWOP codes (push nonvol, alloc stack, save xmm).
- [ ] Update `sigsegvHandler` to use the stack unwinder when a trap occurs in 64-bit guest code.
- [ ] Dispatch to Language Specific Handlers (LSH) by calling the exception routines specified in the `.pdata` table.

### Phase 5: testing and finalization
- [ ] Write a "Hello World" 64-bit Win32 console app using MSVC and verify execution.
- [ ] Write a simple 64-bit Win32 MessageBox app and verify Windows x64 register passing.
- [ ] Trigger an intentional exception/crash and verify that the `.pdata` unwinder successfully produces a stack trace.
