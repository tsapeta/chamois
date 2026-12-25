import CChamoisABI
import ChamoisCore
import Foundation

/// Source of a loop-invariant array or scalar hoisted into the preheader of a versioned JS array loop.
// @ref LLP 0004#alloc-and-array-loop-bailouts -- Guard array kind/length/picEpoch and bail out cleanly at exact index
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

struct ArrayIntRange: Equatable {
    let lo: Int64
    let hi: Int64

    static let safe53 = ArrayIntRange(lo: -(Int64(1) << 52), hi: (Int64(1) << 52) - 1)
    static let safe53Guard = ArrayIntRange(lo: -(Int64(1) << 52) + 1, hi: (Int64(1) << 52) - 2)
    static let int44 = ArrayIntRange(lo: -(Int64(1) << 43), hi: (Int64(1) << 43) - 1)
    static let smi = ArrayIntRange(lo: -268_435_456, hi: 268_435_455)
    static let int32 = ArrayIntRange(lo: Int64(Int32.min), hi: Int64(Int32.max))
    static let uint32 = ArrayIntRange(lo: 0, hi: Int64(UInt32.max))
    static let elemIndex = ArrayIntRange(lo: 0, hi: Int64(UInt32.max) - 1)

    static func intersect(_ a: ArrayIntRange, _ b: ArrayIntRange) -> ArrayIntRange {
        let lo = max(a.lo, b.lo)
        let hi = min(a.hi, b.hi)
        return lo <= hi ? ArrayIntRange(lo: lo, hi: hi) : a
    }

    var isConst: Int64? { lo == hi ? lo : nil }
    var fitsInSafe53: Bool { lo >= -(Int64(1) << 52) && hi <= (Int64(1) << 52) - 1 }
    var fitsInSMI: Bool { lo >= -268_435_456 && hi <= 268_435_455 }
    var fitsInInt32: Bool { lo >= Int64(Int32.min) && hi <= Int64(Int32.max) }

    static func join(_ a: ArrayIntRange, _ b: ArrayIntRange) -> ArrayIntRange {
        ArrayIntRange(lo: min(a.lo, b.lo), hi: max(a.hi, b.hi))
    }
}

enum ArrayMulNegZeroGuard: Equatable {
    case noGuard
    case lhsNeg
    case rhsNeg
    case eitherNeg
}

enum ArrayHybridNumKind: Equatable {
    case int
    case flt
}

/// Per-instruction hybrid `int64_t` + `double` specialization plan for `.packedDouble` /
/// `.packedSVDouble` loops (keeps array indices, loop counters, and bitwise results in
/// unboxed 64-bit integer registers while element arithmetic stays in unboxed `double` registers).
struct ArrayLoopHybridPlan {
    let liveInIntRegs: [Int]
    let hoistedIntIndices: Set<Int>
    let stateBefore: [[Int: ArrayHybridNumKind]]
    let defIsIntAtPc: Set<Int>
    let allIntRegs: [Int]
    let allFltRegs: [Int]
    let bailoutArithPcs: Set<Int>
    let noOverflowPcs: Set<Int>
    let mulNegZeroGuardAtPc: [Int: ArrayMulNegZeroGuard]
}

/// Preheader linear-IV bounds check elimination plan for single-block counted loops in `int64` mode.
struct ArrayLoopBceCheck: Hashable {
    let slotIdx: Int
    let ivReg: Int
    let offset: Int64 // 0 when accessed before INC_REG, 1 when accessed after INC_REG
}

enum ArrayLoopBceTrips {
    case countdownGE(cntReg: Int)             // while (--cnt >= 0): trips = cnt > 0 ? cnt : 0
    case countdownGT(cntReg: Int)             // while (--cnt > 0):  trips = cnt > 1 ? cnt - 1 : 0
    case countupReg(ivReg: Int, limReg: Int)  // while (iv < lim):   trips = lim > iv ? lim - iv : 0
    case countupLen(ivReg: Int, limSlot: Int) // while (iv < a.len): trips = len > iv ? len - iv : 0
}

struct ArrayLoopBcePlan {
    let trips: ArrayLoopBceTrips
    let checks: [ArrayLoopBceCheck]
    let elidedPcs: Set<Int>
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
    /// Unique `GET_GLOBAL` IC indices for `__ch_to_prop_key` helpers validated in the preheader.
    let toPropKeyICs: [UInt32]
    /// Maps start PC of a fused `GET_GLOBAL __ch_to_prop_key; MOVE; CALL` to `(dstReg, srcReg)`.
    let fusedToPropKeyAtPc: [Int: (dstReg: Int, srcReg: Int)]
    /// Start PCs of elided `if (arr == null) __ch_require_obj(arr)` checks on proven non-null arrays.
    let skipRequireObjPcs: Set<Int>
    /// Instruction PCs skipped inside the versioned loop (tails of fused sequences).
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
    /// Arithmetic PCs statically proven to stay inside `[-2^52, 2^52 - 1]` without overflow in `int64` mode.
    let noOverflowInt64Pcs: Set<Int>
    /// Required `-0.0` guard for each `MUL` PC in `int64` mode (absent means `.eitherNeg`).
    let mulNegZeroGuardAtPc: [Int: ArrayMulNegZeroGuard]
    /// `SET_ELEM` PCs whose stored value is statically proven to fit in 29-bit signed SMI in `int64` mode.
    let noSmiCheckSetElemPcs: Set<Int>
    /// Invariant `liveInNumRegs` statically proven exact integers (no `-0.0`, fits safe53) before the loop.
    let provenExactIntLiveIn: Set<Int>
    /// Optional single-block counted-loop linear-IV preheader bounds check elimination plan (`int64` mode).
    let bcePlan: ArrayLoopBcePlan?
    /// Optional hybrid `int64_t` index/counter + `double` value plan for `.packedDouble`/`.packedSVDouble`.
    let hybridPlan: ArrayLoopHybridPlan?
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
        atoms: [String],
        nregs: Int,
        existingLoopPcs: Set<Int>,
        enclosingSkipPcs: Set<Int> = [],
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
            guard count >= 3 && count <= 240 else { continue }
            if claimedRanges.contains(where: { !(endIdx < $0.0 || loopTopIdx > $0.1) }) { continue }

            let endPc = insts[endIdx].pc + insts[endIdx].len
            if catchPcs.contains(where: { $0 >= loopTopPc && $0 <= endPc }) { continue }
            if existingLoopPcs.contains(where: { $0 >= loopTopPc && $0 < endPc }) { continue }
            if enclosingSkipPcs.contains(where: { $0 > loopTopPc && $0 < endPc }) { continue }

