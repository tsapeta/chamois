# chamois

Embeddable JavaScript & TypeScript engine built for Swift 6 (macOS, iOS, Linux, Windows), sandboxed execution, and tiny standalone native binaries. Designed to run without a JIT; an opt-in ARM64 JIT (`--jit`) is available on macOS and Linux.

- **#1 on unmodified V8-v7 among embeddable JIT-less JS engines & 10/10 wins against Static Hermes on Meta's Hermes Showcase:** 41,933 in C11 AOT with the JIT off and 15,339 in the pure bytecode interpreter on Apple M5 Pro (or 48,294 with opt-in `--jit` on macOS/Linux ARM64), with zero JIT entitlements by default; averages 2.21x faster than Hermes (faster in 14/15), 2.00x faster than JSC `--useJIT=false` (15/15), 1.77x faster than V8 `--jitless` (15/15), and 1.12x faster than Ibex (9/15) across 15 real-world React/app workloads in the pure interpreter.
- **Microsecond VM fork & rollback (Swift API):** Checkpoint, fork (`24,417 ns`, ~41,000 isolated sandboxes/sec), and roll back (`5,875 ns`) a warmed ~1 MiB VM with deterministic fuel and memory caps.
- **Direct TypeScript, JSX/TSX & `node_modules` resolution:** Run `.ts`, `.jsx`, and `.tsx` files directly (classic and React 17+ automatic JSX runtimes, `@jsx` / `@jsxImportSource` pragmas) with full `node_modules` (`package.json` `exports`/`imports`, scoped packages, symlinks) and CommonJS interop, compile hot functions to native C11 with `--aot` (`.dylib`/`.so`/`.dll`), or emit App Store-ready static `.a` archives with `chamois compile-aot --target ios-arm64 --pgo app.cpuprofile --aot-size`.
- **Standalone native executables:** Bundle JS/TS/TSX scripts, multi-file ES/CJS module graphs, and `node_modules` dependencies into self-contained executables (`chamois build app.tsx -o myapp [--aot --pgo app.cpuprofile --aot-size]`) on macOS (Mach-O, ~5.5 MiB), Linux (ELF), and Windows (PE).
- **Zero-copy `.chbc` v3 bytecode:** Precompile JS/TS bundles with `chamois compile` (or `chamoisc`) and execute them via `mmap`.
- **Web/WinterCG globals & zero-bloat `Intl`:** Built-in `fetch`, `URL`, `TextEncoder`/`TextDecoder`, `crypto.subtle`, `structuredClone`, timers, plus full ECMA-402 `Intl` with zero bundled ICU tables.
- **CPU Profiler + Chrome DevTools (CDP):** Export V8 `.cpuprofile` flamegraphs and PGO AOT recommendations (`--profile`, `--profile-out`), or attach Chrome DevTools via `--inspect` / `--inspect-brk`.
- **Interactive REPL:** Live JS/TS syntax highlighting, instant `/` command palette, Tab popup + ghost autosuggestions, `Ctrl+R` history search, checkpoint-isolated live previews, time-travel `/undo` & `/snap`, `/bench` (Interp vs JIT vs AOT), `/bc`, `/c`, `/fuel`, `/heap-limit` (with automatic OOM rollback), `require()`, and top-level static `import` & `await`.
- **99.97% Test262 conformance:** 43,092 / 43,103 tests passing across 91 `built-ins/*` and `language/*` suites (88 at 100.0%), plus 941 / 1,221 across 16 `intl402/*` suites.

> Prebuilt npm binaries target **Apple Silicon macOS (`darwin-arm64`, macOS 14+)**, **Linux (`linux-x64` and `linux-arm64`, glibc 2.34+)**, and **Windows (`win32-x64` and `win32-arm64`)**. Archives are also published on [GitHub Releases](https://github.com/tsapeta/chamois/releases), or build from source with Swift 6. Using `--aot` or `compile-aot` requires Clang.

## Quick Start

```bash
# Start the interactive REPL
npx chamois

# Evaluate inline TypeScript
npx chamois -p "const xs: number[] = [1, 2, 3]; xs.reduce((a, b) => a + b, 0)" --ts

# Run a TypeScript or TSX file (interpreter, C11 AOT, or opt-in ARM64 JIT)
npx chamois run app.tsx
npx chamois run --aot app.ts
npx chamois run --jit app.ts

# Compile a script or multi-file ES module graph into a ~5.5 MiB standalone executable
npx chamois build app.ts -o ./myapp
npx chamois build app.ts -o ./myapp --aot

# Precompile JS/TS to .chbc v3 bytecode and run it
npx chamois compile app.ts -o app.chbc
npx chamois app.chbc

# Profile hot functions (V8 .cpuprofile) or debug in Chrome DevTools (CDP)
npx chamois --profile --profile-out app.cpuprofile app.ts
npx chamois --inspect-brk=127.0.0.1:9229 app.ts

# Build a PGO static C11 AOT archive for iOS/macOS apps (zero dlopen)
npx chamois compile-aot app.ts -o libapp_aot.a --target ios-arm64 --pgo app.cpuprofile --aot-size --emit-chbc

# Inspect generated C11 AOT source
npx chamois emit-c app.ts
```

Or install globally:

```bash
npm install -g chamois
chamois --version
```

## Programmatic Node API

```js
const { binPath, includePath, compile, build, exec } = require("chamois");

console.log(binPath());     // path to native chamois binary
console.log(includePath()); // path to bundled DispatchABI.h directory

compile("bundle.js", "bundle.chbc", { moduleName: "bundle.js" });
build("app.ts", "./myapp", { aot: true });
const out = exec(["-p", "2 + 2"]);
```

## Full Documentation

For benchmarks, Swift Package Manager usage, zero-copy Swift 6 interop (`JSRecord`, `JSClass`, `DetachedBufferScope`), React Native / Expo JSI integration, and showcase apps, see the [Chamois repository](https://github.com/tsapeta/chamois).

## License

MIT
