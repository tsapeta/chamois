# LLP 0000: Chamois Engine Overview and Design Principles

**Type:** Explainer
**Status:** Active
**Systems:** Core, VM, Compile, AOT, Seam, JSI, Node, CLI
**Role:** Root
**Author:** Tomasz Sapeta
**Date:** 2026-12-17
**Related:** LLP 0001, LLP 0002, LLP 0003, LLP 0004, LLP 0005, LLP 0006, LLP 0007, LLP 0008

## Overview

Chamois is a Swift-native JavaScript and TypeScript engine that is designed to run without a JIT, targeting Swift 6 on macOS 14+, iOS 17+, Android (API 24+, `arm64`/`x64`), Linux (`x64`/`arm64`), and Windows (`x64`/`arm64`) with zero external SwiftPM dependencies.

It combines four layers:
- Ahead-of-time register bytecode (`.chbc` v4, file-mapped, with code that the VM decodes at the first call)
- A handwritten C11 bytecode interpreter (`preserve_none` + `musttail` on Apple/Linux, computed-goto on Windows)
- Selective GNU C11 native AOT compilation (dynamic `.dylib`/`.so`/`.dll` and App Store-safe static `.a` archives)
- A zero-copy Swift 6 interop seam (`JSRecord`, `JSClass`, `~Copyable` lifetime views, and native `async`/`await` <-> JS `Promise` bridging)

## Architecture

Modules form a strict DAG with zero circular dependencies:

```text
CChamoisABI (C11 ABI, interpreter, opt-in ARM64 JIT, GC, shapes/atoms, collections, built-ins, JSON, RegExp, locks, OS/crypto)
  -> ChamoisCore (JSValue, HeapCage, Bytecode, MappedBytecodeImage, PlatformLock)
    -> ChamoisVM (JSVM, ShapeTable, SlowPaths, Builtins, Intl, TextCoding, EventLoop, Profiler)
      -> ChamoisWeb (opt-in Web/WinterCG globals: WebGlobals, WebClasses, WebEvents, WebBlob, WebCompression, WebStreams, WebFetch, WebSocket; excluded from ChamoisRuntime/ChamoisJSI)
      -> ChamoisSeam (JSRecord, JSClass, JSModule, ~Copyable zero-copy views)
      -> ChamoisAOT (AOTEmitter, LoopOpt/AllocLoopOpt/ArrayLoopOpt/FastLeaf, ClangAOTDriver)
    -> ChamoisCompile (JS/TS/JSX/TSX Lexer, Parser, AST, Bytecode Compiler, ModuleResolver)
      -> ChamoisInspector (Chrome DevTools Protocol session and WebSocket server; needs ChamoisVM too)
  -> Chamois (umbrella re-export, JSModuleLoader, JSVM.evaluateModule / LockedJSVM.evaluateModuleAsync)
    -> ChamoisNode (opt-in Node.js built-ins: assert, assert/strict, path, buffer, child_process, fs, fs/promises, crypto, events, module, querystring, string_decoder, url, util, zlib, os, process)
    -> ChamoisCLI (`chamois`), ChamoisCompilerCLI (`chamoisc`), ChamoisBench, ChamoisTest262
```

Optional React Native / Expo JSI integration (`ChamoisJSI` / `CChamoisJSI`) is gated behind `CHAMOIS_ENABLE_JSI=1`.

## Key Decisions

### No JIT by design, with an opt-in JIT variant

iOS App Store binaries cannot allocate writable+executable JIT pages. Chamois is designed to reach near-JIT and above-JIT throughput without a JIT: a tight C11 interpreter paired with ahead-of-time C11 compilation (`chamois compile-aot --target ios-arm64`), so hot functions compile to native machine code at build time with zero runtime code generation. This is the default on every platform, and the only mode on iOS and Windows.

An ARM64 runtime JIT (`Sources/CChamoisABI/JIT.c`) is an opt-in variant for hosts that can map executable memory. It is compiled only on macOS and Linux `arm64` (`CH_ENABLE_JIT=1` in `Package.swift`); on iOS, tvOS, visionOS, watchOS, and Windows, `JIT.c` compiles to zero-byte stubs. It is off at run time unless the host sets `JSVM.jitEnabled = true` (CLI: `--jit`, `--jit-threshold <n>`). It compiles warm functions from bytecode and live inline caches to machine code with the `ChAotFn` ABI, so JIT code, AOT code, and the interpreter call each other through the same frames. Its soundness and lifecycle invariants live in `LLP 0004`. No design decision may depend on the JIT: every feature must work, and must be tested, with the JIT off.

### C11 engine core with idiomatic host facades

Performance-critical and size-sensitive engine internals belong in C11 (`CChamoisABI`), while every public embedding API stays idiomatic and object-oriented in its host language:

