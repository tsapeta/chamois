# AGENTS.md

Guidance for coding agents working in the **Chamois** repository.

## Overview

Chamois is a cross-platform Swift 6 JavaScript and TypeScript engine (macOS 14+, iOS 17+, Linux `x64`/`arm64`, Windows `x64`/`arm64`) that is designed to run without a JIT: ahead-of-time (AOT) bytecode, a handwritten C `preserve_none` tail-call / computed-goto interpreter, selective GNU C11 native AOT compilation, and a zero-copy Swift <-> JS seam. An opt-in ARM64 runtime JIT (`JIT.c`, macOS and Linux, off by default) is a variant for hosts that can map executable memory.

## Linked Literate Programming (`llp/`)

Chamois tracks enduring design invariants and architectural decisions in numbered markdown documents under `llp/`:
- **`llp/foundation/`**: Symlinks to active kernel documents (`LLP 0000` through `LLP 0008`) covering architecture, ABI/IEEE-754, moving GC/rooting, shapes/PICs, AOT/JIT soundness, Swift 6 seam/concurrency, snapshots/checkpoints/bundling, compiler lowerings/modules/`ChamoisNode`, and JSI runtime/handle pool/host extensions.
- **`llp/current/`**: Symlinks to active in-progress specs or plans (remove the link when work completes).
- **`@ref` annotations**: Source files carry one-line pointers (`// @ref LLP NNNN#section -- short gloss`) strictly where an agent might otherwise simplify away a load-bearing invariant. Before editing a subsystem, read its governing LLP section via `llp/foundation/` or the `@ref`s in the files you touch.
- **Co-evolution and validation**: Update the governing LLP in the same commit when changing a documented decision, prefer extending an existing LLP over creating a new one, and run `./scripts/ref-check` (also enforced in CI) to verify metadata, overlays, and anchors.

## Repository Layout

- `llp/`: Numbered LLP design documents (`NNNN-slug.type.md`), `foundation/` kernel overlay, and `current/` working overlay; validated by `scripts/ref-check`.
- `Sources/CChamoisABI/` (compiled with `-O3 -ffp-contract=off -fno-fast-math`):
  - `include/DispatchABI.h`: Single source of truth for the binary ABI shared verbatim across Swift, the C interpreter, and generated C11 AOT modules (`JSValue` NaN-boxing, 32-bit `SmallValue`, 8-byte-aligned cage cell layouts, `ChPic4`, `ChByValEntry`, `ChVmState`, `ChSlowOps`, inline fast paths).
  - `JIT.c`: Opt-in ARM64 runtime JIT (macOS and Linux arm64, off unless `JSVM.jitEnabled`). It compiles no function while a debugger is on.
  - `include/ChamoisPlatform.h` + `Platform.c` + `Zlib.c` + `TLS.c`: Pure C11 cross-platform OS, crypto, compression, and TLS layer (VM alloc, `ch_vm_reserve` / `ch_vm_commit` for the growing old generation, read-only file mapping, thread stack bounds, large-stack worker threads, monotonic clock, CSPRNG, SHA-1/256/384/512, HMAC, `dlopen`/`LoadLibraryW`, `ch_memmem`, TCP sockets, RFC 1950/1951/1952 zlib/gzip, and Linux `dlopen` OpenSSL / Windows Schannel TLS).
  - `Sync.c` + `AotHelpers.c`: Allocation-free re-entrant locks (`os_unfair_lock` / `pthread_mutex_t` / `SRWLOCK`), shared AOT helpers, and process-wide static AOT registry.
  - `Dispatch.c` + `DispatchTail.h`: 32-byte-aligned `preserve_none` + `musttail` tail-call bytecode interpreter on Apple/Linux arm64/x86_64 with computed-goto fallback (`-DCH_HAVE_TAIL_DISPATCH=0`, default on Windows) and superinstruction fusion (`chamois_dispatch_run`, `chamois_interp_fuse`).
  - `DispatchTailBuiltins.h`, `ArraySort.h`, `PureFunctions.h`, `RegExpSplitMatch.h`: Parts that `Dispatch.c` includes: the handlers for calls of native functions in the tail-call interpreter (`LLP 0003#builtin-method-dispatch`), `sort` and the order of strings (`LLP 0003#sort-in-c`), small callbacks without a frame (`LLP 0003#pure-functions`), and `split`, `match`, and `localeCompare` for ASCII strings.
  - `AotCalls.h`: Calls of native functions from AOT and JIT code: a table with one handler for each kind of native function (`LLP 0003#calls-of-builtins-from-compiled-code`). `Dispatch.c` includes it. The calls of methods and closures are in `AotHelpers.c`.
  - `NumberText.h`: The text of numbers that are not integers (`ch_dtoa_ecma`, `LLP 0001#number-text`).
  - `JIT.c`: Opt-in ARM64 runtime JIT compiler (macOS/Linux ARM64 under `CH_ENABLE_JIT=1`, off unless `--jit` / `JSVM.jitEnabled = true`, compiled to zero-byte stubs on iOS and Windows).
  - `GC.c`: Native C11 generational GC with nursery Cheney scavenging and incremental tri-color mark-sweep old generation (`ch_gc_scavenge_minor`, `ch_gc_mark_step`, `ch_gc_sweep_step`, `ch_gc_scavenge_major` compaction, segregated free lists, multi-LAB promotion, weak-set/expando updates).
  - `JSON.c`: Native C11 `JSON.parse` and `JSON.stringify` (the interpreter calls both without Swift, `LLP 0003#json-in-c`; ARM64 NEON string scanning/escaping, depth-separated next-key predictor, shape transition cache, pre-quoted key cache, 2-digit integer formatter).
  - `Collections.c`: The storage of Map, Set, WeakMap, and WeakSet objects: the directory from collection ids to tables, the pool of free tables, and `new Map()` / `new Set()` without a call into Swift (`LLP 0002#collection-directory`).
  - `RegExp.c`: Native C backtracking/DFA RegExp engine (DFA leftmost-start accelerator, ARM64 NEON 2-byte literal search and `vqtbl1q_u8` 128-bit ASCII char-class scanning), linear patterns that need no backtracking, and a second program with ranges of code units for strings that are not ASCII (`LLP 0001#regexp-tiers`).
