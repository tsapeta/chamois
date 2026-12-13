import CChamoisABI
import ChamoisCore
import Foundation

/// Symbolic index expression relative to a counted loop induction variable `_i`.
enum TAIndexExpr: Equatable {
    case affine(scale: Int, offset: Int)     // scale * _i + offset (scale: 1...8, offset: -16...16)
    case shiftRight(shift: Int, offset: Int) // (_i >> shift) + offset (shift: 1...4, offset: -16...16)
    case masked(mask: UInt32)                // _i & mask

    func cExpr() -> String {
        switch self {
        case .affine(let scale, let offset):
            let base = scale == 1 ? "(size_t)_i" : "((size_t)_i * \(scale)u)"
            if offset == 0 { return base }
            if offset > 0 { return "(\(base) + \(offset)u)" }
            return "(\(base) - \(-offset)u)"
        case .shiftRight(let shift, let offset):
            let base = "((size_t)(_i >> \(shift)u))"
            if offset == 0 { return base }
            if offset > 0 { return "(\(base) + \(offset)u)" }
            return "(\(base) - \(-offset)u)"
        case .masked(let mask):
            return "((size_t)(_i & \(mask)u))"
        }
    }

    func minIndexCExpr(startExpr: String) -> String {
        switch self {
        case .affine(let scale, let offset):
            return "((int64_t)\(startExpr) * \(scale)LL + (\(offset)LL))"
        case .shiftRight(let shift, let offset):
            return "((int64_t)(\(startExpr) >> \(shift)u) + (\(offset)LL))"
        case .masked:
            return "0LL"
        }
    }

    func maxIndexCExpr(lastExpr: String) -> String {
        switch self {
        case .affine(let scale, let offset):
            return "((int64_t)\(lastExpr) * \(scale)LL + (\(offset)LL))"
        case .shiftRight(let shift, let offset):
            return "((int64_t)(\(lastExpr) >> \(shift)u) + (\(offset)LL))"
        case .masked(let mask):
            return "\(Int64(mask))LL"
        }
    }
}

struct TypedArraySlot {
    let reg: Int
    let taKind: UInt16
    var isRead: Bool
    var isWritten: Bool
    var usedForLength: Bool
    var accesses: [TAIndexExpr]
}

struct TypedArrayKernelSpec {
    let loopTopPc: Int
    let afterPc: Int
    let counterReg: Int
    let step: Int
    let limitReg: Int?
    let limitConst: Double?
    let limitArrSlotIdx: Int?
    let headerLenDstReg: Int?
    let condReg: Int
    let arrays: [TypedArraySlot]
    let coreBody: [DecodedInst]
    let accessAtPc: [Int: (slotIdx: Int, idxExpr: TAIndexExpr)]
    let arrayMovePcs: Set<Int>
    let continueLabelPc: Int? // original PC of counter update if any internal jump targets it
    let bodyLabelPcs: Set<Int>
    let counterReadNumerically: Bool
    let liveInScalarRegs: [Int]
    let liveOutNumericRegs: [Int]
    let allBodyRegs: [Int]
}

enum TypedArrayLoopOpt {
    private enum BodyValKind: Equatable {
        case top
        case num
        case bool
        case arrayRef
        case bottom

        static func meet(_ a: BodyValKind, _ b: BodyValKind) -> BodyValKind {
            if a == .top { return b }
            if b == .top { return a }
            if a == b { return a }
            return .bottom
        }
    }

    static func elemSize(for taKind: UInt16) -> Int {
        switch Int32(taKind) {
        case Int32(CH_TA_UINT8), Int32(CH_TA_INT8), Int32(CH_TA_UINT8_CLAMPED): return 1
        case Int32(CH_TA_INT16), Int32(CH_TA_UINT16): return 2
        case Int32(CH_TA_INT32), Int32(CH_TA_UINT32), Int32(CH_TA_FLOAT32): return 4
        case Int32(CH_TA_FLOAT64): return 8
        default: return 1
        }
    }

    static func cElemType(for taKind: UInt16) -> String {
        switch Int32(taKind) {
        case Int32(CH_TA_UINT8), Int32(CH_TA_UINT8_CLAMPED): return "uint8_t"
        case Int32(CH_TA_INT8): return "int8_t"
        case Int32(CH_TA_INT16): return "int16_t"
        case Int32(CH_TA_UINT16): return "uint16_t"
        case Int32(CH_TA_INT32): return "int32_t"
        case Int32(CH_TA_UINT32): return "uint32_t"
        case Int32(CH_TA_FLOAT32): return "float"
        case Int32(CH_TA_FLOAT64): return "double"
        default: return "uint8_t"
        }
    }

    static func cReadExpr(ptrVar: String, idxExpr: String, taKind: UInt16) -> String {
        if Int32(taKind) == Int32(CH_TA_FLOAT64) {
            return "\(ptrVar)[\(idxExpr)]"
        }
        return "(double)\(ptrVar)[\(idxExpr)]"
    }

    static func cWriteStmt(ptrVar: String, idxExpr: String, valExpr: String, taKind: UInt16) -> String {
        switch Int32(taKind) {
        case Int32(CH_TA_UINT8):
            return "\(ptrVar)[\(idxExpr)] = (uint8_t)ch_f64_to_i32(\(valExpr));"
        case Int32(CH_TA_INT8):
            return "\(ptrVar)[\(idxExpr)] = (int8_t)ch_f64_to_i32(\(valExpr));"
        case Int32(CH_TA_UINT8_CLAMPED):
            return "\(ptrVar)[\(idxExpr)] = ch_f64_to_u8_clamped(\(valExpr));"
        case Int32(CH_TA_INT16):
            return "\(ptrVar)[\(idxExpr)] = (int16_t)ch_f64_to_i32(\(valExpr));"
        case Int32(CH_TA_UINT16):
            return "\(ptrVar)[\(idxExpr)] = (uint16_t)ch_f64_to_u32(\(valExpr));"
        case Int32(CH_TA_INT32):
            return "\(ptrVar)[\(idxExpr)] = ch_f64_to_i32(\(valExpr));"
        case Int32(CH_TA_UINT32):
            return "\(ptrVar)[\(idxExpr)] = ch_f64_to_u32(\(valExpr));"
        case Int32(CH_TA_FLOAT32):
            return "\(ptrVar)[\(idxExpr)] = (float)(\(valExpr));"
        case Int32(CH_TA_FLOAT64):
            return "\(ptrVar)[\(idxExpr)] = \(valExpr);"
        default:
            return "\(ptrVar)[\(idxExpr)] = (uint8_t)ch_f64_to_i32(\(valExpr));"
        }
    }

