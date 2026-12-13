# chamois

Zero-JIT, Swift-native JavaScript & TypeScript engine with ahead-of-time bytecode, selective GNU C11 native compilation, and zero-copy Swift 6 interop.

- **Direct TypeScript + type-guided C11 AOT:** Run `.ts` files directly or compile hot functions to native C11 with `--aot` (zero JIT).
- **Zero-copy `.chbc` v2 bytecode:** Precompile JS/TS bundles with `chamois compile` (or `chamoisc`) and execute them via `mmap`.
- **Interactive REPL:** Line editing, Tab completion, pretty inspection, top-level `await`, and `.aot` / `.c` commands.
- **99.4% Test262 conformance:** 42,843 / 43,103 tests passing across 91 `built-ins/*` and `language/*` suites (85 at 100.0%).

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

# Precompile JS/TS to .chbc v2 bytecode and run it
npx chamois compile app.ts -o app.chbc
npx chamois app.chbc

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
const { binPath, includePath, compile, exec } = require("chamois");

console.log(binPath());     // path to native chamois binary
console.log(includePath()); // path to bundled DispatchABI.h directory

compile("bundle.js", "bundle.chbc", { moduleName: "bundle.js" });
const out = exec(["-p", "2 + 2"]);
```

## Full Documentation

For benchmarks, Swift Package Manager usage, zero-copy Swift 6 interop (`JSRecord`, `JSClass`, `DetachedBufferScope`), React Native / Expo JSI integration, and showcase apps, see the [Chamois repository](https://github.com/tsapeta/chamois).

## License

MIT
