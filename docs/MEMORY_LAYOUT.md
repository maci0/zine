# Zine memory layout (GuestMemory: WASI and macOS)

> Status: current. This is the canonical combined-buffer layout for hosts where
> `platform.uses_guest_memory` is true (`wasm32`/`wasm64` WASI via
> `src/wasm_main.zig` and `aarch64`/`x86_64` macOS, both through
> `runner.GuestImage` in `src/runner.zig`). See
> [memory-and-thunk-dispatch.svg](diagrams/memory-and-thunk-dispatch.svg).

## Overview

A single host buffer backs the guest's 32-bit address space. `GuestMemory`
translates 32-bit guest addresses into it, so the interpreter behaves the same on
WASI linear memory and on 64-bit macOS, where `__PAGEZERO` reserves the low 4 GB.

## Memory regions

`GuestImage.prepare` lays the combined buffer out as follows:

```
[PE Image] [Stack] [Thunks] [Heap]
```

A layout whose four regions together exceed the 32-bit limit fails the load with
`error.ImageTooLarge`.

### 1. PE image

The image starts at the preferred `ImageBase` of the main executable and holds its
loaded sections (.text, .data, .rsrc, and so on). Its size is
`main_module.mapped_memory.len`, the length mapped for the header's `SizeOfImage`.

### 2. Stack

The guest x86 stack follows the image directly, and `ESP` starts at its top. The
size is the PE header's `SizeOfStackReserve` (`pe.guestStackReserve` in
`src/pe.zig`), with a floor of 64 KB and a cap of 16 MB; 0 takes the floor. The
TEB `StackBase` and `StackLimit` name this region, with the top just below the
thunks and the bottom just above the image, so `_chkstk` fires at the real edge.

### 3. Thunks

The thunk area follows the stack. It holds the generated x86 snippets (`CD FE`,
which is `INT 0xFE`, then a 4-byte little-endian thunk ID) that take guest calls
to the host-side Win32 API stubs. Its size is `THUNK_RESERVE_BYTES` in
`src/x86/thunks.zig`: one 6-byte slot for each `MAX_THUNKS` table entry, rounded
up to a page, which is 24 KB for the current 4096 entries. The area is pre-filled
with `0xCC`, and `allocThunkCode` refuses to write past it.

### 4. Heap

The heap follows the thunks and serves `HeapAlloc`, `malloc`, and the other guest
allocation functions. The size is the PE header's `SizeOfHeapReserve`
(`pe.guestHeapReserve` in `src/pe.zig`), with a floor of 128 MB and a cap of
512 MB; 0 takes the floor. The floor is what LINK.EXE was shown to need when it
runs as a child. The cap is what the main path once reserved for every program,
raised from an earlier 32 MB because MSVC `c1.dll` requests compiler arenas of
50 MB and more. It remains as the ceiling against a forged reserve.

A child PE that `_spawnvp` runs in process gets its own buffer from the same
`GuestImage.prepare`, sized from its own header.

## Address translation

`GuestMemory` holds a `base` pointer to the host buffer and a `base_addr`, the
guest virtual address that maps to `base[0]`. `base_addr` is the preferred
`ImageBase` of the PE that owns the buffer, for the main image and for an
in-process child alike:

- `Host Address = Buffer Base + (Guest Virtual Address - base_addr)`
- `Guest Virtual Address = base_addr + (Host Address - Buffer Base)`

The interpreter uses this to turn each 32-bit guest pointer into an offset within
the host buffer, which is WASI linear memory or a 16 KB-aligned `mmap` allocation
on macOS.
