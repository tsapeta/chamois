import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

// MARK: - V8 / Chrome DevTools `.cpuprofile` Format & PGO AOT Recommender

public struct CPUProfileCallFrame: Codable, Sendable, Hashable {
    public let functionName: String
    public let scriptId: String
    public let url: String
    public let lineNumber: Int
    public let columnNumber: Int

    public init(functionName: String, scriptId: String, url: String, lineNumber: Int, columnNumber: Int) {
        self.functionName = functionName
        self.scriptId = scriptId
        self.url = url
        self.lineNumber = lineNumber
        self.columnNumber = columnNumber
    }
}

public struct CPUProfileNode: Codable, Sendable {
    public let id: Int
    public let callFrame: CPUProfileCallFrame
    public var hitCount: Int
    public var children: [Int]
}

public struct CPUProfile: Codable, Sendable {
    public let nodes: [CPUProfileNode]
    public let startTime: Int64
    public let endTime: Int64
    public let samples: [Int]
    public let timeDeltas: [Int64]

    /// The JSON text of the profile, as V8 and Chrome DevTools write it.
    @_spi(ChamoisInternal)
    public func jsonBytes(prettyPrinted: Bool = false) -> [UInt8] {
        let nodes: [Any] = nodes.map { node in
            let frame = node.callFrame
            return [
                "id": node.id, "hitCount": node.hitCount, "children": node.children,
                "callFrame": [
                    "functionName": frame.functionName, "scriptId": frame.scriptId, "url": frame.url,
                    "lineNumber": frame.lineNumber, "columnNumber": frame.columnNumber,
                ] as [String: Any],
            ] as [String: Any]
        }
        let profile: [String: Any] = [
            "nodes": nodes, "startTime": startTime, "endTime": endTime, "samples": samples, "timeDeltas": timeDeltas,
        ]
        return JSONTree.bytes(profile, isPretty: prettyPrinted)
    }

    /// Load a `.cpuprofile` JSON file from disk.
    public static func fromFile(at path: String) throws -> CPUProfile {
        try CPUProfile(json: HostFiles.read(path))
    }

    /// Build a PGO-guided selective AOT compile mask directly from a saved `.cpuprofile`
    /// without needing the live `VMProfilerSession`.
    ///
    /// Matches the call frames of the profile against `module.functions` by name and position, or only
    /// by name when the positions are of a different version of the script or of a different engine
    /// (V8 gives the start of a function, and Chamois the start of its first statement). Without
    /// positions, the functions that have the same name share its hits equally. `sourceURL`
    /// limits the frames to the script with this file name. Functions meeting `minSamplePercent` (of
    /// total hits) and `minHitCount` are selected for C11 AOT; cold functions stay `false` (interpreted).
    public func buildPGOCompileMask(
        for module: BytecodeModule,
        sourceURL: String? = nil,
        minSamplePercent: Double = 1.0,
        minHitCount: Int = 1
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: module.functions.count)
        guard !nodes.isEmpty else { return mask }
        let targetBase: String? = sourceURL.flatMap { s in
            s.isEmpty ? nil : HostPath.lastComponent(of: s)
        }

        /// A function in the profile. Minified bundles have many functions with the same name or without one.
        struct Frame: Hashable {
            let name: String, line: Int, column: Int
        }
        var hitsByFrame: [Frame: Int] = [:]
        var baseOfURL: [String: String] = [:]
        /// The base name of the URL of `frame`, and the key of `frame` when it can be in this script.
        func identify(_ frame: CPUProfileCallFrame) -> (base: String, frame: Frame?) {
            let base = baseOfURL[frame.url] ?? {
                let name = frame.url.isEmpty ? "" : HostPath.lastComponent(of: frame.url)
                baseOfURL[frame.url] = name
                return name
            }()
            guard targetBase == nil || base.isEmpty || base == targetBase else { return (base, nil) }
            return (base, Frame(name: frame.functionName, line: frame.lineNumber, column: frame.columnNumber))
        }

        var hitsByName: [String: Int] = [:]
        var hitsByBaseAndName: [String: Int] = [:]
        var totalHits = 0

