# LLP 0002: Moving Generational GC and Rooting Discipline

**Type:** Spec
**Status:** Active
**Systems:** CChamoisABI, ChamoisCore, ChamoisVM, ChamoisSeam
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
**Related:** LLP 0000, LLP 0001, LLP 0003, LLP 0005, LLP 0006

## Moving GC Model

Chamois uses a stop-the-world generational copying garbage collector (`Sources/CChamoisABI/GC.c` + `Sources/ChamoisCore/HeapCage.swift`):
- Fresh objects bump-allocate in a contiguous nursery (`nurseryPtr` -> `nurseryLimit`).
- Minor GC (`ch_gc_scavenge_minor`) evacuates live nursery cells into old gen and updates all roots and remembered old-to-nursery edges.
- Major GC (`ch_gc_scavenge_major`) evacuates all live nursery and old from-space cells into old to-space, then flips semi-spaces.
- Both old-gen semi-space bases (`oldFromStart` and `oldToStart`) are OS page-aligned so `VMCheckpoint` (`checkpoint()` / `rollback(to:)` / `fork()`) and `.chsnap` v1 disk snapshots (`LLP 0006`) can remap or overlay compacted old-gen pages via OS Copy-on-Write with zero pointer swizzling.

**Core invariant:** Any allocation (`heap.alloc`, `allocString`, `allocObjectCell`, `packSmallValue`, or any C slow-path callback) can trigger minor or major GC and relocate every cell in the nursery or old from-space. Never hold a raw `HeapPtr32` or raw pointer into the cage across an allocation without re-deriving it from a rooted `JSValue`.

## Old-Generation Growth

The cage reserves address space for the largest old generation at creation and never moves (`HeapCage.init(nurseryBytes:oldSemiSpaceBytes:maxOldSemiSpaceBytes:)`). So a 32-bit cage offset stays valid when the old generation becomes larger, and C code, AOT modules, and the JIT need no change.

- Layout: `nursery | semi-space A | semi-space B | one spare page`. Each semi-space reserves `oldReservedBytes` (`maxOldSemiSpaceBytes`). `ch_vm_reserve` reserves the range with no usable pages. `ch_vm_commit` makes pages usable (`mprotect` on POSIX, `MEM_COMMIT` on Windows). Pages are committed only below the soft limit plus one spare page, and they stay committed.
- The soft limit (`oldFromEnd`, `vm->oldEnd` in C) starts at `initialOldBytes` (`oldSemiSpaceBytes`). After each major GC the limit is `max(initialOldBytes, 2 x live bytes)`, page aligned, at most `oldReservedBytes`. The limit can go down again, but never below `initialOldBytes`.
- Before a major GC copies cells, the to-space is committed for the worst case (all old bytes plus all nursery bytes are live). So the copy does not run out of space while the reservation has room.
- A direct old-gen allocation that does not fit runs a major GC, then moves the limit up to fit the request. The heap is poisoned (`HeapError.outOfMemory`) only when the reservation is too small or the OS refuses the pages.
- External (`ArrayBuffer`) bytes use the same policy: `externalSoftLimitBytes` starts at four times `initialOldBytes` and starts a GC when reached. `maxExternalBytes` (four times `oldReservedBytes`) is the hard limit.
- `maxOldSemiSpaceBytes == oldSemiSpaceBytes` gives a fixed-size old generation. `HeapCage` uses this when the maximum is `nil`. `JSVM` uses `HeapCage.defaultMaxOldSemiSpaceBytes` (256 MiB) when the maximum is `nil`.
- `HeapSnapshotImage` records `oldReservedBytes`, `initialOldBytes`, and the soft limit. `HeapCage(matchingLayoutOf:)` makes the same reservation, and `restoreCompactedOldGenSnapshot` commits the pages of the snapshot limit before it copies or remaps them.
- A cage for a disk snapshot (`.chsnap`) makes a new reservation from the load options. The file records only the start of the old generation and the soft limit of the saved VM, which is the first soft limit of the restored VM (see `LLP 0006#disk-snapshots-chsnap-v1`).
- The cage does not return committed pages to the OS when the limit goes down.

## Swift Rooting and Sync

