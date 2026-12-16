# AGENTS.md

Guidance for coding agents working in the **Chamois** repository.

## Overview

Chamois is a zero-JIT, cross-platform Swift 6 JavaScript and TypeScript engine (macOS 14+, iOS 17+, Linux `x64`/`arm64`, Windows `x64`/`arm64`) with ahead-of-time (AOT) bytecode, a handwritten C `preserve_none` tail-call / computed-goto interpreter, selective GNU C11 native AOT compilation, and a zero-copy Swift <-> JS seam.

## Linked Literate Programming (`llp/`)

Chamois tracks enduring design invariants and architectural decisions in numbered markdown documents under `llp/`:
- **`llp/foundation/`**: Symlinks to active kernel documents (`LLP 0000` through `LLP 0007`) covering architecture, ABI/IEEE-754, moving GC/rooting, shapes/PICs, AOT/JIT soundness, Swift 6 seam/concurrency, snapshots/checkpoints/bundling, and compiler lowerings/modules/`ChamoisNode`.
- **`llp/current/`**: Symlinks to active in-progress specs or plans (remove the link when work completes).
- **`@ref` annotations**: Source files carry one-line pointers (`// @ref LLP NNNN#section -- short gloss`) strictly where an agent might otherwise simplify away a load-bearing invariant. Before editing a subsystem, read its governing LLP section via `llp/foundation/` or the `@ref`s in the files you touch.
- **Co-evolution and validation**: Update the governing LLP in the same commit when changing a documented decision, prefer extending an existing LLP over creating a new one, and run `./scripts/ref-check` (also enforced in CI) to verify metadata, overlays, and anchors.

## Repository Layout

- `llp/`: Numbered LLP design documents (`NNNN-slug.type.md`), `foundation/` kernel overlay, and `current/` working overlay; validated by `scripts/ref-check`.
- `Sources/CChamoisABI/` (compiled with `-O3 -ffp-contract=off -fno-fast-math`):
  - `include/DispatchABI.h`: Single source of truth for the binary ABI shared verbatim across Swift, the C interpreter, and generated C11 AOT modules (`JSValue` NaN-boxing, 32-bit `SmallValue`, 8-byte-aligned cage cell layouts, `ChPic4`, `ChByValEntry`, `ChVmState`, `ChSlowOps`, inline fast paths).
  - `include/ChamoisPlatform.h` + `Platform.c`: Pure C11 cross-platform OS and crypto layer (VM alloc, read-only file mapping, thread stack bounds, large-stack worker threads, monotonic clock, CSPRNG, SHA-1/256/384/512, `dlopen`/`LoadLibraryW`, `ch_memmem`, TCP sockets).
  - `Sync.c` + `AotHelpers.c`: Allocation-free re-entrant locks (`os_unfair_lock` / `pthread_mutex_t` / `SRWLOCK`), shared AOT helpers, and process-wide static AOT registry.
  - `Dispatch.c` + `DispatchTail.h`: 32-byte-aligned `preserve_none` + `musttail` tail-call bytecode interpreter on Apple/Linux arm64/x86_64 with computed-goto fallback (`-DCH_HAVE_TAIL_DISPATCH=0`, default on Windows) and superinstruction fusion (`chamois_dispatch_run`, `chamois_interp_fuse`).
  - `JIT.c`: Opt-in ARM64 runtime JIT compiler (macOS/Linux ARM64 under `CH_ENABLE_JIT=1`, off unless `--jit` / `JSVM.jitEnabled = true`, compiled to zero-byte stubs on iOS and Windows).
  - `GC.c`: Native C11 generational copying GC (`ch_gc_scavenge_minor`, `ch_gc_scavenge_major`, root scanning, Cheney loop, weak-set/expando updates).
  - `JSON.c`: Native C11 `JSON.parse` and `JSON.stringify` (ARM64 NEON string scanning/escaping, depth-separated next-key predictor, shape transition cache, pre-quoted key cache, 2-digit integer formatter).
  - `RegExp.c`: Native C backtracking/DFA RegExp engine (DFA leftmost-start accelerator, ARM64 NEON 2-byte literal search and `vqtbl1q_u8` 128-bit ASCII char-class scanning).
- `Sources/ChamoisCore/`:
  - `JSValue.swift`: 64-bit NaN-boxed `JSValue`, 32-bit `SmallValue`, `HeapPtr32`, `fnv1a32`.
  - `HeapCage.swift`: Contiguous 32-bit offset heap cage with stop-the-world generational copying GC (bump-allocated nursery, semi-space old gen, write barriers, `HostStringArena` copy-on-promotion, deterministic finalization for `HostObject` and `ArrayBuffer`).
  - `Bytecode.swift` + `BytecodeFile.swift`: Register bytecode module representation (`.chbc` v2), verifier, and zero-copy file-mapped loader.
  - `PlatformLock.swift`: `ChamoisLock` and `ChamoisPlatform` Swift wrappers over `CChamoisABI`.