        // Also give stack-ancestor frames partial weight via parent links so hot wrappers
        // that call fast native/leaf helpers are still represented in PGO masks.
        var parentOf: [Int: Int] = [:]
        var nodeById: [Int: CPUProfileNode] = [:]
        nodeById.reserveCapacity(nodes.count)
        for n in nodes {
            nodeById[n.id] = n
            for child in n.children {
                parentOf[child] = n.id
            }
        }

        for n in nodes {
            guard n.hitCount > 0 else { continue }
            let fnName = n.callFrame.functionName
            if fnName == "(root)" || fnName == "(idle)" || fnName == "(program)" { continue }
            totalHits += n.hitCount
            hitsByName[fnName, default: 0] += n.hitCount
            let (base, frame) = identify(n.callFrame)
            if !base.isEmpty { hitsByBaseAndName["\(base)::\(fnName)", default: 0] += n.hitCount }
            if let frame { hitsByFrame[frame, default: 0] += n.hitCount }
            // Credit immediate JS caller in call stack so outer hot loops calling a leaf
            // function are also selected for AOT.
            var cur = parentOf[n.id]
            var seenNames: Set<String> = [fnName]
            var seenFrames: Set<Frame> = frame.map { [$0] } ?? []
            var depth = 0
            while let pid = cur, let pNode = nodeById[pid], depth < 4 {
                let pName = pNode.callFrame.functionName
                if pName != "(root)" && pName != "(idle)" && pName != "(program)" && pName != "<main>" {
                    let (base, frame) = identify(pNode.callFrame)
                    if let frame, seenFrames.insert(frame).inserted { hitsByFrame[frame, default: 0] += n.hitCount }
                    if seenNames.insert(pName).inserted {
                        hitsByName[pName, default: 0] += n.hitCount
                        if !base.isEmpty { hitsByBaseAndName["\(base)::\(pName)", default: 0] += n.hitCount }
                    }
                }
                cur = parentOf[pid]
                depth += 1
            }
        }

        guard totalHits > 0 else { return mask }

        // The frames that `JSVM.makeProfileCallFrame` makes for the functions of this module.
        let frames = module.functions.enumerated().map { i, fn in
            let position = fn.positions.withUnsafeBytes { SourcePositionTable.first($0) }
            return Frame(
                name: fn.name.isEmpty ? "(anonymous)" : fn.name,
                line: position.map { max(0, $0.line - 1) } ?? i, column: position.map { max(0, $0.column - 1) } ?? 0
            )
        }
        let functionsWithName = Dictionary(frames.map { ($0.name, 1) }, uniquingKeysWith: +)
        let usesPositions = Set(frames).intersection(hitsByFrame.keys).count * 2 > hitsByFrame.count

        for i in 0..<module.functions.count {
            let fnName = frames[i].name
            // Skip cold top-level `<main>` unless it explicitly dominates samples.
            let isMain = (i == Int(module.entryFunctionId)) || fnName == "<main>"

            let hits: Int
            if usesPositions {
                hits = hitsByFrame[frames[i]] ?? 0
            } else if let base = targetBase, let exact = hitsByBaseAndName["\(base)::\(fnName)"] {
                hits = exact
            } else if let byName = hitsByName[fnName] {
                hits = byName
            } else {
                hits = 0
            }

            let sharedBy = usesPositions ? 1 : functionsWithName[fnName]!
            let pct = Double(hits) * 100.0 / Double(totalHits) / Double(sharedBy)
            if hits >= minHitCount && pct >= (isMain ? max(minSamplePercent, 25.0) : minSamplePercent) {
                mask[i] = true
            }
        }
        return mask
    }
}

