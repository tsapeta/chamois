import CChamoisABI
import Chamois
import Foundation
import Testing

private final class SeamFastPoint {
    var x: Double
    var y: Double
    init(x: Double, y: Double) { self.x = x; self.y = y }
}

private struct SeamTimelineRow: JSRecord {
    let id: Int32
    let timestamp: Double
    let score: Double
    let label: String

    static var jsRecordFieldNames: [String] { ["id", "timestamp", "score", "label"] }

    borrowing func writeJSRecordSlots(to slots: UnsafeMutablePointer<UInt32>, containerOff: UInt32, in vm: JSVM) throws {
        try vm.writeInlineSlot(.int(id), to: slots, index: 0, containerOff: containerOff)
        try vm.writeInlineSlot(.number(timestamp), to: slots, index: 1, containerOff: containerOff)
        try vm.writeInlineSlot(.number(score), to: slots, index: 2, containerOff: containerOff)
        try vm.writeInlineBorrowedString(label, to: slots, index: 3, containerOff: containerOff)
    }

    init(id: Int32, timestamp: Double, score: Double, label: String) {
        self.id = id
        self.timestamp = timestamp
        self.score = score
        self.label = label
    }

    init(readingJSRecordSlots slots: UnsafePointer<UInt32>, in vm: JSVM) throws {
        self.id = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[0])).asNumber ?? 0)
        self.timestamp = vm.heap.unpackSmallValue(SmallValue(raw: slots[1])).asNumber ?? 0
        self.score = vm.heap.unpackSmallValue(SmallValue(raw: slots[2])).asNumber ?? 0
        self.label = vm.readString(vm.heap.unpackSmallValue(SmallValue(raw: slots[3]))) ?? ""
    }

    init(readingJSObjectFallback obj: JSValue, fieldAtoms: [UInt32], in vm: JSVM) throws {
        self.id = Int32(vm.getProperty(obj, atomId: fieldAtoms[0]).asNumber ?? 0)
        self.timestamp = vm.getProperty(obj, atomId: fieldAtoms[1]).asNumber ?? 0
        self.score = vm.getProperty(obj, atomId: fieldAtoms[2]).asNumber ?? 0
        self.label = vm.readString(vm.getProperty(obj, atomId: fieldAtoms[3])) ?? ""
    }
}

/// Expo-style Swift <-> JS seam benchmarks modeled on `expo-modules-jsi/apple/Benchmarks/`.
extension ChamoisBenchmarks {
    @Test("seam: host function calls (empty loop, noop, add two Ints, concat two strings)")
    func seamHostFunctionCalls() async throws {
        try await benchmarkCase {
            let vm = JSVM()
            try vm.registerModule(named: "BenchHost") { mod in
                try mod.rawFunction("noop") { _, _ in .undefined }
                try mod.function("addInts") { (a: Int32, b: Int32) -> Int32 in a &+ b }
                try mod.function("concat2") { (a: String, b: String) -> String in a + b }
            }

            let driverSrc = """
                function runEmpty(n) { let s = 0; for (let i = 0; i < n; i++) { s += 1; } return s; }
                function runNoop(n) { for (let i = 0; i < n; i++) { BenchHost.noop(); } return n; }
                function runAddInts(n) { let s = 0; for (let i = 0; i < n; i++) { s += BenchHost.addInts(3, 38); } return s; }
                function runConcat2(n) { let s = ""; for (let i = 0; i < n; i++) { s = BenchHost.concat2("expo ", "modules"); } return s.length; }
                """
            let bc = try JSCompiler.compile(driverSrc, moduleName: "seam_host")
            let loaded = try vm.loadModule(bc)
            let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: "sb_seam_host"))
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            try vm.run(loaded)

            let emptyFn = vm.pinRoot(vm.getGlobal("runEmpty"))
            let noopFn = vm.pinRoot(vm.getGlobal("runNoop"))
            let addFn = vm.pinRoot(vm.getGlobal("runAddInts"))
            let concatFn = vm.pinRoot(vm.getGlobal("runConcat2"))

            try benchmark("seam/host-fn: empty AOT driver loop", vm: vm) { iterations in
                _ = try vm.call(vm.getRoot(emptyFn), args: [.number(Double(iterations))])
            }
            try benchmark("seam/host-fn: noop", vm: vm) { iterations in
                _ = try vm.call(vm.getRoot(noopFn), args: [.number(Double(iterations))])
            }
            try benchmark("seam/host-fn: add two Ints", vm: vm) { iterations in
                let res = try vm.call(vm.getRoot(addFn), args: [.number(Double(iterations))])
                #expect(res.asNumber == Double(iterations * 41))
            }
            try benchmark("seam/host-fn: concat two strings", vm: vm) { iterations in
                let res = try vm.call(vm.getRoot(concatFn), args: [.number(Double(iterations))])
                #expect(res.asNumber == 12.0)
            }