- `Sources/ChamoisCore/`:
  - `JSValue.swift`: 64-bit NaN-boxed `JSValue`, 32-bit `SmallValue`, `HeapPtr32`, `fnv1a32`.
  - `HeapCage.swift`: Contiguous 32-bit offset heap cage with generational nursery copying and incremental tri-color mark-sweep old generation (bump-allocated nursery, free-list + incremental mark-sweep old gen with optional major compaction, unified `barrierLimit` write barrier, `HostStringArena` copy-on-promotion and string append buffers, deterministic finalization for `HostObject` and `ArrayBuffer`).
  - `Bytecode.swift` + `BytecodeFile.swift`: Register bytecode module representation (`.chbc` v3 with compact `SmallFuncDesc` and `CHBCLIT` constant literal buffers; v2/v1 backwards compatible), verifier, and zero-copy file-mapped loader.
  - `PlatformLock.swift` + `ChamoisTLS.swift`: `ChamoisLock`, `ChamoisPlatform`, and unified cross-platform TLS (`ChamoisTLSConnection` / `ChamoisTLSServer`, using Apple `Network.framework` + `Security.framework` on macOS/iOS and `CChamoisABI/TLS.c` on Linux/Windows).
  - `SourcePositions.swift`: `SourcePosition`, the per-function `SourcePositionTable` (pc -> line and column), code addresses, and Source Map output (`sourceMapJSON`).
  - `UTF8Key.swift`: The key type for sets and dictionaries of JavaScript strings. Do not use `String`: it treats canonically equivalent strings as equal (`LLP 0001#string-keys`).
  - `DynamicCode.swift`: `DynamicCodeCompiler`, the interface through which a host gives the VM a compiler for `eval` and `Function`.
- `Sources/ChamoisVM/`:
  - `JSVM.swift`: VM lifecycle, `syncFromC()` / `syncToC()`, GC root visitor (`visitRoots`), atom table, allocation helpers, AOT module registration.
  - `ShapeTable.swift`: Hidden-class shape tree and slot maps (shared shapes), and dictionary shapes (the private property table of one object).
  - `PropertyStore.swift`: The property entries and hash indexes of all shared shapes, in one block of memory with free lists (`LLP 0003#shared-property-store`).
  - `DictionaryShapes.swift`: VM side of dictionary shapes: the delete rule, the GC sweep hooks, and the cache reset before a dictionary shape id is used again.
  - `LazyProperties.swift`, `NativeClass.swift`, `BatchProperties.swift`: Native lazy properties on plain objects (`defineLazyProperties`, deferred built-in groups), native JS class constructors (`createClass`), and batched property/method installation (`createObjectWithProperties`, `defineProperties` with batch shape transitions).
  - `CollectionDirectory.swift`: The Swift side of `Collections.c`: views of the tables, new collections, and the copies of all tables for checkpoints.
  - `CollectionConstructors.swift`: `new Map(items)` and the other collection constructors for the items that `ch_coll_construct` in C does not do (iterables, subclasses, changed prototypes).
  - `ArrayDenseStorage.swift`: The rules for array elements: dense storage or the expando object (`arrayStoresDensely`), and sparse or index iteration in builtins (`iteratesSparsely`).
  - `RegExpReplace.swift`: `String.prototype.replace` with a RegExp and a function, and with a string for the subjects that `ch_re_replace_ascii` and `ch_re_replace_utf8` do not do (`ch_re_find_matches` finds all matches before the first call).
  - `StringBytes.swift`: `WTF8Builder` and the helpers for builtins that make a string from the WTF-8 bytes of other strings (`join`, templates, `trim`, `repeat`, case, `normalize`). Do not make such strings through a Swift `String`: it cannot hold a lone surrogate.
  - `VMSafety.swift`, `SnapshotState.swift`, `StructuredWire.swift`, `EventLoop.swift`, `Timers.swift`, `WebGlobals.swift`, `WebStreams.swift`, `WebSocket.swift`: Opt-in thread safety (`LockedJSVM`), cross-VM value isolation, microsecond `VMCheckpoint` / `rollback` / `fork`, cross-VM structured-clone wire format (`JSStructuredWireValue`, `MessagePort` / `BroadcastChannel` registries), Swift `async`/`await` <-> JS `Promise` event loop, timers, and opt-in Web/WinterCG globals (WHATWG Streams, streaming `fetch`, RFC 6455 `WebSocket`).
  - `BuiltinFacts.swift`: The atoms, shapes, slots, and functions of the built-in objects that the fast paths compare with. Forks and VMs from `.chsnap` files get them from the source VM (`LLP 0006`).
  - `KnownAtoms.swift`: The atoms of names that builtins look up in most calls (proxy traps, `Symbol.toStringTag`, internal slots), kept for each VM after the first use.
  - `BuiltinBindings.swift`: The Swift functions of the lazy built-in groups and the Web globals for VMs from `.chsnap` files.
  - `SlowPaths.swift`: C-to-Swift slow-path callbacks (`ChSlowOps`).
  - `SourceLocations.swift`: Source positions of running frames (`Error.stack`, profiler, debugger), `BreakpointLocation`, and `resolveBreakpointLocations`.
  - `DynamicCode.swift`: `eval` and the `Function` constructors (`JSVM.dynamicCodeCompiler`, gated by `JSVMConfiguration.allowsDynamicCode`).
  - `Builtins.swift`: Built-in JS globals (`Math`, `console`, `Array`, `ArrayBuffer`, `Uint8Array`, `Int32Array`, `Float64Array`, `String.prototype`, `Object`).
  - `IntlCache.swift`: Per-VM cache for `Intl` and the `toLocale...String` methods (`Locale` values, number symbols, `DateFormatter`s, and the resolved data of calls without options). It must not keep a result that depends on an options object.
  - `BuiltinsIntl.swift`: Zero-bloat ECMA-402 `Intl` (`Locale`, `NumberFormat`, `DateTimeFormat`, `Collator`, `PluralRules`, `Segmenter`, `ListFormat`, `RelativeTimeFormat`, `DisplayNames`) backed by public Apple `Foundation` APIs on Apple platforms and portable Swift/Foundation fallbacks on Linux and Windows.
  - `Profiler.swift`: Sampling CPU profiler (V8 `.cpuprofile` JSON, PGO selective AOT `buildPGOCompileMask`) and live debugger call-frame hooks.
  - `JSONBuiltin.swift`: Swift host bridge for `JSON.c` (`toJSON`, accessors, and values that the C writer cannot write, `LLP 0003#json-stringify`), plus optional `reviver` and `replacer` support.
