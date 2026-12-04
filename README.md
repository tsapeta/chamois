# Chamois

A Swift-native JavaScript engine with ahead-of-time (AOT) bytecode and selective GNU C11 native compilation, inspired by [`expo/ibex3`](https://github.com/expo/ibex3) and designed for zero-copy Swift <-> JS value sharing (including Expo Modules v2 macro ergonomics).

## Architecture

- **`CChamoisABI`** (`DispatchABI.h`, `ChamoisSync.h`, `Dispatch.c`, `JSON.c`, `Sync.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C computed-goto bytecode interpreter, native C11 NEON `JSON.parse`/`JSON.stringify`, allocation-free re-entrant `os_unfair_lock` concurrency primitives, and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC (bump-allocated nursery, semi-space old gen, write barriers, `HostArena` string copy-on-promotion, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA and verifier.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `VMSafety`, `SlowPaths`, `Builtins`, `BuiltinsExtra`, `BuiltinsCollections`, `JSONBuiltin`, `JSIPrimitives`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for properties and globals, `PackedDouble` arrays, all 11 `TypedArray`s (`Int8Array` through `BigUint64Array`), `DataView`, `BigInt`, `Symbol`, `Map`/`Set`/`WeakMap`/`WeakSet`, `Proxy`/`Reflect`, `Promise` + microtask queue, generators (`function*`), `async`/`await`, async iteration (`for await`, `async function*`, `Array.fromAsync`), deterministic fuel budgets, flat generational `HostRoot` table (zero weak side tables), opt-in concurrency and cross-runtime safeguards (`JSVMConfiguration`), and transparent mixed-mode AOT + interpreter execution.
- **`ChamoisJSI`** (opt-in via `CHAMOIS_ENABLE_JSI=1`):
  - Optional C++ `facebook::jsi::Runtime` adapter (`ChamoisJSIRuntime`) and `ChamoisJSIBridge` C ABI for React Native and Expo Modules v2, with 2-way set-associative property lookup/transition caches, zero-copy `ArrayBuffer` interop, and a 108-test `chamois-jsi-tests` suite.
- **`ChamoisSeam`** (`JSSeam`, `JSClass`, `JSModule`):
  - Unified Swift class -> JS prototype chain (`vm.registerClass(Dog.self, inherits: Animal.self)`): real prototype inheritance, `instanceof`, JS `class MyDog extends Dog { constructor(...) { super(...); } }`, KeyPath-backed and direct `@convention(c)` fast C-ABI live Swift properties (`CH_PIC_FAST_ACCESSOR`), GC-tracked 1:1 `===` identity preservation, and lazy expando properties on Swift instances.
  - Pre-registered `JSRecord` shapes (`borrowing` slot writers, realm-checked via `vmId`) for O(1) Swift struct <-> JS object materialization and extraction with no JSON serialization.
  - Swift 6 non-copyable (`~Copyable`) zero-copy seam types: `JSReadView` (with `@available(macOS 26, iOS 26, *)` `Span<Double>` / `Span<UInt8>` views), `RootScope`, `DetachedBufferScope` (including zero-copy `borrowUint8Array` with automatic detachment on scope exit), `VMLockToken`, typed `JSModuleBuilder` thunks, and `@dynamicMemberLookup` / `@dynamicCallable` `JSHandle`.
- **`ChamoisCompile`**: Zero-dependency pure-Swift JS lexer, recursive-descent parser, lexical upvalue resolver (unboxed direct upvalues for read-only captures, boxed `ChUpvalCell` only for mutated captures), and bytecode compiler.
- **`ChamoisAOT`** (`AOTEmitter`, `AllocLoopOpt`, `LoopOpt`, `FastLeaf`, `ClangAOTDriver`): Bytecode -> GNU C11 emitter (strict-aliasing clean via `memcpy`, `__restrict` pointers, `-ffp-contract=off -fno-fast-math`, inline C nursery allocators, 256-entry `ByVal` string-key caches, fused object/array/closure literal allocation, allocating-loop versioning with LICM and scalar promotion, speculative `always_inline` leaf inlining with nursery rollback, `int64_t` / NEON loop specialization, fused-shape property dispatch, and transparent mixed-mode AOT/interpreter calls) + Clang driver.

## Thread Safety & Cross-Runtime Value Passing

- **Parallel independent VMs:** Chamois holds zero mutable global state in Swift or C. Separate `JSVM` instances execute concurrently on different threads with no locking, and can share immutable `BytecodeModule` and `CompiledAOTLibrary` (`@unchecked Sendable`) artifacts.
- **Opt-in single-VM concurrency (`JSVMConfiguration`):**
  - `.unchecked` (default): Zero synchronization overhead. `JSVM` is intentionally non-`Sendable` so Swift 6 catches accidental cross-thread capture at compile time.
  - `.assertSingleThread`: Verifies `pthread_self()` on every VM boundary entry (~1 ns, no lock). Call `vm.bindToCurrentThread()` during explicit thread handoffs.
  - `.locked`: Serializes all VM boundary entries (including `withReadView`, `withRootScope`, and `withDetachedBuffers`) with an allocation-free re-entrant `os_unfair_lock` (`VMLockToken: ~Copyable`, zero ARC retain/release), allowing JS -> Swift `NativeFunction` callbacks to re-enter the VM without deadlocking. Wrap a `.locked` VM in `LockedJSVM` (`Sendable`) for multi-threaded Swift concurrency access via `withVM { vm in ... }`.
- **Cross-runtime value safeguards:** Raw 64-bit `JSValue` heap pointers store 32-bit offsets relative to their owning VM's `HeapCage`. Passing a raw heap `JSValue` from `vmA` into `vmB` can alias offsets, corrupt GC tracing, or read out of bounds.
  - `HostRoot` and `RegisteredRecordShape` always embed `vmId` (and `HostRoot` uses a flat generational slot table) to trap cross-VM or stale-handle misuse in O(1).
  - Enabling `JSVMConfiguration(validateForeignValues: true)` validates heap-tagged `JSValue` alignment, live cage bounds, header kind, and metadata on Swift <-> VM boundaries (and staggers `nurseryStart` per VM).
  - Transfer values safely across runtimes using `JSTransferValue` (`exportTransferValue` / `importTransferValue`), direct cage-to-cage `vmB.clone(val, from: vmA)` (with deterministic `vmId`-ordered locking to avoid AB-BA deadlocks), or zero-copy `vmB.transferArrayBuffer(ab, from: vmA)` / `vmB.transferTypedArray(ta, from: vmA)` (transfers the `ExternalBufferBox` with zero `memcpy` and immediately detaches the source buffer).

## Building & Testing

```bash
# Unit tests (interpreter, C11 AOT with Clang UBSan, and gcStress)
swift test

# Benchmarks (release mode)
swift run -c release chamois-bench
swift run -c release chamois-bench --ibex3 --median
swift run -c release chamois-bench --json
swift run -c release chamois-bench --app-seam
```

## Test262 Conformance Suite

Fetch a pinned checkout of `tc39/test262` into `.test262/` (git-ignored) and run the parallel `chamois-test262` runner:

```bash
# 1. Clone pinned tc39/test262 into .test262/ (one-time setup)
./scripts/fetch-test262.sh

# 2. Run the default suites (built-ins/JSON, language/types, built-ins/Math)
swift run -c release chamois-test262

# 3. Run specific suites, filter by path, or inspect failing tests
swift run -c release chamois-test262 \
  --suite built-ins/JSON \
  --suite language/types \
  --suite built-ins/Math \
  --suite language/statements \
  --suite language/expressions \
  --failures 20

swift run -c release chamois-test262 --suite built-ins/JSON --filter parse --samples 15
```

Runner options: `--suite <path>` (repeatable), `--filter <substring>`, `--failures <n>` (top clustered failure reasons), `--samples <n>` (sample failing test paths), `--aot` (compile each test via C11 AOT), `--fuel <n>` (per-test instruction budget, default `5000000`), and `--root <dir>` (default `.test262`).

### Conformance Summary

Measured in `-c release` against pinned `tc39/test262` commit `44cb9212` (default fuel `5,000,000`). Pass rate is `pass / (pass + fail)`; skipped tests are `flags: [module]` tests only.

- **Default 3 suites** (`built-ins/JSON`, `language/types`, `built-ins/Math`): **593 / 606 (97.9%)**
- **5-suite core benchmark** (`built-ins/JSON`, `language/types`, `built-ins/Math`, `language/statements`, `language/expressions`): **19,260 / 21,072 (91.4%)**
- **All 66 surveyed suites below**: **35,087 / 40,090 (87.5%)**

#### Built-ins Suites (42 suites)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `built-ins/parseFloat` | 54 | 0 | 0 | 100.0% |
| `built-ins/isNaN` | 15 | 0 | 0 | 100.0% |
| `built-ins/isFinite` | 15 | 0 | 0 | 100.0% |
| `built-ins/Infinity` | 6 | 0 | 0 | 100.0% |
| `built-ins/NaN` | 6 | 0 | 0 | 100.0% |
| `built-ins/MapIteratorPrototype` | 11 | 0 | 0 | 100.0% |
| `built-ins/SetIteratorPrototype` | 11 | 0 | 0 | 100.0% |
| `built-ins/Set` | 381 | 2 | 0 | 99.5% |
| `built-ins/Math` | 325 | 2 | 0 | 99.4% |
| `built-ins/Reflect` | 152 | 1 | 0 | 99.3% |
| `built-ins/Map` | 202 | 2 | 0 | 99.0% |
| `built-ins/Date` | 599 | 11 | 0 | 98.2% |
| `built-ins/parseInt` | 54 | 1 | 0 | 98.2% |
| `built-ins/Boolean` | 50 | 1 | 0 | 98.0% |
| `built-ins/Number` | 330 | 10 | 0 | 97.1% |
| `built-ins/JSON` | 160 | 6 | 0 | 96.4% |
| `built-ins/Object` | 3,259 | 152 | 0 | 95.5% |
| `built-ins/BigInt` | 71 | 6 | 0 | 92.2% |
| `built-ins/AsyncFromSyncIteratorPrototype` | 35 | 3 | 0 | 92.1% |
| `built-ins/AggregateError` | 23 | 2 | 0 | 92.0% |
| `built-ins/TypedArray` | 1,328 | 125 | 0 | 91.4% |
| `built-ins/WeakSet` | 75 | 10 | 0 | 88.2% |
| `built-ins/String` | 1,054 | 169 | 0 | 86.2% |
| `built-ins/NativeErrors` | 81 | 13 | 0 | 86.2% |
| `built-ins/global` | 25 | 4 | 0 | 86.2% |
| `built-ins/Array` | 2,638 | 446 | 0 | 85.5% |
| `built-ins/Promise` | 618 | 114 | 0 | 84.4% |
| `built-ins/Function` | 421 | 88 | 0 | 82.7% |
| `built-ins/DataView` | 460 | 100 | 0 | 82.1% |
| `built-ins/Proxy` | 254 | 56 | 1 | 81.9% |
| `built-ins/ArrayBuffer` | 181 | 40 | 0 | 81.9% |
| `built-ins/Symbol` | 77 | 21 | 0 | 78.6% |
| `built-ins/TypedArrayConstructors` | 580 | 164 | 0 | 78.0% |
| `built-ins/GeneratorPrototype` | 47 | 14 | 0 | 77.0% |
| `built-ins/WeakMap` | 102 | 39 | 0 | 72.3% |
| `built-ins/AsyncGeneratorPrototype` | 31 | 17 | 0 | 64.6% |
| `built-ins/undefined` | 5 | 3 | 0 | 62.5% |
| `built-ins/Error` | 41 | 52 | 0 | 44.1% |
| `built-ins/ThrowTypeError` | 5 | 9 | 0 | 35.7% |
| `built-ins/RegExp` | 596 | 1,283 | 0 | 31.7% |
| `built-ins/Uint8Array` | 8 | 62 | 0 | 11.4% |
| `built-ins/AsyncIteratorPrototype` | 0 | 13 | 0 | 0.0% |
| **Built-ins Subtotal** | **14,386** | **3,041** | **1** | **82.6%** |

#### Language Suites (24 suites)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `language/punctuators` | 11 | 0 | 0 | 100.0% |
| `language/source-text` | 1 | 0 | 0 | 100.0% |
| `language/identifiers` | 268 | 0 | 0 | 100.0% |
| `language/asi` | 102 | 0 | 0 | 100.0% |
| `language/keywords` | 25 | 0 | 0 | 100.0% |
| `language/reserved-words` | 26 | 0 | 1 | 100.0% |
| `language/white-space` | 67 | 0 | 0 | 100.0% |
| `language/future-reserved-words` | 55 | 0 | 0 | 100.0% |
| `language/statementList` | 80 | 0 | 0 | 100.0% |
| `language/comments` | 50 | 1 | 1 | 98.0% |
| `language/function-code` | 212 | 5 | 0 | 97.7% |
| `language/types` | 108 | 5 | 0 | 95.6% |
| `language/statements` | 8,715 | 664 | 20 | 92.9% |
| `language/rest-parameters` | 10 | 1 | 0 | 90.9% |
| `language/directive-prologue` | 56 | 6 | 0 | 90.3% |
| `language/expressions` | 9,952 | 1,135 | 69 | 89.8% |
| `language/destructuring` | 17 | 2 | 0 | 89.5% |
| `language/block-scope` | 129 | 16 | 0 | 89.0% |
| `language/literals` | 473 | 63 | 0 | 88.2% |
| `language/arguments-object` | 231 | 32 | 0 | 87.8% |
| `language/computed-property-names` | 41 | 7 | 0 | 85.4% |
| `language/line-terminators` | 34 | 7 | 0 | 82.9% |
| `language/global-code` | 30 | 12 | 0 | 71.4% |
| `language/identifier-resolution` | 8 | 6 | 0 | 57.1% |
| **Language Subtotal** | **20,701** | **1,962** | **91** | **91.3%** |

*(Remaining failures across the 66 suites are concentrated in `RegExp` built-ins, `with` statements, dynamic `import()` / `import.meta`, `$262.createRealm`, and `SharedArrayBuffer`.)*