- Pin every live `JSValue` held across an allocating call using `pushTempRoot` / `tempRoot(at:)` / `popTempRoots(to:)` (or `RootScope` / `pinRoot` for longer lifetimes).
- Keep `statePtr.pointee.nurseryPtr` and `heap.nurseryPtr` synchronized:
  - Call `syncFromC()` before Swift allocations or GC.
  - Call `syncToC()` before returning control to C (`Dispatch.c`, `JSON.c`, or AOT).
  - Inside `SlowPaths.callNative` (which syncs on entry and exit), call `syncToC()` before invoking a C helper that bumps `vm->nurseryPtr` (such as `JSON.c` or `RegExp.c`) and `syncFromC()` immediately after it returns.

## Sort Buffers

`Array.prototype.sort`, `toSorted`, and the typed array `sort` and `toSorted` (`Sources/ChamoisVM/ArraySort.swift`) copy the elements out of the object, sort the copy, and then write the result. A comparator is script code, so a GC can run during each comparison:

- The values are in a `RootedValueBuffer`: a `ChRootBlock` in `ChVmState.cRootChain` with storage outside the cage. `JSVM.visitRoots` updates each slot in place. The merge area is a second buffer, and its block counts only the slots that the current merge uses.
- `StableSort` gives the comparison pointers to slots, not values. Sort code never keeps a value in a local variable across a comparison: it reads the slot again after the comparison returns.
- A comparison calls the comparator through `chamois_builtin_call_nested`, on a frame above the frame that called the builtin, without `JSVM.callLocked`. This call needs the VM state in C to be current. The sort runs `syncToC()` before the first call and again after each step that can change the VM in Swift (a `ToNumber` of a comparator result that is not a primitive, or a `callLocked` call). It runs `syncFromC()` after each call. When the C call is not possible (no frame below, a callee that is not a plain closure of the active realm, the depth limit), the sort uses `callLocked` for all later comparisons.
- The default order compares string bytes in the cage through raw pointers. That is correct only because nothing allocates in the cage between the read of the pointers and the end of the sort. This path is only for values whose `ToString` runs no script code. With an object or a symbol in the input, the sort calls `ToString` for each comparison, as the spec does.
- The array is written only after the sort completes. An error from the comparator leaves the array as it was.

## C Rooting and Initialization

- In `Dispatch.c`, `JSON.c`, `AotHelpers.c`, and generated AOT C11 code, push in-flight heap values onto `vm->cTempRoots` / `vm->cTempRootCount` (traced by `JSVM.visitRoots`) before any safepoint that may allocate or collect, and re-derive raw cage pointers (`vm->cageBase + off`) afterward.
- Initialize newly allocated cell headers and slot arrays (`CH_SV_EMPTY`, `len = 0`, `pad = 0`, valid `header.kind` and `header.extra`) before performing any subsequent allocation that could trigger GC while scanning the heap.

## JIT Helper Arguments

JIT code gives JS values to the C helpers of `JIT.c` (`ChJitHelpers`) in machine registers. Such an argument is a copy of a frame register. A GC updates the frame register (`fp->regs`), but not the copy.

- A helper that makes one slow call can give its arguments to that call. The slow path roots them.
- A helper that uses a heap argument after a slow call must keep the argument in a `ChRootBlock` (linked into `vm->cRootChain`) during the call, and read it from the block after the call. `jit_box_double_rooted` does this for the cell of `STORE_CELL` and for the closure of `SET_CL_UPVAL`. `jit_h_call_method` does this for the receiver while the slow lookup runs a getter or a proxy trap.
- `ch_try_pack_sv_fast` and the inline JIT code put a boxed double in the nursery without a GC, also when `gcStress` is on. Thus `gcStress` does not reach the slow box path. Tests of these helpers must also run with small nurseries (for example 4 KiB), so that the nursery becomes full at a store (`JITHelperRootingTests`). The Test262 runner has `--nursery-kb <n>` for the same purpose, and CI runs the Test262 gate with nurseries of 4, 8, and 16 KiB. These runs use `--fuel 0`, because many C fast paths are off while a VM has a fuel limit (`vm->hasFuelLimit`).

## String Append Buffers

A string is flat: an inline cell, or a `CH_CELL_STRING_EXT` cell that points to bytes outside the cage. There are no ropes, so no reader of a string has a flatten step. A result of `a + b` that is an inline cell copies the two operands. A loop with `s += x` then copies the full string in each step, and the time is quadratic.