- **One small, fast C11 engine core:** VM execution, GC, shapes, atoms, collections, built-in routines, and core JS runtime semantics live in `CChamoisABI` so Swift, C++/JSI, and a future Kotlin/JNI host share one implementation with minimal binary size and no Swift runtime dependency on non-Apple platforms.
- **Idiomatic OO public APIs per host language:** C headers are an internal ABI, never the user-facing API. Swift callers use `ChamoisSeam` (`JSVM`, `JSHandle`, `JSClass`, `JSModuleBuilder`, `~Copyable` zero-copy views, `async`/`await`; [LLP 0005](./0005-swift-seam-and-concurrency.decision.md#thin-oo-facade-over-the-c-core)), React Native uses C++ `facebook::jsi::Runtime` ([LLP 0008](./0008-jsi-runtime-and-extensions.spec.md)), and Android can expose a thin Kotlin wrapper over JNI.
- **Narrow, opaque embedding boundary:** Internal cell and VM layouts (`DispatchABI.h`) stay internal to the engine. External host wrappers interact through opaque VM/root handles, zero-copy slice borrows, and host callbacks so wrappers remain thin and stable as engine internals move into C.
- **Safety in the wrapper, JS semantics in C:** Host wrappers enforce memory safety, GC rooting, handle lifetimes, and language ergonomics (`deinit`, `~Copyable`, C++ RAII, Kotlin `AutoCloseable`, coroutines/`async`). JavaScript and runtime behavior (built-ins, timers, promise rejection tracking, structured clone) lives once in C rather than being duplicated per host wrapper.

### Dynamic code is a configuration switch

`eval`, `Function`, and the generator and async function constructors compile code at run time. `ChamoisVM` does not depend on `ChamoisCompile`, so a host attaches the compiler (`JSVM.dynamicCodeCompiler`; the `Chamois` umbrella module, the CLI, and the JSI runtime do this). `JSVMConfiguration.allowsDynamicCode` (default `true`) turns the feature off for a VM: each of the functions then throws an `EvalError`. `eval` is always an indirect (global) eval, because the compiler resolves local variables to registers and upvalues at compile time. Keep the switch: sandbox hosts rely on it.

### Debug information stays cold, and the debugger is a library

Source positions are a per-function table (`SourcePositionTable`, [LLP 0001](./0001-binary-abi-and-ieee754.spec.md#source-positions-and-debugger-markers)) that only stack traces, profiles, and debuggers read. `.chbc` files keep the tables in an optional section after all hot data, and `chamoisc --strip-debug` leaves it out. The Chrome DevTools Protocol code is the `ChamoisInspector` library, not part of the CLI, so the CLI (`--inspect`), Swift hosts, and the React Native JSI runtime use one `CDPSession`. The session has no transport: a host gives it the messages of its clients.

### Zero external SwiftPM dependencies

Chamois links no C++ runtime, no bundled ICU tables, and no external Swift packages. On Apple platforms, ECMA-402 `Intl`, `fetch`, and TLS use the public frameworks of the system, which load at the first use ([LLP 0006](./0006-snapshots-checkpoints-and-bundling.spec.md#start-without-foundation)), and the ICU of the system (`libicucore`) runs some patterns and domain names. On Android (API 24+), ECMA-402 `Intl`, `String.prototype.normalize`, ICU `RegExp`, UTS #46 domain names, and `fetch` call public Android SDK classes (`android.icu.*`, `java.util.regex.Pattern`, `java.net.HttpURLConnection`, `java.util.Locale`) through JNI in `CChamoisABI` without linking Foundation or bundled ICU data, with an NDK `libicu.so` / `tzdata` fallback when running standalone without a JVM. Linux and Windows use the Foundation of the Swift toolchain. Pure-C SHA-1/256/384/512 and POSIX/WinSock2 TCP sockets live in `CChamoisABI/Platform.c` so `crypto.subtle` and the CDP inspector work identically without `CryptoKit` or third-party packages.

### Release-only unchecked exclusivity

`Package.swift` has zero `unsafeFlags` by default so downstream SwiftPM and Xcode packages can depend on Chamois by semver tag (`from: "0.4.0"`). Official release CLI and benchmark builds set `CHAMOIS_FAST_BUILD=1`, which passes `-enforce-exclusivity=unchecked` to runtime targets in `.release` configuration only (saving 40% to 60% on short builtin calls that read `JSVM` and `HeapCage` fields frequently) and `-O3` on `CChamoisABI`. On macOS, these release builds also leave out the public API with types of Foundation and link a fixed list of libraries, so that the CLI starts without Foundation ([LLP 0006](./0006-snapshots-checkpoints-and-bundling.spec.md#start-without-foundation)). Debug builds, `swift test`, and default semver consumers keep dynamic exclusivity checks enabled.

## Corpus Map

- [LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism](./0001-binary-abi-and-ieee754.spec.md)
- [LLP 0002: Moving Generational GC and Rooting Discipline](./0002-generational-gc-and-rooting.spec.md)
- [LLP 0003: Hidden-Class Shapes and Inline Caches](./0003-shapes-and-inline-caches.spec.md)
- [LLP 0004: C11 AOT and Opt-In ARM64 JIT Soundness, Bailouts, and Static Archives](./0004-aot-soundness-and-bailouts.spec.md)
- [LLP 0005: Swift 6 Zero-Copy Seam and Concurrency Model](./0005-swift-seam-and-concurrency.decision.md)
- [LLP 0006: Snapshots, Checkpoints, Fork, and Standalone Bundling](./0006-snapshots-checkpoints-and-bundling.spec.md)
- [LLP 0007: Compiler Lowerings, Module Graph, and Opt-In Node Built-ins](./0007-compiler-lowerings-modules-and-node.spec.md)
- [LLP 0008: JSI Runtime Bridge, Handle Pool, and Host Extensions](./0008-jsi-runtime-and-extensions.spec.md)