- `Sources/ChamoisCLI/`:
  - `main.swift`: User-facing `chamois` CLI runner, REPL, bytecode compiler (`--source-map`, `--strip-debug`), static AOT compiler (`compile-aot`), profiler flags (`--profile`, `--profile-out`), CDP inspector flags (`--inspect`, `--inspect-brk`, which also compile with debug statements), heap flags (`--old-mb`, `--max-old-mb`), and `--disallow-code-generation-from-strings`.
  - `StandaloneBuilder.swift`: `chamois build` standalone native executable bundler (Mach-O `__CHAMOIS,__bundle` on macOS, ELF/PE `CHMBTAIL` overlay on Linux and Windows, single script, multi-file ESM, and embedded `--aot` libraries).
- `Sources/ChamoisInspector/` (library; depends on `ChamoisVM` and `ChamoisCompile`):
  - `CDPSession.swift`: Chrome DevTools Protocol session with no transport (`Runtime`, `Debugger`, `Profiler`, `HeapProfiler`): line breakpoints on statement markers, steps, `debugger` statements, console messages, exported breakpoint state. `receive` and `stop` are safe on all threads; all other calls run on the VM thread.
  - `CDPInspectorServer.swift`: Zero-dependency portable TCP socket + pure-C SHA-1 HTTP/WebSocket transport for `CDPSession`.
- `Sources/ChamoisJSI/` + `Sources/CChamoisJSI/` (opt-in, `CHAMOIS_ENABLE_JSI=1`): `facebook::jsi::Runtime` adapter and its Swift C ABI, including the debugger client API (`chamois_jsi_inspector_*`, `chamois::jsi::InspectorClient`). `ReactNative/ChamoisRuntimeFactory.cpp` is the React Native runtime factory and `RuntimeTargetDelegate`; it compiles only inside a React Native app (CocoaPods).
- `Sources/ChamoisSeam/`:
  - `JSSeam.swift`: Swift 6 `~Copyable` zero-copy types (`JSReadView` with `@available(macOS 26, iOS 26, *)` `Span` views, `RootScope`, `DetachedBufferScope`), pre-shaped `JSRecord`, `@dynamicMemberLookup`/`@dynamicCallable` `JSHandle`.
  - `JSClass.swift`: Unified Swift class -> JS prototype chain, `instanceof`, JS `extends`, KeyPath and direct `@convention(c)` fast C-ABI properties (`CH_PIC_FAST_ACCESSOR`), weak identity map, lazy expandos.
  - `JSModule.swift`: Typed `JSModuleBuilder` for Expo-style native modules.
- `Sources/ChamoisCompile/`:
  - `Lexer.swift`, `Parser.swift`, `TypeScriptParser.swift`, `JSXParser.swift`, `AST.swift`, `Compiler.swift`, `ESModuleCompiler.swift`, `CompileStack.swift`: Pure-Swift JS/TS/JSX/TSX frontend, stack-guarded compilation (`CompileStack` / `StackGuard`), lazy dev function compilation (`lazy: true`), constant literal buffers (`CHBCLIT`), and bytecode emitter (read-only upvalues are unboxed; mutated upvalues use `ChUpvalCell`).
  - `LocalTable.swift`: The variables in scope of a function, with an index by name for functions with many variables (bundles in one function).
  - `ResumableFunctions.swift` + `RegisterFlow.swift`: `async` functions, generators, async generators, and top-level `await` as step functions (`LLP 0007#resumable-functions`). `RegisterFlow` finds in the finished bytecode which registers each `await` and `yield` must save.
  - `ArrayPatterns.swift`: The direct path of array patterns (`const [a, b] = list`) for plain arrays, without an iterator (`LLP 0007#array-patterns`).
  - `BlockFunctions.swift`: Functions in blocks of sloppy code: adds the `var` of the enclosing function and the copies to the syntax tree (`LLP 0007#functions-in-blocks`).
  - `ArgumentsLinks.swift`: Decides if a sloppy function needs the links between its parameters and `arguments` (`LLP 0007#links-of-arguments`).
  - `ModuleResolver.swift`: Cross-platform Node.js `node_modules` and `package.json` `exports`/`imports` resolver with order-preserving JSON parsing and lexical ESM detection.