An append buffer makes such a loop linear. It is a block of the host string arena (`HostStringArena.allocAppendBuffer`) with a `ChAppendBufHeader` (`used`, `cap`) in the 8 bytes before the string bytes:

- A view is a nursery `CH_CELL_STRING_EXT` cell with `CH_FLAG_HOST_ARENA` and `arenaId == CH_STRING_ARENA_APPEND`. Its `ptr` is the first byte of the buffer, and its length is a prefix of the used bytes. All readers of strings accept this cell kind.
- The tail view is the view whose length is equal to `used`. `tail + x` copies only the bytes of `x` behind the tail and makes a new 24-byte view (`ch_append_tail_bytes` in C, `concatInAppendBuffer` in Swift). The bytes below `used` never change, so the older, shorter views stay correct.
- All other cases copy the two operands into a new buffer: a view that is not the tail, a buffer without room, and two operands that meet at a surrogate pair (the merge changes the last bytes of the left operand). When the left operand is a view, the new buffer has two times the capacity. This keeps the copies of a long chain linear.
- A result gets an append buffer only when it has `JSVM.appendBufferMinBytes` bytes or more (1,024 by default) and the left operand is not shorter than the right operand. Shorter results are inline cells as before.
- `String.prototype.concat` uses the same path as `+`.

The buffers have the lifetime of the host arena: each minor and major GC copies the live views into inline cells and then clears the arena. These rules keep that correct:

- A view is always a nursery cell. The slow path allocates the cell first, because that allocation can run a GC, and it writes to the arena only after it. It never keeps an arena pointer across an allocation.
- A nursery host arena string must not survive a GC with its arena pointer. The inline copy can be much larger than the 24-byte cell, and many live views of one buffer each get a full copy. The collector counts `HostStringArena.allocatedBytes` in its estimate of the room that it needs. When a copy still does not fit, `GC.c` calls `ChGcCtx.growDst`, and `HeapCage` makes the destination larger inside the reservation. When that is not possible, the heap becomes poisoned (out of memory). The cell is never copied with its old pointer.
- Arena bytes do not fill the nursery. A new buffer starts a minor GC first when the arena already holds as many bytes as the nursery can.
- With `gcStress`, each step runs a GC, so each step starts a new buffer. Tests of the tail path must also run with small nurseries (`StringAppendBufferTests`).

`x + s` (a prepend) has no fast path: each step copies the full string.

## Write Barriers and Array Expandos

- Whenever storing a heap-pointer `SmallValue` into an object slot, overflow array, or `SmallValueArrayCell` that may live in old gen, call `ch_check_write_barrier(vm, containerOff, sv)` so minor GC discovers the old-to-nursery edge.
- `CH_CELL_ARRAY` cells (`ChSmallValueArrayCell` and `ChDoubleArrayCell`) store an optional inline expando `ChObjectCell` offset in their `pad` field (byte offset 12), traced directly by `GC.c`. Always initialize `pad = 0` on fresh array cells and fire `ch_check_write_barrier` when attaching a nursery expando to an old-gen array.

## Dictionary Shape Sweep

Dictionary shapes (`LLP 0003#dictionary-shapes`) are Swift objects outside the cage, one for each object that has one. A major GC is the only collection that finds the dead ones:

- `HeapCage.collectMajor` calls `onMajorGCWillScan`, gives `GC.c` the `dictShapeSeen` callback in `ChGcCtx`, and calls `onMajorGCDidScan` after the scan. `GC.c` calls the callback for each live `CH_CELL_OBJECT` whose `header.extra` is a dictionary id. A minor GC passes no callback.
- `HeapCage.majorGCRequested` makes the next minor GC run as a major GC. The shape table sets it when the number of dictionary shapes is large.

## Host Finalization and Verification

- `HostStringArena` strings are copied into the managed heap on promotion so transient Swift strings do not pin arena memory across generations. The views of append buffers use the same mechanism (see String Append Buffers).
- Dead `HostObject`, `SharedObject`, and `ArrayBuffer` cells undergo deterministic ARC finalization during sweep.
- Every GC-sensitive runtime, builtin, seam, or AOT change must be verified under `heap.gcStress = true` (forces a minor GC on every allocation).
