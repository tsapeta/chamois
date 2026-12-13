# ChamoisUI (Prototype)

A prototype **TSX + React-style hooks -> Native SwiftUI** framework powered by **Chamois**.

- **Zero Yoga, zero UIKit bridge, zero JSON**: TypeScript components reconcile directly onto Swift `@Observable SwiftUINode` objects via `JSVM.registerClass` and `@convention(c)` `fastProperty` (`CH_PIC_FAST_ACCESSOR`, ~9 ns reads / 4 ns writes).
- **Zero `AnyView` SwiftUI renderer**: concrete SwiftUI views (`VStack`, `HStack`, `ZStack`, `Text`, `Button`, `TextField`, `Slider`, `Toggle`, `Picker`, `List`, `ScrollView`, `ProgressView`, SF Symbol `Image`, `Sheet`) with fine-grained `@Observable` leaf invalidation and native `withAnimation(...)` spring transitions.
- **Built-in TSX transpiler + hooks runtime**: supports `useState`, `useEffect`, `useMemo`, `useCallback`, `useRef`, `memo`, `withAnimation`, keyed list reconciliation, and deterministic `HostRoot` disposal on unmount.

## Run Interactive Playground

```bash
cd examples/ChamoisUI
swift run -c release
```

## Run Headless Self-Tests & 200-Node Benchmark

```bash
cd examples/ChamoisUI
swift run -c release ChamoisUI --test
```
