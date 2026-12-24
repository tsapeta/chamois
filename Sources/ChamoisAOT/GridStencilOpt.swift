import CChamoisABI
import ChamoisCore
import Foundation

/// Loop-invariant scalar limit/pitch source for a tiled 2D numeric stencil.
// @ref LLP 0004#alloc-and-array-loop-bailouts -- Prove complete 2D tile bounds before strip-mining rows
enum GridStencilSource: Hashable {
    case reg(Int)
    case upval(Int)
    case upvalCell(Int)
    case localCell(Int)
    case globalIC(UInt32)
}

struct GridStencilSpec {
    let loopTopPc: Int
    let endPc: Int
    let exitPc: Int
    let rowReg: Int
    let height: GridStencilSource
    let width: GridStencilSource
    let pitch: GridStencilSource
    let outputArrayReg: Int
    let arrayRegs: [Int]
    let scalarRegs: [Int]
    let factorReg: Int?
    let bodyCode: String
    let resultPc: Int
}

/// Strip-mines rows of in-place 2D numeric stencils (such as Gauss-Seidel relaxation) and
/// interchanges the row-tile and column loops.
///
/// For any 2D update reading left `(0, -1)` and upper `(-1, 0)` neighbors (already updated) and
/// right `(0, +1)` and lower `(+1, 0)` neighbors (not yet updated) plus disjoint input grids at
/// `(0, 0)`, traversing columns across an 8-row or 4-row strip preserves exact IEEE-754 evaluation
/// order with zero reassociation while eliminating bounds checks and keeping `_left[k]` and `_up`
/// live in floating-point registers.
enum GridStencilOpt {
    private struct LoopHeader {
        let indexReg: Int
        let limit: GridStencilSource
        let bodyStartIdx: Int
        let exitIdx: Int
        let headerInstEndIdx: Int
    }

    private enum SymVal: Equatable {
        case unknown
        case row(Int)
        case pitch(GridStencilSource)
        case cursor(Int, Int)
        case one
        case column
        case nextColumn
        case left
        case scalar(Int)
        case number(Int)
    }

