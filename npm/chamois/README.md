# chamois

Zero-JIT, Swift-native JavaScript & TypeScript engine with ahead-of-time bytecode, selective GNU C11 native compilation, and zero-copy Swift 6 interop.

- **Direct TypeScript + type-guided C11 AOT:** Run `.ts` files directly or compile hot functions to native C11 with `--aot` (zero JIT).
- **Standalone native executables (~5.5 MiB):** Bundle JS/TS scripts or multi-file ES module graphs into self-contained arm64 macOS executables with `chamois build app.ts -o myapp [--aot]`.
- **Zero-copy `.chbc` v2 bytecode:** Precompile JS/TS bundles with `chamois compile` (or `chamoisc`) and execute them via `mmap`.
- **Zero-bloat `Intl`:** Full ECMA-402 `Intl` (`Locale`, `NumberFormat`, `DateTimeFormat`, `Collator`, `PluralRules`, `Segmenter`, `ListFormat`, `RelativeTimeFormat`, `DisplayNames`) backed by Apple `Foundation` with zero bundled ICU tables.
- **CPU Profiler + Chrome DevTools (CDP):** Export V8 `.cpuprofile` flamegraphs and PGO AOT recommendations (`--profile`, `--profile-out`), or attach Chrome DevTools via `--inspect` / `--inspect-brk`.
- **Interactive REPL:** Line editing, Tab completion, pretty inspection, top-level `await`, and `.aot` / `.c` commands.
- **99.4% Test262 conformance:** 42,843 / 43,103 tests passing across 91 `built-ins/*` and `language/*` suites (85 at 100.0%), plus 941 / 1,221 across 16 `intl402/*` suites.

> Prebuilt npm binaries currently target **Apple Silicon macOS (`darwin-arm64`, macOS 14+)**. Using `--aot` requires Clang (`/usr/bin/clang`, provided by Xcode Command Line Tools).

## Quick Start

```bash
# Start the interactive REPL
npx chamois

# Evaluate inline TypeScript
npx chamois -p "const xs: number[] = [1, 2, 3]; xs.reduce((a, b) => a + b, 0)" --ts

# Run a TypeScript file in the bytecode interpreter or with C11 native AOT
npx chamois run app.ts
npx chamois run --aot app.ts

# Compile a script or multi-file ES module graph into a ~5.5 MiB standalone executable
npx chamois build app.ts -o ./myapp
npx chamois build app.ts -o ./myapp --aot

# Precompile JS/TS to .chbc v2 bytecode and run it
npx chamois compile app.ts -o app.chbc
npx chamois app.chbc

# Profile hot functions (V8 .cpuprofile) or debug in Chrome DevTools (CDP)
npx chamois --profile --profile-out app.cpuprofile app.ts
npx chamois --inspect-brk=127.0.0.1:9229 app.ts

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
