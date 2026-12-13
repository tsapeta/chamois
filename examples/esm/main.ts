// Multi-file local TypeScript ES module example (auto-detected by `chamois`).
// Run with:
//   swift run -c release chamois examples/esm/main.ts
//   swift run -c release chamois examples/esm/main.ts --aot

import type { Vec2 } from "./math";
import { scale, length } from "./math";

const start: Vec2 = { x: 3, y: 4 };
const doubled = scale(start, 2);

console.log("start:", JSON.stringify(start), "length:", length(start));
console.log("doubled:", JSON.stringify(doubled), "length:", length(doubled));

const dynamicMod = await import("./math.ts");
console.log("dynamic import check:", dynamicMod.length({ x: 5, y: 12 }));
