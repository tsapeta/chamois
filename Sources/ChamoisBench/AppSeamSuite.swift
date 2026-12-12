import CChamoisABI
import Chamois
import Foundation

struct TimelineMessage: JSRecord, Codable {
    let id: Int32
    let authorId: Int32
    let likes: Int32
    let replies: Int32
    let pinned: Int32
    let text: String

    static var jsRecordFieldNames: [String] { ["id", "authorId", "likes", "replies", "pinned", "text"] }

    borrowing func writeJSRecordSlots(to slots: UnsafeMutablePointer<UInt32>, containerOff: UInt32, in vm: JSVM) throws {
        try vm.writeInlineSlot(.int(id), to: slots, index: 0, containerOff: containerOff)
        try vm.writeInlineSlot(.int(authorId), to: slots, index: 1, containerOff: containerOff)
        try vm.writeInlineSlot(.int(likes), to: slots, index: 2, containerOff: containerOff)
        try vm.writeInlineSlot(.int(replies), to: slots, index: 3, containerOff: containerOff)
        try vm.writeInlineSlot(.int(pinned), to: slots, index: 4, containerOff: containerOff)
        try vm.writeInlineBorrowedString(text, to: slots, index: 5, containerOff: containerOff)
    }

    init(id: Int32, authorId: Int32, likes: Int32, replies: Int32, pinned: Int32, text: String) {
        self.id = id
        self.authorId = authorId
        self.likes = likes
        self.replies = replies
        self.pinned = pinned
        self.text = text
    }

    init(readingJSRecordSlots slots: UnsafePointer<UInt32>, in vm: JSVM) throws {
        self.id = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[0])).asNumber ?? 0)
        self.authorId = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[1])).asNumber ?? 0)
        self.likes = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[2])).asNumber ?? 0)
        self.replies = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[3])).asNumber ?? 0)
        self.pinned = Int32(vm.heap.unpackSmallValue(SmallValue(raw: slots[4])).asNumber ?? 0)
        self.text = vm.readString(vm.heap.unpackSmallValue(SmallValue(raw: slots[5]))) ?? ""
    }

    init(readingJSObjectFallback obj: JSValue, fieldAtoms: [UInt32], in vm: JSVM) throws {
        self.id = Int32(vm.getProperty(obj, atomId: fieldAtoms[0]).asNumber ?? 0)
        self.authorId = Int32(vm.getProperty(obj, atomId: fieldAtoms[1]).asNumber ?? 0)
        self.likes = Int32(vm.getProperty(obj, atomId: fieldAtoms[2]).asNumber ?? 0)
        self.replies = Int32(vm.getProperty(obj, atomId: fieldAtoms[3]).asNumber ?? 0)
        self.pinned = Int32(vm.getProperty(obj, atomId: fieldAtoms[4]).asNumber ?? 0)
        self.text = vm.readString(vm.getProperty(obj, atomId: fieldAtoms[5])) ?? ""
    }
}

final class LiveMessage {
    var id: Int32
    var likes: Int32
    var replies: Int32
    var pinned: Int32
    var text: String

    init(id: Int32, likes: Int32, replies: Int32, pinned: Int32, text: String) {
        self.id = id
        self.likes = likes
        self.replies = replies
        self.pinned = pinned
        self.text = text
    }
}

