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

- **Fast without a JIT, with 10/10 wins against Static Hermes on Meta's Hermes Showcase (plus opt-in desktop ARM64 JIT):** Scores **44,637** on unmodified V8-v7 in C11 AOT with the JIT off (1.65x Ibex AOT `b8a31814` at 27,091; 5.14x Static Hermes AOT, 6.56x Hermes, 7.39x V8 `--jitless`, 8.19x JSC `--useJIT=false`) and **16,233** in the pure bytecode interpreter (1.53x Ibex Interpreter at 10,607; 1.87x Static Hermes AOT, 2.38x Hermes, 2.69x V8 `--jitless`, 2.98x JSC `--useJIT=false`) on Apple M5 Pro, or **48,039** with the opt-in `--jit` tier on macOS/Linux ARM64 (compiled out completely on iOS and Windows). Beats Static Hermes (`-O`) on **10 of 10** Hermes Showcase workloads, JSC (`--useJIT=false`) on **10 of 10**, and Ibex AOT on **15 of 16** `expo/ibex3` workloads with zero JIT entitlements; on 15 real-world React/app workloads, the pure interpreter averages **2.23x faster than Hermes** (faster in **14 of 15**), **2.02x faster than JSC (`--useJIT=false`)** (**15 of 15**), **1.81x faster than V8 (`--jitless`)** (**15 of 15**), and **1.13x faster than Ibex** (**8 of 15**).
- **Microsecond VM fork &amp; atomic rollback (transactional sandboxing):** Because every internal heap reference is a 32-bit offset inside one contiguous cage, Chamois checkpoints, forks (`22,750 ns`, ~44,000 isolated sandboxes/sec), and rolls back (`5,792 ns`, ~173,000 rollbacks/sec) even a ~1 MiB warmed VM in constant time via OS Copy-on-Write with zero object-graph deserialization. Paired with deterministic fuel limits, strict cage memory caps, no JIT (`MAP_JIT`) pages unless the host turns the JIT on, and capability-only globals, untrusted plugin or LLM-generated code can even trigger OOM or infinite loops and rewind cleanly via `vm.withTransaction`.
- **Modern cross-platform Swift 6 alternative to `JavaScriptCore`:** Zero C++ runtime, zero bundled ICU tables, and zero external SwiftPM dependencies. Compiles out of the box with SwiftPM (`from: "0.6.0"`) on **macOS, iOS, Linux (`x64`/`arm64`), and Windows (`x64`/`arm64`)**. Share pre-shaped `JSRecord` structs, Swift classes with real JS prototype chains and `extends`, raw binary buffers (`JSReadView`, `DetachedBufferScope` via Swift 6 `~Copyable` lifetimes, 10 ns property reads), and native Swift `async`/`await` <-> JS `Promise` calls (`LockedJSVM`, `JSEventLoop`, opt-in Web/WinterCG globals).
- **Direct TypeScript, JSX/TSX, `node_modules` resolution &amp; standalone binaries:** Parses and runs `.ts`, `.jsx`, and `.tsx` directly (classic and React 17+ automatic JSX runtimes, `@jsx`/`@jsxImportSource` pragmas), resolves `node_modules` (`package.json` `exports`/`imports`, scoped packages, symlinks, CommonJS interop), and uses `: number` and `TypedArray` annotations in C11 AOT for SIMD-friendly loops (**11.11x to 89.73x** faster than untyped JS AOT). Bundle JS/TS/TSX, ESM, CJS, and `node_modules` graphs into self-contained executables (`chamois build app.tsx -o myapp [--aot]`) on macOS (Mach-O), Linux (ELF), and Windows (PE), or emit App Store-safe static `.a` archives (`chamois compile-aot --target ios-arm64 --pgo app.cpuprofile --aot-size`).
- **Battle-tested compatibility (99.97% Test262 &amp; experimental React Native JSI):** Passes **43,092 / 43,103** across 91 `built-ins/*` and `language/*` suites (88 at 100.0%, zero skips, 8.4 s full run) plus **941 / 1,221** ECMA-402 `intl402` tests using system Foundation APIs (zero ICU bloat). An optional experimental `ChamoisJSI` adapter runs BareExpo, the test app of the Expo repository, on a physical iPhone 16 Pro. The app starts as fast as with Hermes and uses **18.4% less memory** at first content (`34,883,448 B` vs `42,764,080 B`). The adapter averages **1.35x faster than Hermes** across the 183 benchmarks of `expo-modules-jsi`.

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

# Precompile JS/TS to file-mapped .chbc bytecode and run it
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