extension CPUProfile {
    /// Reads a profile of Chamois, V8, or Chrome DevTools.
    @_spi(ChamoisInternal)
    public init(json: [UInt8]) throws {
        func fail(_ part: String) -> VMError { VMError.jsException("Error: invalid .cpuprofile file: \(part)") }
        guard let profile = try JSONTree.parse(json) as? [String: Any] else { throw fail("no object") }
        guard let nodes = profile["nodes"] as? [Any] else { throw fail("no nodes") }
        let list = try nodes.map { node in
            guard let node = node as? [String: Any], let id = node["id"] as? Int, let frame = node["callFrame"] as? [String: Any] else { throw fail("a node") }
            return CPUProfileNode(
                id: id,
                callFrame: CPUProfileCallFrame(
                    functionName: frame["functionName"] as? String ?? "",
                    scriptId: frame["scriptId"] as? String ?? (frame["scriptId"] as? Int).map { String($0) } ?? "",
                    url: frame["url"] as? String ?? "",
                    lineNumber: frame["lineNumber"] as? Int ?? -1,
                    columnNumber: frame["columnNumber"] as? Int ?? -1),
                hitCount: node["hitCount"] as? Int ?? 0,
                children: node["children"] as? [Int] ?? [])
        }
        func time(_ name: String) -> Int64 { (profile[name] as? Int).map { Int64($0) } ?? (profile[name] as? Double).map { Int64($0) } ?? 0 }
        self.init(
            nodes: list, startTime: time("startTime"), endTime: time("endTime"), samples: profile["samples"] as? [Int] ?? [],
            timeDeltas: (profile["timeDeltas"] as? [Int])?.map { Int64($0) } ?? [])
    }
}

public struct ProfileHotFunction: Sendable {
    public let fnId: Int
    public let localId: Int
    public let functionName: String
    public let sourceURL: String
    public let selfSamples: Int
    public let totalSamples: Int
    public let selfPercent: Double
    public let calls: UInt64
    public let loopBackEdges: UInt64
    public let hotScore: UInt64
    public let aotRecommended: Bool
    public let reason: String
}

public struct CPUProfileReport: Sendable {
    public let profile: CPUProfile
    public let hotFunctions: [ProfileHotFunction]
    public let totalSamples: Int
    public let durationNs: UInt64
    public let samplingIntervalUs: Int

    /// Build a PGO-guided selective AOT compile mask for a compiled `BytecodeModule`.
    /// When `baseFnId` is `nil`, matches functions by their module-local function ID (and optional `sourceURL`).
    /// Only hot functions (meeting `aotRecommended` or `hotScore >= minHotScore`) are selected for C11 AOT.
    public func buildPGOCompileMask(
        for module: BytecodeModule,
        baseFnId: Int? = nil,
        sourceURL: String? = nil,
        minHotScore: UInt64 = 128
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: module.functions.count)
        for hf in hotFunctions {
            guard hf.aotRecommended || hf.hotScore >= minHotScore else { continue }
            if let baseFnId {
                let local = hf.fnId - baseFnId
                if local >= 0 && local < mask.count {
                    mask[local] = true
                }
            } else {
                if let sourceURL, !sourceURL.isEmpty, hf.sourceURL != sourceURL {
                    continue
                }
                let local = hf.localId
                if local >= 0 && local < mask.count {
                    let modName = module.functions[local].name
                    if modName.isEmpty || modName == hf.functionName {
                        mask[local] = true
                    }
                }
            }
        }
        return mask
    }

    /// Human-readable terminal summary table with consistent `ns` units and AOT recommendations.
    public func formatSummaryText(maxRows: Int = 12) -> String {
        var lines: [String] = []
        lines.append("Chamois CPU Profile Summary")
        lines.append("  Duration: \(Self.formatInt(durationNs)) ns | Samples: \(Self.formatInt(UInt64(totalSamples))) (interval \(samplingIntervalUs) us)")
        if hotFunctions.isEmpty {
            lines.append("  No JavaScript frames observed.")
            return lines.joined(separator: "\n")
        }
        lines.append("")
        lines.append("  Function                       |   Self % |  Samples |      Calls | Loop Ticks | AOT")
        lines.append("  -------------------------------+----------+----------+------------+------------+---------")
        for hf in hotFunctions.prefix(maxRows) {
            let label: String
            if hf.sourceURL.isEmpty {
                label = hf.functionName
            } else {
                let base = HostPath.lastComponent(of: hf.sourceURL)
                label = "\(hf.functionName) (\(base))"
            }
            let padded = label.count > 30 ? String(label.prefix(29)) + "~" : label + String(repeating: " ", count: 30 - label.count)
            let pct = Self.padLeft(fixedText(hf.selfPercent, decimals: 1), 7) + "%"
            let samps = Self.padLeft(Self.formatInt(UInt64(hf.selfSamples)), 8)
            let calls = Self.padLeft(Self.formatInt(hf.calls), 10)
            let loops = Self.padLeft(Self.formatInt(hf.loopBackEdges), 10)
            let aotCol = hf.aotRecommended ? "HOT AOT" : "-"
            lines.append("  \(padded) | \(pct) | \(samps) | \(calls) | \(loops) | \(aotCol)")
        }
        let recommended = hotFunctions.filter(\.aotRecommended)
        if !recommended.isEmpty {
            let names = recommended.prefix(6).map(\.functionName).joined(separator: ", ")
            lines.append("")
            lines.append("  PGO AOT candidates (\(recommended.count)): \(names)")
        }
        return lines.joined(separator: "\n")
    }

    private static func formatInt(_ n: UInt64) -> String {
        let s = String(n)
        var out = ""
        for (i, ch) in s.reversed().enumerated() {
            if i > 0 && i % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return String(out.reversed())
    }

    private static func padLeft(_ s: String, _ width: Int) -> String {
        if s.count >= width { return s }
        return String(repeating: " ", count: width - s.count) + s
    }
}

