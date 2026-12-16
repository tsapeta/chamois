# LLP 0000: Chamois Engine Overview and Design Principles

**Type:** Explainer
**Status:** Active
**Systems:** Core, VM, Compile, AOT, Seam, Node, CLI
**Role:** Root
**Author:** Tomasz Sapeta
**Date:** 2026-12-16
**Related:** LLP 0001, LLP 0002, LLP 0003, LLP 0004, LLP 0005, LLP 0006, LLP 0007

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

## Corpus Map

- [LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism](./0001-binary-abi-and-ieee754.spec.md)
- [LLP 0002: Moving Generational GC and Rooting Discipline](./0002-generational-gc-and-rooting.spec.md)
- [LLP 0003: Hidden-Class Shapes and Inline Caches](./0003-shapes-and-inline-caches.spec.md)
- [LLP 0004: C11 AOT and Opt-In ARM64 JIT Soundness, Bailouts, and Static Archives](./0004-aot-soundness-and-bailouts.spec.md)
- [LLP 0005: Swift 6 Zero-Copy Seam and Concurrency Model](./0005-swift-seam-and-concurrency.decision.md)
- [LLP 0006: Snapshots, Checkpoints, Fork, and Standalone Bundling](./0006-snapshots-checkpoints-and-bundling.spec.md)
- [LLP 0007: Compiler Lowerings, Module Graph, and Opt-In Node Built-ins](./0007-compiler-lowerings-modules-and-node.spec.md)
