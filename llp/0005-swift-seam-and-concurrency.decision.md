# LLP 0005: Swift 6 Zero-Copy Seam and Concurrency Model

**Type:** Decision
**Status:** Active
**Systems:** ChamoisSeam, ChamoisVM, ChamoisCore
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
**Related:** LLP 0000, LLP 0002, LLP 0003, LLP 0008

## Thin OO Facade over the C Core

As VM execution and built-ins migrate from `ChamoisVM` into `CChamoisABI` ([LLP 0000](./0000-chamois.explainer.md#c11-engine-core-with-idiomatic-host-facades)), `ChamoisSeam` and `Chamois` remain the stable, object-oriented Swift public API:
- Public Swift entry points (`JSVM`, `JSHandle`, `JSRecord`, `JSClass`, `JSModuleBuilder`, `JSReadView`, `RootScope`, `LockedJSVM`) must not leak raw `CChamoisABI` cell structs or require callers to manage manual C roots or error codes.
- Internal C migrations must preserve public Swift ergonomics and signatures; Swift-specific language features (`~Copyable` borrow scopes, `KeyPath` bindings, `@dynamicMemberLookup`, `@dynamicCallable`, `throws`, `async`/`await`) stay in Swift as thin, inlinable wrappers over opaque C handles and callbacks.
- JavaScript semantics and runtime behavior should live in `CChamoisABI` rather than `ChamoisSeam` so Swift, C++/JSI, and future Kotlin/JNI facades stay thin and behaviorally identical.

## No Actor for JSVM

`JSVM` is intentionally a non-`Sendable` class rather than a Swift `actor`:
- Making `JSVM` an `actor` would force `await` hops on every synchronous JS evaluation, property read, or C slow-path callback, destroying sub-microsecond seam latencies (9 ns property reads, 45 ns host calls) and breaking synchronous C -> Swift re-entrancy (`NativeFunction`, JSI, `JSClass` accessors).
- Instead, concurrency is opt-in via `JSVMConfiguration.threadSafety`:
  - `.unchecked` (default): zero overhead; Swift 6 non-`Sendable` prevents accidental cross-thread capture at compile time.
  - `.assertSingleThread`: ~1 ns `ch_current_thread_id()` check at VM boundaries, with explicit `bindToCurrentThread()` handoff.
  - `.locked`: allocation-free re-entrant lock (`os_unfair_lock` on Apple, `pthread_mutex_t` on Linux, `SRWLOCK` on Windows) scoped by `VMLockToken: ~Copyable`, wrapped in `LockedJSVM: Sendable` for multi-threaded Swift concurrency.
- Chamois keeps zero mutable global engine state so independent `JSVM` instances scale lock-free across cores.

## Noncopyable Zero-Copy Seam

Zero-copy views into the moving GC cage (`JSReadView`, `RootScope`, `DetachedBufferScope`, `VMLockToken`) must preserve `~Copyable` and `borrowing`/`consuming` annotations so Swift 6 prevents borrowed cage pointers from escaping a stopped VM or surviving past a GC safepoint:
- `DetachedBufferScope` borrows raw Swift byte buffers (`borrowUint8Array`) with zero copy and unconditionally detaches the backing JS `ArrayBuffer` on scope exit.
- `Span<Double>` and `Span<UInt8>` helpers must stay gated with `@available(macOS 26, iOS 26, *)` so the package continues building on macOS 14+ and iOS 17+.
- Never introduce JSON serialization on `JSSeam`, `JSRecord`, or `JSClass` fast paths; `JSClass` direct properties use `@convention(c)` `CH_PIC_FAST_ACCESSOR` callbacks and `JSRecord` writes pre-shaped inline slots directly.

## Receivers of Fast Accessors

`JSClassBuilder.fastProperty` gives C functions for a property. They get the raw pointer of the Swift object, and they cannot check its type. Script code can call them with each object: `Object.setPrototypeOf(other, Gauge.prototype)`, `Object.create(gauge)`, or `Reflect.get(gauge, "level", other)`. Before the check, such a read used the memory of a different object.

So each fast accessor has a check of the class (`FastReceiverCheck`), and `JSVM.fastReceiver` runs it before the first call for a shape. Only then does the property cache get an entry (`CH_PIC_FAST_ACCESSOR`). C code compares only the shape, and one shape is for one Swift class and one prototype (`LLP 0003#shapes-of-swift-objects`). An object that the check does not accept goes to the usual getter or setter of the property, which throws an error with the names of the types. Property descriptors and proxies use this getter and setter too.

An accessor that the host defines with `defineAccessor(fastGetter:)` has no check of the class. The host must give such an accessor only to objects of one class.

## Cross-VM Isolation

Raw 64-bit `JSValue` heap pointers encode 32-bit offsets relative to their owning VM's `HeapCage`. Passing a raw heap `JSValue` across VMs can alias unrelated cells or corrupt GC tracing:
- `HostRoot` (backed by a flat generational slot table with zero weak side tables) and `RegisteredRecordShape` embed `vmId` and trap cross-VM or stale-handle misuse in O(1).
- `JSVMConfiguration(validateForeignValues: true)` validates heap-tagged `JSValue` alignment, cage bounds, and headers on host boundaries. A value holds only an offset, and all cages have the same layout, so built-in objects have the same offsets in all VMs. Because of this, the check is exact only when cages do not share offsets: `CageOffsetRanges` gives the cage of each VM with this option its own range of the 32-bit offsets, above the cages of VMs without the check (which start at offset 0). The address space below the range is reserved, but only page 0 is usable.
  - Six VMs with the default heap sizes can have a range at the same time. A VM that gets no range (more VMs, a very large `maxOldSemiSpaceBytes`, or no address space) starts at offset 0. Then the check finds foreign values only by their cell headers, and `nurseryStart` is staggered per VM.
  - A fork and a VM from a disk snapshot keep the offsets of their source. The check does not separate them from the source or from each other.
- Cross-VM transfers must use `JSTransferValue`, cage-to-cage `clone(val, from:)` (which acquires `.locked` VMs in deterministic ascending `vmId` order to prevent AB-BA deadlocks), zero-copy `transferArrayBuffer` / `transferTypedArray` (detaching the source), or `SharedArrayBuffer` backing boxes with process-wide `Atomics.wait`/`waitAsync`/`notify`.

## Async Promise Bridge

`JSEventLoop`, `JSAsyncPromiseHandle`, `JSModuleBuilder.asyncFunction` / `asyncMethod`, and `LockedJSVM.awaitPromise` / `evaluateAsync` bridge Swift `async`/`await` to JS `Promise` without blocking Swift's cooperative thread pool:
- Background Swift `Task` work posts settlement callbacks back into `JSEventLoop`'s thread-safe queue and wakes the loop via generation-stamped async waiters.
- Host callbacks, timers (`JSTimerScheduler`), `Atomics.waitAsync` pollers, and ES microtasks drain exclusively while holding the VM boundary/lock, preserving single-threaded JS execution semantics.