- `Sources/ChamoisVM/`:
  - `JSVM.swift`: VM lifecycle, `syncFromC()` / `syncToC()`, GC root visitor (`visitRoots`), atom table, allocation helpers, AOT module registration.
  - `ShapeTable.swift`: Hidden-class shape tree and slot maps.
  - `VMSafety.swift`, `SnapshotState.swift`, `EventLoop.swift`, `Timers.swift`, `WebGlobals.swift`: Opt-in thread safety (`LockedJSVM`), cross-VM value isolation, microsecond `VMCheckpoint` / `rollback` / `fork`, Swift `async`/`await` <-> JS `Promise` event loop, timers, and opt-in Web/WinterCG globals.
  - `SlowPaths.swift`: C-to-Swift slow-path callbacks (`ChSlowOps`).
  - `Builtins.swift`: Built-in JS globals (`Math`, `console`, `Array`, `ArrayBuffer`, `Uint8Array`, `Int32Array`, `Float64Array`, `String.prototype`, `Object`).
  - `BuiltinsIntl.swift`: Zero-bloat ECMA-402 `Intl` (`Locale`, `NumberFormat`, `DateTimeFormat`, `Collator`, `PluralRules`, `Segmenter`, `ListFormat`, `RelativeTimeFormat`, `DisplayNames`) backed by public Apple `Foundation` APIs on Apple platforms and portable Swift/Foundation fallbacks on Linux and Windows.
  - `Profiler.swift`: Sampling CPU profiler (V8 `.cpuprofile` JSON, PGO selective AOT `buildPGOCompileMask`) and live debugger call-frame hooks.
  - `JSONBuiltin.swift`: Swift host bridge for `JSON.c`, plus optional `reviver` and `replacer` support.
- `Sources/ChamoisCLI/`:
  - `main.swift`: User-facing `chamois` CLI runner, REPL, bytecode compiler, static AOT compiler (`compile-aot`), profiler flags (`--profile`, `--profile-out`), and CDP inspector flags (`--inspect`, `--inspect-brk`).
  - `StandaloneBuilder.swift`: `chamois build` standalone native executable bundler (Mach-O `__CHAMOIS,__bundle` on macOS, ELF/PE `CHMBTAIL` overlay on Linux and Windows, single script, multi-file ESM, and embedded `--aot` libraries).
  - `CDPInspector.swift`: Zero-dependency portable TCP socket + pure-C SHA-1 HTTP/WebSocket Chrome DevTools Protocol server (`Runtime`, `Debugger`, `Profiler`, `HeapProfiler`).
- `Sources/ChamoisSeam/`:
  - `JSSeam.swift`: Swift 6 `~Copyable` zero-copy types (`JSReadView` with `@available(macOS 26, iOS 26, *)` `Span` views, `RootScope`, `DetachedBufferScope`), pre-shaped `JSRecord`, `@dynamicMemberLookup`/`@dynamicCallable` `JSHandle`.
  - `JSClass.swift`: Unified Swift class -> JS prototype chain, `instanceof`, JS `extends`, KeyPath and direct `@convention(c)` fast C-ABI properties (`CH_PIC_FAST_ACCESSOR`), weak identity map, lazy expandos.
  - `JSModule.swift`: Typed `JSModuleBuilder` for Expo-style native modules.
- `Sources/ChamoisCompile/`:
  - `Lexer.swift`, `Parser.swift`, `TypeScriptParser.swift`, `JSXParser.swift`, `AST.swift`, `Compiler.swift`, `ESModuleCompiler.swift`: Pure-Swift JS/TS/JSX/TSX frontend and bytecode emitter (read-only upvalues are unboxed; mutated upvalues use `ChUpvalCell`).
  - `ModuleResolver.swift`: Cross-platform Node.js `node_modules` and `package.json` `exports`/`imports` resolver with order-preserving JSON parsing and lexical ESM detection.