func runAppSeamSuite() throws {
    print("Chamois Real-World Swift <-> JS App-Seam Benchmarks (best of 5 runs, all timings in ns)")
    print("| Scenario                                                    |        Chamois Time |")
    print("| :---------------------------------------------------------- | ------------------: |")

    let msgCount = 1000
    var messages: [TimelineMessage] = []
    messages.reserveCapacity(msgCount)
    for i in 0..<msgCount {
        let pinnedVal: Int32 = (i % 50 == 0) ? 1 : 0
        messages.append(TimelineMessage(
            id: Int32(i),
            authorId: Int32(i & 31),
            likes: Int32((i * 7) & 63),
            replies: Int32((i * 3) & 15),
            pinned: pinnedVal,
            text: "Message #\(i) in #engineering: shipping zero-copy Swift-to-JS bridge with C11 AOT!"
        ))
    }
    let expectedScore: Double = messages.reduce(0.0) { acc, m in
        acc + Double(m.likes * 3 + m.replies * 5 + m.pinned * 100)
    }

    // 1. JSON baseline (Swift JSONEncoder + JSONDecoder overhead alone, without even JS execution)
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var jsonBytes = 0
    let jsonEncodeNs = try measureNs(iterations: 5) {
        let data = try encoder.encode(messages)
        jsonBytes = data.count
    }
    let encodedData = try encoder.encode(messages)
    let jsonDecodeNs = try measureNs(iterations: 5) {
        let decoded = try decoder.decode([TimelineMessage].self, from: encodedData)
        precondition(decoded.count == msgCount)
    }

    // 2. Chamois Zero-Copy JSRecord Seam + C11 AOT (1,000 messages)
    let recVm = JSVM(nurseryBytes: 8 * 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
    let msgShape = recVm.registerRecordShape(TimelineMessage.self)
    let scoreJs = """
        function scoreMessages(arr) {
            let total = 0;
            const n = arr.length;
            for (let i = 0; i < n; i++) {
                const m = arr[i];
                total += m.likes * 3 + m.replies * 5 + m.pinned * 100;
            }
            return total;
        }
        """
    let scoreBc = try JSCompiler.compile(scoreJs, moduleName: "app_seam_score")
    let scoreLoaded = try recVm.loadModule(scoreBc)
    let scoreLib = try ClangAOTDriver.compileAndLoad(scoreBc, options: AOTEmitOptions(symbolPrefix: "app_seam_score"))
    try recVm.registerAOTModule(scoreLib.modulePointer, for: scoreLoaded)
    try recVm.run(scoreLoaded)
    let scoreFnRoot = recVm.pinRoot(recVm.getGlobal("scoreMessages"))

    var matArrRoot: HostRoot?
    let matNs = try measureNs(iterations: 5) {
        let arr = try recVm.materializeRecordArray(messages, shape: msgShape)
        if let prev = matArrRoot { recVm.unpinRoot(prev) }
        matArrRoot = recVm.pinRoot(arr)
    }
    var recScore = JSValue.undefined
    let recJsNs = try measureNs(iterations: 5) {
        recScore = try recVm.call(recVm.getRoot(scoreFnRoot), args: [recVm.getRoot(matArrRoot!)])
    }
    precondition(recScore.asNumber == expectedScore, "JSRecord score mismatch: \(recScore.asNumber ?? -1) vs \(expectedScore)")

    var readBackCount = 0
    let readBackNs = try measureNs(iterations: 5) {
        let back: [TimelineMessage] = try recVm.readRecordArray(recVm.getRoot(matArrRoot!), shape: msgShape)
        readBackCount = back.count
    }
    precondition(readBackCount == msgCount)
    recVm.unpinRoot(matArrRoot!)
    recVm.unpinRoot(scoreFnRoot)
    _ = scoreLib

    // 3. Chamois Live SwiftClass Seam (zero copy of unused `text` field! JS reads Swift properties directly via C-ABI)
    let liveVm = JSVM(nurseryBytes: 8 * 1024 * 1024, oldSemiSpaceBytes: 16 * 1024 * 1024)
    try liveVm.registerClass(LiveMessage.self, named: "LiveMessage") { cls in
        try cls.fastProperty(
            "likes",
            get: { ptr in JSValue.int(Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().likes).raw },
            set: { ptr, raw in Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().likes = Int32(JSValue(raw: raw).asNumber ?? 0) }
        )
        try cls.fastProperty(
            "replies",
            get: { ptr in JSValue.int(Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().replies).raw },
            set: { ptr, raw in Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().replies = Int32(JSValue(raw: raw).asNumber ?? 0) }
        )
        try cls.fastProperty(
            "pinned",
            get: { ptr in JSValue.int(Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().pinned).raw },
            set: { ptr, raw in Unmanaged<LiveMessage>.fromOpaque(ptr!).takeUnretainedValue().pinned = Int32(JSValue(raw: raw).asNumber ?? 0) }
        )
    }
    let liveLoaded = try liveVm.loadModule(scoreBc)
    let liveLib = try ClangAOTDriver.compileAndLoad(scoreBc, options: AOTEmitOptions(symbolPrefix: "app_seam_live"))
    try liveVm.registerAOTModule(liveLib.modulePointer, for: liveLoaded)
    try liveVm.run(liveLoaded)
    let liveFnRoot = liveVm.pinRoot(liveVm.getGlobal("scoreMessages"))

    let liveMessages: [LiveMessage] = messages.map {
        LiveMessage(id: $0.id, likes: $0.likes, replies: $0.replies, pinned: $0.pinned, text: $0.text)
    }
    var liveArrRoot: HostRoot?
    let liveWrapNs = try measureNs(iterations: 5) {
        let arr = try liveVm.allocArray(capacity: msgCount, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        let r = liveVm.pinRoot(arr)
        for m in liveMessages {
            let v = try liveVm.bridgeObject(m)
            try liveVm.arrayPush(arrayVal: liveVm.getRoot(r), element: v)
        }
        if let prev = liveArrRoot { liveVm.unpinRoot(prev) }
        liveArrRoot = r
    }
    var liveScore = JSValue.undefined
    let liveJsNs = try measureNs(iterations: 5) {
        liveScore = try liveVm.call(liveVm.getRoot(liveFnRoot), args: [liveVm.getRoot(liveArrRoot!)])
    }
    precondition(liveScore.asNumber == expectedScore, "LiveMessage score mismatch: \(liveScore.asNumber ?? -1) vs \(expectedScore)")
    liveVm.unpinRoot(liveArrRoot!)
    liveVm.unpinRoot(liveFnRoot)
    _ = liveLib

    // 4. Zero-Copy 1 MiB Binary Frame (DetachedBufferScope + C11 AOT NEON sum vs copied Uint8Array)
    let frameSize = 1024 * 1024
    var frameBytes = [UInt8](repeating: 0, count: frameSize)
    var expectedFrameSum: Double = 0
    for i in 0..<frameSize {
        let b = UInt8((i * 13 + 7) & 255)
        frameBytes[i] = b
        expectedFrameSum += Double(b)
    }
    let frameJs = """
        function frameChecksum(buf) {
            let s = 0;
            for (let i = 0; i < buf.length; i++) s += buf[i];
            return s;
        }
        """
    let frameVm = JSVM(nurseryBytes: 4 * 1024 * 1024, oldSemiSpaceBytes: 8 * 1024 * 1024)
    let frameBc = try JSCompiler.compile(frameJs, moduleName: "app_seam_frame")
    let frameLoaded = try frameVm.loadModule(frameBc)
    let frameLib = try ClangAOTDriver.compileAndLoad(frameBc, options: AOTEmitOptions(symbolPrefix: "app_seam_frame"))
    try frameVm.registerAOTModule(frameLib.modulePointer, for: frameLoaded)
    try frameVm.run(frameLoaded)
    let frameFnRoot = frameVm.pinRoot(frameVm.getGlobal("frameChecksum"))

    var zeroCopySum = JSValue.undefined
    let zeroCopyFrameNs = try measureNs(iterations: 5) {
        try frameBytes.withUnsafeMutableBufferPointer { buf in
            try frameVm.withDetachedBuffers { scope in
                let jsBuf = try scope.borrowUint8Array(buf)
                zeroCopySum = try frameVm.call(frameVm.getRoot(frameFnRoot), args: [jsBuf])
            }
        }
    }
    precondition(zeroCopySum.asNumber == expectedFrameSum)

    var copySum = JSValue.undefined
    let copiedFrameNs = try measureNs(iterations: 5) {
        let (ta, _) = try frameBytes.withUnsafeBufferPointer { buf in
            try frameVm.allocTypedArray(copying: buf)
        }
        let r = frameVm.pinRoot(ta)
        copySum = try frameVm.call(frameVm.getRoot(frameFnRoot), args: [frameVm.getRoot(r)])
        frameVm.unpinRoot(r)
        try frameVm.collectMajorGC()
    }
    precondition(copySum.asNumber == expectedFrameSum)
    frameVm.unpinRoot(frameFnRoot)
    _ = frameLib

    func row(_ label: String, _ ns: UInt64) {
        print(String(format: "| %-59s | %19s |", (label as NSString).utf8String!, (fmt(ns) as NSString).utf8String!))
    }

    row("1a. Timeline 1,000 msgs: Swift JSONEncoder (\(jsonBytes / 1024) KB)", jsonEncodeNs)
    row("1b. Timeline 1,000 msgs: Swift JSONDecoder (\(jsonBytes / 1024) KB)", jsonDecodeNs)
    row("2a. Timeline 1,000 msgs: Chamois JSRecord Swift -> JS", matNs)
    row("2b. Timeline 1,000 msgs: Chamois JSRecord C11 AOT score", recJsNs)
    row("2c. Timeline 1,000 msgs: Chamois JSRecord JS -> Swift", readBackNs)
    row("3a. Timeline 1,000 msgs: Live SwiftClass wrap (zero string copy)", liveWrapNs)
    row("3b. Timeline 1,000 msgs: Live SwiftClass C11 AOT score", liveJsNs)
    row("4a. 1 MiB binary frame: Zero-copy DetachedBufferScope + AOT", zeroCopyFrameNs)
    row("4b. 1 MiB binary frame: Copied Uint8Array + AOT", copiedFrameNs)
}
