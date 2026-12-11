<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/chamois-banner-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/chamois-banner-light.svg">
    <img alt="Chamois: Swift-Native JavaScript Engine" src="assets/chamois-banner-dark.svg" width="100%">
  </picture>
</p>

<p align="center">
  <strong>Zero-JIT, Swift-native JavaScript engine with ahead-of-time bytecode, selective GNU C11 native compilation, and zero-copy Swift interop.</strong>
</p>

Inspired by [`expo/ibex3`](https://github.com/expo/ibex3) and built for Swift 6 (macOS 14+ / iOS 17+), React Native, and Expo Modules v2 macro ergonomics.

## Why Chamois?

- **AOT-native speed with zero JIT:** Compiles JavaScript to register bytecode and selective GNU C11 native modules (counted-loop specialization, ARM64 NEON vectorization, speculative leaf inlining, and native C11 NEON `JSON.parse`/`JSON.stringify`). Ranks #1 across all 16 `expo/ibex3` workloads and 6 realistic application benchmarks against Bun (JSC FTL), Node.js (V8), Static Hermes, and Hermes, with no JIT entitlements required on iOS.
- **Zero-copy Swift 6 <-> JS seam:** Share pre-shaped `JSRecord` structs, Swift classes with real JS prototype chains and `extends`, and raw binary buffers (`JSReadView` / `DetachedBufferScope` using Swift 6 `~Copyable` lifetime enforcement) with no JSON serialization. Direct `@convention(c)` Swift property reads run in 9 ns (4 ns writes), and passing a 1 MiB Swift buffer into AOT JS takes 9,190 ns.
- **98.9% Test262 conformance:** 42,638 / 43,103 passing across 91 `built-ins/*` and `language/*` suites (83 suites at 100.0%), covering ES2025/ES2026 features including `Iterator` helpers, `Uint8Array` Base64/Hex, `Float16`, `DisposableStack`, `ShadowRealm`, `WeakRef`/`FinalizationRegistry`, `Proxy`, `BigInt`, `Atomics`, and ES modules.
- **Opt-in React Native & Expo JSI adapter:** Enable `ChamoisJSI` (`CHAMOIS_ENABLE_JSI=1`) for a C++ `facebook::jsi::Runtime` implementation with set-associative property caches, zero-copy `ArrayBuffer` interop, and a 108-test JSI compliance suite.
- **Predictable, embeddable runtime:** Zero mutable global state for lock-free multi-VM parallelism, opt-in re-entrant `os_unfair_lock` synchronization (`LockedJSVM`), deterministic instruction fuel budgets, cross-VM value validation and zero-copy `ArrayBuffer` transfer, and Clang UBSan + `gcStress` test coverage.

## Architecture

- **`CChamoisABI`** (`DispatchABI.h`, `ChamoisSync.h`, `Dispatch.c`, `JSON.c`, `Sync.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C bytecode interpreter (`preserve_none` + `musttail` tail-call dispatch on Clang arm64/x86_64 with computed-goto fallback, `preserve_most` slow-path trampolines), native C11 NEON `JSON.parse`/`JSON.stringify`, allocation-free re-entrant `os_unfair_lock` concurrency primitives, and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`, `JSRegExp`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC (bump-allocated nursery, semi-space old gen, write barriers, `HostArena` string copy-on-promotion, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA, verifier, and ECMA-262 RegExp flag/pattern validator and translator.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `VMSafety`, `SlowPaths`, `Builtins`, `BuiltinsExtra`, `BuiltinsCollections`, `BuiltinsES2025`, `BuiltinsAtomics`, `BuiltinsShadowRealm`, `RealmSupport`, `RegExpBuiltin`, `Uint8ArrayBase64Hex`, `IteratorHelpers`, `JSONBuiltin`, `JSIPrimitives`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for properties and globals, `PackedDouble` arrays, resizable/immutable `ArrayBuffer` and `SharedArrayBuffer`, `Atomics` (seq-cst C11 atomics, `wait`/`waitAsync`/`notify`, `pause`), all 11 `TypedArray`s (`Int8Array` through `BigUint64Array`), ES2025 `Uint8Array` Base64/Hex, `DataView` (including ES2025 `Float16`), `BigInt`, `Symbol`, `Map`/`Set`/`WeakMap`/`WeakSet` (including Symbol weak keys and `getOrInsert`/`getOrInsertComputed`), `WeakRef`/`FinalizationRegistry`, `Proxy`/`Reflect`, `Promise` + microtask queue (`allKeyed`/`allSettledKeyed`), `RegExp` (named capture groups, `/d` indices, `/v` unicodeSets, `RegExp.escape`), lossless WTF-8 `String`, `Error.isError`/`cause`/`Error.prototype.stack` accessor, `SuppressedError`, `DisposableStack`/`AsyncDisposableStack`, ES2025/ES2026 `Iterator` helpers (`from`, `concat`, `zip`, `zipKeyed`, `chunks`, `windows`, `map`, `filter`, `take`, `drop`, `flatMap`, `reduce`, `toArray`, `forEach`, `some`, `every`, `find`, `join`, `includes`), multi-realm execution and `ShadowRealm`, `AbstractModuleSource`, ES modules + dynamic `import()`, generators (`function*`), `async`/`await`, async iteration (`for await`, `async function*`, `Array.fromAsync`), deterministic fuel budgets, flat generational `HostRoot` table (zero weak side tables), opt-in concurrency and cross-runtime safeguards (`JSVMConfiguration`), and transparent mixed-mode AOT + interpreter execution.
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

# Opt-in Swift Testing benchmark suite (release mode, Expo-style 50 ms calibrated samples)
CHAMOIS_BENCHMARK=1 swift test -c release --filter ChamoisBenchmarks

# Standalone CLI benchmark runners (release mode)
swift run -c release chamois-bench
swift run -c release chamois-bench --ibex3 --median
swift run -c release chamois-bench --json
swift run -c release chamois-bench --app-seam
```

## Benchmarks

All numbers below were measured on Apple Silicon (arm64 macOS) in `-c release` with interactive P-core QoS scheduling, reporting the median of 7 calibrated 50 ms samples (5 samples for `j7-u8-16m`) in nanoseconds (`ns`). Competitor baselines were measured on the same machine under identical interactive QoS using Bun `1.4.5` (JavaScriptCore FTL), Node.js `v26.13.1` (V8 14.6 TurboFan), Static Hermes (`shermes -O`), and Hermes.

### Exact `expo/ibex3` Suite (16 Workloads)

| Workload | Chamois C11 AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Hermes | Chamois Interp |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `j1-1shape` | **75,649 ns** | 116,517 ns | 92,992 ns | 811,112 ns | 1,492,307 ns | 1,737,871 ns |
| `j1-2shape` | **89,069 ns** | 133,208 ns | 114,958 ns | 2,216,666 ns | 1,869,998 ns | 1,990,693 ns |
| `j1-4shape` | **96,162 ns** | 161,000 ns | 168,667 ns | 2,200,003 ns | 1,877,777 ns | 2,228,731 ns |
| `j3-json-1m` | **494,971 ns** | 687,333 ns | 1,410,250 ns | 2,444,447 ns | 2,355,553 ns | 482,933 ns |
| `j4-schema` | **432,024 ns** | 695,361 ns | 1,363,431 ns | 3,203,703 ns | 4,142,860 ns | 4,433,148 ns |
| `j7-u8-16m` | **380,940 ns** | 4,281,667 ns | 6,813,445 ns | 220,333,312 ns | 220,000,000 ns | 73,878,042 ns |
| `m-loop` | **65,631 ns** | 218,028 ns | 268,194 ns | 622,222 ns | 4,333,330 ns | 4,363,110 ns |
| `m-call0` | **33 ns** | 217,083 ns | 285,889 ns | 3,431,374 ns | 5,388,892 ns | 8,451,858 ns |
| `m-call1` | **65,526 ns** | 219,208 ns | 283,417 ns | 4,285,714 ns | 6,266,667 ns | 9,944,708 ns |
| `m-call3` | **65,611 ns** | 220,653 ns | 274,680 ns | 4,555,556 ns | 6,555,563 ns | 10,654,333 ns |
| `m-call-method` | **38 ns** | 223,472 ns | 288,861 ns | 5,138,887 ns | 6,266,667 ns | 9,575,542 ns |
| `m-alloc-obj0` | **645,851 ns** | 2,604,167 ns | 4,880,611 ns | 3,529,412 ns | 7,185,190 ns | 6,502,655 ns |
| `m-alloc-obj4` | **1,283,876 ns** | 2,407,583 ns | 4,937,986 ns | 9,190,485 ns | 16,666,667 ns | 22,229,084 ns |
| `m-alloc-arr4` | **1,520,755 ns** | 3,185,792 ns | 5,791,319 ns | 11,600,009 ns | 14,916,672 ns | 23,053,729 ns |
| `m-alloc-closure` | **944,385 ns** | 3,649,958 ns | 6,851,528 ns | 8,523,813 ns | 13,933,329 ns | 19,901,229 ns |
| `m-alloc-concat` | **675,084 ns** | 2,258,264 ns | 903,222 ns | 13,933,329 ns | 17,083,328 ns | 14,432,819 ns |

### Realistic Application JS Suite (6 Workloads)

| Workload | Description | Chamois C11 AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Chamois Interp |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `r1-fib30` | Recursive numeric compute (`fib(30)`) | **1,108,510 ns** | 2,921,551 ns | 4,364,898 ns | 15,666,688 ns | 22,901,354 ns |
| `r2-u8-frame-sum` | 4 MiB global `Uint8Array` checksum | **35,267 ns** | 1,031,553 ns | 1,094,820 ns | 64,000,000 ns | 25,457,583 ns |
| `r3-json-api-feed` | 2,048-row JSON parse + filter + stringify | **204,082 ns** | 225,439 ns | 550,298 ns | 765,624 ns | 213,448 ns |
| `r4-particle-energy` | 8k polymorphic 3D particle energy pass | **105,929 ns** | 173,550 ns | 154,574 ns | 2,888,889 ns | 2,284,546 ns |
| `r5-config-validator` | 5k nested DTO schema validations | **296,667 ns** | 548,282 ns | 1,058,336 ns | 2,499,994 ns | 3,038,432 ns |
| `r6-bitwise-hash` | 1M FNV-like integer mixing loop | **444,145 ns** | 480,481 ns | 480,469 ns | 6,624,992 ns | 9,449,958 ns |

### Swift <-> JS Zero-Copy Seam Suite (`Tests/ChamoisBenchmarks`)

| Scenario | Median | Min |
| :--- | ---: | ---: |
| `host-fn: noop` (JS -> Swift raw native call) | 45 ns | 44 ns |
| `host-fn: add two Ints` (JS -> Swift typed thunk) | 52 ns | 50 ns |
| `host-fn: concat two strings` (JS -> Swift typed thunk) | 115 ns | 111 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR read` (2 Swift properties) | 9 ns | 9 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR write` (1 Swift property) | 4 ns | 4 ns |
| `JSRecord: 1,000-row Swift -> JS zero-copy + AOT sum` | 116,042 ns | 112,631 ns |
| `DetachedBufferScope: 1 MiB zero-copy Swift -> JS AOT sum` | 9,190 ns | 9,149 ns |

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

Runner options: `--suite <path>` (repeatable), `--filter <substring>`, `--failures <n>` (top clustered failure reasons), `--samples <n>` (sample failing test paths), `--aot` (compile each test via C11 AOT), `--fuel <n>` (per-test instruction budget, default `80000000`), and `--root <dir>` (default `.test262`).

### Conformance Summary

Measured in `-c release` against pinned `tc39/test262` commit `44cb9212` across all 91 non-`Temporal` / non-`Intl` `built-ins/*` and `language/*` suites with zero skips (`pass / total`):

- **Default 3 suites** (`built-ins/JSON`, `language/types`, `built-ins/Math`): **606 / 606 (100.0%)**
- **5-suite core benchmark** (`built-ins/JSON`, `language/types`, `built-ins/Math`, `language/statements`, `language/expressions`): **20,976 / 21,161 (99.1%)**
- **All 91 suites below (83 at 100.0%)**: **42,638 / 43,103 (98.9%)**

#### Built-ins Suites (63 suites: 59 at 100.0%)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `built-ins/Object` | 3,411 | 0 | 0 | 100.0% |
| `built-ins/Array` | 3,084 | 0 | 0 | 100.0% |
| `built-ins/TypedArray` | 1,453 | 0 | 0 | 100.0% |
| `built-ins/TypedArrayConstructors` | 744 | 0 | 0 | 100.0% |
| `built-ins/Promise` | 732 | 0 | 0 | 100.0% |
| `built-ins/Iterator` | 684 | 0 | 0 | 100.0% |
| `built-ins/DataView` | 560 | 0 | 0 | 100.0% |
| `built-ins/Function` | 509 | 0 | 0 | 100.0% |
| `built-ins/Set` | 383 | 0 | 0 | 100.0% |
| `built-ins/Number` | 340 | 0 | 0 | 100.0% |
| `built-ins/Math` | 327 | 0 | 0 | 100.0% |
| `built-ins/Proxy` | 311 | 0 | 0 | 100.0% |
| `built-ins/ArrayBuffer` | 221 | 0 | 0 | 100.0% |
| `built-ins/Map` | 204 | 0 | 0 | 100.0% |
| `built-ins/JSON` | 166 | 0 | 0 | 100.0% |
| `built-ins/Reflect` | 153 | 0 | 0 | 100.0% |
| `built-ins/WeakMap` | 141 | 0 | 0 | 100.0% |
| `built-ins/AsyncDisposableStack` | 104 | 0 | 0 | 100.0% |
| `built-ins/SharedArrayBuffer` | 104 | 0 | 0 | 100.0% |
| `built-ins/Symbol` | 98 | 0 | 0 | 100.0% |
| `built-ins/NativeErrors` | 94 | 0 | 0 | 100.0% |
| `built-ins/DisposableStack` | 93 | 0 | 0 | 100.0% |
| `built-ins/Error` | 93 | 0 | 0 | 100.0% |
| `built-ins/WeakSet` | 85 | 0 | 0 | 100.0% |
| `built-ins/BigInt` | 77 | 0 | 0 | 100.0% |
| `built-ins/Uint8Array` | 70 | 0 | 0 | 100.0% |
| `built-ins/ShadowRealm` | 64 | 0 | 0 | 100.0% |
| `built-ins/GeneratorPrototype` | 61 | 0 | 0 | 100.0% |
| `built-ins/decodeURIComponent` | 56 | 0 | 0 | 100.0% |
| `built-ins/decodeURI` | 55 | 0 | 0 | 100.0% |
| `built-ins/parseInt` | 55 | 0 | 0 | 100.0% |
| `built-ins/parseFloat` | 54 | 0 | 0 | 100.0% |
| `built-ins/Boolean` | 51 | 0 | 0 | 100.0% |
| `built-ins/AsyncGeneratorPrototype` | 48 | 0 | 0 | 100.0% |
| `built-ins/FinalizationRegistry` | 47 | 0 | 0 | 100.0% |
| `built-ins/AsyncFromSyncIteratorPrototype` | 38 | 0 | 0 | 100.0% |
| `built-ins/encodeURI` | 31 | 0 | 0 | 100.0% |
| `built-ins/encodeURIComponent` | 31 | 0 | 0 | 100.0% |
| `built-ins/global` | 29 | 0 | 0 | 100.0% |
| `built-ins/WeakRef` | 29 | 0 | 0 | 100.0% |
| `built-ins/ArrayIteratorPrototype` | 28 | 0 | 0 | 100.0% |
| `built-ins/AggregateError` | 25 | 0 | 0 | 100.0% |
| `built-ins/AsyncGeneratorFunction` | 23 | 0 | 0 | 100.0% |
| `built-ins/GeneratorFunction` | 23 | 0 | 0 | 100.0% |
| `built-ins/SuppressedError` | 22 | 0 | 0 | 100.0% |
| `built-ins/AsyncFunction` | 18 | 0 | 0 | 100.0% |
| `built-ins/RegExpStringIteratorPrototype` | 17 | 0 | 0 | 100.0% |
| `built-ins/isFinite` | 15 | 0 | 0 | 100.0% |
| `built-ins/isNaN` | 15 | 0 | 0 | 100.0% |
| `built-ins/ThrowTypeError` | 14 | 0 | 0 | 100.0% |
| `built-ins/AsyncIteratorPrototype` | 13 | 0 | 0 | 100.0% |
| `built-ins/MapIteratorPrototype` | 11 | 0 | 0 | 100.0% |
| `built-ins/SetIteratorPrototype` | 11 | 0 | 0 | 100.0% |
| `built-ins/eval` | 10 | 0 | 0 | 100.0% |
| `built-ins/AbstractModuleSource` | 8 | 0 | 0 | 100.0% |
| `built-ins/undefined` | 8 | 0 | 0 | 100.0% |
| `built-ins/StringIteratorPrototype` | 7 | 0 | 0 | 100.0% |
| `built-ins/Infinity` | 6 | 0 | 0 | 100.0% |
| `built-ins/NaN` | 6 | 0 | 0 | 100.0% |
| `built-ins/String` | 1,220 | 3 | 0 | 99.8% |
| `built-ins/Date` | 602 | 8 | 0 | 98.7% |
| `built-ins/RegExp` | 1,772 | 107 | 0 | 94.3% |
| `built-ins/Atomics` | 277 | 112 | 0 | 71.2% |
| **Built-ins Subtotal** | **19,041** | **230** | **0** | **98.8%** |

#### Language Suites (28 suites: 24 at 100.0%)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `language/literals` | 536 | 0 | 0 | 100.0% |
| `language/eval-code` | 347 | 0 | 0 | 100.0% |
| `language/identifiers` | 268 | 0 | 0 | 100.0% |
| `language/arguments-object` | 263 | 0 | 0 | 100.0% |
| `language/function-code` | 217 | 0 | 0 | 100.0% |
| `language/block-scope` | 145 | 0 | 0 | 100.0% |
| `language/types` | 113 | 0 | 0 | 100.0% |
| `language/asi` | 102 | 0 | 0 | 100.0% |
| `language/statementList` | 80 | 0 | 0 | 100.0% |
| `language/white-space` | 67 | 0 | 0 | 100.0% |
| `language/directive-prologue` | 62 | 0 | 0 | 100.0% |
| `language/future-reserved-words` | 55 | 0 | 0 | 100.0% |
| `language/comments` | 52 | 0 | 0 | 100.0% |
| `language/computed-property-names` | 48 | 0 | 0 | 100.0% |
| `language/global-code` | 42 | 0 | 0 | 100.0% |
| `language/line-terminators` | 41 | 0 | 0 | 100.0% |
| `language/reserved-words` | 27 | 0 | 0 | 100.0% |
| `language/keywords` | 25 | 0 | 0 | 100.0% |
| `language/destructuring` | 19 | 0 | 0 | 100.0% |
| `language/identifier-resolution` | 14 | 0 | 0 | 100.0% |
| `language/punctuators` | 11 | 0 | 0 | 100.0% |
| `language/rest-parameters` | 11 | 0 | 0 | 100.0% |
| `language/export` | 3 | 0 | 0 | 100.0% |
| `language/source-text` | 1 | 0 | 0 | 100.0% |
| `language/expressions` | 11,068 | 88 | 0 | 99.2% |
| `language/statements` | 9,302 | 97 | 0 | 99.0% |
| `language/module-code` | 562 | 37 | 0 | 93.8% |
| `language/import` | 116 | 13 | 0 | 89.9% |
| **Language Subtotal** | **23,597** | **235** | **0** | **99.0%** |

*(Remaining failures across the 91 suites are concentrated in `$262.agent` worker-thread tests in `Atomics` (112), host `NSRegularExpression`/ICU pattern edge cases in `RegExp` and `String` (110), Stage 3 `Date.prototype.toTemporalInstant` (8), Stage 3 `@decorator` syntax, proper tail calls (TCO), and cyclic/deferred ES module edge cases.)*