- `Sources/ChamoisAOT/`:
  - `AOTEmitter.swift`: Bytecode -> GNU C11 code generator (includes `DispatchABI.h` directly).
  - `AllocLoopOpt.swift`: Allocating-loop versioning with LICM and scalar promotion.
  - `ArrayLoopOpt.swift`: Untyped JS array loop versioning (`PACKED_DOUBLE` flat `double *` and `PACKED_SV` exact `int64_t`/`double` loops with exact mid-loop bailout).
  - `LoopOpt.swift`: Counted-loop detection, `int64_t` specialization, chunked NEON `Uint8Array` summation, hoisted leaf-call loops.
  - `FastLeaf.swift`: Speculative `always_inline` value, terminal-`SET_PROP` mutating, and constructor leaf analysis (with nursery watermark rollback) and deduplicated SMI `FusedPropLeaf` dispatch.
  - `UnboxedNum.swift` / `TypedArrayLoopOpt.swift`: TypeScript Level 2 unboxed `: number` multi-function helpers and SIMD-friendly `TypedArray` compute loops.
  - `ClangAOTDriver.swift`: Invokes Clang to compile emitted C11 to `.dylib`/`.so`/`.dll` or static `.o`/`.a` archives and loads `ChAotModule` (supports `ubsan: true` in tests).
- `Sources/Chamois/Chamois.swift`, `JSModuleLoader.swift`, `JSWorker.swift`: Umbrella re-export module (`JSModuleLoader`, `evaluateModule`), Web `Worker` / `MessageChannel` / `MessagePort` / `BroadcastChannel`, and `VMCheckpoint`-fork-accelerated `JSWorkerTemplate`.
- `Sources/ChamoisNode/`: Opt-in Node.js built-in library (`node:assert`, `node:assert/strict`, `node:async_hooks`, `node:path`, `node:buffer` + global `Buffer`, `node:child_process`, `node:fs`, `node:fs/promises`, `node:http`, `node:https`, `node:net`, `node:tls`, `node:crypto`, `node:events`, `node:module`, `node:querystring`, `node:stream`, `node:stream/promises`, `node:stream/consumers`, `node:string_decoder`, `node:url`, `node:util`, `node:worker_threads`, `node:zlib`, `node:os`, `node:process` + global `process`), kept out of `ChamoisRuntime`.
- `Sources/ChamoisBench/`:
  - `main.swift`: Core kernel and Swift seam microbenchmarks (`--ibex3`, `--app-seam`, `--json`).
  - `Ibex3Suite.swift`: Exact `expo/ibex3` benchmark workloads (`--ibex3 --median`, optional `--filter <id>` and `--profile`).
  - `JsonBenchSuite.swift`: Standalone `JSON.parse` and `JSON.stringify` benchmark suite (`--json`).
  - `AppSeamSuite.swift`: Real-world Swift <-> JS timeline hydration and 1 MiB binary frame seam benchmarks (`--app-seam`).
  - `GcBenchSuite.swift`: GC pause and old-generation growth benchmark (`--gc`, optional `--filter`, `--nursery-mb`, `--old-mb`, `--max-old-mb`, `--jit`).
