import CChamoisABI
@_spi(ChamoisInternal) import ChamoisCore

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

    /// Runs `body` with the encoded `DebugScopeTable` of the function at `localId`. Returns nil
    /// when the module has no debug local metadata (for example production builds or stripped
    /// `.chbc` files).
    func withFunctionDebugLocals<R>(localId: Int, _ body: (UnsafeRawBufferPointer) -> R?) -> R? {
        guard localId >= 0 && localId < functionCount else { return nil }
        switch backing {
        case .bytecode(let mod, _):
            let data = mod.functions[localId].debugLocals
            if data.isEmpty { return nil }
            return data.withUnsafeBytes { body($0) }
        case .mapped(let img):
            guard let bytes = img.functionDebugLocals(at: localId) else { return nil }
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
            if !img.isCompactCode {
                return Int(img.funcDesc(at: localId).codeWordOffset) + pc
            }
            if codeWordOffsets.isEmpty {
                codeWordOffsets = img.computeLogicalCodeWordOffsets()
            }
            guard localId < codeWordOffsets.count else { return nil }
            return Int(codeWordOffsets[localId]) + pc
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
    /// code have no ip. A frame that started in the cold tier keeps its ip in the raw code of the
    /// file-mapped module after its function becomes warm (`rawCodePc`). An ip outside the two
    /// is ignored.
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
        var words = code.distance(to: ip)
        if words < 0 || words > Int(fm.codeLen) {
            guard let rawWords = rawCodePc(fnId: fnId, ip: ip) else { return nil }
            words = rawWords
        }
        guard words >= 1 else { return nil }
        return words - 1
    }

    /// True when `frame` runs the step function of an `async` function for the first time. Then the frame
    /// below is always the function that makes the promise: it is the only caller that gives no arguments.
    ///
    /// Only a step function starts with an `ENTER_TRY` whose handler reads `__ch_async_reject`.
    // @ref LLP 0007#resumable-functions -- the layout of a step function
    func isFirstAsyncStep(_ frame: UnsafeMutablePointer<ChCallFrame>) -> Bool {
        let fnId = Int(frame.pointee.fnId)
        guard frame.pointee.argc == 0, fnId >= 0 && fnId < funcCount, funcMetaPtr[fnId].numParams == 2,
              let (mod, localId) = resolveFunctionOrigin(fnId),
              let start = debugCodeWord(mod: mod, localId: localId, pc: 0),
              start & 0xFF == UInt32(CH_OP_ENTER_TRY.rawValue) else { return false }
        let handler = 1 + (Int(Int32(bitPattern: start)) >> 16)
        guard let read = debugCodeWord(mod: mod, localId: localId, pc: handler),
              read & 0xFF == UInt32(CH_OP_GET_GLOBAL.rawValue),
              let name = debugCodeWord(mod: mod, localId: localId, pc: handler + 1) else { return false }
        let localAtom = Int(name & 0xFFFF)
        return localAtom < mod.atomCount && resolveModuleAtomLocked(mod, localAtomId: localAtom) == atom(.asyncReject)
    }

    /// The index of `ip` in the raw code of the function `fnId` in its file-mapped module, or nil
    /// when the function has no such code or `ip` is not in it (the end of the code is in it).
    ///
    /// A function that becomes warm gets a writable copy of its code, but a frame that is already
    /// active keeps its ip in the raw code (`ch_ip_in_code` in `Dispatch.c`). The copy has the
    /// same length and the same instruction starts, so the index is valid for the two.
    func rawCodePc(fnId: Int, ip: UnsafePointer<UInt32>) -> Int? {
        guard fnId >= 0, let (mod, localId) = resolveFunctionCode(UInt32(truncatingIfNeeded: fnId)),
              case .mapped(let img) = mod.backing,
              localId >= 0 && localId < mod.functionCount else { return nil }
        let d = img.funcDesc(at: localId)
        let basePtr: UnsafePointer<UInt32>
        if img.isCompactCode {
            guard let coldPtr = mod.coldDecodedCode[localId] else { return nil }
            basePtr = coldPtr
        } else {
            basePtr = img.codePointer(for: d)
        }
        let words = basePtr.distance(to: ip)
        guard words >= 0 && words <= Int(d.codeLen) else { return nil }
        return words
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
            guard pc < Int(d.codeLen) else { return nil }
            if !img.isCompactCode {
                return img.codePointer(for: d)[pc]
            }
            if let coldPtr = mod.coldDecodedCode[localId] {
                return coldPtr[pc]
            }
            var tmp = [UInt32](repeating: 0, count: Int(d.codeLen))
            guard tmp.withUnsafeMutableBufferPointer({ img.decodeFunctionCode(for: d, into: $0.baseAddress!) }) else {
                return nil
            }
            return tmp[pc]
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
            guard p.containsText("./") else { return String(p) }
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

// MARK: - Live Call-Frame Scope Inspection & Write-Back

/// A live variable binding captured from an active JS call frame for debugger inspection
/// (`Debugger.paused` `scopeChain`, `Runtime.getProperties`, `Debugger.evaluateOnCallFrame`).
public struct DebugScopeVariable: Sendable {
    public enum Storage: Sendable, Hashable {
        case localReg(UInt8)
        case boxedLocalReg(UInt8)
        case spilledLocal(envReg: UInt8, slot: UInt32)
        case upvalue(index: UInt16, isBoxed: Bool)
    }

    public let name: String
    public let value: JSValue
    public let isConst: Bool
    public let isUninitialized: Bool
    public let storage: Storage
}

/// Snapshot of a paused call frame's `this` binding, active local variables, and closure upvalues.
public struct DebugFrameScope: Sendable {
    public let frameIndex: Int
    public let isStrict: Bool
    public let isTopLevel: Bool
    public let thisValue: JSValue
    public let locals: [DebugScopeVariable]
    public let closureVars: [DebugScopeVariable]
}

extension JSVM {
    private func framePointer(at frameIndex: Int) -> (frame: UnsafeMutablePointer<ChCallFrame>, above: UnsafeMutablePointer<ChCallFrame>?)? {
        guard frameIndex >= 0, let topFp = statePtr.pointee.fp, topFp >= frameStack else { return nil }
        var cur = topFp
        var above: UnsafeMutablePointer<ChCallFrame>? = nil
        var idx = 0
        while idx < frameIndex {
            if cur == frameStack { return nil }
            above = cur
            cur = cur.advanced(by: -1)
            idx += 1
        }
        return (cur, above)
    }

    private func readUpvalCellValue(_ cellVal: JSValue) -> (value: JSValue, isUninitialized: Bool)? {
        guard cellVal.isCell, let cellPtr = cellVal.asPtr, !cellPtr.isNull else { return nil }
        let raw = heap.rawPtr(cellPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_UPVAL_CELL else { return nil }
        let cell = raw.load(as: ChUpvalCell.self)
        if cell.slot == CH_SV_EMPTY {
            return (.undefined, true)
        }
        return (heap.unpackSmallValue(SmallValue(raw: cell.slot)), false)
    }

    private func readSpilledLocalCell(_ cur: UnsafeMutablePointer<ChCallFrame>, envReg: UInt8, numRegs: Int, spillSlot: UInt32) -> JSValue? {
        guard Int(envReg) < numRegs, let regs = cur.pointee.regs else { return nil }
        let envVal = JSValue(raw: regs[Int(envReg)])
        guard envVal.isObject, let arrPtr = envVal.asPtr, !arrPtr.isNull else { return nil }
        let arrRaw = heap.rawPtr(arrPtr)
        let arrHdr = arrRaw.load(as: ChCellHeader.self)
        guard UInt32(arrHdr.kind) == CH_CELL_ARRAY else { return nil }
        let arrCell = arrRaw.load(as: ChArrayCell.self)
        guard arrCell.storage != 0 else { return nil }
        let stRaw = heap.rawPtr(HeapPtr32(unchecked: arrCell.storage))
        let stHdr = stRaw.load(as: ChCellHeader.self)
        guard UInt32(stHdr.kind) == CH_CELL_SV_ARRAY else { return nil }
        let stCell = stRaw.load(as: ChSmallValueArrayCell.self)
        guard spillSlot < stCell.len else { return nil }
        let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        return heap.unpackSmallValue(SmallValue(raw: slots[Int(spillSlot)]))
    }

    private func writeUpvalCellLocked(_ cellPtr: HeapPtr32, value: JSValue) throws {
        let mark = pushTempRoot(.cell(cellPtr))
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
        guard let livePtr = tempRoot(at: mark).asPtr, !livePtr.isNull else { return }
        let raw = heap.rawPtr(livePtr)
        raw.assumingMemoryBound(to: ChUpvalCell.self).pointee.slot = sv.raw
        heap.writeBarrier(container: livePtr.raw, stored: sv)
    }

    /// Captures the live `this` value, in-scope local variables, and closure upvalues of the active
    /// call frame at `frameIndex` (0 = top of stack). Returns `nil` if no frame exists at that index.
    public func captureFrameScope(frameIndex: Int) -> DebugFrameScope? {
        withBoundary {
            guard let (cur, above) = framePointer(at: frameIndex) else { return nil }
            let fnId = Int(cur.pointee.fnId)
            guard fnId >= 0 && fnId < funcCount else { return nil }
            let fm = funcMetaPtr[fnId]
            let isStrict = (fm.pad0 & UInt8(CH_FUNC_FLAG_STRICT)) != 0
            let isTopLevel = (fm.pad0 & UInt8(CH_FUNC_FLAG_TOP_LEVEL)) != 0
            let numRegs = Int(fm.numRegs)
            let pc = framePc(cur, above: above) ?? 0

            let decoded: (locals: [DebugScopeTable.LocalEntry], upvalues: [DebugScopeTable.UpvalEntry])?
            if let (mod, localId) = resolveFunctionOrigin(fnId) {
                decoded = mod.withFunctionDebugLocals(localId: localId) { DebugScopeTable.decode($0) }
            } else {
                decoded = nil
            }

            var resolvedThis: JSValue? = nil
            var locals: [DebugScopeVariable] = []
            var localIndexByName: [String: Int] = [:]

            if let table = decoded, let regs = cur.pointee.regs {
                for entry in table.locals {
                    guard Int(entry.startPc) <= pc && pc < Int(entry.endPc) else { continue }
                    guard Int(entry.reg) < numRegs else { continue }
                    if (cur.pointee.pad & UInt32(CH_FRAME_LIVE_MASK_FLAG)) != 0 {
                        let rIdx = Int(entry.reg)
                        guard rIdx < 31 && (cur.pointee.pad & (1 &<< rIdx)) != 0 else { continue }
                    }
                    let isBoxed = (entry.flags & DebugScopeTable.flagBoxed) != 0
                    let isSpilled = (entry.flags & DebugScopeTable.flagSpilled) != 0
                    let isConst = (entry.flags & DebugScopeTable.flagConst) != 0

                    let val: JSValue
                    let isUninit: Bool
                    let storage: DebugScopeVariable.Storage

                    if isSpilled {
                        storage = .spilledLocal(envReg: entry.reg, slot: entry.spillSlot)
                        if let cellVal = readSpilledLocalCell(cur, envReg: entry.reg, numRegs: numRegs, spillSlot: entry.spillSlot) {
                            if let unwrapped = readUpvalCellValue(cellVal) {
                                val = unwrapped.value
                                isUninit = unwrapped.isUninitialized
                            } else {
                                val = cellVal.isEmpty ? .undefined : cellVal
                                isUninit = cellVal.isEmpty
                            }
                        } else {
                            val = .undefined
                            isUninit = true
                        }
                    } else if isBoxed {
                        storage = .boxedLocalReg(entry.reg)
                        let rawSlot = JSValue(raw: regs[Int(entry.reg)])
                        if let unwrapped = readUpvalCellValue(rawSlot) {
                            val = unwrapped.value
                            isUninit = unwrapped.isUninitialized
                        } else if rawSlot.isEmpty {
                            val = .undefined
                            isUninit = true
                        } else {
                            // Boxed parameter before prologue `NEW_CELL` runs (e.g. PC 0).
                            val = rawSlot
                            isUninit = false
                        }
                    } else {
                        storage = .localReg(entry.reg)
                        let rawSlot = JSValue(raw: regs[Int(entry.reg)])
                        if rawSlot.isEmpty {
                            val = .undefined
                            isUninit = true
                        } else {
                            val = rawSlot
                            isUninit = false
                        }
                    }

                    if entry.name == "__ch_this" {
                        resolvedThis = isUninit ? .undefined : val
                        continue
                    }

                    let v = DebugScopeVariable(
                        name: entry.name,
                        value: val,
                        isConst: isConst,
                        isUninitialized: isUninit,
                        storage: storage
                    )
                    if let existingIdx = localIndexByName[entry.name] {
                        locals[existingIdx] = v
                    } else {
                        localIndexByName[entry.name] = locals.count
                        locals.append(v)
                    }
                }
            }

            var closureVars: [DebugScopeVariable] = []
            if let table = decoded, !table.upvalues.isEmpty {
                let clOff = cur.pointee.closure
                if clOff != 0 {
                    let clRaw = heap.rawPtr(HeapPtr32(unchecked: clOff))
                    let clHdr = clRaw.load(as: ChCellHeader.self)
                    if UInt32(clHdr.kind) == CH_CELL_CLOSURE {
                        let uvCount = Int(clHdr.aux)
                        let uvSlots = clRaw.advanced(by: MemoryLayout<ChClosureCell>.stride).assumingMemoryBound(to: UInt32.self)
                        for u in table.upvalues {
                            let idx = Int(u.index)
                            guard idx < uvCount else { continue }
                            let isBoxed = (u.flags & DebugScopeTable.flagBoxed) != 0
                            let isConst = (u.flags & DebugScopeTable.flagConst) != 0
                            let sv = SmallValue(raw: uvSlots[idx])
                            let rawUv = heap.unpackSmallValue(sv)

                            let val: JSValue
                            let isUninit: Bool
                            if isBoxed, let unwrapped = readUpvalCellValue(rawUv) {
                                val = unwrapped.value
                                isUninit = unwrapped.isUninitialized
                            } else if sv.raw == CH_SV_EMPTY || rawUv.isEmpty {
                                val = .undefined
                                isUninit = true
                            } else {
                                val = rawUv
                                isUninit = false
                            }

                            if u.name == "__ch_this" {
                                if resolvedThis == nil {
                                    resolvedThis = isUninit ? .undefined : val
                                }
                                continue
                            }

                            closureVars.append(DebugScopeVariable(
                                name: u.name,
                                value: val,
                                isConst: isConst,
                                isUninitialized: isUninit,
                                storage: .upvalue(index: u.index, isBoxed: isBoxed)
                            ))
                        }
                    }
                }
            }

            let finalThis: JSValue
            if let t = resolvedThis {
                finalThis = t
            } else {
                let rawThis = JSValue(raw: cur.pointee.thisVal)
                if rawThis.isEmpty {
                    finalThis = .undefined
                } else if !isStrict && !isTopLevel && (rawThis.isUndefined || rawThis.isNull) {
                    finalThis = .object(globalObject)
                } else {
                    finalThis = rawThis
                }
            }

            return DebugFrameScope(
                frameIndex: frameIndex,
                isStrict: isStrict,
                isTopLevel: isTopLevel,
                thisValue: finalThis,
                locals: locals,
                closureVars: closureVars
            )
        }
    }

    /// Writes a new value back into a live mutable variable binding of the paused call frame at
    /// `frameIndex` (used by `Debugger.evaluateOnCallFrame` after expression evaluation).
    public func writeFrameVariable(frameIndex: Int, variable: DebugScopeVariable, value: JSValue) throws {
        try withBoundary {
            guard !variable.isConst else { return }
            guard let (cur, _) = framePointer(at: frameIndex) else { return }
            let fnId = Int(cur.pointee.fnId)
            guard fnId >= 0 && fnId < funcCount else { return }
            let numRegs = Int(funcMetaPtr[fnId].numRegs)

            switch variable.storage {
            case .localReg(let reg):
                guard Int(reg) < numRegs, let regs = cur.pointee.regs else { return }
                regs[Int(reg)] = value.raw

            case .boxedLocalReg(let reg):
                guard Int(reg) < numRegs, let regs = cur.pointee.regs else { return }
                let rawSlot = JSValue(raw: regs[Int(reg)])
                if rawSlot.isCell, let cellPtr = rawSlot.asPtr, !cellPtr.isNull,
                   UInt32(heap.rawPtr(cellPtr).load(as: ChCellHeader.self).kind) == CH_CELL_UPVAL_CELL {
                    try writeUpvalCellLocked(cellPtr, value: value)
                } else {
                    regs[Int(reg)] = value.raw
                }

            case .spilledLocal(let envReg, let spillSlot):
                guard let cellVal = readSpilledLocalCell(cur, envReg: envReg, numRegs: numRegs, spillSlot: spillSlot),
                      cellVal.isCell, let cellPtr = cellVal.asPtr, !cellPtr.isNull,
                      UInt32(heap.rawPtr(cellPtr).load(as: ChCellHeader.self).kind) == CH_CELL_UPVAL_CELL else {
                    return
                }
                try writeUpvalCellLocked(cellPtr, value: value)

            case .upvalue(let index, let isBoxed):
                let clOff = cur.pointee.closure
                guard clOff != 0 else { return }
                let clPtr = HeapPtr32(unchecked: clOff)
                let clRaw = heap.rawPtr(clPtr)
                let clHdr = clRaw.load(as: ChCellHeader.self)
                guard UInt32(clHdr.kind) == CH_CELL_CLOSURE, Int(index) < Int(clHdr.aux) else { return }
                let uvSlots = clRaw.advanced(by: MemoryLayout<ChClosureCell>.stride).assumingMemoryBound(to: UInt32.self)
                if isBoxed {
                    let uvVal = heap.unpackSmallValue(SmallValue(raw: uvSlots[Int(index)]))
                    guard uvVal.isCell, let cellPtr = uvVal.asPtr, !cellPtr.isNull,
                          UInt32(heap.rawPtr(cellPtr).load(as: ChCellHeader.self).kind) == CH_CELL_UPVAL_CELL else {
                        return
                    }
                    try writeUpvalCellLocked(cellPtr, value: value)
                } else {
                    let mark = pushTempRoot(.closure(clPtr))
                    let valIdx = pushTempRoot(value)
                    defer { popTempRoots(to: mark) }
                    let sv = try heap.packSmallValue(tempRoot(at: valIdx), roots: self)
                    guard let liveClPtr = tempRoot(at: mark).asPtr, !liveClPtr.isNull else { return }
                    let liveRaw = heap.rawPtr(liveClPtr)
                    let liveSlots = liveRaw.advanced(by: MemoryLayout<ChClosureCell>.stride).assumingMemoryBound(to: UInt32.self)
                    liveSlots[Int(index)] = sv.raw
                    heap.writeBarrier(container: liveClPtr.raw, stored: sv)
                }
            }
        }
    }
}
