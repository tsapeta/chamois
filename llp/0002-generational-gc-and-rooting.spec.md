# LLP 0002: Moving Generational GC and Rooting Discipline

**Type:** Spec
**Status:** Active
**Systems:** CChamoisABI, ChamoisCore, ChamoisVM, ChamoisSeam
**Author:** Tomasz Sapeta
**Date:** 2026-12-17
**Related:** LLP 0000, LLP 0001, LLP 0003, LLP 0005, LLP 0006

## Moving GC Model

Chamois uses a generational garbage collector (`Sources/CChamoisABI/GC.c` + `Sources/ChamoisCore/HeapCage.swift`) combining a bump-allocated copying nursery with an incremental tri-color mark-sweep old generation and a semi-space compacting fallback:
- Fresh objects bump-allocate in a contiguous nursery (`nurseryPtr` -> `nurseryEnd`).
- Minor GC evacuates live nursery cells into old-gen LABs (reusing segregated `CH_CELL_FREE` free lists before advancing the contiguous bump frontier `oldPtr`), updates all roots and remembered edges, and piggybacks budgeted incremental mark or sweep slices.
- Automatic old-gen collection runs incrementally (Initial Mark, budgeted mark slices, short Final Remark with ephemerons/weak refs/finalizers/dictionary shapes, zero-copy soft-limit growth when live bytes exceed 50%, and lazy + paced coalescing sweep).
- Explicit `collectMajor`, `VMCheckpoint` (`checkpoint()` / `rollback(to:)` / `fork()`), `.chsnap` v1 disk snapshots (`LLP 0006`), external-memory reclamation, and fragmentation fallback abort any active incremental cycle and run stop-the-world semi-space copying (`oldFrom` -> `oldTo`) so `[oldFromStart ..< oldPtr)` is compacted with zero `CH_CELL_FREE` gaps and page-aligned bases for OS Copy-on-Write remapping.

**Core invariant:** Any allocation (`heap.alloc`, `allocString`, `allocObjectCell`, `packSmallValue`, or any C slow-path callback) can trigger minor or major GC and relocate every cell in the nursery (and, on compacting major GC, old from-space). Never hold a raw `HeapPtr32` or raw pointer into the cage across an allocation without re-deriving it from a rooted `JSValue`.

## Incremental Mark-Sweep Old Generation

Automatic old-gen collection (`HeapCage.incrementalGCEnabled == true`, the default) avoids multi-millisecond stop-the-world copying pauses on 120 Hz UI workloads:

