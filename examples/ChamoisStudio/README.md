# Chamois Studio

A live macOS SwiftUI showcase for **Chamois** demonstrating:

- **Zero-copy Swift <-> TypeScript buffers**: edits 512x512 (1 MiB) Swift RGBA `[UInt8]` buffers directly from TypeScript via `DetachedBufferScope.borrowUint8Array`.
- **1-click Interpreter <-> Level 2 C11 AOT toggle**: compiles typed TypeScript pixel kernels to native GNU C11 (`TypedArrayLoopOpt`) asynchronously in ~450 ms, turning choppy interpreted frames into locked 120 fps native execution with bit-for-bit identical output.
- **Zero-JSON Swift `JSClass` bindings**: SwiftUI sliders mutate a native Swift `SceneParams` instance read directly by JS via `@convention(c)` `fastProperty` (`CH_PIC_FAST_ACCESSOR`).
- **Deterministic CPU fuel sandboxing**: the `Fuel Sandbox` preset runs an intentional infinite loop (`while (true) {}`) and aborts cleanly via `VMError.outOfFuel` without freezing the host app.
- **Emitted C11 inspector**: click **View C11** in the toolbar to inspect the generated GNU C11 code and hoisted SIMD loops live.

## Run

```bash
cd examples/ChamoisStudio
swift run -c release
```

## Headless Benchmark

Verify Level 2 SIMD kernel specialization, bit-exact Interpreter vs C11 AOT parity, frame timings, and fuel-sandbox abort from the terminal:

```bash
cd examples/ChamoisStudio
swift run -c release ChamoisStudio --benchmark
```
