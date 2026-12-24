# Zine x86-to-WASM JIT Architecture

Status: partially implemented design and roadmap. Execution, block-cache, and local-layout status checked 2026-09-27; unchecked items remain planned.

The experimental JIT translates 32-bit x86 instructions into WebAssembly at
runtime. `src/jit` reuses the interpreter decoder (`src/x86/decoder.zig`) and
leaves the main interpreter loop unchanged.

## Architecture and Components

The pipeline has five components.

### 1. WebAssembly Definitions (`wasm.zig`)
Contains constants and enums defining the binary structure of WASM.
- **Section IDs**: Custom, Type, Import, Func, Table, Memory, Global, Export, Start, Element, Code, Data, DataCount
- **ValTypes**: `i32`, `i64`, `f32`, `f64`
- **Opcodes**: WASM bytecode instructions covering i32 arithmetic, comparisons, loads/stores (including 8/16-bit variants), control flow (`block`, `if`, `br_if`), and i32↔i64 conversions.
- **BlockType**: Enum for structured control flow block signatures (`void`, `i32`, etc.).

### 2. Bytecode Emitter (`emitter.zig`)
Provides binary serialization utilities required for generating a standard `.wasm` module.
- **`Buffer`**: A wrapper around `std.ArrayList(u8)` to accumulate bytecode reliably.
- **LEB128 Encoders**: Functions to encode unsigned (`appendUleb128`) and signed (`appendIleb128`) integers, which WebAssembly uses for most immediate values.
- **`WasmModule`**: Manages the construction of the final WASM binary by tracking distinct sections (Type, Import, Func, Export, Code) and writing them out with proper sizes. Every emitted module imports its memory from `"env"`, so the Import section is load-bearing, not optional.

### 3. Translation Helpers (`translate.zig`)
Factored-out primitives used by the compiler for instruction translation:
- **`emitEffectiveAddress`**: Computes x86 memory operand addresses using the compact Instruction struct's flat `mem_base`/`mem_index`/`mem_scale`/`mem_disp` fields (full SIB support: base + index×scale + displacement).
- **`emitLoadOperand` / `emitStoreOperand`**: Handles register, memory (with proper 8/16/32-bit load/store sizing), immediate, and relative operands. Uses the `OpKind` enum and `op0_reg`/`op1_reg` fields from the compact Instruction format.
- **`emitConditionCode`**: Emits Wasm code to evaluate any of the 16 x86 condition codes (JO/JNO/JB/JNB/JZ/JNZ/JBE/JA/JS/JNS/JP/JNP/JL/JGE/JLE/JG).
- **`emitUpdateZfSf` / `emitClearCfOf`**: Flag computation helpers.
- **`emitPush32` / `emitPop32` / `emitPush16` / `emitPop16`**: ESP manipulation + memory store/load for stack operations (the 16-bit pair adjusts ESP by 2).

### 4. JIT Compiler (`compiler.zig`)
The core orchestrator that bridges the x86 decoder and the WASM emitter.

- **Register Mapping**: Maps x86 general-purpose registers (EAX...EDI) to contiguous WebAssembly local variables (`i32`).
- **Translation Loop**: Decodes x86 instructions sequentially using `decoder.zig` (producing compact `Instruction` structs with flat `OpKind` operand encoding) and delegates them to the translation logic until it encounters an unsupported opcode or the block terminates. Uses `insn.has_modrm` and `insn.modrm_reg` for group instruction sub-opcode dispatch, and `insn.op0_kind`/`insn.op1_kind` for operand type dispatch.
- **Instruction Support**: Translates a subset of the interpreter's instructions, including data movement, ALU, multiply/divide, shifts/rotates, and flag manipulation. Unsupported instructions (including FPU, I/O, BCD, and segment-register operations) return `error.UnsupportedOpcode`, rejecting the block so the execution loop falls back to the interpreter. They are not compiled as no-ops (`src/jit/compiler.zig`, changed in commit `659f350`). `DIV` and `IDIV` handle the dividends compilers produce, whose upper half only extends the lower one; for others, and for every `#DE` case, the block saves EIP at the instruction and returns, so the interpreter executes it. A memory access the interpreter may refuse leaves the block the same way; see [Memory Access Checks](#memory-access-checks). `src/jit/lowering_test.zig` runs compiled blocks in an evaluator and compares them with results recorded on a CPU.

## Translation Concepts

### Register Management
WebAssembly executes on a stack machine, but standard blocks and functions declare local variables that can be loaded to / popped from the stack. The JIT uses these locals to store the x86 register state across an execution block.