- `Sources/ChamoisTest262/main.swift`: Parallel Test262 conformance runner (`--suite`, `--filter`, `--exclude`, `--failures`, `--samples`, `--aot`, `--jit`, `--fuel`, `--nursery-kb`, `--vm new|fork|snapshot`, `--expect-failures`, `--write-failures`, `--debug-statements`, `--debug-hook`).
- `Tests/test262-expected-failures.txt`: The Test262 tests that fail now. The CI gate fails when a different test fails, or when a test of the list passes (then remove it from the list).
- `scripts/fetch-test262.sh`: Clones pinned `tc39/test262` checkout into `.test262/` (git-ignored).
- `Tests/ChamoisTests/ChamoisTests.swift`: Swift Testing suite covering interpreter, AOT parity, UBSan, `gcStress`, Swift classes, seam types, and JSON.
- `Tests/ChamoisTests/DictionaryShapeTests.swift`: Objects with a dictionary shape (more than 65,535 properties, delete churn, GC sweep, id reuse, rollback) and arrays with more than 65,536 elements. The expected strings come from Node.js.
- `Tests/ChamoisTests/ArraySortTests.swift`: `sort` and `toSorted` of arrays and typed arrays (input shapes, stability, default order, comparator errors, GC during comparisons, host calls, fuel, nested sorts on a thread with a small stack). The expected strings come from Node.js.
- `Tests/ChamoisTests/ArrayElementStorageTests.swift`: Arrays with named properties, accessors, read-only elements, and `match` results, and arrays that are frozen, sealed, or not extensible (`LLP 0001#array-element-storage`): 54 operations on each, and then all ways to read the array must agree. Also the named properties of arrays through the caches of the VM. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/AtomAndPropertyTableTests.swift`: The atom table (unique atoms, snapshots, and the hashes in `.chsnap` data) and `PropertyStore` (random operations against Swift arrays, copies, and `.chsnap` data with damaged shapes).
- `Tests/ChamoisTests/ObjectAssignTests.swift`: `Object.assign` with targets and sources that keep a different number of slots inline, accessors, index keys, symbols, 300 properties, and setters on `Object.prototype` that appear after the caches are warm. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/PropertyDefinitionTests.swift`: New properties of plain objects (object literals, classes, module exports, `Object.defineProperty`) and the names of methods and accessors, also for objects that need the general path. The expected string comes from Node.js.
- `Tests/ChamoisTests/RegExpCharacterClassTests.swift`: Random patterns with character classes that overlap, against short subjects. The expected string comes from Node.js.
- `Tests/ChamoisTests/RegExpLinearTests.swift`: Patterns that match in one pass without backtracking, and similar patterns that need it (`LLP 0001#regexp-tiers`). The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/RegExpCodeUnitTests.swift`: Patterns without the flags `u` and `v` on strings with surrogate pairs and lone surrogates, with and without the flag `i`: fixed patterns, classes over all code units, random patterns, and patterns with many loops, backtracking points, and steps. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/BuiltinCallTests.swift`: Builtins that the interpreter runs in C: native functions and tail calls of all kinds, the order of strings, `sort`, pure callbacks (`LLP 0003#pure-functions`), overflow slots, `in`, `match`, `split`, `localeCompare`, `size`, and values that `toJSON` and getters throw. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/CompiledCodeCallTests.swift`: Operations that AOT and JIT code does through shared functions in C (`LLP 0003#calls-of-builtins-from-compiled-code`): globals while the global object gets and loses properties, builtins of `Math`, `Object`, and `JSON`, `forEach` of Map and Set, and all kinds of typed arrays and indexes. A second test counts the calls of Swift after a new global. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/CompiledMethodCallTests.swift`: Method calls in AOT and JIT code (`LLP 0003#calls-of-builtins-from-compiled-code`): sites that see receivers of all kinds, methods that change, `call`, `apply`, and `bind`, getters, the `size` of collections, arguments that allocate, and too many nested calls, in a small and in a large module. A second test checks that the calls use fuel. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/InterpreterFastPathTests.swift`: Fast paths of the interpreter: `for of`, calls of builtins, element reads by receiver, object literals, `typeof`, calls with more or fewer arguments, and `JSON`. Each site sees many kinds of values. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/NumberTextTests.swift`: The text of numbers (`LLP 0001#number-text`), `Number` and `parseFloat` of strings, and powers: random bits, short decimals, sums, subnormal numbers, and numbers near powers of 2 and 10. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/RegExpReplaceTests.swift`: `replace` with a RegExp: functions that allocate, throw, or use the RegExp again, `lastIndex`, replacement strings, and strings that are not ASCII, also with code points above U+FFFF and lone surrogates. Also `test` and `exec` on such strings, and random patterns. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/TypedArrayFromTests.swift`: `TypedArray.from`, `TypedArray.of`, and typed array constructors with arrays, strings, array-likes, and iterables (`JSVM.iterableToList`): holes, getters, changed iterators, map functions that change the source, detached buffers. The runs use the interpreter, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/StringAppendBufferTests.swift`: Strings built with `s += x` in append buffers (`LLP 0002#string-append-buffers`): chains, older views, two chains, surrogate pairs, numbers, `concat`, many live views, and the growth of the old generation during a GC. The runs use nurseries of many sizes, `gcStress`, the JIT, and AOT code. The expected strings come from Node.js.
- `Tests/ChamoisTests/AOTRegisterRootTests.swift`: The registers that AOT code writes to its frame before a GC (`LLP 0002#c-rooting-and-initialization`): exceptions in loops, reads of a variable before its declaration, loops that allocate, result objects of small functions, and small objects with numbers. The nursery is full of strings that show a write through an old pointer. The runs use the interpreter and AOT code with UBSan, with 33 small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/ResultObjectTests.swift`: Small functions that return `{ ok, value }` and loops that check all properties of an object with them (`LLP 0004#inlined-result-objects`): forms that AOT code inlines, similar forms that need the normal call, and shape objects and keys that change. A second test looks at the generated code. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/JITHelperRootingTests.swift`: JIT helpers that use a heap argument after a call that can run a GC (writes to captured variables, closures that capture doubles, methods from getters), builtins that kept a value across an allocation (typed arrays from an iterable, the property names of a function), the template object cache after a GC, and the result array of `map` when a store runs a GC. The JIT runs use small nurseries. The expected strings come from Node.js.
- `Tests/ChamoisTests/IterationProtocolTests.swift`: The iteration protocol in C (`LLP 0003#iteration-in-c`): spread, `Array.from`, destructuring, `for of`, generators, `yield*`, and the builtins that read an iterable, with native iterators, iterables that log each call or throw, and changed prototypes. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/SpreadTests.swift`: Spread in array literals and calls (`LLP 0003#spread`): 13 forms of literals and 47 forms of calls, each with 50 values, changes of the new array and of the source, functions with a property `apply`, the order of steps, changed parts of the iteration protocol, and lists of many sizes. A second test checks that the usual cases do not call Swift. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ForOfLoopTests.swift`: `for...of` loops (`LLP 0003#for-of-loops-in-the-interpreter`): 27 forms of loops, each with about 55 iterables, iterables that change during the loop, changed parts of the iteration protocol before and during a loop, large loops, and loops that use up the fuel. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ArrayPatternTests.swift`: Array patterns (`LLP 0007#array-patterns`): declarations, parameters, loops, `catch`, and assignments, each with about 55 values, the order of steps, names before their declaration, and changed parts of the iteration protocol. A second test checks that a pattern makes no iterator objects. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/CapturedVariableTests.swift`: Variables that closures use, and names that nested functions and blocks declare again (`LLP 0007#captured-variables`): about 45 fixed programs, 70 random programs, async functions, functions that the lazy mode cannot defer (`LLP 0007#lazy-dev-function-compilation`), and a test that counts the cells in the bytecode. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/WithStatementTests.swift`: Writes of names inside `with` blocks: patterns, heads of loops, `var`, functions in blocks, closures, and direct `eval`. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ModuleBindingTests.swift`: Names in modules (`LLP 0007#es-module-graph-and-top-level-await`): about 60 declarations that hide an import or that a default value cannot see, exports from patterns, and exports of TypeScript namespaces. The runs use the interpreter, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/MicrotaskQueueTests.swift`: Queues with more than 255 microtasks (`queueMicrotask`, promise reactions, async functions, tasks that add tasks), also with a task limit for each drain. The runs use the interpreter, a small nursery, the JIT, AOT code with UBSan, and `gcStress`.
- `Tests/ChamoisTests/PromiseReactionTests.swift`: Promise jobs (`LLP 0007#promise-jobs`): the order of microtasks, promises and thenables as results, rejections, handlers of all kinds, combinators, async functions and their return values, long queues, old promises with young reactions, changed built-in objects, limits of tasks and fuel, checkpoints, forks, and snapshots with waiting jobs, and a second realm. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ResumableFunctionTests.swift`: `async` functions, generators, and async generators (`LLP 0007#resumable-functions`): about 60 programs with `await` in all kinds of statements and expressions, the same programs as TypeScript writes them with generators, `yield` in patterns and classes, `finally` with `break` and `return`, the order of microtasks, direct `eval`, very large functions, and suspended functions in forks and snapshots. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, code with debugger statements, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/ArgumentsTests.swift`: `arguments` and rest parameters: calls of all kinds with more arguments than parameters, also in functions with `try` (`LLP 0004#arguments-in-registers`), the links between parameters and elements in sloppy functions (`LLP 0007#links-of-arguments`), and random sloppy functions. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/NumberComparisonTests.swift`: Functions that compare a parameter with a number and then use it (`if (n < 3) return -n`), called with values of all types after 300 calls with numbers. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/RecursiveNumberFunctionTests.swift`: Recursive functions with number parameters, which AOT code can run without frames (`LLP 0004#fast-leaf-and-typed-aot`): 18 fixed and 36 random functions, with results of all types, `-0`, `NaN`, and functions that change. A second test checks which functions get the version with integers. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/UpdateExpressionTests.swift`: `x++` and `x--` in all forms with values of all types (`LLP 0007#postfix-updates`). The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ThrowingAssignmentTests.swift`: About 110 expressions that throw in the middle of an assignment in a `try` block (`LLP 0007#assignments-in-try-blocks`). The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/BlockFunctionTests.swift`: Functions in blocks of sloppy code (`LLP 0007#functions-in-blocks`), and the declarations that are syntax errors. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/TextDifference.swift`: `textDifference(actual, expected)`, which the tests with long expected strings use: a failed test then prints the first line and character that differ. `#expect(actual == expected)` prints no value on some platforms.
- `Tests/ChamoisTests/CompilerFrontendTests.swift`: Generated programs with many variables that hide each other in nested scopes, object literals that the compiler replaces with variables, chains of 20,000 operators (also on threads with stacks of 256 KiB to 48 MiB), and the source text of methods with all line terminators. The runs use the interpreter, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/BuiltinFastPathTests.swift`: Builtins with a C version or cached lookups (`LLP 0003#pic-invalidation-and-epochs`): `with`, `toReversed`, `toSpliced`, `fill`, `substr`, `concat`, `Object.prototype.toString`, `Math.random`, the traps of proxies, and `Reflect`, with changed prototypes, symbols, dictionary shapes, and random operations through proxies. Also rollback, forks, snapshots, and a second realm. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/ColdFramePromotionTests.swift`: Frames of a file-mapped `.chbc` function that stay in the raw, read-only code after the function becomes warm (`LLP 0003#pic-invalidation-and-epochs`): quickened sites, `try` and `catch` blocks, `Error.stack`, and the pc of debugger statement events. Each run checks that the interpreter did not write to the image. The expected strings come from Node.js.
- `Tests/ChamoisTests/CollectionTableMemoryTests.swift`: Loops that make many Maps and Sets and fill the nursery slowly (`LLP 0002#collection-table-memory`): the table memory starts minor GCs and, for tables that stay, major GCs. The runs use the interpreter, AOT code with UBSan, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/CollectionGCTests.swift`: Maps, Sets, WeakMaps, and WeakSets of all ages in minor GCs (`LLP 0002#collections-in-minor-gcs`): random operations against plain arrays, the list of the tables that a minor GC looks at, the collection directory (ids and tables that are used again, growth and shrink), rollback, fork, and snapshots. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, small marking slices, compacting major GCs, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/CollectionCompactionTests.swift`: Maps and Sets that remove their deleted entries (`LLP 0002#deleted-entries-of-maps-and-sets`): random operations with open iterators and changes during `forEach` and `for of` against a model that never removes an entry, the size of tables with entries that come and go, checkpoints with open iterators, and `.chsnap` data with damaged tables. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/CollectionConstructorTests.swift`: The constructors of Map, Set, WeakMap, and WeakSet: without a value (in C), with arrays, collections, and other iterables, in subclasses, and with changed prototypes; methods on receivers of a different kind, iterators of dead collections, and many collections with short lives. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/StringUTF16DecodeCacheTests.swift`: Index and length reads of non-ASCII strings. Index reads (`charCodeAt`, `s[i]`, `codePointAt`, `at`) use the UTF-16 decode cache (`LLP 0001#string-utf-16-decode-cache`): surrogates, three strings in one loop, new strings at the offsets of dead strings. The lengths of append buffer views use the buffer header (`LLP 0002#string-append-buffers`). Two loops must be linear. The runs use the interpreter, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/StringBytesTests.swift`: `join`, templates, `trim`, `repeat`, case, and `normalize` of non-ASCII strings, also with lone surrogates and with `toString` methods that allocate. Also canonically equivalent strings as constants, property names, symbols, and patterns (`LLP 0001#string-keys`). The runs use the interpreter, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/PrototypeChangeTests.swift`: Objects, arrays, functions, and prototypes that get a different prototype after the property caches know the old one (`LLP 0003#pic-invalidation-and-epochs`), the `Math` functions that the interpreter runs in C, and uninitialized variables in async functions. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/ProgramStartTests.swift`: The parts of a VM that the CLI installs at each start (`LLP 0006#program-start`): the install loads no JavaScript code, and lazy worker globals are the same as the globals of `JSWorkers.install` in 13 programs, also under `gcStress` and in forks.
- `Tests/ChamoisTests/PropertyCacheTests.swift`: Reads and writes that use the shared property caches (`LLP 0003#element-reads-without-a-property`): `length`, getters on far prototypes, reads past the end of arrays and strings, number keys, new fields in the overflow array, and random operations. Two tests check the caches after a rollback, and that reads past the end make no atoms. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/JSONToJSONTests.swift`: `JSON.stringify` with `toJSON` methods (inherited, own, from getters, on functions, arrays, and proxies), getters, and script code that changes the objects during the call (`LLP 0003#json-stringify`). The runs use the interpreter, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected strings come from Node.js.
- `Tests/ChamoisTests/JSONArrayTests.swift`: `JSON.stringify` of arrays (`LLP 0003#json-stringify`): random trees against a second writer in JavaScript, each place in the output buffer, cycles, arrays that script code changes in the middle, and holes. The runs use the interpreter, a mapped image, the JIT, AOT code with UBSan, small nurseries, and `gcStress`. The expected string comes from Node.js.
- `Tests/ChamoisTests/IntlCacheTests.swift`: The fast paths of `Intl` and `Date` strings: results do not depend on earlier calls, options with getters, the ASCII collation order against Foundation, digits against `String(format:)`, and `Date` strings against Node.js.
- `Tests/ChamoisTests/ForeignValueTests.swift`: `validateForeignValues` (`LLP 0005#cross-vm-isolation`): VMs reject the nursery values, the promoted values, and the built-in objects of other VMs, offset ranges are free again after a VM ends, and a VM with high offsets runs code, collects, trims, rolls back, and forks (interpreter, JIT, AOT code with UBSan, `gcStress`).
- `Tests/ChamoisTests/InspectorTests.swift`: `CDPSession` and `CDPInspectorServer` tests (breakpoints, steps, pause from a second thread, console, state export).
- `Tests/ChamoisTests/IncrementalGCTests.swift`, `ColdLaunchTests.swift`, `LazyPropertiesTests.swift`, `NativeClassTests.swift`, `BatchPropertiesTests.swift`, `SnapshotTests.swift`, `ChamoisNodeTests.swift`, `RealWorldCompatTests.swift`, `WebStreamsTests.swift`, `NetworkingTLSTests.swift`: Focused suites for incremental mark-sweep GC, `.chbc` v3 / `CHBCLIT` / lazy dev compilation, native lazy properties, `createClass`, batched properties, `.chsnap` / `VMCheckpoint`, `ChamoisNode`, real-world JS/TS/npm compatibility, WHATWG Streams / streaming `fetch`, and `WebSocket` / `node:tls` / `node:https`.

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
swift run -c release chamois-bench --gc

