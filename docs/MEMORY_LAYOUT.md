# Zine Memory Layout (WASM)

> **Status: current.** The region sizes below were checked against the constants
> in `src/wasm_main.zig` on 2026-09-27. This file is the canonical description of
> the WASM combined buffer; other documents link here rather than restating it.

This document describes how guest x86 memory is laid out within the WebAssembly linear memory when running in WASM mode.

## Overview

In WASM mode, Zine allocates a single large buffer (combined buffer) to represent the entire 32-bit address space (or a significant portion of it) that the x86 guest expects. This buffer is then mapped into a `GuestMemory` structure which handles address translation.

## Memory Regions

The combined buffer is typically laid out as follows:

```
[PE Image] [Stack] [Thunks] [Heap]
```

### 1. PE Image
- **Location**: Starts at the preferred `ImageBase` of the main executable.
- **Size**: `mapped_len` (`main_module.mapped_memory.len` in `wasm_main.zig`), the host-side mapped length of the loaded image, not the raw `SizeOfImage` header field — sections are laid out at their RVAs with page alignment, so the two differ for images with alignment gaps. A `mapped_len` above the 32-bit address-space limit fails the load.
- **Purpose**: Contains the loaded sections of the main PE executable (.text, .data, .rsrc, etc.).

### 2. Stack
- **Location**: Immediately follows the PE image.
- **Size**: the PE header's `SizeOfStackReserve` (`pe.guestStackReserve` in `src/pe.zig`: floored at 64 KB, capped at 16 MB, 0 falls back to the floor). The TEB `StackBase`/`StackLimit` name this region (top just below thunks, bottom above the image), so `_chkstk` fires at the real edge.
- **Purpose**: The guest x86 stack. `ESP` is initialized to the top of this region.

### 3. Thunks
- **Location**: Follows the stack.
- **Size**: `THUNK_RESERVE_BYTES` in `src/x86/thunks.zig` (one 6-byte slot per `MAX_THUNKS` table entry, page-rounded; 24 KB at the current 4096-entry table), pre-filled with `0xCC`. `allocThunkCode` refuses to write past the area.
- **Purpose**: Contains generated x86 code snippets (`CD FE`, `INT 0xFE`, followed by a 4-byte little-endian thunk ID) used to bridge guest x86 calls to host WASM functions (Win32 API stubs).

### 4. Heap
- **Location**: Follows the thunks.
- **Size**: the PE header's `SizeOfHeapReserve` (`pe.guestHeapReserve` in `src/pe.zig`: floored at 128 MB, capped at 512 MB, 0 falls back to the floor). The floor is the size the child spawn path proved LINK.EXE needs; the cap is the size the main path once reserved unconditionally (raised from an earlier 32 MB because MSVC `c1.dll` requests ~50 MB+ compiler arenas), kept as the ceiling against a forged reserve. An in-process child PE spawned by `_spawnvp` gets its own buffer laid out the same way (`CHILD_HEAP`, `CHILD_STACK`, `CHILD_THUNK`).
- **Purpose**: The guest heap, used by `HeapAlloc`, `malloc`, and other guest memory allocation functions.

## Address Translation

The `GuestMemory` structure uses a `base` pointer (to the host buffer) and a `base_addr`, the guest virtual address that maps to `base[0]`. In WASM mode `base_addr` is the PE's preferred `ImageBase` for the main image, and the raw host address of the buffer for a relocatable child spawned in process, so:

- `Host Address = Buffer Base + (Guest Virtual Address - base_addr)`
- `Guest Virtual Address = base_addr + (Host Address - Buffer Base)`

This allows the x86 interpreter to dereference 32-bit pointers by translating them to indices within the WASM linear memory buffer.
