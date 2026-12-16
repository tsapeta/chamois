# LLP 0000: Chamois Engine Overview and Design Principles

**Type:** Explainer
**Status:** Active
**Systems:** Core, VM, Compile, AOT, Seam, CLI
**Role:** Root
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
**Related:** LLP 0001, LLP 0002, LLP 0003, LLP 0004, LLP 0005

## Overview

Chamois is a zero-JIT, Swift-native JavaScript and TypeScript engine targeting Swift 6 on macOS 14+, iOS 17+, Linux (`x64`/`arm64`), and Windows (`x64`/`arm64`) with zero external SwiftPM dependencies.

It combines four layers:
- Ahead-of-time register bytecode (`.chbc` v2, zero-copy file-mapped)
- A handwritten C11 bytecode interpreter (`preserve_none` + `musttail` on Apple/Linux, computed-goto on Windows)
- Selective GNU C11 native AOT compilation (dynamic `.dylib`/`.so`/`.dll` and App Store-safe static `.a` archives)
- A zero-copy Swift 6 interop seam (`JSRecord`, `JSClass`, `~Copyable` lifetime views, and native `async`/`await` <-> JS `Promise` bridging)

## Architecture

Modules form a strict DAG with zero circular dependencies:

```text
CChamoisABI (C11 ABI, interpreter, opt-in ARM64 JIT, GC, JSON, RegExp, locks, OS/crypto)
  -> ChamoisCore (JSValue, HeapCage, Bytecode, MappedBytecodeImage, PlatformLock)
    -> ChamoisVM (JSVM, ShapeTable, SlowPaths, Builtins, Intl, EventLoop, WebGlobals, Profiler)
      -> ChamoisSeam (JSRecord, JSClass, JSModule, ~Copyable zero-copy views)
      -> ChamoisAOT (AOTEmitter, LoopOpt/AllocLoopOpt/ArrayLoopOpt/FastLeaf, ClangAOTDriver)
    -> ChamoisCompile (JS/TS/JSX/TSX Lexer, Parser, AST, Bytecode Compiler, ModuleResolver)
  -> Chamois (umbrella re-export, JSModuleLoader, JSVM.evaluateModule / LockedJSVM.evaluateModuleAsync)
    -> ChamoisNode (opt-in Node.js built-ins: path, buffer, fs, fs/promises, crypto, events, url, util, os, process)
    -> ChamoisCLI (`chamois`), ChamoisCompilerCLI (`chamoisc`), ChamoisBench, ChamoisTest262
```

Optional React Native / Expo JSI integration (`ChamoisJSI` / `CChamoisJSI`) is gated behind `CHAMOIS_ENABLE_JSI=1`.

## Key Decisions

### Zero-JIT by default (with opt-in desktop ARM64 JIT)

iOS App Store binaries cannot allocate writable+executable JIT pages. Chamois stays zero-JIT by default across all platforms and compiles `JIT.c` out to zero-byte stubs on iOS, tvOS, visionOS, watchOS, and Windows, achieving near-JIT and above-JIT throughput through its C11 interpreter paired with ahead-of-time C11 compilation (`chamois compile-aot --target ios-arm64`). On macOS and Linux ARM64, an opt-in runtime JIT (`CH_ENABLE_JIT=1`, off unless `--jit` or `JSVM.jitEnabled = true`) can tier up warm functions directly from bytecode and live `ChPic4` caches; its soundness and lifecycle invariants live in `LLP 0004`.

### Zero external SwiftPM dependencies

Chamois links no C++ runtime, no bundled ICU tables, and no external Swift packages. ECMA-402 `Intl` uses public Apple `Foundation` APIs on Apple platforms and portable Swift/Foundation fallbacks on Linux and Windows. Pure-C SHA-1/256/384/512 and POSIX/WinSock2 TCP sockets live in `CChamoisABI/Platform.c` so `crypto.subtle` and the CDP inspector work identically without `CryptoKit` or third-party packages.

### Release-only unchecked exclusivity

`Package.swift` has zero `unsafeFlags` by default so downstream SwiftPM and Xcode packages can depend on Chamois by semver tag (`from: "0.4.0"`). Official release CLI and benchmark builds set `CHAMOIS_FAST_BUILD=1`, which passes `-enforce-exclusivity=unchecked` to runtime targets in `.release` configuration only (saving 40% to 60% on short builtin calls that read `JSVM` and `HeapCage` fields frequently) and `-O3` on `CChamoisABI`. Debug builds, `swift test`, and default semver consumers keep dynamic exclusivity checks enabled.

### JSX/TSX lazy pull-lexing and pragma lowering

Plain `.js` and `.ts` files pre-tokenize eagerly via `Lexer.tokenize()` with zero overhead from JSX support. `.jsx` and `.tsx` switch to `JSXTokenStream` (on-demand pull lexing) because raw JSX text (apostrophes, slashes, HTML entities) is not valid JS tokens:
- Deferred lex errors stay buffered as `.eof` during speculative lookahead (such as generic arrow `<T,>(...) =>` or parenthesized JSX `(<div />)` checks) and only throw if the parser actually commits to that token.
- `Lexer.braceFrames` tracks nested template `${...}` vs JSX `{...}` containers so arbitrarily nested template-in-JSX-in-template expressions close the right delimiter.
- `TypeScriptParser.tsReplaceCurrentToken` shifts `JSXTokenStream.spans[pos].start` by 1 byte when splitting `>>` / `>>>` so generic JSX opening tags like `<List<Array<number>>>text</List>` rewind to the exact closing `>` byte.
- JSX lowers purely in the frontend AST (classic `factory`/`fragment` or React 17+ automatic `jsx`/`jsxs`/`Fragment` synthetic imports with `key` extraction, driven by `JSXOptions` and `@jsx`/`@jsxFrag`/`@jsxRuntime`/`@jsxImportSource` pragmas), leaving bytecode, GC, AOT, and JIT untouched.