- **`CChamoisABI`** (`DispatchABI.h`, `ChamoisPlatform.h`, `ChamoisZlib.h`, `ChamoisTLS.h`, `ChamoisSync.h`, `RegExpABI.h`, `Dispatch.c`, `DispatchTail.h`, `JIT.c`, `AotHelpers.c`, `GC.c`, `JSON.c`, `CompactBytecode.c`, `RegExp.c`, `Sync.c`, `Platform.c`, `Zlib.c`, `TLS.c`): Single source of truth for the binary ABI shared verbatim across Swift, the handwritten C bytecode interpreter (32-byte-aligned `preserve_none` + `musttail` tail-call dispatch on Apple and Linux arm64/x86_64 with computed-goto fallback on Windows, `preserve_most` slow-path trampolines), the opt-in ARM64 runtime JIT (`JIT.c`, compiled out on iOS and Windows), native C11 generational GC with nursery Cheney scavenging and incremental tri-color mark-sweep old generation (`GC.c`), native C11 NEON `JSON.parse`/`JSON.stringify`, a native C backtracking/DFA RegExp engine with lazy compilation, DFA leftmost-start acceleration, and ARM64 NEON literal/char-class scanning, cross-platform OS/crypto/socket/zlib/TLS primitives (`Platform.c`, `Zlib.c`, `TLS.c`), re-entrant locks (`os_unfair_lock` on Apple, `pthread_mutex_t` on Linux, `SRWLOCK` on Windows), static AOT registry (`AotHelpers.c`), and emitted C11 native AOT modules.
- **`ChamoisCore`** (`JSValue`, `HeapCage`, `Bytecode`, `BytecodeFile`, `JSRegExp`, `PlatformLock`, `ChamoisTLS`):
  - 64-bit NaN-boxed `JSValue` registers (`BitwiseCopyable`) and 32-bit `SmallValue` heap slots (compressed 8-byte aligned `HeapPtr32` + 29-bit SMIs + immediates).
  - Contiguous 32-bit offset heap cage backed by portable virtual memory (`ch_vm_reserve` / `ch_vm_commit` / `ch_vm_free`) with a native C11 generational GC (`GC.c` + `HeapCage.swift`: bump-allocated nursery, incremental tri-color mark-sweep old generation with segregated free lists and multi-LAB promotion, unified `barrierLimit` write barrier, `HostArena` string copy-on-promotion, inline array expandos, and deterministic ARC finalization for swept host objects and `ArrayBuffer`s).
  - Register bytecode ISA, verifier, `.chbc` v4 file-mapped bytecode loader (`MappedBytecodeImage` with compact code that is decoded at the first call, compact `SmallFuncDesc`, and `CHBCLIT` constant literal buffers; v3 files stay readable), portable `ChamoisLock` / `ChamoisPlatform`, and ECMA-262 RegExp flag/pattern validator.
- **`ChamoisVM`** (`ShapeTable`, `JSVM`, `LazyProperties`, `NativeClass`, `BatchProperties`, `SnapshotState`, `VMSafety`, `EventLoop`, `Timers`, `SlowPaths`, `Builtins`, `BuiltinsExtra`, `BuiltinsCollections`, `BuiltinsES2025`, `BuiltinsAtomics`, `BuiltinsShadowRealm`, `BuiltinsIntl`, `BoundFunction`, `CollectionIndex`, `Profiler`, `RealmSupport`, `RegExpBuiltin`, `Uint8ArrayBase64Hex`, `IteratorHelpers`, `JSONBuiltin`, `JSIPrimitives`):
  - Hidden-class shapes, 4-entry polymorphic inline caches (`ChPic4`) for own properties, multi-hop/overflow/absent prototype chains, primitives, closures, and globals; `PackedDouble` arrays with automatic `PACKED_SV -> PACKED_DOUBLE` promotion; resizable/immutable `ArrayBuffer` and `SharedArrayBuffer`; `Atomics` (seq-cst C11 atomics, `wait`/`waitAsync`/`notify`, `pause`); all 11 `TypedArray`s (`Int8Array` through `BigUint64Array`); ES2025 `Uint8Array` Base64/Hex; `DataView` (including ES2025 `Float16`); `BigInt`; `Symbol`; `Map`/`Set`/`WeakMap`/`WeakSet` (including Symbol weak keys and `getOrInsert`/`getOrInsertComputed`); `WeakRef`/`FinalizationRegistry`; `Proxy`/`Reflect`; `Promise` + microtask queue (`allKeyed`/`allSettledKeyed`); `JSEventLoop`, `JSTimerScheduler`, and `TextEncoder`/`TextDecoder`; `RegExp` (named capture groups, `/d` indices, `/v` unicodeSets, `RegExp.escape`); lossless WTF-8 `String`; ECMA-402 `Intl` (`Locale`, `NumberFormat`, `DateTimeFormat`, `Collator`, `PluralRules`, `Segmenter`, `ListFormat`, `RelativeTimeFormat`, `DisplayNames`); `Error.isError`/`cause`/`Error.prototype.stack` accessor; `SuppressedError`; `DisposableStack`/`AsyncDisposableStack`; ES2025/ES2026 `Iterator` helpers; multi-realm execution and `ShadowRealm`; `AbstractModuleSource`; ES modules + dynamic `import()`; generators (`function*`); `async`/`await`; async iteration (`for await`, `async function*`, `Array.fromAsync`); deterministic fuel budgets; zero-overhead-when-disabled CPU profiling (`.cpuprofile` + PGO selective AOT masks) and live debugger hooks; flat generational `HostRoot` table (zero weak side tables); opt-in concurrency and cross-runtime safeguards (`JSVMConfiguration`); and transparent mixed-mode AOT + interpreter execution.