// MARK: - Live Debugger / Inspector Data Types

public enum DebugEventKind: UInt32, Sendable {
    case sample = 1
    case call = 2
    case loop = 3
    case debuggerStmt = 4
    /// The start of a statement. Only modules compiled with debug statements report it. The
    /// reported pc is the pc that the source position table has for the statement.
    case statement = 5
    /// A JS exception is about to unwind into a JS `try/catch` handler.
    case exceptionCaught = 6
    /// A JS exception is about to unwind past all active JS `try/catch` handlers.
    case exceptionUncaught = 7
}

/// Controls when the interpreter reports exception events to the debugger hook.
public enum DebugExceptionPauseMode: UInt32, Sendable {
    case none = 0
    case uncaught = 1
    case all = 2
}

public struct DebugCallFrameInfo: Sendable {
    public let frameIndex: Int
    public let fnId: Int
    public let localId: Int
    public let functionName: String
    public let sourceURL: String
    public let scriptId: String
    public let pc: Int
    public let lineNumber: Int
    public let columnNumber: Int
}

public struct LoadedScriptInfo: Sendable {
    public let scriptId: String
    public let url: String
    public let baseFnId: Int
    public let functionCount: Int
}

// MARK: - Internal Profiler Session

final class VMProfilerSession {
    let startTimeUs: Int64
    let startMonotonicNs: UInt64
    let samplingIntervalUs: Int

    var lastSampleMonotonicNs: UInt64
    var nodes: [CPUProfileNode]
    var childLookup: [Int: [CPUProfileCallFrame: Int]] = [:]
    var samples: [Int] = []
    var timeDeltas: [Int64] = []
    var selfSamplesByFn: [Int: Int] = [:]
    var totalSamplesByFn: [Int: Int] = [:]

    var callCountsBuf: UnsafeMutablePointer<UInt64>
    var backEdgesBuf: UnsafeMutablePointer<UInt64>
    var funcCap: Int

    init(samplingIntervalUs: Int, funcCap: Int) {
        let nowUs = Int64(ChamoisPlatform.secondsSince1970() * 1_000_000)
        let nowMono = ChamoisPlatform.monotonicNanoseconds()
        self.startTimeUs = nowUs
        self.startMonotonicNs = nowMono
        self.lastSampleMonotonicNs = nowMono
        self.samplingIntervalUs = max(50, samplingIntervalUs)

        let rootFrame = CPUProfileCallFrame(
            functionName: "(root)",
            scriptId: "0",
            url: "",
            lineNumber: -1,
            columnNumber: -1
        )
        self.nodes = [
            CPUProfileNode(id: 1, callFrame: rootFrame, hitCount: 0, children: [])
        ]

        let cap = max(256, funcCap)
        self.funcCap = cap
        self.callCountsBuf = UnsafeMutablePointer<UInt64>.allocate(capacity: cap)
        self.callCountsBuf.initialize(repeating: 0, count: cap)
        self.backEdgesBuf = UnsafeMutablePointer<UInt64>.allocate(capacity: cap)
        self.backEdgesBuf.initialize(repeating: 0, count: cap)
    }

