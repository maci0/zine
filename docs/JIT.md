# Zine x86-to-WASM JIT architecture

Status: a partially implemented design and roadmap. The execution, block-cache, and local-layout descriptions were checked on 2026-09-27; unchecked items remain planned.

The experimental JIT translates 32-bit x86 instructions into WebAssembly at
runtime. `src/jit` reuses the interpreter's decoder (`src/x86/decoder.zig`) and
leaves the main interpreter loop unchanged.

## Architecture and components

The pipeline has five components.

### 1. WebAssembly definitions (`wasm.zig`)

Constants and enums for the WASM binary format:
- Section IDs: Custom, Type, Import, Func, Table, Memory, Global, Export, Start, Element, Code, Data, DataCount
- ValTypes: `i32`, `i64`, `f32`, `f64`
- Opcodes: i32 arithmetic, comparisons, loads/stores (including 8/16-bit), control flow (`block`, `if`, `br_if`), and i32/i64 conversions
- BlockType: structured block signatures (`void`, `i32`, and so on)

### 2. Bytecode emitter (`emitter.zig`)

- `Buffer` accumulates bytecode in a `std.ArrayList(u8)`.
- `appendUleb128` and `appendIleb128` write unsigned and signed LEB128 values.
- `WasmModule` tracks the sections (Type, Import, Func, Export, Code) and emits sized binaries. Every module must import its memory from `"env"`.

### 3. Translation helpers (`translate.zig`)

The compiler builds each instruction from these primitives:
- `emitEffectiveAddress` computes x86 memory operand addresses from the flat `mem_base`/`mem_index`/`mem_scale`/`mem_disp` fields of the compact Instruction struct, with full SIB support (base + index×scale + displacement).
- `emitLoadOperand` / `emitStoreOperand` handle register, memory (with 8/16/32-bit load and store sizes), immediate, and relative operands. They use the `OpKind` enum and the `op0_reg`/`op1_reg` fields of the compact Instruction.
- `emitConditionCode` emits the WASM code that evaluates any of the 16 x86 condition codes (JO/JNO/JB/JNB/JZ/JNZ/JBE/JA/JS/JNS/JP/JNP/JL/JGE/JLE/JG).
- `emitUpdateZfSf` / `emitClearCfOf` compute flags.
- `emitPush32` / `emitPop32` / `emitPush16` / `emitPop16` adjust ESP and store or load the stack slot. The 16-bit pair moves ESP by 2.

### 4. JIT compiler (`compiler.zig`)

The compiler connects the x86 decoder to the WASM emitter.

It maps the x86 general-purpose registers (EAX...EDI) to contiguous WebAssembly local variables (`i32`).

Its translation loop decodes x86 instructions in sequence with `decoder.zig`, which produces compact `Instruction` structs with flat `OpKind` operands, and passes them to the translation helpers until it meets an unsupported opcode or the block ends. Group instructions dispatch on `insn.has_modrm` and `insn.modrm_reg`, operand types on `insn.op0_kind`/`insn.op1_kind`.

It translates a subset of the interpreter's instructions, including data movement, ALU, multiply/divide, shifts/rotates, and flag manipulation. Unsupported instructions (including FPU, I/O, BCD, and segment-register operations) return `error.UnsupportedOpcode`, which rejects the block so that the execution loop falls back to the interpreter. They are not compiled as no-ops (`src/jit/compiler.zig`, changed in commit `659f350`).

