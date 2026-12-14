# LLP 0002: Moving Generational GC and Rooting Discipline

**Type:** Spec
**Status:** Active
**Systems:** CChamoisABI, ChamoisCore, ChamoisVM, ChamoisSeam
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
**Related:** LLP 0000, LLP 0001, LLP 0003, LLP 0005

## Moving GC Model

Chamois uses a stop-the-world generational copying garbage collector (`Sources/CChamoisABI/GC.c` + `Sources/ChamoisCore/HeapCage.swift`):
- Fresh objects bump-allocate in a contiguous nursery (`nurseryPtr` -> `nurseryLimit`).
- Minor GC (`ch_gc_scavenge_minor`) evacuates live nursery cells into old gen and updates all roots and remembered old-to-nursery edges.
- Major GC (`ch_gc_scavenge_major`) evacuates all live nursery and old from-space cells into old to-space, then flips semi-spaces.
- Both old-gen semi-space bases (`oldFromStart` and `oldToStart`) are OS page-aligned so `VMCheckpoint` (`checkpoint()` / `rollback(to:)` / `fork()`) can remap compacted old-gen pages via OS Copy-on-Write (`ch_vm_remap_cow`) with zero pointer swizzling. On snapshot restore or fork, `HeapCage` rebinds `ChArrayBufferCell.data` for all live inline and external `ArrayBuffer` cells in `O(#ArrayBuffers)`.

**Core invariant:** Any allocation (`heap.alloc`, `allocString`, `allocObjectCell`, `packSmallValue`, or any C slow-path callback) can trigger minor or major GC and relocate every cell in the nursery or old from-space. Never hold a raw `HeapPtr32` or raw pointer into the cage across an allocation without re-deriving it from a rooted `JSValue`.

## Swift Rooting and Sync

- Pin every live `JSValue` held across an allocating call using `pushTempRoot` / `tempRoot(at:)` / `popTempRoots(to:)` (or `RootScope` / `pinRoot` for longer lifetimes).
- Keep `statePtr.pointee.nurseryPtr` and `heap.nurseryPtr` synchronized:
  - Call `syncFromC()` before Swift allocations or GC.
  - Call `syncToC()` before returning control to C (`Dispatch.c`, `JSON.c`, or AOT).
  - Inside `SlowPaths.callNative` (which syncs on entry and exit), call `syncToC()` before invoking a C helper that bumps `vm->nurseryPtr` (such as `JSON.c` or `RegExp.c`) and `syncFromC()` immediately after it returns.

## C Rooting and Initialization

- In `Dispatch.c`, `JSON.c`, `AotHelpers.c`, and generated AOT C11 code, push in-flight heap values onto `vm->cTempRoots` / `vm->cTempRootCount` (traced by `JSVM.visitRoots`) before any safepoint that may allocate or collect, and re-derive raw cage pointers (`vm->cageBase + off`) afterward.
- Initialize newly allocated cell headers and slot arrays (`CH_SV_EMPTY`, `len = 0`, `pad = 0`, valid `header.kind` and `header.extra`) before performing any subsequent allocation that could trigger GC while scanning the heap.

## Write Barriers and Array Expandos

- Whenever storing a heap-pointer `SmallValue` into an object slot, overflow array, or `SmallValueArrayCell` that may live in old gen, call `ch_check_write_barrier(vm, containerOff, sv)` so minor GC discovers the old-to-nursery edge.
- `CH_CELL_ARRAY` cells (`ChSmallValueArrayCell` and `ChDoubleArrayCell`) store an optional inline expando `ChObjectCell` offset in their `pad` field (byte offset 12), traced directly by `GC.c`. Always initialize `pad = 0` on fresh array cells and fire `ch_check_write_barrier` when attaching a nursery expando to an old-gen array.

## Host Finalization and Verification

- `HostStringArena` strings are copied into the managed heap on promotion so transient Swift strings do not pin arena memory across generations.
- Dead `HostObject`, `SharedObject`, and `ArrayBuffer` cells undergo deterministic ARC finalization during sweep.
- Every GC-sensitive runtime, builtin, seam, or AOT change must be verified under `heap.gcStress = true` (forces a minor GC on every allocation).
