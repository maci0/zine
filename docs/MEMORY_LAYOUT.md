# Zine memory layout (GuestMemory: WASI and macOS)

> Status: current. Canonical combined-buffer layout when `platform.uses_guest_memory` is true (`wasm32`/`wasm64` WASI via `src/wasm_main.zig`, `aarch64`/`x86_64` macOS via `runner.GuestImage` in `src/runner.zig`). See [memory-and-thunk-dispatch.svg](diagrams/memory-and-thunk-dispatch.svg).

## Overview

One host buffer backs the 32-bit guest address space. `GuestMemory` translates 32-bit guest addresses into it, keeping interpreter behavior identical across WASI linear memory and 64-bit macOS (where `__PAGEZERO` reserves the low 4 GB).

## Memory regions

`GuestImage.prepare` lays out:

```
[PE Image] [Stack] [Thunks] [Heap]
```

Exceeding the 32-bit limit across the four regions fails with `error.ImageTooLarge`.

### 1. PE image

Starts at the main PE's preferred `ImageBase`, holding loaded sections (`.text`, `.data`, `.rsrc`, etc.) sized to `main_module.mapped_memory.len` (`SizeOfImage`).

### 2. Stack

Follows the image; `ESP` starts at the top. Sized from `SizeOfStackReserve` (`pe.guestStackReserve` in `src/pe.zig`): floor 64 KB, cap 16 MB, 0 → floor. TEB `StackBase`/`StackLimit` bound this region (below thunks, above image) so `_chkstk` fires at the real edge.

### 3. Thunks

Follows the stack. Holds 6-byte x86 stubs (`CD FE` = `INT 0xFE` + 4-byte LE thunk ID) dispatching to Win32 stubs. Sized to `THUNK_RESERVE_BYTES` (`src/x86/thunks.zig`): `MAX_THUNKS` × 6 bytes page-rounded (24 KB for 4096 entries), pre-filled with `0xCC`; `allocThunkCode` refuses overflow.

### 4. Heap

Follows the thunks; backs `HeapAlloc`, `malloc`, etc. Sized from `SizeOfHeapReserve` (`pe.guestHeapReserve` in `src/pe.zig`): floor 128 MB (required by child `LINK.EXE`), cap 512 MB (raised from 32 MB for MSVC `c1.dll` 50 MB+ arenas; caps forged reserves), 0 → floor.

In-process `_spawnvp` child PEs allocate their own buffer via `GuestImage.prepare` from their own headers.

## Address translation

`GuestMemory` stores host buffer `base` and `base_addr` (the owning PE's preferred `ImageBase`, mapped to `base[0]`):

- `Host = base + (Guest - base_addr)`
- `Guest = base_addr + (Host - base)`

Each 32-bit guest pointer becomes an offset into WASI linear memory or a 16 KB-aligned `mmap` on macOS.