- **Three-phase state machine:** `HeapCage.incrementalPhase` transitions `.idle -> .marking -> .sweeping -> .idle`. Initial Mark and Final Remark always run right after a minor GC (or after draining `rememberedSet` and `oldAllocDuringMark`) when the nursery is empty.
- **Zero-overhead write barrier switch (`vm->barrierLimit`):** `ChVmState.barrierLimit` equals `nurseryEnd` during `.idle` and `.sweeping` (so C, AOT, JIT, and JSI barriers only fire on old-to-nursery writes) and switches to `0xFFFFFFF8u` during `.marking` (`HeapCage.cBarrierLimitPtr` updates `vm->barrierLimit` immediately on phase transitions). While `.marking`, any old-to-old heap pointer write sets `CH_FLAG_REMEMBERED` and appends the container to `rememberedSet`, which minor GC and Final Remark scan to shade `< markCeiling` targets gray. Direct old-gen allocations (`bumpOld`) append to `oldAllocDuringMark` so bulk `memcpy` initializers (growing array/overflow storage) cannot hide white pointers.
- **Allocate-black, DFS pre-order promotion, and `markBitmap`:** `markCeiling = oldPtr` at Initial Mark. Cells allocated at `>= markCeiling` during marking are implicitly live (allocate-black). `markBitmap` stores 1 bit per 8-byte granule for `[markBase ..< markCeiling)`. Minor GC promotes nursery subgraphs depth-first via a LIFO `evacStack` (`ch_gc_dfs_scan_evac`, scanning `CH_CELL_OBJECT` slots in reverse so LIFO pops slot 0 first and draining per remembered entry) so each object and its owned children land contiguously in old-gen LABs (preserving mutator cache locality and coalesced dead spans). Nursery cells promoted into `< markCeiling` free-list LABs during `.marking` immediately set their mark bit and have their old-gen children shaded gray by `ch_gc_dfs_scan_evac`.
- **Mark slices without push-time DRAM loads:** `ch_gc_mark_gray` sets the bitmap bit and pushes to `markStack` without dereferencing the target cell. Leaf cells with zero outgoing heap pointers (`CH_STAG_BOXED_DOUBLE`, `CH_STAG_STRING` / `CH_PTAG_STRING`, and plain `CH_ELEM_PACKED_DOUBLE` array storage when `CH_FLAG_ARRAY_HAS_PROPS == 0`) mark black directly in `markBitmap` without pushing to `markStack` or reading the target from DRAM; sweep accumulates exact `sweptLiveBytes` to refine soft-limit sizing if needed. `ch_gc_mark_slice` prefetches `markStack[cnt - 4]` and `markStack[cnt - 8]`, reads each cell once, and paces work against the prior cycle's live mark work (`lastCycleMarkedBytes`) so slices stay uniform.
- **Final Remark and zero-copy growth:** Once `markStack` drains, Final Remark re-scans roots (invalidating PICs once so freed prototype addresses cannot alias cached `CH_PIC_PROTO_*` entries), runs the ephemeron fixpoint loop, sweeps `oldFinalizers`, prunes weak references (`onUpdateWeakRefs`), and sweeps unmarked dictionary shapes. If the target old-gen soft limit (`desiredOldLimitBytes`: `2x` live on small or constrained heaps, scaling up to `3x` live when `liveBytes >= 4 MiB` and well below a `>= 64 MiB` hard limit, tapering back to `2x` near the ceiling, plus `2x` nursery reserve) exceeds the current soft limit and `oldReservedBytes` permits, `setOldLimit` commits additional pages in place with zero copying.
- **Adaptive nursery sizing:** On mmap-backed growable heaps with `oldHardLimitBytes >= 64 MiB` and initial nursery `>= 1 MiB` (when `gcStress` is off), `HeapCage` reserves virtual nursery headroom up to `min(16 MiB, oldReservedBytes / 16)` while committing only the initial nursery pages up front (zero cold RSS increase). After consecutive full-nursery (`>= 75%` used) minor GCs, `adaptNurserySize` doubles active `nurseryEnd` toward `nurseryMaxEnd` (bounded by half of `oldCapacityBytes`, half of available old frontier, and `oldHardLimitBytes / 8`) on low-survival streaks (`< 20%` promoted, streak `>= 2`), or halves it down toward `min(initialNurseryBytes, 4 MiB)` on high-survival streaks (`>= 50%` promoted, streak `>= 2`) so promoted working sets stay L2-cache-resident. `nurseryEnd`'s `didSet` updates `ChVmState.nurseryEnd` and `ChVmState.barrierLimit` atomically via `cNurseryEndPtr` and `cBarrierLimitPtr`. `collectMajor`, `captureCompactedOldGenSnapshot`, and `restoreCompactedOldGenSnapshot` always restore `nurseryEnd` to `initialNurseryEnd` (and `restoreCompactedOldGenSnapshot` validates `initialNurseryEnd` and `spaceAStart`), keeping checkpoints and snapshots layout-invariant. Page-discard helpers clamp against `committedNursery` so uncommitted virtual nursery pages are never made writable by `ch_vm_discard`.
- **Segregated free lists (`CH_CELL_FREE`) and bitmap-accelerated lazy sweep:** Free spans carry `ChCellHeader(kind: CH_CELL_FREE, flags: CH_FLAG_OLD_GEN, aux: 0, extra: spanBytes)` (a multiple of 8, `>= 8`); spans `>= 16` link via `uint32_t nextFree` at byte offset 8 into 32 size classes (exact 8-byte classes 16..128 B, log-spaced above). `ch_gc_sweep_slice` skips maximal dead 0-bit runs in `markBitmap` 64 granules (512 B) per word via `__builtin_ctzll` without reading dead cell headers from DRAM. During `.sweeping`, `ch_gc_refill_lab` lazily sweeps fresh `>= 1 KiB` spans before draining small fragments or bumping `oldPtr`, preferring medium LABs (`1 KiB ..< 64 KiB`, largest first), then `>= 64 KiB` spans (smallest first so multi-MiB spans stay intact), then `128 B ..< 1 KiB`, then exact/best-fit. Sweeps are skipped when there are no prior free blocks and `< 10%` of `[markBase ..< markCeiling)` died.
- **Compacting fallback:** If `oldPtr` approaches `oldFromEnd` with less than `nurseryUsed + hostArena + 4096` contiguous reserve even after finishing sweep, `collectMinor` falls back to `collectMajor` (semi-space compaction) so fragmentation never poisons the heap.

