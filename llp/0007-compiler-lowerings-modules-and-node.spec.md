# LLP 0007: Compiler Lowerings, Module Graph, and Opt-In Node Built-ins

**Type:** Spec
**Status:** Active
**Systems:** ChamoisCompile, ChamoisVM, Chamois, ChamoisNode
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
**Related:** LLP 0000, LLP 0002, LLP 0003, LLP 0006

## ES2025 Class, Super, and Try/Finally Lowerings

`Sources/ChamoisCompile/Compiler.swift` preserves exact ES2025 evaluation order and realm semantics in several non-obvious lowerings:
- **Derived constructor boxed `__ch_this`:** Every derived class constructor boxes `__ch_this` in a `ChUpvalCell` initialized to `CH_ETAG_EMPTY`. `super(...)` looks up the live super constructor via `__ch_get_super_ctor` (`[[GetPrototypeOf]]` on the class), evaluates arguments before checking `IsConstructor`, and binds the cell via `__ch_bind_this_cell` (throwing `ReferenceError` on a second `super()` without mutating `this` or re-running instance field initializers).
- **Caller-realm uninitialized-`this` return:** Derived constructor `return;` and `return undefined;` paths read `__ch_this` via `__ch_peek_this_cell` (which returns raw `CH_ETAG_EMPTY` without throwing inside the callee) so `L_ret_construct` (`Dispatch.c`) and `JSVM.constructValue` pop back to the caller frame and throw `ReferenceError` in the **caller** realm per ES2025 `[[Construct]]`.
- **`super.x` and `super[k]` evaluation order:** Evaluate `GetThisBinding()` before computing the key, evaluate `GetSuperBase()` (`__ch_super_base`, allowing `null`) before `ToPropertyKey`, evaluate the assignment RHS before throwing `TypeError` on a `null`/`undefined` super base, and never call `ToPropertyKey` on `delete super[k]`.
- **Class heritage and static elements:** The `extends` heritage expression executes in strict mode with an inner immutable lexical binding for the class name already opened in TDZ before the heritage evaluates. Static fields and static initialization blocks run in interleaved source order (`ClassField.staticBlockIndex`) with separate `var` scopes per static block.
- **`try`/`finally` completion values and `keepOuterScope`:** `emitTryCatchStmt` saves/restores completion values across `finally` blocks (preserving `try` values on normal `finally` completion while clearing/replacing on abrupt `break`/`continue` in `finally`). `preRegisterLexDecls(in: tryBody)` MUST stay guarded by `if !keepOuterScope` so destructuring helpers that emit synthetic `.tryCatch(..., keepOuterScope: true)` at top level do not shadow outer bindings.

## Async Generators and Async Iteration