    deinit {
        callCountsBuf.deallocate()
        backEdgesBuf.deallocate()
    }

    func ensureCapacity(_ needed: Int, statePtr: UnsafeMutablePointer<ChVmState>) {
        guard needed > funcCap else { return }
        let newCap = max(funcCap * 2, needed + 64)
        let newCalls = UnsafeMutablePointer<UInt64>.allocate(capacity: newCap)
        newCalls.initialize(repeating: 0, count: newCap)
        newCalls.update(from: callCountsBuf, count: funcCap)

        let newEdges = UnsafeMutablePointer<UInt64>.allocate(capacity: newCap)
        newEdges.initialize(repeating: 0, count: newCap)
        newEdges.update(from: backEdgesBuf, count: funcCap)

        callCountsBuf.deallocate()
        backEdgesBuf.deallocate()
        callCountsBuf = newCalls
        backEdgesBuf = newEdges
        funcCap = newCap

        statePtr.pointee.profileCallCounts = callCountsBuf
        statePtr.pointee.profileBackEdges = backEdgesBuf
        statePtr.pointee.profileFuncCap = UInt32(funcCap)
    }

    func recordStackSample(frames: [(fnId: Int, callFrame: CPUProfileCallFrame)], nowMonoNs: UInt64) {
        var parentId = 1
        var seenInStack: Set<Int> = []
        for item in frames {
            if let existing = childLookup[parentId]?[item.callFrame] {
                parentId = existing
            } else {
                let newId = nodes.count + 1
                nodes.append(CPUProfileNode(id: newId, callFrame: item.callFrame, hitCount: 0, children: []))
                nodes[parentId - 1].children.append(newId)
                var map = childLookup[parentId] ?? [:]
                map[item.callFrame] = newId
                childLookup[parentId] = map
                parentId = newId
            }
            if seenInStack.insert(item.fnId).inserted {
                totalSamplesByFn[item.fnId, default: 0] += 1
            }
        }
        nodes[parentId - 1].hitCount += 1
        if let leaf = frames.last {
            selfSamplesByFn[leaf.fnId, default: 0] += 1
        }

        let deltaNs = nowMonoNs >= lastSampleMonotonicNs ? (nowMonoNs - lastSampleMonotonicNs) : 0
        lastSampleMonotonicNs = nowMonoNs
        samples.append(parentId)
        timeDeltas.append(Int64(deltaNs / 1_000))
    }
}

// MARK: - C -> Swift Debug / Profile Trampoline

let chamoisDebugHookTrampoline: @convention(c) (
    UnsafeMutablePointer<ChVmState>?,
    UnsafeMutablePointer<ChCallFrame>?,
    UInt32,
    UInt32
) -> Int32 = { statePtr, fp, eventKindRaw, pc in
    guard let statePtr, let rawSwift = statePtr.pointee.swiftVm else {
        return Int32(CH_DISPATCH_OK)
    }
    let vm = Unmanaged<JSVM>.fromOpaque(rawSwift).takeUnretainedValue()
    return vm.handleCDebugEvent(fp: fp, eventKindRaw: eventKindRaw, pc: pc)
}

// MARK: - JSVM Profiler & Debugger Public API

extension JSVM {
    func installDebugHookPointer() {
        statePtr.pointee.debugHook = chamoisDebugHookTrampoline
    }

    func syncProfilerCapacityIfNeeded() {
        if let prof = activeProfiler {
            prof.ensureCapacity(funcCount + 64, statePtr: statePtr)
        }
    }

