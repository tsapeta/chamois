import CChamoisABI
import ChamoisCore

// Source positions of running code: `Error.stack`, the CPU profiler, and the debugger read them
// from the `SourcePositionTable` of each function (see ChamoisCore/SourcePositions.swift).

extension LoadedModule {
    /// Runs `body` with the encoded `SourcePositionTable` of the function at `localId`. Returns
    /// nil when the module has no positions for the function (for example a `.chbc` file without
    /// a debug section).
    func withFunctionPositions<R>(localId: Int, _ body: (UnsafeRawBufferPointer) -> R?) -> R? {
        guard localId >= 0 && localId < functionCount else { return nil }
        switch backing {
        case .bytecode(let mod, _):
            let positions = mod.functions[localId].positions
            if positions.isEmpty { return nil }
            return positions.withUnsafeBytes { body($0) }
        case .mapped(let img):
            guard let bytes = img.functionPositions(at: localId) else { return nil }
            return body(bytes)
        }
    }

    /// True when the module has source positions for its functions.
    var hasSourcePositions: Bool {
        switch backing {
        case .bytecode(let mod, _): return mod.functions.contains { !$0.positions.isEmpty }
        case .mapped(let img): return img.hasSourcePositions
        }
    }

    /// The code address of the instruction at `pc` of the function at `localId` (see
    /// `BytecodeModule.codeWordOffsets`).
    func codeAddress(localId: Int, pc: Int) -> Int? {
        guard localId >= 0 && localId < functionCount else { return nil }
        switch backing {
        case .bytecode:
            guard localId < codeWordOffsets.count else { return nil }
            return Int(codeWordOffsets[localId]) + pc
        case .mapped(let img):
            return Int(img.funcDesc(at: localId).codeWordOffset) + pc
        }
    }

    /// The position of the statement that the instruction at `pc` belongs to.
    func sourcePosition(localId: Int, pc: Int) -> SourcePosition? {
        withFunctionPositions(localId: localId) { SourcePositionTable.lookup($0, pc: pc) }
    }

    /// The position of the first statement of the function at `localId`.
    func firstSourcePosition(localId: Int) -> SourcePosition? {
        withFunctionPositions(localId: localId) { SourcePositionTable.first($0) }
    }

    /// The pc of the first statement on the 1-based `line` in the function at `localId`.
    func firstPc(localId: Int, onLine line: Int) -> Int? {
        withFunctionPositions(localId: localId) { SourcePositionTable.firstPc($0, onLine: line) }
    }
}

extension JSVM {
    /// The index of the instruction that `frame` runs now, in the code of its function, or nil
    /// when it is not known. `above` is the frame that `frame` called (nil for the top frame).
    ///
    /// The interpreter increments ip when it reads an instruction, so the ip of a frame is one or
    /// more words past the start of its instruction, and `ip - 1` is in that instruction. The ip
    /// of the top frame is `ChVmState.curIp` (the interpreter stores it before each slow call);
    /// the ip of a lower frame is the `savedIp` of the frame above it. Frames that run AOT or JIT
    /// code have no ip. An ip outside the code of the function is ignored.
    // @ref LLP 0001#source-positions-and-debugger-markers -- `ip - 1` is in the running instruction only while slow calls sync curIp
    func framePc(_ frame: UnsafeMutablePointer<ChCallFrame>, above: UnsafeMutablePointer<ChCallFrame>?) -> Int? {
        let fnId = Int(frame.pointee.fnId)
        guard fnId >= 0 && fnId < funcCount else { return nil }
        let ip: UnsafePointer<UInt32>?
        if let above {
            ip = above.pointee.savedIp
        } else {
            ip = statePtr.pointee.curIp
        }
        let fm = funcMetaPtr[fnId]
        guard let ip, let code = fm.code else { return nil }
        let words = code.distance(to: ip)
        guard words >= 1 && words <= Int(fm.codeLen) else { return nil }
        return words - 1
    }

    /// The source position of the statement that `frame` runs now, or nil when it is not known
    /// (no position table, or a frame that runs AOT or JIT code).
    func frameSourcePosition(_ frame: UnsafeMutablePointer<ChCallFrame>, above: UnsafeMutablePointer<ChCallFrame>?) -> SourcePosition? {
        guard let pc = framePc(frame, above: above),
              let (mod, localId) = resolveFunctionOrigin(Int(frame.pointee.fnId)) else { return nil }
        return mod.sourcePosition(localId: localId, pc: pc)
    }

    /// The source position of the first statement of the function `fnId`.
    func functionSourcePosition(fnId: Int) -> SourcePosition? {
        guard let (mod, localId) = resolveFunctionOrigin(fnId) else { return nil }
        return mod.firstSourcePosition(localId: localId)
    }