| Local | Purpose |
|-------|-------------|
| 0–7 | EAX, ECX, EDX, EBX, ESP, EBP, ESI, EDI |
| 8 | CF (Carry Flag) |
| 9 | ZF (Zero Flag) |
| 10 | SF (Sign Flag) |
| 11 | OF (Overflow Flag) |
| 12 | Scratch register |
| 13 | DF (Direction Flag) |
| 14 | PF (Parity Flag) |
| 15 | mem_base (memory base address for guest loads/stores) |
| 16 | fs_base (FS segment base) |
| 17 | Scratch 2 (ALU operand A for CF/OF computation) |
| 18 | Scratch 3 (ALU operand B for CF/OF computation) |
| 19 | AF (Auxiliary Carry Flag, in bit 4; the other bits are undefined) |
| 20 | Guest address of the access being checked |
| 21 | EIP the block stopped at |

22 locals total (`LOCAL_COUNT` in `src/jit/translate.zig`, where the indices are declared).

### Control Flow
`JitCompiler.compile` stops before branches, calls, returns, loops, and interrupts. Its epilogue saves EIP at the first uncompiled instruction; `runWithJitHost` then lets the interpreter execute that instruction. Translation helpers for control flow exist, but the block compiler does not reach them (commit `2333007`, tested by `jit compiler stops at control flow` in `src/jit/compiler.zig`). `CMOVcc` remains inside compiled blocks and uses `if`/`end`. Cross-block trace linking remains planned.

### Memory Access Checks
The interpreter reads zero outside guest memory, drops writes there, and drops writes to image sections the PE header marks read-only (`GuestMemory` in `src/x86/memory.zig`). A compiled block tests each address before the access (`emitCheckAddress` in `src/jit/translate.zig`): one unsigned compare against the mapping, and for a write also the end of the image and the first four writable sections. An access that fails leaves the block with EIP at its instruction and nothing of that instruction done, or a `REP` string operation stopped between two elements, and the interpreter applies the rule above. The bounds are constants in the module, because the mapping and the sections do not change while a program runs.

## Caching

Avoiding re-translation of the same blocks of code is central to any dynamic recompiler.

### Interpreter Decode Cache (Implemented)
The interpreter uses a 1024-entry hash-indexed **instruction decode cache** (`decode_cache.zig`) that maps guest EIP addresses to previously decoded `Instruction` structs. Each entry is validated by the EIP tag, the fetch length, and every fetched byte (up to `MAX_CODE_BYTES`, 16), which provides self-modifying code detection — if code is modified, the comparison fails on the next lookup, causing a cache miss and re-decode from the modified bytes.