- **`ChamoisWeb`** (`WebGlobals`, `WebEvents`, `WebBlob`, `WebCompression`, `WebStreams`, `WebFetch`, `WebSocket`; `Chamois` exports it, `ChamoisRuntime` and `ChamoisJSI` do not contain it): Opt-in Web/WinterCG globals (streaming `fetch`, `Headers`, `Request`, `Response`, `ReadableStream`, `WritableStream`, `TransformStream`, `TextEncoderStream`/`TextDecoderStream`, `ByteLengthQueuingStrategy`/`CountQueuingStrategy`, RFC 6455 `WebSocket` over `ws://` and `wss://`, `URL`, `URLSearchParams`, `EventTarget`, `Event` and its subclasses, `AbortController`/`AbortSignal`, `DOMException`, `Blob`, `File`, `FormData`, `CompressionStream`/`DecompressionStream`, `crypto.getRandomValues` / `randomUUID` / `subtle.digest`, `structuredClone`, `atob`/`btoa`).
- **`ChamoisJSI`** (opt-in via `CHAMOIS_ENABLE_JSI=1`, `CHAMOIS_RN_JSI_PATH=/path/to/ReactCommon/jsi`):
  - Optional C++ `facebook::jsi::Runtime` adapter (`ChamoisJSIRuntime`) and `ChamoisJSIBridge` C ABI for React Native and Expo Modules v2, with single-owner thread-fast handle pooling, stack-borrowed trampoline handles, quickened JSI method dispatch (`CH_XOP_CALL_METHOD_JSI`), 2-way set-associative property lookup/transition caches, file-mapped `.chbc` bundle loading, automatic lazy dev compilation, zero-copy `ArrayBuffer` interop, `IChamoisRuntime` host extensions (`defineLazyProperties`, `createClass`, `createObjectWithProperties`, `defineProperties`), a debugger client API (`chamois::jsi::InspectorClient`) with a React Native `RuntimeTargetDelegate` (`ReactNative/ChamoisRuntimeFactory.cpp`), and a 142-test `chamois-jsi-tests` suite (71 tests, each also with GC stress).
- **`ChamoisInspector`** (`CDPSession`, `CDPInspectorServer`): Chrome DevTools Protocol debugger as a library. `CDPSession` has no transport: the host gives it the messages of its clients and sends its replies (`Runtime`, `Debugger`, `Profiler`, `HeapProfiler`). `CDPInspectorServer` adds a zero-dependency TCP + HTTP + WebSocket transport for `chrome://inspect`.
- **`ChamoisSeam`** (`JSSeam`, `JSClass`, `JSModule`):
  - Unified Swift class -> JS prototype chain (`vm.registerClass(Dog.self, inherits: Animal.self)`): real prototype inheritance, `instanceof`, JS `class MyDog extends Dog { constructor(...) { super(...); } }`, KeyPath-backed and direct `@convention(c)` fast C-ABI live Swift properties (`CH_PIC_FAST_ACCESSOR`), GC-tracked 1:1 `===` identity preservation, and lazy expando properties on Swift instances.
  - Pre-registered `JSRecord` shapes (`borrowing` slot writers, realm-checked via `vmId`) for O(1) Swift struct <-> JS object materialization and extraction with no JSON serialization.
  - Swift 6 non-copyable (`~Copyable`) zero-copy seam types: `JSReadView` (with `@available(macOS 26, iOS 26, *)` `Span<Double>` / `Span<UInt8>` views), `RootScope`, `DetachedBufferScope` (including zero-copy `borrowUint8Array` with automatic detachment on scope exit), `VMLockToken`, typed `JSModuleBuilder` sync and `asyncFunction` / `asyncMethod` thunks, and `@dynamicMemberLookup` / `@dynamicCallable` `JSHandle`.
