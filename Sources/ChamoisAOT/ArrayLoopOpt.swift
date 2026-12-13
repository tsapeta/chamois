import CChamoisABI
import ChamoisCore
import Foundation

/// Source of a loop-invariant array or scalar hoisted into the preheader of a versioned JS array loop.
enum ArrayLoopSource: Hashable {
    case reg(Int)
    case upval(Int)
    case upvalCell(Int)
    case localCell(Int)
    case globalIC(UInt32)
}

struct ArrayLoopSlot {
    let source: ArrayLoopSource
    var isRead: Bool
    var isWritten: Bool
    var usedForLength: Bool
}

enum ArrayLoopValKind: Equatable {
    case top
    case num
    case bool
    case array(Int)
    case bottom

    static func meet(_ a: ArrayLoopValKind, _ b: ArrayLoopValKind) -> ArrayLoopValKind {
        if a == .top { return b }
        if b == .top { return a }
        if a == b { return a }
        return .bottom
    }
}

struct ArrayLoopSpec {
    let loopTopPc: Int
    let loopTopIdx: Int
    let body: [DecodedInst]
    let arrays: [ArrayLoopSlot]
    /// Hoisted loop-invariant numeric scalars (upvals, boxed upval cells, local cells, globals).
    let hoistedScalars: [ArrayLoopSource]
    /// Maps instruction PC to `(dstReg, hoistIdx)` for hoisted scalar loads.
    let hoistedScalarAtPc: [Int: (dstReg: Int, hoistIdx: Int)]
    /// Maps instruction PC to `(dstReg, slotIdx)` for hoisted array loads (`GET_UPVAL`/`LOAD_CELL`/`GET_GLOBAL`).
    let hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)]
    /// Instruction PCs skipped inside the versioned loop (second half of fused `GET_UPVAL; LOAD_CELL`).
    let skippedPcs: Set<Int>
    /// Maps `GET_ELEM` / `SET_ELEM` / `GET_LENGTH` PC to array slot index.
    let arraySlotAtPc: [Int: Int]
    /// Type-state immediately BEFORE each instruction index in `body`.
    let stateBefore: [[Int: ArrayLoopValKind]]
    /// Registers live-in at `loopTop` that must be unboxed as numbers in the preheader.
    let liveInNumRegs: [Int]
    /// Registers live-in at `loopTop` that must be unboxed as booleans in the preheader.
    let liveInBoolRegs: [Int]
    /// All registers that ever hold a numeric value inside the loop.
    let allNumRegs: [Int]
    /// All registers that ever hold a boolean value inside the loop.
    let allBoolRegs: [Int]
    /// All registers written anywhere inside the loop (excluding skipped scratch cell regs).
    let writtenRegs: Set<Int>
    /// Internal jump target PCs within `body`.
    let internalLabelPcs: Set<Int>
    /// Maps each bailout-capable PC in `body` to the registers live-in at that PC (for exact mid-loop bailout).
    let liveInAtBodyIdx: [AOTEmitter.RegSet]
    /// Maps each exit target PC outside the loop to its live-in register set.
    let liveInAtExitPc: [Int: AOTEmitter.RegSet]
    /// Fallthrough exit PC if the last instruction in `body` is a conditional jump.
    let fallthroughExitPc: Int?
    /// True when the `PACKED_SV` version can run in exact 64-bit integer (`int64_t`) mode.
    let canUseInt64SV: Bool
}

