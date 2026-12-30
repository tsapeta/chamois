<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/chamois-banner-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/chamois-banner-light.svg">
    <img alt="Chamois: Swift-Native JavaScript Engine" src="assets/chamois-banner-dark.svg" width="100%">
  </picture>
</p>

<p align="center">
  <strong>Embeddable JavaScript &amp; TypeScript engine built for Swift 6 (macOS, iOS, Linux, Windows), sandboxed execution, and tiny standalone native binaries. Designed to run without a JIT; an opt-in ARM64 JIT is available on macOS and Linux.</strong>
</p>

<p align="center">
  <a href="https://github.com/tsapeta/chamois/actions/workflows/macos.yml"><img alt="macOS" src="https://github.com/tsapeta/chamois/actions/workflows/macos.yml/badge.svg"></a>
  <a href="https://github.com/tsapeta/chamois/actions/workflows/linux.yml"><img alt="Linux" src="https://github.com/tsapeta/chamois/actions/workflows/linux.yml/badge.svg"></a>
  <a href="https://github.com/tsapeta/chamois/actions/workflows/windows.yml"><img alt="Windows" src="https://github.com/tsapeta/chamois/actions/workflows/windows.yml/badge.svg"></a>
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white">
  <img alt="Platforms" src="https://img.shields.io/badge/macOS%20%7C%20iOS%20%7C%20Linux%20%7C%20Windows-333333">
  <img alt="Test262" src="https://img.shields.io/badge/Test262-99.97%25-2ea043">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-blue"></a>
</p>