- **`ChamoisCompile`**: Zero-dependency pure-Swift JS, TypeScript, JSX, and TSX lexer/parser (`TypeScriptParser`, `JSXParser` with classic and React 17+ automatic runtimes + pragmas), Node.js `node_modules` / `package.json` `exports`/`imports` resolver (`ModuleResolver`), lexical upvalue resolver (unboxed direct upvalues for read-only captures, boxed `ChUpvalCell` only for mutated captures), type-hint capture, and register bytecode compiler.
- **`ChamoisAOT`** (`AOTEmitter`, `AllocLoopOpt`, `ArrayLoopOpt`, `GridStencilOpt`, `LoopOpt`, `FastLeaf`, `UnboxedNum`, `TypedArrayLoopOpt`, `ClangAOTDriver`): Bytecode -> GNU C11 emitter (strict-aliasing clean via `memcpy`, `__restrict` pointers, `-ffp-contract=off -fno-fast-math`, inline C nursery allocators, liveness-filtered spills, `KnownNum` branchless numeric dataflow, shared interpreter PICs + devirtualized calls, allocating-loop versioning with LICM and scalar promotion, untyped JS array loop versioning for `PACKED_DOUBLE` and `PACKED_SV` arrays with intra-block CSE, branch range narrowing, backward `-0.0` observability, and exact bailout, tiled 2D in-place numeric stencil strip-mining, speculative `always_inline` value/mutating/constructor leaves with nursery rollback, TypeScript Level 2 unboxed `: number` multi-function C helpers and hoisted SIMD `TypedArray` compute loops, `--aot-size` / `-Os` outlined PIC mode, PGO compile masks, static auto-registering `.o`/`.a` archives, and transparent mixed-mode AOT/interpreter calls) + cross-platform Clang driver (`.dylib` / `.so` / `.dll` / `.a`).
- **`ChamoisNode`** (opt-in library, kept out of `ChamoisRuntime`): Node.js built-ins (`node:assert`, `node:assert/strict`, `node:async_hooks`, `node:buffer` + global `Buffer`, `node:child_process`, `node:crypto`, `node:events`, `node:fs`, `node:fs/promises`, `node:http`, `node:https`, `node:module`, `node:net`, `node:os`, `node:path`, `node:process` + global `process`, `node:querystring`, `node:stream`, `node:stream/promises`, `node:stream/consumers`, `node:string_decoder`, `node:tls`, `node:url`, `node:util`, `node:worker_threads`, `node:zlib`) with `.default` and `.sandboxed` presets (`vm.installNodeBuiltins(options:)`), snapshot-safe rebinding (`NodeBuiltins.makeSnapshotHostBinder()`), and zero host I/O overhead for mobile embedders that link `ChamoisRuntime`.
- **`ChamoisCLI` & `ChamoisCompilerCLI`**: User-facing `chamois` runner, interactive REPL (pinned header, live JS/TS highlighting, `/` command palette, Tab popup, ghost autosuggestions, checkpoint-isolated live preview, `/undo`/`/snap`/`/restore`, `/bench`, `/bc`, `/c`, `/fuel`, `/heap-limit`, `require()`, static `import`, and top-level `await`), bytecode compiler, static-AOT compiler (`compile-aot`), standalone-binary builder (`StandaloneBuilder`: Mach-O `__CHAMOIS,__bundle` on macOS, ELF overlay on Linux, PE overlay on Windows), CPU profiler, Chrome DevTools CDP server (`--inspect`, from `ChamoisInspector`), and lightweight `chamoisc` build-time `.chbc` bundler compiler (`--source-map`, `--strip-debug`, `--keep-source-text`).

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
- The `.chbc` files of `chamoisc` and `chamois compile` do not contain the source text of the functions, so `String(function)` returns `function name() { [native code] }` there. `--keep-source-text` puts the text into the file.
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

# Opt-in React Native JSI target and JSI compliance suite (74 tests; 148 with GC stress)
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
| **Chamois (AOT, JIT off)** | **44,637** | 11,840 | 29,429 | 45,376 | 43,733 | 47,816 | 38,860 | 47,835 | 256,435 |
| Ibex (AOT, JIT off, `b8a31814`) | 27,091 | 7,237 | 8,324 | 47,626 | 14,401 | 31,217 | 20,862 | 50,842 | 212,064 |
| **Chamois (Interpreter, JIT off)** | **16,233** | 6,785 | 11,657 | 7,911 | 23,606 | 23,854 | 35,402 | 28,628 | 13,504 |
| Ibex (Interpreter, JIT off, `b8a31814`) | 10,607 | 4,790 | 5,785 | 3,572 | 19,166 | 20,452 | 20,406 | 25,450 | 7,950 |
| Static Hermes (AOT, `-O`, `ad4b25d2`) | 8,683 | 5,352 | 5,045 | 8,297 | 14,401 | 17,238 | 4,459 | 13,307 | 9,794 |
| Hermes (Interpreter, `ad4b25d2`) | 6,809 | 3,315 | 3,481 | 5,601 | 10,960 | 13,714 | 4,112 | 12,452 | 9,293 |
| V8 (JIT off, Node.js `--jitless`) | 6,040 | 2,916 | 3,256 | 2,876 | 9,268 | 13,676 | 7,223 | 16,184 | 4,378 |
| JSC (JIT off, `jsc --useJIT=false`) | 5,448 | 3,488 | 2,880 | 4,256 | 7,960 | 11,591 | 2,211 | 16,698 | 5,332 |
| ***Chamois Opt-In JIT (`--jit`, ARM64)*** | ***48,039*** | *21,679* | *27,082* | *44,195* | *70,003* | *42,307* | *37,222* | *37,453* | *264,746* |
| *Ibex Opt-In JIT (`--jit`, ARM64, `b8a31814`)* | *46,568* | *25,509* | *33,687* | *48,510* | *58,533* | *32,531* | *30,973* | *75,306* | *119,462* |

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