    static func detectLoops(
        insts: [DecodedInst],
        nregs: Int,
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int],
        labelPcs: inout Set<Int>
    ) -> [Int: GridStencilSpec] {
        guard !insts.isEmpty, nregs <= 256 else { return [:] }
        var result: [Int: GridStencilSpec] = [:]
        var visitedTops: Set<Int> = []

        for (idx, ins) in insts.enumerated() {
            guard ins.op == UInt32(CH_OP_JMP.rawValue), ins.sbx < 0 else { continue }
            let targetPc = ins.pc + ins.len + ins.sbx
            guard let topIdx = pcToInstIdx[targetPc], topIdx < idx else { continue }
            guard visitedTops.insert(topIdx).inserted else { continue }
            if let spec = detect(
                insts: insts,
                topIdx: topIdx,
                nregs: nregs,
                catchPcs: catchPcs,
                liveness: liveness,
                pcToInstIdx: pcToInstIdx
            ) {
                result[spec.loopTopPc] = spec
                labelPcs.insert(spec.exitPc)
            }
        }
        return result
    }

    private static func matchHeader(
        insts: [DecodedInst],
        topIdx: Int,
        pcToInstIdx: [Int: Int]
    ) -> LoopHeader? {
        guard topIdx + 2 < insts.count else { return nil }
        let topPc = insts[topIdx].pc

        // Optional limit load before `LE cmp, idx, lim; JMP_FALSE cmp -> exit`.
        var cursor = topIdx
        var loadedLimReg: Int? = nil
        var loadedLimSrc: GridStencilSource? = nil

        let first = insts[cursor]
        if first.op == UInt32(CH_OP_GET_UPVAL.rawValue),
           cursor + 1 < insts.count,
           insts[cursor + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue),
           insts[cursor + 1].b == first.a {
            loadedLimReg = insts[cursor + 1].a
            loadedLimSrc = .upvalCell(first.b)
            cursor += 2
        } else if first.op == UInt32(CH_OP_GET_UPVAL.rawValue) {
            loadedLimReg = first.a
            loadedLimSrc = .upval(first.b)
            cursor += 1
        } else if first.op == UInt32(CH_OP_LOAD_CELL.rawValue) {
            loadedLimReg = first.a
            loadedLimSrc = .localCell(first.b)
            cursor += 1
        } else if first.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
            loadedLimReg = first.a
            loadedLimSrc = .globalIC(first.extIC)
            cursor += 1
        }

        guard cursor + 1 < insts.count else { return nil }
        let le = insts[cursor]
        let jf = insts[cursor + 1]
        guard le.op == UInt32(CH_OP_LE.rawValue),
              jf.op == UInt32(CH_OP_JMP_FALSE.rawValue),
              jf.a == le.a,
              le.a != le.b else { return nil }

        let exitPc = jf.pc + jf.len + jf.sbx
        guard let exitIdx = pcToInstIdx[exitPc], exitIdx > cursor + 2 else { return nil }
        let backJmp = insts[exitIdx - 1]
        guard backJmp.op == UInt32(CH_OP_JMP.rawValue),
              backJmp.pc + backJmp.len + backJmp.sbx == topPc else { return nil }

        let limit: GridStencilSource
        if let lr = loadedLimReg, let ls = loadedLimSrc {
            guard lr == le.c, lr != le.b else { return nil }
            limit = ls
        } else {
            limit = .reg(le.c)
        }

        return LoopHeader(
            indexReg: le.b,
            limit: limit,
            bodyStartIdx: cursor + 2,
            exitIdx: exitIdx,
            headerInstEndIdx: cursor + 2
        )
    }

    private static func writtenRegsIn(_ insts: [DecodedInst], range: Range<Int>) -> Set<Int> {
        var out: Set<Int> = []
        for i in range {
            let ins = insts[i]
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_SET_ELEM.rawValue):
                break
            default:
                out.insert(ins.a)
            }
        }
        return out
    }

    private static func readRegsOf(_ ins: DecodedInst) -> [Int] {
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue):
            return []
        case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
             UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
            return [ins.a]
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
             UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
            return [ins.b]
        case UInt32(CH_OP_GET_ELEM.rawValue),
             UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
             UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_LT.rawValue):
            return [ins.b, ins.c]
        case UInt32(CH_OP_SET_ELEM.rawValue):
            return [ins.a, ins.b, ins.c]
        default:
            return []
        }
    }

    private static func defRegOf(_ ins: DecodedInst) -> Int? {
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
             UInt32(CH_OP_SET_ELEM.rawValue):
            return nil
        default:
            return ins.a
        }
    }

    private static func detect(
        insts: [DecodedInst],
        topIdx: Int,
        nregs: Int,
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int]
    ) -> GridStencilSpec? {
        guard let rows = matchHeader(insts: insts, topIdx: topIdx, pcToInstIdx: pcToInstIdx) else {
            return nil
        }
        guard rows.exitIdx - topIdx <= 120 else { return nil }
        let topPc = insts[topIdx].pc
        let endPc = insts[rows.exitIdx - 1].pc + insts[rows.exitIdx - 1].len
        if catchPcs.contains(where: { $0 >= topPc && $0 <= endPc }) { return nil }

        // Require single-entry outer loop.
        for (i, ins) in insts.enumerated() {
            if i >= topIdx && i < rows.exitIdx { continue }
            if ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
               ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                let t = ins.pc + ins.len + ins.sbx
                if t > topPc && t < endPc { return nil }
            }
        }

        // Locate inner column loop (`LE` inside outer body).
        var innerLeIdx: Int? = nil
        for i in rows.bodyStartIdx..<rows.exitIdx {
            if insts[i].op == UInt32(CH_OP_LE.rawValue) {
                innerLeIdx = i
                break
            }
        }
        guard let leIdx = innerLeIdx else { return nil }
        var innerTopIdx = leIdx
        if innerTopIdx >= rows.bodyStartIdx + 2,
           insts[innerTopIdx - 2].op == UInt32(CH_OP_GET_UPVAL.rawValue),
           insts[innerTopIdx - 1].op == UInt32(CH_OP_LOAD_CELL.rawValue),
           insts[innerTopIdx - 1].b == insts[innerTopIdx - 2].a {
            innerTopIdx -= 2
        } else if innerTopIdx >= rows.bodyStartIdx + 1,
                  (insts[innerTopIdx - 1].op == UInt32(CH_OP_GET_UPVAL.rawValue) ||
                   insts[innerTopIdx - 1].op == UInt32(CH_OP_LOAD_CELL.rawValue) ||
                   insts[innerTopIdx - 1].op == UInt32(CH_OP_GET_GLOBAL.rawValue)) {
            innerTopIdx -= 1
        }
        guard let cols = matchHeader(insts: insts, topIdx: innerTopIdx, pcToInstIdx: pcToInstIdx) else {
            return nil
        }

        // Outer row increment must immediately follow the inner loop exit and jump back to `topPc`.
        let rowReg = rows.indexReg
        let rowIncOk: Bool
        if cols.exitIdx + 2 == rows.exitIdx,
           insts[cols.exitIdx].op == UInt32(CH_OP_INC_REG.rawValue),
           insts[cols.exitIdx].a == rowReg {
            rowIncOk = true
        } else if cols.exitIdx + 3 == rows.exitIdx,
                  insts[cols.exitIdx].op == UInt32(CH_OP_LOAD_INT.rawValue), insts[cols.exitIdx].sbx == 1,
                  insts[cols.exitIdx + 1].op == UInt32(CH_OP_ADD.rawValue),
                  insts[cols.exitIdx + 1].a == rowReg,
                  insts[cols.exitIdx + 1].b == rowReg,
                  insts[cols.exitIdx + 1].c == insts[cols.exitIdx].a {
            rowIncOk = true
        } else {
            rowIncOk = false
        }
        guard rowIncOk else { return nil }
        guard !writtenRegsIn(insts, range: topIdx..<cols.exitIdx).contains(rowReg) else { return nil }

        // No register modified in the nest except `rowReg` may be live at `topIdx` or `rows.exitIdx`.
        let changed = writtenRegsIn(insts, range: topIdx..<rows.exitIdx)
        for r in changed where r != rowReg {
            if liveness.liveIn[topIdx].contains(r) || liveness.liveIn[rows.exitIdx].contains(r) {
                return nil
            }
        }
        func isInvariant(_ r: Int) -> Bool { !changed.contains(r) }
        func isStable(_ src: GridStencilSource) -> Bool {
            switch src {
            case .reg(let r), .localCell(let r): return isInvariant(r)
            case .upval, .upvalCell, .globalIC: return true
            }
        }
        guard isStable(rows.limit), isStable(cols.limit) else { return nil }

        // Symbolically interpret the row prologue `[rows.bodyStartIdx ..< innerTopIdx)`.
        var values = Array(repeating: SymVal.unknown, count: nregs)
        values[rowReg] = .row(0)
        var pitch: GridStencilSource? = nil
        var outputArray: Int? = nil

        var pi = rows.bodyStartIdx
        while pi < innerTopIdx {
            let ins = insts[pi]
            // Fused `GET_UPVAL cell; LOAD_CELL dst, cell` -> pitch source.
            if ins.op == UInt32(CH_OP_GET_UPVAL.rawValue),
               pi + 1 < innerTopIdx,
               insts[pi + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue),
               insts[pi + 1].b == ins.a {
                values[ins.a] = .unknown
                values[insts[pi + 1].a] = .pitch(.upvalCell(ins.b))
                pi += 2
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_LOAD_IMM.rawValue) where ins.b == 0 || ins.b == 4:
                values[ins.a] = .unknown
            case UInt32(CH_OP_LOAD_INT.rawValue):
                if ins.sbx == 1 { values[ins.a] = .one }
                else { return nil }
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                values[ins.a] = .pitch(.upval(ins.b))
            case UInt32(CH_OP_LOAD_CELL.rawValue) where isInvariant(ins.b):
                values[ins.a] = .pitch(.localCell(ins.b))
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                values[ins.a] = .pitch(.globalIC(ins.extIC))
            case UInt32(CH_OP_MOVE.rawValue):
                values[ins.a] = values[ins.b]
            case UInt32(CH_OP_INC_REG.rawValue):
                switch values[ins.a] {
                case .row(let dr): values[ins.a] = .row(dr + 1)
                case .cursor(let dr, let dc): values[ins.a] = .cursor(dr, dc + 1)
                default: return nil
                }
            case UInt32(CH_OP_DEC_REG.rawValue):
                switch values[ins.a] {
                case .row(let dr): values[ins.a] = .row(dr - 1)
                case .cursor(let dr, let dc): values[ins.a] = .cursor(dr, dc - 1)
                default: return nil
                }
            case UInt32(CH_OP_ADD.rawValue):
                if case .row(let dr) = values[ins.b], values[ins.c] == .one {
                    values[ins.a] = .row(dr + 1)
                } else if case .cursor(let dr, let dc) = values[ins.b], values[ins.c] == .one {
                    values[ins.a] = .cursor(dr, dc + 1)
                } else {
                    return nil
                }
            case UInt32(CH_OP_SUB.rawValue):
                if case .row(let dr) = values[ins.b], values[ins.c] == .one {
                    values[ins.a] = .row(dr - 1)
                } else {
                    return nil
                }
            case UInt32(CH_OP_MUL.rawValue):
                let dr: Int
                let pSrc: GridStencilSource
                if case .row(let d) = values[ins.b], (-1...1).contains(d) {
                    dr = d
                    if case .pitch(let s) = values[ins.c] { pSrc = s }
                    else if values[ins.c] == .unknown && isInvariant(ins.c) { pSrc = .reg(ins.c) }
                    else { return nil }
                } else if case .row(let d) = values[ins.c], (-1...1).contains(d) {
                    dr = d
                    if case .pitch(let s) = values[ins.b] { pSrc = s }
                    else if values[ins.b] == .unknown && isInvariant(ins.b) { pSrc = .reg(ins.b) }
                    else { return nil }
                } else {
                    return nil
                }
                if let prev = pitch, prev != pSrc { return nil }
                pitch = pSrc
                values[ins.a] = .cursor(dr, 0)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard values[ins.c] == .cursor(0, 0), isInvariant(ins.b), outputArray == nil else {
                    return nil
                }
                outputArray = ins.b
                values[ins.a] = .left
            default:
                return nil
            }
            pi += 1
        }

        guard let output = outputArray, let pitchSrc = pitch else { return nil }
        guard values[cols.indexReg] == .one else { return nil }
        values[cols.indexReg] = .column
        for r in writtenRegsIn(insts, range: innerTopIdx..<cols.bodyStartIdx) {
            values[r] = .unknown
        }

        // Symbolically interpret the inner column body `[cols.bodyStartIdx ..< cols.exitIdx - 1)`.
        // Emit exact IEEE-754 operations in bytecode order with zero reassociation.
        let initialValues = values
        var inputs: Set<Int> = []
        var defs: Set<Int> = []
        var arraySet: Set<Int> = [output]
        var scalarSet: Set<Int> = []
        var factorReg: Int? = nil
        var resultPc: Int? = nil
        var bodyCode = ""

        for ci in cols.bodyStartIdx..<(cols.exitIdx - 1) {
            let ins = insts[ci]
            for r in readRegsOf(ins) where !defs.contains(r) {
                inputs.insert(r)
            }
            if let d = defRegOf(ins) {
                defs.insert(d)
            }
            let pc = ins.pc
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                if values[ins.b] == .unknown && isInvariant(ins.b) {
                    values[ins.a] = .scalar(ins.b)
                } else {
                    values[ins.a] = values[ins.b]
                }
            case UInt32(CH_OP_LOAD_INT.rawValue) where ins.sbx == 1:
                values[ins.a] = .one
            case UInt32(CH_OP_INC_REG.rawValue):
                switch values[ins.a] {
                case .cursor(let dr, let dc): values[ins.a] = .cursor(dr, dc + 1)
                case .column: values[ins.a] = .nextColumn
                default: return nil
                }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard isInvariant(ins.b), resultPc == nil else { return nil }
                arraySet.insert(ins.b)
                if ins.b == output && values[ins.c] == .cursor(-1, 1) {
                    bodyCode += "                        double _t\(pc) = _up;\n"
                } else if (ins.b == output && (values[ins.c] == .cursor(0, 2) || values[ins.c] == .cursor(1, 1)))
                       || (ins.b != output && values[ins.c] == .cursor(0, 1)) {
                    let shift: String
                    if values[ins.c] == .cursor(0, 2) { shift = " + 1u" }
                    else if values[ins.c] == .cursor(1, 1) { shift = " + (size_t)_pitch" }
                    else { shift = "" }
                    bodyCode += "                        double _t\(pc); memcpy(&_t\(pc), _base\(ins.b) + 8u * (_at\(shift)), 8u);\n"
                } else {
                    return nil
                }
                values[ins.a] = .number(pc)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue):
                // Also accept `ADD col, col, one` or `ADD cur, cur, one` as induction increment.
                if ins.op == UInt32(CH_OP_ADD.rawValue) && values[ins.c] == .one {
                    if case .cursor(let dr, let dc) = values[ins.b] {
                        values[ins.a] = .cursor(dr, dc + 1)
                        continue
                    } else if values[ins.b] == .column {
                        values[ins.a] = .nextColumn
                        continue
                    }
                }
                func operandExpr(_ r: Int) -> (expr: String, scalarSource: Int?)? {
                    switch values[r] {
                    case .number(let id): return ("_t\(id)", nil)
                    case .left: return ("_left[_k]", nil)
                    case .scalar(let sr):
                        scalarSet.insert(sr)
                        return ("_s\(sr)", sr)
                    case .unknown where isInvariant(r):
                        scalarSet.insert(r)
                        return ("_s\(r)", r)
                    default:
                        return nil
                    }
                }
                guard let lhs = operandExpr(ins.b), let rhs = operandExpr(ins.c) else { return nil }
                if ins.op == UInt32(CH_OP_MUL.rawValue), factorReg == nil {
                    if let sr = lhs.scalarSource { factorReg = sr }
                    else if let sr = rhs.scalarSource { factorReg = sr }
                }
                let opSym: String
                switch ins.op {
                case UInt32(CH_OP_ADD.rawValue): opSym = "+"
                case UInt32(CH_OP_SUB.rawValue): opSym = "-"
                case UInt32(CH_OP_MUL.rawValue): opSym = "*"
                default: opSym = "/"
                }
                bodyCode += "                        double _t\(pc) = \(lhs.expr) \(opSym) \(rhs.expr);\n"
                values[ins.a] = .number(pc)
            case UInt32(CH_OP_SET_ELEM.rawValue):
                guard ins.a == output, values[ins.b] == .cursor(0, 1), resultPc == nil,
                      case .number(let id) = values[ins.c] else { return nil }
                resultPc = id
            default:
                return nil
            }
        }

        guard let finalResPc = resultPc else { return nil }

        // Verify the column induction hypothesis on every non-invariant input read before def.
        var hasLeftCarry = false
        for r in inputs where !isInvariant(r) {
            let after = values[r]
            switch initialValues[r] {
            case .cursor(let dr, let dc):
                guard after == .cursor(dr, dc + 1) else { return nil }
            case .left:
                guard after == .number(finalResPc) else { return nil }
                hasLeftCarry = true
            case .column where r == cols.indexReg:
                guard after == .nextColumn else { return nil }
            default:
                return nil
            }
        }
        guard hasLeftCarry, inputs.contains(cols.indexReg), arraySet.isDisjoint(with: scalarSet) else {
            return nil
        }

        return GridStencilSpec(
            loopTopPc: topPc,
            endPc: endPc,
            exitPc: insts[rows.exitIdx].pc,
            rowReg: rowReg,
            height: rows.limit,
            width: cols.limit,
            pitch: pitchSrc,
            outputArrayReg: output,
            arrayRegs: arraySet.sorted(),
            scalarRegs: scalarSet.sorted(),
            factorReg: factorReg,
            bodyCode: bodyCode,
            resultPc: finalResPc
        )
    }

    // MARK: - C11 Code Generation

    private static func sourceNeedsClosure(_ src: GridStencilSource) -> Bool {
        switch src {
        case .upval, .upvalCell: return true
        default: return false
        }
    }

    private static func emitDimension(_ name: String, source: GridStencilSource, into out: inout String) {
        out += "        uint32_t _\(name); {\n"
        switch source {
        case .reg(let r):
            out += "            uint64_t _dv = r\(r);\n"
        case .upval(let uv):
            out += "            uint32_t _sv; memcpy(&_sv, cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(uv)u * 4u, 4u);\n"
            out += "            uint64_t _dv = ch_aot_unpack_sv(cage, _sv);\n"
        case .upvalCell(let uv):
            out += "            uint32_t _c0; memcpy(&_c0, cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(uv)u * 4u, 4u);\n"
            out += "            if (__builtin_expect((_c0 & CH_STAG_MASK) != CH_STAG_CELL, 0)) break;\n"
            out += "            uint32_t _sv; memcpy(&_sv, cage + (_c0 & ~CH_STAG_MASK) + offsetof(ChUpvalCell, slot), 4u);\n"
            out += "            if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) break;\n"
            out += "            uint64_t _dv = ch_aot_unpack_sv(cage, _sv);\n"
        case .localCell(let cr):
            out += "            if (__builtin_expect(!ch_is_cell(r\(cr)), 0)) break;\n"
            out += "            uint32_t _sv; memcpy(&_sv, cage + ch_as_ptr(r\(cr)) + offsetof(ChUpvalCell, slot), 4u);\n"
            out += "            if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) break;\n"
            out += "            uint64_t _dv = ch_aot_unpack_sv(cage, _sv);\n"
        case .globalIC(let ic):
            out += "            uint64_t _dv = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(!ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(ic)], &_dv), 0)) break;\n"
        }
        out += "            if (__builtin_expect(!ch_is_number(_dv), 0)) break;\n"
        out += "            double _dd = ch_u64_to_f64(_dv);\n"
        out += "            if (__builtin_expect(!(_dd >= 1.0 && _dd <= 2147483647.0 && trunc(_dd) == _dd), 0)) break;\n"
        out += "            _\(name) = (uint32_t)_dd;\n"
        out += "        }\n"
    }

    private static func emitTiles(_ spec: GridStencilSpec, rows: Int, indent: String, into out: inout String) {
        let x = spec.outputArrayReg
        out += "\(indent)while (_rows >= \(rows)u) {\n"
        out += "\(indent)    double _left[\(rows)];\n"
        out += "\(indent)    for (size_t _k = 0; _k < \(rows); ++_k) memcpy(&_left[_k], _base\(x) + 8u * ((size_t)(_row + _k) * (size_t)_pitch), 8u);\n"
        out += "\(indent)    for (uint32_t _col = 1u; _col <= _width; ++_col) {\n"
        out += "\(indent)        double _up; memcpy(&_up, _base\(x) + 8u * ((size_t)(_row - 1u) * (size_t)_pitch + (size_t)_col), 8u);\n"
        out += "\(indent)        #pragma clang loop unroll(full)\n"
        out += "\(indent)        for (size_t _k = 0; _k < \(rows); ++_k) {\n"
        out += "\(indent)            size_t _at = (size_t)(_row + _k) * (size_t)_pitch + (size_t)_col;\n"
        out += spec.bodyCode
        out += "\(indent)            _up = _left[_k] = _t\(spec.resultPc);\n"
        out += "\(indent)            memcpy(_base\(x) + 8u * _at, &_up, 8u);\n"
        out += "\(indent)        }\n"
        out += "\(indent)    }\n"
        out += "\(indent)    _rows -= \(rows)u; _row += \(rows)u;\n"
        out += "\(indent)}\n"
    }

    static func emitFastStencil(_ spec: GridStencilSpec, into out: inout String) {
        let needsClosure = sourceNeedsClosure(spec.height) || sourceNeedsClosure(spec.width) || sourceNeedsClosure(spec.pitch)
        let x = spec.outputArrayReg
        out += "    /* Tiled 2D Numeric Stencil (pc=\(spec.loopTopPc), arrays=\(spec.arrayRegs.count)) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && !vm->debugFlags"
        if needsClosure { out += " && _curClOff != 0" }
        out += ", 1)) do {\n"

        emitDimension("row", source: .reg(spec.rowReg), into: &out)
        emitDimension("height", source: spec.height, into: &out)
        emitDimension("width", source: spec.width, into: &out)
        emitDimension("pitch", source: spec.pitch, into: &out)
        out += "        if (__builtin_expect(_pitch < _width + 2u || _row > _height, 0)) break;\n"
        out += "        uint32_t _rows = _height - _row + 1u;\n"
        out += "        _rows -= _rows % 4u;\n"
        out += "        if (_rows == 0u) break;\n"

        for r in spec.scalarRegs {
            out += "        if (__builtin_expect(!ch_is_number(r\(r)), 0)) break;\n"
            out += "        double _s\(r) = ch_u64_to_f64(r\(r));\n"
        }

        for r in spec.arrayRegs {
            let isOut = (r == x)
            let flagMask = isOut ? "(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN)" : "CH_FLAG_ARRAY_HAS_PROPS"
            out += "        if (__builtin_expect(!ch_is_object(r\(r)), 0)) break;\n"
            out += "        uint32_t _aOff\(r) = ch_as_ptr(r\(r));\n"
            out += "        if (__builtin_expect(_aOff\(r) == 0, 0)) break;\n"
            out += "        ChArrayCell _ac\(r); memcpy(&_ac\(r), cage + _aOff\(r), sizeof(_ac\(r)));\n"
            out += "        if (__builtin_expect(_ac\(r).header.kind != CH_CELL_ARRAY || _ac\(r).header.aux != CH_ELEM_PACKED_DOUBLE || (_ac\(r).header.flags & \(flagMask)) != 0 || _ac\(r).storage == 0, 0)) break;\n"
            out += "        uint32_t _len\(r); memcpy(&_len\(r), cage + _ac\(r).storage + offsetof(ChDoubleArrayCell, len), 4u);\n"
            out += "        if (_len\(r) > _ac\(r).header.extra) _len\(r) = _ac\(r).header.extra;\n"
            out += "        if (__builtin_expect(((uint64_t)_row + (uint64_t)_rows) * (uint64_t)_pitch + (uint64_t)_width >= (uint64_t)_len\(r), 0)) break;\n"
        }
        for r in spec.arrayRegs where r != x {
            out += "        if (__builtin_expect(_ac\(r).storage == _ac\(x).storage, 0)) break;\n"
        }
        for r in spec.arrayRegs {
            let qual = (r == x) ? "uint8_t * __restrict" : "const uint8_t *"
            out += "        \(qual) _base\(r) = cage + _ac\(r).storage + sizeof(ChDoubleArrayCell);\n"
        }

        if let fReg = spec.factorReg {
            out += "        if (_s\(fReg) == 1.0) {\n"
            out += "            const double _s\(fReg) = 1.0;\n"
            emitTiles(spec, rows: 8, indent: "            ", into: &out)
            out += "        } else {\n"
            emitTiles(spec, rows: 8, indent: "            ", into: &out)
            out += "        }\n"
        } else {
            emitTiles(spec, rows: 8, indent: "        ", into: &out)
        }
        emitTiles(spec, rows: 4, indent: "        ", into: &out)
        out += "        r\(spec.rowReg) = ch_f64_to_u64_nonan((double)_row);\n"
        out += "        if (_row > _height) goto L_pc_\(spec.exitPc);\n"
        out += "    } while (0);\n"
    }
}