## Old-Generation Growth

The cage reserves address space for the largest old generation at creation and never moves (`HeapCage.init(nurseryBytes:oldSemiSpaceBytes:maxOldSemiSpaceBytes:)`). So a 32-bit cage offset stays valid when the old generation becomes larger, and C code, AOT modules, and the JIT need no change.

- Layout: `nursery | semi-space A | semi-space B | one spare page`. Each semi-space reserves `oldReservedBytes` (`maxOldSemiSpaceBytes`). `ch_vm_reserve` reserves the range with no usable pages. `ch_vm_commit` makes pages usable (`mprotect` on POSIX, `MEM_COMMIT` on Windows). Pages are committed only below the soft limit plus one spare page, and they stay committed.
- The soft limit (`oldFromEnd`, `vm->oldEnd` in C) starts at `initialOldBytes` (`oldSemiSpaceBytes`). After each compacting major GC the limit is `max(initialOldBytes, 2 x live bytes)`, page aligned, at most `oldHardLimitBytes` (while incremental Final Remark scales headroom up to `3 x live` on large unconstrained heaps with `live >= 4 MiB` and `oldHardLimitBytes >= 64 MiB`). The limit can go down again, but never below `initialOldBytes`.
- Before a major GC copies cells, the to-space is committed for the worst case (all old bytes plus all nursery bytes are live). So the copy does not run out of space while the reservation has room.
- A direct old-gen allocation that does not fit runs a major GC, then moves the limit up to fit the request. The heap is poisoned (`HeapError.outOfMemory`) only when the reservation is too small or the OS refuses the pages.
- External (`ArrayBuffer`) bytes use the same policy: `externalSoftLimitBytes` starts at four times `initialOldBytes` and starts a GC when reached. `maxExternalBytes` (four times `oldReservedBytes`) is the hard limit.
- `maxOldSemiSpaceBytes == oldSemiSpaceBytes` gives a fixed-size old generation. `HeapCage` uses this when the maximum is `nil`. `JSVM` uses `HeapCage.defaultMaxOldSemiSpaceBytes` (256 MiB) when the maximum is `nil`.
- Runtime ceiling (`HeapCage.setHeapLimit(_:)` / `JSVM.setHeapLimit(_:)`): narrows `oldHardLimitBytes` (capped at `oldReservedBytes`) and `externalHardLimitBytes` (capped at `maxExternalBytes`) without moving the virtual reservation. Lowering the ceiling below the current soft limit shrinks `oldFromEnd` and `oldToEnd` (after aborting any active incremental cycle and running a compacting major GC if needed), and passing `nil` restores the full reservation. `restoreCompactedOldGenSnapshot` preserves an active ceiling whenever the snapshot's live bytes fit.
- `HeapSnapshotImage` records `oldReservedBytes`, `initialOldBytes`, and the soft limit. `HeapCage(matchingLayoutOf:)` makes the same reservation, and `restoreCompactedOldGenSnapshot` commits the pages of the snapshot limit before it copies or remaps them.
- A cage for a disk snapshot (`.chsnap`) makes a new reservation from the load options. The file records only the start of the old generation and the soft limit of the saved VM, which is the first soft limit of the restored VM (see `LLP 0006#disk-snapshots-chsnap-v1`).
- Physical page reclamation (`ch_vm_discard` in `Sources/CChamoisABI/Platform.c` and `HeapCage.swift`): virtual reservations and page permissions stay intact, while unused committed physical pages can be returned to the OS (`mmap(..., PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0)` on Darwin so pages immediately deduct from `phys_footprint` without requiring a paired `MADV_FREE_REUSE`, `madvise(..., MADV_DONTNEED)` on Linux, `VirtualAlloc(..., MEM_RESET, PAGE_READWRITE)` on Windows). Explicit `collectMajor`, checkpoints, snapshots, and quiet automatic compacting majors discard the vacated old semi-space and committed nursery tail above page 0; back-to-back automatic compacting majors less than 500 ms apart briefly retain vacated pages to avoid immediate OS zero-fault churn (reclaimed on the next quiet major or `trimUnusedPages()`). `collectMinor` discards committed nursery tail pages above 512 KiB only when at least 250 ms has elapsed since the previous minor GC (skipped during hot allocation loops and `gcStress`); `HeapCage.trimUnusedPages()` explicitly discards unused committed nursery tail, inactive old semi-space, and committed pages above `oldPtr`.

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

