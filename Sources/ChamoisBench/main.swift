import Chamois
import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct BenchRow: JSRecord {
    let id: Int32
    let x: Double
    let y: Double
    let label: String

    static var jsRecordFieldNames: [String] { ["id", "x", "y", "label"] }

    borrowing func writeJSRecordSlots(to slots: UnsafeMutablePointer<UInt32>, containerOff: UInt32, in vm: JSVM) throws {
        try vm.writeInlineSlot(.int(id), to: slots, index: 0, containerOff: containerOff)
        try vm.writeInlineSlot(.number(x), to: slots, index: 1, containerOff: containerOff)
        try vm.writeInlineSlot(.number(y), to: slots, index: 2, containerOff: containerOff)
        try vm.writeInlineBorrowedString(label, to: slots, index: 3, containerOff: containerOff)
    }

    init(id: Int32, x: Double, y: Double, label: String) {
        self.id = id
        self.x = x
        self.y = y
        self.label = label
    }

    init(readingJSRecordSlots slots: UnsafePointer<UInt32>, in vm: JSVM) throws {
        let v0 = vm.heap.unpackSmallValue(SmallValue(raw: slots[0]))
        let v1 = vm.heap.unpackSmallValue(SmallValue(raw: slots[1]))
        let v2 = vm.heap.unpackSmallValue(SmallValue(raw: slots[2]))
        let v3 = vm.heap.unpackSmallValue(SmallValue(raw: slots[3]))
        self.id = Int32(v0.asNumber ?? 0)
        self.x = v1.asNumber ?? 0
        self.y = v2.asNumber ?? 0
        self.label = vm.readString(v3) ?? ""
    }

    init(readingJSObjectFallback obj: JSValue, fieldAtoms: [UInt32], in vm: JSVM) throws {
        self.id = Int32(vm.getProperty(obj, atomId: fieldAtoms[0]).asNumber ?? 0)
        self.x = vm.getProperty(obj, atomId: fieldAtoms[1]).asNumber ?? 0
        self.y = vm.getProperty(obj, atomId: fieldAtoms[2]).asNumber ?? 0
        self.label = vm.readString(vm.getProperty(obj, atomId: fieldAtoms[3])) ?? ""
    }
}

func padRight(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
}

func padLeft(_ s: String, _ width: Int) -> String {
    s.count >= width ? s : String(repeating: " ", count: width - s.count) + s
}

func writeBenchStderr(_ msg: String) {
    FileHandle.standardError.write(Data(msg.utf8))
}

func measureNs(iterations: Int = 5, _ body: () throws -> Void) rethrows -> UInt64 {
    try body() // warmup
    var best = UInt64.max
    for _ in 0..<iterations {
        let t0 = ChamoisPlatform.monotonicNanoseconds()
        try body()
        let dt = ChamoisPlatform.monotonicNanoseconds() &- t0
        if dt < best { best = dt }
    }
    return best
}

func fmt(_ ns: UInt64) -> String {
    let s = String(ns)
    var out = ""
    for (i, ch) in s.reversed().enumerated() {
        if i > 0 && i % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return String(out.reversed()) + " ns"
}

func runBenchmark(_ name: String, source: String, entryCall: String) throws {
    let bc = try JSCompiler.compile(source, moduleName: name)

    // 1. Interpreter
    let interpVm = JSVM()
    let interpLoaded = try interpVm.loadModule(bc)
    try interpVm.run(interpLoaded)
    let interpFnRoot = interpVm.pinRoot(interpVm.getGlobal(entryCall))
    var interpResult = JSValue.undefined
    let interpNs = try measureNs {
        interpResult = try interpVm.call(interpVm.getRoot(interpFnRoot))
    }
    interpVm.unpinRoot(interpFnRoot)

    // 2. Native C11 AOT
    let aotVm = JSVM()
    let aotLoaded = try aotVm.loadModule(bc)
    let aotLib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: "bench_\(name)"))
    try aotVm.registerAOTModule(aotLib.modulePointer, for: aotLoaded)
    try aotVm.run(aotLoaded)
    let aotFnRoot = aotVm.pinRoot(aotVm.getGlobal(entryCall))
    var aotResult = JSValue.undefined
    let aotNs = try measureNs {
        aotResult = try aotVm.call(aotVm.getRoot(aotFnRoot))
    }
    aotVm.unpinRoot(aotFnRoot)
    _ = aotLib

    precondition(interpResult == aotResult, "Mismatch on \(name): interp=\(interpVm.toDisplayString(interpResult)) aot=\(aotVm.toDisplayString(aotResult))")
    let speedup = Double(interpNs) / Double(max(aotNs, 1))
    print("| \(padRight(name, 22)) | \(padLeft(fmt(interpNs), 18)) | \(padLeft(fmt(aotNs), 18)) | \(String(format: "%6.2fx", speedup)) |")
}