            // Allow multi-level self-contained nested loops: every internal backward jump must stay
            // inside [loopTopPc ..< endPc). Outer nests are claimed first because loopTopPc is sorted.
            var selfContained = true
            for i in loopTopIdx...endIdx {
                let ins = insts[i]
                if isJumpOp(ins.op) && ins.sbx < 0 {
                    let t = ins.pc + ins.len + ins.sbx
                    if t < loopTopPc || t >= endPc {
                        selfContained = false
                        break
                    }
                }
            }
            if !selfContained { continue }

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
                atoms: atoms,
                catchPcs: catchPcs,
                liveness: liveness,
                pcToInstIdx: pcToInstIdx
            ) {
                result[loopTopPc] = spec
                claimedRanges.append((loopTopIdx, endIdx))
                // Ensure every exit PC and bailout-capable PC has a label in the general function body.
                for exitPc in spec.liveInAtExitPc.keys {
                    labelPcs.insert(exitPc)
                }
                for ins in spec.body where specCanBailOut(ins, spec: spec) {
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

    private static func specCanBailOut(_ ins: DecodedInst, spec: ArrayLoopSpec) -> Bool {
        if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) || ins.op == UInt32(CH_OP_SET_ELEM.rawValue) {
            return true
        }
        if spec.fusedToPropKeyAtPc[ins.pc] != nil {
            return true
        }
        if let hp = spec.hybridPlan, hp.bailoutArithPcs.contains(ins.pc) {
            return true
        }
        guard spec.canUseInt64SV else { return false }
        switch ins.op {
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
            return !spec.noOverflowInt64Pcs.contains(ins.pc)
        case UInt32(CH_OP_MUL.rawValue):
            let noOvf = spec.noOverflowInt64Pcs.contains(ins.pc)
            let nz = spec.mulNegZeroGuardAtPc[ins.pc] ?? .eitherNeg
            return !(noOvf && nz == .noGuard)
        default:
            return false
        }
    }

    private static func analyzeLoop(
        insts: [DecodedInst],
        loopTopIdx: Int,
        endIdx: Int,
        consts: [Double],
        atoms: [String],
        catchPcs: Set<Int>,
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
        for ins in body {
            if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) || ins.op == UInt32(CH_OP_SET_ELEM.rawValue) {
                sawElemAccess = true
            }
            if isJumpOp(ins.op) {
                let targetPc = ins.pc + ins.len + ins.sbx
                if pcToBodyIdx[targetPc] != nil {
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

        // Fuse adjacent `GET_UPVAL cellReg, uvIdx; LOAD_CELL dst, cellReg` pairs, elide
        // compound-assignment `if (arr == null) __ch_require_obj(arr)` checks on arrays, and fuse
        // `GET_GLOBAL __ch_to_prop_key; MOVE; CALL` canonical array-index coercions.
        var fusedUpvalCellAtPc: [Int: (dstReg: Int, uvIdx: Int)] = [:]
        var skipRequireObjAtPc: [Int: (idx: Int, objReg: Int)] = [:]
        var fusedToPropKeyAtPc: [Int: (dstReg: Int, srcReg: Int)] = [:]
        var toPropKeyICSet: Set<UInt32> = []
        var toPropKeyICs: [UInt32] = []
        var skippedPcs: Set<Int> = []
        var i = 0
        while i < nBody {
            let ins = body[i]
            // 1. Compound assignment `emitRequireObjectCoercible`:
            //    LOAD_IMM nullReg, 1; EQ cmpReg, objReg, nullReg; JMP_FALSE cmpReg -> body[i+6];
            //    GET_GLOBAL reqBase, "__ch_require_obj"; MOVE reqBase+1, objReg; CALL cmpReg, reqBase, 1
            if i + 6 < nBody,
               ins.op == UInt32(CH_OP_LOAD_IMM.rawValue), ins.b == 1,
               body[i + 1].op == UInt32(CH_OP_EQ.rawValue), body[i + 1].c == ins.a,
               body[i + 2].op == UInt32(CH_OP_JMP_FALSE.rawValue), body[i + 2].a == body[i + 1].a,
               body[i + 2].pc + body[i + 2].len + body[i + 2].sbx == body[i + 6].pc,
               body[i + 3].op == UInt32(CH_OP_GET_GLOBAL.rawValue),
               Int(body[i + 3].extAtom) < atoms.count, atoms[Int(body[i + 3].extAtom)] == "__ch_require_obj",
               body[i + 4].op == UInt32(CH_OP_MOVE.rawValue), body[i + 4].a == body[i + 3].a + 1, body[i + 4].b == body[i + 1].b,
               body[i + 5].op == UInt32(CH_OP_CALL.rawValue), body[i + 5].b == body[i + 3].a, body[i + 5].c == 1,
               !(1...5).contains(where: { internalLabelPcs.contains(body[i + $0].pc) }) {
                let liveAfter = liveness.liveIn[loopTopIdx + i + 6]
                let scratchRegs = [ins.a, body[i + 1].a, body[i + 3].a, body[i + 4].a, body[i + 5].a]
                if scratchRegs.allSatisfy({ !liveAfter.contains($0) }) {
                    skipRequireObjAtPc[ins.pc] = (idx: i, objReg: body[i + 1].b)
                    for k in 1...5 { skippedPcs.insert(body[i + k].pc) }
                    i += 6
                    continue
                }
            }
            // 2. Compound assignment `emitToPropKey`:
            //    GET_GLOBAL base, "__ch_to_prop_key"; MOVE base+1, rawReg; CALL keyReg, base, 1
            if i + 2 < nBody,
               ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue),
               Int(ins.extAtom) < atoms.count, atoms[Int(ins.extAtom)] == "__ch_to_prop_key",
               body[i + 1].op == UInt32(CH_OP_MOVE.rawValue), body[i + 1].a == ins.a + 1,
               body[i + 2].op == UInt32(CH_OP_CALL.rawValue), body[i + 2].b == ins.a, body[i + 2].c == 1,
               !internalLabelPcs.contains(body[i + 1].pc),
               !internalLabelPcs.contains(body[i + 2].pc) {
                let keyReg = body[i + 2].a
                let rawReg = body[i + 1].b
                let liveAfter = liveness.liveOut[loopTopIdx + i + 2]
                let baseDead = (ins.a == keyReg) || !liveAfter.contains(ins.a)
                let argDead = (ins.a + 1 == keyReg) || !liveAfter.contains(ins.a + 1)
                if baseDead && argDead {
                    fusedToPropKeyAtPc[ins.pc] = (dstReg: keyReg, srcReg: rawReg)
                    if toPropKeyICSet.insert(ins.extIC).inserted {
                        toPropKeyICs.append(ins.extIC)
                    }
                    skippedPcs.insert(body[i + 1].pc)
                    skippedPcs.insert(body[i + 2].pc)
                    i += 3
                    continue
                }
            }
            // 3. Fused upvalue cell read `GET_UPVAL cellReg, uvIdx; LOAD_CELL dst, cellReg`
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
        let skipRequireObjPcs = Set(skipRequireObjAtPc.keys)
        @inline(__always) func nextBodyIdx(_ idx: Int) -> Int {
            let pc = body[idx].pc
            if fusedUpvalCellAtPc[pc] != nil { return idx + 2 }
            if fusedToPropKeyAtPc[pc] != nil { return idx + 3 }
            if skipRequireObjPcs.contains(pc) { return idx + 6 }
            return idx + 1
        }

        // Validate every instruction opcode and collect written registers + candidate invariant sources.
        var writtenRegs: Set<Int> = []
        var readRegs: Set<Int> = []
        var localCellRegs: Set<Int> = []
        var canUseInt64SV = true

        for ins in body {
            if skippedPcs.contains(ins.pc) { continue }
            if let req = skipRequireObjAtPc[ins.pc] {
                readRegs.insert(req.objReg)
                continue
            }
            if let tpk = fusedToPropKeyAtPc[ins.pc] {
                writtenRegs.insert(tpk.dstReg)
                readRegs.insert(tpk.srcReg)
                continue
            }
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
        while srcChanged && srcIter < 32 {
            srcChanged = false
            srcIter += 1
            for idx in 0..<nBody {
                guard srcReached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var cur = srcBefore[idx]
                let nextIdx = nextBodyIdx(idx)
                if skipRequireObjPcs.contains(ins.pc) {
                    // Proven non-null array check elided in versioned loop.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    cur.removeValue(forKey: tpk.dstReg)
                } else if let fused = fusedUpvalCellAtPc[ins.pc] {
                    cur[fused.dstReg] = .upvalCell(fused.uvIdx)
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
        // Every elided `if (arr == null) __ch_require_obj(arr)` must target a proven preheader array.
        for (_, req) in skipRequireObjAtPc {
            guard srcReached[req.idx], let s = srcBefore[req.idx][req.objReg], arraySources.contains(s) else {
                return nil
            }
        }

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
            if skipRequireObjPcs.contains(ins.pc) || fusedToPropKeyAtPc[ins.pc] != nil {
                continue
            }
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
            if skipRequireObjPcs.contains(ins.pc) { continue }
            if let tpk = fusedToPropKeyAtPc[ins.pc] {
                writtenAsNum.insert(tpk.dstReg)
                continue
            }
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
        while changed && iter < 32 {
            changed = false
            iter += 1
            for idx in 0..<nBody {
                guard reached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var st = stateBefore[idx]
                let fallthroughIdx = nextBodyIdx(idx)

                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check on proven non-null array.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    guard st[tpk.srcReg] == .num else { return nil }
                    st[tpk.dstReg] = .num
                } else if let hs = hoistedScalarAtPc[ins.pc] {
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
                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    allNumSet.insert(tpk.dstReg)
                } else if let hs = hoistedScalarAtPc[ins.pc] {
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

            // Verify bailout syncability for every potentially bailout-capable op (including hybrid int64 arith & toPropKey).
            if !skippedPcs.contains(ins.pc) && (canBailOut(ins.op, int64Mode: true) || fusedToPropKeyAtPc[ins.pc] != nil) {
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

        // Sound interval range analysis for PACKED_SV int64 mode to eliminate provably redundant
        // 53-bit overflow checks, __builtin_mul_overflow/smulh, -0.0 guards, and SMI store bounds.
        let int64Ranges = canUseInt64SV
            ? analyzeInt64Ranges(
                insts: insts,
                loopTopIdx: loopTopIdx,
                body: body,
                consts: consts,
                catchPcs: catchPcs,
                pcToBodyIdx: pcToBodyIdx,
                skippedPcs: skippedPcs,
                fusedUpvalCellAtPc: fusedUpvalCellAtPc,
                fusedToPropKeyAtPc: fusedToPropKeyAtPc,
                skipRequireObjPcs: skipRequireObjPcs,
                hoistedScalarAtPc: hoistedScalarAtPc,
                hoistedArrayAtPc: hoistedArrayAtPc,
                liveInNumRegs: liveInNumRegs,
                writtenRegs: writtenRegs,
                liveness: liveness,
                internalLabelPcs: internalLabelPcs,
                liveInAtExitPc: liveInAtExitPc,
                fallthroughExitPc: fallthroughExitPc
            )
            : (noOverflow: Set<Int>(), mulNegZero: [Int: ArrayMulNegZeroGuard](), noSmiSetElem: Set<Int>(), provenExactIntLiveIn: Set<Int>())

        let bcePlan: ArrayLoopBcePlan? = canUseInt64SV
            ? analyzeLinearIVBce(
                body: body,
                consts: consts,
                internalLabelPcs: internalLabelPcs,
                skippedPcs: skippedPcs,
                skipRequireObjPcs: skipRequireObjPcs,
                fusedToPropKeyAtPc: fusedToPropKeyAtPc,
                hoistedScalarAtPc: hoistedScalarAtPc,
                hoistedArrayAtPc: hoistedArrayAtPc,
                arraySlotAtPc: arraySlotAtPc,
                liveInNumRegs: Set(liveInNumRegs),
                writtenRegs: writtenRegs
            )
            : nil

        let hybridPlan = analyzeHybridPlan(
            insts: insts,
            loopTopIdx: loopTopIdx,
            body: body,
            consts: consts,
            catchPcs: catchPcs,
            liveness: liveness,
            pcToBodyIdx: pcToBodyIdx,
            skippedPcs: skippedPcs,
            fusedUpvalCellAtPc: fusedUpvalCellAtPc,
            fusedToPropKeyAtPc: fusedToPropKeyAtPc,
            skipRequireObjPcs: skipRequireObjPcs,
            hoistedScalarAtPc: hoistedScalarAtPc,
            hoistedArrayAtPc: hoistedArrayAtPc,
            stateBefore: stateBefore,
            liveInNumRegs: liveInNumRegs,
            writtenRegs: writtenRegs
        )

        return ArrayLoopSpec(
            loopTopPc: loopTopPc,
            loopTopIdx: loopTopIdx,
            body: body,
            arrays: arrays,
            hoistedScalars: hoistedScalars,
            hoistedScalarAtPc: hoistedScalarAtPc,
            hoistedArrayAtPc: hoistedArrayAtPc,
            toPropKeyICs: toPropKeyICs,
            fusedToPropKeyAtPc: fusedToPropKeyAtPc,
            skipRequireObjPcs: skipRequireObjPcs,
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
            canUseInt64SV: canUseInt64SV,
            noOverflowInt64Pcs: int64Ranges.noOverflow,
            mulNegZeroGuardAtPc: int64Ranges.mulNegZero,
            noSmiCheckSetElemPcs: int64Ranges.noSmiSetElem,
            provenExactIntLiveIn: int64Ranges.provenExactIntLiveIn,
            bcePlan: bcePlan,
            hybridPlan: hybridPlan
        )
    }

    private static func analyzeInt64Ranges(
        insts: [DecodedInst],
        loopTopIdx: Int,
        body: [DecodedInst],
        consts: [Double],
        catchPcs: Set<Int>,
        pcToBodyIdx: [Int: Int],
        skippedPcs: Set<Int>,
        fusedUpvalCellAtPc: [Int: (dstReg: Int, uvIdx: Int)],
        fusedToPropKeyAtPc: [Int: (dstReg: Int, srcReg: Int)],
        skipRequireObjPcs: Set<Int>,
        hoistedScalarAtPc: [Int: (dstReg: Int, hoistIdx: Int)],
        hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)],
        liveInNumRegs: [Int],
        writtenRegs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        internalLabelPcs: Set<Int>,
        liveInAtExitPc: [Int: AOTEmitter.RegSet],
        fallthroughExitPc: Int?
    ) -> (noOverflow: Set<Int>, mulNegZero: [Int: ArrayMulNegZeroGuard], noSmiSetElem: Set<Int>, provenExactIntLiveIn: Set<Int>) {
        // 1. Straight-line pre-loop range discovery for loop-invariant registers.
        // Any jump or catch landing pad clears pre-loop facts so only dominating straight-line
        // bitwise/constant definitions immediately preceding `loopTop` propagate into the loop.
        let loopTopPc = insts[loopTopIdx].pc
        var jumpTargets = catchPcs
        var preJumpToLoopTop = false
        for (i, ins) in insts.enumerated() {
            if isJumpOp(ins.op) || ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                let targetPc = ins.pc + ins.len + ins.sbx
                jumpTargets.insert(targetPc)
                if i < loopTopIdx && targetPc == loopTopPc {
                    preJumpToLoopTop = true
                }
            }
        }
        var preRanges: [Int: ArrayIntRange] = [:]
        if !preJumpToLoopTop {
            for i in 0..<loopTopIdx {
                let ins = insts[i]
                if jumpTargets.contains(ins.pc) {
                    preRanges.removeAll()
                }
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue),
                     UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                     UInt32(CH_OP_SET_GLOBAL.rawValue),
                     UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_RET.rawValue),
                     UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue),
                     UInt32(CH_OP_LEAVE_TRY.rawValue):
                    break
                case UInt32(CH_OP_LOAD_INT.rawValue):
                    let v = Int64(ins.sbx)
                    preRanges[ins.a] = ArrayIntRange(lo: v, hi: v)
                case UInt32(CH_OP_LOAD_CONST.rawValue):
                    if ins.bx < consts.count {
                        let d = consts[ins.bx]
                        if d.isFinite && d >= -2147483648.0 && d <= 2147483647.0 && Double(Int64(d)) == d && d.bitPattern != 0x8000_0000_0000_0000 {
                            let v = Int64(d)
                            preRanges[ins.a] = ArrayIntRange(lo: v, hi: v)
                        } else {
                            preRanges.removeValue(forKey: ins.a)
                        }
                    } else {
                        preRanges.removeValue(forKey: ins.a)
                    }
                case UInt32(CH_OP_MOVE.rawValue):
                    if let r = preRanges[ins.b] { preRanges[ins.a] = r } else { preRanges.removeValue(forKey: ins.a) }
                case UInt32(CH_OP_BIT_AND.rawValue):
                    // If execution reaches the loop and `ch_is_number` succeeds on the destination,
                    // any non-throwing BIT_AND with a non-negative int32 constant produces [0, k].
                    if let kb = preRanges[ins.b]?.isConst, kb >= 0 && kb <= Int64(Int32.max) {
                        preRanges[ins.a] = ArrayIntRange(lo: 0, hi: kb)
                    } else if let kc = preRanges[ins.c]?.isConst, kc >= 0 && kc <= Int64(Int32.max) {
                        preRanges[ins.a] = ArrayIntRange(lo: 0, hi: kc)
                    } else {
                        preRanges[ins.a] = .int32
                    }
                case UInt32(CH_OP_SHR.rawValue):
                    if let kc = preRanges[ins.c]?.isConst {
                        let s = Int(UInt32(truncatingIfNeeded: kc) & 31)
                        if let rb = preRanges[ins.b], rb.fitsInInt32 {
                            preRanges[ins.a] = ArrayIntRange(lo: Int64(Int32(rb.lo) >> s), hi: Int64(Int32(rb.hi) >> s))
                        } else {
                            preRanges[ins.a] = ArrayIntRange(lo: Int64(Int32.min >> s), hi: Int64(Int32.max >> s))
                        }
                    } else {
                        preRanges[ins.a] = .int32
                    }
                case UInt32(CH_OP_USHR.rawValue):
                    if let kc = preRanges[ins.c]?.isConst {
                        let s = Int(UInt32(truncatingIfNeeded: kc) & 31)
                        preRanges[ins.a] = ArrayIntRange(lo: 0, hi: Int64(UInt32.max >> s))
                    } else {
                        preRanges[ins.a] = .uint32
                    }
                case UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                    preRanges[ins.a] = .int32
                default:
                    preRanges.removeValue(forKey: ins.a)
                }
            }
        }

        // 2. Fixed-point forward interval analysis over `body` with widening to `.safe53`.
        let nBody = body.count
        var initRange: [Int: ArrayIntRange] = [:]
        var provenExactIntLiveIn: Set<Int> = []
        for r in liveInNumRegs {
            if !writtenRegs.contains(r), let pr = preRanges[r] {
                initRange[r] = pr
                provenExactIntLiveIn.insert(r)
            } else if writtenRegs.contains(r) {
                // Modified live-in integers are guarded to `int44` (`[-2^43, 2^43-1]`) in the
                // preheader (falling back cleanly to the general loop if outside `int44`),
                // allowing carries and counters to stay provably within `safe53`.
                initRange[r] = .int44
            } else {
                initRange[r] = .safe53Guard
            }
        }
        var rangeBefore = Array(repeating: [Int: ArrayIntRange](), count: nBody)
        var reached = Array(repeating: false, count: nBody)
        rangeBefore[0] = initRange
        reached[0] = true

        // Track per-basic-block comparison definitions `cmpReg = (lhs op rhs)` so conditional jumps
        // can narrow branch ranges (e.g. `while (--n >= 0)` narrows `n >= 0` along the loop body)
        // even when the scratch bool register is reused elsewhere in the loop.
        struct CmpFact {
            let op: UInt32
            let lhs: Int
            let rhs: Int
        }
        var cmpForBranch: [Int: CmpFact] = [:]
        do {
            var blockCmp: [Int: CmpFact] = [:]
            func killReg(_ r: Int) {
                blockCmp.removeValue(forKey: r)
                for (k, cf) in blockCmp where cf.lhs == r || cf.rhs == r {
                    blockCmp.removeValue(forKey: k)
                }
            }
            for (idx, ins) in body.enumerated() {
                if internalLabelPcs.contains(ins.pc) {
                    blockCmp.removeAll(keepingCapacity: true)
                }
                if skippedPcs.contains(ins.pc) || skipRequireObjPcs.contains(ins.pc) { continue }
                if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    killReg(tpk.dstReg)
                    continue
                }
                if let hs = hoistedScalarAtPc[ins.pc] {
                    killReg(hs.dstReg)
                    continue
                }
                if let ha = hoistedArrayAtPc[ins.pc] {
                    killReg(ha.dstReg)
                    continue
                }
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue):
                    break
                case UInt32(CH_OP_JMP.rawValue):
                    blockCmp.removeAll(keepingCapacity: true)
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    if let cf = blockCmp[ins.a] {
                        cmpForBranch[idx] = cf
                    }
                    blockCmp.removeAll(keepingCapacity: true)
                case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                    killReg(ins.a)
                    if ins.a != ins.b && ins.a != ins.c {
                        blockCmp[ins.a] = CmpFact(op: ins.op, lhs: ins.b, rhs: ins.c)
                    }
                default:
                    killReg(ins.a)
                }
            }
        }

        func narrowForBranch(_ cur: [Int: ArrayIntRange], branchIdx: Int, condTrue: Bool) -> [Int: ArrayIntRange] {
            guard let cf = cmpForBranch[branchIdx] else { return cur }
            let rl = cur[cf.lhs] ?? .safe53
            let rr = cur[cf.rhs] ?? .safe53
            var out = cur
            let effectiveOp: UInt32
            if condTrue {
                effectiveOp = cf.op
            } else {
                switch cf.op {
                case UInt32(CH_OP_LT.rawValue): effectiveOp = UInt32(CH_OP_GE.rawValue)
                case UInt32(CH_OP_LE.rawValue): effectiveOp = UInt32(CH_OP_GT.rawValue)
                case UInt32(CH_OP_GT.rawValue): effectiveOp = UInt32(CH_OP_LE.rawValue)
                default: effectiveOp = UInt32(CH_OP_LT.rawValue)
                }
            }
            switch effectiveOp {
            case UInt32(CH_OP_GE.rawValue):
                if rr.lo > rl.lo && rr.lo <= rl.hi { out[cf.lhs] = ArrayIntRange(lo: rr.lo, hi: rl.hi) }
                if rl.hi < rr.hi && rr.lo <= rl.hi { out[cf.rhs] = ArrayIntRange(lo: rr.lo, hi: rl.hi) }
            case UInt32(CH_OP_GT.rawValue):
                if rr.lo < Int64.max && rr.lo + 1 > rl.lo && rr.lo + 1 <= rl.hi { out[cf.lhs] = ArrayIntRange(lo: rr.lo + 1, hi: rl.hi) }
                if rl.hi > Int64.min && rl.hi - 1 < rr.hi && rr.lo <= rl.hi - 1 { out[cf.rhs] = ArrayIntRange(lo: rr.lo, hi: rl.hi - 1) }
            case UInt32(CH_OP_LE.rawValue):
                if rr.hi < rl.hi && rl.lo <= rr.hi { out[cf.lhs] = ArrayIntRange(lo: rl.lo, hi: rr.hi) }
                if rl.lo > rr.lo && rl.lo <= rr.hi { out[cf.rhs] = ArrayIntRange(lo: rl.lo, hi: rr.hi) }
            case UInt32(CH_OP_LT.rawValue):
                if rr.hi > Int64.min && rr.hi - 1 < rl.hi && rl.lo <= rr.hi - 1 { out[cf.lhs] = ArrayIntRange(lo: rl.lo, hi: rr.hi - 1) }
                if rl.lo < Int64.max && rl.lo + 1 > rr.lo && rl.lo + 1 <= rr.hi { out[cf.rhs] = ArrayIntRange(lo: rl.lo + 1, hi: rr.hi) }
            default:
                break
            }
            return out
        }

        func evalStep(_ ins: DecodedInst, _ cur: inout [Int: ArrayIntRange]) {
            if skipRequireObjPcs.contains(ins.pc) {
                return
            }
            if let tpk = fusedToPropKeyAtPc[ins.pc] {
                if let r = cur[tpk.srcReg] { cur[tpk.dstReg] = ArrayIntRange.intersect(r, .elemIndex) }
                else { cur[tpk.dstReg] = .elemIndex }
                return
            }
            if let hs = hoistedScalarAtPc[ins.pc] {
                cur[hs.dstReg] = .safe53Guard
                return
            }
            if let ha = hoistedArrayAtPc[ins.pc] {
                cur.removeValue(forKey: ha.dstReg)
                return
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_SET_ELEM.rawValue):
                // Surviving the bounds check proves the index is in [0 .. UInt32.max - 1].
                if let rb = cur[ins.b] { cur[ins.b] = ArrayIntRange.intersect(rb, .elemIndex) }
                else { cur[ins.b] = .elemIndex }
            case UInt32(CH_OP_LOAD_INT.rawValue):
                let v = Int64(ins.sbx)
                cur[ins.a] = ArrayIntRange(lo: v, hi: v)
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                let v = Int64(consts[ins.bx])
                cur[ins.a] = ArrayIntRange(lo: v, hi: v)
            case UInt32(CH_OP_MOVE.rawValue):
                if let r = cur[ins.b] { cur[ins.a] = r } else { cur.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                cur[ins.a] = .uint32
            case UInt32(CH_OP_GET_ELEM.rawValue):
                // Surviving the bounds check proves the index is in [0 .. UInt32.max - 1].
                if ins.c != ins.a {
                    if let rc = cur[ins.c] { cur[ins.c] = ArrayIntRange.intersect(rc, .elemIndex) }
                    else { cur[ins.c] = .elemIndex }
                }
                cur[ins.a] = .smi
            case UInt32(CH_OP_INC_REG.rawValue):
                let ra = cur[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.addingReportingOverflow(1)
                let (hi, o2) = ra.hi.addingReportingOverflow(1)
                let cand = ArrayIntRange(lo: lo, hi: hi)
                cur[ins.a] = (!o1 && !o2 && cand.fitsInSafe53) ? cand : .safe53
            case UInt32(CH_OP_DEC_REG.rawValue):
                let ra = cur[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.subtractingReportingOverflow(1)
                let (hi, o2) = ra.hi.subtractingReportingOverflow(1)
                let cand = ArrayIntRange(lo: lo, hi: hi)
                cur[ins.a] = (!o1 && !o2 && cand.fitsInSafe53) ? cand : .safe53
            case UInt32(CH_OP_ADD.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.addingReportingOverflow(rc.lo)
                let (hi, o2) = rb.hi.addingReportingOverflow(rc.hi)
                let cand = ArrayIntRange(lo: lo, hi: hi)
                cur[ins.a] = (!o1 && !o2 && cand.fitsInSafe53) ? cand : .safe53
            case UInt32(CH_OP_SUB.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.subtractingReportingOverflow(rc.hi)
                let (hi, o2) = rb.hi.subtractingReportingOverflow(rc.lo)
                let cand = ArrayIntRange(lo: lo, hi: hi)
                cur[ins.a] = (!o1 && !o2 && cand.fitsInSafe53) ? cand : .safe53
            case UInt32(CH_OP_MUL.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                let p1 = rb.lo.multipliedReportingOverflow(by: rc.lo)
                let p2 = rb.lo.multipliedReportingOverflow(by: rc.hi)
                let p3 = rb.hi.multipliedReportingOverflow(by: rc.lo)
                let p4 = rb.hi.multipliedReportingOverflow(by: rc.hi)
                if !p1.overflow && !p2.overflow && !p3.overflow && !p4.overflow {
                    let cand = ArrayIntRange(
                        lo: min(min(p1.partialValue, p2.partialValue), min(p3.partialValue, p4.partialValue)),
                        hi: max(max(p1.partialValue, p2.partialValue), max(p3.partialValue, p4.partialValue))
                    )
                    cur[ins.a] = cand.fitsInSafe53 ? cand : .safe53
                } else {
                    cur[ins.a] = .safe53
                }
            case UInt32(CH_OP_BIT_AND.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                if let kc = rc.isConst, kc >= 0 && kc <= Int64(Int32.max) {
                    let hi = (rb.lo >= 0 && rb.hi <= Int64(Int32.max)) ? min(kc, rb.hi) : kc
                    cur[ins.a] = ArrayIntRange(lo: 0, hi: hi)
                } else if let kb = rb.isConst, kb >= 0 && kb <= Int64(Int32.max) {
                    let hi = (rc.lo >= 0 && rc.hi <= Int64(Int32.max)) ? min(kb, rc.hi) : kb
                    cur[ins.a] = ArrayIntRange(lo: 0, hi: hi)
                } else if rb.lo >= 0 && rb.hi <= Int64(Int32.max) && rc.lo >= 0 && rc.hi <= Int64(Int32.max) {
                    cur[ins.a] = ArrayIntRange(lo: 0, hi: min(rb.hi, rc.hi))
                } else {
                    cur[ins.a] = .int32
                }
            case UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                if rb.lo >= 0 && rb.hi <= Int64(Int32.max) && rc.lo >= 0 && rc.hi <= Int64(Int32.max) {
                    cur[ins.a] = ArrayIntRange(lo: 0, hi: Int64(Int32.max))
                } else {
                    cur[ins.a] = .int32
                }
            case UInt32(CH_OP_BIT_NOT.rawValue):
                cur[ins.a] = .int32
            case UInt32(CH_OP_SHR.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                if let kc = rc.isConst {
                    let s = Int(UInt32(truncatingIfNeeded: kc) & 31)
                    if rb.fitsInInt32 {
                        cur[ins.a] = ArrayIntRange(lo: Int64(Int32(rb.lo) >> s), hi: Int64(Int32(rb.hi) >> s))
                    } else {
                        cur[ins.a] = ArrayIntRange(lo: Int64(Int32.min >> s), hi: Int64(Int32.max >> s))
                    }
                } else {
                    cur[ins.a] = .int32
                }
            case UInt32(CH_OP_USHR.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                if let kc = rc.isConst {
                    let s = Int(UInt32(truncatingIfNeeded: kc) & 31)
                    if rb.lo >= 0 && rb.hi <= Int64(UInt32.max) {
                        cur[ins.a] = ArrayIntRange(lo: Int64(UInt32(rb.lo) >> s), hi: Int64(UInt32(rb.hi) >> s))
                    } else {
                        cur[ins.a] = ArrayIntRange(lo: 0, hi: Int64(UInt32.max >> s))
                    }
                } else {
                    cur[ins.a] = .uint32
                }
            case UInt32(CH_OP_SHL.rawValue):
                let rb = cur[ins.b] ?? .safe53
                let rc = cur[ins.c] ?? .safe53
                if let kc = rc.isConst {
                    let s = Int(UInt32(truncatingIfNeeded: kc) & 31)
                    if s == 0 {
                        cur[ins.a] = rb.fitsInInt32 ? rb : .int32
                    } else if rb.lo >= Int64(Int32.min >> s) && rb.hi <= Int64(Int32.max >> s) {
                        cur[ins.a] = ArrayIntRange(lo: rb.lo << s, hi: rb.hi << s)
                    } else {
                        cur[ins.a] = .int32
                    }
                } else {
                    cur[ins.a] = .int32
                }
            default:
                cur.removeValue(forKey: ins.a)
            }
        }

        var changed = true
        var iter = 0
        while changed && iter < 16 {
            changed = false
            iter += 1
            let widen = iter >= 4
            for idx in 0..<nBody {
                guard reached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var cur = rangeBefore[idx]
                let fallthroughIdx = (fusedUpvalCellAtPc[ins.pc] != nil) ? (idx + 2)
                    : (fusedToPropKeyAtPc[ins.pc] != nil ? (idx + 3) : (skipRequireObjPcs.contains(ins.pc) ? (idx + 6) : (idx + 1)))
                evalStep(ins, &cur)

                func mergeInto(_ sIdx: Int, _ edgeState: [Int: ArrayIntRange]) {
                    if !reached[sIdx] {
                        reached[sIdx] = true
                        rangeBefore[sIdx] = edgeState
                        changed = true
                        return
                    }
                    var merged = rangeBefore[sIdx]
                    var anyDiff = false
                    let allKeys = Set(merged.keys).union(edgeState.keys)
                    let canWiden = widen && (sIdx == 0 || internalLabelPcs.contains(body[sIdx].pc))
                    for r in allKeys {
                        let a = merged[r]
                        let b = edgeState[r]
                        let next: ArrayIntRange?
                        if let ra = a, let rb = b {
                            let j = ArrayIntRange.join(ra, rb)
                            next = (canWiden && j != ra) ? .safe53 : j
                        } else {
                            next = .safe53
                        }
                        if next != a {
                            merged[r] = next
                            anyDiff = true
                        }
                    }
                    if anyDiff {
                        rangeBefore[sIdx] = merged
                        changed = true
                    }
                }

                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) {
                        if let tIdx = pcToBodyIdx[targetPc] {
                            mergeInto(tIdx, narrowForBranch(cur, branchIdx: idx, condTrue: false))
                        }
                        if fallthroughIdx < nBody {
                            mergeInto(fallthroughIdx, narrowForBranch(cur, branchIdx: idx, condTrue: true))
                        }
                    } else if ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                        if let tIdx = pcToBodyIdx[targetPc] {
                            mergeInto(tIdx, narrowForBranch(cur, branchIdx: idx, condTrue: true))
                        }
                        if fallthroughIdx < nBody {
                            mergeInto(fallthroughIdx, narrowForBranch(cur, branchIdx: idx, condTrue: false))
                        }
                    } else {
                        if let tIdx = pcToBodyIdx[targetPc] { mergeInto(tIdx, cur) }
                    }
                } else if fallthroughIdx < nBody {
                    mergeInto(fallthroughIdx, cur)
                }
            }
        }
        guard !changed else {
            return ([], [:], [], [])
        }

        // 2b. Compute proven overflow-free instructions from converged `rangeBefore`.
        var noOverflow: Set<Int> = []
        var mulNeedsRangeNegZero: [Int: ArrayMulNegZeroGuard] = [:]
        var noSmiSetElem: Set<Int> = []
        for idx in 0..<nBody {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) || hoistedScalarAtPc[ins.pc] != nil || hoistedArrayAtPc[ins.pc] != nil {
                continue
            }
            let st = rangeBefore[idx]
            switch ins.op {
            case UInt32(CH_OP_INC_REG.rawValue):
                let ra = st[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.addingReportingOverflow(1)
                let (hi, o2) = ra.hi.addingReportingOverflow(1)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 {
                    noOverflow.insert(ins.pc)
                }
            case UInt32(CH_OP_DEC_REG.rawValue):
                let ra = st[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.subtractingReportingOverflow(1)
                let (hi, o2) = ra.hi.subtractingReportingOverflow(1)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 {
                    noOverflow.insert(ins.pc)
                }
            case UInt32(CH_OP_ADD.rawValue):
                let rb = st[ins.b] ?? .safe53
                let rc = st[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.addingReportingOverflow(rc.lo)
                let (hi, o2) = rb.hi.addingReportingOverflow(rc.hi)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 {
                    noOverflow.insert(ins.pc)
                }
            case UInt32(CH_OP_SUB.rawValue):
                let rb = st[ins.b] ?? .safe53
                let rc = st[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.subtractingReportingOverflow(rc.hi)
                let (hi, o2) = rb.hi.subtractingReportingOverflow(rc.lo)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 {
                    noOverflow.insert(ins.pc)
                }
            case UInt32(CH_OP_MUL.rawValue):
                let rb = st[ins.b] ?? .safe53
                let rc = st[ins.c] ?? .safe53
                let p1 = rb.lo.multipliedReportingOverflow(by: rc.lo)
                let p2 = rb.lo.multipliedReportingOverflow(by: rc.hi)
                let p3 = rb.hi.multipliedReportingOverflow(by: rc.lo)
                let p4 = rb.hi.multipliedReportingOverflow(by: rc.hi)
                if !p1.overflow && !p2.overflow && !p3.overflow && !p4.overflow {
                    let cand = ArrayIntRange(
                        lo: min(min(p1.partialValue, p2.partialValue), min(p3.partialValue, p4.partialValue)),
                        hi: max(max(p1.partialValue, p2.partialValue), max(p3.partialValue, p4.partialValue))
                    )
                    if cand.fitsInSafe53 {
                        noOverflow.insert(ins.pc)
                    }
                }
                let bNeg = rb.lo < 0, bZero = rb.lo <= 0 && rb.hi >= 0
                let cNeg = rc.lo < 0, cZero = rc.lo <= 0 && rc.hi >= 0
                let lhsZeroNeg = bNeg && cZero
                let rhsZeroNeg = cNeg && bZero
                if !lhsZeroNeg && !rhsZeroNeg {
                    mulNeedsRangeNegZero[ins.pc] = .noGuard
                } else if lhsZeroNeg && !rhsZeroNeg {
                    mulNeedsRangeNegZero[ins.pc] = .lhsNeg
                } else if !lhsZeroNeg && rhsZeroNeg {
                    mulNeedsRangeNegZero[ins.pc] = .rhsNeg
                } else {
                    mulNeedsRangeNegZero[ins.pc] = .eitherNeg
                }
            case UInt32(CH_OP_SET_ELEM.rawValue):
                let rc = st[ins.c] ?? .safe53
                if rc.fitsInSMI {
                    noSmiSetElem.insert(ins.pc)
                }
            default:
                break
            }
        }

        // 3. Backward -0.0 observability pass for MUL in int64 mode: a MUL whose result only flows
        //    into bitwise ops, comparisons, array indices, or `ADD(nonNegZero, x)` (and is dead at
        //    every loop exit, plus any enclosing try/catch handler) can never observe `-0.0` in JS,
        //    even across a mid-loop bailout back into the same general bytecode.
        let hasOuterCatch = !catchPcs.isEmpty
        var nonNegZeroAt = Array(repeating: Set<Int>(), count: nBody)
        let invariantNonNegZero = Set(liveInNumRegs).subtracting(writtenRegs)
        if nBody > 0 {
            nonNegZeroAt[0] = invariantNonNegZero
        }
        for idx in 0..<nBody {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) { continue }
            let fallthroughIdx = (fusedUpvalCellAtPc[ins.pc] != nil) ? (idx + 2)
                : (fusedToPropKeyAtPc[ins.pc] != nil ? (idx + 3) : (skipRequireObjPcs.contains(ins.pc) ? (idx + 6) : (idx + 1)))
            if idx > 0 && internalLabelPcs.contains(ins.pc) {
                nonNegZeroAt[idx] = invariantNonNegZero
            }
            var nnz = nonNegZeroAt[idx]
            if skipRequireObjPcs.contains(ins.pc) {
                // Elided null check.
            } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                nnz.insert(tpk.dstReg)
            } else if let hs = hoistedScalarAtPc[ins.pc] {
                nnz.insert(hs.dstReg)
            } else if let ha = hoistedArrayAtPc[ins.pc] {
                nnz.remove(ha.dstReg)
            } else {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_SET_ELEM.rawValue):
                    break
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                     UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                     UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                     UInt32(CH_OP_DEC_REG.rawValue):
                    nnz.insert(ins.a)
                case UInt32(CH_OP_MOVE.rawValue):
                    if nnz.contains(ins.b) { nnz.insert(ins.a) } else { nnz.remove(ins.a) }
                case UInt32(CH_OP_ADD.rawValue):
                    if nnz.contains(ins.b) || nnz.contains(ins.c) { nnz.insert(ins.a) } else { nnz.remove(ins.a) }
                case UInt32(CH_OP_SUB.rawValue):
                    if nnz.contains(ins.b) { nnz.insert(ins.a) } else { nnz.remove(ins.a) }
                case UInt32(CH_OP_MUL.rawValue):
                    if mulNeedsRangeNegZero[ins.pc] == .noGuard { nnz.insert(ins.a) } else { nnz.remove(ins.a) }
                default:
                    nnz.remove(ins.a)
                }
            }
            if fallthroughIdx < nBody && !isJumpOp(ins.op) && !internalLabelPcs.contains(body[fallthroughIdx].pc) {
                nonNegZeroAt[fallthroughIdx] = nnz
            }
        }
        var nzObsIn = Array(repeating: Set<Int>(), count: nBody)
        var nzObsOut = Array(repeating: Set<Int>(), count: nBody)
        var nzChanged = true
        var nzIter = 0
        while nzChanged && nzIter < 32 {
            nzChanged = false
            nzIter += 1
            for idx in stride(from: nBody - 1, through: 0, by: -1) {
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                let fallthroughIdx = (fusedUpvalCellAtPc[ins.pc] != nil) ? (idx + 2)
                    : (fusedToPropKeyAtPc[ins.pc] != nil ? (idx + 3) : (skipRequireObjPcs.contains(ins.pc) ? (idx + 6) : (idx + 1)))
                var outSet: Set<Int> = []
                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] {
                        outSet.formUnion(nzObsIn[tIdx])
                    } else if let exitLive = liveInAtExitPc[targetPc] {
                        for r in 0..<256 where exitLive.contains(r) { outSet.insert(r) }
                    }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) {
                        if fallthroughIdx < nBody {
                            outSet.formUnion(nzObsIn[fallthroughIdx])
                        } else if let ftPc = fallthroughExitPc, let exitLive = liveInAtExitPc[ftPc] {
                            for r in 0..<256 where exitLive.contains(r) { outSet.insert(r) }
                        }
                    }
                } else if fallthroughIdx < nBody {
                    outSet.formUnion(nzObsIn[fallthroughIdx])
                } else if let ftPc = fallthroughExitPc, let exitLive = liveInAtExitPc[ftPc] {
                    for r in 0..<256 where exitLive.contains(r) { outSet.insert(r) }
                }
                nzObsOut[idx] = outSet
                var cur = outSet
                @inline(__always) func markCatchLive() {
                    if hasOuterCatch {
                        for r in 0..<256 where liveness.liveIn[loopTopIdx + idx].contains(r) { cur.insert(r) }
                    }
                }
                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    cur.remove(tpk.dstReg)
                    markCatchLive()
                } else if let hs = hoistedScalarAtPc[ins.pc] {
                    cur.remove(hs.dstReg)
                } else if let ha = hoistedArrayAtPc[ins.pc] {
                    cur.remove(ha.dstReg)
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        break
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        cur.remove(ins.a)
                        markCatchLive()
                    case UInt32(CH_OP_SET_ELEM.rawValue):
                        cur.insert(ins.c)
                        markCatchLive()
                    case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                         UInt32(CH_OP_USHR.rawValue),
                         UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                         UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                         UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                         UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_NOT.rawValue):
                        cur.remove(ins.a)
                    case UInt32(CH_OP_MOVE.rawValue):
                        let obs = cur.remove(ins.a) != nil
                        if obs { cur.insert(ins.b) }
                    case UInt32(CH_OP_ADD.rawValue):
                        let obs = cur.remove(ins.a) != nil
                        if obs {
                            // IEEE-754: `nonNegZero + x` is NEVER `-0.0`, even if `x` is `-0.0`.
                            let bNnz = nonNegZeroAt[idx].contains(ins.b)
                            let cNnz = nonNegZeroAt[idx].contains(ins.c)
                            if !bNnz && !cNnz {
                                cur.insert(ins.b)
                                cur.insert(ins.c)
                            }
                        }
                    case UInt32(CH_OP_SUB.rawValue):
                        let obs = cur.remove(ins.a) != nil
                        if obs { cur.insert(ins.b); cur.insert(ins.c) }
                    case UInt32(CH_OP_MUL.rawValue):
                        let obs = cur.remove(ins.a) != nil
                        if obs { cur.insert(ins.b); cur.insert(ins.c) }
                    case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                        // `x + 1` or `x - 1` cannot turn `-0.0` into `-0.0`.
                        cur.remove(ins.a)
                    default:
                        cur.remove(ins.a)
                    }
                }
                if cur != nzObsIn[idx] {
                    nzObsIn[idx] = cur
                    nzChanged = true
                }
            }
        }

        var mulNegZero: [Int: ArrayMulNegZeroGuard] = [:]
        for idx in 0..<nBody {
            let ins = body[idx]
            guard ins.op == UInt32(CH_OP_MUL.rawValue),
                  let rangeGuard = mulNeedsRangeNegZero[ins.pc] else { continue }
            if !nzChanged && !nzObsOut[idx].contains(ins.a) {
                mulNegZero[ins.pc] = .noGuard
            } else {
                mulNegZero[ins.pc] = rangeGuard
            }
        }
        return (noOverflow, mulNegZero, noSmiSetElem, provenExactIntLiveIn)
    }

    /// Detects single-block counted loops (`while (--n >= 0)`, `while (--n > 0)`, `while (i < lim)`,
    /// `while (i < arr.length)`) and proves preheader bounds checks for monotonic `INC_REG` induction
    /// variables (including `MOVE` aliases taken before/after `INC_REG`, as in `a[i++]` / `w[j++] = v`).
    private static func analyzeLinearIVBce(
        body: [DecodedInst],
        consts: [Double],
        internalLabelPcs: Set<Int>,
        skippedPcs: Set<Int>,
        skipRequireObjPcs: Set<Int>,
        fusedToPropKeyAtPc: [Int: (dstReg: Int, srcReg: Int)],
        hoistedScalarAtPc: [Int: (dstReg: Int, hoistIdx: Int)],
        hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)],
        arraySlotAtPc: [Int: Int],
        liveInNumRegs: Set<Int>,
        writtenRegs: Set<Int>
    ) -> ArrayLoopBcePlan? {
        let nBody = body.count
        guard nBody >= 5 else { return nil }
        let loopTopPc = body[0].pc
        guard internalLabelPcs.count == 1 && internalLabelPcs.contains(loopTopPc) else { return nil }
        let lastInst = body[nBody - 1]
        guard lastInst.op == UInt32(CH_OP_JMP.rawValue),
              lastInst.pc + lastInst.len + lastInst.sbx == loopTopPc else { return nil }

        func isZeroConst(_ ins: DecodedInst) -> Bool {
            if ins.op == UInt32(CH_OP_LOAD_INT.rawValue) { return ins.sbx == 0 }
            if ins.op == UInt32(CH_OP_LOAD_CONST.rawValue) && ins.bx < consts.count {
                return consts[ins.bx] == 0.0 && consts[ins.bx].bitPattern != 0x8000_0000_0000_0000
            }
            return false
        }

        // Match loop header exit pattern.
        var trips: ArrayLoopBceTrips? = nil
        var headerEndIdx = -1
        var headerDefRegs: Set<Int> = []
        var countdownCntReg: Int? = nil
        var countupIvReg: Int? = nil

        // Pattern 1: DEC_REG cnt; LOAD_INT/CONST zero, 0; GE/GT cmp, cnt, zero; JMP_FALSE cmp -> exit
        if body[0].op == UInt32(CH_OP_DEC_REG.rawValue),
           isZeroConst(body[1]),
           (body[2].op == UInt32(CH_OP_GE.rawValue) || body[2].op == UInt32(CH_OP_GT.rawValue)),
           body[2].b == body[0].a, body[2].c == body[1].a,
           body[3].op == UInt32(CH_OP_JMP_FALSE.rawValue), body[3].a == body[2].a,
           liveInNumRegs.contains(body[0].a) {
            let exitTarget = body[3].pc + body[3].len + body[3].sbx
            if exitTarget < loopTopPc || exitTarget >= lastInst.pc + lastInst.len {
                let cntReg = body[0].a
                if body[1].a != cntReg && body[2].a != cntReg {
                    trips = body[2].op == UInt32(CH_OP_GE.rawValue)
                        ? .countdownGE(cntReg: cntReg)
                        : .countdownGT(cntReg: cntReg)
                    headerEndIdx = 3
                    countdownCntReg = cntReg
                    headerDefRegs = [cntReg, body[1].a, body[2].a]
                }
            }
        }
        // Pattern 2a: LT cmp, iv, lim; JMP_FALSE cmp -> exit (invariant lim)
        if trips == nil,
           body[0].op == UInt32(CH_OP_LT.rawValue),
           body[1].op == UInt32(CH_OP_JMP_FALSE.rawValue), body[1].a == body[0].a,
           liveInNumRegs.contains(body[0].b),
           liveInNumRegs.contains(body[0].c), !writtenRegs.contains(body[0].c),
           body[0].b != body[0].c {
            let exitTarget = body[1].pc + body[1].len + body[1].sbx
            if exitTarget < loopTopPc || exitTarget >= lastInst.pc + lastInst.len {
                trips = .countupReg(ivReg: body[0].b, limReg: body[0].c)
                headerEndIdx = 1
                countupIvReg = body[0].b
                headerDefRegs = [body[0].a]
            }
        }
        // Pattern 2b: GET_LENGTH lim, arr; LT cmp, iv, lim; JMP_FALSE cmp -> exit
        if trips == nil,
           body[0].op == UInt32(CH_OP_GET_LENGTH.rawValue),
           let limSlot = arraySlotAtPc[body[0].pc],
           body[1].op == UInt32(CH_OP_LT.rawValue), body[1].c == body[0].a,
           body[2].op == UInt32(CH_OP_JMP_FALSE.rawValue), body[2].a == body[1].a,
           liveInNumRegs.contains(body[1].b), body[1].b != body[0].a {
            let exitTarget = body[2].pc + body[2].len + body[2].sbx
            if exitTarget < loopTopPc || exitTarget >= lastInst.pc + lastInst.len {
                trips = .countupLen(ivReg: body[1].b, limSlot: limSlot)
                headerEndIdx = 2
                countupIvReg = body[1].b
                headerDefRegs = [body[0].a, body[1].a]
            }
        }
        guard let bceTrips = trips, headerEndIdx >= 1, headerEndIdx + 1 < nBody - 1 else {
            return nil
        }

        // Verify the rest of the loop body is a single straight-line basic block and count writes per register.
        var incIdxForReg: [Int: Int] = [:]
        var writeCount: [Int: Int] = [:]
        func noteWrite(_ r: Int, idx: Int, isInc: Bool) {
            writeCount[r, default: 0] += 1
            if isInc { incIdxForReg[r] = idx }
        }
        for idx in (headerEndIdx + 1)..<(nBody - 1) {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) || skipRequireObjPcs.contains(ins.pc) { continue }
            if isJumpOp(ins.op) { return nil }
            if let tpk = fusedToPropKeyAtPc[ins.pc] {
                noteWrite(tpk.dstReg, idx: idx, isInc: false)
                continue
            }
            if let hs = hoistedScalarAtPc[ins.pc] {
                noteWrite(hs.dstReg, idx: idx, isInc: false)
                continue
            }
            if let ha = hoistedArrayAtPc[ins.pc] {
                noteWrite(ha.dstReg, idx: idx, isInc: false)
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue):
                break
            case UInt32(CH_OP_INC_REG.rawValue):
                noteWrite(ins.a, idx: idx, isInc: true)
            default:
                noteWrite(ins.a, idx: idx, isInc: false)
            }
        }

        if let cnt = countdownCntReg, (writeCount[cnt] ?? 0) != 0 {
            return nil
        }
        if let civ = countupIvReg {
            guard writeCount[civ] == 1, incIdxForReg[civ] != nil, !headerDefRegs.contains(civ) else {
                return nil
            }
        }

        // Any live-in num reg written ONLY once in the body by `INC_REG` (and not written in the header)
        // is a monotonic step-+1 induction variable (`iv_k = iv0 + k`).
        var stepOneIVs: Set<Int> = []
        for r in liveInNumRegs {
            if !headerDefRegs.contains(r), writeCount[r] == 1, incIdxForReg[r] != nil {
                stepOneIVs.insert(r)
            }
        }
        guard !stepOneIVs.isEmpty else { return nil }

        // Forward single-block alias tracking: maps reg -> (ivReg, offset in {0, 1}).
        var ivAlias: [Int: (ivReg: Int, offset: Int64)] = [:]
        for r in stepOneIVs { ivAlias[r] = (ivReg: r, offset: 0) }

        var checks: [ArrayLoopBceCheck] = []
        var checkSet: Set<ArrayLoopBceCheck> = []
        var elidedPcs: Set<Int> = []

        for idx in (headerEndIdx + 1)..<(nBody - 1) {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) || skipRequireObjPcs.contains(ins.pc) { continue }
            if let tpk = fusedToPropKeyAtPc[ins.pc] {
                if let a = ivAlias[tpk.srcReg] { ivAlias[tpk.dstReg] = a } else { ivAlias.removeValue(forKey: tpk.dstReg) }
                continue
            }
            if let hs = hoistedScalarAtPc[ins.pc] {
                ivAlias.removeValue(forKey: hs.dstReg)
                continue
            }
            if let ha = hoistedArrayAtPc[ins.pc] {
                ivAlias.removeValue(forKey: ha.dstReg)
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                if let a = ivAlias[ins.b] { ivAlias[ins.a] = a } else { ivAlias.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_INC_REG.rawValue):
                if stepOneIVs.contains(ins.a) {
                    ivAlias[ins.a] = (ivReg: ins.a, offset: 1)
                } else {
                    ivAlias.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                if let sIdx = arraySlotAtPc[ins.pc], let a = ivAlias[ins.c] {
                    let chk = ArrayLoopBceCheck(slotIdx: sIdx, ivReg: a.ivReg, offset: a.offset)
                    if checkSet.insert(chk).inserted { checks.append(chk) }
                    elidedPcs.insert(ins.pc)
                }
                ivAlias.removeValue(forKey: ins.a)
            case UInt32(CH_OP_SET_ELEM.rawValue):
                if let sIdx = arraySlotAtPc[ins.pc], let a = ivAlias[ins.b] {
                    let chk = ArrayLoopBceCheck(slotIdx: sIdx, ivReg: a.ivReg, offset: a.offset)
                    if checkSet.insert(chk).inserted { checks.append(chk) }
                    elidedPcs.insert(ins.pc)
                }
            default:
                ivAlias.removeValue(forKey: ins.a)
            }
        }
        guard !elidedPcs.isEmpty else { return nil }
        return ArrayLoopBcePlan(trips: bceTrips, checks: checks, elidedPcs: elidedPcs)
    }

    private static func isExactInt32Const(_ d: Double) -> Bool {
        d.isFinite && d >= -2147483648.0 && d <= 2147483647.0 && Double(Int64(d)) == d && d.bitPattern != 0x8000_0000_0000_0000
    }

    private static func analyzeHybridPlan(
        insts: [DecodedInst],
        loopTopIdx: Int,
        body: [DecodedInst],
        consts: [Double],
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToBodyIdx: [Int: Int],
        skippedPcs: Set<Int>,
        fusedUpvalCellAtPc: [Int: (dstReg: Int, uvIdx: Int)],
        fusedToPropKeyAtPc: [Int: (dstReg: Int, srcReg: Int)],
        skipRequireObjPcs: Set<Int>,
        hoistedScalarAtPc: [Int: (dstReg: Int, hoistIdx: Int)],
        hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)],
        stateBefore: [[Int: ArrayLoopValKind]],
        liveInNumRegs: [Int],
        writtenRegs: Set<Int>
    ) -> ArrayLoopHybridPlan? {
        let nBody = body.count
        let liveInNumSet = Set(liveInNumRegs)
        let invariantLiveIn = liveInNumSet.subtracting(writtenRegs)
        @inline(__always) func nextIdx(_ idx: Int) -> Int {
            let pc = body[idx].pc
            if fusedUpvalCellAtPc[pc] != nil { return idx + 2 }
            if fusedToPropKeyAtPc[pc] != nil { return idx + 3 }
            if skipRequireObjPcs.contains(pc) { return idx + 6 }
            return idx + 1
        }

        // Step A1: Forward float-taint & source-origin pass so real float scalars (like invC, a,
        // Wdt0, Wp5, h) are never speculatively guarded as integers in the preheader.
        enum ScalarOrigin: Equatable {
            case liveIn(Int)
            case hoist(Int)
        }
        var floatBefore = Array(repeating: Set<Int>(), count: nBody)
        var intDefBefore = Array(repeating: Set<Int>(), count: nBody)
        var originBefore = Array(repeating: [Int: ScalarOrigin](), count: nBody)
        var reachedA = Array(repeating: false, count: nBody)
        reachedA[0] = true
        for r in invariantLiveIn {
            originBefore[0][r] = .liveIn(r)
        }
        var floatTaintedLiveIn: Set<Int> = []
        var floatTaintedHoist: Set<Int> = []

        func taintOrigin(_ orig: ScalarOrigin?) {
            guard let orig else { return }
            switch orig {
            case .liveIn(let r): floatTaintedLiveIn.insert(r)
            case .hoist(let h): floatTaintedHoist.insert(h)
            }
        }

        var changedA = true
        var iterA = 0
        while changedA && iterA < 32 {
            changedA = false
            iterA += 1
            for idx in 0..<nBody {
                guard reachedA[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var flts = floatBefore[idx]
                var ints = intDefBefore[idx]
                var orig = originBefore[idx]
                let fallthroughIdx = nextIdx(idx)

                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check on proven array.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    if flts.contains(tpk.srcReg) { flts.insert(tpk.dstReg) } else { flts.remove(tpk.dstReg) }
                    if ints.contains(tpk.srcReg) { ints.insert(tpk.dstReg) } else { ints.remove(tpk.dstReg) }
                    if let o = orig[tpk.srcReg] { orig[tpk.dstReg] = o } else { orig.removeValue(forKey: tpk.dstReg) }
                } else if let hs = hoistedScalarAtPc[ins.pc] {
                    flts.remove(hs.dstReg)
                    ints.remove(hs.dstReg)
                    orig[hs.dstReg] = .hoist(hs.hoistIdx)
                } else if let ha = hoistedArrayAtPc[ins.pc] {
                    flts.remove(ha.dstReg)
                    ints.remove(ha.dstReg)
                    orig.removeValue(forKey: ha.dstReg)
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        break
                    case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
                        flts.remove(ins.a)
                        ints.insert(ins.a)
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_LOAD_CONST.rawValue):
                        if isExactInt32Const(consts[ins.bx]) {
                            flts.remove(ins.a)
                            ints.insert(ins.a)
                        } else {
                            flts.insert(ins.a)
                            ints.remove(ins.a)
                        }
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        flts.insert(ins.a)
                        ints.remove(ins.a)
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_SET_ELEM.rawValue):
                        taintOrigin(orig[ins.c])
                    case UInt32(CH_OP_MOVE.rawValue):
                        if flts.contains(ins.b) { flts.insert(ins.a) } else { flts.remove(ins.a) }
                        if ints.contains(ins.b) { ints.insert(ins.a) } else { ints.remove(ins.a) }
                        if let o = orig[ins.b] { orig[ins.a] = o } else { orig.removeValue(forKey: ins.a) }
                    case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                        if !flts.contains(ins.a) { ints.insert(ins.a) }
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_NEG.rawValue):
                        taintOrigin(orig[ins.b])
                        flts.insert(ins.a)
                        ints.remove(ins.a)
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue):
                        taintOrigin(orig[ins.b])
                        taintOrigin(orig[ins.c])
                        flts.insert(ins.a)
                        ints.remove(ins.a)
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                        flts.remove(ins.a)
                        ints.insert(ins.a)
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                        let bFlt = flts.contains(ins.b)
                        let cFlt = flts.contains(ins.c)
                        if bFlt || cFlt {
                            if bFlt { taintOrigin(orig[ins.c]) }
                            if cFlt { taintOrigin(orig[ins.b]) }
                            flts.insert(ins.a)
                            ints.remove(ins.a)
                        } else if ints.contains(ins.b) && ints.contains(ins.c) {
                            flts.remove(ins.a)
                            ints.insert(ins.a)
                        } else {
                            flts.remove(ins.a)
                            ints.remove(ins.a)
                        }
                        orig.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                         UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                        if flts.contains(ins.b) { taintOrigin(orig[ins.c]) }
                        if flts.contains(ins.c) { taintOrigin(orig[ins.b]) }
                        flts.remove(ins.a)
                        ints.remove(ins.a)
                        orig.removeValue(forKey: ins.a)
                    default:
                        flts.remove(ins.a)
                        ints.remove(ins.a)
                        orig.removeValue(forKey: ins.a)
                    }
                }

                func mergeA(_ sIdx: Int) {
                    let sLive = liveness.liveIn[loopTopIdx + sIdx]
                    let fFlts = flts.filter { sLive.contains($0) }
                    let fInts = ints.filter { sLive.contains($0) }
                    let fOrig = orig.filter { sLive.contains($0.key) }
                    if !reachedA[sIdx] {
                        reachedA[sIdx] = true
                        floatBefore[sIdx] = fFlts
                        intDefBefore[sIdx] = fInts
                        originBefore[sIdx] = fOrig
                        changedA = true
                        return
                    }
                    let uFlts = floatBefore[sIdx].union(fFlts)
                    if uFlts.count != floatBefore[sIdx].count {
                        floatBefore[sIdx] = uFlts
                        changedA = true
                    }
                    let iInts = intDefBefore[sIdx].intersection(fInts)
                    if iInts.count != intDefBefore[sIdx].count {
                        intDefBefore[sIdx] = iInts
                        changedA = true
                    }
                    let iOrig = originBefore[sIdx].filter { fOrig[$0.key] == $0.value }
                    if iOrig.count != originBefore[sIdx].count {
                        originBefore[sIdx] = iOrig
                        changedA = true
                    }
                }

                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] { mergeA(tIdx) }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) && fallthroughIdx < nBody { mergeA(fallthroughIdx) }
                } else if fallthroughIdx < nBody {
                    mergeA(fallthroughIdx)
                }
            }
        }

        // Step A2: Backward integer-demand pass from array indices, INC/DEC counters, and integer compares.
        var demandIn = Array(repeating: Set<Int>(), count: nBody)
        var demandedHoists: Set<Int> = []
        var changedD = true
        var iterD = 0
        while changedD && iterD < 32 {
            changedD = false
            iterD += 1
            for idx in stride(from: nBody - 1, through: 0, by: -1) {
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                let fallthroughIdx = nextIdx(idx)
                var outDem: Set<Int> = []
                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] { outDem.formUnion(demandIn[tIdx]) }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) && fallthroughIdx < nBody { outDem.formUnion(demandIn[fallthroughIdx]) }
                } else if fallthroughIdx < nBody {
                    outDem.formUnion(demandIn[fallthroughIdx])
                }

                var cur = outDem
                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    cur.remove(tpk.dstReg)
                    if !floatBefore[idx].contains(tpk.srcReg) { cur.insert(tpk.srcReg) }
                } else if let hs = hoistedScalarAtPc[ins.pc] {
                    if cur.remove(hs.dstReg) != nil {
                        demandedHoists.insert(hs.hoistIdx)
                    }
                } else if let ha = hoistedArrayAtPc[ins.pc] {
                    cur.remove(ha.dstReg)
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        break
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        cur.remove(ins.a)
                        if !floatBefore[idx].contains(ins.c) { cur.insert(ins.c) }
                    case UInt32(CH_OP_SET_ELEM.rawValue):
                        if !floatBefore[idx].contains(ins.b) { cur.insert(ins.b) }
                    case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                        if !floatBefore[idx].contains(ins.a) { cur.insert(ins.a) }
                    case UInt32(CH_OP_MOVE.rawValue):
                        if cur.remove(ins.a) != nil && !floatBefore[idx].contains(ins.b) {
                            cur.insert(ins.b)
                        }
                    case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                        if cur.remove(ins.a) != nil && !floatBefore[idx].contains(ins.b) && !floatBefore[idx].contains(ins.c) {
                            cur.insert(ins.b)
                            cur.insert(ins.c)
                        }
                    case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                         UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                        cur.remove(ins.a)
                        let bInt = intDefBefore[idx].contains(ins.b) || cur.contains(ins.b)
                        let cInt = intDefBefore[idx].contains(ins.c) || cur.contains(ins.c)
                        if (bInt || cInt) && !floatBefore[idx].contains(ins.b) && !floatBefore[idx].contains(ins.c) {
                            cur.insert(ins.b)
                            cur.insert(ins.c)
                        }
                    default:
                        cur.remove(ins.a)
                    }
                }
                if cur != demandIn[idx] {
                    demandIn[idx] = cur
                    changedD = true
                }
            }
        }

        let candidateLiveInInt = liveInNumSet.intersection(demandIn[0]).subtracting(floatTaintedLiveIn)
        let candidateHoistedInt = demandedHoists.subtracting(floatTaintedHoist)

        // Step B: Convergent forward `.int`/`.flt` type-state pass with per-register demotion on
        // live control-flow merge conflicts so every merge agrees with zero edge-conversion copies.
        var forceFltRegs: Set<Int> = []
        var hBefore = Array(repeating: [Int: ArrayHybridNumKind](), count: nBody)
        var defIsIntAtPc: Set<Int> = []
        var converged = false

        for _ in 0..<64 {
            hBefore = Array(repeating: [Int: ArrayHybridNumKind](), count: nBody)
            var hReached = Array(repeating: false, count: nBody)
            var initH: [Int: ArrayHybridNumKind] = [:]
            for r in liveInNumRegs {
                initH[r] = (candidateLiveInInt.contains(r) && !forceFltRegs.contains(r)) ? .int : .flt
            }
            hBefore[0] = initH
            hReached[0] = true
            defIsIntAtPc.removeAll(keepingCapacity: true)

            var changedH = true
            var iterH = 0
            var needsRestart = false
            while changedH && iterH < 32 && !needsRestart {
                changedH = false
                iterH += 1
                for idx in 0..<nBody {
                    guard hReached[idx] else { continue }
                    let ins = body[idx]
                    if skippedPcs.contains(ins.pc) { continue }
                    var cur = hBefore[idx]
                    let fallthroughIdx = nextIdx(idx)

                    if skipRequireObjPcs.contains(ins.pc) {
                        // Elided null check.
                    } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                        let isInt = (cur[tpk.srcReg] == .int) && !forceFltRegs.contains(tpk.dstReg)
                        cur[tpk.dstReg] = isInt ? .int : .flt
                        if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                    } else if let hs = hoistedScalarAtPc[ins.pc] {
                        let isInt = candidateHoistedInt.contains(hs.hoistIdx) && !forceFltRegs.contains(hs.dstReg)
                        cur[hs.dstReg] = isInt ? .int : .flt
                        if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                    } else if let ha = hoistedArrayAtPc[ins.pc] {
                        cur.removeValue(forKey: ha.dstReg)
                    } else {
                        switch ins.op {
                        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                             UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                             UInt32(CH_OP_SET_ELEM.rawValue):
                            break
                        case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                             UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                             UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                            let isInt = !forceFltRegs.contains(ins.a)
                            cur[ins.a] = isInt ? .int : .flt
                            if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                        case UInt32(CH_OP_LOAD_CONST.rawValue):
                            let isInt = isExactInt32Const(consts[ins.bx]) && !forceFltRegs.contains(ins.a)
                            cur[ins.a] = isInt ? .int : .flt
                            if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                        case UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_DIV.rawValue),
                             UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue):
                            cur[ins.a] = .flt
                            defIsIntAtPc.remove(ins.pc)
                        case UInt32(CH_OP_MOVE.rawValue):
                            if stateBefore[idx][ins.b] == .num {
                                let isInt = (cur[ins.b] == .int) && !forceFltRegs.contains(ins.a)
                                cur[ins.a] = isInt ? .int : .flt
                                if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                            } else {
                                cur.removeValue(forKey: ins.a)
                                defIsIntAtPc.remove(ins.pc)
                            }
                        case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                            let isInt = (cur[ins.a] == .int) && !forceFltRegs.contains(ins.a)
                            cur[ins.a] = isInt ? .int : .flt
                            if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                            let isInt = (cur[ins.b] == .int && cur[ins.c] == .int) && !forceFltRegs.contains(ins.a)
                            cur[ins.a] = isInt ? .int : .flt
                            if isInt { defIsIntAtPc.insert(ins.pc) } else { defIsIntAtPc.remove(ins.pc) }
                        default:
                            cur.removeValue(forKey: ins.a)
                            defIsIntAtPc.remove(ins.pc)
                        }
                    }

                    func mergeH(_ sIdx: Int) {
                        let sLive = liveness.liveIn[loopTopIdx + sIdx]
                        let sNum = stateBefore[sIdx]
                        var filtered: [Int: ArrayHybridNumKind] = [:]
                        for (r, k) in cur where sLive.contains(r) && sNum[r] == .num {
                            filtered[r] = k
                        }
                        if !hReached[sIdx] {
                            hReached[sIdx] = true
                            hBefore[sIdx] = filtered
                            changedH = true
                            return
                        }
                        var merged = hBefore[sIdx]
                        for (r, k) in filtered {
                            if let prev = merged[r] {
                                if prev != k {
                                    forceFltRegs.insert(r)
                                    needsRestart = true
                                    return
                                }
                            } else {
                                merged[r] = k
                                changedH = true
                            }
                        }
                        if changedH { hBefore[sIdx] = merged }
                    }

                    if isJumpOp(ins.op) {
                        let targetPc = ins.pc + ins.len + ins.sbx
                        if let tIdx = pcToBodyIdx[targetPc] { mergeH(tIdx) }
                        if !needsRestart && ins.op != UInt32(CH_OP_JMP.rawValue) && fallthroughIdx < nBody { mergeH(fallthroughIdx) }
                    } else if fallthroughIdx < nBody {
                        mergeH(fallthroughIdx)
                    }
                    if needsRestart { break }
                }
            }
            if !needsRestart && !changedH {
                converged = true
                break
            }
            if !needsRestart {
                return nil
            }
        }
        guard converged else { return nil }

        // Step C: Require at least one GET_ELEM or SET_ELEM index to benefit from unboxed int64.
        var anyIntIndex = false
        for idx in 0..<nBody {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) { continue }
            if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) && hBefore[idx][ins.c] == .int {
                anyIntIndex = true
                break
            }
            if ins.op == UInt32(CH_OP_SET_ELEM.rawValue) && hBefore[idx][ins.b] == .int {
                anyIntIndex = true
                break
            }
        }
        guard anyIntIndex else { return nil }

        // Step D: Collect declared int/flt registers, active int guards, and safe53 interval proofs.
        let liveInIntRegs = liveInNumRegs.filter { hBefore[0][$0] == .int }
        var hoistedIntIndices: Set<Int> = []
        var allIntSet: Set<Int> = Set(liveInIntRegs)
        var allFltSet: Set<Int> = Set(liveInNumRegs.filter { hBefore[0][$0] != .int })
        for idx in 0..<nBody {
            let ins = body[idx]
            if skippedPcs.contains(ins.pc) { continue }
            for (r, k) in hBefore[idx] {
                if k == .int { allIntSet.insert(r) } else { allFltSet.insert(r) }
            }
            if skipRequireObjPcs.contains(ins.pc) {
                // Elided null check.
            } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                if defIsIntAtPc.contains(ins.pc) { allIntSet.insert(tpk.dstReg) } else { allFltSet.insert(tpk.dstReg) }
            } else if let hs = hoistedScalarAtPc[ins.pc] {
                if defIsIntAtPc.contains(ins.pc) {
                    hoistedIntIndices.insert(hs.hoistIdx)
                    allIntSet.insert(hs.dstReg)
                } else {
                    allFltSet.insert(hs.dstReg)
                }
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
                    if defIsIntAtPc.contains(ins.pc) { allIntSet.insert(ins.a) } else { allFltSet.insert(ins.a) }
                case UInt32(CH_OP_MOVE.rawValue):
                    if stateBefore[idx][ins.b] == .num {
                        if defIsIntAtPc.contains(ins.pc) { allIntSet.insert(ins.a) } else { allFltSet.insert(ins.a) }
                    }
                default:
                    break
                }
            }
        }

        // Lightweight interval pass over hybrid `.int` operations to drop redundant safe53 checks
        // on BIT_* -> ADD/SUB and post-GET_ELEM/SET_ELEM index increments (e.g. `advect`, `project`).
        var rBefore = Array(repeating: [Int: ArrayIntRange](), count: nBody)
        var rReached = Array(repeating: false, count: nBody)
        for r in liveInIntRegs { rBefore[0][r] = .safe53Guard }
        rReached[0] = true
        var changedR = true
        var iterR = 0
        while changedR && iterR < 16 {
            changedR = false
            iterR += 1
            let widen = iterR >= 4
            for idx in 0..<nBody {
                guard rReached[idx] else { continue }
                let ins = body[idx]
                if skippedPcs.contains(ins.pc) { continue }
                var cur = rBefore[idx]
                let fallthroughIdx = nextIdx(idx)
                if skipRequireObjPcs.contains(ins.pc) {
                    // Elided null check.
                } else if let tpk = fusedToPropKeyAtPc[ins.pc] {
                    if defIsIntAtPc.contains(ins.pc) {
                        cur[tpk.dstReg] = cur[tpk.srcReg].map { ArrayIntRange.intersect($0, .elemIndex) } ?? .elemIndex
                    } else { cur.removeValue(forKey: tpk.dstReg) }
                } else if let hs = hoistedScalarAtPc[ins.pc] {
                    if defIsIntAtPc.contains(ins.pc) { cur[hs.dstReg] = .safe53Guard } else { cur.removeValue(forKey: hs.dstReg) }
                } else if let ha = hoistedArrayAtPc[ins.pc] {
                    cur.removeValue(forKey: ha.dstReg)
                } else if defIsIntAtPc.contains(ins.pc) {
                    switch ins.op {
                    case UInt32(CH_OP_LOAD_INT.rawValue):
                        let v = Int64(ins.sbx); cur[ins.a] = ArrayIntRange(lo: v, hi: v)
                    case UInt32(CH_OP_LOAD_CONST.rawValue):
                        let v = Int64(consts[ins.bx]); cur[ins.a] = ArrayIntRange(lo: v, hi: v)
                    case UInt32(CH_OP_GET_LENGTH.rawValue):
                        cur[ins.a] = .uint32
                    case UInt32(CH_OP_MOVE.rawValue):
                        cur[ins.a] = cur[ins.b] ?? .safe53
                    case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue):
                        cur[ins.a] = .int32
                    case UInt32(CH_OP_USHR.rawValue):
                        cur[ins.a] = .uint32
                    case UInt32(CH_OP_INC_REG.rawValue):
                        let ra = cur[ins.a] ?? .safe53
                        let (lo, o1) = ra.lo.addingReportingOverflow(1)
                        let (hi, o2) = ra.hi.addingReportingOverflow(1)
                        let c = ArrayIntRange(lo: lo, hi: hi)
                        cur[ins.a] = (!o1 && !o2 && c.fitsInSafe53) ? c : .safe53
                    case UInt32(CH_OP_DEC_REG.rawValue):
                        let ra = cur[ins.a] ?? .safe53
                        let (lo, o1) = ra.lo.subtractingReportingOverflow(1)
                        let (hi, o2) = ra.hi.subtractingReportingOverflow(1)
                        let c = ArrayIntRange(lo: lo, hi: hi)
                        cur[ins.a] = (!o1 && !o2 && c.fitsInSafe53) ? c : .safe53
                    case UInt32(CH_OP_ADD.rawValue):
                        let rb = cur[ins.b] ?? .safe53, rc = cur[ins.c] ?? .safe53
                        let (lo, o1) = rb.lo.addingReportingOverflow(rc.lo)
                        let (hi, o2) = rb.hi.addingReportingOverflow(rc.hi)
                        let c = ArrayIntRange(lo: lo, hi: hi)
                        cur[ins.a] = (!o1 && !o2 && c.fitsInSafe53) ? c : .safe53
                    case UInt32(CH_OP_SUB.rawValue):
                        let rb = cur[ins.b] ?? .safe53, rc = cur[ins.c] ?? .safe53
                        let (lo, o1) = rb.lo.subtractingReportingOverflow(rc.hi)
                        let (hi, o2) = rb.hi.subtractingReportingOverflow(rc.lo)
                        let c = ArrayIntRange(lo: lo, hi: hi)
                        cur[ins.a] = (!o1 && !o2 && c.fitsInSafe53) ? c : .safe53
                    case UInt32(CH_OP_MUL.rawValue):
                        let rb = cur[ins.b] ?? .safe53, rc = cur[ins.c] ?? .safe53
                        let p1 = rb.lo.multipliedReportingOverflow(by: rc.lo)
                        let p2 = rb.lo.multipliedReportingOverflow(by: rc.hi)
                        let p3 = rb.hi.multipliedReportingOverflow(by: rc.lo)
                        let p4 = rb.hi.multipliedReportingOverflow(by: rc.hi)
                        if !p1.overflow && !p2.overflow && !p3.overflow && !p4.overflow {
                            let c = ArrayIntRange(
                                lo: min(min(p1.partialValue, p2.partialValue), min(p3.partialValue, p4.partialValue)),
                                hi: max(max(p1.partialValue, p2.partialValue), max(p3.partialValue, p4.partialValue))
                            )
                            cur[ins.a] = c.fitsInSafe53 ? c : .safe53
                        } else {
                            cur[ins.a] = .safe53
                        }
                    default:
                        cur[ins.a] = .safe53
                    }
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                        break
                    case UInt32(CH_OP_SET_ELEM.rawValue):
                        if hBefore[idx][ins.b] == .int {
                            cur[ins.b] = cur[ins.b].map { ArrayIntRange.intersect($0, .elemIndex) } ?? .elemIndex
                        }
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        if hBefore[idx][ins.c] == .int && ins.c != ins.a {
                            cur[ins.c] = cur[ins.c].map { ArrayIntRange.intersect($0, .elemIndex) } ?? .elemIndex
                        }
                        cur.removeValue(forKey: ins.a)
                    default:
                        cur.removeValue(forKey: ins.a)
                    }
                }

                func mergeR(_ sIdx: Int) {
                    if !rReached[sIdx] {
                        rReached[sIdx] = true
                        rBefore[sIdx] = cur
                        changedR = true
                        return
                    }
                    var merged = rBefore[sIdx]
                    var anyDiff = false
                    for r in Set(merged.keys).union(cur.keys) {
                        let a = merged[r], b = cur[r]
                        let next: ArrayIntRange?
                        if let ra = a, let rb = b {
                            let j = ArrayIntRange.join(ra, rb)
                            next = (widen && j != ra) ? .safe53 : j
                        } else {
                            next = .safe53
                        }
                        if next != a {
                            merged[r] = next
                            anyDiff = true
                        }
                    }
                    if anyDiff { rBefore[sIdx] = merged; changedR = true }
                }

                if isJumpOp(ins.op) {
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let tIdx = pcToBodyIdx[targetPc] { mergeR(tIdx) }
                    if ins.op != UInt32(CH_OP_JMP.rawValue) && fallthroughIdx < nBody { mergeR(fallthroughIdx) }
                } else if fallthroughIdx < nBody {
                    mergeR(fallthroughIdx)
                }
            }
        }

        var noOverflow: Set<Int> = []
        var mulNegZero: [Int: ArrayMulNegZeroGuard] = [:]
        var bailoutArith: Set<Int> = []
        for idx in 0..<nBody {
            let ins = body[idx]
            guard defIsIntAtPc.contains(ins.pc), !skippedPcs.contains(ins.pc),
                  hoistedScalarAtPc[ins.pc] == nil, hoistedArrayAtPc[ins.pc] == nil else { continue }
            let st = (!changedR) ? rBefore[idx] : [:]
            switch ins.op {
            case UInt32(CH_OP_INC_REG.rawValue):
                let ra = st[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.addingReportingOverflow(1)
                let (hi, o2) = ra.hi.addingReportingOverflow(1)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 { noOverflow.insert(ins.pc) }
                else { bailoutArith.insert(ins.pc) }
            case UInt32(CH_OP_DEC_REG.rawValue):
                let ra = st[ins.a] ?? .safe53
                let (lo, o1) = ra.lo.subtractingReportingOverflow(1)
                let (hi, o2) = ra.hi.subtractingReportingOverflow(1)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 { noOverflow.insert(ins.pc) }
                else { bailoutArith.insert(ins.pc) }
            case UInt32(CH_OP_ADD.rawValue):
                let rb = st[ins.b] ?? .safe53, rc = st[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.addingReportingOverflow(rc.lo)
                let (hi, o2) = rb.hi.addingReportingOverflow(rc.hi)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 { noOverflow.insert(ins.pc) }
                else { bailoutArith.insert(ins.pc) }
            case UInt32(CH_OP_SUB.rawValue):
                let rb = st[ins.b] ?? .safe53, rc = st[ins.c] ?? .safe53
                let (lo, o1) = rb.lo.subtractingReportingOverflow(rc.hi)
                let (hi, o2) = rb.hi.subtractingReportingOverflow(rc.lo)
                if !o1 && !o2 && ArrayIntRange(lo: lo, hi: hi).fitsInSafe53 { noOverflow.insert(ins.pc) }
                else { bailoutArith.insert(ins.pc) }
            case UInt32(CH_OP_MUL.rawValue):
                let rb = st[ins.b] ?? .safe53, rc = st[ins.c] ?? .safe53
                let p1 = rb.lo.multipliedReportingOverflow(by: rc.lo)
                let p2 = rb.lo.multipliedReportingOverflow(by: rc.hi)
                let p3 = rb.hi.multipliedReportingOverflow(by: rc.lo)
                let p4 = rb.hi.multipliedReportingOverflow(by: rc.hi)
                var provenSafe = false
                if !p1.overflow && !p2.overflow && !p3.overflow && !p4.overflow {
                    let c = ArrayIntRange(
                        lo: min(min(p1.partialValue, p2.partialValue), min(p3.partialValue, p4.partialValue)),
                        hi: max(max(p1.partialValue, p2.partialValue), max(p3.partialValue, p4.partialValue))
                    )
                    if c.fitsInSafe53 { noOverflow.insert(ins.pc); provenSafe = true }
                }
                let bNeg = rb.lo < 0, bZero = rb.lo <= 0 && rb.hi >= 0
                let cNeg = rc.lo < 0, cZero = rc.lo <= 0 && rc.hi >= 0
                let nz: ArrayMulNegZeroGuard
                if !(bNeg && cZero) && !(cNeg && bZero) { nz = .noGuard }
                else if (bNeg && cZero) && !(cNeg && bZero) { nz = .lhsNeg }
                else if !(bNeg && cZero) && (cNeg && bZero) { nz = .rhsNeg }
                else { nz = .eitherNeg }
                mulNegZero[ins.pc] = nz
                if !(provenSafe && nz == .noGuard) { bailoutArith.insert(ins.pc) }
            default:
                break
            }
        }

        return ArrayLoopHybridPlan(
            liveInIntRegs: liveInIntRegs,
            hoistedIntIndices: hoistedIntIndices,
            stateBefore: hBefore,
            defIsIntAtPc: defIsIntAtPc,
            allIntRegs: allIntSet.sorted(),
            allFltRegs: allFltSet.sorted(),
            bailoutArithPcs: bailoutArith,
            noOverflowPcs: noOverflow,
            mulNegZeroGuardAtPc: mulNegZero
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
        if needsClosure { out += " && _curClOff != 0" }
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
        for (tpkIdx, icIdx) in spec.toPropKeyICs.enumerated() {
            out += "        uint64_t _tpkFn_\(tpkIdx) = CH_ETAG_UNDEFINED;\n"
            out += "        if (__builtin_expect(!ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &_tpkFn_\(tpkIdx)) || !ch_is_native_fast_kind(cage, _tpkFn_\(tpkIdx), CH_NATIVE_FAST_TO_PROP_KEY), 0)) goto \(genLabel);\n"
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

        // 3. Emit Version A: CH_ELEM_PACKED_DOUBLE (pure int64_t when bitwise + int64-eligible, else flat double*).
        let hasBitwise = spec.body.contains { ins in
            switch ins.op {
            case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                 UInt32(CH_OP_BIT_NOT.rawValue):
                return true
            default:
                return false
            }
        }
        let emitInt64Guards: (String) -> String = { ind in
            var g = ""
            for r in spec.liveInNumRegs {
                if spec.provenExactIntLiveIn.contains(r) {
                    g += "\(ind)int64_t _iv0_\(r) = (int64_t)ch_u64_to_f64(r\(r));\n"
                } else if spec.writtenRegs.contains(r) {
                    g += "\(ind)int64_t _iv0_\(r) = 0LL;\n"
                    g += "\(ind)if (__builtin_expect(!ch_aot_try_exact_i44(r\(r), &_iv0_\(r)), 0)) goto \(genLabel);\n"
                } else {
                    g += "\(ind)int64_t _iv0_\(r) = 0LL;\n"
                    g += "\(ind)if (__builtin_expect(!ch_aot_try_exact_safe53(r\(r), &_iv0_\(r)), 0)) goto \(genLabel);\n"
                }
            }
            for hIdx in 0..<spec.hoistedScalars.count {
                g += "\(ind)int64_t _hsI_\(hIdx) = 0LL;\n"
                g += "\(ind)if (__builtin_expect(!ch_aot_try_exact_safe53(_hsRaw_\(hIdx), &_hsI_\(hIdx)), 0)) goto \(genLabel);\n"
            }
            return g
        }

        let emitInt64BceGuards: (String) -> String = { ind in
            guard let bce = spec.bcePlan else { return "" }
            var g = ""
            switch bce.trips {
            case .countdownGE(let cnt):
                g += "\(ind)int64_t _bceTrips = _iv0_\(cnt) > 0LL ? _iv0_\(cnt) : 0LL;\n"
            case .countdownGT(let cnt):
                g += "\(ind)int64_t _bceTrips = _iv0_\(cnt) > 1LL ? (_iv0_\(cnt) - 1LL) : 0LL;\n"
            case .countupReg(let iv, let lim):
                g += "\(ind)int64_t _bceTrips = _iv0_\(lim) > _iv0_\(iv) ? (_iv0_\(lim) - _iv0_\(iv)) : 0LL;\n"
            case .countupLen(let iv, let limSlot):
                g += "\(ind)int64_t _bceTrips = _arrLenI_\(limSlot) > _iv0_\(iv) ? (_arrLenI_\(limSlot) - _iv0_\(iv)) : 0LL;\n"
            }
            g += "\(ind)if (__builtin_expect(_bceTrips > 0LL, 1)) {\n"
            for chk in bce.checks {
                if chk.offset == 0 {
                    g += "\(ind)    if (__builtin_expect(_iv0_\(chk.ivReg) < 0LL || (uint64_t)_iv0_\(chk.ivReg) + (uint64_t)_bceTrips > (uint64_t)_len_\(chk.slotIdx), 0)) goto \(genLabel);\n"
                } else {
                    g += "\(ind)    if (__builtin_expect(_iv0_\(chk.ivReg) < -1LL || (uint64_t)(_iv0_\(chk.ivReg) + 1LL) + (uint64_t)_bceTrips > (uint64_t)_len_\(chk.slotIdx), 0)) goto \(genLabel);\n"
                }
            }
            g += "\(ind)}\n"
            return g
        }

        let emitHybridGuards: (ArrayLoopHybridPlan, String) -> String = { hp, ind in
            var g = ""
            for r in hp.liveInIntRegs {
                g += "\(ind)int64_t _iv0_\(r) = 0LL;\n"
                g += "\(ind)if (__builtin_expect(!ch_aot_try_exact_safe53(r\(r), &_iv0_\(r)), 0)) goto \(genLabel);\n"
            }
            for hIdx in hp.hoistedIntIndices.sorted() {
                g += "\(ind)int64_t _hsI_\(hIdx) = 0LL;\n"
                g += "\(ind)if (__builtin_expect(!ch_aot_try_exact_safe53(_hsRaw_\(hIdx), &_hsI_\(hIdx)), 0)) goto \(genLabel);\n"
            }
            return g
        }

        out += "        if (_allDouble) {\n"
        if spec.canUseInt64SV && hasBitwise {
            out += emitInt64Guards("            ")
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChDoubleArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChDoubleArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                }
            }
            out += emitInt64BceGuards("            ")
            emitVersionBody(spec, consts: consts, mode: .packedDoubleInt64, genLabel: genLabel, into: &out)
        } else {
            if let hp = spec.hybridPlan {
                out += emitHybridGuards(hp, "            ")
            }
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChDoubleArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChDoubleArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            double _arrLenD_\(sIdx) = (double)_ac_\(sIdx).header.extra;\n"
                    if spec.hybridPlan != nil {
                        out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                    }
                }
            }
            emitVersionBody(spec, consts: consts, mode: .packedDouble, genLabel: genLabel, into: &out)
        }
        out += "        } else if (_allSV) {\n"
        // 4. Emit Version B: CH_ELEM_PACKED_SV (int64_t when eligible, else double).
        if spec.canUseInt64SV {
            out += emitInt64Guards("            ")
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                }
            }
            out += emitInt64BceGuards("            ")
            emitVersionBody(spec, consts: consts, mode: .packedSVInt64, genLabel: genLabel, into: &out)
        } else {
            if let hp = spec.hybridPlan {
                out += emitHybridGuards(hp, "            ")
            }
            for sIdx in 0..<spec.arrays.count {
                out += "            uint32_t _len_\(sIdx); memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                out += "            uint8_t *_p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            double _arrLenD_\(sIdx) = (double)_ac_\(sIdx).header.extra;\n"
                    if spec.hybridPlan != nil {
                        out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                    }
                }
            }
            emitVersionBody(spec, consts: consts, mode: .packedSVDouble, genLabel: genLabel, into: &out)
        }
        if spec.canUseInt64SV && hasBitwise && spec.arrays.count >= 2 {
            // 5. Emit Version C: Mixed PACKED_DOUBLE + PACKED_SV arrays in exact int64_t mode
            // (handles e.g. BigInteger am3 where one limb array promoted to PACKED_DOUBLE while the other stayed PACKED_SV).
            out += "        } else {\n"
            out += emitInt64Guards("            ")
            for sIdx in 0..<spec.arrays.count {
                out += "            int _isD_\(sIdx) = (_ac_\(sIdx).header.aux == CH_ELEM_PACKED_DOUBLE);\n"
                out += "            if (__builtin_expect(!_isD_\(sIdx) && _ac_\(sIdx).header.aux != CH_ELEM_PACKED_SV, 0)) goto \(genLabel);\n"
                out += "            uint32_t _len_\(sIdx); uint8_t *_p_\(sIdx);\n"
                out += "            if (_isD_\(sIdx)) {\n"
                out += "                memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChDoubleArrayCell, len), 4);\n"
                out += "                _p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChDoubleArrayCell);\n"
                out += "            } else {\n"
                out += "                memcpy(&_len_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
                out += "                _p_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
                out += "            }\n"
                out += "            if (_len_\(sIdx) > _ac_\(sIdx).header.extra) _len_\(sIdx) = _ac_\(sIdx).header.extra;\n"
                if spec.arrays[sIdx].usedForLength {
                    out += "            int64_t _arrLenI_\(sIdx) = (int64_t)_ac_\(sIdx).header.extra;\n"
                }
            }
            out += emitInt64BceGuards("            ")
            emitVersionBody(spec, consts: consts, mode: .mixedInt64, genLabel: genLabel, into: &out)
        }
        out += "        }\n"
        out += "    }\n"
        out += "\(genLabel):\n"
    }

    private enum EmitMode {
        case packedDouble
        case packedDoubleInt64
        case packedSVDouble
        case packedSVInt64
        case mixedInt64

        var tag: String {
            switch self {
            case .packedDouble: return "d"
            case .packedDoubleInt64: return "di"
            case .packedSVDouble: return "sd"
            case .packedSVInt64: return "si"
            case .mixedInt64: return "mi"
            }
        }

        var isInt64: Bool { self == .packedSVInt64 || self == .packedDoubleInt64 || self == .mixedInt64 }
        var isSV: Bool { self == .packedSVDouble || self == .packedSVInt64 }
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
            out += "\(indent)uint32_t _sv_\(outVar); memcpy(&_sv_\(outVar), cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(uvIdx)u * 4u, 4);\n"
            out += "\(indent)uint64_t \(outVar) = ch_aot_unpack_sv(cage, _sv_\(outVar));\n"
        case .upvalCell(let uvIdx):
            out += "\(indent)uint32_t _csv0_\(outVar); memcpy(&_csv0_\(outVar), cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(uvIdx)u * 4u, 4);\n"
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
            out += "\(indent)if (__builtin_expect(!ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &\(outVar)), 0)) goto \(failLabel);\n"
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
        let hp: ArrayLoopHybridPlan? = (!mode.isInt64) ? spec.hybridPlan : nil

        // Declare unboxed loop registers.
        if mode.isInt64 {
            for r in spec.allNumRegs {
                let initExpr = liveInNumSet.contains(r) ? "_iv0_\(r)" : "0LL"
                out += "\(ind)int64_t _i\(r) = \(initExpr);\n"
            }
        } else if let hp {
            let liveInIntSet = Set(hp.liveInIntRegs)
            for r in hp.allIntRegs {
                let initExpr = liveInIntSet.contains(r) ? "_iv0_\(r)" : "0LL"
                out += "\(ind)int64_t _i\(r) = \(initExpr);\n"
            }
            for r in hp.allFltRegs {
                let initExpr = (liveInNumSet.contains(r) && !liveInIntSet.contains(r)) ? "ch_u64_to_f64(r\(r))" : "0.0"
                out += "\(ind)double _d\(r) = \(initExpr);\n"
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
        func isIntAt(_ r: Int, _ idx: Int) -> Bool {
            if mode.isInt64 { return true }
            return hp?.stateBefore[idx][r] == .int
        }
        func asDbl(_ r: Int, _ idx: Int) -> String {
            isIntAt(r, idx) ? "(double)_i\(r)" : "_d\(r)"
        }
        func asI32(_ r: Int, _ idx: Int) -> String {
            isIntAt(r, idx) ? "(int32_t)(uint32_t)(uint64_t)_i\(r)" : "ch_f64_to_i32(_d\(r))"
        }
        func asU32(_ r: Int, _ idx: Int) -> String {
            isIntAt(r, idx) ? "(uint32_t)(uint64_t)_i\(r)" : "ch_f64_to_u32(_d\(r))"
        }
        func dstIsInt(_ pc: Int) -> Bool {
            if mode.isInt64 { return true }
            return hp?.defIsIntAtPc.contains(pc) ?? false
        }
        func noOverflowAt(_ pc: Int) -> Bool {
            if mode.isInt64 { return spec.noOverflowInt64Pcs.contains(pc) }
            return hp?.noOverflowPcs.contains(pc) ?? false
        }
        func mulNzAt(_ pc: Int) -> ArrayMulNegZeroGuard {
            if mode.isInt64 { return spec.mulNegZeroGuardAtPc[pc] ?? .eitherNeg }
            return hp?.mulNegZeroGuardAtPc[pc] ?? .eitherNeg
        }

        func emitSyncRegs(idx: Int, state: [Int: ArrayLoopValKind], live: AOTEmitter.RegSet, indent: String) {
            for r in spec.writtenRegs.sorted() where live.contains(r) {
                switch state[r] {
                case .num:
                    if isIntAt(r, idx) {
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

        // Intra-basic-block value numbering for GET_ELEM CSE and proven-in-bounds/non-hole SET_ELEM.
        // Cleared at every label and invalidated on every SET_ELEM (sound even if array slots alias).
        struct ElemKey: Hashable {
            let slot: Int
            let idxValId: Int
        }
        var nextValId = 1
        var regValId: [Int: Int] = [:]
        var loadedElems: [ElemKey: (varName: String, isInt: Bool)] = [:]
        func getValId(_ r: Int) -> Int {
            if let v = regValId[r] { return v }
            let v = nextValId
            nextValId += 1
            regValId[r] = v
            return v
        }
        func defFresh(_ r: Int) {
            regValId[r] = nextValId
            nextValId += 1
        }

        var skipNextCount = 0
        for (idx, ins) in spec.body.enumerated() {
            if skipNextCount > 0 {
                skipNextCount -= 1
                continue
            }
            if spec.internalLabelPcs.contains(ins.pc) {
                out += "\(lbl(ins.pc)):\n"
                regValId.removeAll(keepingCapacity: true)
                loadedElems.removeAll(keepingCapacity: true)
            }
            if spec.skippedPcs.contains(ins.pc) { continue }
            let st = spec.stateBefore[idx]

            if spec.skipRequireObjPcs.contains(ins.pc) {
                continue
            }
            if let tpk = spec.fusedToPropKeyAtPc[ins.pc] {
                let bl = bailLbl(ins.pc)
                bailoutSites.append((idx: idx, pc: ins.pc))
                let srcVid = getValId(tpk.srcReg)
                if isIntAt(tpk.srcReg, idx) {
                    out += "\(ind)if (__builtin_expect((uint64_t)_i\(tpk.srcReg) > UINT64_C(4294967294), 0)) goto \(bl);\n"
                    if dstIsInt(ins.pc) {
                        if tpk.dstReg != tpk.srcReg { out += "\(ind)_i\(tpk.dstReg) = _i\(tpk.srcReg);\n" }
                        regValId[tpk.dstReg] = srcVid
                    } else {
                        out += "\(ind)_d\(tpk.dstReg) = (double)_i\(tpk.srcReg);\n"
                        defFresh(tpk.dstReg)
                    }
                } else {
                    out += "\(ind)if (__builtin_expect(!(_d\(tpk.srcReg) >= 0.0 && _d\(tpk.srcReg) <= 4294967294.0 && trunc(_d\(tpk.srcReg)) == _d\(tpk.srcReg)), 0)) goto \(bl);\n"
                    if tpk.dstReg != tpk.srcReg { out += "\(ind)_d\(tpk.dstReg) = _d\(tpk.srcReg);\n" }
                    regValId[tpk.dstReg] = srcVid
                }
                continue
            }
            if let hs = spec.hoistedScalarAtPc[ins.pc] {
                if dstIsInt(ins.pc) {
                    out += "\(ind)_i\(hs.dstReg) = _hsI_\(hs.hoistIdx);\n"
                } else {
                    out += "\(ind)_d\(hs.dstReg) = _hsD_\(hs.hoistIdx);\n"
                }
                defFresh(hs.dstReg)
                continue
            }
            if let ha = spec.hoistedArrayAtPc[ins.pc] {
                defFresh(ha.dstReg)
                continue
            }

            // Tree-height reduction on proven-no-overflow exact integer `((a + b) + (x * y))`:
            // reassociate as `a + (b + (x * y))` so independent `b + (x * y)` executes off the
            // loop-carried dependency chain of `a` (e.g., carry propagation in BigInt `am3`).
            if mode.isInt64 && ins.op == UInt32(CH_OP_ADD.rawValue) && idx + 2 < spec.body.count &&
               dstIsInt(ins.pc) && noOverflowAt(ins.pc) {
                let i1 = spec.body[idx + 1]
                let i2 = spec.body[idx + 2]
                let noSpecial12 = !spec.internalLabelPcs.contains(i1.pc) && !spec.internalLabelPcs.contains(i2.pc) &&
                    !spec.skippedPcs.contains(i1.pc) && !spec.skippedPcs.contains(i2.pc) &&
                    !spec.skipRequireObjPcs.contains(i1.pc) && !spec.skipRequireObjPcs.contains(i2.pc) &&
                    spec.fusedToPropKeyAtPc[i1.pc] == nil && spec.fusedToPropKeyAtPc[i2.pc] == nil &&
                    spec.hoistedScalarAtPc[i1.pc] == nil && spec.hoistedScalarAtPc[i2.pc] == nil &&
                    spec.hoistedArrayAtPc[i1.pc] == nil && spec.hoistedArrayAtPc[i2.pc] == nil
                if noSpecial12 &&
                   i1.op == UInt32(CH_OP_MUL.rawValue) && dstIsInt(i1.pc) && noOverflowAt(i1.pc) && mulNzAt(i1.pc) == .noGuard &&
                   i2.op == UInt32(CH_OP_ADD.rawValue) && dstIsInt(i2.pc) && noOverflowAt(i2.pc) &&
                   i1.b != ins.a && i1.c != ins.a &&
                   ((i2.b == ins.a && i2.c == i1.a) || (i2.b == i1.a && i2.c == ins.a)) {
                    let tLiveAfter = idx + 3 < spec.liveInAtBodyIdx.count ? spec.liveInAtBodyIdx[idx + 3].contains(ins.a) : true
                    let mLiveAfter = idx + 3 < spec.liveInAtBodyIdx.count ? spec.liveInAtBodyIdx[idx + 3].contains(i1.a) : true
                    out += "\(ind){ int64_t _ta = _i\(ins.b); int64_t _tb = _i\(ins.c); int64_t _tm = _i\(i1.b) * _i\(i1.c);"
                    if tLiveAfter && ins.a != i1.a && ins.a != i2.a {
                        out += " _i\(ins.a) = _ta + _tb;"
                    }
                    if mLiveAfter && i1.a != i2.a {
                        out += " _i\(i1.a) = _tm;"
                    }
                    out += " _i\(i2.a) = (int64_t)((uint64_t)_ta + ((uint64_t)_tb + (uint64_t)_tm)); }\n"
                    defFresh(ins.a)
                    defFresh(i1.a)
                    defFresh(i2.a)
                    skipNextCount = 2
                    continue
                }
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break

            case UInt32(CH_OP_LOAD_INT.rawValue):
                if dstIsInt(ins.pc) {
                    out += "\(ind)_i\(ins.a) = \(ins.sbx)LL;\n"
                } else {
                    out += "\(ind)_d\(ins.a) = (double)\(ins.sbx);\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_LOAD_CONST.rawValue):
                if dstIsInt(ins.pc) {
                    out += "\(ind)_i\(ins.a) = \(Int64(consts[ins.bx]))LL;\n"
                } else {
                    out += "\(ind)_d\(ins.a) = consts[\(ins.bx)];\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_MOVE.rawValue):
                if st[ins.b] == .num {
                    let srcVid = getValId(ins.b)
                    if dstIsInt(ins.pc) {
                        if ins.a != ins.b { out += "\(ind)_i\(ins.a) = _i\(ins.b);\n" }
                        regValId[ins.a] = srcVid
                    } else if isIntAt(ins.b, idx) {
                        out += "\(ind)_d\(ins.a) = (double)_i\(ins.b);\n"
                        defFresh(ins.a)
                    } else {
                        if ins.a != ins.b { out += "\(ind)_d\(ins.a) = _d\(ins.b);\n" }
                        regValId[ins.a] = srcVid
                    }
                } else if st[ins.b] == .bool && ins.a != ins.b {
                    out += "\(ind)_b\(ins.a) = _b\(ins.b);\n"
                    defFresh(ins.a)
                } else {
                    defFresh(ins.a)
                }

            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                if dstIsInt(ins.pc) {
                    out += "\(ind)_i\(ins.a) = _arrLenI_\(sIdx);\n"
                } else {
                    out += "\(ind)_d\(ins.a) = _arrLenD_\(sIdx);\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_GET_ELEM.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                let idxVid = getValId(ins.c)
                let eKey = ElemKey(slot: sIdx, idxValId: idxVid)
                let wantInt = dstIsInt(ins.pc)
                if let cached = loadedElems[eKey], cached.isInt == wantInt {
                    if wantInt {
                        out += "\(ind)_i\(ins.a) = \(cached.varName);\n"
                    } else {
                        out += "\(ind)_d\(ins.a) = \(cached.varName);\n"
                    }
                    defFresh(ins.a)
                    break
                }
                let bl = bailLbl(ins.pc)
                let bceElided = mode.isInt64 && (spec.bcePlan?.elidedPcs.contains(ins.pc) ?? false)
                let bcePrefix = bceElided ? "" : "if (__builtin_expect((uint64_t)_i\(ins.c) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); "
                bailoutSites.append((idx: idx, pc: ins.pc))
                switch mode {
                case .packedDouble:
                    if isIntAt(ins.c, idx) {
                        out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.c) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); double _v; memcpy(&_v, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 8u, 8u); _d\(ins.a) = _v; }\n"
                    } else {
                        out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.c), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); double _v; memcpy(&_v, _p_\(sIdx) + (size_t)_idx * 8u, 8u); _d\(ins.a) = _v; }\n"
                    }
                case .packedDoubleInt64:
                    out += "\(ind){ \(bcePrefix)double _v; memcpy(&_v, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 8u, 8u); int64_t _vi = 0LL; if (__builtin_expect(!ch_aot_try_exact_elem_i52(_v, &_vi), 0)) goto \(bl); _i\(ins.a) = _vi; }\n"
                case .packedSVDouble:
                    if isIntAt(ins.c, idx) {
                        out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.c) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) { _d\(ins.a) = (double)((int32_t)_sv >> 3); } else if ((_sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) { double _v; memcpy(&_v, cage + (_sv & ~CH_STAG_MASK) + offsetof(ChBoxedDoubleCell, value), 8u); _d\(ins.a) = _v; } else goto \(bl); }\n"
                    } else {
                        out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.c), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)_idx * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_SMI, 1)) { _d\(ins.a) = (double)((int32_t)_sv >> 3); } else if ((_sv & CH_STAG_MASK) == CH_STAG_BOXED_DOUBLE) { double _v; memcpy(&_v, cage + (_sv & ~CH_STAG_MASK) + offsetof(ChBoxedDoubleCell, value), 8u); _d\(ins.a) = _v; } else goto \(bl); }\n"
                    }
                case .packedSVInt64:
                    out += "\(ind){ \(bcePrefix)uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) != CH_STAG_SMI, 0)) goto \(bl); _i\(ins.a) = (int64_t)((int32_t)_sv >> 3); }\n"
                case .mixedInt64:
                    out += "\(ind){ \(bcePrefix)if (_isD_\(sIdx)) { double _v; memcpy(&_v, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 8u, 8u); int64_t _vi = 0LL; if (__builtin_expect(!ch_aot_try_exact_elem_i52(_v, &_vi), 0)) goto \(bl); _i\(ins.a) = _vi; } else { uint32_t _sv; memcpy(&_sv, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.c) * 4u, 4u); if (__builtin_expect((_sv & CH_STAG_MASK) != CH_STAG_SMI, 0)) goto \(bl); _i\(ins.a) = (int64_t)((int32_t)_sv >> 3); } }\n"
                }
                if isIntAt(ins.c, idx) {
                    let cseVar = "_cse_\(idx)"
                    if wantInt {
                        out += "\(ind)int64_t \(cseVar) = _i\(ins.a);\n"
                    } else {
                        out += "\(ind)double \(cseVar) = _d\(ins.a);\n"
                    }
                    loadedElems[eKey] = (cseVar, wantInt)
                }
                defFresh(ins.a)

            case UInt32(CH_OP_SET_ELEM.rawValue):
                let sIdx = spec.arraySlotAtPc[ins.pc]!
                let idxVid = getValId(ins.b)
                let provenLoaded = isIntAt(ins.b, idx) && (loadedElems[ElemKey(slot: sIdx, idxValId: idxVid)] != nil)
                let bceElided = mode.isInt64 && (spec.bcePlan?.elidedPcs.contains(ins.pc) ?? false)
                loadedElems.removeAll(keepingCapacity: true)
                let bl = bailLbl(ins.pc)
                let bcePrefix = bceElided ? "" : "if (__builtin_expect((uint64_t)_i\(ins.b) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); "
                switch mode {
                case .packedDouble:
                    let wExpr = asDbl(ins.c, idx)
                    if provenLoaded {
                        out += "\(ind){ double _wv = \(wExpr); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); }\n"
                    } else if isIntAt(ins.b, idx) {
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.b) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); double _wv = \(wExpr); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); }\n"
                    } else {
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.b), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); double _wv = \(wExpr); memcpy(_p_\(sIdx) + (size_t)_idx * 8u, &_wv, 8u); }\n"
                    }
                case .packedDoubleInt64:
                    if provenLoaded || bceElided {
                        out += "\(ind){ double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); }\n"
                    } else {
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.b) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); }\n"
                    }
                case .packedSVDouble:
                    bailoutSites.append((idx: idx, pc: ins.pc))
                    let wExpr = asDbl(ins.c, idx)
                    if provenLoaded {
                        out += "\(ind){ uint32_t _nsv = 0u; if (__builtin_expect(!ch_aot_try_pack_smi_d(\(wExpr), &_nsv), 0)) goto \(bl); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                    } else if isIntAt(ins.b, idx) {
                        out += "\(ind){ if (__builtin_expect((uint64_t)_i\(ins.b) >= (uint64_t)_len_\(sIdx), 0)) goto \(bl); uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); uint32_t _nsv = 0u; if (__builtin_expect(_cur == CH_SV_EMPTY || !ch_aot_try_pack_smi_d(\(wExpr), &_nsv), 0)) goto \(bl); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                    } else {
                        out += "\(ind){ uint32_t _idx; if (__builtin_expect(!ch_aot_array_index(_d\(ins.b), &_idx) || _idx >= _len_\(sIdx), 0)) goto \(bl); uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)_idx * 4u, 4u); uint32_t _nsv = 0u; if (__builtin_expect(_cur == CH_SV_EMPTY || !ch_aot_try_pack_smi_d(\(wExpr), &_nsv), 0)) goto \(bl); memcpy(_p_\(sIdx) + (size_t)_idx * 4u, &_nsv, 4u); }\n"
                    }
                case .packedSVInt64:
                    if spec.noSmiCheckSetElemPcs.contains(ins.pc) {
                        if provenLoaded {
                            out += "\(ind){ uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                        } else {
                            bailoutSites.append((idx: idx, pc: ins.pc))
                            out += "\(ind){ \(bcePrefix)uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); if (__builtin_expect(_cur == CH_SV_EMPTY, 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                        }
                    } else {
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        if provenLoaded {
                            out += "\(ind){ if (__builtin_expect((uint64_t)(_i\(ins.c) + INT64_C(268435456)) >= UINT64_C(536870912), 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                        } else {
                            out += "\(ind){ \(bcePrefix)uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); if (__builtin_expect(_cur == CH_SV_EMPTY || (uint64_t)(_i\(ins.c) + INT64_C(268435456)) >= UINT64_C(536870912), 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); }\n"
                        }
                    }
                case .mixedInt64:
                    if spec.noSmiCheckSetElemPcs.contains(ins.pc) {
                        if provenLoaded {
                            out += "\(ind){ if (_isD_\(sIdx)) { double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); } else { uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); } }\n"
                        } else {
                            bailoutSites.append((idx: idx, pc: ins.pc))
                            out += "\(ind){ \(bcePrefix)if (_isD_\(sIdx)) { double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); } else { uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); if (__builtin_expect(_cur == CH_SV_EMPTY, 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); } }\n"
                        }
                    } else {
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        if provenLoaded {
                            out += "\(ind){ if (_isD_\(sIdx)) { double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); } else { if (__builtin_expect((uint64_t)(_i\(ins.c) + INT64_C(268435456)) >= UINT64_C(536870912), 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); } }\n"
                        } else {
                            out += "\(ind){ \(bcePrefix)if (_isD_\(sIdx)) { double _wv = (double)_i\(ins.c); memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 8u, &_wv, 8u); } else { uint32_t _cur; memcpy(&_cur, _p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, 4u); if (__builtin_expect(_cur == CH_SV_EMPTY || (uint64_t)(_i\(ins.c) + INT64_C(268435456)) >= UINT64_C(536870912), 0)) goto \(bl); uint32_t _nsv = ((uint32_t)(int32_t)_i\(ins.c) << 3) | CH_STAG_SMI; memcpy(_p_\(sIdx) + (size_t)(uint64_t)_i\(ins.b) * 4u, &_nsv, 4u); } }\n"
                        }
                    }
                }

            case UInt32(CH_OP_INC_REG.rawValue):
                if dstIsInt(ins.pc) {
                    if noOverflowAt(ins.pc) {
                        out += "\(ind)_i\(ins.a) += 1;\n"
                    } else {
                        let bl = bailLbl(ins.pc)
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ int64_t _t = _i\(ins.a) + 1; if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                    }
                } else {
                    out += "\(ind)_d\(ins.a) = \(asDbl(ins.a, idx)) + 1.0;\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_DEC_REG.rawValue):
                if dstIsInt(ins.pc) {
                    if noOverflowAt(ins.pc) {
                        out += "\(ind)_i\(ins.a) -= 1;\n"
                    } else {
                        let bl = bailLbl(ins.pc)
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ int64_t _t = _i\(ins.a) - 1; if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                    }
                } else {
                    out += "\(ind)_d\(ins.a) = \(asDbl(ins.a, idx)) - 1.0;\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_ADD.rawValue):
                if dstIsInt(ins.pc) {
                    if noOverflowAt(ins.pc) {
                        out += "\(ind)_i\(ins.a) = _i\(ins.b) + _i\(ins.c);\n"
                    } else {
                        let bl = bailLbl(ins.pc)
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ int64_t _t = _i\(ins.b) + _i\(ins.c); if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                    }
                } else {
                    out += "\(ind)_d\(ins.a) = \(asDbl(ins.b, idx)) + \(asDbl(ins.c, idx));\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_SUB.rawValue):
                if dstIsInt(ins.pc) {
                    if noOverflowAt(ins.pc) {
                        out += "\(ind)_i\(ins.a) = _i\(ins.b) - _i\(ins.c);\n"
                    } else {
                        let bl = bailLbl(ins.pc)
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        out += "\(ind){ int64_t _t = _i\(ins.b) - _i\(ins.c); if (__builtin_expect((uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                    }
                } else {
                    out += "\(ind)_d\(ins.a) = \(asDbl(ins.b, idx)) - \(asDbl(ins.c, idx));\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_MUL.rawValue):
                if dstIsInt(ins.pc) {
                    let noOvf = noOverflowAt(ins.pc)
                    let nzGuard = mulNzAt(ins.pc)
                    let nzExpr: String?
                    switch nzGuard {
                    case .noGuard: nzExpr = nil
                    case .lhsNeg: nzExpr = "(_t == 0 && _i\(ins.b) < 0)"
                    case .rhsNeg: nzExpr = "(_t == 0 && _i\(ins.c) < 0)"
                    case .eitherNeg: nzExpr = "(_t == 0 && (_i\(ins.b) < 0 || _i\(ins.c) < 0))"
                    }
                    if noOvf {
                        if let nz = nzExpr {
                            let bl = bailLbl(ins.pc)
                            bailoutSites.append((idx: idx, pc: ins.pc))
                            out += "\(ind){ int64_t _t = _i\(ins.b) * _i\(ins.c); if (__builtin_expect(\(nz), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                        } else {
                            out += "\(ind)_i\(ins.a) = _i\(ins.b) * _i\(ins.c);\n"
                        }
                    } else {
                        let bl = bailLbl(ins.pc)
                        bailoutSites.append((idx: idx, pc: ins.pc))
                        let nzSuffix = nzExpr.map { " || \($0)" } ?? ""
                        out += "\(ind){ int64_t _t; if (__builtin_expect(__builtin_mul_overflow(_i\(ins.b), _i\(ins.c), &_t) || (uint64_t)(_t + (INT64_C(1) << 52)) >= (UINT64_C(1) << 53)\(nzSuffix), 0)) goto \(bl); _i\(ins.a) = _t; }\n"
                    }
                } else {
                    out += "\(ind)_d\(ins.a) = \(asDbl(ins.b, idx)) * \(asDbl(ins.c, idx));\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_DIV.rawValue):
                out += "\(ind)_d\(ins.a) = \(asDbl(ins.b, idx)) / \(asDbl(ins.c, idx));\n"
                defFresh(ins.a)

            case UInt32(CH_OP_MOD.rawValue):
                out += "\(ind)_d\(ins.a) = fmod(\(asDbl(ins.b, idx)), \(asDbl(ins.c, idx)));\n"
                defFresh(ins.a)

            case UInt32(CH_OP_NEG.rawValue):
                out += "\(ind)_d\(ins.a) = -\(asDbl(ins.b, idx));\n"
                defFresh(ins.a)

            case UInt32(CH_OP_BIT_AND.rawValue):
                let expr = "(int32_t)((uint32_t)\(asI32(ins.b, idx)) & (uint32_t)\(asI32(ins.c, idx)))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_BIT_OR.rawValue):
                let expr = "(int32_t)((uint32_t)\(asI32(ins.b, idx)) | (uint32_t)\(asI32(ins.c, idx)))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_BIT_XOR.rawValue):
                let expr = "(int32_t)((uint32_t)\(asI32(ins.b, idx)) ^ (uint32_t)\(asI32(ins.c, idx)))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_BIT_NOT.rawValue):
                let expr = "(int32_t)(~(uint32_t)\(asI32(ins.b, idx)))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_SHL.rawValue):
                let expr = "(int32_t)((uint32_t)\(asI32(ins.b, idx)) << (\(asU32(ins.c, idx)) & 31u))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_SHR.rawValue):
                let expr = "(\(asI32(ins.b, idx)) >> (\(asU32(ins.c, idx)) & 31u))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_USHR.rawValue):
                let expr = "(\(asU32(ins.b, idx)) >> (\(asU32(ins.c, idx)) & 31u))"
                if dstIsInt(ins.pc) { out += "\(ind)_i\(ins.a) = (int64_t)(uint64_t)\(expr);\n" }
                else { out += "\(ind)_d\(ins.a) = (double)\(expr);\n" }
                defFresh(ins.a)

            case UInt32(CH_OP_LT.rawValue):
                if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) { out += "\(ind)_b\(ins.a) = (_i\(ins.b) < _i\(ins.c));\n" }
                else { out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) < \(asDbl(ins.c, idx)));\n" }
                defFresh(ins.a)
            case UInt32(CH_OP_LE.rawValue):
                if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) { out += "\(ind)_b\(ins.a) = (_i\(ins.b) <= _i\(ins.c));\n" }
                else { out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) <= \(asDbl(ins.c, idx)));\n" }
                defFresh(ins.a)
            case UInt32(CH_OP_GT.rawValue):
                if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) { out += "\(ind)_b\(ins.a) = (_i\(ins.b) > _i\(ins.c));\n" }
                else { out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) > \(asDbl(ins.c, idx)));\n" }
                defFresh(ins.a)
            case UInt32(CH_OP_GE.rawValue):
                if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) { out += "\(ind)_b\(ins.a) = (_i\(ins.b) >= _i\(ins.c));\n" }
                else { out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) >= \(asDbl(ins.c, idx)));\n" }
                defFresh(ins.a)
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = (_b\(ins.b) == _b\(ins.c));\n"
                } else if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) {
                    out += "\(ind)_b\(ins.a) = (_i\(ins.b) == _i\(ins.c));\n"
                } else {
                    out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) == \(asDbl(ins.c, idx)));\n"
                }
                defFresh(ins.a)
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = (_b\(ins.b) != _b\(ins.c));\n"
                } else if isIntAt(ins.b, idx) && isIntAt(ins.c, idx) {
                    out += "\(ind)_b\(ins.a) = (_i\(ins.b) != _i\(ins.c));\n"
                } else {
                    out += "\(ind)_b\(ins.a) = (\(asDbl(ins.b, idx)) != \(asDbl(ins.c, idx)));\n"
                }
                defFresh(ins.a)
            case UInt32(CH_OP_NOT.rawValue):
                if st[ins.b] == .bool {
                    out += "\(ind)_b\(ins.a) = !_b\(ins.b);\n"
                } else if isIntAt(ins.b, idx) {
                    out += "\(ind)_b\(ins.a) = (_i\(ins.b) == 0);\n"
                } else {
                    out += "\(ind)_b\(ins.a) = !(_d\(ins.b) != 0.0 && !isnan(_d\(ins.b)));\n"
                }
                defFresh(ins.a)

            case UInt32(CH_OP_JMP.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if let exitLive = spec.liveInAtExitPc[targetPc] {
                    emitSyncRegs(idx: idx, state: st, live: exitLive, indent: ind)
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
                } else if isIntAt(ins.a, idx) {
                    condExpr = isTrue ? "(_i\(ins.a) != 0)" : "(_i\(ins.a) == 0)"
                } else {
                    condExpr = isTrue ? "(_d\(ins.a) != 0.0 && !isnan(_d\(ins.a)))" : "!(_d\(ins.a) != 0.0 && !isnan(_d\(ins.a)))"
                }
                if let exitLive = spec.liveInAtExitPc[targetPc] {
                    out += "\(ind)if (\(condExpr)) {\n"
                    emitSyncRegs(idx: idx, state: st, live: exitLive, indent: ind + "    ")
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
            emitSyncRegs(idx: spec.body.count - 1, state: spec.stateBefore[spec.body.count - 1], live: exitLive, indent: ind)
            out += "\(ind)goto L_pc_\(ftPc);\n"
        }

        // Emit cold mid-loop bailout landing pads.
        for site in bailoutSites {
            let resumeLabel = (site.pc == lp) ? genLabel : "L_pc_\(site.pc)"
            out += "\(bailLbl(site.pc)):\n"
            emitSyncRegs(idx: site.idx, state: spec.stateBefore[site.idx], live: spec.liveInAtBodyIdx[site.idx], indent: ind)
            out += "\(ind)goto \(resumeLabel);\n"
        }
    }
}