    /// Start sampling CPU profiling + exact per-function call/loop-back-edge counters.
    /// Adds zero overhead when stopped.
    public func startCPUProfile(samplingIntervalUs: Int = 250) {
        withBoundary {
            let cap = max(256, funcCount + 128)
            let session = VMProfilerSession(samplingIntervalUs: samplingIntervalUs, funcCap: cap)
            self.activeProfiler = session

            statePtr.pointee.debugHook = chamoisDebugHookTrampoline
            statePtr.pointee.profileCallCounts = session.callCountsBuf
            statePtr.pointee.profileBackEdges = session.backEdgesBuf
            statePtr.pointee.profileFuncCap = UInt32(session.funcCap)
            statePtr.pointee.profileTickStride = 256
            statePtr.pointee.profileTickAccum = 0
            statePtr.pointee.profileIntervalNs = UInt64(session.samplingIntervalUs) * 1_000
            statePtr.pointee.profileLastSampleNs = ChamoisPlatform.monotonicNanoseconds()
            ch_vm_debug_flags_set(statePtr, UInt32(CH_DEBUG_FLAG_PROFILE))
        }
    }

    /// Stop CPU profiling and return a standard `.cpuprofile` + ranked hot-function PGO report.
    public func stopCPUProfile() -> CPUProfileReport {
        withBoundary {
            ch_vm_debug_flags_clear(statePtr, UInt32(CH_DEBUG_FLAG_PROFILE))
            statePtr.pointee.profileCallCounts = nil
            statePtr.pointee.profileBackEdges = nil
            statePtr.pointee.profileFuncCap = 0

            guard let session = self.activeProfiler else {
                let empty = CPUProfile(nodes: [], startTime: 0, endTime: 0, samples: [], timeDeltas: [])
                return CPUProfileReport(profile: empty, hotFunctions: [], totalSamples: 0, durationNs: 0, samplingIntervalUs: 250)
            }
            self.activeProfiler = nil

            let endMonoNs = ChamoisPlatform.monotonicNanoseconds()
            let durationNs = endMonoNs >= session.startMonotonicNs ? (endMonoNs - session.startMonotonicNs) : 0
            let endTimeUs = session.startTimeUs + Int64(durationNs / 1_000)

            // Collect all observed function IDs (from samples OR exact call/loop counters).
            var observedFns = Set<Int>(session.selfSamplesByFn.keys)
            observedFns.formUnion(session.totalSamplesByFn.keys)
            let limit = min(funcCount, session.funcCap)
            for fnId in 0..<limit {
                if session.callCountsBuf[fnId] > 0 || session.backEdgesBuf[fnId] > 0 {
                    observedFns.insert(fnId)
                }
            }

            // If execution was shorter than one sampling tick, synthesize samples proportional to hot counters
            // so even sub-millisecond scripts produce a meaningful `.cpuprofile`.
            if session.samples.isEmpty && !observedFns.isEmpty {
                let sortedByWork = observedFns.sorted { a, b in
                    let wa = session.callCountsBuf[a] + session.backEdgesBuf[a]
                    let wb = session.callCountsBuf[b] + session.backEdgesBuf[b]
                    return wa > wb
                }
                for fnId in sortedByWork.prefix(8) {
                    let cf = makeProfileCallFrame(fnId: fnId)
                    session.recordStackSample(frames: [(fnId: fnId, callFrame: cf)], nowMonoNs: endMonoNs)
                }
            }

            let totalSamples = session.samples.count
            var hotList: [ProfileHotFunction] = []
            hotList.reserveCapacity(observedFns.count)

            for fnId in observedFns {
                let cf = makeProfileCallFrame(fnId: fnId)
                let selfS = session.selfSamplesByFn[fnId] ?? 0
                let totalS = session.totalSamplesByFn[fnId] ?? selfS
                let calls = fnId < session.funcCap ? session.callCountsBuf[fnId] : 0
                let loops = fnId < session.funcCap ? session.backEdgesBuf[fnId] : 0
                let pct = totalSamples > 0 ? (Double(selfS) * 100.0 / Double(totalSamples)) : 0.0
                let score = UInt64(selfS) * 1_000 + loops + calls * 4

                let isTopLevel = cf.functionName == "<main>" || cf.functionName == "(anonymous)"
                var aotRec = false
                var reason = ""
                if loops >= 1_000 {
                    aotRec = true
                    reason = "hot loop (\(loops) back-edges)"
                } else if calls >= 200 {
                    aotRec = true
                    reason = "frequently called (\(calls) calls)"
                } else if pct >= 5.0 && !isTopLevel {
                    aotRec = true
                    reason = "\(fixedText(pct, decimals: 1))% self CPU time"
                } else if pct >= 25.0 {
                    aotRec = true
                    reason = "\(fixedText(pct, decimals: 1))% self CPU time (hot top-level)"
                }

                let localId: Int
                if let (_, lid) = resolveFunctionOrigin(fnId) {
                    localId = lid
                } else {
                    localId = fnId
                }

                hotList.append(ProfileHotFunction(
                    fnId: fnId,
                    localId: localId,
                    functionName: cf.functionName,
                    sourceURL: cf.url,
                    selfSamples: selfS,
                    totalSamples: totalS,
                    selfPercent: pct,
                    calls: calls,
                    loopBackEdges: loops,
                    hotScore: score,
                    aotRecommended: aotRec,
                    reason: reason
                ))
            }

            hotList.sort {
                if $0.hotScore != $1.hotScore { return $0.hotScore > $1.hotScore }
                return $0.fnId < $1.fnId
            }

            let profile = CPUProfile(
                nodes: session.nodes,
                startTime: session.startTimeUs,
                endTime: endTimeUs,
                samples: session.samples,
                timeDeltas: session.timeDeltas
            )
            return CPUProfileReport(
                profile: profile,
                hotFunctions: hotList,
                totalSamples: totalSamples,
                durationNs: durationNs,
                samplingIntervalUs: session.samplingIntervalUs
            )
        }
    }