### JIT Block Caching Strategy (Partial)
1. **Instruction Pointer Mapping (implemented):** `compiler.zig` tracks attempted compilation in a fixed 4096-entry set (`JitCompiler.block_cache_keys`), which only the native validator reads, to compile each block once. `runWithJitHost` in `wasm_main.zig` maps guest EIP to a host block ID with `BlockIndex` (`compiler.zig`), a top-level 4096-entry direct-mapped struct that also stores the x86 bytes each block was compiled from. Both index by `eip & 4095` and check the full EIP tag; collisions replace the previous entry. `block_cache_keys` replaced `JitCompiler.block_cache` (an `AutoHashMap`) in commit `2181397`; `BlockIndex` arrived later, in `d8b09b7`.
2. **Cache Invalidation (implemented, byte-validated):** See [Handling Self-Modifying Code](#handling-self-modifying-code-smc).
3. **Trace Linking (planned):** Frequently executed blocks that jump to other known blocks could be linked without returning to the interpreter.

## Handling Self-Modifying Code (SMC)

Self-Modifying Code is historically the hardest problem for x86 recompilers (especially for games and legacy DRM which use it heavily). When guest code overwrites an instruction that has already been compiled to WebAssembly, the JIT must guarantee that the stale WASM block is never executed again.

Current state:

1. **Interpreter decode cache**: each entry is validated by its EIP tag, the fetch length, and every fetched byte, so a write to cached code causes a mismatch and a re-decode on the next fetch. This covers the interpreter path.
2. **JIT block index**: `BlockIndex` (`compiler.zig`) maps guest EIP to the host block ID and keeps the exact x86 bytes the block was compiled from (up to the 256-byte scan window). A hit requires those bytes to still be at the EIP, so code patched in place, or a region unmapped and remapped at the same address, misses and recompiles instead of executing the earlier translation.
3. **Coarse flush hook**: guest calls that make code executable again — `VirtualProtect` raising an EXECUTE protection tier and `FlushInstructionCache` — invoke `stub_common.smc_invalidate_cache` (registered as `flushJitCache` in `wasm_main.zig`), which clears the block index and the host's block table in one step. Byte validation makes this a fast path, not the correctness mechanism: a guest that writes to its own code without either call still recompiles on the next visit to that EIP. What remains unimplemented is avoiding the recompile: marking translated pages read-only and intercepting writes to re-translate in place.

Planned design (only the fine-grained parts remain unimplemented; the byte-validated index and the coarse whole-cache flush described above ship today):

1. **Marking Translated Pages:** When the JIT translates a block of memory, it marks the underlying guest memory page (usually 4KB) as "Translated" in the MMU (Memory Management Unit).
2. **Write Intercepts:** The MMU enforces soft "Read-Only" permissions on these Translated pages.
3. **Cache Eviction:** If a guest `MOV` or `STOSD` instruction attempts to write to a Translated page, the MMU intercepts the trap. The JIT looks up which cached WebAssembly blocks overlap with the modified bytes, invalidates those specific function references from the cache map, and allows the write to proceed.
4. **Re-Translation:** The next time `EIP` lands on the modified block, it will fall back to the interpreter or trigger a fresh JIT compilation of the mutated code.

## Optimizations (planned, none implemented)

While the initial goal is 1:1 behavioral translation, the following optimizations would bridge the performance gap. None of them exists in the compiler today:
- **Flag Elision:** x86 ALU operations aggressively update the status flags (Carry, Zero, Sign, Overflow). However, most CPU flags are completely ignored by the subsequent instructions. A basic dead-store elimination pass can avoid emitting WASM bytecode that computes flags if the next instruction overwrites them or never checks them.
- **Constant Folding & Propagation:** If the JIT observes `MOV EAX, 1` followed immediately by `ADD EAX, 2`, the translation can statically evaluate this and emit `MOV EAX, 3`.
- **Register Allocation Smoothing:** By looking ahead, sequences of operations pushing to memory and popping back to registers can be kept purely in WebAssembly locals until an absolute memory synchronization point is required.

## Implementation Phases

The JIT is being rolled out incrementally to ensure memory stability and testing isolation. Below is the detailed feature rollout roadmap.

### Phase 1: JIT Bones (Complete)
The initial phase establishes the WebAssembly output infrastructure.
- [x] Define WebAssembly constants (Types, Sections, Opcodes)
- [x] Create the WebAssembly serialization emitter (`Buffer`, `WasmModule` utilizing LEB128 encoding)
- [x] Implement the foundational compiler struct and hook it into the `zine` x86 decoder logic

### Phase 2: Linear Arithmetic (Complete)
The second phase establishes the capability to compute standalone x86 math flows.
- [x] Map generic x86 registers (`EAX`..`EDI`) to local WebAssembly `i32` variables to preserve state efficiently.
- [x] Implement memory-safe `MOV reg, imm` and `MOV reg, reg` bytecode generation.
- [x] Implement translation for baseline `ALU` block operations (`ADD`, `SUB`, `AND`, `OR`, `XOR`).

### Phase 3: Condition Codes & Flags (Complete)
x86 heavily relies on a central status register (EFLAGS). Unlike x86 instructions which natively update flags contextually, WebAssembly mathematics do not magically compute carry/overflow flags.
- [x] **Abstract Status Flag Representation**: CPU flags mapped to discrete `i32` WebAssembly locals (CF, ZF, SF, OF, DF, PF, AF — locals 8, 9, 10, 11, 13, 14, 19; local 12 is the scratch register).
- [x] **Synthetic Flag Calculation**: ZF, SF and PF computed inline after all ALU/shift/INC/DEC operations, AF after the arithmetic ones. CF/OF cleared for logic ops. Dedicated helpers for ADD carry and SUB borrow.
- [x] **Comparisons**: `CMP` and `TEST` translations emit flag updates without storing results.
- [x] **PUSHFD/POPFD**: Synthesize/decompose packed EFLAGS from/to individual flag locals.
- [x] **Flag manipulation**: CLC, STC, CLD, STD, CMC translated to direct local set/toggle.

### Phase 4: Control Flow (Partial)
The shipped execution boundary is described in [Control Flow](#control-flow); branch translation helpers are not evidence of compiled branch execution.
- [ ] **Conditionals**: Jcc execution in compiled blocks; currently handled by the interpreter.
- [x] **SETcc/CMOVcc**: All 16 conditions supported. CMOVcc uses Wasm `if`/`end` blocks.
- [ ] **LOOP/LOOPcc/JECXZ**: Execution in compiled blocks; currently handled by the interpreter.
- [ ] **Basic Flow Analysis**: WebAssembly doesn't support wild `goto` instructions. The JIT must pre-analyze x86 execution bounds to construct valid `loop` and `block` hierarchies dynamically.
- [ ] **Subroutines**: Compiled `CALL`/`RET`/`RET imm16`; currently handled by the interpreter. `LEAVE` is translated.

### Phase 5: Memory Accesses (Complete)
Operating outside of local registers requires translating hardware pointers into WebAssembly linear `memory` addressing.
- [x] **Dereferencing**: Full ModR/M effective-address support (Base + Index × Scale + Displacement) via `translate.emitEffectiveAddress`. Supports `i32.load`, `i32.load8_u`, `i32.load16_u`, `i32.store`, `i32.store8`, `i32.store16`.
- [x] **Operand Abstraction**: Unified `emitLoadOperand`/`emitStoreOperand` handles reg, memory, immediate, and relative operands with correct sizing.
- [ ] **Memory Segments**: Validate legacy Segment mappings (`CS`, `DS`, `SS`) during WASM pointer calculation. `FS` is done: the block prologue loads `fs_base` and `translate.zig` adds `LOCAL_FS_BASE` to FS-relative loads and stores, so Windows 32-bit TEB (Thread Environment Block) accesses resolve.
- [ ] **Linkage**: Connect standard WebAssembly `memory` exports securely to the primary `zine` x86 4GB virtual address space.

### Phase 6: Advanced Recompilation (Dynarec Integration) (Partial)
The final phase lifts the JIT from compiling one-off instruction structures into a cohesive, high-speed emulation engine.
- [x] **Block Caching**: Integrated with `runner.runWithJit` and `wasm_main.runWithJitHost`; see [JIT Block Caching Strategy](#jit-block-caching-strategy-partial) for the fixed-size caches.
- [ ] **Page Protection**: Implement MMU-level page protection memory interception algorithms to guarantee Cache Invalidation correctly catches SMC (Self-Modifying Code) writes instantly.
- [ ] **Trace Linking**: Implement direct WebAssembly-to-WebAssembly block trampolines, allowing the engine to traverse "hot" code loops without costly context-switches back into the host Zig interpreter.

### JIT Host Interface (`host.zig` / `host_wasm.zig`)
Manages CPU state transfer between the interpreter and JIT-compiled blocks:
- **`JitCpuState`**: A 64-byte struct in linear memory containing all 8 GPRs, EIP, packed EFLAGS, an execution status code, `mem_base` (guest VA → linear memory offset adjustment), and the FS segment base — used to pass state between the host and compiled WASM modules.
- **`host.zig`**: Defines the `JitCpuState` struct, its field offsets, the status codes, and the `BlockId` alias. The compile/call/reset entry points are the `jit_compile`/`jit_call`/`jit_reset_blocks` extern imports wrapped by `host_wasm.zig`. State transfer is written inline by the callers (`wasm_main.zig` for the host runtime, `runner.zig` for the compile-only loop), not by shared helpers.
- **`host_wasm.zig`**: WASM-side imports for `jit_compile`, `jit_call`, and `jit_reset_blocks` that communicate with the host runtime (wasmer/wasmtime) to compile and execute JIT blocks. `resetAll` calls `jit_reset_blocks`, which releases every compiled block and makes the ids reusable, so a host that hands out ids from a fixed table does not run out. The SMC flush path (`flushJitCache` in `wasm_main.zig`) calls it alongside invalidating the guest-side block index. Any host providing the `jit` namespace must supply all three imports.

## Usage

The JIT compiler is integrated into both the native and WASM execution paths:
- **Native** (`--jit`): `runner.runWithJit()` runs a compile-only JIT loop that validates x86→WASM translation but falls back to the interpreter for execution.
- **WASM** (`--jit`): Without `-Djit_host=true`, uses the same compile-only loop as native. With `-Djit_host=true` and a runtime providing `jit_compile`/`jit_call`/`jit_reset_blocks`, `wasm_main.runWithJitHost()` compiles and executes blocks through shared `JitCpuState` memory. Cache misses trigger compilation; unsupported blocks or host compilation failures fall back to the interpreter.
- **WASM** (`--jit-max-eip=<u32>`): Debugging cap accepted by the WASM CLI only, decimal or `0x`-prefixed hex. `runWithJitHost` compiles and executes blocks only below that EIP, so the same run can be narrowed to the region under investigation. The native CLI does not parse this option.

Unit tests are run via `zig build test`.

## References & Further Reading
- [WebAssembly Core Specification (Opcodes & Binary Format)](https://webassembly.github.io/spec/core/binary/index.html)
- [Intel 64 and IA-32 Architectures Software Developer Manuals](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html)
- [Dolphin Emulator Dynarec Architecture](https://dolphin-emu.org/docs/guides/overview-dolphin-architecture/) - Excellent primer on handling CPU flags and register caching in dynamic recompilers.
- [V8 Ignition & TurboFan](https://v8.dev/docs/ignition) - Deep dive into modern WebAssembly and JavaScript compilation tiers.