# Test262 regression gate (CI runs the same command)
swift run -c release chamois-test262 --suite built-ins --suite language --exclude built-ins/Temporal/ \
  --expect-failures Tests/test262-expected-failures.txt
# The same gate with forked VMs and with VMs from .chsnap data (CI runs both)
swift run -c release chamois-test262 --suite built-ins --suite language --exclude built-ins/Temporal/ \
  --expect-failures Tests/test262-expected-failures.txt --vm fork
# The same gate with a small nursery and no fuel limit (CI runs 4, 8, and 16 KiB, with and without --jit)
swift run -c release chamois-test262 --suite built-ins --suite language --exclude built-ins/Temporal/ \
  --expect-failures Tests/test262-expected-failures.txt --nursery-kb 4 --fuel 0

# JSI tests (need a React Native checkout for the JSI headers), also with GC stress
CHAMOIS_ENABLE_JSI=1 CHAMOIS_RN_JSI_PATH=/path/to/react-native/packages/react-native/ReactCommon/jsi swift run chamois-jsi-tests
CHAMOIS_JSI_GC_STRESS=1 CHAMOIS_ENABLE_JSI=1 CHAMOIS_RN_JSI_PATH=/path/to/react-native/packages/react-native/ReactCommon/jsi swift run chamois-jsi-tests

