# Chamois

A Swift-native JavaScript engine with ahead-of-time (AOT) bytecode and selective GNU C11 native compilation, inspired by [`expo/ibex3`](https://github.com/expo/ibex3) and designed for zero-copy Swift <-> JS value sharing (including Expo Modules v2 macro ergonomics).

## Architecture

- **`CChamoisABI`** (`DispatchABI.h`, `Dispatch.c`, `JSON.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C computed-goto bytecode interpreter, native C11 NEON `JSON.parse`/`JSON.stringify`, and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage with a stop-the-world generational copying GC (bump-allocated nursery, semi-space old gen, write barriers, `HostArena` string copy-on-promotion, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA and verifier.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `SlowPaths`, `Builtins`, `JSONBuiltin`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for properties and globals, `PackedDouble` arrays, `TypedArray`s (`Uint8Array`, `Int32Array`, `Float64Array`), deterministic fuel budgets, and transparent mixed-mode AOT + interpreter execution.
- **`ChamoisSeam`** (`JSSeam`, `JSClass`, `JSModule`):
  - Unified Swift class -> JS prototype chain (`vm.registerClass(Dog.self, inherits: Animal.self)`): real prototype inheritance, `instanceof`, JS `class MyDog extends Dog { constructor(...) { super(...); } }`, KeyPath-backed and direct `@convention(c)` fast C-ABI live Swift properties (`CH_PIC_FAST_ACCESSOR`), GC-tracked 1:1 `===` identity preservation, and lazy expando properties on Swift instances.
  - Pre-registered `JSRecord` shapes (`borrowing` slot writers) for O(1) Swift struct <-> JS object materialization and extraction with no JSON serialization.
  - Swift 6 non-copyable (`~Copyable`) zero-copy seam types: `JSReadView` (with `@available(macOS 26, iOS 26, *)` `Span<Double>` / `Span<UInt8>` views), `RootScope`, `DetachedBufferScope` (including zero-copy `borrowUint8Array` with automatic detachment on scope exit), typed `JSModuleBuilder` thunks, and `@dynamicMemberLookup` / `@dynamicCallable` `JSHandle`.
- **`ChamoisCompile`**: Zero-dependency pure-Swift JS lexer, recursive-descent parser, lexical upvalue resolver (unboxed direct upvalues for read-only captures, boxed `ChUpvalCell` only for mutated captures), and bytecode compiler.
- **`ChamoisAOT`** (`AOTEmitter`, `LoopOpt`, `FastLeaf`, `ClangAOTDriver`): Bytecode -> GNU C11 emitter (strict-aliasing clean via `memcpy`, `__restrict` pointers, `-ffp-contract=off -fno-fast-math`, inline C nursery allocators, 256-entry `ByVal` string-key caches, fused object/array/closure literal allocation, speculative `always_inline` leaf inlining with nursery rollback, `int64_t` / NEON loop specialization, fused-shape property dispatch, and transparent mixed-mode AOT/interpreter calls) + Clang driver.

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