- `Sources/ChamoisAOT/`:
  - `AOTEmitter.swift`: Bytecode -> GNU C11 code generator (includes `DispatchABI.h` directly).
  - `AllocLoopOpt.swift`: Allocating-loop versioning with LICM and scalar promotion.
  - `ArrayLoopOpt.swift`: Untyped JS array loop versioning (`PACKED_DOUBLE` flat `double *` and `PACKED_SV` exact `int64_t`/`double` loops with exact mid-loop bailout).
  - `LoopOpt.swift`: Counted-loop detection, `int64_t` specialization, chunked NEON `Uint8Array` summation, hoisted leaf-call loops.
  - `FastLeaf.swift`: Speculative `always_inline` value, terminal-`SET_PROP` mutating, and constructor leaf analysis (with nursery watermark rollback) and deduplicated SMI `FusedPropLeaf` dispatch.
  - `UnboxedNum.swift` / `TypedArrayLoopOpt.swift`: TypeScript Level 2 unboxed `: number` multi-function helpers and SIMD-friendly `TypedArray` compute loops.
  - `ClangAOTDriver.swift`: Invokes Clang to compile emitted C11 to `.dylib`/`.so`/`.dll` or static `.o`/`.a` archives and loads `ChAotModule` (supports `ubsan: true` in tests).
- `Sources/Chamois/Chamois.swift`: Umbrella re-export module (`JSModuleLoader`, `evaluateModule`).
- `Sources/ChamoisNode/`: Opt-in Node.js built-in library (`node:path`, `node:buffer` + global `Buffer`, `node:fs`, `node:fs/promises`, `node:crypto`, `node:events`, `node:url`, `node:util`, `node:os`, `node:process` + global `process`), kept out of `ChamoisRuntime`.
- `Sources/ChamoisBench/`:
  - `main.swift`: Core kernel and Swift seam microbenchmarks (`--ibex3`, `--app-seam`, `--json`).
  - `Ibex3Suite.swift`: Exact `expo/ibex3` benchmark workloads (`--ibex3 --median`, optional `--filter <id>` and `--profile`).
  - `JsonBenchSuite.swift`: Standalone `JSON.parse` and `JSON.stringify` benchmark suite (`--json`).
  - `AppSeamSuite.swift`: Real-world Swift <-> JS timeline hydration and 1 MiB binary frame seam benchmarks (`--app-seam`).
- `Sources/ChamoisTest262/main.swift`: Parallel Test262 conformance runner (`--suite`, `--filter`, `--failures`, `--samples`, `--aot`, `--fuel`).
- `scripts/fetch-test262.sh`: Clones pinned `tc39/test262` checkout into `.test262/` (git-ignored).
- `Tests/ChamoisTests/ChamoisTests.swift`: Swift Testing suite covering interpreter, AOT parity, UBSan, `gcStress`, Swift classes, seam types, and JSON.

## Build, Test, and Benchmark Commands

```bash
# Build (debug / release)
swift build
swift build -c release

# Validate LLP design docs, overlays, and @ref pointers
./scripts/ref-check

# Run the full test suite (includes Clang UBSan and gcStress = true)
swift test

# Test262 conformance suite (one-time clone into .test262/)
./scripts/fetch-test262.sh
# Default suites: built-ins/JSON, language/types, built-ins/Math
swift run -c release chamois-test262
# Custom suites, substring filter, failure clusters, sample failures, or AOT mode
swift run -c release chamois-test262 --suite built-ins/JSON --suite language/types --suite built-ins/Math --suite language/statements --suite language/expressions --failures 20
swift run -c release chamois-test262 --suite built-ins/JSON --filter parse --samples 15 --fuel 5000000
swift run -c release chamois-test262 --suite built-ins/Math --filter abs --aot

# Benchmarks (always run in release mode)
swift run -c release chamois-bench
swift run -c release chamois-bench --ibex3 --median
swift run -c release chamois-bench --ibex3 --median --filter j3-json-1m
swift run -c release chamois-bench --json
swift run -c release chamois-bench --app-seam

# Inspect emitted C11 for any ibex3 workload
swift run -c release chamois-bench --ibex3 --dump j1-1shape
```

## Critical Invariants (Do Not Break)

Detailed contracts live in `llp/foundation/` (`LLP 0001` through `LLP 0005`).

### 1. Single ABI Source of Truth (`DispatchABI.h`, `LLP 0001`)
- Every struct layout, tag constant, cell kind, flag bit, and `ChVmState` field is defined once in `Sources/CChamoisABI/include/DispatchABI.h`.
- `ChamoisAOT` emits `#include "DispatchABI.h"` directly from `Sources/CChamoisABI/include`. After editing `ChVmState` or any cell struct, always rebuild both `CChamoisABI` and `ChamoisTests` so Swift, `Dispatch.c`, `JSON.c`, and AOT modules stay layout-identical.