Inspired by [`expo/ibex3`](https://github.com/expo/ibex3) and built from scratch in Swift 6 + C11 with zero external SwiftPM dependencies. Chamois gives Swift apps, AI-agent sandboxes, server workers, and CLI tools a modern, App Store-safe JavaScript &amp; TypeScript runtime that works identically on **macOS 14+, iOS 17+, Linux (`x64`/`arm64`), and Windows (`x64`/`arm64`)**.

## Why Chamois?

- **Fast without a JIT, with 10/10 wins against Static Hermes on Meta's Hermes Showcase (plus opt-in desktop ARM64 JIT):** Scores **43,939** on unmodified V8-v7 in C11 AOT with the JIT off (1.62x Ibex AOT `b8a31814` at 27,179; 5.06x Static Hermes AOT, 6.42x Hermes, 7.25x V8 `--jitless`, 7.97x JSC `--useJIT=false`) and **16,350** in the pure bytecode interpreter (1.53x Ibex Interpreter at 10,671; 1.88x Static Hermes AOT, 2.39x Hermes, 2.70x V8 `--jitless`, 2.96x JSC `--useJIT=false`) on Apple M5 Pro, or **48,003** with the opt-in `--jit` tier on macOS/Linux ARM64 (compiled out completely on iOS and Windows). Beats Static Hermes (`-O`) on **10 of 10** Hermes Showcase workloads, JSC (`--useJIT=false`) on **10 of 10**, and Ibex AOT on **15 of 16** `expo/ibex3` workloads with zero JIT entitlements; on 15 real-world React/app workloads, the pure interpreter averages **2.17x faster than Hermes** (faster in **14 of 15**), **1.97x faster than JSC (`--useJIT=false`)** (**15 of 15**), **1.74x faster than V8 (`--jitless`)** (**15 of 15**), and **1.10x faster than Ibex** (**9 of 15**).
- **Microsecond VM fork &amp; atomic rollback (transactional sandboxing):** Because every internal heap reference is a 32-bit offset inside one contiguous cage, Chamois checkpoints, forks (`23,375 ns`, ~43,000 isolated sandboxes/sec), and rolls back (`5,875 ns`, ~170,000 rollbacks/sec) even a ~1 MiB warmed VM in constant time via OS Copy-on-Write with zero object-graph deserialization. Paired with deterministic fuel limits, strict cage memory caps, no JIT (`MAP_JIT`) pages unless the host turns the JIT on, and capability-only globals, untrusted plugin or LLM-generated code can even trigger OOM or infinite loops and rewind cleanly via `vm.withTransaction`.
- **Modern cross-platform Swift 6 alternative to `JavaScriptCore`:** Zero C++ runtime, zero bundled ICU tables, and zero external SwiftPM dependencies. Compiles out of the box with SwiftPM (`from: "0.6.0"`) on **macOS, iOS, Linux (`x64`/`arm64`), and Windows (`x64`/`arm64`)**. Share pre-shaped `JSRecord` structs, Swift classes with real JS prototype chains and `extends`, raw binary buffers (`JSReadView`, `DetachedBufferScope` via Swift 6 `~Copyable` lifetimes, 10 ns property reads), and native Swift `async`/`await` <-> JS `Promise` calls (`LockedJSVM`, `JSEventLoop`, opt-in Web/WinterCG globals).
- **Direct TypeScript, JSX/TSX, `node_modules` resolution &amp; standalone binaries:** Parses and runs `.ts`, `.jsx`, and `.tsx` directly (classic and React 17+ automatic JSX runtimes, `@jsx`/`@jsxImportSource` pragmas), resolves `node_modules` (`package.json` `exports`/`imports`, scoped packages, symlinks, CommonJS interop), and uses `: number` and `TypedArray` annotations in C11 AOT for SIMD-friendly loops (**14.20x to 114.29x** faster than untyped JS AOT). Bundle JS/TS/TSX, ESM, CJS, and `node_modules` graphs into self-contained executables (`chamois build app.tsx -o myapp [--aot]`) on macOS (Mach-O), Linux (ELF), and Windows (PE), or emit App Store-safe static `.a` archives (`chamois compile-aot --target ios-arm64 --pgo app.cpuprofile --aot-size`).
- **Battle-tested compatibility (99.97% Test262 &amp; experimental React Native JSI):** Passes **43,092 / 43,103** across 91 `built-ins/*` and `language/*` suites (88 at 100.0%, zero skips, 8.4 s full run) plus **941 / 1,221** ECMA-402 `intl402` tests using system Foundation APIs (zero ICU bloat). An optional experimental `ChamoisJSI` adapter already boots a React Native iOS app on a physical iPhone 16 Pro with **14.6% less startup memory** (`34,146,096 B` vs `39,995,184 B`) than Hermes, and averages **1.22x faster than Hermes** across 176 JSI benchmarks.

## When to Use (and Not Use) Chamois

- **Great fit:** Embedding JS/TS scripting or plugins in Swift apps (macOS, iOS, Linux, Windows), sandboxed AI-agent / LLM code execution (fuel limits + hard memory ceiling + microsecond fork &amp; rollback), App Store targets that do not allow a JIT, server-side Swift multi-tenant transforms/SSR, TypeScript numeric/buffer kernels, and tiny self-contained JS/TS CLIs.
- **Not a Node.js replacement:** If you need the full `node:*` standard library and npm native addon ecosystem for general backend services, use Node.js, Bun, or Deno. Chamois is built for fast, safe embedding without a JIT and for compact standalone tools.

## Engine Comparison

| Feature | Chamois | Hermes / Static Hermes | JavaScriptCore (`JSC`) | QuickJS-NG | V8 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Implementation** | Swift 6 + C11 | C++ | C++ | C | C++ |
| **Designed for JIT-less (iOS App Store)** | Yes (default) | Yes (default) | Optional (`--useJIT=false`) | Yes (interpreter only) | Optional (`--jitless`) |
| **Native AOT compilation** | C11 AOT (`.dylib`/`.a`, typed TS L2) | Static Hermes (C AOT) | No | No | No |
| **Runtime JIT** | Opt-in ARM64 (macOS/Linux) | No | Yes (multi-tier, off on iOS non-browser) | No | Yes (multi-tier) |
| **Zero-copy `mmap` bytecode** | Yes (`.chbc`) | Yes (`.hbc`) | No | Serialized bytecode (decoded on load) | Code cache |
| **Native TypeScript &amp; JSX/TSX** | Built-in | Flow / TS in Static Hermes | No | No | Type stripping in Node (external) |
| **Microsecond VM fork &amp; rollback** | Built-in (`VMCheckpoint`, CoW) | No | No | No | Snapshot deserialize only |
| **Deterministic fuel + hard heap cap** | Built-in (with OOM rollback) | Memory limit + timeout | Timeout only | Interrupt handler + memory limit | Isolate limits + terminate |
| **Native Swift 6 interop** | Zero-copy | C++ JSI bridge | Obj-C `JSContext` (Apple platforms only) | C API | C++ API |
| **`Intl` (ECMA-402) binary cost** | System Foundation (0 B ICU) | System / ICU | System ICU (Apple) / bundled | No | Large ICU data |
| **Chrome DevTools (CDP)** | Built-in (`Runtime`, `Debugger`, `Profiler`, `HeapProfiler`) | Built-in | WebKit Inspector | External | Built-in |
| **Best suited for** | Swift embedding, JIT-less mobile, AI/plugin sandboxes, small CLIs | React Native apps | Apple system web/JS, Bun (with JIT) | Ultra-tiny C embedding | Browsers, Node.js, max JIT peak throughput |

## Platform Support

| Platform | Architectures | Bytecode Interpreter | C11 AOT | Opt-In Runtime JIT | Standalone `chamois build` | Web Globals, `Intl` & CDP |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **macOS 14+** | `arm64`, `x86_64` | `preserve_none` tail-call | `.dylib` + static `.a` (`host`, `ios-arm64`) | ARM64 (`--jit`, off by default) | Mach-O (`__CHAMOIS,__bundle`) | Full (Apple `Foundation`) |
| **iOS 17+** | `arm64`, Simulator | `preserve_none` tail-call | Static `.a` (App Store safe, zero `dlopen`) | Compiled out (0 bytes) | N/A (embedded in app) | Full (Apple `Foundation`) |
| **Linux** | `x64`, `arm64` (glibc `2.34+`) | `preserve_none` tail-call | `.so` + static `.a` (`host`) | ARM64 (`--jit`, off by default) | ELF overlay binary | Full (`FoundationNetworking` + pure-C SHA) |
| **Windows** | `x64`, `arm64` | Computed-goto | `.dll` + static `.a` (`host`) | Compiled out (0 bytes) | PE `.exe` overlay binary | Full (`FoundationNetworking` + pure-C SHA) |

## Quick Start

### npm & Prebuilt Binaries (`chamois` & `chamoisc`)

Prebuilt npm binaries target **Apple Silicon macOS** (`@chamois/darwin-arm64`, macOS 14+), **Linux** (`@chamois/linux-x64` / `@chamois/linux-arm64`, statically linked Swift stdlib, glibc `2.34+`), and **Windows** (`@chamois/win32-x64` / `@chamois/win32-arm64`). Release archives are also published on [GitHub Releases](https://github.com/tsapeta/chamois/releases), or build directly from source on any platform with Swift 6.

```bash
# Run immediately with npx (no build required)
npx chamois                                          # interactive REPL
npx chamois -p "const xs: number[] = [1, 2, 3]; xs.reduce((a, b) => a + b, 0)" --ts
npx chamois run --aot examples/typed_aot.ts          # C11 native AOT (requires Clang)
npx chamois run --jit examples/typed_aot.ts          # opt-in ARM64 runtime JIT (macOS/Linux arm64)
npx chamois app.tsx                                  # native JSX/TSX + node_modules (ESM & CJS)
npx chamois compile examples/typed_aot.ts -o app.chbc && npx chamois app.chbc
npx chamois build examples/typed_aot.ts -o ./myapp --aot  # standalone native binary (bundles node_modules)
npx chamois --profile --profile-out app.cpuprofile examples/typed_aot.ts
npx chamois --inspect-brk=127.0.0.1:9229 examples/typed_aot.ts

# Profile-guided static C11 AOT archive for App Store iOS/macOS apps (zero dlopen)
npx chamois compile-aot examples/typed_aot.ts -o libapp_aot.a --target ios-arm64 --pgo app.cpuprofile --aot-size --emit-chbc

# Or install globally
npm install -g chamois
```

### Building the CLI from Source (`chamois` & `chamoisc`, macOS / Linux / Windows)

```bash
# Run the included TypeScript AOT and multi-file ES module examples
swift run -c release chamois examples/typed_aot.ts
swift run -c release chamois examples/typed_aot.ts --aot
swift run -c release chamois examples/esm/main.ts

# Evaluate inline TypeScript or JavaScript directly
swift run -c release chamois -p "const xs: number[] = [1, 2, 3]; xs.reduce((a, b) => a + b, 0)" --ts

# Precompile JS/TS to zero-copy mmap .chbc v3 bytecode and run it
swift run -c release chamois compile examples/typed_aot.ts -o app.chbc
swift run -c release chamois app.chbc

# Compile a script or multi-file ES module graph into a standalone executable (Mach-O, ELF, or PE .exe)
swift run -c release chamois build examples/typed_aot.ts -o ./myapp --aot
swift run -c release chamois build examples/esm/main.ts -o ./esm-app

# Profile hot functions (V8 .cpuprofile + PGO AOT summary) or attach Chrome DevTools via CDP
# (line breakpoints, statement steps, `debugger` statements, console, CPU profile)
swift run -c release chamois --profile --profile-out app.cpuprofile examples/typed_aot.ts
swift run -c release chamois --inspect-brk=127.0.0.1:9229 examples/typed_aot.ts

# Ship bytecode without source positions and keep a source map for stack traces
swift run -c release chamoisc examples/typed_aot.ts -o app.chbc --source-map app.chbc.map --strip-debug

# Heap: the old generation starts at --old-mb and grows on demand to --max-old-mb
swift run -c release chamois --old-mb 16 --max-old-mb 512 examples/typed_aot.ts

# Refuse `eval` and the `Function` constructors (they are on by default)
swift run -c release chamois --disallow-code-generation-from-strings examples/typed_aot.ts

# Build a statically linked C11 AOT archive with PGO and size optimization.
# It also works with later versions of app.chbc (over-the-air updates): functions that did not change run natively.
swift run -c release chamois compile-aot examples/typed_aot.ts -o libapp_aot.a --pgo app.cpuprofile --aot-size --emit-chbc

# Inspect generated C11 AOT code or start the interactive REPL
swift run -c release chamois emit-c examples/typed_aot.ts
swift run -c release chamois repl --ts
```

### Interactive REPL

Run `chamois` (or `chamois repl --ts`) for an inline terminal REPL with a pinned status header, live JS/TS syntax highlighting, bracket matching, Fish-style ghost autosuggestions, interactive Tab completion popup, `Ctrl+R` reverse history search, true multi-line editing, `require()` / `require.resolve()`, top-level static `import`, and top-level `await`.

Typing `/` opens an inline command palette (filtered live, while keeping JS regex literals like `/foo/g` intact; dot aliases like `.help` also work):

- **Time-travel & live preview:** Keystroke-level DevTools-style result previews run inside a microsecond `VMCheckpoint` rollback so they cannot leak state. Use `/undo` to rewind after any eval, or `/snap [name]`, `/restore [name]`, and `/snaps` to branch and jump between named heap checkpoints.
- **Tiers & inspection:** Switch live between JavaScript and TypeScript (`/ts`), C11 AOT (`/aot`), and opt-in ARM64 JIT (`/jit`); compare all three tiers on any expression with `/bench <expr>`; disassemble bytecode with `/bc <code|file>`; or inspect emitted C11 with `/c <code|file>`.
- **Sandboxing:** Set per-eval instruction budgets with `/fuel <n|10k|1m|off>` and runtime heap ceilings (managed + `ArrayBuffer`) with `/heap-limit <512k|4m|off>` (hitting OOM automatically rolls back to the pre-eval checkpoint instead of crashing the session).

### Swift Package Manager

Add Chamois directly by version tag in `Package.swift` or Xcode (zero `unsafeFlags`, zero external dependencies):

```swift
dependencies: [
    .package(url: "https://github.com/tsapeta/chamois.git", from: "0.6.0"),
]
```

## Quick Recipes

### 1. Sandboxed AI-Agent / Untrusted Code Runner (Fuel + Memory Cap + Fork &amp; Rollback)

Run untrusted or LLM-generated TypeScript in-process with the JIT off (the default), hard memory and instruction budgets, atomic rollback on errors/OOM/infinite loops, and microsecond VM forking:

```swift
import Chamois

// 512 KiB nursery + 2 MiB old-gen ceiling; zero ambient filesystem/network access.
let base = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
try base.evaluate("""
    const helpers = {
        sum: (xs: number[]) => xs.reduce((a, b) => a + b, 0),
    };
""", language: .typeScript)

// Capture a reusable checkpoint once (~61 us), then fork isolated sandboxes (~74 us each):
let template = try base.checkpoint()
let sandbox = try template.fork()

// Run untrusted code inside a transaction: OOM, infinite loops, or throws unwind cleanly in ~28 us.
let total: Int = try sandbox.withTransaction { vm in
    vm.setFuelBudget(1_000_000)
    return try vm.evaluate("helpers.sum([10, 20, 12])", as: Int.self)
}
print(total) // 42
```

### 2. Cross-Platform `JavaScriptCore` Replacement (Typed Eval + Swift `async`/`await` + Web Globals)

Works identically on macOS, iOS, Linux, and Windows:

```swift
import Chamois

let vm = LockedJSVM()
try vm.withVM { vm in
    try vm.installWebGlobals()
    try vm.registerModule(named: "Host") { mod in
        try mod.asyncFunction("doubleLater") { (n: Int) async throws -> Int in
            try await Task.sleep(for: .milliseconds(10))
            return n * 2
        }
    }
}

let answer: Int = try await vm.evaluateAsync("""
    (async () => {
        const a = await Host.doubleLater(21);
        const bytes = new TextEncoder().encode(String(a));
        const digest = await crypto.subtle.digest("SHA-256", bytes);
        return a + new Uint8Array(digest).length;
    })()
""", language: .typeScript)
print(answer) // 74
```

### 3. Zero-Copy Swift 6 <-> TypeScript Binary Buffers &amp; SIMD AOT

```swift
import Chamois

let vm = JSVM()
_ = try vm.evaluateAOT("""
function sumFrame(buf: Uint8Array): number {
    let sum = 0;
    for (let i = 0; i < buf.length; i++) sum += buf[i];
    return sum;
}
""", language: .typeScript)

// Borrow a Swift byte buffer directly in JS with zero copy.
// DetachedBufferScope (~Copyable) detaches the ArrayBuffer automatically on scope exit.
var frame = [UInt8](repeating: 42, count: 1024 * 1024)
let checksum = try frame.withUnsafeMutableBufferPointer { buf in
    try vm.withDetachedBuffers { scope in
        let u8 = try scope.borrowUint8Array(buf)
        let sumFn = vm.getGlobal("sumFrame")
        return try vm.call(sumFn, args: [u8]).asNumber ?? 0
    }
}
```

## Architecture

- **`CChamoisABI`** (`DispatchABI.h`, `ChamoisPlatform.h`, `ChamoisZlib.h`, `ChamoisTLS.h`, `ChamoisSync.h`, `RegExpABI.h`, `Dispatch.c`, `DispatchTail.h`, `JIT.c`, `AotHelpers.c`, `GC.c`, `JSON.c`, `RegExp.c`, `Sync.c`, `Platform.c`, `Zlib.c`, `TLS.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C bytecode interpreter (32-byte-aligned `preserve_none` + `musttail` tail-call dispatch on Apple and Linux arm64/x86_64 with computed-goto fallback on Windows, `preserve_most` slow-path trampolines), the opt-in ARM64 runtime JIT (`JIT.c`, compiled out on iOS and Windows), native C11 generational GC with nursery Cheney scavenging and incremental tri-color mark-sweep old generation (`GC.c`), native C11 NEON `JSON.parse`/`JSON.stringify`, a native C backtracking/DFA RegExp engine with lazy compilation, DFA leftmost-start acceleration, and ARM64 NEON literal/char-class scanning, cross-platform OS/crypto/socket/zlib/TLS primitives (`Platform.c`, `Zlib.c`, `TLS.c`), re-entrant locks (`os_unfair_lock` on Apple, `pthread_mutex_t` on Linux, `SRWLOCK` on Windows), static AOT registry (`AotHelpers.c`), and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`, `BytecodeFile`, `JSRegExp`, `PlatformLock`, `ChamoisTLS`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage backed by portable virtual memory (`ch_vm_reserve` / `ch_vm_commit` / `ch_vm_free`) with a native C11 generational GC (`GC.c` + `HeapCage.swift`: bump-allocated nursery, incremental tri-color mark-sweep old generation with segregated free lists and multi-LAB promotion, unified `barrierLimit` write barrier, `HostArena` string copy-on-promotion, inline array expandos, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA, verifier, `.chbc` v3 zero-copy file-mapped bytecode loader (`MappedBytecodeImage` with compact `SmallFuncDesc` and `CHBCLIT` constant literal buffers), portable `ChamoisLock` / `ChamoisPlatform`, and ECMA-262 RegExp flag/pattern validator.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `LazyProperties`, `NativeClass`, `BatchProperties`, `SnapshotState`, `VMSafety`, `EventLoop`, `Timers`, `WebGlobals`, `WebStreams`, `WebSocket`, `SlowPaths`, `Builtins`, `BuiltinsExtra`, `BuiltinsCollections`, `BuiltinsES2025`, `BuiltinsAtomics`, `BuiltinsShadowRealm`, `BuiltinsIntl`, `BoundFunction`, `CollectionIndex`, `Profiler`, `RealmSupport`, `RegExpBuiltin`, `Uint8ArrayBase64Hex`, `IteratorHelpers`, `JSONBuiltin`, `JSIPrimitives`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for own properties, multi-hop/overflow/absent prototype chains, primitives, closures, and globals; `PackedDouble` arrays with automatic `PACKED_SV -> PACKED_DOUBLE` promotion; resizable/immutable `ArrayBuffer` and `SharedArrayBuffer`; `Atomics` (seq-cst C11 atomics, `wait`/`waitAsync`/`notify`, `pause`); all 11 `TypedArray`s (`Int8Array` through `BigUint64Array`); ES2025 `Uint8Array` Base64/Hex; `DataView` (including ES2025 `Float16`); `BigInt`; `Symbol`; `Map`/`Set`/`WeakMap`/`WeakSet` (including Symbol weak keys and `getOrInsert`/`getOrInsertComputed`); `WeakRef`/`FinalizationRegistry`; `Proxy`/`Reflect`; `Promise` + microtask queue (`allKeyed`/`allSettledKeyed`); `JSEventLoop`, `JSTimerScheduler`, and opt-in Web/WinterCG globals (streaming `fetch`, `Headers`, `Request`, `Response`, `ReadableStream`, `WritableStream`, `TransformStream`, `TextEncoderStream`/`TextDecoderStream`, `ByteLengthQueuingStrategy`/`CountQueuingStrategy`, RFC 6455 `WebSocket` over `ws://` and `wss://`, `URL`, `URLSearchParams`, `TextEncoder`/`TextDecoder`, `crypto.getRandomValues` / `randomUUID` / `subtle.digest`, `structuredClone`, `atob`/`btoa`); `RegExp` (named capture groups, `/d` indices, `/v` unicodeSets, `RegExp.escape`); lossless WTF-8 `String`; ECMA-402 `Intl` (`Locale`, `NumberFormat`, `DateTimeFormat`, `Collator`, `PluralRules`, `Segmenter`, `ListFormat`, `RelativeTimeFormat`, `DisplayNames`); `Error.isError`/`cause`/`Error.prototype.stack` accessor; `SuppressedError`; `DisposableStack`/`AsyncDisposableStack`; ES2025/ES2026 `Iterator` helpers; multi-realm execution and `ShadowRealm`; `AbstractModuleSource`; ES modules + dynamic `import()`; generators (`function*`); `async`/`await`; async iteration (`for await`, `async function*`, `Array.fromAsync`); deterministic fuel budgets; zero-overhead-when-disabled CPU profiling (`.cpuprofile` + PGO selective AOT masks) and live debugger hooks; flat generational `HostRoot` table (zero weak side tables); opt-in concurrency and cross-runtime safeguards (`JSVMConfiguration`); and transparent mixed-mode AOT + interpreter execution.
- **`ChamoisJSI`** (opt-in via `CHAMOIS_ENABLE_JSI=1`, `CHAMOIS_RN_JSI_PATH=/path/to/ReactCommon/jsi`):
  - Optional C++ `facebook::jsi::Runtime` adapter (`ChamoisJSIRuntime`) and `ChamoisJSIBridge` C ABI for React Native and Expo Modules v2, with single-owner thread-fast handle pooling, stack-borrowed trampoline handles, quickened JSI method dispatch (`CH_XOP_CALL_METHOD_JSI`), 2-way set-associative property lookup/transition caches, zero-copy `mmap` `.chbc` v3 bundle loading, automatic lazy dev compilation, zero-copy `ArrayBuffer` interop, `IChamoisRuntime` host extensions (`defineLazyProperties`, `createClass`, `createObjectWithProperties`, `defineProperties`), a debugger client API (`chamois::jsi::InspectorClient`) with a React Native `RuntimeTargetDelegate` (`ReactNative/ChamoisRuntimeFactory.cpp`), and a 142-test `chamois-jsi-tests` suite (71 tests, each also with GC stress).
- **`ChamoisInspector`** (`CDPSession`, `CDPInspectorServer`): Chrome DevTools Protocol debugger as a library. `CDPSession` has no transport: the host gives it the messages of its clients and sends its replies (`Runtime`, `Debugger`, `Profiler`, `HeapProfiler`). `CDPInspectorServer` adds a zero-dependency TCP + HTTP + WebSocket transport for `chrome://inspect`.
- **`ChamoisSeam`** (`JSSeam`, `JSClass`, `JSModule`):
  - Unified Swift class -> JS prototype chain (`vm.registerClass(Dog.self, inherits: Animal.self)`): real prototype inheritance, `instanceof`, JS `class MyDog extends Dog { constructor(...) { super(...); } }`, KeyPath-backed and direct `@convention(c)` fast C-ABI live Swift properties (`CH_PIC_FAST_ACCESSOR`), GC-tracked 1:1 `===` identity preservation, and lazy expando properties on Swift instances.
  - Pre-registered `JSRecord` shapes (`borrowing` slot writers, realm-checked via `vmId`) for O(1) Swift struct <-> JS object materialization and extraction with no JSON serialization.
  - Swift 6 non-copyable (`~Copyable`) zero-copy seam types: `JSReadView` (with `@available(macOS 26, iOS 26, *)` `Span<Double>` / `Span<UInt8>` views), `RootScope`, `DetachedBufferScope` (including zero-copy `borrowUint8Array` with automatic detachment on scope exit), `VMLockToken`, typed `JSModuleBuilder` sync and `asyncFunction` / `asyncMethod` thunks, and `@dynamicMemberLookup` / `@dynamicCallable` `JSHandle`.
- **`ChamoisCompile`**: Zero-dependency pure-Swift JS, TypeScript, JSX, and TSX lexer/parser (`TypeScriptParser`, `JSXParser` with classic and React 17+ automatic runtimes + pragmas), Node.js `node_modules` / `package.json` `exports`/`imports` resolver (`ModuleResolver`), lexical upvalue resolver (unboxed direct upvalues for read-only captures, boxed `ChUpvalCell` only for mutated captures), type-hint capture, and register bytecode compiler.
- **`ChamoisAOT`** (`AOTEmitter`, `AllocLoopOpt`, `ArrayLoopOpt`, `GridStencilOpt`, `LoopOpt`, `FastLeaf`, `UnboxedNum`, `TypedArrayLoopOpt`, `ClangAOTDriver`): Bytecode -> GNU C11 emitter (strict-aliasing clean via `memcpy`, `__restrict` pointers, `-ffp-contract=off -fno-fast-math`, inline C nursery allocators, liveness-filtered spills, `KnownNum` branchless numeric dataflow, shared interpreter PICs + devirtualized calls, allocating-loop versioning with LICM and scalar promotion, untyped JS array loop versioning for `PACKED_DOUBLE` and `PACKED_SV` arrays with intra-block CSE, branch range narrowing, backward `-0.0` observability, and exact bailout, tiled 2D in-place numeric stencil strip-mining, speculative `always_inline` value/mutating/constructor leaves with nursery rollback, TypeScript Level 2 unboxed `: number` multi-function C helpers and hoisted SIMD `TypedArray` compute loops, `--aot-size` / `-Os` outlined PIC mode, PGO compile masks, static auto-registering `.o`/`.a` archives, and transparent mixed-mode AOT/interpreter calls) + cross-platform Clang driver (`.dylib` / `.so` / `.dll` / `.a`).
- **`ChamoisNode`** (opt-in library, kept out of `ChamoisRuntime`): Node.js built-ins (`node:assert`, `node:assert/strict`, `node:async_hooks`, `node:buffer` + global `Buffer`, `node:child_process`, `node:crypto`, `node:events`, `node:fs`, `node:fs/promises`, `node:http`, `node:https`, `node:module`, `node:net`, `node:os`, `node:path`, `node:process` + global `process`, `node:querystring`, `node:stream`, `node:stream/promises`, `node:stream/consumers`, `node:string_decoder`, `node:tls`, `node:url`, `node:util`, `node:worker_threads`, `node:zlib`) with `.default` and `.sandboxed` presets (`vm.installNodeBuiltins(options:)`), snapshot-safe rebinding (`NodeBuiltins.makeSnapshotHostBinder()`), and zero host I/O overhead for mobile embedders that link `ChamoisRuntime`.
- **`ChamoisCLI` & `ChamoisCompilerCLI`**: User-facing `chamois` runner, interactive REPL (pinned header, live JS/TS highlighting, `/` command palette, Tab popup, ghost autosuggestions, checkpoint-isolated live preview, `/undo`/`/snap`/`/restore`, `/bench`, `/bc`, `/c`, `/fuel`, `/heap-limit`, `require()`, static `import`, and top-level `await`), bytecode compiler, static-AOT compiler (`compile-aot`), standalone-binary builder (`StandaloneBuilder`: Mach-O `__CHAMOIS,__bundle` on macOS, ELF overlay on Linux, PE overlay on Windows), CPU profiler, Chrome DevTools CDP server (`--inspect`, from `ChamoisInspector`), and lightweight `chamoisc` build-time `.chbc` bundler compiler (`--source-map`, `--strip-debug`).

## Thread Safety & Cross-Runtime Value Passing

- **Parallel independent VMs:** Chamois holds zero mutable global state in Swift or C. Separate `JSVM` instances execute concurrently on different threads with no locking, and can share immutable `BytecodeModule`, `MappedBytecodeImage`, and `CompiledAOTLibrary` (`@unchecked Sendable`) artifacts.
- **Opt-in single-VM concurrency (`JSVMConfiguration`):**
  - `.unchecked` (default): Zero synchronization overhead. `JSVM` is intentionally non-`Sendable` so Swift 6 catches accidental cross-thread capture at compile time.
  - `.assertSingleThread`: Verifies the calling OS thread ID (`ch_current_thread_id()`) on every VM boundary entry (~1 ns, no lock). Call `vm.bindToCurrentThread()` during explicit thread handoffs.
  - `.locked`: Serializes all VM boundary entries (including `withReadView`, `withRootScope`, and `withDetachedBuffers`) with an allocation-free re-entrant lock (`os_unfair_lock` on Apple, `pthread_mutex_t` on Linux, `SRWLOCK` on Windows; `VMLockToken: ~Copyable`, zero ARC retain/release), allowing JS -> Swift `NativeFunction` callbacks to re-enter the VM without deadlocking. Wrap a `.locked` VM in `LockedJSVM` (`Sendable`) for multi-threaded Swift concurrency access via `withVM { vm in ... }` or async helpers (`evaluateAsync`, `awaitPromise`).
- **Cross-runtime value safeguards:** Raw 64-bit `JSValue` heap pointers store 32-bit offsets relative to their owning VM's `HeapCage`. Passing a raw heap `JSValue` from `vmA` into `vmB` can alias offsets, corrupt GC tracing, or read out of bounds.
  - `HostRoot` and `RegisteredRecordShape` always embed `vmId` (and `HostRoot` uses a flat generational slot table) to trap cross-VM or stale-handle misuse in O(1).
  - Enabling `JSVMConfiguration(validateForeignValues: true)` validates heap-tagged `JSValue` alignment, live cage bounds, header kind, and metadata on Swift <-> VM boundaries. Each of these VMs gets its own heap offsets, so a value of another VM is out of bounds (up to six VMs with the default heap sizes at the same time).
  - Transfer values safely across runtimes using `JSTransferValue` (`exportTransferValue` / `importTransferValue`), direct cage-to-cage `vmB.clone(val, from: vmA)` (with deterministic `vmId`-ordered locking to avoid AB-BA deadlocks), zero-copy `vmB.transferArrayBuffer(ab, from: vmA)` / `vmB.transferTypedArray(ta, from: vmA)` (transfers the `ExternalBufferBox` with zero `memcpy` and immediately detaches the source buffer), or zero-copy `SharedArrayBuffer` sharing (`extractSharedBufferBox` / `wrapSharedBufferBox`) with process-wide cross-thread `Atomics.wait` / `Atomics.waitAsync` / `Atomics.notify`.

## Stack Traces, Debugging & Runtime Limits

### Source Positions and `Error.stack`

The compiler records the line and column of each statement. A `.chbc` file keeps them in a cold debug section, which is read only when a stack trace, a profile, or a debugger needs it.

```
Error: x
    at f (app.js:1:15)
    at app.js:2:7
```

- `chamoisc app.js -o app.chbc --source-map app.chbc.map --strip-debug` writes the bytecode without positions and a Source Map (revision 3). A frame of stripped code prints a code address (`at f (address at app.chbc:1:42)`), in the form that Hermes symbolication tools read.
- CPU profiles (`--profile-out`, `Profiler` domain) and debugger call frames report the same lines and columns.
- Frames of code that runs as C11 AOT or JIT code have the function name but no line and column.
- Recursion that is too deep throws a catchable `RangeError: Maximum call stack size exceeded`. The default frame stack holds 8,192 frames (`JSVM(frameStackCapacity:)`).

### Debugger (Chrome DevTools Protocol)

- **CLI:** `chamois --inspect[=host:port]` or `--inspect-brk[=host:port]`, then open `chrome://inspect`. The CLI compiles with debug statements when the inspector is on.
- **Swift hosts:** `import ChamoisInspector`. Use `CDPInspectorServer` for a WebSocket endpoint, or `CDPSession` with your own transport. Compile with `JSCompiler.compile(source, moduleName:, debugStatements: true)` (or `vm.evaluate(..., debugStatements: true)`).
- **React Native:** `jsrt_create_chamois_factory()` returns runtimes that implement `RuntimeTargetDelegate`, so React Native DevTools connects to them. With the React Native debugger enabled, the factory sets `ChJsiRuntimeConfig.debugStatements`.

Line breakpoints, statement steps, and local variable inspection need code with debug statements: one `NOP` marker at each statement (reported only when a debugger is on) plus a cold local/upvalue debug table (stripped by `--strip-debug`, zero cost in production builds). Without the markers, a breakpoint stops at the next call or loop iteration on its line. `debugger;` statements and `Debugger.setPauseOnExceptions` (`none`, `uncaught`, `all`) stop when a client has enabled the debugger. While paused, `scopeChain` exposes real `local`, `closure`, and `global` scopes alongside lexical `this`, and `Debugger.evaluateOnCallFrame` evaluates expressions and statements against any active frame with live write-back for mutated non-`const` bindings. A command that a client sends while JS runs is run at the next call, loop iteration, or statement of interpreted code. When the last client leaves, its breakpoints are removed and the VM reports no debugger events. Limits: the debugger stops in interpreted code only (AOT code and functions that the JIT compiled before do not stop; the JIT compiles no function while a debugger is on); conditional breakpoints are not available.

### `eval` and `Function`

`eval`, `Function`, and the generator and async function constructors compile code at run time. They are on by default and need the compiler: the `Chamois` umbrella module, the CLI, and the JSI runtime attach it (`vm.dynamicCodeCompiler = .javaScript`). To turn them off, as a Content Security Policy without `unsafe-eval` does:

```swift
let vm = JSVM(configuration: JSVMConfiguration(allowsDynamicCode: false))
// eval("1") and new Function("return 1") throw an EvalError.
```

The CLI flag is `--disallow-code-generation-from-strings`, and the JSI field is `ChJsiRuntimeConfig.disallowDynamicCode`. `JSVMConfiguration.maxDynamicCodeBytes` (default 16 MiB) limits the source of one call. `eval` is always an indirect (global) eval: it does not read the local variables of its caller.

### Heap Growth

The old generation starts small and grows on demand. The heap reserves address space for the maximum size at startup and commits pages when a collection needs them, so cells never move to a new cage.

| Host | Initial old generation | Maximum old generation |
| :-- | --: | --: |
| `JSVM(oldSemiSpaceBytes:maxOldSemiSpaceBytes:)` | 6 MiB | 256 MiB |
| `chamois --old-mb <n> --max-old-mb <n>` | 128 MiB | 1,024 MiB |
| JSI (`ChJsiRuntimeConfig.oldSemiSpaceBytes` / `maxOldSemiSpaceBytes`) | 64 MiB | 512 MiB |

An app that starts with a large script can delay its first collection: `JSVM(launchNurseryBytes:)` and `ChJsiRuntimeConfig.launchNurseryBytes` set the size of the nursery until the first GC. The nursery then has its normal size again, and the other pages go back to the OS. The React Native integration uses 16 MiB.

Pass a maximum equal to the initial size for a fixed heap (a hard memory ceiling for a sandbox). `chamois-bench --gc` measures GC pauses and heap growth. `HeapCage.onGCPause` reports each pause to the host.

### Opt-in ARM64 JIT

Chamois is designed to run without a JIT. On macOS and Linux arm64, `vm.jitEnabled = true` (CLI: `--jit`, `--jit-threshold <n>`) adds a runtime JIT tier for hosts that can map executable memory. It is off by default, and builds for iOS do not include it.

## Building & Testing

```bash
# Unit tests (interpreter, C11 AOT with Clang UBSan, and gcStress)
swift test

# Opt-in Swift Testing benchmark suite (release mode, Expo-style 50 ms calibrated samples)
CHAMOIS_BENCHMARK=1 swift test -c release --filter ChamoisBenchmarks

# Standalone CLI benchmark runners (release mode)
swift run -c release chamois-bench
swift run -c release chamois-bench --ibex3 --median
swift run -c release chamois-bench --ts-aot
swift run -c release chamois-bench --snapshots
swift run -c release chamois-bench --json
swift run -c release chamois-bench --app-seam
swift run -c release chamois-bench --gc

# Test262 regression gate (the same command runs in CI)
swift run -c release chamois-test262 --suite built-ins --suite language --exclude built-ins/Temporal/ \
  --expect-failures Tests/test262-expected-failures.txt

# Opt-in React Native JSI target and JSI compliance suite (71 tests; 142 with GC stress)
CHAMOIS_ENABLE_JSI=1 CHAMOIS_RN_JSI_PATH=/path/to/react-native/packages/react-native/ReactCommon/jsi \
  swift run -c release chamois-jsi-tests
CHAMOIS_JSI_GC_STRESS=1 CHAMOIS_ENABLE_JSI=1 CHAMOIS_RN_JSI_PATH=/path/to/react-native/packages/react-native/ReactCommon/jsi \
  swift run -c release chamois-jsi-tests
```

## Benchmarks

All macOS numbers below were measured on Apple Silicon (Apple M5 Pro, arm64 macOS) in `-c release` with interactive P-core QoS scheduling.

### V8 Benchmark Suite v7 (Unmodified JS, Embeddable JIT-less Engines)

Unmodified 8-suite `v8-v7` composite score across embeddable JIT-less JS engines on Apple M5 Pro (higher is faster; median of 3 alternating runs in `-c release` with `CHAMOIS_FAST_BUILD=1`; `expo/ibex` `b8a31814` compiled with `--script`, its AOT program also with `--aot-no-lockdown`, and run with `--no-lockdown --max-heap-mb 512` so `Splay` does not hit its default heap cap). Opt-in desktop ARM64 JIT tiers (compiled out on iOS) are included separately in the breakdown table below:

<p align="center">
  <img alt="Chamois V8 Benchmark Suite v7 results on Apple M5 Pro" src="assets/bench-v8-v7.svg" width="100%">
</p>

<details>
<summary>Full 8-suite V8-v7 breakdown table (JIT-less + Opt-In ARM64 JIT)</summary>

| Engine | Score | Richards | DeltaBlue | Crypto | RayTrace | EarleyBoyer | RegExp | Splay | NavierStokes |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **Chamois (AOT, JIT off)** | **43,939** | 11,904 | 30,375 | 45,281 | 43,215 | 45,109 | 39,367 | 43,272 | 255,545 |
| Ibex (AOT, JIT off, `b8a31814`) | 27,179 | 7,269 | 8,351 | 47,900 | 14,446 | 31,204 | 20,890 | 51,315 | 211,915 |
| **Chamois (Interpreter, JIT off)** | **16,350** | 7,082 | 12,014 | 7,947 | 23,337 | 23,771 | 35,675 | 28,318 | 13,477 |
| Ibex (Interpreter, JIT off, `b8a31814`) | 10,671 | 4,727 | 5,878 | 3,538 | 19,201 | 20,596 | 20,778 | 25,254 | 8,244 |
| Static Hermes (AOT, `-O`, `ad4b25d2`) | 8,680 | 5,511 | 5,131 | 8,282 | 14,696 | 17,281 | 4,424 | 12,721 | 9,627 |
| Hermes (Interpreter, `ad4b25d2`) | 6,849 | 3,329 | 3,597 | 5,613 | 11,034 | 13,738 | 4,100 | 12,476 | 9,293 |
| V8 (JIT off, Node.js `--jitless`) | 6,061 | 2,923 | 3,306 | 2,880 | 9,268 | 13,759 | 7,216 | 16,469 | 4,316 |
| JSC (JIT off, `jsc --useJIT=false`) | 5,516 | 3,544 | 3,094 | 4,247 | 8,018 | 11,845 | 2,211 | 16,420 | 5,337 |
| ***Chamois Opt-In JIT (`--jit`, ARM64)*** | ***48,003*** | *21,619* | *27,122* | *42,842* | *70,299* | *42,505* | *37,495* | *38,029* | *263,410* |
| *Ibex Opt-In JIT (`--jit`, ARM64, `b8a31814`)* | *46,582* | *25,428* | *33,700* | *48,283* | *58,977* | *32,625* | *31,034* | *75,110* | *119,462* |

</details>

<details>
<summary>Reproduce V8-v7 benchmarks (Chamois, Ibex, V8, JSC, Hermes)</summary>

[scripts/bench-v8-v7.mjs](scripts/bench-v8-v7.mjs) fetches the unmodified upstream V8-v7 files into `~/.cache/chamois-v8-v7`, assembles `v8-v7-bundle.js`, and runs 3 alternating rounds (scheduled on macOS P-cores with `taskpolicy -a`, reporting the median run by composite score):

```bash
# Build Chamois in release mode
CHAMOIS_FAST_BUILD=1 swift build -c release --product chamois

# Run Chamois AOT and Interpreter
node scripts/bench-v8-v7.mjs

# Compare against a local expo/ibex checkout (builds ibex3c, libibex_aot_rt.a, and ibex3 with/without JIT)
node scripts/bench-v8-v7.mjs --ibex-dir /path/to/ibex --build-ibex --jit

# Include V8 (--jitless), JSC (--useJIT=false), and Hermes/Static Hermes
HERMES_BIN=/path/to/hermes SHERMES_BIN=/path/to/shermes \
  node scripts/bench-v8-v7.mjs --ibex-dir /path/to/ibex --v8-jitless --jsc --hermes --jit
```

To run the same bundle manually without the script:

```bash
BUNDLE=$(node scripts/bench-v8-v7.mjs --bundle-only)
BIN="$(CHAMOIS_FAST_BUILD=1 swift build -c release --show-bin-path)/chamois"

# Chamois
"$BIN" build --aot "$BUNDLE" -o chamois-v8-v7-aot
taskpolicy -a ./chamois-v8-v7-aot
taskpolicy -a "$BIN" "$BUNDLE"
taskpolicy -a "$BIN" --jit "$BUNDLE"

# Ibex (from an expo/ibex checkout)
cargo build --locked --release -p ibex-compiler-cli -p ibex-aot-rt
cargo build --locked --release -p ibex-cli && cp target/release/ibex3 ibex3-nojit
cargo build --locked --release -p ibex-cli --features jit && cp target/release/ibex3 ibex3-jit
./target/release/ibex3c --script "$BUNDLE" -o ibex-v8-v7.ibc
./target/release/ibex3c --script --aot --aot-no-lockdown "$BUNDLE" -o ibex-v8-v7-aot
taskpolicy -a ./ibex-v8-v7-aot --no-lockdown --max-heap-mb 512
taskpolicy -a ./ibex3-nojit --no-lockdown --max-heap-mb 512 ibex-v8-v7.ibc
taskpolicy -a ./ibex3-jit --jit --no-lockdown --max-heap-mb 512 ibex-v8-v7.ibc
```

</details>

### Meta Hermes Showcase Suite (10 Workloads, JIT-less VMs)

Untyped JavaScript workloads from `facebook/hermes/benchmarks` on Apple M5 Pro (median of 3 runs in `ms`, lower is faster; `expo/ibex` `b8a31814` with its default options). Chamois AOT beats Static Hermes (`-O`) on **10 of 10**, Hermes on **9 of 10**, V8 (`--jitless`) on **10 of 10**, JSC (`--useJIT=false`) on **10 of 10**, and Ibex AOT on **3 of 10**. The pure interpreter beats Hermes on **8 of 10**, V8 (`--jitless`) on **10 of 10**, JSC on **10 of 10**, and the Ibex interpreter on **7 of 10**:

| Benchmark | Chamois AOT | Chamois Interp | Ibex AOT | Ibex Interp | Static Hermes (`-O`) | Hermes | V8 (`--jitless`) | JSC (`--useJIT=false`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `nbody` | **49 ms** | 227 ms | 200 ms | 236 ms | 133 ms | 210 ms | 632 ms | 460 ms |
| `raytracer` | **191 ms** | 320 ms | 1,407 ms | 1,466 ms | 356 ms | 466 ms | 657 ms | 573 ms |
| `widgets` | 327 ms | 364 ms | **181 ms** | 328 ms | 447 ms | 514 ms | 446 ms | 807 ms |
| `widgets-classes` | 315 ms | 354 ms | **147 ms** | 312 ms | 427 ms | 485 ms | 452 ms | 821 ms |
| `MiniReact` | 519 ms | 783 ms | **357 ms** | 841 ms | 879 ms | 1,125 ms | 1,573 ms | 1,803 ms |
| `richards` | 114 ms | 213 ms | **25 ms** | 184 ms | 185 ms | 373 ms | 462 ms | 381 ms |
| `many-subclasses` | **2,851 ms** | 5,020 ms | 4,009 ms | 7,549 ms | 4,511 ms | 7,603 ms | 8,348 ms | 14,132 ms |
| `map-objects` | 201 ms | **151 ms** | 196 ms | 343 ms | 258 ms | 272 ms | 529 ms | 328 ms |
| `map-strings` | 226 ms | **162 ms** | 176 ms | 294 ms | 347 ms | 369 ms | 528 ms | 369 ms |
| `string-switch` | 241 ms | 241 ms | **204 ms** | 301 ms | 1,390 ms | 207 ms | 1,483 ms | 569 ms |

### Real-World App &amp; React Patterns (15 Workloads, Pure Bytecode Interpreters)

Common React, React Native, and application JS patterns (props destructuring/rest/spread, multi-source `Object.assign`, `Object.create`, `Object.values().filter().map()`, `shallowEqual`, string normalization, template literals, dense array mutations, `WeakMap`, `parseInt`/`parseFloat`/`Number.*`, `Date.now`, `bind`/`call`/`apply`, 30-row VDOM render, and `async`/`await`) measured on Apple M5 Pro with pure JIT-less bytecode interpreters (median of 5 runs in `ns`, lower is faster; `expo/ibex` `b8a31814`). Across all 15 workloads, Chamois's interpreter averages **2.17x faster than Hermes** (geomean; faster in **14 of 15**), **1.97x faster than JSC `--useJIT=false`** (15 of 15), **1.74x faster than V8 `--jitless`** (15 of 15), and **1.10x faster than the Ibex interpreter** (9 of 15):

<p align="center">
  <img alt="Chamois Pure Interpreter Real-World App and React Patterns benchmarks on Apple M5 Pro" src="assets/bench-real-world-interp.svg" width="100%">
</p>

<details>
<summary>Full 15-workload Real-World Interpreter table</summary>

| Workload | Chamois Interp | Ibex Interp | Hermes (`-Xmicrotask-queue`) | V8 (`--jitless`) | JSC (`--useJIT=false`) | vs Ibex | vs Hermes | vs V8 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `react-props-rest+spread (4 excl)` | 64 ns | **55 ns** | 183 ns | 132 ns | 111 ns | 0.86x | 2.86x | 2.06x |
| `object-assign-3src` | 52 ns | **34 ns** | 218 ns | 77 ns | 74 ns | 0.65x | 4.19x | 1.48x |
| `object-create (null & proto)` | **26 ns** | 30 ns | 35 ns | 51 ns | 58 ns | 1.15x | 1.35x | 1.96x |
| `object-values+filter+map (40)` | **569 ns** | 575 ns | 1,285 ns | 2,525 ns | 1,679 ns | 1.01x | 2.26x | 4.44x |
| `react-shallow-equal (6 keys)` | **182 ns** | 203 ns | 255 ns | 310 ns | 358 ns | 1.12x | 1.40x | 1.70x |
| `str-trim+replace(str)+split` | **103 ns** | 176 ns | 403 ns | 226 ns | 222 ns | 1.71x | 3.91x | 2.19x |
| `template-literal-url` | **40 ns** | 45 ns | 76 ns | 55 ns | 91 ns | 1.12x | 1.90x | 1.38x |
| `array-shift+unshift+splice` | 86 ns | **66 ns** | 164 ns | 116 ns | 109 ns | 0.77x | 1.91x | 1.35x |
| `weakmap-get+has+set` | 30 ns | 36 ns | **29 ns** | 40 ns | 43 ns | 1.20x | 0.97x | 1.33x |
| `parseInt+parseFloat+Number.*` | **63 ns** | 95 ns | 176 ns | 91 ns | 171 ns | 1.51x | 2.79x | 1.44x |
| `Date.now()` | **22 ns** | 31 ns | 24 ns | 29 ns | 35 ns | 1.41x | 1.09x | 1.32x |
| `bind+call+apply` | 50 ns | **48 ns** | 66 ns | 93 ns | 82 ns | 0.96x | 1.32x | 1.86x |
| `react-vdom-render-30-rows` | 5,138 ns | **4,300 ns** | 12,533 ns | 8,303 ns | 10,802 ns | 0.84x | 2.44x | 1.62x |
| `array-reduce+join+includes` | 120 ns | **115 ns** | 231 ns | 227 ns | 370 ns | 0.96x | 1.93x | 1.89x |
| `async-await (2 awaits/iter)` | **102 ns** | 212 ns | 888 ns | 161 ns | 201 ns | 2.08x | 8.71x | 1.58x |

</details>

### VM Checkpoint, Rollback &amp; Fork (`chamois-bench --snapshots`)

Measured on Apple M5 Pro in `-c release` (median of 11 runs after a warm-up of 100 ms, and of 3 such measurements, all timings in `ns`). Because Chamois's 32-bit offset heap cage needs zero object-graph deserialization and uses OS Copy-on-Write (`mach_vm_remap`) for large heaps, both rollback and fork stay flat even at ~1 MiB of live JS objects (12,000 objects):

| Operation | Median |
| :--- | ---: |
| Cold `JSVM()` + preload 200 objects + `Map` | 109,625 ns |
| `vm.checkpoint()` (compact old-gen, 35 KiB) | 24,541 ns |
| `vm.rollback(to: cp)` (35 KiB heap) | **6,083 ns** |
| `cp.fork()` -> isolated `JSVM` (35 KiB heap) | **25,333 ns** |
| `vm.rollback(to: bigCP)` (~1 MiB CoW heap, 12k objects) | **5,875 ns** |
| `bigCP.fork()` -> isolated `JSVM` (~1 MiB CoW heap, 12k objects) | **23,375 ns** |

### TypeScript Level 2 Type-Guided AOT (`chamois-bench --ts-aot`)

Identical workloads compiled as untyped JavaScript vs TypeScript with `: number` and `TypedArray` parameter/return annotations (median of 7 runs in `-c release` after a warm-up of 100 ms, and of 3 such measurements, all timings in `ns`):

| Workload | Description | Interpreter | Untyped JS AOT | Typed TS L2 AOT | TS vs JS AOT | TS vs Interp |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `xormix_i32_250k` | 250k `Int32Array` bitwise xor-mix kernel | 1,696,500 ns | 2,543,042 ns | **22,250 ns** | 114.29x | 76.25x |
| `blur3_f32_250k` | 250k `Float32Array` 3-tap box blur | 2,335,417 ns | 2,780,583 ns | **61,625 ns** | 45.12x | 37.90x |
| `saxpy_f64_250k` | 250k `Float64Array` SAXPY (`y[i] = a * x[i] + y[i]`) | 1,398,875 ns | 1,844,333 ns | **43,375 ns** | 42.52x | 32.25x |
| `dot_f64_250k` | 250k `Float64Array` dot product | 1,133,041 ns | 1,899,542 ns | **119,334 ns** | 15.92x | 9.49x |
| `rgba_gray_250k` | 250k-pixel `Uint8ClampedArray` RGBA -> luma | 2,559,958 ns | 2,814,750 ns | **193,834 ns** | 14.52x | 13.21x |
| `shade_chain_200k` | 200k unboxed multi-function `: number` call chain | 6,617,250 ns | 3,704,583 ns | **260,917 ns** | 14.20x | 25.36x |

### Experimental React Native iOS App on iPhone 16 Pro (Release)

Measured on a physical iPhone 16 Pro running a React Native Release app (median of 11 cold launches after 1 warmup), loading the full React Native bundle from zero-copy `mmap` bytecode (`.chbc` v2 via the experimental `ChamoisJSI` adapter vs `.hbc` via Hermes):

| Metric | Chamois (`.chbc` v2) | Hermes (`.hbc`) | Delta |
| :--- | ---: | ---: | ---: |
| Cold launch to first content (`contentDidAppear`, median) | 139,000,000 ns | 135,800,000 ns | +2.4% |
| Cold launch to first content (`contentDidAppear`, min) | 135,800,000 ns | 131,600,000 ns | +3.2% |
| Memory footprint at first content (`fp0`, median) | **34,146,096 B** | 39,995,184 B | **-14.6%** |
| Settled memory footprint at +5s (`fp5`, median) | **89,933,784 B** | 95,422,400 B | **-5.8%** |

### Exact `expo/ibex3` Suite (16 Workloads)

Median of 7 calibrated 50 ms samples (5 samples for `j7-u8-16m`), and of 3 such runs, in nanoseconds (`ns`), comparing against Ibex (`b8a31814`), Bun `1.4.5` (JavaScriptCore FTL), Node.js `v26.13.1` (V8 14.6 TurboFan), Static Hermes (`shermes -O`), and Hermes on the same machine under identical interactive QoS. Chamois AOT beats Ibex AOT on **15 of 16** workloads. Chamois's pure interpreter beats Hermes on **12 of 16** and the Ibex interpreter on **7 of 16**:

| Workload | Chamois AOT | Ibex AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Hermes | Chamois Interp | Ibex Interp |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `j1-1shape` | **67,812 ns** | 127,556 ns | 105,221 ns | 88,682 ns | 802,030 ns | 1,477,064 ns | 1,301,746 ns | 654,047 ns |
| `j1-2shape` | **85,639 ns** | 136,068 ns | 112,486 ns | 110,344 ns | 2,135,137 ns | 1,848,838 ns | 1,398,060 ns | 730,359 ns |
| `j1-4shape` | **95,292 ns** | 190,299 ns | 150,562 ns | 182,054 ns | 2,127,276 ns | 1,833,331 ns | 1,500,372 ns | 763,598 ns |
| `j3-json-1m` | **364,981 ns** | 779,751 ns | 615,664 ns | 1,310,626 ns | 1,903,613 ns | 2,108,108 ns | 367,437 ns | 826,882 ns |
| `j4-schema` | **331,084 ns** | 993,058 ns | 655,191 ns | 1,319,611 ns | 2,962,263 ns | 3,674,416 ns | 2,907,971 ns | 2,503,360 ns |
| `j7-u8-16m` | **385,414 ns** | 868,371 ns | 4,012,216 ns | 5,412,787 ns | 223,000,064 ns | 211,000,064 ns | 68,655,708 ns | 10,482,733 ns |
| `m-loop` | 65,271 ns | **13,843 ns** | 226,480 ns | 225,801 ns | 606,635 ns | 2,318,181 ns | 4,098,365 ns | 2,450,052 ns |
| `m-call0` | **7 ns** | 539,591 ns | 218,004 ns | 222,605 ns | 3,176,473 ns | 4,937,496 ns | 4,167,282 ns | 5,483,033 ns |
| `m-call1` | **65,259 ns** | 465,452 ns | 225,828 ns | 225,161 ns | 4,312,504 ns | 5,840,005 ns | 4,787,361 ns | 6,210,213 ns |
| `m-call3` | **65,345 ns** | 464,504 ns | 226,642 ns | 225,075 ns | 4,515,150 ns | 6,187,488 ns | 5,182,653 ns | 6,888,329 ns |
| `m-call-method` | **10 ns** | 540,848 ns | 218,084 ns | 223,114 ns | 5,031,248 ns | 5,899,994 ns | 3,945,688 ns | 5,665,000 ns |
| `m-alloc-obj0` | **780,864 ns** | 2,851,628 ns | 2,631,888 ns | 4,727,521 ns | 3,466,667 ns | 4,800,000 ns | 4,947,595 ns | 5,582,142 ns |
| `m-alloc-obj4` | **1,244,007 ns** | 3,583,061 ns | 2,410,179 ns | 4,781,115 ns | 10,125,008 ns | 14,500,011 ns | 11,780,025 ns | 8,944,930 ns |
| `m-alloc-arr4` | **1,592,490 ns** | 4,729,750 ns | 3,182,228 ns | 5,428,379 ns | 12,142,848 ns | 13,230,769 ns | 15,047,417 ns | 9,114,507 ns |
| `m-alloc-closure` | **765,729 ns** | 4,339,406 ns | 3,512,275 ns | 6,671,891 ns | 4,485,712 ns | 7,600,000 ns | 10,792,125 ns | 8,908,173 ns |
| `m-alloc-concat` | **589,704 ns** | 6,941,219 ns | 2,190,958 ns | 852,392 ns | 12,285,714 ns | 13,583,339 ns | 12,084,208 ns | 12,462,933 ns |

### Realistic Application JS Suite (6 Workloads)

The same measurement method and engines:

| Workload | Description | Chamois AOT | Ibex AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Chamois Interp | Ibex Interp |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `r1-fib30` | Recursive numeric compute (`fib(30)`) | **1,112,984 ns** | 14,773,188 ns | 2,590,421 ns | 3,871,149 ns | 14,083,328 ns | 16,002,844 ns | 13,037,767 ns |
| `r2-u8-frame-sum` | 4 MiB global `Uint8Array` checksum | **34,539 ns** | 171,886 ns | 954,876 ns | 958,620 ns | 55,000,064 ns | 21,406,583 ns | 2,557,692 ns |
| `r3-json-api-feed` | 2,048-row JSON parse + filter + stringify | **137,768 ns** | 218,752 ns | 205,147 ns | 515,657 ns | 484,178 ns | 148,186 ns | 227,519 ns |
| `r4-particle-energy` | 8k polymorphic 3D particle energy pass | **104,983 ns** | 176,219 ns | 158,327 ns | 150,633 ns | 2,476,190 ns | 1,536,411 ns | 827,400 ns |
| `r5-config-validator` | 5k nested DTO schema validations | **237,993 ns** | 704,486 ns | 481,185 ns | 996,343 ns | 2,135,137 ns | 1,938,367 ns | 1,794,266 ns |
| `r6-bitwise-hash` | 1M FNV-like integer mixing loop | 441,772 ns | 3,375,685 ns | 442,302 ns | **441,587 ns** | 3,291,664 ns | 8,834,708 ns | 6,748,078 ns |

### Swift <-> JS Zero-Copy Seam Suite (`Tests/ChamoisBenchmarks`)

| Scenario | Median | Min |
| :--- | ---: | ---: |
| `host-fn: noop` (JS -> Swift raw native call) | 10 ns | 10 ns |
| `host-fn: add two Ints` (JS -> Swift typed thunk) | 16 ns | 16 ns |
| `host-fn: concat two strings` (JS -> Swift typed thunk) | 47 ns | 47 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR read` (2 Swift properties) | 10 ns | 10 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR write` (1 Swift property) | 6 ns | 6 ns |
| `JSRecord: 1,000-row Swift -> JS zero-copy + AOT sum` | 30,083 ns | 29,476 ns |
| `DetachedBufferScope: 1 MiB zero-copy Swift -> JS AOT sum` | 8,139 ns | 8,110 ns |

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

Runner options: `--suite <path>` (repeatable), `--filter <substring>`, `--exclude <substring>` (repeatable), `--failures <n>` (top clustered failure reasons), `--samples <n>` (sample failing test paths), `--aot` (compile each test via C11 AOT), `--jit` (run with the ARM64 JIT), `--fuel <n>` (per-test instruction budget, default `80000000`; `0` gives no limit, which also turns on the C fast paths that are off under a fuel limit), `--nursery-kb <n>` (nursery size of each test VM in KiB, default `4096`), `--root <dir>` (default `.test262`), `--expect-failures <file>` (exit 1 when a test fails that is not in the file, or when a test in the file passes), `--write-failures <file>` (write the list of failures), `--debug-statements` (compile with debugger markers), and `--debug-hook` (also run with a debugger hook that is on).

CI runs the gate on macOS with [`Tests/test262-expected-failures.txt`](Tests/test262-expected-failures.txt) (11 known failures), and the JSI suite with and without GC stress. CI also runs the gate with nurseries of 4, 8, and 16 KiB and no fuel limit, with and without the JIT. With a small nursery, a minor GC runs at many more points of a test, which finds code that keeps a heap value across an allocation without a root.

### Conformance Summary

Measured in `-c release` against pinned `tc39/test262` commit `44cb9212` across all 91 non-`Temporal` / non-`Intl` `built-ins/*` and `language/*` suites with zero skips (`pass / total`, full 43,103-test run completes in 8.4 s including multi-threaded `$262.agent` Atomics tests):

- **Default 3 suites** (`built-ins/JSON`, `language/types`, `built-ins/Math`): **606 / 606 (100.0%)**
- **5-suite core benchmark** (`built-ins/JSON`, `language/types`, `built-ins/Math`, `language/statements`, `language/expressions`): **21,159 / 21,161 (99.99%)**
- **All 91 suites (88 at 100.0%)**: **43,092 / 43,103 (99.97%)**

#### Built-ins Suites (63 suites: 62 at 100.0%)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `built-ins/Object` | 3,411 | 0 | 0 | 100.0% |
| `built-ins/Array` | 3,084 | 0 | 0 | 100.0% |
| `built-ins/RegExp` | 1,879 | 0 | 0 | 100.0% |
| `built-ins/TypedArray` | 1,453 | 0 | 0 | 100.0% |
| `built-ins/String` | 1,223 | 0 | 0 | 100.0% |
| `built-ins/TypedArrayConstructors` | 744 | 0 | 0 | 100.0% |
| `built-ins/Promise` | 732 | 0 | 0 | 100.0% |
| `built-ins/Iterator` | 684 | 0 | 0 | 100.0% |
| `built-ins/DataView` | 560 | 0 | 0 | 100.0% |
| `built-ins/Function` | 509 | 0 | 0 | 100.0% |
| `built-ins/Atomics` | 389 | 0 | 0 | 100.0% |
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
| `built-ins/Date` | 602 | 8 | 0 | 98.7% |
| **Built-ins Subtotal** | **19,263** | **8** | **0** | **100.0%** |

#### Language Suites (28 suites: 26 at 100.0%)

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `language/expressions` | 11,156 | 0 | 0 | 100.0% |
| `language/module-code` | 599 | 0 | 0 | 100.0% |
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
| `language/statements` | 9,397 | 2 | 0 | 99.98% |
| `language/import` | 128 | 1 | 0 | 99.2% |
| **Language Subtotal** | **23,829** | **3** | **0** | **99.99%** |

*(The 11 remaining failures across the 91 suites are in `Date.prototype.toTemporalInstant` (8, requiring Stage 3 `Temporal`) and `nonextensible-applies-to-private` (3, a Stage 1 proposal that conflicts with ES2022 `PrivateFieldAdd`).)*

#### ECMA-402 `intl402` Suites (16 suites, Foundation-backed, zero bundled ICU tables)

Measured in `-c release` across all 16 `intl402/*` suites (completes in 828 ms): **941 / 1,221 (77.1%)** overall, or **941 / 1,159 (81.2%)** excluding 62 tests that require Stage 3 `Temporal`.

| Suite | Pass | Fail | Skip | Pass Rate |
| :---- | ---: | ---: | ---: | --------: |
| `intl402/String` | 19 | 0 | 0 | 100.0% |
| `intl402/Date` | 12 | 0 | 0 | 100.0% |
| `intl402/Number` | 7 | 0 | 0 | 100.0% |
| `intl402/TypedArray` | 1 | 0 | 0 | 100.0% |
| `intl402/Segmenter` | 74 | 5 | 0 | 93.7% |
| `intl402/Collator` | 60 | 5 | 0 | 92.3% |
| `intl402/DisplayNames` | 52 | 5 | 0 | 91.2% |
| `intl402/ListFormat` | 72 | 9 | 0 | 88.9% |
| `intl402/BigInt` | 9 | 2 | 0 | 81.8% |
| `intl402/Locale` | 155 | 36 | 0 | 81.2% |
| `intl402/RelativeTimeFormat` | 65 | 15 | 0 | 81.2% |
| `intl402/PluralRules` | 43 | 10 | 0 | 81.1% |
| `intl402/Intl` | 51 | 15 | 0 | 77.3% |
| `intl402/NumberFormat` | 176 | 75 | 0 | 70.1% |
| `intl402/DateTimeFormat` | 144 | 102 | 0 | 58.5% |
| `intl402/Array` | 1 | 1 | 0 | 50.0% |
| **ECMA-402 Subtotal** | **941** | **280** | **0** | **77.1%** |

## License

Chamois is released under the [MIT License](LICENSE).