`DIV` and `IDIV` handle the dividends compilers produce, whose upper half only extends the lower one. For any other dividend, and for every `#DE` case, the block saves EIP at the instruction and returns, so the interpreter executes it. A memory access the interpreter may refuse leaves the block the same way; see [Memory access checks](#memory-access-checks). `src/jit/lowering_test.zig` runs compiled blocks in an evaluator and compares them with results recorded on a CPU.

The fifth component, the [JIT host interface](#jit-host-interface-hostzig--host_wasmzig), is described with the roadmap below.

## Translation concepts

### Register management

WebAssembly is a stack machine, but its functions also declare local variables that can be pushed to and popped from the stack. The JIT keeps the x86 register state in these locals while a block runs.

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

There are 22 locals in total (`LOCAL_COUNT` in `src/jit/translate.zig`, which declares the indices).

### Control flow

`JitCompiler.compile` stops before branches, calls, returns, loops, and interrupts. Its epilogue saves EIP at the first uncompiled instruction, and `runWithJitHost` then lets the interpreter execute that instruction. Translation helpers for control flow exist, but the block compiler does not reach them (commit `2333007`, tested by `jit compiler stops at control flow` in `src/jit/compiler.zig`). `CMOVcc` stays inside compiled blocks and uses `if`/`end`. Cross-block trace linking is still planned.

### Memory access checks

The interpreter reads zero outside guest memory, drops writes there, and drops writes to image sections the PE header marks read-only (`GuestMemory` in `src/x86/memory.zig`). A compiled block tests each address before the access (`emitCheckAddress` in `src/jit/translate.zig`): one unsigned compare against the mapping, and for a write also the end of the image and the first four writable sections. A failed check leaves the block with EIP at the instruction and none of that instruction done, or, for a `REP` string operation, stopped between two elements. The interpreter then applies the rule above. The bounds are constants in the module, because the mapping and the sections do not change while a program runs.

## Caching

The JIT caches its work so that it does not translate the same block again.

### Interpreter decode cache (implemented)

The interpreter uses a 1024-entry hash-indexed instruction decode cache (`decode_cache.zig`) that maps guest EIP addresses to decoded `Instruction` structs. Each entry is validated by the EIP tag, the fetch length, and every fetched byte (up to `MAX_CODE_BYTES`, 16). That also detects self-modifying code: after a write to the code, the comparison fails on the next lookup and the modified bytes are decoded again.

### JIT block caching strategy (partial)

1. Instruction pointer mapping (implemented). `compiler.zig` records attempted compilations in a fixed 4096-entry set (`JitCompiler.block_cache_keys`), which only the native validator reads, to compile each block once. `runWithJitHost` in `wasm_main.zig` maps guest EIP to a host block ID with `BlockIndex` (`compiler.zig`), a top-level 4096-entry direct-mapped struct that also stores the x86 bytes each block was compiled from. Both index by `eip & 4095` and check the full EIP tag; a collision replaces the previous entry. `block_cache_keys` replaced `JitCompiler.block_cache` (an `AutoHashMap`) in commit `2181397`; `BlockIndex` arrived later, in `d8b09b7`.
2. Cache invalidation (implemented, byte-validated). See [Handling self-modifying code](#handling-self-modifying-code-smc).
3. Trace linking (planned). Frequently executed blocks that jump to other known blocks could be linked without returning to the interpreter.

## Handling self-modifying code (SMC)

When guest code overwrites compiled instructions, stale WASM blocks must never execute.

Three mechanisms handle this today:
1. The interpreter decode cache is validated by EIP tag, fetch length, and fetched bytes, so a write triggers a new decode.
2. The JIT block index (`BlockIndex` in `compiler.zig`) stores the exact x86 source bytes (up to a 256-byte window). A hit requires matching bytes, which covers in-place patches and remaps.
3. A coarse flush hook: `VirtualProtect` (when it raises the protection to an EXECUTE tier) and `FlushInstructionCache` call `stub_common.smc_invalidate_cache` (`flushJitCache` in `wasm_main.zig`), which clears the block index and the host table together. It is a fast path; correctness comes from the byte validation.

A fine-grained scheme is planned but not implemented:
1. Mark translated 4 KB pages in the MMU.
2. Enforce soft read-only permissions on translated pages.
3. On a write trap, evict the overlapping cached blocks and let the write proceed.
4. Translate again, or interpret, on the next visit.

## Optimizations (planned, none implemented)

- Flag elision: skip computing ALU status flags that later instructions overwrite or never read.
- Constant folding and propagation: evaluate static sequences (e.g. `MOV EAX, 1; ADD EAX, 2` → `MOV EAX, 3`).
- Register allocation smoothing: keep push/pop sequences in WASM locals until sync points.

## Implementation phases

The JIT is rolled out in steps so that each one can be tested in isolation and memory use stays stable.

### Phase 1: JIT bones (complete)

This phase builds the WebAssembly output code.
- [x] Define WebAssembly constants (Types, Sections, Opcodes)
- [x] Create the WebAssembly serialization emitter (`Buffer`, `WasmModule`, LEB128 encoding)
- [x] Implement the base compiler struct and connect it to the `zine` x86 decoder

### Phase 2: linear arithmetic (complete)

This phase compiles straight-line x86 arithmetic.
- [x] Map the generic x86 registers (`EAX`..`EDI`) to local WebAssembly `i32` variables that hold their state.
- [x] Generate memory-safe bytecode for `MOV reg, imm` and `MOV reg, reg`.
- [x] Translate the baseline `ALU` operations (`ADD`, `SUB`, `AND`, `OR`, `XOR`).

### Phase 3: condition codes and flags (complete)

x86 instructions update a central status register (EFLAGS) as a side effect. WebAssembly arithmetic does not compute carry or overflow flags, so the JIT computes them.
- [x] Status flag representation: CPU flags map to separate `i32` WebAssembly locals (CF, ZF, SF, OF, DF, PF, and AF in locals 8, 9, 10, 11, 13, 14, and 19; local 12 is the scratch register).
- [x] Flag calculation: ZF, SF and PF are computed inline after all ALU/shift/INC/DEC operations, and AF after the arithmetic ones. Logic operations clear CF/OF. Separate helpers compute the ADD carry and the SUB borrow.
- [x] Comparisons: `CMP` and `TEST` update the flags without storing a result.
- [x] PUSHFD/POPFD: pack EFLAGS from the individual flag locals and unpack it into them.
- [x] Flag manipulation: CLC, STC, CLD, STD, and CMC set or toggle the local directly.

### Phase 4: control flow (partial)

[Control flow](#control-flow) describes where compiled execution stops today. The branch translation helpers do not mean that compiled branches execute.
- [ ] Conditionals: Jcc execution in compiled blocks. The interpreter handles it now.
- [x] SETcc/CMOVcc: all 16 conditions are supported. CMOVcc uses WASM `if`/`end` blocks.
- [ ] LOOP/LOOPcc/JECXZ: execution in compiled blocks. The interpreter handles them now.
- [ ] Basic flow analysis: WebAssembly has no arbitrary `goto`, so the JIT must analyze the x86 execution bounds first and build valid `loop` and `block` nesting from them.
- [ ] Subroutines: compiled `CALL`/`RET`/`RET imm16`. The interpreter handles them now. `LEAVE` is translated.

### Phase 5: memory accesses (complete)

This phase translates guest pointers into WebAssembly linear `memory` addresses. Two follow-up items remain open.
- [x] Dereferencing: full ModR/M effective-address support (Base + Index × Scale + Displacement) via `translate.emitEffectiveAddress`. Supports `i32.load`, `i32.load8_u`, `i32.load16_u`, `i32.store`, `i32.store8`, `i32.store16`.
- [x] Operand abstraction: `emitLoadOperand`/`emitStoreOperand` handle reg, memory, immediate, and relative operands with the right sizes.
- [ ] Memory segments: validate legacy segment mappings (`CS`, `DS`, `SS`) during WASM pointer calculation. `FS` is done: the block prologue loads `fs_base` and `translate.zig` adds `LOCAL_FS_BASE` to FS-relative loads and stores, so accesses to the 32-bit Windows TEB (Thread Environment Block) resolve.
- [ ] Linkage: connect standard WebAssembly `memory` exports securely to the primary `zine` x86 4GB virtual address space.

### Phase 6: advanced recompilation (dynarec integration) (partial)

This phase connects single compiled blocks into one recompiling execution engine.
- [x] Block caching: integrated with `runner.runWithJit` and `wasm_main.runWithJitHost`; see [JIT block caching strategy](#jit-block-caching-strategy-partial) for the fixed-size caches.
- [ ] Page protection: intercept writes with MMU-level page protection, so that cache invalidation catches SMC (Self-Modifying Code) writes immediately.
- [ ] Trace linking: jump directly from one WebAssembly block to the next, so that hot loops run without a context switch back into the host Zig interpreter.

### JIT host interface (`host.zig` / `host_wasm.zig`)

These files move CPU state between the interpreter and JIT-compiled blocks:
- `JitCpuState` is a 64-byte struct in linear memory. It holds all 8 GPRs, EIP, packed EFLAGS, an execution status code, `mem_base` (the offset from guest VA to linear memory), and the FS segment base.
- `host.zig` defines the `JitCpuState` struct, its field offsets, the status codes, and the `BlockId` alias. The compile, call, and reset entry points are the `jit_compile`/`jit_call`/`jit_reset_blocks` extern imports wrapped by `host_wasm.zig`. The callers transfer the state inline (`wasm_main.zig` for the host runtime, `runner.zig` for the compile-only loop), not through shared helpers.
- `host_wasm.zig` declares the WASM-side imports `jit_compile`, `jit_call`, and `jit_reset_blocks`, which ask the host runtime to compile and execute JIT blocks. `zine-host`, which embeds wasmer, is the only host that provides them today. `resetAll` calls `jit_reset_blocks`, which releases every compiled block and makes the ids reusable, so a host that hands out ids from a fixed table does not run out. The SMC flush path (`flushJitCache` in `wasm_main.zig`) calls it and also invalidates the guest-side block index. Any host providing the `jit` namespace must supply all three imports.

## Usage

Both the native and the WASM execution paths include the JIT compiler:
- Native `--jit`: `runner.runWithJit()` runs a compile-only loop that validates the x86-to-WASM translation while the interpreter executes the program.
- WASM `--jit`: without `-Djit_host=true` it uses the same compile-only loop as native. With `-Djit_host=true` and a runtime that provides `jit_compile`/`jit_call`/`jit_reset_blocks`, `wasm_main.runWithJitHost()` compiles and executes blocks through the shared `JitCpuState` memory. A cache miss triggers compilation; unsupported blocks and host compilation failures fall back to the interpreter.
- WASM `--jit-max-eip=<u32>`: a debugging cap, decimal or `0x`-prefixed hex, that only the WASM CLI accepts. `runWithJitHost` compiles and executes blocks only below that EIP, so the same run can be narrowed to the region under investigation. The native CLI does not parse this option.

Run the unit tests with `zig build test`.

## References and further reading

- [WebAssembly Core Specification (Opcodes & Binary Format)](https://webassembly.github.io/spec/core/binary/index.html)
- [Intel 64 and IA-32 Architectures Software Developer Manuals](https://www.intel.com/content/www/us/en/developer/articles/technical/intel-sdm.html)
- [Dolphin Emulator Dynarec Architecture](https://dolphin-emu.org/docs/guides/overview-dolphin-architecture/): how a dynamic recompiler handles CPU flags and register caching.
- [V8 Ignition & TurboFan](https://v8.dev/docs/ignition): the WebAssembly and JavaScript compilation tiers in V8.
