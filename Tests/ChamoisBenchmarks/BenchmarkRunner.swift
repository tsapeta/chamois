import Chamois
import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#endif

/// Benchmarks are opt-in so regular `swift test` runs skip them.
/// Run in Release mode for meaningful numbers:
///   `CHAMOIS_BENCHMARK=1 swift test -c release --filter ChamoisBenchmarks`
let benchmarksEnabled = ProcessInfo.processInfo.environment["CHAMOIS_BENCHMARK"] == "1"

/// Umbrella Swift Testing suite modeled on Expo's `expo-modules-test-core` / `expo-modules-jsi`
/// benchmark setup. Serialized so concurrent test tasks do not contend on CPU caches or P-cores.
@Suite(.enabled(if: benchmarksEnabled), .serialized)
struct ChamoisBenchmarks {}

/// Runs one benchmark case on a dedicated `USER_INTERACTIVE` QoS pthread (with an 8 MiB stack)
/// so Apple Silicon always schedules the measured thread on a performance core rather than an
/// efficiency core from the Swift concurrency cooperative pool.
func benchmarkCase(_ body: @Sendable @escaping () throws -> Void) async throws {
    #if canImport(Darwin)
    final class Box: @unchecked Sendable {
        let body: () throws -> Void
        var error: Error?
        init(_ body: @escaping () throws -> Void) { self.body = body }
    }
    let box = Box(body)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        var attr = pthread_attr_t()
        pthread_attr_init(&attr)
        pthread_attr_setstacksize(&attr, 8 * 1024 * 1024)
        pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0)
        var tid: pthread_t?
        let ptr = Unmanaged.passRetained(box).toOpaque()
        let rc = pthread_create(&tid, &attr, { raw in
            let b = Unmanaged<Box>.fromOpaque(raw).takeRetainedValue()
            do {
                try b.body()
            } catch {
                b.error = error
            }
            return nil
        }, ptr)
        pthread_attr_destroy(&attr)
        if rc != 0 {
            _ = Unmanaged<Box>.fromOpaque(ptr).takeRetainedValue()
            cont.resume(throwing: POSIXError(.init(rawValue: rc) ?? .EAGAIN))
            return
        }
        if let tid {
            pthread_join(tid, nil)
        }
        if let err = box.error {
            cont.resume(throwing: err)
        } else {
            cont.resume()
        }
    }
    #else
    try await Task(priority: .high) {
        try body()
    }.value
    #endif
}

/// Runs `body` repeatedly, calibrating the iteration count so each sample spans roughly 50 ms,
/// collecting garbage between samples when `vm` is provided, and printing median and min in `ns/op`.
@discardableResult
func benchmark(
    _ name: String,
    vm: JSVM? = nil,
    samples sampleCount: Int = 7,
    _ body: (_ iterations: Int) throws -> Void
) rethrows -> (medianNs: UInt64, minNs: UInt64, iterations: Int) {
    let clock = ContinuousClock()
    var iterations = try calibrateIterations(clock: clock, body)
    // Warmup run also rescales iterations now that caches and PICs are hot.
    let warmupElapsed = try clock.measure {
        try body(iterations)
    }
    iterations = rescaleIterations(iterations, elapsed: warmupElapsed)

    var nsPerOp = [Double]()
    nsPerOp.reserveCapacity(sampleCount)
    for _ in 0..<sampleCount {
        if let vm {
            try? vm.collectMajorGC()
        }
        let elapsed = try clock.measure {
            try body(iterations)
        }
        nsPerOp.append(Double(elapsed.nanoseconds) / Double(iterations))
    }
    nsPerOp.sort()
    let median = UInt64(nsPerOp[nsPerOp.count / 2].rounded())
    let minimum = UInt64(nsPerOp[0].rounded())
    print(
        "[benchmark] \(name): median \(formatNs(median))/op, min \(formatNs(minimum))/op"
            + " (\(iterations) iterations, \(sampleCount) samples)"
    )
    return (median, minimum, iterations)
}

/// Runs a JS workload in both Interpreter and C11 AOT modes, verifying exact output parity.
func benchmarkJSWorkload(
    name: String,
    source: String,
    entry: String = "benchMain",
    expected: Double,
    nurseryBytes: Int = 4 * 1024 * 1024,
    oldSemiSpaceBytes: Int = 32 * 1024 * 1024,
    samples: Int = 7
) throws {
    let bc = try JSCompiler.compile(source, moduleName: name)
    let sym = "sb_" + name.replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: "/", with: "_")

    // 1. Interpreter
    let ivm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: oldSemiSpaceBytes)
    let iloaded = try ivm.loadModule(bc)
    try ivm.run(iloaded)
    let ifn = ivm.pinRoot(ivm.getGlobal(entry))
    var ires = JSValue.undefined
    try benchmark("\(name) [Interp]", vm: ivm, samples: samples) { iterations in
        for _ in 0..<iterations {
            ires = try ivm.call(ivm.getRoot(ifn))
        }
    }
    ivm.unpinRoot(ifn)
    #expect(ires.asNumber == expected)

    // 2. Native C11 AOT
    let avm = JSVM(nurseryBytes: nurseryBytes, oldSemiSpaceBytes: oldSemiSpaceBytes)
    let aloaded = try avm.loadModule(bc)
    let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: sym))
    try avm.registerAOTModule(lib.modulePointer, for: aloaded)
    try avm.run(aloaded)
    let afn = avm.pinRoot(avm.getGlobal(entry))
    var ares = JSValue.undefined
    try benchmark("\(name) [C11 AOT]", vm: avm, samples: samples) { iterations in
        for _ in 0..<iterations {
            ares = try avm.call(avm.getRoot(afn))
        }
    }
    avm.unpinRoot(afn)
    withExtendedLifetime(lib) {}
    #expect(ares.asNumber == expected)
}

private let targetSampleNanoseconds = 50_000_000.0

private func calibrateIterations(
    clock: ContinuousClock,
    _ body: (_ iterations: Int) throws -> Void
) rethrows -> Int {
    var iterations = 1
    while true {
        let elapsed = try clock.measure {
            try body(iterations)
        }
        if elapsed >= .milliseconds(5) || iterations >= 100_000_000 {
            return rescaleIterations(iterations, elapsed: elapsed)
        }
        iterations *= 10
    }
}

private func rescaleIterations(_ iterations: Int, elapsed: Duration) -> Int {
    let nanoseconds = max(elapsed.nanoseconds, 1)
    let rescaled = Int(Double(iterations) * targetSampleNanoseconds / Double(nanoseconds))
    return min(max(rescaled, 1), 100_000_000)
}

func formatNs(_ ns: UInt64) -> String {
    let s = String(ns)
    var out = ""
    for (i, ch) in s.reversed().enumerated() {
        if i > 0 && i % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return String(out.reversed()) + " ns"
}

extension Duration {
    fileprivate var nanoseconds: Int64 {
        components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
    }
}