# Inspect emitted C11 for any ibex3 workload
swift run -c release chamois-bench --ibex3 --dump j1-1shape
```

## Critical Invariants (Do Not Break)

Detailed contracts live in `llp/foundation/` (`LLP 0001` through `LLP 0005`).

### 1. Single ABI Source of Truth (`DispatchABI.h`, `LLP 0001`)
- Every struct layout, tag constant, cell kind, flag bit, and `ChVmState` field is defined once in `Sources/CChamoisABI/include/DispatchABI.h`.
- `ChamoisAOT` emits `#include "DispatchABI.h"` directly from `Sources/CChamoisABI/include`. After editing `ChVmState` or any cell struct, always rebuild both `CChamoisABI` and `ChamoisTests` so Swift, `Dispatch.c`, `JSON.c`, and AOT modules stay layout-identical.

### 2. Generational GC & Rooting Discipline (`LLP 0002`)
- Chamois uses a generational GC (`GC.c` + `HeapCage.swift`): nursery allocations copy into the old generation on minor GC, and the old generation is collected by an incremental tri-color mark-sweep collector (with stop-the-world compaction only for snapshots or fallback). Any allocation (`heap.alloc`, `allocString`, `allocObjectCell`, `packSmallValue`, C slow-path callbacks) can trigger minor GC, an incremental mark/sweep slice, or major compaction and **relocate nursery cells (or old cells on compaction)**.
- `CH_CELL_ARRAY` cells (`ChSmallValueArrayCell` / `ChDoubleArrayCell`) store an optional inline expando `ChObjectCell` offset in their `pad` field (offset 12), which is traced directly by `GC.c`; always initialize `pad = 0` on fresh array cells and call `ch_check_write_barrier` when attaching a nursery expando to an old-gen array.
- **In Swift (`JSVM`, `Builtins`, `JSSeam`, `JSONBuiltin`):**
  - Pin any live `JSValue` across an allocating call using `pushTempRoot` / `tempRoot(at:)` / `popTempRoots(to:)` (or `RootScope` / `pinRoot`). Never hold a raw `HeapPtr32` or `UnsafeMutableRawPointer` into the cage across an allocation.
  - Keep `statePtr.pointee.nurseryPtr` and `heap.nurseryPtr` synchronized: call `syncFromC()` before Swift allocations/GC and `syncToC()` before returning to C. Inside native C helpers invoked via `SlowPaths.callNative` (which calls `syncFromC()` on entry and `syncToC()` on exit), call `syncToC()` before entering C and `syncFromC()` right after C returns if C bumped `vm->nurseryPtr`.
