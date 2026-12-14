# LLP 0000: Chamois Engine Overview and Design Principles

**Type:** Explainer
**Status:** Active
**Systems:** Core, VM, AOT, Seam, CLI
**Role:** Root
**Author:** Tomasz Sapeta
**Date:** 2026-12-14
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
CChamoisABI (C11 ABI, interpreter, GC, JSON, RegExp, locks, OS/crypto)
  -> ChamoisCore (JSValue, HeapCage, Bytecode, MappedBytecodeImage, PlatformLock)
    -> ChamoisVM (JSVM, ShapeTable, SlowPaths, Builtins, Intl, EventLoop, WebGlobals, Profiler)
      -> ChamoisSeam (JSRecord, JSClass, JSModule, ~Copyable zero-copy views)
      -> ChamoisAOT (AOTEmitter, LoopOpt/AllocLoopOpt/ArrayLoopOpt/FastLeaf, ClangAOTDriver)
    -> ChamoisCompile (JS/TS Lexer, Parser, AST, Bytecode Compiler)
  -> Chamois (umbrella re-export)
    -> ChamoisCLI (`chamois`), ChamoisCompilerCLI (`chamoisc`), ChamoisBench, ChamoisTest262
```

Optional React Native / Expo JSI integration (`ChamoisJSI` / `CChamoisJSI`) is gated behind `CHAMOIS_ENABLE_JSI=1`.

## Key Decisions

### Zero-JIT by design

iOS App Store binaries cannot allocate writable+executable JIT pages. Chamois achieves near-JIT and above-JIT throughput through a tight C11 interpreter paired with ahead-of-time C11 compilation (`chamois compile-aot --target ios-arm64`), so hot functions compile to native machine code at build time with zero runtime code generation.

### Zero external SwiftPM dependencies

Chamois links no C++ runtime, no bundled ICU tables, and no external Swift packages. ECMA-402 `Intl` uses public Apple `Foundation` APIs on Apple platforms and portable Swift/Foundation fallbacks on Linux and Windows. Pure-C SHA-1/256/384/512 and POSIX/WinSock2 TCP sockets live in `CChamoisABI/Platform.c` so `crypto.subtle` and the CDP inspector work identically without `CryptoKit` or third-party packages.

### Release-only unchecked exclusivity

`Package.swift` has zero `unsafeFlags` by default so downstream SwiftPM and Xcode packages can depend on Chamois by semver tag (`from: "0.3.0"`). Official release CLI and benchmark builds set `CHAMOIS_FAST_BUILD=1`, which passes `-enforce-exclusivity=unchecked` to runtime targets in `.release` configuration only (saving 40% to 60% on short builtin calls that read `JSVM` and `HeapCage` fields frequently) and `-O3` on `CChamoisABI`. Debug builds, `swift test`, and default semver consumers keep dynamic exclusivity checks enabled.

### Cross-platform standalone bundling

`chamois build` embeds compiled bytecode and optional AOT libraries directly into a copy of the `chamois` executable:
- macOS injects a dedicated `__CHAMOIS,__bundle` Mach-O segment when the stub has enough header padding (such as under `CHAMOIS_FAST_BUILD=1` with `-headerpad 0x400`), or falls back cleanly to an 8-byte-aligned `CHMBTAIL` overlay inside `__LINKEDIT` right before `LC_CODE_SIGNATURE` when built without `-headerpad`, then strips local debug symbols and ad-hoc signs the binary.
- Linux (ELF) and Windows (PE) append an 8-byte aligned payload followed by a 16-byte trailer (`[uint64_le payloadLen]["CHMBTAIL"]`), read directly from the executable on launch.

## Corpus Map

- [LLP 0001: Binary ABI, NaN-Boxing, and IEEE-754 Determinism](./0001-binary-abi-and-ieee754.spec.md)
- [LLP 0002: Moving Generational GC and Rooting Discipline](./0002-generational-gc-and-rooting.spec.md)
- [LLP 0003: Hidden-Class Shapes and Inline Caches](./0003-shapes-and-inline-caches.spec.md)
- [LLP 0004: C11 AOT Soundness, Bailouts, and Static Archives](./0004-aot-soundness-and-bailouts.spec.md)
- [LLP 0005: Swift 6 Zero-Copy Seam and Concurrency Model](./0005-swift-seam-and-concurrency.decision.md)
