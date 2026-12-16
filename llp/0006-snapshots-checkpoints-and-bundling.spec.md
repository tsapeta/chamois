# LLP 0006: Snapshots, Checkpoints, Fork, and Standalone Bundling

**Type:** Spec
**Status:** Active
**Systems:** ChamoisCore, ChamoisVM, ChamoisNode, ChamoisCLI
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
**Related:** LLP 0000, LLP 0001, LLP 0002, LLP 0003, LLP 0004, LLP 0007

## In-Memory Checkpoints, Rollback, and Fork

`Sources/ChamoisVM/SnapshotState.swift` implements microsecond `VMCheckpoint` (`checkpoint()`, `rollback(to:)`, and `fork()`) on top of the page-aligned 32-bit offset heap cage (`LLP 0002`):
- **Quiescent boundary only:** `checkpoint()` and `rollback(to:)` reject calls when JS call frames are active (`statePtr.pointee.fp != nil`) and enforce `vmId` ownership on `rollback(to:)`.
- **Copy-on-Write old gen:** `checkpoint()` calls `collectMajorGC()`, which aborts any in-progress incremental mark-sweep cycle (`LLP 0002#incremental-mark-sweep-old-generation`), compacts live objects contiguously into old gen with zero `CH_CELL_FREE` spans, and captures the page-aligned `[oldFromStart ..< oldPtr)` slice via `ch_vm_remap_cow` (zero pointer swizzling because all cage references are 32-bit offsets).
- **VM-private state isolation:** Forked and rolled-back VMs must deep-clone every mutable side table (shapes, atoms, globals, collections, external `ArrayBuffer` copies, `Symbol` registry, timers, `WeakRef`/finalizer tables, module loader caches, per-VM `ChLitObjCache` arrays, and uncompiled lazy function source buffers) and strip VM-private JIT code pointers (`LLP 0004`) so forks execute concurrently with zero shared mutable state.

## Disk Snapshots (`.chsnap` v1)

`Sources/ChamoisVM/SnapshotFormat.swift` serializes a quiescent, major-GC-compacted `JSVM` into a 128-byte-header + 9-section (plus one optional section) + page-aligned cage image file verified by `ch_sha256` and a deterministic 64-bit `abiFingerprint`:
- **No process-local pointers on disk:** Before writing `[oldFromStart ..< oldPtr)`, `HeapCage.copyOldGenImageForDisk` scrubs `ChArrayBufferCell.data` and relocated `ChStringExternalCell.ptr` to zero. On restore, `HeapCage.restoreFromDiskSnapshot` rebinds inline and external `ArrayBuffer` pointers and patches `.chbc`-backed `CH_CELL_STRING_EXT` pointers against the restored `MappedBytecodeImage.utf8BlobBytesPtr`.
- **External string promotion:** During `serializeSnapshot`, any `CH_CELL_STRING_EXT` cell at or below `inlineExternalStringsUpToBytes` (default 4 KiB) or not backed by a mapped `.chbc` image is flagged with `CH_FLAG_HOST_ARENA` and promoted inline by one `collectMajorGC()` pass (`GC.c`), keeping CoW pages clean on restore. This is the only case of an old-gen cell with that flag. Its bytes are not in the host arena (`arenaId` is 0), so when the inline copy does not fit, `GC.c` copies the cell unchanged and the writer reports `SnapshotError.unrelocatableExternalString`.
- **Heap layout of a restored VM:** The writer runs one more major GC when the image is in semi-space B, so the image is always in semi-space A. `HeapCage.init(snapshotNurseryStart:oldFromStart:oldSemiSpaceBytes:maxOldSemiSpaceBytes:)` puts the nursery below the `oldFromStart` of the header and semi-space A at that offset, and it reserves `SnapshotLoadOptions.maxOldSemiSpaceBytes` for each semi-space. So a restored VM has the nursery size of the saved VM and an old generation that grows (`LLP 0002#old-generation-growth`). When `oldFromStart` is not on a page boundary of the host, the old generation has a fixed size.
- **Dictionary shapes:** The shapes section ends with the dictionary shapes (`LLP 0003#dictionary-shapes`): the ids, the entries in insertion order, the free slots, and the size of the id table. `ShapeTable.Snapshot.decode` builds the hash index of each shape again and refuses ids that share an index of the id table.
- **Source positions:** The optional section `secDebugInfo` holds the source positions and the code addresses of the in-memory modules. A mapped module has them in its `.chbc` image. A reader ignores a section tag that it does not know, and a file without the section restores with function names only in `Error.stack`.
- **Dynamic code, literal buffers, and lazy functions:** The file does not hold the `eval` compiler or the configuration (`SnapshotLoadOptions.configuration` gives `allowsDynamicCode`, and the host sets `JSVM.dynamicCodeCompiler`). In-memory modules embedded in `.chsnap` serialize their constant literal buffer tables (`LLP 0007#constant-literal-buffers`) and optional `lazySource` / `LazyFunctionDesc` metadata (`LLP 0007#lazy-dev-function-compilation`) so uncompiled lazy functions remain deferred across snapshot restore and compile on first call.
- **State-evolution rule:** Whenever adding a new persistent field, intrinsic root, shape cache, or side table to `JSVM`, update both `SnapshotState.swift` (`VMCheckpoint`) and `SnapshotFormat.swift` (`.chsnap` v1 + `abiFingerprint`) in the same commit so rollback, fork, and disk restore never drop or alias state.