/// General-purpose untyped JS array inner-loop versioning pass for `ChamoisAOT`.
///
/// Matches pure innermost loops operating on untyped JS `Array`s (with arbitrary control flow,
/// hoisted closure upvalues/cells, and global numeric constants) and emits two runtime-guarded
/// fast versions before the general loop:
///   1. `CH_ELEM_PACKED_DOUBLE`: flat unboxed `double *` loads/stores with zero NaN-boxing.
///   2. `CH_ELEM_PACKED_SV`: flat `uint32_t *` SMI loads/stores (using pure `int64_t` integer
///      arithmetic when eligible, or `double` otherwise) with zero write barriers.
///
/// Any guard failure in the preheader falls through to the general loop with zero side effects;
/// any mid-loop guard failure (OOB, hole, non-SMI write, int64 range overflow, or `-0.0` product)
/// syncs all live modified registers and jumps directly to the exact bytecode instruction PC.
enum ArrayLoopOpt {
    static func detectLoops(
        insts: [DecodedInst],
        consts: [Double],
        nregs: Int,
        existingLoopPcs: Set<Int>,
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int],
        labelPcs: inout Set<Int>
    ) -> [Int: ArrayLoopSpec] {
        guard !insts.isEmpty, nregs <= 256 else { return [:] }

        // Group backward jumps by loopTopPc -> furthest back-edge index.
        var loopRanges: [Int: Int] = [:]
        for (idx, ins) in insts.enumerated() {
            guard isJumpOp(ins.op), ins.sbx < 0 else { continue }
            let targetPc = ins.pc + ins.len + ins.sbx
            guard let topIdx = pcToInstIdx[targetPc], topIdx < idx else { continue }
            if let prev = loopRanges[targetPc] {
                if idx > prev { loopRanges[targetPc] = idx }
            } else {
                loopRanges[targetPc] = idx
            }
        }
        guard !loopRanges.isEmpty else { return [:] }

        var result: [Int: ArrayLoopSpec] = [:]
        var claimedRanges: [(Int, Int)] = []

        // Process loops in ascending PC order.
        for loopTopPc in loopRanges.keys.sorted() {
            guard !existingLoopPcs.contains(loopTopPc),
                  let loopTopIdx = pcToInstIdx[loopTopPc],
                  let endIdx = loopRanges[loopTopPc] else { continue }
            let count = endIdx - loopTopIdx + 1
            guard count >= 3 && count <= 120 else { continue }
            if claimedRanges.contains(where: { !(endIdx < $0.0 || loopTopIdx > $0.1) }) { continue }

            let endPc = insts[endIdx].pc + insts[endIdx].len
            if catchPcs.contains(where: { $0 >= loopTopPc && $0 <= endPc }) { continue }

            // Require innermost loop: no internal backward jump targeting anything other than loopTopPc.
            var isInnermost = true
            for i in loopTopIdx...endIdx {
                let ins = insts[i]
                if isJumpOp(ins.op) && ins.sbx < 0 {
                    let t = ins.pc + ins.len + ins.sbx
                    if t != loopTopPc {
                        isInnermost = false
                        break
                    }
                }
            }
            if !isInnermost { continue }

            // Require single-entry natural loop: no external jump may enter the middle of the loop.
            var singleEntry = true
            for (i, ins) in insts.enumerated() {
                if i >= loopTopIdx && i <= endIdx { continue }
                if isJumpOp(ins.op) || ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                    let t = ins.pc + ins.len + ins.sbx
                    if t > loopTopPc && t < endPc {
                        singleEntry = false
                        break
                    }
                }
            }
            if !singleEntry { continue }

            if let spec = analyzeLoop(
                insts: insts,
                loopTopIdx: loopTopIdx,
                endIdx: endIdx,
                consts: consts,
                liveness: liveness,
                pcToInstIdx: pcToInstIdx
            ) {
                result[loopTopPc] = spec
                claimedRanges.append((loopTopIdx, endIdx))
                // Ensure every exit PC and bailout-capable PC has a label in the general function body.
                for exitPc in spec.liveInAtExitPc.keys {
                    labelPcs.insert(exitPc)
                }
                for ins in spec.body where canBailOut(ins.op, int64Mode: spec.canUseInt64SV) {
                    if ins.pc != loopTopPc {
                        labelPcs.insert(ins.pc)
                    }
                }
            }
        }
        return result
    }

    private static func isJumpOp(_ op: UInt32) -> Bool {
        op == UInt32(CH_OP_JMP.rawValue) ||
        op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
        op == UInt32(CH_OP_JMP_TRUE.rawValue)
    }

    private static func canBailOut(_ op: UInt32, int64Mode: Bool) -> Bool {
        if op == UInt32(CH_OP_GET_ELEM.rawValue) || op == UInt32(CH_OP_SET_ELEM.rawValue) {
            return true
        }
        if int64Mode {
            switch op {
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_DEC_REG.rawValue):
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func analyzeLoop(
        insts: [DecodedInst],
        loopTopIdx: Int,
        endIdx: Int,
        consts: [Double],
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int]
    ) -> ArrayLoopSpec? {
        let body = Array(insts[loopTopIdx...endIdx])
        let nBody = body.count
        let loopTopPc = body[0].pc
        let lastInst = body[nBody - 1]
        let loopEndPc = lastInst.pc + lastInst.len

        var pcToBodyIdx: [Int: Int] = [:]
        pcToBodyIdx.reserveCapacity(nBody)
        for (i, ins) in body.enumerated() { pcToBodyIdx[ins.pc] = i }

        // Collect internal jump targets and external exit targets.
        var internalLabelPcs: Set<Int> = [loopTopPc]
        var exitPcs: Set<Int> = []
        var sawElemAccess = false
        for (i, ins) in body.enumerated() {
            if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) || ins.op == UInt32(CH_OP_SET_ELEM.rawValue) {
                sawElemAccess = true
            }
            if isJumpOp(ins.op) {
                let targetPc = ins.pc + ins.len + ins.sbx
                if let tIdx = pcToBodyIdx[targetPc] {
                    if tIdx <= i && targetPc != loopTopPc { return nil }
                    internalLabelPcs.insert(targetPc)
                } else if pcToInstIdx[targetPc] != nil {
                    exitPcs.insert(targetPc)
                } else {
                    return nil
                }
            }
        }
        guard sawElemAccess else { return nil }

        // Check fallthrough out of the last instruction if it is conditional.
        var fallthroughExitPc: Int? = nil
        if lastInst.op != UInt32(CH_OP_JMP.rawValue) {
            guard endIdx + 1 < insts.count else { return nil }
            let ftPc = insts[endIdx + 1].pc
            guard ftPc == loopEndPc else { return nil }
            fallthroughExitPc = ftPc
            exitPcs.insert(ftPc)
        }

        var liveInAtExitPc: [Int: AOTEmitter.RegSet] = [:]
        for epc in exitPcs {
            guard let eIdx = pcToInstIdx[epc] else { return nil }
            liveInAtExitPc[epc] = liveness.liveIn[eIdx]
        }

        // Fuse adjacent `GET_UPVAL cellReg, uvIdx; LOAD_CELL dst, cellReg` pairs when `cellReg` is dead afterwards.
        var fusedUpvalCellAtPc: [Int: (dstReg: Int, uvIdx: Int)] = [:]
        var skippedPcs: Set<Int> = []
        var i = 0
        while i < nBody {
            let ins = body[i]
            if ins.op == UInt32(CH_OP_GET_UPVAL.rawValue),
               i + 1 < nBody,
               body[i + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue),
               body[i + 1].b == ins.a,
               !internalLabelPcs.contains(body[i + 1].pc) {
                let cellReg = ins.a
                let dstReg = body[i + 1].a
                let cellLiveAfter = (cellReg != dstReg) && liveness.liveOut[loopTopIdx + i + 1].contains(cellReg)
                if !cellLiveAfter {
                    fusedUpvalCellAtPc[ins.pc] = (dstReg: dstReg, uvIdx: ins.b)
                    skippedPcs.insert(body[i + 1].pc)
                    i += 2
                    continue
                }
            }
            i += 1
        }

        // Validate every instruction opcode and collect written registers + candidate invariant sources.
        var writtenRegs: Set<Int> = []
        var readRegs: Set<Int> = []
        var localCellRegs: Set<Int> = []
        var canUseInt64SV = true

        for ins in body {
            if skippedPcs.contains(ins.pc) { continue }
            if let fused = fusedUpvalCellAtPc[ins.pc] {
                writtenRegs.insert(fused.dstReg)
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                readRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                guard ins.bx < consts.count else { return nil }
                writtenRegs.insert(ins.a)
                let d = consts[ins.bx]
                if !(d.isFinite && d >= -2147483648.0 && d <= 2147483647.0 && Double(Int64(d)) == d && d.bitPattern != 0x8000_0000_0000_0000) {
                    canUseInt64SV = false
                }
            case UInt32(CH_OP_MOVE.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                writtenRegs.insert(ins.a)
                localCellRegs.insert(ins.b)
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
                readRegs.insert(ins.c)
            case UInt32(CH_OP_SET_ELEM.rawValue):
                readRegs.insert(ins.a)
                readRegs.insert(ins.b)
                readRegs.insert(ins.c)
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.a)
            case UInt32(CH_OP_NEG.rawValue):
                canUseInt64SV = false
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
            case UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_NOT.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
            case UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue):
                canUseInt64SV = false
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
                readRegs.insert(ins.c)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                writtenRegs.insert(ins.a)
                readRegs.insert(ins.b)
                readRegs.insert(ins.c)
            default:
                return nil
            }
        }

        // Local cells read via standalone LOAD_CELL must be loop-invariant and not used as numeric/array values.
        for cr in localCellRegs {
            if writtenRegs.contains(cr) || readRegs.contains(cr) { return nil }
        }

        // Discover which loop-invariant sources are arrays using a flow-sensitive forward
        // source-tracking pass so scratch register reuse (e.g. a temp holding a hoisted
        // scalar upvalue early in the loop and later holding a `MOVE`d array ref) never
        // conflates scalar and array sources.
        var srcBefore = Array(repeating: [Int: ArrayLoopSource](), count: nBody)
        var srcReached = Array(repeating: false, count: nBody)
        var initSrc: [Int: ArrayLoopSource] = [:]
        for r in readRegs where !writtenRegs.contains(r) {
            initSrc[r] = .reg(r)
        }
        srcBefore[0] = initSrc
        srcReached[0] = true
        var srcChanged = true
        var srcIter = 0
        while srcChanged && srcIter < 16 {
            srcChanged = false
            srcIter += 1
            for idx in 0..<nBody {
                guard srcReached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var cur = srcBefore[idx]
                var nextIdx = idx + 1
                if let fused = fusedUpvalCellAtPc[ins.pc] {
                    cur[fused.dstReg] = .upvalCell(fused.uvIdx)
                    nextIdx = idx + 2
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                         UInt32(CH_OP_SET_ELEM.rawValue):
                        break
                    case UInt32(CH_OP_MOVE.rawValue):
                        if let s = cur[ins.b] { cur[ins.a] = s } else { cur.removeValue(forKey: ins.a) }
                    case UInt32(CH_OP_GET_UPVAL.rawValue):
                        cur[ins.a] = .upval(ins.b)
                    case UInt32(CH_OP_LOAD_CELL.rawValue):
                        cur[ins.a] = .localCell(ins.b)
                    case UInt32(CH_OP_GET_GLOBAL.rawValue):
                        cur[ins.a] = .globalIC(ins.extIC)
                    default:
                        cur.removeValue(forKey: ins.a)
                    }
                }
                func mergeSrcInto(_ sIdx: Int) {
                    if !srcReached[sIdx] {
                        srcReached[sIdx] = true
                        srcBefore[sIdx] = cur
                        srcChanged = true
                    } else {
                        let filtered = srcBefore[sIdx].filter { cur[$0.key] == $0.value }
                        if filtered.count != srcBefore[sIdx].count {
                            srcBefore[sIdx] = filtered
                            srcChanged = true
                        }
                    }
                }
                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] { mergeSrcInto(tIdx) }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) && nextIdx < nBody { mergeSrcInto(nextIdx) }
                } else if nextIdx < nBody {
                    mergeSrcInto(nextIdx)
                }
            }
        }
        var arraySources: Set<ArrayLoopSource> = []
        for (idx, ins) in body.enumerated() {
            if skippedPcs.contains(ins.pc) || !srcReached[idx] { continue }
            if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) || ins.op == UInt32(CH_OP_GET_LENGTH.rawValue) {
                guard let s = srcBefore[idx][ins.b] else { return nil }
                arraySources.insert(s)
            } else if ins.op == UInt32(CH_OP_SET_ELEM.rawValue) {
                guard let s = srcBefore[idx][ins.a] else { return nil }
                arraySources.insert(s)
            }
        }
        guard !arraySources.isEmpty && arraySources.count <= 8 else { return nil }

        // Assign deterministic slot indices to array sources.
        let orderedArraySources = arraySources.sorted { sourceOrderKey($0) < sourceOrderKey($1) }
        var arraySourceToSlot: [ArrayLoopSource: Int] = [:]
        var arrays: [ArrayLoopSlot] = []
        for (slotIdx, src) in orderedArraySources.enumerated() {
            arraySourceToSlot[src] = slotIdx
            arrays.append(ArrayLoopSlot(source: src, isRead: false, isWritten: false, usedForLength: false))
        }

        // Collect hoisted scalar sources (everything loaded by GET_UPVAL / fused / LOAD_CELL / GET_GLOBAL
        // that is NOT an array source).
        var scalarSourceToIdx: [ArrayLoopSource: Int] = [:]
        var hoistedScalars: [ArrayLoopSource] = []
        var hoistedScalarAtPc: [Int: (dstReg: Int, hoistIdx: Int)] = [:]
        var hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)] = [:]

        func registerHoist(pc: Int, dstReg: Int, src: ArrayLoopSource) -> Bool {
            if let slotIdx = arraySourceToSlot[src] {
                hoistedArrayAtPc[pc] = (dstReg: dstReg, slotIdx: slotIdx)
                return true
            }
            if let existing = scalarSourceToIdx[src] {
                hoistedScalarAtPc[pc] = (dstReg: dstReg, hoistIdx: existing)
                return true
            }
            guard hoistedScalars.count < 16 else { return false }
            let hIdx = hoistedScalars.count
            scalarSourceToIdx[src] = hIdx
            hoistedScalars.append(src)
            hoistedScalarAtPc[pc] = (dstReg: dstReg, hoistIdx: hIdx)
            return true
        }

        for ins in body where !skippedPcs.contains(ins.pc) {
            if let fused = fusedUpvalCellAtPc[ins.pc] {
                guard registerHoist(pc: ins.pc, dstReg: fused.dstReg, src: .upvalCell(fused.uvIdx)) else { return nil }
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                guard registerHoist(pc: ins.pc, dstReg: ins.a, src: .upval(ins.b)) else { return nil }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                guard registerHoist(pc: ins.pc, dstReg: ins.a, src: .localCell(ins.b)) else { return nil }
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                guard registerHoist(pc: ins.pc, dstReg: ins.a, src: .globalIC(ins.extIC)) else { return nil }
            default:
                break
            }
        }

        // Determine initial type state at loopTop for registers live-in at loopTop and touched in the loop.
        let liveInLoopTop = liveness.liveIn[loopTopIdx]
        let touchedRegs = readRegs.union(writtenRegs)
        var initialState: [Int: ArrayLoopValKind] = [:]
        var liveInNumRegs: [Int] = []
        var liveInBoolRegs: [Int] = []

        // Check if any live-in register is written by a comparison (so it must start as bool, not num).
        var writtenAsBool: Set<Int> = []
        var writtenAsNum: Set<Int> = []
        for ins in body where !skippedPcs.contains(ins.pc) {
            if let fused = fusedUpvalCellAtPc[ins.pc] {
                if hoistedScalarAtPc[ins.pc] != nil { writtenAsNum.insert(fused.dstReg) }
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_NOT.rawValue):
                writtenAsBool.insert(ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                 UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                 UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                 UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                writtenAsNum.insert(ins.a)
            case UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue):
                if hoistedScalarAtPc[ins.pc] != nil { writtenAsNum.insert(ins.a) }
            default:
                break
            }
        }

        for r in touchedRegs.sorted() {
            if let slotIdx = arraySourceToSlot[.reg(r)] {
                initialState[r] = .array(slotIdx)
                continue
            }
            if liveInLoopTop.contains(r) {
                if writtenAsBool.contains(r) && !writtenAsNum.contains(r) {
                    initialState[r] = .bool
                    liveInBoolRegs.append(r)
                } else {
                    initialState[r] = .num
                    liveInNumRegs.append(r)
                }
            }
        }

        // Fixed-point forward type-state dataflow over `body` (liveness-filtered at every merge!).
        var stateBefore = Array(repeating: [Int: ArrayLoopValKind](), count: nBody)
        var reached = Array(repeating: false, count: nBody)
        stateBefore[0] = initialState
        reached[0] = true

        var arraySlotAtPc: [Int: Int] = [:]
        var changed = true
        var iter = 0
        while changed && iter < 16 {
            changed = false
            iter += 1
            for idx in 0..<nBody {
                guard reached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var st = stateBefore[idx]
                let fallthroughIdx = (fusedUpvalCellAtPc[ins.pc] != nil) ? (idx + 2) : (idx + 1)

                if let hs = hoistedScalarAtPc[ins.pc] {
                    st[hs.dstReg] = .num
                } else if let ha = hoistedArrayAtPc[ins.pc] {
                    st[ha.dstReg] = .array(ha.slotIdx)
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                        break
                    case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        let k = st[ins.a] ?? .top
                        if k != .bool && k != .num { return nil }
                    case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                        st[ins.a] = .num
                    case UInt32(CH_OP_MOVE.rawValue):
                        let k = st[ins.b] ?? .top
                        if k == .top || k == .bottom { return nil }
                        st[ins.a] = k
                    case UInt32(CH_OP_GET_LENGTH.rawValue):
                        guard case .array(let slotIdx) = st[ins.b] else { return nil }
                        arraySlotAtPc[ins.pc] = slotIdx
                        arrays[slotIdx].usedForLength = true
                        st[ins.a] = .num
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        guard case .array(let slotIdx) = st[ins.b], st[ins.c] == .num else { return nil }
                        arraySlotAtPc[ins.pc] = slotIdx
                        arrays[slotIdx].isRead = true
                        st[ins.a] = .num
                    case UInt32(CH_OP_SET_ELEM.rawValue):
                        guard case .array(let slotIdx) = st[ins.a], st[ins.b] == .num, st[ins.c] == .num else { return nil }
                        arraySlotAtPc[ins.pc] = slotIdx
                        arrays[slotIdx].isWritten = true
                    case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                        guard st[ins.a] == .num else { return nil }
                        st[ins.a] = .num
                    case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                        guard st[ins.b] == .num else { return nil }
                        st[ins.a] = .num
                    case UInt32(CH_OP_NOT.rawValue):
                        let k = st[ins.b] ?? .top
                        if k != .bool && k != .num { return nil }
                        st[ins.a] = .bool
                    case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                         UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                         UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                        guard st[ins.b] == .num && st[ins.c] == .num else { return nil }
                        st[ins.a] = .num
                    case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                        guard st[ins.b] == .num && st[ins.c] == .num else { return nil }
                        st[ins.a] = .bool
                    case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                        let kb = st[ins.b] ?? .top
                        let kc = st[ins.c] ?? .top
                        guard (kb == .num && kc == .num) || (kb == .bool && kc == .bool) else { return nil }
                        st[ins.a] = .bool
                    default:
                        return nil
                    }
                }

                // Propagate to successors inside `body`, keeping only registers live-in at the successor
                // (plus invariant array registers so array slots always remain known).
                func mergeInto(_ sIdx: Int) -> Bool {
                    let sLive = liveness.liveIn[loopTopIdx + sIdx]
                    var filtered: [Int: ArrayLoopValKind] = [:]
                    for (r, k) in st {
                        if sLive.contains(r) || arraySourceToSlot[.reg(r)] != nil {
                            filtered[r] = k
                        }
                    }
                    if !reached[sIdx] {
                        reached[sIdx] = true
                        stateBefore[sIdx] = filtered
                        changed = true
                        return true
                    }
                    var merged = stateBefore[sIdx]
                    var anyDiff = false
                    let keys = Set(merged.keys).union(filtered.keys)
                    for r in keys {
                        let a = merged[r] ?? .top
                        let b = filtered[r] ?? .top
                        let m = ArrayLoopValKind.meet(a, b)
                        if m == .bottom { return false }
                        if m != a {
                            merged[r] = m
                            anyDiff = true
                        }
                    }
                    if anyDiff {
                        stateBefore[sIdx] = merged
                        changed = true
                    }
                    return true
                }

                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] {
                        guard mergeInto(tIdx) else { return nil }
                    }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) && fallthroughIdx < nBody {
                        guard mergeInto(fallthroughIdx) else { return nil }
                    }
                } else if fallthroughIdx < nBody {
                    guard mergeInto(fallthroughIdx) else { return nil }
                }
            }
        }
        guard !changed else { return nil }

        // Final verification:
        // 1. Every live written register at every bailout point has a definite `.num`, `.bool`, or `.array` kind.
        // 2. Every live written register at every exit jump has a definite kind.
        // 3. Collect all numeric and boolean registers used across the loop.
        var allNumSet: Set<Int> = Set(liveInNumRegs)
        var allBoolSet: Set<Int> = Set(liveInBoolRegs)
        var liveInAtBodyIdx: [AOTEmitter.RegSet] = []
        liveInAtBodyIdx.reserveCapacity(nBody)

        for idx in 0..<nBody {
            let liveIn = liveness.liveIn[loopTopIdx + idx]
            liveInAtBodyIdx.append(liveIn)
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) { continue }
            guard reached[idx] else { return nil }
            let st = stateBefore[idx]
            for (r, k) in st {
                if k == .num { allNumSet.insert(r) }
                else if k == .bool { allBoolSet.insert(r) }
            }
            if !skippedPcs.contains(ins.pc) {
                if let hs = hoistedScalarAtPc[ins.pc] {
                    allNumSet.insert(hs.dstReg)
                } else if hoistedArrayAtPc[ins.pc] == nil {
                    switch ins.op {
                    case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                         UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                         UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                         UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                         UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                         UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                        allNumSet.insert(ins.a)
                    case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                         UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                         UInt32(CH_OP_NOT.rawValue):
                        allBoolSet.insert(ins.a)
                    case UInt32(CH_OP_MOVE.rawValue):
                        if st[ins.b] == .num { allNumSet.insert(ins.a) }
                        else if st[ins.b] == .bool { allBoolSet.insert(ins.a) }
                    default:
                        break
                    }
                }
            }

            // Verify bailout syncability for every bailout-capable op.
            if !skippedPcs.contains(ins.pc) && canBailOut(ins.op, int64Mode: canUseInt64SV) {
                for r in writtenRegs where liveIn.contains(r) {
                    let k = st[r] ?? .top
                    if k == .top || k == .bottom { return nil }
                }
            }
            // Verify exit syncability for every exit jump.
            if isJumpOp(ins.op) {
                let targetPc = ins.pc + ins.len + ins.sbx
                if let exitLive = liveInAtExitPc[targetPc] {
                    for r in writtenRegs where exitLive.contains(r) {
                        let k = st[r] ?? .top
                        if k == .top || k == .bottom { return nil }
                    }
                }
            }
        }
        if let ftPc = fallthroughExitPc, let exitLive = liveInAtExitPc[ftPc] {
            let st = stateBefore[nBody - 1]
            for r in writtenRegs where exitLive.contains(r) {
                let k = st[r] ?? .top
                if k == .top || k == .bottom { return nil }
            }
        }

        // Verify all array slots are actually used.
        guard arrays.contains(where: { $0.isRead || $0.isWritten }) else { return nil }

        return ArrayLoopSpec(
            loopTopPc: loopTopPc,
            loopTopIdx: loopTopIdx,
            body: body,
            arrays: arrays,
            hoistedScalars: hoistedScalars,
            hoistedScalarAtPc: hoistedScalarAtPc,
            hoistedArrayAtPc: hoistedArrayAtPc,
            skippedPcs: skippedPcs,
            arraySlotAtPc: arraySlotAtPc,
            stateBefore: stateBefore,
            liveInNumRegs: liveInNumRegs,
            liveInBoolRegs: liveInBoolRegs,
            allNumRegs: allNumSet.sorted(),
            allBoolRegs: allBoolSet.sorted(),
            writtenRegs: writtenRegs,
            internalLabelPcs: internalLabelPcs,
            liveInAtBodyIdx: liveInAtBodyIdx,
            liveInAtExitPc: liveInAtExitPc,
            fallthroughExitPc: fallthroughExitPc,
            canUseInt64SV: canUseInt64SV
        )
    }

    private static func sourceOrderKey(_ src: ArrayLoopSource) -> (Int, UInt32) {
        switch src {
        case .reg(let r): return (0, UInt32(r))
        case .upval(let u): return (1, UInt32(u))
        case .upvalCell(let u): return (2, UInt32(u))
        case .localCell(let r): return (3, UInt32(r))
        case .globalIC(let ic): return (4, ic)
        }
    }

    // MARK: - C11 Code Generation

    static func emitFastLoop(
        _ spec: ArrayLoopSpec,
        consts: [Double],
        into out: inout String
    ) {
        let lp = spec.loopTopPc
        let genLabel = "L_agen_\(lp)"
        let needsClosure = spec.arrays.contains(where: {
            if case .upval = $0.source { return true }
            if case .upvalCell = $0.source { return true }
            return false
        }) || spec.hoistedScalars.contains(where: {
            if case .upval = $0 { return true }
            if case .upvalCell = $0 { return true }
            return false
        })

        out += "    /* Untyped JS ArrayLoopOpt (pc=\(lp), arrays=\(spec.arrays.count), int64SV=\(spec.canUseInt64SV)) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && !vm->debugFlags"
        if needsClosure { out += " && fp->closure != 0" }
        out += ", 1)) {\n"

        // 1. Load & validate live-in scalars and hoisted scalars into raw uint64_t / double values.
        for r in spec.liveInNumRegs {
            out += "        if (__builtin_expect(!ch_is_number(r\(r)), 0)) goto \(genLabel);\n"
        }
        for r in spec.liveInBoolRegs {
            out += "        if (__builtin_expect(r\(r) != CH_ETAG_TRUE && r\(r) != CH_ETAG_FALSE, 0)) goto \(genLabel);\n"
        }
        for (hIdx, src) in spec.hoistedScalars.enumerated() {
            emitLoadSource(src, outVar: "_hsRaw_\(hIdx)", failLabel: genLabel, indent: "        ", into: &out)
            out += "        if (__builtin_expect(!ch_is_number(_hsRaw_\(hIdx)), 0)) goto \(genLabel);\n"
            out += "        double _hsD_\(hIdx) = ch_u64_to_f64(_hsRaw_\(hIdx));\n"
        }

        // 2. Load & validate all loop-invariant array objects and classify uniform PACKED_DOUBLE vs PACKED_SV.
        out += "        int _allDouble = 1, _allSV = 1;\n"
        for (sIdx, slot) in spec.arrays.enumerated() {
            emitLoadSource(slot.source, outVar: "_arrVal_\(sIdx)", failLabel: genLabel, indent: "        ", into: &out)
            out += "        if (__builtin_expect(!ch_is_object(_arrVal_\(sIdx)), 0)) goto \(genLabel);\n"
            out += "        uint32_t _arrOff_\(sIdx) = ch_as_ptr(_arrVal_\(sIdx));\n"
            out += "        if (__builtin_expect(_arrOff_\(sIdx) == 0, 0)) goto \(genLabel);\n"
            out += "        ChArrayCell _ac_\(sIdx); memcpy(&_ac_\(sIdx), cage + _arrOff_\(sIdx), sizeof(_ac_\(sIdx)));\n"
            let flagMask = slot.isWritten ? "(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)" : "CH_FLAG_ARRAY_HAS_PROPS"
            out += "        if (__builtin_expect(_ac_\(sIdx).header.kind != CH_CELL_ARRAY || (_ac_\(sIdx).header.flags & \(flagMask)) != 0 || _ac_\(sIdx).storage == 0, 0)) goto \(genLabel);\n"
            out += "        if (_ac_\(sIdx).header.aux != CH_ELEM_PACKED_DOUBLE) _allDouble = 0;\n"
            out += "        if (_ac_\(sIdx).header.aux != CH_ELEM_PACKED_SV) _allSV = 0;\n"
        }

        // 3. Emit Version A: CH_ELEM_PACKED_DOUBLE (flat double* storage).
        out += "        if (_allDouble) {\n"
        for sIdx in 0..<spec.arrays.count {
            out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChDoubleArrayCell, len), 4);\n"
            out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
            out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChDoubleArrayCell);\n"
            if spec.arrays[sIdx].usedForLength {
                out += "            double _arrLenD_\(sIdx) = (double)_ac_\(sIdx).header.extra;\n"
            }
        }
        emitVersionBody(spec, consts: consts, mode: .packedDouble, genLabel: genLabel, into: &out)
        out += "        } else if (_allSV) {\n"
        // 4. Emit Version B: CH_ELEM_PACKED_SV (int64_t when eligible, else double).
        if spec.canUseInt64SV {
            // Guard all live-in scalars and hoisted scalars are exact integers in [-2^52, 2^52) and not -0.0.
            for r in spec.liveInNumRegs {
                out += "            double _id0_\(r) = ch_u64_to_f64(r\(r));\n"
                out += "            if (__builtin_expect(!(_id0_\(r) >= -4503599627370496.0 && _id0_\(r) <= 4503599627370495.0 && r\(r) != UINT64_C(0x8000000000000000)), 0)) goto \(genLabel);\n"
                out += "            int64_t _iv0_\(r) = (int64_t)_id0_\(r);\n"
                out += "            if (__builtin_expect((double)_iv0_\(r) != _id0_\(r), 0)) goto \(genLabel);\n"
            }
            for hIdx in 0..<spec.hoistedScalars.count {
                out += "            if (__builtin_expect(!(_hsD_\(hIdx) >= -4503599627370496.0 && _hsD_\(hIdx) <= 4503599627370495.0 && _hsRaw_\(hIdx) != UINT64_C(0x8000000000000000)), 0)) goto \(genLabel);\n"
                out += "            int64_t _hsI_\(hIdx) = (int64_t)_hsD_\(hIdx);\n"
                out += "            if (__builtin_expect((double)_hsI_\(hIdx) != _hsD_\(hIdx), 0)) goto \(genLabel);\n"
            }
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                }
            }
            emitVersionBody(spec, consts: consts, mode: .packedSVInt64, genLabel: genLabel, into: &out)
        } else {
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            double _arrLenD_\(sIdx) = (double)_ac_\(sIdx).header.extra;\n"
                }
            }
            emitVersionBody(spec, consts: consts, mode: .packedSVDouble, genLabel: genLabel, into: &out)
        }
        out += "        }\n"
        out += "    }\n"
        out += "\(genLabel):\n"
    }

    private enum EmitMode {
        case packedDouble
        case packedSVDouble
        case packedSVInt64

        var tag: String {
            switch self {
            case .packedDouble: return "d"
            case .packedSVDouble: return "sd"
            case .packedSVInt64: return "si"
            }
        }

        var isInt64: Bool { self == .packedSVInt64 }
        var isSV: Bool { self != .packedDouble }
    }

    private static func emitLoadSource(
        _ src: ArrayLoopSource,
        outVar: String,
        failLabel: String,
        indent: String,
        into out: inout String
    ) {
        switch src {
        case .reg(let r):
            out += "\(indent)uint64_t \(outVar) = r\(r);\n"
        case .upval(let uvIdx):
            out += "\(indent)uint32_t _sv_\(outVar); memcpy(&_sv_\(outVar), cage + fp->closure + sizeof(ChClosureCell) + (size_t)\(uvIdx)u * 4u, 4);\n"
            out += "\(indent)uint64_t \(outVar) = ch_aot_unpack_sv(cage, _sv_\(outVar));\n"
        case .upvalCell(let uvIdx):
            out += "\(indent)uint32_t _csv0_\(outVar); memcpy(&_csv0_\(outVar), cage + fp->closure + sizeof(ChClosureCell) + (size_t)\(uvIdx)u * 4u, 4);\n"
            out += "\(indent)if (__builtin_expect((_csv0_\(outVar) & CH_STAG_MASK) != CH_STAG_CELL, 0)) goto \(failLabel);\n"
            out += "\(indent)uint32_t _csv_\(outVar); memcpy(&_csv_\(outVar), cage + (_csv0_\(outVar) & ~CH_STAG_MASK) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)if (__builtin_expect(_csv_\(outVar) == CH_SV_EMPTY, 0)) goto \(failLabel);\n"
            out += "\(indent)uint64_t \(outVar) = ch_aot_unpack_sv(cage, _csv_\(outVar));\n"
        case .localCell(let cellReg):
            out += "\(indent)if (__builtin_expect(!ch_is_cell(r\(cellReg)), 0)) goto \(failLabel);\n"
            out += "\(indent)uint32_t _csv_\(outVar); memcpy(&_csv_\(outVar), cage + ch_as_ptr(r\(cellReg)) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)if (__builtin_expect(_csv_\(outVar) == CH_SV_EMPTY, 0)) goto \(failLabel);\n"
            out += "\(indent)uint64_t \(outVar) = ch_aot_unpack_sv(cage, _csv_\(outVar));\n"
        case .globalIC(let icIdx):
            out += "\(indent)uint64_t \(outVar) = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)if (__builtin_expect(!ch_pic_get_global_fast(cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &\(outVar)), 0)) goto \(failLabel);\n"
        }
    }

    private static func emitVersionBody(
        _ spec: ArrayLoopSpec,
        consts: [Double],
        mode: EmitMode,
        genLabel: String,
        into out: inout String
    ) {
        let lp = spec.loopTopPc
        let tag = mode.tag
        let ind = "            "
        let liveInNumSet = Set(spec.liveInNumRegs)
        let liveInBoolSet = Set(spec.liveInBoolRegs)

        // Declare unboxed loop registers.
        if mode.isInt64 {
            for r in spec.allNumRegs {
                let initExpr = liveInNumSet.contains(r) ? "_iv0_\(r)" : "0LL"
                out += "\(ind)int64_t _i\(r) = \(initExpr);\n"
            }
        } else {
            for r in spec.allNumRegs {
                let initExpr = liveInNumSet.contains(r) ? "ch_u64_to_f64(r\(r))" : "0.0"
                out += "\(ind)double _d\(r) = \(initExpr);\n"
            }
        }
        for r in spec.allBoolRegs {
            let initExpr = liveInBoolSet.contains(r) ? "(r\(r) == CH_ETAG_TRUE)" : "0"
            out += "\(ind)int _b\(r) = \(initExpr);\n"
        }

        func lbl(_ pc: Int) -> String { "L_al_\(lp)_\(tag)_\(pc)" }
        func bailLbl(_ pc: Int) -> String { "L_ab_\(lp)_\(tag)_\(pc)" }
        func numVar(_ r: Int) -> String { mode.isInt64 ? "_i\(r)" : "_d\(r)" }

        func emitSyncRegs(state: [Int: ArrayLoopValKind], live: AOTEmitter.RegSet, indent: String) {
            for r in spec.writtenRegs.sorted() where live.contains(r) {
                switch state[r] {
                case .num:
                    if mode.isInt64 {
                        out += "\(indent)r\(r) = ch_f64_to_u64_nonan((double)_i\(r));\n"
                    } else {
                        out += "\(indent)r\(r) = ch_f64_to_u64(_d\(r));\n"
                    }
                case .bool:
                    out += "\(indent)r\(r) = _b\(r) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                case .array(let slotIdx):
                    out += "\(indent)r\(r) = _arrVal_\(slotIdx);\n"
                default:
                    break
                }
            }
        }

        var bailoutSites: [(idx: Int, pc: Int)] = []

        for (idx, ins) in spec.body.enumerated() {
            if spec.internalLabelPcs.contains(ins.pc) {
                out += "\(lbl(ins.pc)):\n"
            }
            if spec.skippedPcs.contains(ins.pc) { continue }
            let st = spec.stateBefore[idx]

            if let hs = spec.hoistedScalarAtPc[ins.pc] {
                if mode.isInt64 {
                    out += "\(ind)_i\(hs.dstReg) = _hsI_\(hs.hoistIdx);\n"
                } else {
                    out += "\(ind)_d\(hs.dstReg) = _hsD_\(hs.hoistIdx);\n"
                }
                continue
            }
            if spec.hoistedArrayAtPc[ins.pc] != nil {
                continue
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break

            case UInt32(CH_OP_LOAD_INT.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = \(ins.sbx)LL;\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)\(ins.sbx);\n"
                }

            case UInt32(CH_OP_LOAD_CONST.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = \(Int64(consts[ins.bx]))LL;\n"
                } else {
                    out += "\(ind)_d\(ins.a) = consts[\(ins.bx)];\n"
                }

            case UInt32(CH_OP_MOVE.rawValue):
                if ins.a != ins.b {
                    switch st[ins.b] {
                    case .num:
                        out += "\(ind)\(numVar(ins.a)) = \(numVar(ins.b));\n"
                    case .bool:
                        out += "\(ind)_b\(ins.a) = _b\(ins.b);\n"
                    default:
                        break
                    }
                }

            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = _arrLenI_\(sIdx);\n"
                } else {
                    out += "\(ind)_d\(ins.a) = _arrLenD_\(sIdx);\n"
                }

            case UInt32(CH_OP_GET_ELEM.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                let bl = bailLbl(ins.pc)
                bailoutSites.append((idx: idx, pc: ins.pc))
                switch mode {
                case .packedDouble:
                    out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.c), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); double _v; memcpy(&_v, _p_\(sIdx) + (size_t)_idx * 8u, 8u); _d\(ins.a) = _v; }\n"
                case .packedSVDouble:
                    out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.c), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)_idx * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) { _d\(ins.a) = (double)((int32_t)_sv >> 3); } else if ((_sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) { double _v; memcpy(&_v, cage + (_sv & ~CH_STAG_MASK) + offsetof(ChBoxedDoubleCell, value), 8u); _d\(ins.a) = _v; } else goto \(bl); }\n"
                case .packedSVInt64:
                    out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.c) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) != CH_STAG_SMI, 0)) goto \(bl); _i\(ins.a) = (int64_t)((int32_t)_sv >> 3); }\n"
                }

            case UInt32(CH_OP_SET_ELEM.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                let bl = bailLbl(ins.pc)
                bailoutSites.append((idx: idx, pc: ins.pc))
                switch mode {
                case .packedDouble:
                    out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.b), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); double _wv = _d\(ins.c); memcpy(_p_\(sIdx) + (size_t)_idx * 8u, &_wv, 8u); }\n"
                case .packedSVDouble:
                    out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.b), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)_idx * 4u, 4u); double _wv = _d\(ins.c); uint64_t _wb; memcpy(&_wb, &_wv, 8u); if (__builtin_expect(_cur == CH_SV_EMPTY || !(_wv >= -268435456.0 && _wv <= 268435455.0 && _wb != UINT64_C(0x8000000000000000)), 0)) goto \(bl); int32_t _wi = (int32_t)_wv; if (__builtin_expect((double)_wi != _wv, 0)) goto \(bl); uint32_t _nsv = ((uint32_t)_wi << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)_idx * 4u, &_nsv, 4u); }\n"
                case .packedSVInt64:
                    out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.b) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); if (__builtin_expect(_cur == CH_SV_EMPTY || (uint64_t)(_i\(ins.c) + INT64_C(268435456)) >= UINT64_C(536870912), 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                }

            case UInt32(CH_OP_INC_REG.rawValue):
                if mode.isInt64 {
                    let bl = bailLbl(ins.pc)
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    out += "\(ind){ int64_t _t = _i\(ins.a) + 1; if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                } else {
                    out += "\(ind)_d\(ins.a) += 1.0;\n"
                }

            case UInt32(CH_OP_DEC_REG.rawValue):
                if mode.isInt64 {
                    let bl = bailLbl(ins.pc)
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    out += "\(ind){ int64_t _t = _i\(ins.a) - 1; if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                } else {
                    out += "\(ind)_d\(ins.a) -= 1.0;\n"
                }

            case UInt32(CH_OP_ADD.rawValue):
                if mode.isInt64 {
                    let bl = bailLbl(ins.pc)
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    out += "\(ind){ int64_t _t = _i\(ins.b) + _i\(ins.c); if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                } else {
                    out += "\(ind)_d\(ins.a) = _d\(ins.b) + _d\(ins.c);\n"
                }

            case UInt32(CH_OP_SUB.rawValue):
                if mode.isInt64 {
                    let bl = bailLbl(ins.pc)
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    out += "\(ind){ int64_t _t = _i\(ins.b) - _i\(ins.c); if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                } else {
                    out += "\(ind)_d\(ins.a) = _d\(ins.b) - _d\(ins.c);\n"
                }

            case UInt32(CH_OP_MUL.rawValue):
                if mode.isInt64 {
                    let bl = bailLbl(ins.pc)
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    out += "\(ind){ int64_t _t; if (__builtin_expect(__builtin_mul_overflow(_i\(ins.b), _i\(ins.c), &_t) || (uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53) || (_t == 0 && (_i\(ins.b) < 0 || _i\(ins.c) < 0)), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                } else {
                    out += "\(ind)_d\(ins.a) = _d\(ins.b) * _d\(ins.c);\n"
                }

            case UInt32(CH_OP_DIV.rawValue):
                out += "\(ind)_d\(ins.a) = _d\(ins.b) / _d\(ins.c);\n"

            case UInt32(CH_OP_MOD.rawValue):
                out += "\(ind)_d\(ins.a) = fmod(_d\(ins.b), _d\(ins.c));\n"

            case UInt32(CH_OP_NEG.rawValue):
                out += "\(ind)_d\(ins.a) = -_d\(ins.b);\n"

            case UInt32(CH_OP_BIT_AND.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(int32_t)((uint32_t)(uint64_t)_i\(ins.b) & (uint32_t)(uint64_t)_i\(ins.c));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) & ch_f64_to_i32(_d\(ins.c)));\n"
                }

            case UInt32(CH_OP_BIT_OR.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(int32_t)((uint32_t)(uint64_t)_i\(ins.b) | (uint32_t)(uint64_t)_i\(ins.c));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) | ch_f64_to_i32(_d\(ins.c)));\n"
                }

            case UInt32(CH_OP_BIT_XOR.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(int32_t)((uint32_t)(uint64_t)_i\(ins.b) ^ (uint32_t)(uint64_t)_i\(ins.c));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) ^ ch_f64_to_i32(_d\(ins.c)));\n"
                }

            case UInt32(CH_OP_BIT_NOT.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(int32_t)(~(uint32_t)(uint64_t)_i\(ins.b));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(~ch_f64_to_i32(_d\(ins.b)));\n"
                }

            case UInt32(CH_OP_SHL.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(int32_t)((uint32_t)(uint64_t)_i\(ins.b) << ((uint32_t)(uint64_t)_i\(ins.c) & 31u));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(int32_t)((uint32_t)ch_f64_to_i32(_d\(ins.b)) << (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
                }

            case UInt32(CH_OP_SHR.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)((int32_t)(uint32_t)(uint64_t)_i\(ins.b) >> ((uint32_t)(uint64_t)_i\(ins.c) & 31u));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
                }

            case UInt32(CH_OP_USHR.rawValue):
                if mode.isInt64 {
                    out += "\(ind)_i\(ins.a) = (int64_t)(uint64_t)((uint32_t)(uint64_t)_i\(ins.b) >> ((uint32_t)(uint64_t)_i\(ins.c) & 31u));\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)(ch_f64_to_u32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
                }

            case UInt32(CH_OP_LT.rawValue):
                out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) < \(numVar(ins.c)));\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) <= \(numVar(ins.c)));\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) > \(numVar(ins.c)));\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) >= \(numVar(ins.c)));\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = (_b\(ins.b) == _b\(ins.c));\n"
                } else {
                    out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) == \(numVar(ins.c)));\n"
                }
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = (_b\(ins.b) != _b\(ins.c));\n"
                } else {
                    out += "\(ind)_b\(ins.a) = (\(numVar(ins.b)) != \(numVar(ins.c)));\n"
                }
            case UInt32(CH_OP_NOT.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = !_b\(ins.b);\n"
                } else if mode.isInt64 {
                    out += "\(ind)_b\(ins.a) = (_i\(ins.b) == 0);\n"
                } else {
                    out += "\(ind)_b\(ins.a) = !(_d\(ins.b) != 0.0 && !isnan(_d\(ins.b)));\n"
                }

            case UInt32(CH_OP_JMP.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if let exitLive = spec.liveInAtExitPc[targetPc] {
                    emitSyncRegs(state: st, live: exitLive, indent: ind)
                    out += "\(ind)goto L_pc_\(targetPc);\n"
                } else {
                    out += "\(ind)goto \(lbl(targetPc));\n"
                }

            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                let isTrue = ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)
                let condExpr: String
                if st[ins.a] == .bool {
                    condExpr = isTrue ? "_b\(ins.a)" : "!_b\(ins.a)"
                } else if mode.isInt64 {
                    condExpr = isTrue ? "(_i\(ins.a) != 0)" : "(_i\(ins.a) == 0)"
                } else {
                    condExpr = isTrue ? "(_d\(ins.a) != 0.0 && !isnan(_d\(ins.a)))" : "!(_d\(ins.a) != 0.0 && !isnan(_d\(ins.a)))"
                }
                if let exitLive = spec.liveInAtExitPc[targetPc] {
                    out += "\(ind)if (\(condExpr)) {\n"
                    emitSyncRegs(state: st, live: exitLive, indent: ind + "    ")
                    out += "\(ind)    goto L_pc_\(targetPc);\n"
                    out += "\(ind)}\n"
                } else {
                    out += "\(ind)if (\(condExpr)) goto \(lbl(targetPc));\n"
                }

            default:
                break
            }
        }

        // Handle fallthrough out of loop if the last instruction was conditional.
        if let ftPc = spec.fallthroughExitPc, let exitLive = spec.liveInAtExitPc[ftPc] {
            emitSyncRegs(state: spec.stateBefore[spec.body.count - 1], live: exitLive, indent: ind)
            out += "\(ind)goto L_pc_\(ftPc);\n"
        }

        // Emit cold mid-loop bailout landing pads.
        for site in bailoutSites {
            let resumeLabel = (site.pc == lp) ? genLabel : "L_pc_\(site.pc)"
            out += "\(bailLbl(site.pc)):\n"
            emitSyncRegs(state: spec.stateBefore[site.idx], live: spec.liveInAtBodyIdx[site.idx], indent: ind)
            out += "\(ind)goto \(resumeLabel);\n"
        }
    }
}