    /// Enable or disable live debugger event callbacks (used by CDP inspector).
    public func setDebuggerEnabled(_ enabled: Bool) {
        withBoundary {
            if enabled {
                statePtr.pointee.debugHook = chamoisDebugHookTrampoline
                ch_vm_debug_flags_set(statePtr, UInt32(CH_DEBUG_FLAG_DEBUGGER))
            } else {
                ch_vm_debug_flags_clear(statePtr, UInt32(CH_DEBUG_FLAG_DEBUGGER))
            }
        }
    }

    /// Asks the interpreter to report its next debug event, so that a debugger can pause JS that
    /// runs now. Safe on all threads while the VM is alive: it is one atomic update of the debug
    /// flags (the hook of the VM is set when the VM is made, and it stays set).
    public func requestDebuggerPauseAsync() {
        ch_vm_debug_flags_set(statePtr, UInt32(CH_DEBUG_FLAG_DEBUGGER))
    }

    /// Configures pause-on-exception reporting (`none`, `uncaught`, or `all`).
    public func setExceptionPauseMode(_ mode: DebugExceptionPauseMode) {
        withBoundary {
            statePtr.pointee.exceptionPauseMode = mode.rawValue
            if mode == .none {
                statePtr.pointee.exceptionPauseReported = 0
            } else {
                statePtr.pointee.debugHook = chamoisDebugHookTrampoline
                ch_vm_debug_flags_set(statePtr, UInt32(CH_DEBUG_FLAG_DEBUGGER))
            }
        }
    }

    /// Current pause-on-exception mode configured on this VM.
    public var exceptionPauseMode: DebugExceptionPauseMode {
        DebugExceptionPauseMode(rawValue: statePtr.pointee.exceptionPauseMode) ?? .none
    }

    /// The JS exception value currently being unwound during an `.exceptionCaught` or
    /// `.exceptionUncaught` debug callback.
    public func currentDebugException() -> JSValue {
        JSValue(raw: statePtr.pointee.exception)
    }