    /// The position of the JS statement that runs now (the top JS frame), for hosts and tests.
    public func currentSourcePosition() -> SourcePosition? {
        withBoundary {
            guard let top = statePtr.pointee.fp else { return nil }
            return frameSourcePosition(top, above: nil)
        }
    }
}

// MARK: - Debugger support

/// A place where a debugger can stop: the start of a statement.
public struct BreakpointLocation: Sendable, Hashable {
    /// The script id that `loadedScriptsSummary()` and `captureCallFrames()` report.
    public let scriptId: String
    public let url: String
    /// The function id that the module gives the function (`LoadedModule.baseFnId` + local id).
    /// A function of a file-mapped module gets a different id when it first runs, so compare
    /// this value with `JSVM.debugCanonicalFunctionId(_:)` of the id that a debug event reports.
    public let fnId: Int
    /// The pc that the source position table has for the statement.
    public let pc: Int
    /// 0-based line and column (Chrome DevTools Protocol).
    public let lineNumber: Int
    public let columnNumber: Int
    /// True when the code has a debugger marker at `pc` (the module was compiled with debug
    /// statements). The interpreter then reports a `.statement` event for this function and `pc`
    /// each time the statement starts. False: only `.call` and `.loop` events come from this code.
    public let hasStatementMarker: Bool
}

extension JSVM {
    /// The number of JS call frames that are active now.
    public var debugFrameDepth: Int {
        guard let top = statePtr.pointee.fp, top >= frameStack else { return 0 }
        return frameStack.distance(to: top) + 1
    }

    /// The function id that the module of a function gives it (`LoadedModule.baseFnId` + local
    /// id), from the function id of a debug event or a call frame. The two ids are equal for
    /// modules that were compiled in memory. `BreakpointLocation.fnId` has this form.
    public func debugCanonicalFunctionId(_ fnId: UInt32) -> UInt32 {
        guard let (mod, localId) = resolveFunctionOrigin(fnId) else { return fnId }
        return mod.baseFnId &+ UInt32(localId)
    }

    /// The instruction at `pc` of a function, before the interpreter prepares its code. The
    /// function table has a stub for a function that did not run yet, so the instruction comes
    /// from the module. Superinstruction fusion does not change a `CH_OP_NOP`.
    func debugCodeWord(mod: LoadedModule, localId: Int, pc: Int) -> UInt32? {
        guard localId >= 0, localId < mod.functionCount, pc >= 0 else { return nil }
        switch mod.backing {
        case .mapped(let img):
            let d = img.funcDesc(at: localId)
            return pc < Int(d.codeLen) ? img.codePointer(for: d)[pc] : nil
        case .bytecode:
            if localId < mod.pendingBytecodeCode.count, !mod.pendingBytecodeCode[localId].isEmpty {
                let code = mod.pendingBytecodeCode[localId]
                return pc < code.count ? code[pc] : nil
            }
            guard let dense = resolveDenseFnId(mod.baseFnId &+ UInt32(localId)) else { return nil }
            let fm = funcMetaPtr[Int(dense)]
            guard let code = fm.code, code != chamois_interp_prep_stub_ptr(), pc < Int(fm.codeLen) else { return nil }
            return code[pc]
        }
    }

    /// True when the code of the function has a debugger marker at each statement (its module
    /// was compiled with debug statements). `fnId` is the function id of a debug event.
    public func debugFunctionHasStatementMarkers(fnId: UInt32) -> Bool {
        guard let (mod, localId) = resolveFunctionOrigin(fnId) else { return false }
        let marker = UInt32(CH_NOP_STATEMENT) << 8
        var pc = 0
        while let w = debugCodeWord(mod: mod, localId: localId, pc: pc) {
            if (w & 0xFFFF) == marker { return true }
            pc += 1
        }
        return false
    }

    /// The number of modules that this VM has loaded.
    public var loadedModuleCount: Int {
        loadedModules.count
    }

    /// True when two script URLs name the same script. A debugger client can use a `file://` URL
    /// or an absolute path for a module that was loaded with a relative path, so one URL can be
    /// the end of the other one, from a `/`. `.` and `..` parts are resolved first; `..` parts at
    /// the start of a relative path are ignored.
    public static func scriptURLMatches(_ a: String, _ b: String) -> Bool {
        if a == b { return !a.isEmpty }
        func path(_ url: String) -> String {
            var p = Substring(url)
            if p.hasPrefix("file://") { p = p.dropFirst("file://".count) }
            guard p.contains("./") else { return String(p) }
            let isAbsolute = p.hasPrefix("/")
            var parts: [Substring] = []
            for part in p.split(separator: "/", omittingEmptySubsequences: true) {
                if part == "." { continue }
                if part == ".." {
                    if !parts.isEmpty { parts.removeLast() }
                    continue
                }
                parts.append(part)
            }
            return (isAbsolute ? "/" : "") + parts.joined(separator: "/")
        }
        let pa = path(a), pb = path(b)
        if pa.isEmpty || pb.isEmpty { return false }
        return pa == pb || pa.hasSuffix("/" + pb) || pb.hasSuffix("/" + pa)
    }