Untyped JavaScript workloads from `facebook/hermes/benchmarks` on Apple M5 Pro (median of 7 runs in `ms`, lower is faster; `expo/ibex` `b8a31814` with its default options). Chamois AOT beats Static Hermes (`-O`) on **10 of 10**, Hermes on **9 of 10**, V8 (`--jitless`) on **10 of 10**, JSC (`--useJIT=false`) on **10 of 10**, and Ibex AOT on **3 of 10**. The pure interpreter beats Hermes on **8 of 10**, V8 (`--jitless`) on **10 of 10**, JSC on **10 of 10**, and the Ibex interpreter on **7 of 10**:

| Benchmark | Chamois AOT | Chamois Interp | Ibex AOT | Ibex Interp | Static Hermes (`-O`) | Hermes | V8 (`--jitless`) | JSC (`--useJIT=false`) |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `nbody` | **44 ms** | 233 ms | 180 ms | 243 ms | 137 ms | 217 ms | 653 ms | 470 ms |
| `raytracer` | **190 ms** | 328 ms | 1,434 ms | 1,515 ms | 361 ms | 473 ms | 661 ms | 592 ms |
| `widgets` | 334 ms | 371 ms | **186 ms** | 339 ms | 459 ms | 533 ms | 463 ms | 830 ms |
| `widgets-classes` | 314 ms | 364 ms | **153 ms** | 321 ms | 443 ms | 504 ms | 467 ms | 844 ms |
| `MiniReact` | 537 ms | 826 ms | **353 ms** | 865 ms | 898 ms | 1,148 ms | 1,626 ms | 1,870 ms |
| `richards` | 118 ms | 203 ms | **11 ms** | 191 ms | 193 ms | 379 ms | 475 ms | 403 ms |
| `many-subclasses` | **2,839 ms** | 5,014 ms | 4,121 ms | 7,676 ms | 4,648 ms | 7,796 ms | 8,644 ms | 14,380 ms |
| `map-objects` | 204 ms | **152 ms** | 200 ms | 355 ms | 265 ms | 280 ms | 543 ms | 333 ms |
| `map-strings` | 204 ms | **167 ms** | 184 ms | 304 ms | 360 ms | 378 ms | 531 ms | 382 ms |
| `string-switch` | 228 ms | 254 ms | 213 ms | 305 ms | 1,445 ms | **210 ms** | 1,482 ms | 582 ms |

### Real-World App &amp; React Patterns (15 Workloads, Pure Bytecode Interpreters)

Common React, React Native, and application JS patterns (props destructuring/rest/spread, multi-source `Object.assign`, `Object.create`, `Object.values().filter().map()`, `shallowEqual`, string normalization, template literals, dense array mutations, `WeakMap`, `parseInt`/`parseFloat`/`Number.*`, `Date.now`, `bind`/`call`/`apply`, 30-row VDOM render, and `async`/`await`) measured on Apple M5 Pro with pure JIT-less bytecode interpreters (median of 5 runs in `ns`, lower is faster; `expo/ibex` `b8a31814`). Across all 15 workloads, Chamois's interpreter averages **2.23x faster than Hermes** (geomean; faster in **14 of 15**), **2.02x faster than JSC `--useJIT=false`** (15 of 15), **1.81x faster than V8 `--jitless`** (15 of 15), and **1.13x faster than the Ibex interpreter** (8 of 15):

<p align="center">
  <img alt="Chamois Pure Interpreter Real-World App and React Patterns benchmarks on Apple M5 Pro" src="assets/bench-real-world-interp.svg" width="100%">
</p>

<details>
<summary>Full 15-workload Real-World Interpreter table</summary>