### Node.js module resolution and CommonJS interop

`ModuleResolver` resolves relative paths, `file://` URLs, TS/JSX extension rewrites (`.js` -> `.ts`/`.tsx`, `.jsx` -> `.tsx`, `.mjs` -> `.mts`, `.cjs` -> `.cts`), `#` subpath `"imports"`, package self-references, and ancestor `node_modules` (plus `NODE_PATH`):
- `package.json` `"exports"` and `"imports"` MUST be parsed with the order-preserving `OrderedJSON` parser (never Foundation `JSONSerialization`) because Node.js conditional resolution depends on JSON key declaration order; unordered dictionaries can let `"default"` beat `"import"` or `"require"`.
- Resolved paths are canonicalized via `resolvingSymlinksInPath()` so symlinked packages (`pnpm`, npm workspaces) resolve their own transitive dependencies beside their real location and share a single module instance in `JSModuleLoader`.
- `JSModuleLoader` (and convenience `JSVM.evaluateModule` / `LockedJSVM.evaluateModuleAsync`) is part of the public `Chamois` library API (with `CLIModuleLoader` in `ChamoisCLI` as a thin wrapper for CLI flags and embedded standalone bundles), supporting ESM, CommonJS, JSON, virtual in-memory modules, dynamic `import()`, top-level `await`, and optional C11 AOT per module.
- `ModuleResolver.containsESModuleSyntax` performs a fast lexical top-level scan (skipping strings, templates, comments, and regexes) so minified single-line ESM bundles (such as Preact's `.module.js` without `"type": "module"`) are recognized as ESM rather than CommonJS.
- CommonJS modules execute inside `(function(exports, require, module, __filename, __dirname) { ... })` with circular `require()` support (`module` rooted before body execution) and expose `default` plus live named getters for own enumerable `module.exports` keys to ESM importers.

### Opt-in Node.js built-ins (`ChamoisNode`)

Node.js standard library modules (`node:path`, `node:buffer` + global `Buffer`, `node:fs`, `node:fs/promises`, `node:crypto`, `node:events`, `node:url`, `node:util`, `node:os`, `node:process` + global `process`) live in a separate opt-in `ChamoisNode` library product rather than `ChamoisRuntime`:
- iOS and sandboxed mobile embedders linking `ChamoisRuntime` incur zero binary overhead and zero host filesystem/OS API surface.
- Embedders opting in via `vm.installNodeBuiltins(options:)` (or `NodeBuiltins.install(on:loader:options:)`) can choose `.default` or `.sandboxed` (pure in-memory modules without `node:fs`, `node:os`, or host `process.env`).
- Built-in modules plug lazily into `JSModuleLoader.registerBuiltinModule(canonicalName:aliases:provider:)` so both `node:*` and bare specifiers share one module instance across ESM `import`, dynamic `import()`, and CommonJS `require()`, while `StandaloneBuilder` leaves built-in specifiers external so bundled binaries resolve them at runtime.
- Portable OS metadata, constant-time byte comparison, reverse needle search, and HMAC-SHA live in `CChamoisABI/Platform.c` (macOS, iOS, Linux, Windows). Every registered native function is stateless and carries a symbolic `snapshotKey` bound by `NodeBuiltins.makeSnapshotHostBinder()` so `.chsnap` heap snapshots round-trip cleanly.

### Cross-platform standalone bundling

`chamois build` embeds compiled bytecode (scripts, ES modules, CommonJS wrappers, JSON, and resolved `node_modules` graphs with per-module `resolvedSpecifiers` maps), optional AOT libraries (`--aot`), or a pre-warmed `.chsnap` v1 heap snapshot (`--snapshot`, bundle flag bit 2, restoring warmed heap state and invoking exported `main`/`default` or `globalThis.main` with live `Chamois.args`) directly into a copy of the `chamois` executable:
- macOS injects a dedicated `__CHAMOIS,__bundle` Mach-O segment when the stub has enough header padding (such as under `CHAMOIS_FAST_BUILD=1` with `-headerpad 0x400`), or falls back cleanly to an 8-byte-aligned `CHMBTAIL` overlay inside `__LINKEDIT` right before `LC_CODE_SIGNATURE` when built without `-headerpad`, then strips local debug symbols and ad-hoc signs the binary.
- Linux (ELF) and Windows (PE) append an 8-byte aligned payload followed by a 16-byte trailer (`[uint64_le payloadLen]["CHMBTAIL"]`), read directly from the executable on launch.

## Corpus Map

- [LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism](./0001-binary-abi-and-ieee754.spec.md)
- [LLP 0002: Moving Generational GC and Rooting Discipline](./0002-generational-gc-and-rooting.spec.md)
- [LLP 0003: Hidden-Class Shapes and Inline Caches](./0003-shapes-and-inline-caches.spec.md)
- [LLP 0004: C11 AOT and Opt-In ARM64 JIT Soundness, Bailouts, and Static Archives](./0004-aot-soundness-and-bailouts.spec.md)
- [LLP 0005: Swift 6 Zero-Copy Seam and Concurrency Model](./0005-swift-seam-and-concurrency.decision.md)