An append buffer makes such a loop linear. It is a block of the host string arena (`HostStringArena.allocAppendBuffer`) with a `ChAppendBufHeader` (`used`, `cap`, and the UTF-16 length of one prefix) in the 16 bytes before the string bytes:

- A view is a nursery `CH_CELL_STRING_EXT` cell with `CH_FLAG_HOST_ARENA` and `arenaId == CH_STRING_ARENA_APPEND`. Its `ptr` is the first byte of the buffer, and its length is a prefix of the used bytes. All readers of strings accept this cell kind.
- The tail view is the view whose length is equal to `used`. `tail + x` copies only the bytes of `x` behind the tail and makes a new 24-byte view (`ch_append_tail_bytes` in C, `concatInAppendBuffer` in Swift). The bytes below `used` never change, so the older, shorter views stay correct.
- All other cases copy the two operands into a new buffer: a view that is not the tail, a buffer without room, and two operands that meet at a surrogate pair (the merge changes the last bytes of the left operand). When the left operand is a view, the new buffer has two times the capacity. This keeps the copies of a long chain linear.
- A result gets an append buffer only when it has `JSVM.appendBufferMinBytes` bytes or more (1,024 by default) and the left operand is not shorter than the right operand. Shorter results are inline cells as before.
- `String.prototype.concat` uses the same path as `+`.
- A view has no field for its UTF-16 length (an inline cell keeps it in `pad`, `LLP 0001#string-inline-pad`). So `ch_string_utf16_len` keeps the length of one prefix of the buffer in the header (`utf16Bytes`, `utf16Len`). The length of a longer view is that length plus the length of the bytes after the prefix, because the bytes below `used` never change and each view ends at a character. Without this, `i < s.length` in a loop over a non-ASCII view counts all its bytes in each step.

The buffers have the lifetime of the host arena: each minor and major GC copies the live views into inline cells and then clears the arena. These rules keep that correct:

- A view is always a nursery cell. The slow path allocates the cell first, because that allocation can run a GC, and it writes to the arena only after it. It never keeps an arena pointer across an allocation.
- A nursery host arena string must not survive a GC with its arena pointer. The inline copy can be much larger than the 24-byte cell, and many live views of one buffer each get a full copy. The collector counts `HostStringArena.allocatedBytes` in its estimate of the room that it needs. When a copy still does not fit, `GC.c` calls `ChGcCtx.growDst`, and `HeapCage` makes the destination larger inside the reservation. When that is not possible, the heap becomes poisoned (out of memory). The cell is never copied with its old pointer.
- Arena bytes do not fill the nursery. A new buffer starts a minor GC first when the arena already holds as many bytes as the nursery can.
- With `gcStress`, each step runs a GC, so each step starts a new buffer. Tests of the tail path must also run with small nurseries (`StringAppendBufferTests`).

`x + s` (a prepend) has no fast path: each step copies the full string.

## Write Barriers and Array Expandos