| Workload | Chamois Interp | Ibex Interp | Hermes (`-Xmicrotask-queue`) | V8 (`--jitless`) | JSC (`--useJIT=false`) | vs Ibex | vs Hermes | vs V8 |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `react-props-rest+spread (4 excl)` | 66 ns | **55 ns** | 182 ns | 132 ns | 111 ns | 0.83x | 2.76x | 2.00x |
| `object-assign-3src` | **35 ns** | **35 ns** | 219 ns | 78 ns | 75 ns | 1.00x | 6.26x | 2.23x |
| `object-create (null & proto)` | **26 ns** | 30 ns | 36 ns | 53 ns | 58 ns | 1.15x | 1.38x | 2.04x |
| `object-values+filter+map (40)` | 580 ns | **575 ns** | 1,285 ns | 2,574 ns | 1,687 ns | 0.99x | 2.22x | 4.44x |
| `react-shallow-equal (6 keys)` | **186 ns** | 203 ns | 256 ns | 311 ns | 358 ns | 1.09x | 1.38x | 1.67x |
| `str-trim+replace(str)+split` | **102 ns** | 176 ns | 410 ns | 226 ns | 223 ns | 1.73x | 4.02x | 2.22x |
| `template-literal-url` | **40 ns** | 43 ns | 76 ns | 56 ns | 91 ns | 1.07x | 1.90x | 1.40x |
| `array-shift+unshift+splice` | 84 ns | **67 ns** | 165 ns | 119 ns | 110 ns | 0.80x | 1.96x | 1.42x |
| `weakmap-get+has+set` | 30 ns | 36 ns | **28 ns** | 40 ns | 43 ns | 1.20x | 0.93x | 1.33x |
| `parseInt+parseFloat+Number.*` | **62 ns** | 96 ns | 174 ns | 91 ns | 170 ns | 1.55x | 2.81x | 1.47x |
| `Date.now()` | **22 ns** | 31 ns | 24 ns | 29 ns | 35 ns | 1.41x | 1.09x | 1.32x |
| `bind+call+apply` | 51 ns | **48 ns** | 66 ns | 93 ns | 82 ns | 0.94x | 1.29x | 1.82x |
| `react-vdom-render-30-rows` | 4,990 ns | **4,283 ns** | 12,533 ns | 8,470 ns | 10,829 ns | 0.86x | 2.51x | 1.70x |
| `array-reduce+join+includes` | 121 ns | **113 ns** | 232 ns | 230 ns | 373 ns | 0.93x | 1.92x | 1.90x |
| `async-await (2 awaits/iter)` | **102 ns** | 212 ns | 884 ns | 161 ns | 200 ns | 2.08x | 8.67x | 1.58x |

</details>

### VM Checkpoint, Rollback &amp; Fork (`chamois-bench --snapshots`)

Measured on Apple M5 Pro in `-c release` (median of 11 runs after a warm-up of 100 ms, and of 3 such measurements, all timings in `ns`). Because Chamois's 32-bit offset heap cage needs zero object-graph deserialization and uses OS Copy-on-Write (`mach_vm_remap`) for large heaps, both rollback and fork stay flat even at ~1 MiB of live JS objects (12,000 objects):

| Operation | Median |
| :--- | ---: |
| Cold `JSVM()` + preload 200 objects + `Map` | 103,792 ns |
| `vm.checkpoint()` (compact old-gen, 35 KiB) | 24,875 ns |
| `vm.rollback(to: cp)` (35 KiB heap) | **6,125 ns** |
| `cp.fork()` -> isolated `JSVM` (35 KiB heap) | **24,792 ns** |
| `vm.rollback(to: bigCP)` (~1 MiB CoW heap, 12k objects) | **5,792 ns** |
| `bigCP.fork()` -> isolated `JSVM` (~1 MiB CoW heap, 12k objects) | **22,750 ns** |

### TypeScript Level 2 Type-Guided AOT (`chamois-bench --ts-aot`)

Identical workloads compiled as untyped JavaScript vs TypeScript with `: number` and `TypedArray` parameter/return annotations (median of 7 runs in `-c release` after a warm-up of 100 ms, and of 3 such measurements, all timings in `ns`):

| Workload | Description | Interpreter | Untyped JS AOT | Typed TS L2 AOT | TS vs JS AOT | TS vs Interp |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `xormix_i32_250k` | 250k `Int32Array` bitwise xor-mix kernel | 1,707,666 ns | 2,000,250 ns | **22,291 ns** | 89.73x | 76.61x |
| `blur3_f32_250k` | 250k `Float32Array` 3-tap box blur | 2,429,667 ns | 2,014,250 ns | **61,459 ns** | 32.77x | 39.53x |
| `saxpy_f64_250k` | 250k `Float64Array` SAXPY (`y[i] = a * x[i] + y[i]`) | 1,435,208 ns | 1,317,833 ns | **44,541 ns** | 29.59x | 32.22x |
| `shade_chain_200k` | 200k unboxed multi-function `: number` call chain | 6,442,042 ns | 3,272,500 ns | **249,667 ns** | 13.11x | 25.80x |
| `dot_f64_250k` | 250k `Float64Array` dot product | 1,122,791 ns | 1,449,917 ns | **119,334 ns** | 12.15x | 9.41x |
| `rgba_gray_250k` | 250k-pixel `Uint8ClampedArray` RGBA -> luma | 2,615,584 ns | 2,154,583 ns | **193,875 ns** | 11.11x | 13.49x |