`Sources/ChamoisCompile/GeneratorLowering.swift` and `Sources/ChamoisVM/JSIPrimitives.swift` implement ES2025 async generator tick ordering:
- **Implicit vs explicit `return`:** Only `return expr;` (`expr != nil`) awaits `expr` before completing the async generator; bare `return;` must NOT emit an extra `await undefined` tick.
- **`yield*` Promise preservation:** Inside an async generator, `yield*` MUST NOT `await` `innerResult.value` before yielding it (`yield` awaits its operand, `yield*` passes the inner iterator's `value` directly to `AsyncGeneratorYield`). When `.return(arg)` is forwarded into an inner iterator that has no `.return` method, `yield*` MUST `await arg` before completing.
- **Species-free `for-await-of` continuation:** `AsyncFromSyncIteratorContinuation` (`Builtins.swift`) calls `__ch_perform_promise_then` directly rather than `Promise.prototype.then` so `for-await-of` over a sync iterator yielding Promises does not perform a second `SpeciesConstructor` lookup.

## JSX and TSX Lazy Pull-Lexing

Plain `.js` and `.ts` files pre-tokenize eagerly via `Lexer.tokenize()` with zero overhead from JSX support. `.jsx` and `.tsx` switch to `JSXTokenStream` (`Sources/ChamoisCompile/JSXParser.swift`, on-demand pull lexing) because raw JSX text (apostrophes, slashes, HTML entities) is not valid JS tokens:
- Deferred lex errors stay buffered as `.eof` during speculative lookahead (such as generic arrow `<T,>(...) =>` or parenthesized JSX `(<div />)` checks) and only throw if the parser actually commits to that token.
- `Lexer.braceFrames` tracks nested template `${...}` vs JSX `{...}` containers so arbitrarily nested template-in-JSX-in-template expressions close the right delimiter.
- `TypeScriptParser.tsReplaceCurrentToken` shifts `JSXTokenStream.spans[pos].start` by 1 byte when splitting `>>` / `>>>` so generic JSX opening tags like `<List<Array<number>>>text</List>` rewind to the exact closing `>` byte.
- JSX lowers purely in the frontend AST (classic `factory`/`fragment` or React 17+ automatic `jsx`/`jsxs`/`Fragment` synthetic imports with `key` extraction, driven by `JSXOptions` and `@jsx`/`@jsxFrag`/`@jsxRuntime`/`@jsxImportSource` pragmas), leaving bytecode, GC, AOT, and JIT untouched.

## ES Module Graph and Top-Level Await

`Sources/ChamoisCompile/ESModuleCompiler.swift`, `Sources/ChamoisVM/BuiltinsES2025.swift`, and `Sources/Chamois/JSModuleLoader.swift` enforce ES2025 module semantics:
- **Hoisted anonymous default functions:** `export default function() {}` (including generator and async variants) compiles as a hoisted `.funcDecl` with synthetic local binding `__ch_def*` whose runtime `.name` is `"default"`. Top-level `.funcDecl`s also hoist to state 0 in `AsyncLowering.build` so circular importers see them before `await`.
- **Indirect re-export promotion:** Per ES2025 `ParseModule` step 10.a.ii, local exports whose local name matches an imported binding (`import { x } from "./a"; export { x }` or `import * as ns from "./a"; export { ns }`) are converted from `localExports` into `reexports` so `export *` ambiguity checks trace back to the originating module binding or namespace.
- **Dynamic `import()` and `import.meta`:** `import.meta` has a `null` prototype. `__ch_dynamic_import` synchronously validates `ToString(specifier)` and enumerates own enumerable string keys of `options.with` once into a plain null-prototype snapshot, then enqueues the host `dynamicImportHandler` on the microtask queue (`vm.queueMicrotask`) so dynamic `import()` never preempts synchronous DFS module evaluation. `eval()` (`Sources/ChamoisVM/DynamicCode.swift`) compiles its code with `vm.activeScriptOrModuleName()` as `moduleName`, so relative dynamic `import()` inside `eval` resolves against the enclosing script or module. The module of `eval` code has no `sourceURL`: its lines are not lines of the calling file, so a breakpoint in that file must not match them. `activeScriptOrModuleName()` reads the name of such a module from its entry function, so a function from `eval` code that runs later still gives the script.
- **Top-level `await` cycles and raw errors:** Compiled TLA modules guard dependency waiting with `var __ch_dp = __ch_mod_eval_deps(); if (__ch_dp !== undefined) { await __ch_dp; }` so TLA modules without pending async dependencies run synchronously up to their first `await` without blocking sibling sync modules. `JSModuleLoader` tracks Tarjan SCC `cycleRoot` across the DFS stack so importers of cyclic async modules wait on and propagate errors from `cycleRoot`, and caches raw thrown JS exception values (`evalErrorRoot` via `peekPendingExceptionValue()` / `throwJSValue(_:)`) so repeated imports reject with the exact same JS value.

## Node.js Module Resolution and CommonJS Interop

`ModuleResolver` (`Sources/ChamoisCompile/ModuleResolver.swift`) resolves relative paths, `file://` URLs, TS/JSX extension rewrites (`.js` -> `.ts`/`.tsx`, `.jsx` -> `.tsx`, `.mjs` -> `.mts`, `.cjs` -> `.cts`), `#` subpath `"imports"`, package self-references, and ancestor `node_modules` (plus `NODE_PATH`):
- `package.json` `"exports"` and `"imports"` MUST be parsed with the order-preserving `OrderedJSON` parser (never Foundation `JSONSerialization`) because Node.js conditional resolution depends on JSON key declaration order; unordered dictionaries can let `"default"` beat `"import"` or `"require"`.
- Resolved paths are canonicalized via `resolvingSymlinksInPath()` so symlinked packages (`pnpm`, npm workspaces) resolve their own transitive dependencies beside their real location and share a single module instance in `JSModuleLoader`.
- `JSModuleLoader` (and convenience `JSVM.evaluateModule` / `LockedJSVM.evaluateModuleAsync`) is part of the public `Chamois` library API (with `CLIModuleLoader` in `ChamoisCLI` as a thin wrapper for CLI flags and embedded standalone bundles), supporting ESM, CommonJS, JSON, virtual in-memory modules, lazy host built-in modules (`registerBuiltinModule`), dynamic `import()`, top-level `await`, and optional C11 AOT per module.
- `ModuleResolver.containsESModuleSyntax` performs a fast lexical top-level scan (skipping strings, templates, comments, and regexes) so minified single-line ESM bundles (such as Preact's `.module.js` without `"type": "module"`) are recognized as ESM rather than CommonJS.
- CommonJS modules execute inside `(function(exports, require, module, __filename, __dirname) { ... })` with circular `require()` support (`module` rooted before body execution) and expose `default` plus live named getters for own enumerable `module.exports` keys to ESM importers.

## Opt-In Node.js Built-ins (`ChamoisNode`)

Node.js standard library modules (`node:path`, `node:buffer` + global `Buffer`, `node:fs`, `node:fs/promises`, `node:crypto`, `node:events`, `node:url`, `node:util`, `node:os`, `node:process` + global `process`) live in a separate opt-in `ChamoisNode` library product rather than `ChamoisRuntime`:
- iOS and sandboxed mobile embedders linking `ChamoisRuntime` incur zero binary overhead and zero host filesystem/OS API surface.
- Embedders opting in via `vm.installNodeBuiltins(options:)` (or `NodeBuiltins.install(on:loader:options:)`) can choose `.default` or `.sandboxed` (pure in-memory modules without `node:fs`, `node:os`, or host `process.env`).
- Built-in modules plug lazily into `JSModuleLoader.registerBuiltinModule(canonicalName:aliases:provider:)` so both `node:*` and bare specifiers share one module instance across ESM `import`, dynamic `import()`, and CommonJS `require()`.
- Portable OS metadata, constant-time byte comparison, reverse needle search, and HMAC-SHA live in `CChamoisABI/Platform.c` (macOS, iOS, Linux, Windows). Every registered native function obeys the stateless `snapshotKey` invariant (`LLP 0006`) and binds via `NodeBuiltins.makeSnapshotHostBinder()`.

## Constant Literal Buffers

Large bundles (such as React Native style tables, i18n dictionaries, and config arrays) spend substantial code size and cold-launch time executing per-property `LOAD_CONST` + `SET_PROP` / `SET_ELEM` sequences. Chamois packs constant object and array templates into deduplicated flat tables materialized by two single-word opcodes (`CH_OP_NEW_OBJ_BUF = 65`, `CH_OP_NEW_ARR_BUF = 66`):

- **Compiler eligibility (`Compiler.swift`):** Plain object literals with a leading prefix of 2..255 unique, non-`__proto__`, non-internal constant key-value pairs (`undefined`, `null`, boolean, number including unary `-`/`+`, string) emit `CH_OP_NEW_OBJ_BUF` for the prefix followed by ordinary `SET_PROP` for any dynamic tail. Plain array literals of 3..4,096 constant primitive elements emit `CH_OP_NEW_ARR_BUF`, choosing `PACKED_DOUBLE` (flat IEEE-754 `double[]`) when all elements are numbers containing at least one non-SMI double, or `PACKED_SV` (`ChLitEntry[]`) otherwise.
- **Zero-copy `.chbc` v2 `CHBCLIT\x01` section (`BytecodeFile.swift`):** An optional 8-byte-aligned trailing section after `CHBCDBG\x01` (`litSectionMagic = "CHBCLIT\x01"`) stores flat `ChLitEntry` (16 B), `ChLitObjDesc` (16 B), `ChLitArrDesc` (16 B), and raw `double` pools in native ABI layout so `MappedBytecodeImage` points `ChLitBufTable` directly into the `mmap` image with zero decoding on launch. Backward compatibility is preserved for `.chbc` v2 files without `CHBCLIT\x01`.
- **Fresh owned doubles and per-VM shape cache (`DispatchABI.h`, `SlowPaths.swift`):** `ChLitObjCache` is allocated per VM (never inside the shared `mmap` image) and caches the final `shapeId` after the first slow materialization. On the pure-C fast path (`ch_new_obj_buf_fast`, `ch_new_arr_buf_fast`), every `CH_LIT_DOUBLE` entry allocates a fresh `CH_CELL_BOXED_DOUBLE` with `CH_FLAG_BOXED_OWNED` inside the nursery bump (rolling back `vm->nurseryPtr` on bailout) so in-place numeric slot mutations on one instance can never alias another.

## Lazy Dev Function Compilation

Development bundles (such as Metro reloads in React Native) deliver megabytes of uncompiled JS where only ~5% of functions execute during boot. Opt-in lazy compilation (`JSCompiler.compile(..., lazy: true)`, `JSVM.evaluate(..., lazy: true)`, `chamois --lazy`, and automatic in `ChamoisJSI` for uncompiled scripts `>= 16 KiB` when `!debugStatements`) defers parsing and bytecode emission of top-level function bodies until first call:

- **Byte-level body skipping (`Lexer.swift`):** At top-level `function [name](params) { ... }` (non-async, non-generator), `Lexer.skipLazyFunctionBody` scans matching `{ ... }` bytes while tracking strings, nested template `${ ... }`, line/block comments, and regex vs division disambiguation (using a condition-paren stack and EOL lookback), detects leading `"use strict"` directives, records exact UTF-8 byte offsets and starting `(line, col)`, and emits a single `.lazyBody` token. Malformed input falls back to eager lexing.
- **Eligibility and deferred metadata (`Compiler.swift`, `Bytecode.swift`):** Top-level plain functions with zero enclosing local/upvalue captures emit a placeholder `FunctionBytecode` carrying `LazyFunctionDesc` (and a shared `BytecodeModule.lazySource`), while functions nested inside unbraced `for (let ...)` or `with` statements compile eagerly so lexical captures stay exact. `Function.prototype.toString()`, `.length`, and `.name` read directly from `lazySource` and metadata without compiling the function.
- **On-demand compilation (`JSVM.prepareFunctionLocked`):** Uncompiled lazy functions install `prepStub` in `ChFuncMeta.code`. On first invocation, `prepareFunctionLocked` invokes `DynamicCodeCompiler.compileLazyFunction` (preserving exact source line/column numbers for `Error.stack` and enclosing strict mode), patches `ChFuncMeta` and `ChFuncOrigin` in place, and expands the active call frame's register window (`fp->regs[oldNumRegs ..< newNumRegs]`, throwing `RangeError` if exceeding `regEnd`) before resuming execution. Syntax errors in deferred bodies throw a catchable `SyntaxError` on first call.
