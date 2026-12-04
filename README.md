# Chamois

A Swift-native JavaScript engine with ahead-of-time (AOT) bytecode and selective GNU C11 native compilation, inspired by [`expo/ibex3`](https://github.com/expo/ibex3) and designed for zero-copy Swift <-> JS value sharing (including Expo Modules v2 macro ergonomics).

## Architecture

- **`CChamoisABI`** (`DispatchABI.h`, `ChamoisSync.h`, `Dispatch.c`, `JSON.c`, `Sync.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C computed-goto bytecode interpreter, native C11 NEON `JSON.parse`/`JSON.stringify`, allocation-free re-entrant `os_unfair_lock` concurrency primitives, and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC (bump-allocated nursery, semi-space old gen, write barriers, `HostArena` string copy-on-promotion, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA and verifier.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `VMSafety`, `SlowPaths`, `Builtins`, `BuiltinsExtra`, `JSONBuiltin`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for properties and globals, `PackedDouble` arrays, `TypedArray`s (`Uint8Array`, `Int32Array`, `Float64Array`), deterministic fuel budgets, flat generational `HostRoot` table (zero weak side tables), opt-in concurrency and cross-runtime safeguards (`JSVMConfiguration`), and transparent mixed-mode AOT + interpreter execution.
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

Measured in `-c release` against pinned `tc39/test262` commit `44cb9212` (default fuel `5,000,000`). Pass rate is `pass / (pass + fail)`; skipped tests are unsupported runner features (async, modules, BigInt, or host-only harness features).

- **Default 3 suites** (`built-ins/JSON`, `language/types`, `built-ins/Math`): **543 / 606 (89.6%)**
- **5-suite core benchmark** (`built-ins/JSON`, `language/types`, `built-ins/Math`, `language/statements`, `language/expressions`): **9,797 / 16,396 (59.8%)**
- **All 48 surveyed suites below**: **19,121 / 31,737 (60.2%)**

#### Built-ins Suites

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `built-ins/parseFloat` | 54 | 0 | 0 | 100.0% |
| `built-ins/isNaN` | 15 | 0 | 0 | 100.0% |
| `built-ins/isFinite` | 15 | 0 | 0 | 100.0% |
| `built-ins/Infinity` | 6 | 0 | 0 | 100.0% |
| `built-ins/NaN` | 6 | 0 | 0 | 100.0% |
| `built-ins/Math` | 325 | 2 | 0 | 99.4% |
| `built-ins/parseInt` | 54 | 1 | 0 | 98.2% |
| `built-ins/Number` | 320 | 20 | 0 | 94.1% |
| `built-ins/Boolean` | 44 | 7 | 0 | 86.3% |
| `built-ins/Reflect` | 128 | 25 | 0 | 83.7% |
| `built-ins/String` | 995 | 228 | 0 | 81.4% |
| `built-ins/Object` | 2,680 | 731 | 0 | 78.6% |
| `built-ins/NativeErrors` | 68 | 26 | 0 | 72.3% |
| `built-ins/JSON` | 117 | 49 | 0 | 70.5% |
| `built-ins/Array` | 2,073 | 921 | 90 | 69.2% |
| `built-ins/Symbol` | 67 | 31 | 0 | 68.4% |
| `built-ins/global` | 17 | 12 | 0 | 58.6% |
| `built-ins/Function` | 229 | 280 | 0 | 45.0% |
| `built-ins/RegExp` | 799 | 1,080 | 0 | 42.5% |
| `built-ins/Error` | 39 | 54 | 0 | 41.9% |
| `built-ins/undefined` | 3 | 5 | 0 | 37.5% |
| `built-ins/Date` | 141 | 469 | 0 | 23.1% |
| `built-ins/ArrayBuffer` | 19 | 202 | 0 | 8.6% |
| `built-ins/TypedArray` | 0 | 1,453 | 0 | 0.0% |
| **Built-ins Subtotal** | **8,214** | **5,596** | **90** | **59.5%** |

*(Note: `built-ins/TypedArray` tests load Test262's shared `testTypedArray.js` harness, which currently references `Float32Array`/`Int8Array`; Chamois implements `Uint8Array`, `Int32Array`, and `Float64Array`.)*

#### Language Suites

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `language/punctuators` | 11 | 0 | 0 | 100.0% |
| `language/source-text` | 1 | 0 | 0 | 100.0% |
| `language/identifiers` | 267 | 1 | 0 | 99.6% |
| `language/asi` | 99 | 3 | 0 | 97.1% |
| `language/keywords` | 24 | 1 | 0 | 96.0% |
| `language/rest-parameters` | 10 | 1 | 0 | 90.9% |
| `language/types` | 101 | 12 | 0 | 89.4% |
| `language/reserved-words` | 23 | 3 | 1 | 88.5% |
| `language/comments` | 43 | 8 | 1 | 84.3% |
| `language/literals` | 428 | 108 | 0 | 79.9% |
| `language/white-space` | 51 | 16 | 0 | 76.1% |
| `language/function-code` | 159 | 58 | 0 | 73.3% |
| `language/line-terminators` | 30 | 11 | 0 | 73.2% |
| `language/block-scope` | 102 | 43 | 0 | 70.3% |
| `language/future-reserved-words` | 38 | 17 | 0 | 69.1% |
| `language/destructuring` | 13 | 6 | 0 | 68.4% |
| `language/directive-prologue` | 41 | 21 | 0 | 66.1% |
| `language/expressions` | 5,474 | 3,437 | 2,245 | 61.4% |
| `language/computed-property-names` | 28 | 20 | 0 | 58.3% |
| `language/arguments-object` | 115 | 88 | 60 | 56.7% |
| `language/statements` | 3,780 | 3,099 | 2,520 | 54.9% |
| `language/global-code` | 22 | 20 | 0 | 52.4% |
| `language/statementList` | 40 | 40 | 0 | 50.0% |
| `language/identifier-resolution` | 7 | 7 | 0 | 50.0% |
| **Language Subtotal** | **10,907** | **7,020** | **4,827** | **60.8%** |

*(Remaining failures in `language/statements` and `language/expressions` are dominated by generators `function*` / `*method` (~3,500 tests), dynamic `eval` / `Function` (zero-JIT by design), `with`, and `Proxy`.)*