### Experimental React Native iOS App on iPhone 16 Pro (Release)

BareExpo, the test app of the Expo repository (5,672 modules, 28,589,531 B of JavaScript, React Native 0.89.1), on a physical iPhone 16 Pro. One Release build has all three engines. Median of 11 cold launches for each engine in alternating order, after one warm-up launch. All engines load bytecode and run without AOT code. Ibex is `56b98ec9`:

| Metric | Chamois | Hermes | Ibex |
| :--- | ---: | ---: | ---: |
| Process start to first content | 364,560,000 ns | 364,510,000 ns | 379,050,000 ns |
| Creation of the runtime factory to interactive | **153,630,000 ns** | 157,490,000 ns | 164,560,000 ns |
| Bundle load and top-level code | **11,270,000 ns** | 14,540,000 ns | 15,230,000 ns |
| Memory footprint at first content | **34,883,448 B** | 42,764,080 B | 43,976,544 B |
| Memory footprint 5 s later | **89,671,616 B** | 94,603,248 B | 93,636,616 B |
| Instructions up to first content | **1,884,976,865** | 1,983,600,712 | 2,484,849,502 |
| Bundle as bytecode | 23,561,400 B | 20,026,705 B | **16,316,151 B** |
| Bundle as bytecode, `brotli -q 11` | **5,172,645 B** | 5,846,486 B | 5,663,534 B |
| Stripped engine with its JSI adapter | 7,841,920 B | **2,501,120 B** | 8,089,048 B |

The Chamois library includes the JavaScript compiler and the debugger (1,728,723 B).

Benchmarks in the same app, median of 3 runs:

| Benchmark | Chamois | Hermes | Ibex |
| :--- | ---: | ---: | ---: |
| React: render 200 rows again | **7,507,584 ns** | 7,999,292 ns | 7,695,354 ns |
| 500 `React.createElement` calls | **226,768 ns** | 453,597 ns | 258,347 ns |
| Expo Modules: empty synchronous function | **156 ns** | 173 ns | 180 ns |
| `JSON.parse`, 100 KB | 105,500 ns | 167,356 ns | **66,029 ns** |
| `JSON.stringify`, 100 KB | **25,169 ns** | 194,829 ns | 50,435 ns |
| Sort 5,000 numbers | 229,117 ns | 2,743,117 ns | **165,133 ns** |
| Map and Set, 5,000 changes | **471,100 ns** | 1,128,283 ns | 580,267 ns |
| Allocations of one frame, median | **63,146 ns** | 191,354 ns | 75,750 ns |
| Allocations of one frame, maximum | 1,338,250 ns | 1,047,125 ns | **268,625 ns** |

### Exact `expo/ibex3` Suite (16 Workloads)

Median of 7 calibrated 50 ms samples (5 samples for `j7-u8-16m`), and of 3 such runs, in nanoseconds (`ns`), comparing against Ibex (`b8a31814`), Bun `1.4.5` (JavaScriptCore FTL), Node.js `v26.13.1` (V8 14.6 TurboFan), Static Hermes (`shermes -O`), and Hermes on the same machine under identical interactive QoS. Chamois AOT beats Ibex AOT on **15 of 16** workloads. Chamois's pure interpreter beats Hermes on **12 of 16** and the Ibex interpreter on **7 of 16**:

| Workload | Chamois AOT | Ibex AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Hermes | Chamois Interp | Ibex Interp |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `j1-1shape` | **70,379 ns** | 127,634 ns | 105,150 ns | 88,462 ns | 786,802 ns | 1,440,366 ns | 1,313,721 ns | 661,734 ns |
| `j1-2shape` | **87,510 ns** | 136,276 ns | 113,363 ns | 115,759 ns | 2,152,779 ns | 1,837,211 ns | 1,458,750 ns | 718,605 ns |
| `j1-4shape` | **94,086 ns** | 190,328 ns | 151,036 ns | 171,519 ns | 2,135,133 ns | 1,848,838 ns | 1,506,366 ns | 764,475 ns |
| `j3-json-1m` | **363,863 ns** | 778,477 ns | 620,336 ns | 1,310,715 ns | 1,903,613 ns | 2,081,083 ns | 365,342 ns | 823,612 ns |
| `j4-schema` | **336,843 ns** | 990,550 ns | 648,919 ns | 1,269,369 ns | 2,962,263 ns | 3,690,472 ns | 2,964,065 ns | 2,455,898 ns |
| `j7-u8-16m` | **386,427 ns** | 871,145 ns | 4,023,689 ns | 5,497,542 ns | 224,999,936 ns | 212,999,936 ns | 68,544,500 ns | 10,484,278 ns |
| `m-loop` | 65,406 ns | **13,850 ns** | 225,545 ns | 224,846 ns | 606,987 ns | 2,270,270 ns | 4,102,476 ns | 2,465,948 ns |
| `m-call0` | **7 ns** | 539,332 ns | 218,301 ns | 223,149 ns | 3,195,124 ns | 5,222,215 ns | 4,143,997 ns | 5,519,612 ns |
| `m-call1` | **65,387 ns** | 464,667 ns | 224,439 ns | 225,938 ns | 4,324,324 ns | 5,849,997 ns | 4,725,780 ns | 6,208,819 ns |
| `m-call3` | **65,339 ns** | 464,239 ns | 225,583 ns | 224,927 ns | 4,514,289 ns | 6,150,003 ns | 5,171,557 ns | 7,054,200 ns |
| `m-call-method` | **10 ns** | 540,748 ns | 218,129 ns | 223,236 ns | 5,031,248 ns | 5,950,003 ns | 3,966,661 ns | 5,713,467 ns |
| `m-alloc-obj0` | **779,083 ns** | 2,850,542 ns | 2,653,238 ns | 4,780,258 ns | 3,488,887 ns | 4,705,882 ns | 4,926,780 ns | 5,529,613 ns |
| `m-alloc-obj4` | **1,245,150 ns** | 3,649,211 ns | 2,383,102 ns | 4,774,128 ns | 10,187,504 ns | 14,545,455 ns | 11,718,333 ns | 8,919,938 ns |
| `m-alloc-arr4` | **1,616,017 ns** | 4,735,875 ns | 3,166,627 ns | 5,383,458 ns | 12,000,000 ns | 12,999,995 ns | 15,195,438 ns | 9,041,486 ns |
| `m-alloc-closure` | **762,833 ns** | 4,338,809 ns | 3,537,792 ns | 6,604,440 ns | 4,558,825 ns | 7,600,000 ns | 10,731,050 ns | 8,858,952 ns |
| `m-alloc-concat` | **594,086 ns** | 7,049,558 ns | 2,205,721 ns | 852,071 ns | 12,099,994 ns | 13,699,994 ns | 11,798,933 ns | 12,354,083 ns |

### Realistic Application JS Suite (6 Workloads)

The same measurement method and engines:

| Workload | Description | Chamois AOT | Ibex AOT | Bun (JSC FTL) | Node.js (V8) | Static Hermes (`-O`) | Chamois Interp | Ibex Interp |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `r1-fib30` | Recursive numeric compute (`fib(30)`) | **1,113,000 ns** | 14,769,885 ns | 2,620,901 ns | 3,854,482 ns | 14,083,349 ns | 15,781,864 ns | 13,076,742 ns |
| `r2-u8-frame-sum` | 4 MiB global `Uint8Array` checksum | **34,612 ns** | 172,036 ns | 946,491 ns | 954,059 ns | 56,000,000 ns | 21,388,111 ns | 2,571,971 ns |
| `r3-json-api-feed` | 2,048-row JSON parse + filter + stringify | **137,408 ns** | 217,209 ns | 206,344 ns | 510,009 ns | 484,177 ns | 147,453 ns | 222,859 ns |
| `r4-particle-energy` | 8k polymorphic 3D particle energy pass | **105,036 ns** | 176,259 ns | 162,671 ns | 153,893 ns | 2,476,926 ns | 1,550,418 ns | 827,499 ns |
| `r5-config-validator` | 5k nested DTO schema validations | **238,598 ns** | 702,462 ns | 502,218 ns | 985,206 ns | 2,138,891 ns | 1,972,640 ns | 1,666,043 ns |
| `r6-bitwise-hash` | 1M FNV-like integer mixing loop | 442,205 ns | 3,377,729 ns | **441,100 ns** | 441,994 ns | 3,291,664 ns | 8,826,257 ns | 6,733,406 ns |

### Swift <-> JS Zero-Copy Seam Suite (`Tests/ChamoisBenchmarks`)

| Scenario | Median | Min |
| :--- | ---: | ---: |
| `host-fn: noop` (JS -> Swift raw native call) | 10 ns | 10 ns |
| `host-fn: add two Ints` (JS -> Swift typed thunk) | 16 ns | 16 ns |
| `host-fn: concat two strings` (JS -> Swift typed thunk) | 47 ns | 46 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR read` (2 Swift properties) | 10 ns | 10 ns |
| `JSClass: CH_PIC_FAST_ACCESSOR write` (1 Swift property) | 6 ns | 6 ns |
| `JSRecord: 1,000-row Swift -> JS zero-copy + AOT sum` | 30,388 ns | 29,457 ns |
| `DetachedBufferScope: 1 MiB zero-copy Swift -> JS AOT sum` | 8,472 ns | 8,429 ns |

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