- **In C (`Dispatch.c`, `JSON.c`, generated AOT):**
  - Register in-flight heap values in `vm->cTempRoots` / `vm->cTempRootCount` (traced by `JSVM.visitRoots`) before calling any callback that may allocate or run GC, and re-derive raw pointers (`cage + off`) after any safepoint.
  - Initialize newly allocated cell headers and slots (`CH_SV_EMPTY`, `len = 0`) before any subsequent allocation that could trigger GC.
  - Call `ch_check_write_barrier(vm, containerOff, sv)` whenever storing a heap pointer `SmallValue` into an object or `SmallValueArrayCell` that may reside in old gen.
- **Host arena strings:** A `CH_CELL_STRING_EXT` cell with `CH_FLAG_HOST_ARENA` (a borrowed host string, or a view of a string append buffer, `LLP 0002#string-append-buffers`) is a nursery cell, and each GC clears the arena. Never keep its `ptr` across an allocation, and never put such a cell in old gen. The one old-gen cell with this flag is the mark of the snapshot writer (`markExternalStringsForSnapshotInlining`, `arenaId` 0, bytes outside the arena): do not treat the flag alone as proof of an arena pointer. Only the tail view of an append buffer can grow in place; never change bytes below `used`.
- **Verification:** Always verify GC-sensitive changes with `heap.gcStress = true` (triggers minor GC on every allocation).

### Shapes and Inline Slots (`LLP 0003`)
- Own-property PICs compare only the shape, then read slot `i` inline (`i < header.aux`) or from the overflow array. So every object with one shape must keep the same slots inline, even when objects have different inline capacities (`{}` has 4, `new F()` has 8, `JSON.parse` has one per key).
- `ShapeTable.transitionAdd(from:atomId:inlineCap:)` keeps this true: pass the object's `header.aux`, or `ShapeTable.allInline` when every object with the new shape keeps all its slots inline. Code that gives an object an existing shape directly (Object.assign, JSON.parse templates, pre-built shapes) must keep the same rule.
- Shapes whose identity marks an internal kind (Date, Promise, collections, iterators, `arguments`, host classes) use `unique: true`, so that script code cannot build a plain object with that shape.
- A shared shape has at most 65,535 slots. An object with more properties, or with 16 or more slots that deletes left, gets a dictionary shape (`LLP 0003#dictionary-shapes`): one object per shape, and a new shape id for each change. Never put a dictionary shape id in a PIC, in JIT code, or in a cached shape transition, and never give it to a second object (`CH_SHAPE_IS_DICT`, `ShapeTable.isDictionary`).
- The `length` of an array can be larger than the `len` of its dense storage (`LLP 0001#array-element-storage`). Code that reads elements from the storage compares the index with `len`. Before a call of `arraySetDenseElement`, check `arrayStoresDensely`.

### Source Positions, Debugger Markers, and Call Depth (`LLP 0001`)
- `Error.stack`, the profiler, and the debugger find the line of a frame from `ip - 1`. This is correct only while the interpreter calls `ch_sync_before_slow` before each call that can leave the interpreter. Compiler passes that move instructions must keep the `pc` values of the position table correct.
- `CH_OP_NOP` with operand A != 0 is a debugger marker (`CH_NOP_STATEMENT`, `CH_NOP_DEBUGGER_STMT`). Do not let fusion or another pass rewrite or remove these instructions in code that was compiled with `debugStatements: true`.
- A call that is too deep throws a catchable `RangeError` in the interpreter, AOT code, and JIT code. Test all three when you change frame or register stack code. On secondary threads with small stacks (such as 512 KiB macOS GCD / Swift Testing worker threads), `CompileStack` routes debug compilation to a large-stack worker and `JSVM.callLocked` / `ArraySort` check `nativeStackIsLow()` so deep recursion throws `RangeError` instead of hitting the stack guard page (`SIGBUS`).
- The old generation grows inside reserved address space (`LLP 0002#old-generation-growth`). Cells never move to a new cage, and C code reads only `vm->oldPtr` / `vm->oldEnd`.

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
