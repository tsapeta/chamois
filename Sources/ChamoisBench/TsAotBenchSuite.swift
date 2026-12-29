import Chamois
import Foundation

private struct TsBenchCase {
    let id: String
    let jsSource: String
    let tsSource: String
    let entryCall: String
}

private func fmtNs(_ ns: UInt64) -> String {
    let s = String(ns)
    var out = ""
    for (i, ch) in s.reversed().enumerated() {
        if i > 0 && i % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return String(out.reversed()) + " ns"
}

private func medianNs(runs: Int = 7, _ body: () throws -> Void) rethrows -> UInt64 {
    // Some bodies need less than 0.1 ms, so the samples must not start before the CPU reaches its full clock rate.
    let start = ChamoisPlatform.monotonicNanoseconds()
    repeat { try body() } while ChamoisPlatform.monotonicNanoseconds() &- start < 100_000_000
    var samples: [UInt64] = []
    samples.reserveCapacity(runs)
    for _ in 0..<runs {
        let t0 = ChamoisPlatform.monotonicNanoseconds()
        try body()
        samples.append(ChamoisPlatform.monotonicNanoseconds() &- t0)
    }
    samples.sort()
    return samples[samples.count / 2]
}

func runTsAotBenchSuite() throws {
    let dumpFilter: String? = {
        if let i = CommandLine.arguments.firstIndex(of: "--dump"), i + 1 < CommandLine.arguments.count {
            return CommandLine.arguments[i + 1]
        }
        return nil
    }()

    let cases: [TsBenchCase] = [
        TsBenchCase(
            id: "saxpy_f64_250k",
            jsSource: """
                const N = 250000;
                const x = new Float64Array(N);
                const y = new Float64Array(N);
                const out = new Float64Array(N);
                for (let i = 0; i < N; i++) { x[i] = (i & 255) * 0.25; y[i] = (i & 127) * 0.5; }
                function saxpy(dst, aArr, bArr, alpha) {
                    const n = dst.length;
                    for (let i = 0; i < n; i++) {
                        dst[i] = alpha * aArr[i] + bArr[i];
                    }
                }
                function run() { saxpy(out, x, y, 2.5); return out[N - 1]; }
                """,
            tsSource: """
                const N: number = 250000;
                const x = new Float64Array(N);
                const y = new Float64Array(N);
                const out = new Float64Array(N);
                for (let i = 0; i < N; i++) { x[i] = (i & 255) * 0.25; y[i] = (i & 127) * 0.5; }
                function saxpy(dst: Float64Array, aArr: Float64Array, bArr: Float64Array, alpha: number): void {
                    const n = dst.length;
                    for (let i = 0; i < n; i++) {
                        dst[i] = alpha * aArr[i] + bArr[i];
                    }
                }
                function run(): number { saxpy(out, x, y, 2.5); return out[N - 1]; }
                """,
            entryCall: "run"
        ),
        TsBenchCase(
            id: "dot_f64_250k",
            jsSource: """
                const N = 250000;
                const a = new Float64Array(N);
                const b = new Float64Array(N);
                for (let i = 0; i < N; i++) { a[i] = (i & 63) * 0.125; b[i] = ((i * 3) & 63) * 0.25; }
                function dot(x, y) {
                    let s = 0;
                    for (let i = 0; i < x.length; i++) {
                        s += x[i] * y[i];
                    }
                    return s;
                }
                function run() { return dot(a, b); }
                """,
            tsSource: """
                const N: number = 250000;
                const a = new Float64Array(N);
                const b = new Float64Array(N);
                for (let i = 0; i < N; i++) { a[i] = (i & 63) * 0.125; b[i] = ((i * 3) & 63) * 0.25; }
                function dot(x: Float64Array, y: Float64Array): number {
                    let s = 0;
                    for (let i = 0; i < x.length; i++) {
                        s += x[i] * y[i];
                    }
                    return s;
                }
                function run(): number { return dot(a, b); }
                """,
            entryCall: "run"
        ),
        TsBenchCase(
            id: "blur3_f32_250k",
            jsSource: """
                const N = 250000;
                const src = new Float32Array(N);
                const dst = new Float32Array(N);
                for (let i = 0; i < N; i++) { src[i] = (i & 255) * 0.5; }
                function blur3(out, inp) {
                    const n = inp.length - 1;
                    for (let i = 1; i < n; i++) {
                        out[i] = 0.25 * inp[i - 1] + 0.5 * inp[i] + 0.25 * inp[i + 1];
                    }
                }
                function run() { blur3(dst, src); return dst[N - 2]; }
                """,
            tsSource: """
                const N: number = 250000;
                const src = new Float32Array(N);
                const dst = new Float32Array(N);
                for (let i = 0; i < N; i++) { src[i] = (i & 255) * 0.5; }
                function blur3(out: Float32Array, inp: Float32Array): void {
                    const n = inp.length - 1;
                    for (let i = 1; i < n; i++) {
                        out[i] = 0.25 * inp[i - 1] + 0.5 * inp[i] + 0.25 * inp[i + 1];
                    }
                }
                function run(): number { blur3(dst, src); return dst[N - 2]; }
                """,
            entryCall: "run"
        ),
        TsBenchCase(
            id: "rgba_gray_250k",
            jsSource: """
                const PIX = 250000;
                const rgba = new Uint8Array(PIX * 4);
                const gray = new Uint8ClampedArray(PIX);
                for (let i = 0; i < rgba.length; i++) { rgba[i] = (i * 37) & 255; }
                function toGray(src, dst, pixels) {
                    for (let i = 0; i < pixels; i++) {
                        const b = i * 4;
                        dst[i] = 0.299 * src[b] + 0.587 * src[b + 1] + 0.114 * src[b + 2];
                    }
                }
                function run() { toGray(rgba, gray, PIX); return gray[PIX - 1]; }
                """,
            tsSource: """
                const PIX: number = 250000;
                const rgba = new Uint8Array(PIX * 4);
                const gray = new Uint8ClampedArray(PIX);
                for (let i = 0; i < rgba.length; i++) { rgba[i] = (i * 37) & 255; }
                function toGray(src: Uint8Array, dst: Uint8ClampedArray, pixels: number): void {
                    for (let i = 0; i < pixels; i++) {
                        const b = i * 4;
                        dst[i] = 0.299 * src[b] + 0.587 * src[b + 1] + 0.114 * src[b + 2];
                    }
                }
                function run(): number { toGray(rgba, gray, PIX); return gray[PIX - 1]; }
                """,
            entryCall: "run"
        ),
        TsBenchCase(
            id: "xormix_i32_250k",
            jsSource: """
                const N = 250000;
                const a = new Int32Array(N);
                const b = new Int32Array(N);
                const out = new Int32Array(N);
                for (let i = 0; i < N; i++) { a[i] = i * 17; b[i] = i * 31 + 7; }
                function xorMix(dst, x, y, mask) {
                    for (let i = 0; i < dst.length; i++) {
                        dst[i] = (x[i] ^ y[i]) & mask;
                    }
                }
                function run() { xorMix(out, a, b, 0x0fffffff); return out[N - 1]; }
                """,
            tsSource: """
                const N: number = 250000;
                const a = new Int32Array(N);
                const b = new Int32Array(N);
                const out = new Int32Array(N);
                for (let i = 0; i < N; i++) { a[i] = i * 17; b[i] = i * 31 + 7; }
                function xorMix(dst: Int32Array, x: Int32Array, y: Int32Array, mask: number): void {
                    for (let i = 0; i < dst.length; i++) {
                        dst[i] = (x[i] ^ y[i]) & mask;
                    }
                }
                function run(): number { xorMix(out, a, b, 0x0fffffff); return out[N - 1]; }
                """,
            entryCall: "run"
        ),
        TsBenchCase(
            id: "shade_chain_200k",
            jsSource: """
                function dot3(ax, ay, az, bx, by, bz) {
                    return ax * bx + ay * by + az * bz;
                }
                function clamp(v, lo, hi) {
                    return v < lo ? lo : (v > hi ? hi : v);
                }
                function shade(nx, ny, nz, lx, ly, lz) {
                    const len = Math.sqrt(nx * nx + ny * ny + nz * nz);
                    const d = dot3(nx / len, ny / len, nz / len, lx, ly, lz);
                    return clamp(d, 0, 1);
                }
                function run() {
                    let acc = 0;
                    for (let i = 0; i < 200000; i++) {
                        acc += shade(i + 1, 2.5, 3.5, 0.577, 0.577, 0.577);
                    }
                    return acc;
                }
                """,
            tsSource: """
                function dot3(ax: number, ay: number, az: number, bx: number, by: number, bz: number): number {
                    return ax * bx + ay * by + az * bz;
                }
                function clamp(v: number, lo: number, hi: number): number {
                    return v < lo ? lo : (v > hi ? hi : v);
                }
                function shade(nx: number, ny: number, nz: number, lx: number, ly: number, lz: number): number {
                    const len = Math.sqrt(nx * nx + ny * ny + nz * nz);
                    const d = dot3(nx / len, ny / len, nz / len, lx, ly, lz);
                    return clamp(d, 0, 1);
                }
                function run(): number {
                    let acc = 0;
                    for (let i = 0; i < 200000; i++) {
                        acc += shade(i + 1, 2.5, 3.5, 0.577, 0.577, 0.577);
                    }
                    return acc;
                }
                """,
            entryCall: "run"
        ),
    ]

    if let dumpId = dumpFilter {
        guard let c = cases.first(where: { $0.id == dumpId }) else {
            writeBenchStderr("Unknown --ts-aot workload: \(dumpId)\n")
            ChamoisPlatform.exitProcess(1)
        }
        let bc = try JSCompiler.compile(c.tsSource, moduleName: "\(c.id).ts", language: .typeScript)
        print(try AOTEmitter.emitCModule(bc, options: AOTEmitOptions(symbolPrefix: "ts_\(c.id)")))
        return
    }

    print("Chamois Level 2 TypeScript AOT Benchmarks (median of 7 runs, all timings in ns)")
    print("| Workload         |        Interpreter |     Untyped JS AOT |    Typed TS L2 AOT | TS vs JS AOT | TS vs Interp |")
    print("| :--------------- | -----------------: | -----------------: | -----------------: | -----------: | -----------: |")

    for c in cases {
        let jsBc = try JSCompiler.compile(c.jsSource, moduleName: "\(c.id).js", language: .javaScript)
        let tsBc = try JSCompiler.compile(c.tsSource, moduleName: "\(c.id).ts", language: .typeScript)

        // 1. Interpreter
        let ivm = JSVM()
        let iLoaded = try ivm.loadModule(jsBc)
        try ivm.run(iLoaded)
        let iFn = ivm.pinRoot(ivm.getGlobal(c.entryCall))
        var iRes = JSValue.undefined
        let interpNs = try medianNs {
            iRes = try ivm.call(ivm.getRoot(iFn))
        }
        ivm.unpinRoot(iFn)

        // 2. Untyped JS AOT
        let jvm = JSVM()
        let jLoaded = try jvm.loadModule(jsBc)
        let jLib = try ClangAOTDriver.compileAndLoad(jsBc, options: AOTEmitOptions(symbolPrefix: "js_\(c.id)"))
        try jvm.registerAOTModule(jLib.modulePointer, for: jLoaded)
        try jvm.run(jLoaded)
        let jFn = jvm.pinRoot(jvm.getGlobal(c.entryCall))
        var jRes = JSValue.undefined
        let jsAotNs = try medianNs {
            jRes = try jvm.call(jvm.getRoot(jFn))
        }
        jvm.unpinRoot(jFn)
        withExtendedLifetime(jLib) {}

        // 3. Typed TS Level 2 AOT
        let tvm = JSVM()
        let tLoaded = try tvm.loadModule(tsBc)
        let tLib = try ClangAOTDriver.compileAndLoad(tsBc, options: AOTEmitOptions(symbolPrefix: "ts_\(c.id)"))
        try tvm.registerAOTModule(tLib.modulePointer, for: tLoaded)
        try tvm.run(tLoaded)
        let tFn = tvm.pinRoot(tvm.getGlobal(c.entryCall))
        var tRes = JSValue.undefined
        let tsAotNs = try medianNs {
            tRes = try tvm.call(tvm.getRoot(tFn))
        }
        tvm.unpinRoot(tFn)
        withExtendedLifetime(tLib) {}

        precondition(iRes == jRes && iRes == tRes,
                     "Result mismatch on \(c.id): interp=\(iRes.asNumber ?? .nan) jsAot=\(jRes.asNumber ?? .nan) tsAot=\(tRes.asNumber ?? .nan)")

        let vsJs = Double(jsAotNs) / Double(max(tsAotNs, 1))
        let vsInterp = Double(interpNs) / Double(max(tsAotNs, 1))
        print("| \(padRight(c.id, 16)) | \(padLeft(fmtNs(interpNs), 18)) | \(padLeft(fmtNs(jsAotNs), 18)) | \(padLeft(fmtNs(tsAotNs), 18)) | \(String(format: "%11.2fx", vsJs)) | \(String(format: "%11.2fx", vsInterp)) |")
    }
}