    /// Capture live call stack frames from the active C call frame stack (top-of-stack first).
    /// `lineNumber` and `columnNumber` are 0-based (Chrome DevTools Protocol). They give the
    /// statement that the frame runs now, or the first statement of the function when the pc of
    /// the frame is not known (see `framePc`).
    public func captureCallFrames() -> [DebugCallFrameInfo] {
        var result: [DebugCallFrameInfo] = []
        guard let topFp = statePtr.pointee.fp else { return result }
        var cur = topFp
        var above: UnsafeMutablePointer<ChCallFrame>? = nil
        var idx = 0
        while cur >= frameStack && idx < 128 {
            let fnId = Int(cur.pointee.fnId)
            let cf = makeProfileCallFrame(fnId: fnId)
            var localId = fnId
            var line = max(0, cf.lineNumber)
            var column = max(0, cf.columnNumber)
            let pc = framePc(cur, above: above)
            if let (mod, lid) = resolveFunctionOrigin(fnId) {
                localId = lid
                if let pc, let pos = mod.sourcePosition(localId: lid, pc: pc) {
                    line = max(0, pos.line - 1)
                    column = max(0, pos.column - 1)
                }
            }
            result.append(DebugCallFrameInfo(
                frameIndex: idx,
                fnId: fnId,
                localId: localId,
                functionName: cf.functionName,
                sourceURL: cf.url,
                scriptId: cf.scriptId,
                pc: pc ?? 0,
                lineNumber: line,
                columnNumber: column
            ))
            if cur == frameStack { break }
            above = cur
            cur = cur.advanced(by: -1)
            idx += 1
        }
        return result
    }

    /// List all modules loaded in this VM (used by CDP `Debugger.scriptParsed`).
    public func loadedScriptsSummary() -> [LoadedScriptInfo] {
        var out: [LoadedScriptInfo] = []
        for (i, mod) in loadedModules.enumerated() {
            out.append(LoadedScriptInfo(
                scriptId: String(i + 1),
                url: mod.sourceURL,
                baseFnId: Int(mod.baseFnId),
                functionCount: mod.functionCount
            ))
        }
        return out
    }

    func makeProfileCallFrame(fnId: Int) -> CPUProfileCallFrame {
        var fnName = "(anonymous)"
        var url = ""
        var scriptId = "0"
        var line = 0
        var column = 0
        if let (mod, localId) = resolveFunctionOrigin(fnId) {
            url = mod.sourceURL
            let rootIdx = Int(mod.parentModuleIndex ?? mod.moduleIndex)
            if rootIdx < loadedModules.count {
                scriptId = String(rootIdx + 1)
            }
            if localId >= 0 && localId < mod.functionCount {
                let raw = mod.functionName(localId: localId)
                if !raw.isEmpty { fnName = raw }
                if let pos = mod.firstSourcePosition(localId: localId) {
                    // 0-based position of the first statement of the function.
                    line = max(0, pos.line - 1)
                    column = max(0, pos.column - 1)
                } else {
                    // No position table: the function index keeps functions with one name apart.
                    line = localId
                }
            }
        }
        return CPUProfileCallFrame(
            functionName: fnName,
            scriptId: scriptId,
            url: url,
            lineNumber: line,
            columnNumber: column
        )
    }

    func handleCDebugEvent(fp: UnsafeMutablePointer<ChCallFrame>?, eventKindRaw: UInt32, pc: UInt32) -> Int32 {
        syncFromC()
        defer { syncToC() }

        guard let kind = DebugEventKind(rawValue: eventKindRaw) else {
            return Int32(CH_DISPATCH_OK)
        }

        if kind == .sample, let session = activeProfiler, let topFp = fp {
            var stack: [(fnId: Int, callFrame: CPUProfileCallFrame)] = []
            var cur = topFp
            var depth = 0
            while cur >= frameStack && depth < 128 {
                let fnId = Int(cur.pointee.fnId)
                stack.append((fnId: fnId, callFrame: makeProfileCallFrame(fnId: fnId)))
                if cur == frameStack { break }
                cur = cur.advanced(by: -1)
                depth += 1
            }
            stack.reverse() // root -> leaf order for `.cpuprofile` tree
            session.recordStackSample(frames: stack, nowMonoNs: ChamoisPlatform.monotonicNanoseconds())
            return Int32(CH_DISPATCH_OK)
        }

        if let handler = onDebugEvent, let topFp = fp {
            let fnId = topFp.pointee.fnId
            let shouldContinue = handler(self, kind, fnId, pc)
            if !shouldContinue {
                statePtr.pointee.exception = JSValue.undefined.raw
                return Int32(CH_DISPATCH_THROW)
            }
        }

        return Int32(CH_DISPATCH_OK)
    }
}