### 2. Moving Copying GC & Rooting Discipline (`LLP 0002`)
- Chamois uses a stop-the-world generational copying GC (`GC.c` + `HeapCage.swift`). Any allocation (`heap.alloc`, `allocString`, `allocObjectCell`, `packSmallValue`, C slow-path callbacks) can trigger minor or major GC and **relocate every cell in the nursery or old from-space**.
- `CH_CELL_ARRAY` cells (`ChSmallValueArrayCell` / `ChDoubleArrayCell`) store an optional inline expando `ChObjectCell` offset in their `pad` field (offset 12), which is traced directly by `GC.c`; always initialize `pad = 0` on fresh array cells and call `ch_check_write_barrier` when attaching a nursery expando to an old-gen array.
- **In Swift (`JSVM`, `Builtins`, `JSSeam`, `JSONBuiltin`):**
  - Pin any live `JSValue` across an allocating call using `pushTempRoot` / `tempRoot(at:)` / `popTempRoots(to:)` (or `RootScope` / `pinRoot`). Never hold a raw `HeapPtr32` or `UnsafeMutableRawPointer` into the cage across an allocation.
  - Keep `statePtr.pointee.nurseryPtr` and `heap.nurseryPtr` synchronized: call `syncFromC()` before Swift allocations/GC and `syncToC()` before returning to C. Inside native C helpers invoked via `SlowPaths.callNative` (which calls `syncFromC()` on entry and `syncToC()` on exit), call `syncToC()` before entering C and `syncFromC()` right after C returns if C bumped `vm->nurseryPtr`.
- **In C (`Dispatch.c`, `JSON.c`, generated AOT):**
  - Register in-flight heap values in `vm->cTempRoots` / `vm->cTempRootCount` (traced by `JSVM.visitRoots`) before calling any callback that may allocate or run GC, and re-derive raw pointers (`cage + off`) after any safepoint.
  - Initialize newly allocated cell headers and slots (`CH_SV_EMPTY`, `len = 0`) before any subsequent allocation that could trigger GC.
  - Call `ch_check_write_barrier(vm, containerOff, sv)` whenever storing a heap pointer `SmallValue` into an object or `SmallValueArrayCell` that may reside in old gen.
- **Verification:** Always verify GC-sensitive changes with `heap.gcStress = true` (triggers minor GC on every allocation).

### Shapes and Inline Slots (`LLP 0003`)
- Own-property PICs compare only the shape, then read slot `i` inline (`i < header.aux`) or from the overflow array. So every object with one shape must keep the same slots inline, even when objects have different inline capacities (`{}` has 4, `new F()` has 8, `JSON.parse` has one per key).
- `ShapeTable.transitionAdd(from:atomId:inlineCap:)` keeps this true: pass the object's `header.aux`, or `ShapeTable.allInline` when every object with the new shape keeps all its slots inline. Code that gives an object an existing shape directly (Object.assign, JSON.parse templates, pre-built shapes) must keep the same rule.
- Shapes whose identity marks an internal kind (Date, Promise, collections, iterators, `arguments`, host classes) use `unique: true`, so that script code cannot build a plain object with that shape.

### 3. Strict-Aliasing & Floating-Point Determinism in C11 (`LLP 0001`, `LLP 0004`)
- All C code (`Dispatch.c`, `JSON.c`, and `AOTEmitter.swift` output) must be **Clang UBSan-clean**:
  - Use `memcpy` for NaN-box bit casts and unaligned or cross-type cage accesses (never type-pun via pointer casts).
  - Avoid signed integer overflow UB (cast to `uint32_t` / `uint64_t` for wrapping arithmetic or check ranges explicitly).
  - Keep `-ffp-contract=off -fno-fast-math` so JavaScript IEEE-754 semantics (`-0.0`, `NaN`, canonical NaN boxing) match the interpreter bit-for-bit.
- Never add speculative AOT fast paths without a sound guard and fallback to the general path, and verify parity against the interpreter with `evaluateAOT(..., ubsan: true)`.

### 4. Swift 6 Concurrency & Zero-Copy Seam Rules (`LLP 0005`)
- Preserve `~Copyable` and `borrowing` / `consuming` annotations on `JSReadView`, `RootScope`, `DetachedBufferScope`, and `JSRecord` writers so zero-copy cage views cannot escape a stopped VM.
- Keep `Span<Double>` / `Span<UInt8>` helpers gated with `@available(macOS 26, iOS 26, *)` so the package continues building on macOS 14+ / iOS 17+.
- Never introduce JSON serialization on the `JSSeam` / `JSRecord` / `JSClass` fast paths.

## Testing & Benchmarking Standards

- Run `swift test` after every change; every new compiler, runtime, builtin, or AOT feature should have a test exercising:
  1. Interpreter execution.
  2. Full C11 AOT execution with `ubsan: true` matching the interpreter result.
  3. Execution under `heap.gcStress = true`.
- When reporting benchmarks, always run in `-c release`, use a single consistent time unit (`ns`) with thousands separators (`158,216 ns`), and right-align numeric columns in Markdown tables.