#if canImport(Darwin)
pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
#endif

do {
    if let idx = CommandLine.arguments.firstIndex(of: "--eval-file"), idx + 1 < CommandLine.arguments.count {
        let path = CommandLine.arguments[idx + 1]
        let useAOT = CommandLine.arguments.contains("--aot")
        var nurseryMB = 16
        var oldMB = 128
        if let nIdx = CommandLine.arguments.firstIndex(of: "--nursery-mb"), nIdx + 1 < CommandLine.arguments.count, let v = Int(CommandLine.arguments[nIdx + 1]) {
            nurseryMB = v
        }
        if let oIdx = CommandLine.arguments.firstIndex(of: "--old-mb"), oIdx + 1 < CommandLine.arguments.count, let v = Int(CommandLine.arguments[oIdx + 1]) {
            oldMB = v
        }
        var repeatCount = 1
        if let rIdx = CommandLine.arguments.firstIndex(of: "--repeat"), rIdx + 1 < CommandLine.arguments.count, let v = Int(CommandLine.arguments[rIdx + 1]), v > 0 {
            repeatCount = v
        }
        let src = try String(contentsOfFile: path, encoding: .utf8)
        let forceTS = CommandLine.arguments.contains("--ts") || CommandLine.arguments.contains("--typescript")
        let lang: SourceLanguage = forceTS ? .typeScript : .infer(fromPath: path)
        let tCompile0 = ChamoisPlatform.monotonicNanoseconds()
        let bc = try JSCompiler.compile(src, moduleName: URL(fileURLWithPath: path).lastPathComponent, language: lang)
        let compileMs = Double(ChamoisPlatform.monotonicNanoseconds() &- tCompile0) / 1_000_000.0
        let gcStats = CommandLine.arguments.contains("--gc-stats")
        let noIncGC = CommandLine.arguments.contains("--no-inc-gc")
        var aotLib: CompiledAOTLibrary? = nil
        if useAOT {
            let tAot0 = ChamoisPlatform.monotonicNanoseconds()
            aotLib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: "eval_aot"))
            let aotMs = Double(ChamoisPlatform.monotonicNanoseconds() &- tAot0) / 1_000_000.0
            writeBenchStderr(String(format: "[chamois-aot] compile=%.1fms aot=%.1fms\n", compileMs, aotMs))
        } else {
            writeBenchStderr(String(format: "[chamois-interp] compile=%.1fms\n", compileMs))
        }
        for runIdx in 0..<repeatCount {
            if repeatCount > 1 {
                print("--- run \(runIdx + 1) ---")
                ChamoisPlatform.flushStdout()
            }
            let vm = JSVM(nurseryBytes: nurseryMB * 1024 * 1024, oldSemiSpaceBytes: oldMB * 1024 * 1024)
            if noIncGC {
                vm.heap.incrementalGCEnabled = false
            }
            var minorNs: UInt64 = 0
            var majorNs: UInt64 = 0
            var minorMax: UInt64 = 0
            var majorMax: UInt64 = 0
            if gcStats {
                vm.heap.onGCPause = { isMajor, ns in
                    if isMajor {
                        majorNs &+= ns
                        if ns > majorMax { majorMax = ns }
                    } else {
                        minorNs &+= ns
                        if ns > minorMax { minorMax = ns }
                    }
                }
            }
            try vm.setGlobal("print", try vm.registerNativeFunction({ vm, _, args in
                let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
                print(line)
                ChamoisPlatform.flushStdout()
                return .undefined
            }, name: "print", length: 1))
            let loaded = try vm.loadModule(bc, sourceURL: path)
            if let lib = aotLib {
                try vm.registerAOTModule(lib.modulePointer, for: loaded)
            }
            let tRun0 = ChamoisPlatform.monotonicNanoseconds()
            _ = try vm.run(loaded)
            let runMs = Double(ChamoisPlatform.monotonicNanoseconds() &- tRun0) / 1_000_000.0
            if gcStats {
                let h = vm.heap
                writeBenchStderr(String(
                    format: "[gc-stats] run=%.1fms minor=%d (%.1fms, max=%.2fms) major=%d (inc=%d, compact=%d, %.1fms, max=%.2fms) oldUsed=%dKiB free=%dKiB cap=%dKiB growths=%d\n",
                    runMs,
                    h.minorGCs, Double(minorNs) / 1e6, Double(minorMax) / 1e6,
                    h.majorGCs, h.incrementalMajorGCs, h.compactingMajorGCs, Double(majorNs) / 1e6, Double(majorMax) / 1e6,
                    h.oldUsedBytes / 1024, h.oldFreeListBytes / 1024, h.oldCapacityBytes / 1024, h.oldGrowths
                ))
            }
        }
        _ = aotLib
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--ibex3") {
        try runIbex3Suite()
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--app-seam") {
        try runAppSeamSuite()
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--json") {
        try runJsonBenchSuite()
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--gc") {
        try runGcBenchSuite()
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--ts-aot") {
        try runTsAotBenchSuite()
        ChamoisPlatform.exitProcess(0)
    }
    if CommandLine.arguments.contains("--snapshots") {
        try runSnapshotsBenchSuite()
        ChamoisPlatform.exitProcess(0)
    }
    print("Chamois Benchmarks (best of 5 runs, all timings in ns)")
    print("| Workload               |        Interpreter |         C11 AOT    | Speedup |")
    print("| :--------------------- | -----------------: | -----------------: | ------: |")

    try runBenchmark("loop_2m", source: """
        function run() {
            let s = 0;
            for (let i = 0; i < 2000000; i++) {
                s = s + (i & 255);
            }
            return s;
        }
        """, entryCall: "run")

    try runBenchmark("u8_sum_1m", source: """
        const buf = new Uint8Array(1000000);
        for (let i = 0; i < 1000000; i++) { buf[i] = i & 255; }
        function run() {
            let s = 0;
            const n = buf.length;
            for (let i = 0; i < n; i++) {
                s = s + buf[i];
            }
            return s;
        }
        """, entryCall: "run")

    try runBenchmark("pic_4shape_200k", source: """
        const objs = [
            { a: 1, x: 10 },
            { b: 2, x: 20 },
            { c: 3, x: 30 },
            { d: 4, x: 40 }
        ];
        function run() {
            let s = 0;
            for (let i = 0; i < 200000; i++) {
                s = s + objs[i & 3].x;
            }
            return s;
        }
        """, entryCall: "run")

    try runBenchmark("fib_28", source: """
        function fib(n) {
            if (n <= 1) return n;
            return fib(n - 1) + fib(n - 2);
        }
        function run() { return fib(28); }
        """, entryCall: "run")

    // Zero-copy Swift <-> JS Seam: 4,096 pre-shaped records
    let seamVm = JSVM(nurseryBytes: 8 * 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
    let rowShape = seamVm.registerRecordShape(BenchRow.self)
    let rows: [BenchRow] = (0..<4096).map { i in
        BenchRow(id: Int32(i), x: Double(i) * 1.5, y: Double(i) * 0.25, label: "row_\(i)")
    }

    let jsSeamSrc = """
        function sumRows(arr) {
            let s = 0;
            const n = arr.length;
            for (let i = 0; i < n; i++) {
                const r = arr[i];
                s = s + r.x + r.y;
            }
            return s;
        }
        """
    let seamBc = try JSCompiler.compile(jsSeamSrc, moduleName: "seam")
    let seamLoaded = try seamVm.loadModule(seamBc)
    let seamLib = try ClangAOTDriver.compileAndLoad(seamBc, options: AOTEmitOptions(symbolPrefix: "bench_seam"))
    try seamVm.registerAOTModule(seamLib.modulePointer, for: seamLoaded)
    try seamVm.run(seamLoaded)
    let sumRowsFn = seamVm.getGlobal("sumRows")

    var jsRowsArr = JSValue.undefined
    let swiftToJsNs = try measureNs {
        jsRowsArr = try seamVm.materializeRecordArray(rows, shape: rowShape)
    }
    let jsRowsRoot = seamVm.pinRoot(jsRowsArr)
    var jsSum = JSValue.undefined
    let aotReadRowsNs = try measureNs {
        jsSum = try seamVm.call(sumRowsFn, args: [seamVm.getRoot(jsRowsRoot)])
    }
    var extracted: [BenchRow] = []
    let jsToSwiftNs = try measureNs {
        extracted = try seamVm.readRecordArray(seamVm.getRoot(jsRowsRoot), as: BenchRow.self, shape: rowShape)
    }
    seamVm.unpinRoot(jsRowsRoot)
    _ = seamLib

    print("\nZero-Copy Swift <-> JS Seam (4,096 pre-shaped JSRecord rows):")
    print("  Swift -> JS (materializeRecordArray): \(fmt(swiftToJsNs))")
    print("  JS AOT sum (4,096 pre-shaped rows):   \(fmt(aotReadRowsNs))  (sum=\(jsSum.asNumber ?? -1))")
    print("  JS -> Swift (readRecordArray):        \(fmt(jsToSwiftNs))  (count=\(extracted.count))")

    // Live Swift class property access (200,000 iterations = 600,000 live property accesses)
    final class LivePoint {
        var x: Double = 0
        var y: Double = 1
    }
    func benchSwiftProps(aot: Bool, fast: Bool) throws -> UInt64 {
        let vm = JSVM()
        try vm.registerClass(LivePoint.self, named: "LivePoint") { cls in
            cls.constructor { LivePoint() }
            if fast {
                try cls.fastProperty(
                    "x",
                    get: { ptr in
                        JSValue.number(Unmanaged<LivePoint>.fromOpaque(ptr!).takeUnretainedValue().x).raw
                    },
                    set: { ptr, raw in
                        if let d = JSValue(raw: raw).asNumber {
                            Unmanaged<LivePoint>.fromOpaque(ptr!).takeUnretainedValue().x = d
                        }
                    }
                )
                try cls.fastProperty(
                    "y",
                    get: { ptr in
                        JSValue.number(Unmanaged<LivePoint>.fromOpaque(ptr!).takeUnretainedValue().y).raw
                    }
                )
            } else {
                try cls.property("x", keyPath: \LivePoint.x)
                try cls.property("y", keyPath: \LivePoint.y)
            }
        }
        let src = """
            const pt = new LivePoint();
            function run() {
                pt.x = 0;
                for (let i = 0; i < 200000; i++) {
                    pt.x = pt.x + pt.y;
                }
                return pt.x;
            }
            """
        let bc = try JSCompiler.compile(src, moduleName: "swift_prop")
        let loaded = try vm.loadModule(bc)
        var lib: CompiledAOTLibrary? = nil
        if aot {
            let l = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: fast ? "bench_fprop" : "bench_kprop"))
            try vm.registerAOTModule(l.modulePointer, for: loaded)
            lib = l
        }
        try vm.run(loaded)
        let fn = vm.getGlobal("run")
        var res = JSValue.undefined
        let ns = try measureNs {
            res = try vm.call(fn)
        }
        precondition(res.asNumber == 200000)
        _ = lib
        return ns
    }
    let keyPathInterpNs = try benchSwiftProps(aot: false, fast: false)
    let keyPathAotNs = try benchSwiftProps(aot: true, fast: false)
    let fastPropInterpNs = try benchSwiftProps(aot: false, fast: true)
    let fastPropAotNs = try benchSwiftProps(aot: true, fast: true)
    print("\nLive Swift Class Property Access (200k iters = 600k live read+write):")
    print("  KeyPath (Interpreter):       \(fmt(keyPathInterpNs))")
    print("  KeyPath (C11 AOT):           \(fmt(keyPathAotNs))")
    print("  Fast C-ABI (Interpreter):    \(fmt(fastPropInterpNs))")
    print("  Fast C-ABI (C11 AOT):        \(fmt(fastPropAotNs))")
} catch {
    writeBenchStderr("Benchmark error: \(error)\n")
    ChamoisPlatform.exitProcess(1)
}