    /// Collect TypedArray parameter hints and single-assignment `MOVE` aliases across a function.
    /// Every hint is strictly verified at runtime before entering a specialized loop.
    static func collectTypedArrayHints(insts: [DecodedInst], paramTypeHints: [TypeHint]) -> [Int: UInt16] {
        var hints: [Int: UInt16] = [:]
        for (p, h) in paramTypeHints.enumerated() {
            if let k = h.typedArrayKind {
                hints[p] = k
            }
        }
        guard !hints.isEmpty else { return [:] }
        for ins in insts {
            if ins.op == UInt32(CH_OP_MOVE.rawValue) {
                if hints[ins.a] == nil, let hk = hints[ins.b] {
                    hints[ins.a] = hk
                }
            }
        }
        return hints
    }

    /// Match a general counted TypedArray compute loop (`for (let i = s; i < n; i += step)`).
    static func matchKernel(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        consts: [Double],
        regTAHints: [Int: UInt16],
        liveOutAtAfterPc: [Int]?
    ) -> TypedArrayKernelSpec? {
        guard !regTAHints.isEmpty, !body.isEmpty else { return nil }

        // Parse counted header (`counter < limit` with optional MOVE / LOAD_INT / LOAD_CONST / GET_LENGTH)
        guard let lastHdr = header.last,
              lastHdr.op == UInt32(CH_OP_LT.rawValue),
              lastHdr.a == condReg else { return nil }

        var hAliases: [Int: Int] = [:]
        var hConstVals: [Int: Double] = [:]
        var hLengthOf: [Int: (arrReg: Int, dstReg: Int)] = [:]
        var hWrittenRegs: Set<Int> = [condReg]
        for ins in header.dropLast() {
            hWrittenRegs.insert(ins.a)
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                hAliases[ins.a] = hAliases[ins.b] ?? ins.b
                hConstVals.removeValue(forKey: ins.a)
                hLengthOf.removeValue(forKey: ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                hConstVals[ins.a] = Double(ins.sbx)
                hAliases.removeValue(forKey: ins.a)
                hLengthOf.removeValue(forKey: ins.a)
            case UInt32(CH_OP_LOAD_CONST.rawValue) where ins.bx < consts.count:
                hConstVals[ins.a] = consts[ins.bx]
                hAliases.removeValue(forKey: ins.a)
                hLengthOf.removeValue(forKey: ins.a)
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let src = hAliases[ins.b] ?? ins.b
                hLengthOf[ins.a] = (arrReg: src, dstReg: ins.a)
                hAliases.removeValue(forKey: ins.a)
                hConstVals.removeValue(forKey: ins.a)
            default:
                return nil
            }
        }
        let counterReg = hAliases[lastHdr.b] ?? lastHdr.b
        guard !hWrittenRegs.contains(counterReg) else { return nil }

        var limitReg: Int? = nil
        var limitConst: Double? = nil
        var limitLengthArrReg: Int? = nil
        var headerLenDstReg: Int? = nil
        if let lc = hConstVals[lastHdr.c] {
            limitConst = lc
        } else if let lo = hLengthOf[lastHdr.c] {
            guard regTAHints[lo.arrReg] != nil else { return nil }
            limitLengthArrReg = lo.arrReg
            headerLenDstReg = lo.dstReg
        } else {
            limitReg = hAliases[lastHdr.c] ?? lastHdr.c
        }

        // Parse loop counter increment at the tail of `body`:
        //   - `INC_REG counterReg` (with optional preceding postfix `MOVE tmp, counterReg`), step = 1
        //   - `LOAD_INT kReg, k; ADD counterReg, counterReg, kReg` (or via tmp + MOVE), step = 1...16
        guard let tailUpdate = parseCounterUpdate(body: body, counterReg: counterReg) else {
            return nil
        }
        let coreBody = tailUpdate.coreBody
        let step = tailUpdate.step
        let updateStartPc = tailUpdate.updateStartPc
        guard !coreBody.isEmpty else { return nil }

        // Map coreBody PCs and validate all internal jumps are strictly forward within coreBody (or to updateStartPc)
        var pcToCoreIdx: [Int: Int] = [:]
        for (idx, ins) in coreBody.enumerated() { pcToCoreIdx[ins.pc] = idx }

        var bodyLabelPcs = Set<Int>()
        var hasContinueJump = false
        for (idx, ins) in coreBody.enumerated() {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                guard ins.sbx >= 0 else { return nil }
                let targetPc = ins.pc + ins.len + ins.sbx
                if targetPc == updateStartPc {
                    hasContinueJump = true
                } else if let tIdx = pcToCoreIdx[targetPc], tIdx > idx {
                    bodyLabelPcs.insert(targetPc)
                } else {
                    return nil
                }
            }
        }
        // Reject if any jump landed in the middle of the counter update sequence
        for ins in coreBody {
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                let targetPc = ins.pc + ins.len + ins.sbx
                if targetPc > updateStartPc { return nil }
            }
        }

        // Collect all TypedArray slots and track index expressions + numeric/bool types
        var arrays: [TypedArraySlot] = []
        var arrRegToSlot: [Int: Int] = [:]
        func ensureArraySlot(reg: Int, read: Bool, write: Bool, forLength: Bool) -> Int? {
            guard let kind = regTAHints[reg] else { return nil }
            if let existing = arrRegToSlot[reg] {
                if read { arrays[existing].isRead = true }
                if write { arrays[existing].isWritten = true }
                if forLength { arrays[existing].usedForLength = true }
                return existing
            }
            guard arrays.count < 6 else { return nil }
            let slot = arrays.count
            arrRegToSlot[reg] = slot
            arrays.append(TypedArraySlot(
                reg: reg,
                taKind: kind,
                isRead: read,
                isWritten: write,
                usedForLength: forLength,
                accesses: []
            ))
            return slot
        }

        var limitArrSlotIdx: Int? = nil
        if let lr = limitLengthArrReg {
            limitArrSlotIdx = ensureArraySlot(reg: lr, read: false, write: false, forLength: true)
        }

        // Pass 1: track symbolic index expressions & validate opcodes using forward DAG intersection
        // so index temporaries computed before a ternary/if RHS survive merge points when unmodified
        // along all branches, while differently-modified registers safely drop to unknown.
        let nBody = coreBody.count
        var accessAtPc: [Int: (slotIdx: Int, idxExpr: TAIndexExpr)] = [:]
        var arrayMovePcs = Set<Int>()
        var constIn = Array(repeating: [Int: Int](), count: nBody)
        var idxIn = Array(repeating: [Int: TAIndexExpr](), count: nBody)
        var arrAliasIn = Array(repeating: [Int: Int](), count: nBody)
        var hasStateIn = Array(repeating: false, count: nBody)
        idxIn[0] = [counterReg: .affine(scale: 1, offset: 0)]
        for r in regTAHints.keys { arrAliasIn[0][r] = r }
        hasStateIn[0] = true
        var writtenRegs = Set<Int>()
        var allTouchedRegs = Set<Int>([counterReg])
        var counterReadNumerically = false
        var sawElemAccess = false

        func mergeIntoSucc(_ s: Int, consts cOut: [Int: Int], idxs iOut: [Int: TAIndexExpr], aliases aOut: [Int: Int]) {
            if !hasStateIn[s] {
                constIn[s] = cOut
                idxIn[s] = iOut
                arrAliasIn[s] = aOut
                hasStateIn[s] = true
            } else {
                constIn[s] = constIn[s].filter { cOut[$0.key] == $0.value }
                idxIn[s] = idxIn[s].filter { iOut[$0.key] == $0.value }
                arrAliasIn[s] = arrAliasIn[s].filter { aOut[$0.key] == $0.value }
            }
        }

        for (bodyIdx, ins) in coreBody.enumerated() {
            var constInts = hasStateIn[bodyIdx] ? constIn[bodyIdx] : [:]
            var idxExprs = hasStateIn[bodyIdx] ? idxIn[bodyIdx] : [counterReg: .affine(scale: 1, offset: 0)]
            var arrAlias = hasStateIn[bodyIdx] ? arrAliasIn[bodyIdx] : [:]
            idxExprs[counterReg] = .affine(scale: 1, offset: 0)
            // Counter must never be overwritten inside coreBody
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                if ins.a == counterReg { return nil }
            default:
                if ins.a == counterReg { return nil }
                arrAlias.removeValue(forKey: ins.a)
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_LOAD_INT.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a)
                constInts[ins.a] = ins.sbx
                idxExprs.removeValue(forKey: ins.a)
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                guard ins.bx < consts.count else { return nil }
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a)
                let d = consts[ins.bx]
                if d.isFinite && d >= -65536.0 && d <= 65536.0 && Double(Int(d)) == d {
                    constInts[ins.a] = Int(d)
                } else {
                    constInts.removeValue(forKey: ins.a)
                }
                idxExprs.removeValue(forKey: ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                writtenRegs.insert(ins.a)
                if let canon = arrAlias[ins.b] {
                    arrAlias[ins.a] = canon
                    arrayMovePcs.insert(ins.pc)
                    constInts.removeValue(forKey: ins.a)
                    idxExprs.removeValue(forKey: ins.a)
                } else {
                    arrAlias.removeValue(forKey: ins.a)
                    allTouchedRegs.insert(ins.a)
                    allTouchedRegs.insert(ins.b)
                    if let ci = constInts[ins.b] { constInts[ins.a] = ci } else { constInts.removeValue(forKey: ins.a) }
                    if let ie = idxExprs[ins.b] { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
                    if ins.b == counterReg { counterReadNumerically = true }
                }
            case UInt32(CH_OP_ADD.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                let ie = combineAddIndex(idxExprs[ins.b], constInts[ins.b], idxExprs[ins.c], constInts[ins.c])
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_SUB.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                let ie = combineSubIndex(idxExprs[ins.b], constInts[ins.c])
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_MUL.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                let ie = combineMulIndex(idxExprs[ins.b], constInts[ins.b], idxExprs[ins.c], constInts[ins.c])
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_SHL.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                var ie: TAIndexExpr? = nil
                if case .affine(let s, let o) = idxExprs[ins.b], let k = constInts[ins.c], k >= 0 && k <= 3 {
                    let mul = 1 << k
                    if s * mul <= 8 && abs(o * mul) <= 16 { ie = .affine(scale: s * mul, offset: o * mul) }
                }
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                var ie: TAIndexExpr? = nil
                if case .affine(1, 0) = idxExprs[ins.b], let k = constInts[ins.c], k >= 1 && k <= 4 {
                    ie = .shiftRight(shift: k, offset: 0)
                }
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_BIT_AND.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                var ie: TAIndexExpr? = nil
                if case .affine(1, 0) = idxExprs[ins.b], let m = constInts[ins.c], m >= 0 && m <= 65535 {
                    ie = .masked(mask: UInt32(m))
                } else if case .affine(1, 0) = idxExprs[ins.c], let m = constInts[ins.b], m >= 0 && m <= 65535 {
                    ie = .masked(mask: UInt32(m))
                }
                constInts.removeValue(forKey: ins.a)
                if let ie { idxExprs[ins.a] = ie } else { idxExprs.removeValue(forKey: ins.a) }
            case UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b); allTouchedRegs.insert(ins.c)
                if ins.b == counterReg || ins.c == counterReg { counterReadNumerically = true }
                constInts.removeValue(forKey: ins.a)
                idxExprs.removeValue(forKey: ins.a)
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_NOT.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a); allTouchedRegs.insert(ins.b)
                if ins.b == counterReg { counterReadNumerically = true }
                constInts.removeValue(forKey: ins.a)
                idxExprs.removeValue(forKey: ins.a)
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a)
                constInts.removeValue(forKey: ins.a)
                idxExprs.removeValue(forKey: ins.a)
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                allTouchedRegs.insert(ins.a)
                if ins.a == counterReg { counterReadNumerically = true }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                let canonObj = arrAlias[ins.b] ?? ins.b
                guard let idxE = idxExprs[ins.c],
                      let slot = ensureArraySlot(reg: canonObj, read: true, write: false, forLength: false) else {
                    return nil
                }
                arrays[slot].accesses.append(idxE)
                accessAtPc[ins.pc] = (slotIdx: slot, idxExpr: idxE)
                writtenRegs.insert(ins.a)
                allTouchedRegs.insert(ins.a)
                constInts.removeValue(forKey: ins.a)
                idxExprs.removeValue(forKey: ins.a)
                sawElemAccess = true
            case UInt32(CH_OP_SET_ELEM.rawValue):
                let canonObj = arrAlias[ins.a] ?? ins.a
                guard let idxE = idxExprs[ins.b],
                      let slot = ensureArraySlot(reg: canonObj, read: false, write: true, forLength: false) else {
                    return nil
                }
                arrays[slot].accesses.append(idxE)
                accessAtPc[ins.pc] = (slotIdx: slot, idxExpr: idxE)
                allTouchedRegs.insert(ins.c)
                if ins.c == counterReg { counterReadNumerically = true }
                sawElemAccess = true
            default:
                return nil
            }

            if hasStateIn[bodyIdx] {
                switch ins.op {
                case UInt32(CH_OP_JMP.rawValue):
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let t = pcToCoreIdx[targetPc] {
                        mergeIntoSucc(t, consts: constInts, idxs: idxExprs, aliases: arrAlias)
                    }
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    if bodyIdx + 1 < nBody {
                        mergeIntoSucc(bodyIdx + 1, consts: constInts, idxs: idxExprs, aliases: arrAlias)
                    }
                    let targetPc = ins.pc + ins.len + ins.sbx
                    if let t = pcToCoreIdx[targetPc] {
                        mergeIntoSucc(t, consts: constInts, idxs: idxExprs, aliases: arrAlias)
                    }
                default:
                    if bodyIdx + 1 < nBody {
                        mergeIntoSucc(bodyIdx + 1, consts: constInts, idxs: idxExprs, aliases: arrAlias)
                    }
                }
            }
        }

        guard sawElemAccess, !arrays.isEmpty else { return nil }

        // No TypedArray register or limitReg may be overwritten inside the loop!
        let arrayRegSet = Set(arrays.map { $0.reg })
        if !arrayRegSet.isDisjoint(with: writtenRegs) { return nil }
        if !arrayRegSet.isDisjoint(with: hWrittenRegs) { return nil }
        if arrayRegSet.contains(counterReg) { return nil }
        if let lr = limitReg, writtenRegs.contains(lr) || arrayRegSet.contains(lr) { return nil }

        // If the loop has internal branches, verify strict `.num` vs `.bool` discipline via CFG dataflow
        // across one iteration of `coreBody` (so booleans never leak to arithmetic/SET_ELEM/liveOut
        // and any conditionally-written live-out reg is live-in!).
        let liveOutSet: Set<Int>
        if let lo = liveOutAtAfterPc {
            liveOutSet = Set(lo)
        } else {
            // Conservative fallback when liveness info isn't available: assume all written regs are live-out
            liveOutSet = writtenRegs.union([counterReg])
        }

        // Exact backward DAG liveness over `coreBody` (2 passes capture cross-iteration live-in values
        // like accumulators as well as conditionally-written live-out values, without over-requiring
        // body-local temporaries defined on all branches before use).
        var bSuccs = Array(repeating: [Int](), count: nBody)
        var bUses = Array(repeating: Set<Int>(), count: nBody)
        var bDefs = Array(repeating: Set<Int>(), count: nBody)
        for i in 0..<nBody {
            let ins = coreBody[i]
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if let t = pcToCoreIdx[targetPc] { bSuccs[i].append(t) }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                bUses[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
                let targetPc = ins.pc + ins.len + ins.sbx
                if let t = pcToCoreIdx[targetPc] { bSuccs[i].append(t) }
            case UInt32(CH_OP_NOP.rawValue):
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_MOVE.rawValue):
                if !arrayMovePcs.contains(ins.pc) {
                    bUses[i].insert(ins.b)
                }
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_NOT.rawValue):
                bUses[i].insert(ins.b)
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                bUses[i].insert(ins.a)
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            case UInt32(CH_OP_SET_ELEM.rawValue):
                bUses[i].insert(ins.c)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            default:
                bUses[i].insert(ins.b)
                bUses[i].insert(ins.c)
                bDefs[i].insert(ins.a)
                if i + 1 < nBody { bSuccs[i].append(i + 1) }
            }
        }

        func computeDagLiveIn(exitLive: Set<Int>) -> Set<Int> {
            var lIn = Array(repeating: Set<Int>(), count: nBody)
            var i = nBody - 1
            while i >= 0 {
                var lOut = Set<Int>()
                if bSuccs[i].isEmpty {
                    lOut = exitLive
                } else {
                    for s in bSuccs[i] { lOut.formUnion(lIn[s]) }
                    // A conditional branch whose target is `continueLabelPc` exits the iteration!
                    let ins = coreBody[i]
                    if (ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) &&
                       ins.pc + ins.len + ins.sbx == updateStartPc {
                        lOut.formUnion(exitLive)
                    }
                }
                lIn[i] = bUses[i].union(lOut.subtracting(bDefs[i]))
                i -= 1
            }
            return lIn[0]
        }

        let liveOutWritten = writtenRegs.intersection(liveOutSet)
        let pass1LiveIn = computeDagLiveIn(exitLive: liveOutWritten)
        let exactBodyLiveIn = computeDagLiveIn(exitLive: liveOutWritten.union(pass1LiveIn))

        // Check numeric vs bool vs arrayRef safety over one iteration (treating pre-loop scalar inputs as `.num`)
        var entryKind: [Int: BodyValKind] = [counterReg: .num]
        for r in arrayRegSet {
            entryKind[r] = .arrayRef
        }
        for r in exactBodyLiveIn where !arrayRegSet.contains(r) {
            entryKind[r] = .num
        }

        var kindIn = Array(repeating: [Int: BodyValKind](), count: nBody)
        var kindOut = Array(repeating: [Int: BodyValKind](), count: nBody)
        var exitKinds: [[Int: BodyValKind]] = []
        kindIn[0] = entryKind

        for i in 0..<nBody {
            let ins = coreBody[i]
            let cur = kindIn[i]
            var nxt = cur
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                nxt[ins.a] = .num
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard cur[ins.b] == .arrayRef else { return nil }
                nxt[ins.a] = .num
            case UInt32(CH_OP_MOVE.rawValue):
                guard let kb = cur[ins.b], kb != .bottom else { return nil }
                if kb == .arrayRef {
                    guard arrayMovePcs.contains(ins.pc) else { return nil }
                } else {
                    guard !arrayMovePcs.contains(ins.pc) else { return nil }
                }
                nxt[ins.a] = kb
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue):
                guard cur[ins.b] == .num && cur[ins.c] == .num else { return nil }
                nxt[ins.a] = .num
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                guard cur[ins.b] == .num else { return nil }
                nxt[ins.a] = .num
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                guard cur[ins.a] == .num else { return nil }
                nxt[ins.a] = .num
            case UInt32(CH_OP_NOT.rawValue):
                guard cur[ins.b] == .num || cur[ins.b] == .bool else { return nil }
                nxt[ins.a] = .bool
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard cur[ins.b] == .num && cur[ins.c] == .num else { return nil }
                nxt[ins.a] = .bool
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                guard cur[ins.a] == .num || cur[ins.a] == .bool else { return nil }
            case UInt32(CH_OP_SET_ELEM.rawValue):
                guard cur[ins.a] == .arrayRef && cur[ins.c] == .num else { return nil }
            default:
                return nil
            }
            kindOut[i] = nxt
            if bSuccs[i].isEmpty {
                exitKinds.append(nxt)
            } else {
                if (ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) &&
                   ins.pc + ins.len + ins.sbx == updateStartPc {
                    exitKinds.append(nxt)
                }
                for s in bSuccs[i] {
                    if kindIn[s].isEmpty {
                        kindIn[s] = nxt
                    } else {
                        var merged = kindIn[s]
                        let keys = Set(merged.keys).union(nxt.keys)
                        for k in keys {
                            let a = merged[k] ?? .bottom
                            let b = nxt[k] ?? .bottom
                            merged[k] = BodyValKind.meet(a, b)
                        }
                        kindIn[s] = merged
                    }
                }
            }
        }

        // Verify every live-out register and every cross-iteration live-in register ends with `.num`
        for r in liveOutWritten.union(exactBodyLiveIn.intersection(writtenRegs)) {
            for ek in exitKinds {
                guard ek[r] == .num else { return nil }
            }
        }

        var exactLiveIn = exactBodyLiveIn
        if let lr = limitReg { exactLiveIn.insert(lr) }
        exactLiveIn.remove(counterReg)
        exactLiveIn.subtract(arrayRegSet)

        let bodyRegs = allTouchedRegs.subtracting(arrayRegSet)
        let writeBackRegs = liveOutWritten.subtracting(arrayRegSet).subtracting([counterReg, condReg])

        return TypedArrayKernelSpec(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            counterReg: counterReg,
            step: step,
            limitReg: limitReg,
            limitConst: limitConst,
            limitArrSlotIdx: limitArrSlotIdx,
            headerLenDstReg: headerLenDstReg,
            condReg: condReg,
            arrays: arrays,
            coreBody: coreBody,
            accessAtPc: accessAtPc,
            arrayMovePcs: arrayMovePcs,
            continueLabelPc: hasContinueJump ? updateStartPc : nil,
            bodyLabelPcs: bodyLabelPcs,
            counterReadNumerically: counterReadNumerically,
            liveInScalarRegs: exactLiveIn.sorted(),
            liveOutNumericRegs: writeBackRegs.sorted(),
            allBodyRegs: bodyRegs.sorted()
        )
    }

    private static func parseCounterUpdate(
        body: [DecodedInst],
        counterReg: Int
    ) -> (coreBody: [DecodedInst], step: Int, updateStartPc: Int)? {
        guard let last = body.last else { return nil }
        // Pattern A: `INC_REG counterReg` (optionally preceded by unused postfix `MOVE tmp, counterReg`)
        if last.op == UInt32(CH_OP_INC_REG.rawValue) && last.a == counterReg {
            var core = Array(body.dropLast())
            var startPc = last.pc
            if let prev = core.last,
               prev.op == UInt32(CH_OP_MOVE.rawValue),
               prev.b == counterReg,
               prev.a != counterReg {
                // Only strip postfix MOVE if tmp isn't referenced in header (it's always dead in `for (..; i++)`)
                startPc = prev.pc
                core.removeLast()
            }
            return (core, 1, startPc)
        }
        // Pattern B: `LOAD_INT rK, step; ADD counterReg, counterReg, rK` (or `ADD rT, counterReg, rK; MOVE counterReg, rT`)
        if last.op == UInt32(CH_OP_ADD.rawValue), last.a == counterReg, body.count >= 2 {
            let prev = body[body.count - 2]
            if prev.op == UInt32(CH_OP_LOAD_INT.rawValue),
               prev.sbx >= 1 && prev.sbx <= 16,
               ((last.b == counterReg && last.c == prev.a) || (last.c == counterReg && last.b == prev.a)) {
                return (Array(body.dropLast(2)), prev.sbx, prev.pc)
            }
        }
        if last.op == UInt32(CH_OP_MOVE.rawValue), last.a == counterReg, body.count >= 3 {
            let addIns = body[body.count - 2]
            let loadIns = body[body.count - 3]
            if addIns.op == UInt32(CH_OP_ADD.rawValue),
               addIns.a == last.b,
               loadIns.op == UInt32(CH_OP_LOAD_INT.rawValue),
               loadIns.sbx >= 1 && loadIns.sbx <= 16,
               ((addIns.b == counterReg && addIns.c == loadIns.a) || (addIns.c == counterReg && addIns.b == loadIns.a)) {
                return (Array(body.dropLast(3)), loadIns.sbx, loadIns.pc)
            }
        }
        return nil
    }

    private static func combineAddIndex(
        _ eb: TAIndexExpr?, _ cb: Int?, _ ec: TAIndexExpr?, _ cc: Int?
    ) -> TAIndexExpr? {
        func apply(_ e: TAIndexExpr, _ k: Int) -> TAIndexExpr? {
            switch e {
            case .affine(let s, let o) where abs(o + k) <= 16:
                return .affine(scale: s, offset: o + k)
            case .shiftRight(let sh, let o) where abs(o + k) <= 16:
                return .shiftRight(shift: sh, offset: o + k)
            default:
                return nil
            }
        }
        if let e = eb, let k = cc { return apply(e, k) }
        if let e = ec, let k = cb { return apply(e, k) }
        return nil
    }

    private static func combineSubIndex(_ eb: TAIndexExpr?, _ cc: Int?) -> TAIndexExpr? {
        guard let e = eb, let k = cc else { return nil }
        switch e {
        case .affine(let s, let o) where abs(o - k) <= 16:
            return .affine(scale: s, offset: o - k)
        case .shiftRight(let sh, let o) where abs(o - k) <= 16:
            return .shiftRight(shift: sh, offset: o - k)
        default:
            return nil
        }
    }

    private static func combineMulIndex(
        _ eb: TAIndexExpr?, _ cb: Int?, _ ec: TAIndexExpr?, _ cc: Int?
    ) -> TAIndexExpr? {
        func apply(_ e: TAIndexExpr, _ k: Int) -> TAIndexExpr? {
            guard k >= 1 && k <= 8 else { return nil }
            if case .affine(let s, let o) = e, s * k <= 8 && abs(o * k) <= 16 {
                return .affine(scale: s * k, offset: o * k)
            }
            return nil
        }
        if let e = eb, let k = cc { return apply(e, k) }
        if let e = ec, let k = cb { return apply(e, k) }
        return nil
    }

    // MARK: - C11 Emission

    static func emitKernel(_ spec: TypedArrayKernelSpec, fnConsts: [Double], into out: inout String) {
        let topPc = spec.loopTopPc
        var numChecks = ["ch_is_number(r\(spec.counterReg))"]
        for r in spec.liveInScalarRegs {
            numChecks.append("ch_is_number(r\(r))")
        }
        out += "    /* Specialized hoisted TypedArray kernel @pc \(topPc) (arrays=\(spec.arrays.count), step=\(spec.step)) */\n"
        out += "    if (__builtin_expect(\(numChecks.joined(separator: " && ")), 1)) {\n"
        out += "        int _takOk = 1;\n"

        // Validate every TypedArray cell, backing ArrayBuffer, alignment, and immutability
        for (idx, arr) in spec.arrays.enumerated() {
            let eSize = elemSize(for: arr.taKind)
            out += "        uint8_t *_takBase\(idx) = NULL; uint32_t _takLen\(idx) = 0; uintptr_t _takEnd\(idx) = 0;\n"
            out += "        if (__builtin_expect(_takOk, 1)) {\n"
            out += "            uint64_t _av = r\(arr.reg);\n"
            out += "            if (__builtin_expect(ch_is_object(_av), 1)) {\n"
            out += "                uint32_t _off = ch_as_ptr(_av);\n"
            out += "                if (__builtin_expect(_off != 0, 1)) {\n"
            out += "                    ChCellHeader _hdr; memcpy(&_hdr, cage + _off, sizeof(_hdr));\n"
            let propGuard = arr.usedForLength ? " && (_hdr.flags & CH_FLAG_TA_HAS_PROPS) == 0" : ""
            out += "                    if (__builtin_expect(_hdr.kind == CH_CELL_TYPED_ARRAY && _hdr.aux == \(arr.taKind)u\(propGuard), 1)) {\n"
            out += "                        ChTypedArrayCell _ta; memcpy(&_ta, cage + _off, sizeof(_ta));\n"
            out += "                        if (__builtin_expect(_ta.buffer != 0, 1)) {\n"
            out += "                            ChArrayBufferCell _ab; memcpy(&_ab, cage + _ta.buffer, sizeof(_ab));\n"
            let immGuard = arr.isWritten ? " && (_ab.header.aux & CH_AB_AUX_IMMUTABLE) == 0" : ""
            out += "                            if (__builtin_expect(!(_ab.header.flags & CH_FLAG_DETACHED) && _ab.data != NULL\(immGuard), 1)) {\n"
            out += "                                uint8_t *_ptr = _ab.data + _ta.byteOffset;\n"
            if eSize > 1 {
                out += "                                if (__builtin_expect((((uintptr_t)_ptr) & \(eSize - 1)u) == 0u, 1)) {\n"
                out += "                                    _takBase\(idx) = _ptr;\n"
                out += "                                    _takLen\(idx) = ch_typed_array_live_len(cage, _off);\n"
                out += "                                    _takEnd\(idx) = (uintptr_t)_ptr + (size_t)_takLen\(idx) * \(eSize)u;\n"
                out += "                                } else { _takOk = 0; }\n"
            } else {
                out += "                                _takBase\(idx) = _ptr;\n"
                out += "                                _takLen\(idx) = ch_typed_array_live_len(cage, _off);\n"
                out += "                                _takEnd\(idx) = (uintptr_t)_ptr + (size_t)_takLen\(idx);\n"
            }
            out += "                            } else { _takOk = 0; }\n"
            out += "                        } else { _takOk = 0; }\n"
            out += "                    } else { _takOk = 0; }\n"
            out += "                } else { _takOk = 0; }\n"
            out += "            } else { _takOk = 0; }\n"
            out += "        }\n"
        }

        // Check bounds & disjointness
        let limitExpr: String
        if let slot = spec.limitArrSlotIdx {
            limitExpr = "(double)_takLen\(slot)"
        } else if let lc = spec.limitConst {
            limitExpr = "ch_u64_to_f64(UINT64_C(0x\(String(lc.bitPattern, radix: 16))))"
        } else {
            limitExpr = "ch_u64_to_f64(r\(spec.limitReg!))"
        }
        out += "        if (__builtin_expect(_takOk, 1)) {\n"
        out += "            double _di = ch_u64_to_f64(r\(spec.counterReg));\n"
        out += "            double _dn = \(limitExpr);\n"
        out += "            if (__builtin_expect(_di >= 0.0 && _dn >= _di && _dn <= 2147483647.0 && (double)(uint32_t)_di == _di && (double)(uint32_t)_dn == _dn, 1)) {\n"
        out += "                uint32_t _start = (uint32_t)_di, _end = (uint32_t)_dn;\n"
        out += "                int _boundsOk = 1;\n"
        out += "                uint64_t _takIters = 0ULL;\n"
        out += "                if (_start < _end) {\n"
        out += "                    _takIters = ((uint64_t)(_end - 1u - _start) / \(spec.step)ULL) + 1ULL;\n"
        out += "                    if (__builtin_expect(vm->hasFuelLimit && _takIters >= (vm->fuelBudgetLeft > 0 ? (uint64_t)vm->fuelBudgetLeft : 0ULL), 0)) _boundsOk = 0;\n"
        let lastExpr: String
        if spec.step == 1 {
            lastExpr = "(_end - 1u)"
        } else {
            out += "                    uint32_t _last = _start + ((_end - 1u - _start) / \(spec.step)u) * \(spec.step)u;\n"
            lastExpr = "_last"
        }
        // Check min/max bounds for every unique (array, idxExpr)
        for (idx, arr) in spec.arrays.enumerated() {
            var seenExprs: [TAIndexExpr] = []
            for expr in arr.accesses where !seenExprs.contains(expr) {
                seenExprs.append(expr)
                let minE = expr.minIndexCExpr(startExpr: "_start")
                let maxE = expr.maxIndexCExpr(lastExpr: lastExpr)
                out += "                    if (__builtin_expect(\(minE) < 0LL || \(maxE) >= (int64_t)_takLen\(idx), 0)) _boundsOk = 0;\n"
            }
        }
        // Check strict byte-range disjointness between every written array and every other distinct array
        for wIdx in 0..<spec.arrays.count where spec.arrays[wIdx].isWritten {
            for oIdx in 0..<spec.arrays.count where oIdx != wIdx {
                out += "                    if (__builtin_expect((uintptr_t)_takBase\(wIdx) < _takEnd\(oIdx) && (uintptr_t)_takBase\(oIdx) < _takEnd\(wIdx), 0)) _boundsOk = 0;\n"
            }
        }
        out += "                }\n"
        out += "                if (__builtin_expect(_boundsOk, 1)) {\n"
        out += "                    if (_start < _end) {\n"
        out += "                        if (__builtin_expect(vm->hasFuelLimit, 0)) {\n"
        out += "                            vm->fuelSpent += _takIters;\n"
        out += "                            vm->fuelBudgetLeft -= (int64_t)_takIters;\n"
        out += "                        }\n"
        // Declare typed __restrict pointers so Clang auto-vectorizes on ARM64 NEON
        for (idx, arr) in spec.arrays.enumerated() {
            let ct = cElemType(for: arr.taKind)
            let qualifier = arr.isWritten ? "" : "const "
            out += "                        \(qualifier)\(ct) * __restrict _tp\(idx) = (\(qualifier)\(ct) *)_takBase\(idx);\n"
            out += "                        (void)_tp\(idx);\n"
        }
        // Check whether the entire body can run as pure 32-bit integer SIMD (no double / __jcvt inside loop!)
        let canUseExactInt32: Bool = {
            guard !spec.counterReadNumerically,
                  spec.liveOutNumericRegs.isEmpty,
                  spec.bodyLabelPcs.isEmpty,
                  spec.continueLabelPc == nil else { return false }
            for arr in spec.arrays {
                switch Int32(arr.taKind) {
                case Int32(CH_TA_INT32), Int32(CH_TA_UINT32),
                     Int32(CH_TA_INT16), Int32(CH_TA_UINT16),
                     Int32(CH_TA_INT8), Int32(CH_TA_UINT8):
                    break
                default:
                    return false
                }
            }
            for ins in spec.coreBody {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                     UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                     UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_SHL.rawValue),
                     UInt32(CH_OP_SHR.rawValue):
                    break
                default:
                    return false
                }
            }
            // Verify every live-in scalar reg and every GET_ELEM is only consumed by bitwise/shift ops or
            // integer TypedArray SET_ELEM (for which JS ToInt32 / ToUint32 matches `(int32_t)` bit-for-bit).
            return true
        }()

        // Declare unboxed scalar local registers
        let liveInSet = Set(spec.liveInScalarRegs)
        if canUseExactInt32 {
            for r in spec.allBodyRegs where r != spec.counterReg {
                if liveInSet.contains(r) {
                    out += "                        int32_t _k\(r) = ch_f64_to_i32(ch_u64_to_f64(r\(r)));\n"
                } else {
                    out += "                        int32_t _k\(r) = 0; (void)_k\(r);\n"
                }
            }
            out += "                        uint32_t _i = _start;\n"
            let incStmt = spec.step == 1 ? "_i++" : "_i += \(spec.step)u"
            out += "                        for (; _i < _end; \(incStmt)) {\n"
            for ins in spec.coreBody {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue):
                    break
                case UInt32(CH_OP_LOAD_INT.rawValue):
                    out += "                            _k\(ins.a) = (int32_t)\(ins.sbx);\n"
                case UInt32(CH_OP_MOVE.rawValue):
                    if !spec.arrayMovePcs.contains(ins.pc) && ins.a != ins.b { out += "                            _k\(ins.a) = _k\(ins.b);\n" }
                case UInt32(CH_OP_BIT_NOT.rawValue):
                    out += "                            _k\(ins.a) = ~_k\(ins.b);\n"
                case UInt32(CH_OP_BIT_AND.rawValue):
                    out += "                            _k\(ins.a) = _k\(ins.b) & _k\(ins.c);\n"
                case UInt32(CH_OP_BIT_OR.rawValue):
                    out += "                            _k\(ins.a) = _k\(ins.b) | _k\(ins.c);\n"
                case UInt32(CH_OP_BIT_XOR.rawValue):
                    out += "                            _k\(ins.a) = _k\(ins.b) ^ _k\(ins.c);\n"
                case UInt32(CH_OP_SHL.rawValue):
                    out += "                            _k\(ins.a) = (int32_t)((uint32_t)_k\(ins.b) << ((uint32_t)_k\(ins.c) & 31u));\n"
                case UInt32(CH_OP_SHR.rawValue):
                    out += "                            _k\(ins.a) = _k\(ins.b) >> ((uint32_t)_k\(ins.c) & 31u);\n"
                case UInt32(CH_OP_GET_ELEM.rawValue):
                    if let acc = spec.accessAtPc[ins.pc] {
                        out += "                            _k\(ins.a) = (int32_t)_tp\(acc.slotIdx)[\(acc.idxExpr.cExpr())];\n"
                    }
                case UInt32(CH_OP_SET_ELEM.rawValue):
                    if let acc = spec.accessAtPc[ins.pc] {
                        let ct = cElemType(for: spec.arrays[acc.slotIdx].taKind)
                        out += "                            _tp\(acc.slotIdx)[\(acc.idxExpr.cExpr())] = (\(ct))_k\(ins.c);\n"
                    }
                default:
                    break
                }
            }
            out += "                        }\n"
            out += "                        r\(spec.counterReg) = ch_f64_to_u64_nonan((double)_i);\n"
            out += "                    }\n"
        } else {
        for r in spec.allBodyRegs where r != spec.counterReg {
            if liveInSet.contains(r) {
                out += "                        double _d\(r) = ch_u64_to_f64(r\(r));\n"
            } else {
                out += "                        double _d\(r) = 0.0; (void)_d\(r);\n"
            }
        }
        out += "                        uint32_t _i = _start;\n"
        let incStmt = spec.step == 1 ? "_i++" : "_i += \(spec.step)u"
        out += "                        for (; _i < _end; \(incStmt)) {\n"
        if spec.counterReadNumerically {
            out += "                            double _d\(spec.counterReg) = (double)_i; (void)_d\(spec.counterReg);\n"
        }
        for ins in spec.coreBody {
            if spec.bodyLabelPcs.contains(ins.pc) {
                out += "                        L_tak_\(topPc)_\(ins.pc):\n"
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                let bits = fnConsts[ins.bx].bitPattern
                out += "                            _d\(ins.a) = ch_u64_to_f64(UINT64_C(0x\(String(bits, radix: 16))));\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "                            _d\(ins.a) = (double)\(ins.sbx);\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if !spec.arrayMovePcs.contains(ins.pc) && ins.a != ins.b {
                    out += "                            _d\(ins.a) = _d\(ins.b);\n"
                }
            case UInt32(CH_OP_ADD.rawValue):
                out += "                            _d\(ins.a) = _d\(ins.b) + _d\(ins.c);\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "                            _d\(ins.a) = _d\(ins.b) - _d\(ins.c);\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "                            _d\(ins.a) = _d\(ins.b) * _d\(ins.c);\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "                            _d\(ins.a) = _d\(ins.b) / _d\(ins.c);\n"
            case UInt32(CH_OP_MOD.rawValue):
                out += "                            _d\(ins.a) = fmod(_d\(ins.b), _d\(ins.c));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "                            _d\(ins.a) = -_d\(ins.b);\n"
            case UInt32(CH_OP_NOT.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) == 0.0 || isnan(_d\(ins.b))) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_BIT_NOT.rawValue):
                out += "                            _d\(ins.a) = (double)(~ch_f64_to_i32(_d\(ins.b)));\n"
            case UInt32(CH_OP_BIT_AND.rawValue):
                out += "                            _d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) & ch_f64_to_i32(_d\(ins.c)));\n"
            case UInt32(CH_OP_BIT_OR.rawValue):
                out += "                            _d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) | ch_f64_to_i32(_d\(ins.c)));\n"
            case UInt32(CH_OP_BIT_XOR.rawValue):
                out += "                            _d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) ^ ch_f64_to_i32(_d\(ins.c)));\n"
            case UInt32(CH_OP_SHL.rawValue):
                out += "                            _d\(ins.a) = (double)(int32_t)((uint32_t)ch_f64_to_i32(_d\(ins.b)) << (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_SHR.rawValue):
                out += "                            _d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_USHR.rawValue):
                out += "                            _d\(ins.a) = (double)(ch_f64_to_u32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "                            _d\(ins.a) += 1.0;\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "                            _d\(ins.a) -= 1.0;\n"
            case UInt32(CH_OP_LT.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) < _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) <= _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) > _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) >= _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) == _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                out += "                            _d\(ins.a) = (_d\(ins.b) != _d\(ins.c)) ? 1.0 : 0.0;\n"
            case UInt32(CH_OP_JMP.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if targetPc == spec.continueLabelPc {
                    out += "                            continue;\n"
                } else {
                    out += "                            goto L_tak_\(topPc)_\(targetPc);\n"
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if targetPc == spec.continueLabelPc {
                    out += "                            if (_d\(ins.a) == 0.0 || isnan(_d\(ins.a))) continue;\n"
                } else {
                    out += "                            if (_d\(ins.a) == 0.0 || isnan(_d\(ins.a))) goto L_tak_\(topPc)_\(targetPc);\n"
                }
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                let targetPc = ins.pc + ins.len + ins.sbx
                if targetPc == spec.continueLabelPc {
                    out += "                            if (_d\(ins.a) != 0.0 && !isnan(_d\(ins.a))) continue;\n"
                } else {
                    out += "                            if (_d\(ins.a) != 0.0 && !isnan(_d\(ins.a))) goto L_tak_\(topPc)_\(targetPc);\n"
                }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                if let acc = spec.accessAtPc[ins.pc] {
                    let kind = spec.arrays[acc.slotIdx].taKind
                    out += "                            _d\(ins.a) = \(cReadExpr(ptrVar: "_tp\(acc.slotIdx)", idxExpr: acc.idxExpr.cExpr(), taKind: kind));\n"
                }
            case UInt32(CH_OP_SET_ELEM.rawValue):
                if let acc = spec.accessAtPc[ins.pc] {
                    let kind = spec.arrays[acc.slotIdx].taKind
                    out += "                            \(cWriteStmt(ptrVar: "_tp\(acc.slotIdx)", idxExpr: acc.idxExpr.cExpr(), valExpr: "_d\(ins.c)", taKind: kind))\n"
                }
            default:
                break
            }
        }
        out += "                        }\n"
        out += "                        r\(spec.counterReg) = ch_f64_to_u64_nonan((double)_i);\n"
        for r in spec.liveOutNumericRegs {
            out += "                        r\(r) = ch_f64_to_u64(_d\(r));\n"
        }
        out += "                    }\n"
        }
        if let hdrLenReg = spec.headerLenDstReg, let slot = spec.limitArrSlotIdx {
            out += "                    r\(hdrLenReg) = ch_f64_to_u64_nonan((double)_takLen\(slot));\n"
        }
        out += "                    r\(spec.condReg) = CH_ETAG_FALSE;\n"
        out += "                    goto L_pc_\(spec.afterPc);\n"
        out += "                }\n"
        out += "            }\n"
        out += "        }\n"
        out += "    }\n"
    }
}