## Stateless Snapshot Keys and Module Namespaces

`JSVM.init` eagerly initializes `ensureBoundFunctionSupport()` and the 8 shared module-namespace Proxy traps (`installModuleNamespaceTraps()`) and records `builtinNativeCount`:
- **Deterministic native rebinding:** `serializeSnapshot` audits every live `CH_CELL_NATIVE_FN` and `CH_CELL_ACCESSOR` in compacted old gen. Core builtins (`id < builtinNativeCount`) restore in O(1) from the process-wide `BuiltinNativeTable`. Host, Web/timer, CLI, and `ChamoisNode` functions registered with a symbolic `snapshotKey` rebind through `SnapshotHostBinder`. Unkeyed live dynamic functions and arbitrary Swift/JSI host objects are rejected cleanly with `SnapshotError`.
- **Stateless `snapshotKey` invariant:** Any native function registered with a `snapshotKey` MUST be stateless with respect to Swift captures: never capture `HostRoot` handles, per-VM boxes, or mutable Swift collections in its closure. Store mutable state on the JS heap (reachable via `this`, `vm.getGlobal(...)`, or internal non-enumerable globals) so restored VMs behave identically to the original VM across process boundaries.
- **Snapshot-safe module namespaces:** `JSVM.buildStaticModuleNamespace` stores ESM live getters, CommonJS `module` objects, JSON exports, and `ChamoisNode` built-in exports as plain JS heap cells paired with the 8 shared builtin Proxy traps (zero dynamic per-module Swift closures), so multi-file ESM/CJS/TSX/`node_modules`/`node:*` graphs snapshot cleanly across processes and in `chamois build --snapshot`.

## Cross-Platform Standalone Bundling

`chamois build` (`Sources/ChamoisCLI/StandaloneBuilder.swift`) embeds compiled bytecode (scripts, ES modules, CommonJS wrappers, JSON, and resolved `node_modules` graphs with per-module `resolvedSpecifiers` maps), optional AOT libraries (`--aot`), or a pre-warmed `.chsnap` v1 heap snapshot (`--snapshot`, bundle flag bit 2, restoring warmed heap state and invoking exported `main`/`default` or `globalThis.main` with live `Chamois.args`) directly into a copy of the `chamois` executable:
- **macOS:** injects a dedicated `__CHAMOIS,__bundle` Mach-O segment when the stub has enough header padding (such as under `CHAMOIS_FAST_BUILD=1` with `-headerpad 0x400`), or falls back cleanly to an 8-byte-aligned `CHMBTAIL` overlay inside `__LINKEDIT` right before `LC_CODE_SIGNATURE` when built without `-headerpad`, then strips local debug symbols and ad-hoc signs the binary.
- **Linux and Windows:** appends an 8-byte-aligned payload followed by a 16-byte trailer (`[uint64_le payloadLen]["CHMBTAIL"]`), read directly from the executable on launch.
- **External Node built-ins:** `StandaloneBuilder` skips specifiers recognized by `NodeBuiltins.canonicalModuleName(for:)` during static graph discovery so bundled binaries resolve `node:*` and bare built-ins against the runtime's `ChamoisNode` registry at launch.