func runSnapshotsBenchSuite() throws {
    let preloadSource = """
        const helpers = {
            clamp(v, lo, hi) { return v < lo ? lo : (v > hi ? hi : v); },
            sum(arr) { let s = 0; for (let i = 0; i < arr.length; i++) s += arr[i]; return s; },
            indexBy(items, key) {
                const m = new Map();
                for (let i = 0; i < items.length; i++) m.set(items[i][key], items[i]);
                return m;
            }
        };
        const catalog = [];
        for (let i = 0; i < 200; i++) {
            catalog.push({ id: i, sku: "SKU-" + i, price: (i % 50) + 1.5 });
        }
        const byId = helpers.indexBy(catalog, "id");
        """
    let preloadBC = try JSCompiler.compile(preloadSource, moduleName: "preload.js")

    func medianNs(samples: Int = 11, _ body: () throws -> Void) rethrows -> UInt64 {
        // The bodies need less than 1 ms, so the samples must not start before the CPU reaches its full clock rate.
        let start = ChamoisPlatform.monotonicNanoseconds()
        repeat { try body() } while ChamoisPlatform.monotonicNanoseconds() &- start < 100_000_000
        var times: [UInt64] = []
        times.reserveCapacity(samples)
        for _ in 0..<samples {
            let t0 = ChamoisPlatform.monotonicNanoseconds()
            try body()
            times.append(ChamoisPlatform.monotonicNanoseconds() &- t0)
        }
        times.sort()
        return times[samples / 2]
    }

    let coldInitAndPreloadNs = try medianNs {
        let v = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
        let loaded = try v.loadModule(preloadBC)
        _ = try v.run(loaded)
    }

    let vm = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 2 * 1024 * 1024)
    let loaded = try vm.loadModule(preloadBC)
    _ = try vm.run(loaded)

    var cp = try vm.checkpoint()
    let checkpointNs = try medianNs {
        cp = try vm.checkpoint()
    }
    let rollbackNs = try medianNs {
        try vm.rollback(to: cp)
    }
    let forkNs = try medianNs {
        let child = try cp.fork()
        _ = child
    }

    // Large (~1 MiB) compacted old-gen heap to measure CoW remap fork/rollback
    let bigVM = JSVM(nurseryBytes: 512 * 1024, oldSemiSpaceBytes: 4 * 1024 * 1024)
    try bigVM.evaluate("""
        const rows = [];
        for (let i = 0; i < 12000; i++) {
            rows.push({ id: i, name: "record_" + i, score: i * 2.5 });
        }
        """)
    let bigCP = try bigVM.checkpoint()
    let bigRollbackNs = try medianNs {
        try bigVM.rollback(to: bigCP)
    }
    let bigForkNs = try medianNs {
        let child = try bigCP.fork()
        _ = child
    }

    print("Chamois Snapshot / Fork / Rollback Benchmarks (median of 11 runs, all timings in ns)")
    print("  Standard sandbox heap: \(cp.heapUsedBytes) B old-gen")
    print("  Large sandbox heap:    \(bigCP.heapUsedBytes) B old-gen")
    print("")
    print("| Operation                                    |         Median |")
    print("| :------------------------------------------- | -------------: |")
    print("| Cold JSVM() + preload 200 objects + Map      | \(padLeft(fmt(coldInitAndPreloadNs), 14)) |")
    print("| vm.checkpoint() (compacted old-gen)          | \(padLeft(fmt(checkpointNs), 14)) |")
    print("| vm.rollback(to: cp) (standard heap)          | \(padLeft(fmt(rollbackNs), 14)) |")
    print("| cp.fork() -> fresh JSVM (standard heap)      | \(padLeft(fmt(forkNs), 14)) |")
    print("| vm.rollback(to: bigCP) (~1 MiB CoW heap)     | \(padLeft(fmt(bigRollbackNs), 14)) |")
    print("| bigCP.fork() -> fresh JSVM (~1 MiB CoW heap) | \(padLeft(fmt(bigForkNs), 14)) |")
}