    /// Finds where a breakpoint on the 0-based `lineNumber` stops, in each loaded module whose
    /// URL matches `url` (see `scriptURLMatches`). When no statement starts on the line, the breakpoint
    /// moves down to the next line that has one, at most `maxLineSlide` lines. The location is
    /// the statement with the lowest column on that line. Modules without source positions give
    /// no location.
    public func resolveBreakpointLocations(url: String, lineNumber: Int, maxLineSlide: Int = 64) -> [BreakpointLocation] {
        withBoundary {
            let wantedLine = lineNumber + 1
            let prepStub = chamois_interp_prep_stub_ptr()
            // 1. Lazily compile only the deferred function covering `wantedLine` (or, if none
            // covers it directly, the single earliest deferred function within `maxLineSlide`).
            let initialModCount = loadedModules.count
            for modIdx in 0..<initialModCount {
                let mod = loadedModules[modIdx]
                guard Self.scriptURLMatches(mod.sourceURL, url) else { continue }
                guard case .bytecode(let bc, _) = mod.backing, bc.lazySource != nil else { continue }
                var exactMatch: Int? = nil
                var slideMatch: (localId: Int, startLine: UInt32)? = nil
                for localId in 0..<mod.functionCount {
                    guard let ld = bc.functions[localId].lazyDesc else { continue }
                    if Int(ld.startLine) <= wantedLine && Int(ld.endLine) >= wantedLine {
                        exactMatch = localId
                        break
                    }
                    if Int(ld.startLine) > wantedLine && Int(ld.startLine) <= wantedLine + maxLineSlide {
                        if slideMatch == nil || ld.startLine < slideMatch!.startLine {
                            slideMatch = (localId, ld.startLine)
                        }
                    }
                }
                if let targetLocal = exactMatch ?? slideMatch?.localId {
                    let denseIdx = Int(mod.baseFnId &+ UInt32(targetLocal))
                    if denseIdx < funcCount && funcMetaPtr[denseIdx].code == prepStub {
                        try? prepareFunctionLocked(fnId: UInt32(denseIdx), warm: true)
                    }
                }
            }

            // 2. Group each lazily compiled child module with its parent script so each logical
            // script resolves to a single closest breakpoint location.
            var rootOrder: [Int] = []
            var rootMembers: [Int: [LoadedModule]] = [:]
            for (modIdx, mod) in loadedModules.enumerated() {
                guard Self.scriptURLMatches(mod.sourceURL, url) else { continue }
                let rootIdx = Int(mod.parentModuleIndex ?? UInt32(modIdx))
                if rootMembers[rootIdx] == nil {
                    rootOrder.append(rootIdx)
                }
                rootMembers[rootIdx, default: []].append(mod)
            }

            var out: [BreakpointLocation] = []
            for rootIdx in rootOrder {
                guard let members = rootMembers[rootIdx] else { continue }
                var best: (line: Int, column: Int, mod: LoadedModule, localId: Int, pc: Int)?
                for mod in members {
                    for localId in 0..<mod.functionCount {
                        _ = mod.withFunctionPositions(localId: localId) { bytes -> Bool? in
                            SourcePositionTable.forEach(bytes) { entry in
                                let line = Int(entry.line)
                                let column = Int(entry.column)
                                guard line >= wantedLine && line <= wantedLine + maxLineSlide else { return true }
                                if let b = best, (b.line, b.column) <= (line, column) { return true }
                                best = (line, column, mod, localId, Int(entry.pc))
                                return true
                            }
                            return nil
                        }
                    }
                }
                guard let b = best else { continue }
                let fnId = Int(b.mod.baseFnId &+ UInt32(b.localId))
                // CH_OP_NOP is opcode 0. Operand A (bits 8..<16) holds the marker kind.
                let hasMarker = debugCodeWord(mod: b.mod, localId: b.localId, pc: b.pc)
                    .map { ($0 & 0xFFFF) == (UInt32(CH_NOP_STATEMENT) << 8) } ?? false
                out.append(BreakpointLocation(
                    scriptId: String(rootIdx + 1),
                    url: loadedModules[rootIdx].sourceURL,
                    fnId: fnId,
                    pc: b.pc,
                    lineNumber: max(0, b.line - 1),
                    columnNumber: max(0, b.column - 1),
                    hasStatementMarker: hasMarker
                ))
            }
            return out
        }
    }
}