            vm.unpinRoot(concatFn)
            vm.unpinRoot(addFn)
            vm.unpinRoot(noopFn)
            vm.unpinRoot(emptyFn)
            withExtendedLifetime(lib) {}
        }
    }

    @Test("seam: JSClass direct C-ABI fast property read/write (CH_PIC_FAST_ACCESSOR)")
    func seamFastAccessorClass() async throws {
        try await benchmarkCase {
            let vm = JSVM()
            try vm.registerClass(SeamFastPoint.self, named: "SeamFastPoint") { cls in
                cls.constructor { (x: Double, y: Double) in SeamFastPoint(x: x, y: y) }
                try cls.fastProperty(
                    "x",
                    get: { ptr in JSValue.number(Unmanaged<SeamFastPoint>.fromOpaque(ptr!).takeUnretainedValue().x).raw },
                    set: { ptr, raw in Unmanaged<SeamFastPoint>.fromOpaque(ptr!).takeUnretainedValue().x = JSValue(raw: raw).asNumber ?? 0 }
                )
                try cls.fastProperty(
                    "y",
                    get: { ptr in JSValue.number(Unmanaged<SeamFastPoint>.fromOpaque(ptr!).takeUnretainedValue().y).raw },
                    set: { ptr, raw in Unmanaged<SeamFastPoint>.fromOpaque(ptr!).takeUnretainedValue().y = JSValue(raw: raw).asNumber ?? 0 }
                )
            }

            let src = """
                const pt = new SeamFastPoint(3, 4);
                function readLoop(n) {
                  let s = 0;
                  for (let i = 0; i < n; i++) { s += pt.x + pt.y; }
                  return s;
                }
                function writeLoop(n) {
                  for (let i = 0; i < n; i++) { pt.x = i; }
                  return pt.x;
                }
                """
            let bc = try JSCompiler.compile(src, moduleName: "seam_fast_prop")
            let loaded = try vm.loadModule(bc)
            let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: "sb_fast_prop"))
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            try vm.run(loaded)

            let readFn = vm.pinRoot(vm.getGlobal("readLoop"))
            let writeFn = vm.pinRoot(vm.getGlobal("writeLoop"))
            try benchmark("seam/JSClass: CH_PIC_FAST_ACCESSOR read (2 props)", vm: vm) { iterations in
                let res = try vm.call(vm.getRoot(readFn), args: [.number(Double(iterations))])
                #expect(res.asNumber == Double(iterations * 7))
            }
            try benchmark("seam/JSClass: CH_PIC_FAST_ACCESSOR write (1 prop)", vm: vm) { iterations in
                let res = try vm.call(vm.getRoot(writeFn), args: [.number(Double(iterations))])
                #expect(res.asNumber == Double(iterations - 1))
            }
            vm.unpinRoot(writeFn)
            vm.unpinRoot(readFn)
            withExtendedLifetime(lib) {}
        }
    }

    @Test("seam: zero-copy JSRecord 1,000-row hydration and 1 MiB DetachedBufferScope")
    func seamZeroCopyRecordAndBuffer() async throws {
        try await benchmarkCase {
            let vm = JSVM(nurseryBytes: 8 * 1024 * 1024, oldSemiSpaceBytes: 32 * 1024 * 1024)
            let rowShape = vm.registerRecordShape(SeamTimelineRow.self)
            let rows = (0..<1_000).map { i in
                SeamTimelineRow(
                    id: Int32(i),
                    timestamp: 1_700_000_000.0 + Double(i),
                    score: Double((i * 17) % 1000),
                    label: "event_\(i)"
                )
            }
            let src = """
                function sumScores(arr) {
                  let s = 0;
                  for (let i = 0; i < arr.length; i++) s += arr[i].score;
                  return s;
                }
                function sumBytes(u8) {
                  let s = 0;
                  for (let i = 0; i < u8.length; i++) s += u8[i];
                  return s;
                }
                """
            let bc = try JSCompiler.compile(src, moduleName: "seam_zc")
            let loaded = try vm.loadModule(bc)
            let lib = try ClangAOTDriver.compileAndLoad(bc, options: AOTEmitOptions(symbolPrefix: "sb_seam_zc"))
            try vm.registerAOTModule(lib.modulePointer, for: loaded)
            try vm.run(loaded)

            let sumScoresFn = vm.pinRoot(vm.getGlobal("sumScores"))
            let expectedScore = rows.reduce(0.0) { $0 + $1.score }
            try benchmark("seam/JSRecord: 1,000-row Swift -> JS zero-copy + AOT sum", vm: vm) { iterations in
                for _ in 0..<iterations {
                    let jsArr = try vm.materializeRecordArray(rows, shape: rowShape)
                    let res = try vm.call(vm.getRoot(sumScoresFn), args: [jsArr])
                    #expect(res.asNumber == expectedScore)
                }
            }
            vm.unpinRoot(sumScoresFn)

            let sumBytesFn = vm.pinRoot(vm.getGlobal("sumBytes"))
            var frameBytes = [UInt8](repeating: 3, count: 1024 * 1024)
            try benchmark("seam/DetachedBufferScope: 1 MiB zero-copy Swift -> JS AOT sum", vm: vm) { iterations in
                for _ in 0..<iterations {
                    try frameBytes.withUnsafeMutableBufferPointer { buf in
                        try vm.withDetachedBuffers { scope in
                            let jsBuf = try scope.borrowUint8Array(buf)
                            let res = try vm.call(vm.getRoot(sumBytesFn), args: [jsBuf])
                            #expect(res.asNumber == Double(1024 * 1024 * 3))
                        }
                    }
                }
            }
            vm.unpinRoot(sumBytesFn)
            withExtendedLifetime(lib) {}
        }
    }
}
