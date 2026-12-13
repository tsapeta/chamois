// TypeScript Level 2 type-guided C11 AOT demo.
// Compare interpreter vs native AOT:
//   swift run -c release chamois examples/typed_aot.ts
//   swift run -c release chamois examples/typed_aot.ts --aot
// Or inspect the generated GNU C11:
//   swift run -c release chamois emit-c examples/typed_aot.ts

function saxpy(y: Float64Array, x: Float64Array, a: number): void {
    for (let i = 0; i < y.length; i++) {
        y[i] = a * x[i] + y[i];
    }
}

function dot(a: Float64Array, b: Float64Array): number {
    let acc = 0;
    for (let i = 0; i < a.length; i++) {
        acc += a[i] * b[i];
    }
    return acc;
}

const N = 250_000;
const x = new Float64Array(N);
const y = new Float64Array(N);
for (let i = 0; i < N; i++) {
    x[i] = (i % 97) * 0.125;
    y[i] = (i % 53) * 0.25;
}

// Warm up once, then measure 20 iterations.
saxpy(y, x, 1.5);
const t0 = performance.now();
for (let r = 0; r < 20; r++) {
    saxpy(y, x, 0.5);
}
const checksum = dot(x, y);
const elapsedMs = performance.now() - t0;

console.log("20x 250k Float64Array SAXPY + dot:", elapsedMs.toFixed(2), "ms (checksum:", checksum.toFixed(2) + ")");