- Whenever storing a heap-pointer `SmallValue` into an object slot, overflow array, or `SmallValueArrayCell` that may live in old gen, call `ch_check_write_barrier(vm, containerOff, sv)` (in C/AOT/JIT, comparing against `vm->barrierLimit`) or `heap.writeBarrier(container:stored:)` (in Swift). When idle, this records old-to-nursery edges for minor GC; while incremental marking is active (`vm->barrierLimit == 0xFFFFFFF8u`), it also records old-to-old edges so minor GC and Final Remark shade white targets gray.
- `CH_CELL_ARRAY` cells (`ChSmallValueArrayCell` and `ChDoubleArrayCell`) store an optional inline expando `ChObjectCell` offset in their `pad` field (byte offset 12), traced directly by `GC.c`. Always initialize `pad = 0` on fresh array cells and fire `ch_check_write_barrier` when attaching a nursery expando to an old-gen array.

## Dictionary Shape Sweep

Dictionary shapes (`LLP 0003#dictionary-shapes`) are Swift objects outside the cage, one for each object that has one. Both incremental mark-sweep cycles and compacting major GCs reclaim dead dictionary shapes:

- At Initial Mark (or the start of compacting `collectMajor`), `HeapCage` calls `onMajorGCWillScan` (`ShapeTable.beginDictionarySweep`), passes `dictShapeSeen` in `ChGcCtx` (including during minor GCs while incremental marking is active), and calls `onMajorGCDidScan` at Final Remark (or compaction end). If an incremental cycle is aborted early, `onMajorGCDidScan(false)` calls `ShapeTable.cancelDictionarySweep()` without releasing shapes.
- While `ShapeTable.dictionarySweepActive` is true, any dictionary shape newly created (`registerDictionary`) or mutated (`renewDictionaryId`) is immediately marked live so objects promoted or modified mid-marking never lose their dictionary shape.
- `HeapCage.majorGCRequested` triggers an incremental mark-sweep cycle on the next minor GC (or a compacting major GC if incremental GC is disabled). The shape table sets it when the number of dictionary shapes is large.

## Collection Table Memory

The entries and the hash index of a Map or Set are C heap memory (`ChCollTable`, `LLP 0003`), owned by a Swift backing object (`JSMapBacking`, `JSSetBacking`). The cell in the cage is small and holds only the collection id. The GC frees the table of a dead Map or Set when `onUpdateWeakRefs` drops the backing (`JSVM.updateCollectionWeakRefs`), so a dead table stays until a GC runs. A loop that makes many Maps fills the nursery slowly, and without a count of the table memory no GC runs.

- **Count:** `ChVmState.collYoungBytes` is the table memory that tables got since the last GC: `CH_COLL_BYTES_PER_ENTRY` (32) bytes for each entry of new capacity. Each place that grows the entries adds to it: `ch_interp_coll_append` in C (AOT and JIT code call it for growth) and `JSVM.noteCollectionTableGrowth` in Swift. It is an estimate, and the count of a table that is freed before a GC is not removed. Each GC sets it to 0.
- **Minor GC:** Before a new Map or Set gets its cell, `JSVM.collectForCollectionTablePressure` runs a minor GC when the count is above `nurseryCapacityBytes`. So table bytes fill the nursery budget as nursery bytes do. The check is only at these constructors, because a GC is permitted there and a new Map or Set is the sign of a loop that drops tables.
- **Major GC:** A minor GC keeps the table of each Map and Set in the old generation, dead or not. `updateCollectionWeakRefs` records the bytes of the tables that stay (`collectionTableLiveBytes`). When they are above `max(initialOldBytes, collectionTableSoftLimitBytes)` after that minor GC, a compacting major GC frees the dead tables, and the limit becomes two times the live bytes. This is the policy of the old generation and of `ArrayBuffer` bytes (Old-Generation Growth).
- WeakMap, WeakSet, and FinalizationRegistry entries are Swift arrays and have no count.

## Host Finalization and Verification

- `HostStringArena` strings are copied into the managed heap on promotion so transient Swift strings do not pin arena memory across generations. The views of append buffers use the same mechanism (see String Append Buffers).
- Dead `HostObject`, `SharedObject`, and `ArrayBuffer` cells undergo deterministic ARC finalization during sweep.
- Every GC-sensitive runtime, builtin, seam, or AOT change must be verified under `heap.gcStress = true` (forces a minor GC on every allocation).
