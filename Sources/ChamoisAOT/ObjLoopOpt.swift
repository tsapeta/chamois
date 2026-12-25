import CChamoisABI
import ChamoisCore
import Foundation

/// Source of a loop-invariant array or scalar hoisted into the preheader of a versioned object-array loop.
enum ObjLoopSource: Hashable {
    case reg(Int)
    case upval(Int)
    case upvalCell(Int)
    case localCell(Int)
    case globalIC(UInt32)
}

struct ObjLoopMathCall: Hashable {
    let globalIC: UInt32
    let methodAtom: UInt32
    let methodIC: UInt32
    let kind: String
    let cFn: String
}

struct ObjLoopGroup {
    var propICs: [UInt32] = []
    var isWritten: Bool = false
    /// Non-nil when this object group originates from a loop-invariant register/source rather than `GET_ELEM`.
    var invariantSource: ObjLoopSource? = nil
}

enum ObjLoopValKind: Equatable {
    case top
    case num
    case bool
    case array(Int)
    case obj(Int)
    case mathGlobal(UInt32)
    case imm(Int) // 0=undef, 1=null, 2=false, 3=true, 4=empty
    case bottom

    static func meet(_ a: ObjLoopValKind, _ b: ObjLoopValKind) -> ObjLoopValKind {
        if a == .top { return b }
        if b == .top { return a }
        if a == b { return a }
        return .bottom
    }
}

struct ObjLoopSpec {
    let loopTopPc: Int
    let loopTopIdx: Int
    let body: [DecodedInst]
    let arrays: [ObjLoopSource]
    let hoistedScalars: [ObjLoopSource]
    let groups: [ObjLoopGroup]
    let mathCalls: [ObjLoopMathCall]
    /// Maps instruction PC to `(dstReg, arraySlotIdx)`.
    let hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)]
    /// Maps instruction PC to `(dstReg, scalarIdx)`.
    let hoistedScalarAtPc: [Int: (dstReg: Int, scalarIdx: Int)]
    /// Maps instruction PC to `(dstReg, groupIdx)` for hoisted invariant objects.
    let hoistedObjAtPc: [Int: (dstReg: Int, groupIdx: Int)]
    /// Maps `CALL_METHOD` PC to index in `mathCalls`.
    let mathCallAtPc: [Int: Int]
    /// Maps `GET_ELEM` PC to `(arraySlotIdx, groupIdx)`.
    let getElemInfoAtPc: [Int: (arraySlot: Int, groupIdx: Int)]
    /// Maps `GET_LENGTH` PC to `arraySlotIdx`.
    let getLengthArrayAtPc: [Int: Int]
    /// Maps `GET_PROP` / `SET_PROP` PC to `(groupIdx, icIdx)`.
    let propInfoAtPc: [Int: (groupIdx: Int, icIdx: UInt32)]
    /// Instruction PCs skipped inside the fast loop (second half of fused `GET_UPVAL; LOAD_CELL`,
    /// or `GET_GLOBAL Math` consumed only by hoisted `CALL_METHOD Math.*`).
    let skippedPcs: Set<Int>
    /// Type-state immediately BEFORE each instruction index in `body`.
    let stateBefore: [[Int: ObjLoopValKind]]
    /// Registers live-in at `loopTop` that must be initialized in the preheader.
    let liveInInit: [(reg: Int, kind: ObjLoopValKind)]
    /// Registers that ever hold a numeric / boolean / object value inside the loop.
    let allNumRegs: [Int]
    let allBoolRegs: [Int]
    let allObjRegs: [Int]
    /// All registers written anywhere inside the loop (excluding skipped scratch regs).
    let writtenRegs: Set<Int>
    /// Internal jump target PCs within `body`.
    let internalLabelPcs: Set<Int>
    /// Live-in registers at each body index (for exact mid-loop bailouts).
    let liveInAtBodyIdx: [AOTEmitter.RegSet]
    /// Live-in registers at each exit PC outside the loop.
    let liveInAtExitPc: [Int: AOTEmitter.RegSet]
    /// Fallthrough exit PC if the last instruction in `body` is a conditional jump.
    let fallthroughExitPc: Int?
}

/// General-purpose monomorphic object-array numeric loop versioning pass for `ChamoisAOT`.
///
/// Matches single-entry natural loops (including 2-level nested loops such as N-body pairwise
/// physics or particle integrators) that iterate over `PACKED_SV` arrays of monomorphic objects,
/// reading/writing own-inline numeric properties and calling pure 1-arg `Math.*` unary functions.
///
/// Emits a runtime-guarded unboxed C `double` fast loop before the general loop:
///   - Preheader verifies `PACKED_SV` arrays, hoisted `Math.*` methods, and monomorphic
///     `CH_PIC_OWN_INLINE` shapes/slots once before the loop begins.
///   - Loop body operates purely in C `double` registers, checks each loaded element's shape once,
///     and writes updated numeric properties in-place into `CH_FLAG_BOXED_OWNED` cells (or SMIs)
///     via `ch_objloop_store_f64` with zero allocations and zero write barriers.
///   - Any preheader guard failure falls cleanly to the general loop with zero side effects;
///     any mid-loop guard failure (OOB, shape change, non-number slot, unboxed double store)
///     boxes all live modified registers and jumps to the exact bytecode PC.
enum ObjLoopOpt {
    private static func isJumpOp(_ op: UInt32) -> Bool {
        op == UInt32(CH_OP_JMP.rawValue) ||
        op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
        op == UInt32(CH_OP_JMP_TRUE.rawValue)
    }

    private static func mathUnaryInfo(name: String) -> (kind: String, cFn: String)? {
        switch name {
        case "sqrt":  return ("CH_NATIVE_FAST_MATH_SQRT", "sqrt")
        case "abs":   return ("CH_NATIVE_FAST_MATH_ABS", "fabs")
        case "floor": return ("CH_NATIVE_FAST_MATH_FLOOR", "floor")
        case "ceil":  return ("CH_NATIVE_FAST_MATH_CEIL", "ceil")
        case "trunc": return ("CH_NATIVE_FAST_MATH_TRUNC", "trunc")
        case "round": return ("CH_NATIVE_FAST_MATH_ROUND", "ch_js_math_round")
        default:      return nil
        }
    }

    static func detectLoops(
        insts: [DecodedInst],
        consts: [Double],
        atoms: [String],
        nregs: Int,
        existingLoopPcs: Set<Int>,
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int],
        labelPcs: inout Set<Int>
    ) -> [Int: ObjLoopSpec] {
        guard !insts.isEmpty, nregs <= 256 else { return [:] }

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

        var result: [Int: ObjLoopSpec] = [:]
        var claimedRanges: [(Int, Int)] = []

        // Process in ascending loopTopPc order so qualifying outer nested loops are claimed before inner loops.
        for loopTopPc in loopRanges.keys.sorted() {
            guard !existingLoopPcs.contains(loopTopPc),
                  let loopTopIdx = pcToInstIdx[loopTopPc],
                  let endIdx = loopRanges[loopTopPc] else { continue }
            let count = endIdx - loopTopIdx + 1
            guard count >= 3 && count <= 160 else { continue }
            if claimedRanges.contains(where: { !(endIdx < $0.0 || loopTopIdx > $0.1) }) { continue }

            let endPc = insts[endIdx].pc + insts[endIdx].len
            if catchPcs.contains(where: { $0 >= loopTopPc && $0 <= endPc }) { continue }

            // Require every internal backward jump to stay inside [loopTopPc ..< endPc].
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
                loopTopPc: loopTopPc,
                endPc: endPc,
                atoms: atoms,
                nregs: nregs,
                liveness: liveness,
                pcToInstIdx: pcToInstIdx
            ) {
                result[loopTopPc] = spec
                claimedRanges.append((loopTopIdx, endIdx))
                // Ensure every bailout/exit PC has a label in the general loop.
                for ins in spec.body {
                    if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) ||
                       ins.op == UInt32(CH_OP_GET_PROP.rawValue) ||
                       ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                        labelPcs.insert(ins.pc)
                    }
                }
                for exitPc in spec.liveInAtExitPc.keys {
                    labelPcs.insert(exitPc)
                }
            }
        }
        return result
    }

    private static func analyzeLoop(
        insts: [DecodedInst],
        loopTopIdx: Int,
        endIdx: Int,
        loopTopPc: Int,
        endPc: Int,
        atoms: [String],
        nregs: Int,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int]
    ) -> ObjLoopSpec? {
        let body = Array(insts[loopTopIdx...endIdx])
        let bodyCount = body.count
        var bodyPcToIdx: [Int: Int] = [:]
        bodyPcToIdx.reserveCapacity(bodyCount)
        for (bi, ins) in body.enumerated() { bodyPcToIdx[ins.pc] = bi }

        var internalLabelPcs: Set<Int> = []
        var exitTargets: Set<Int> = []
        var hasPropOp = false
        for (bi, ins) in body.enumerated() {
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) || ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                hasPropOp = true
            }
            if isJumpOp(ins.op) {
                let t = ins.pc + ins.len + ins.sbx
                if bodyPcToIdx[t] != nil {
                    internalLabelPcs.insert(t)
                } else {
                    exitTargets.insert(t)
                }
            } else if bi == bodyCount - 1 {
                return nil // Loop must end with a jump
            }
        }
        guard hasPropOp else { return nil }

        let lastOp = body[bodyCount - 1].op
        let fallthroughExitPc: Int?
        if lastOp == UInt32(CH_OP_JMP_FALSE.rawValue) || lastOp == UInt32(CH_OP_JMP_TRUE.rawValue) {
            guard endIdx + 1 < insts.count else { return nil }
            let ft = insts[endIdx + 1].pc
            exitTargets.insert(ft)
            fallthroughExitPc = ft
        } else if lastOp == UInt32(CH_OP_JMP.rawValue) {
            fallthroughExitPc = nil
        } else {
            return nil
        }

        // Check instruction whitelist and collect written registers.
        var writtenRegs: Set<Int> = []
        var fusedUpvalCells: [Int: (dstReg: Int, upvalIdx: Int, loadCellPc: Int)] = [:]
        var skippedPcs: Set<Int> = []
        var bi = 0
        while bi < bodyCount {
            let ins = body[bi]
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_MOVE.rawValue),
                 UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                 UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                 UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue):
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                break
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard ins.c == 1, Int(ins.extAtom) < atoms.count,
                      mathUnaryInfo(name: atoms[Int(ins.extAtom)]) != nil else { return nil }
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                // Detect fused `GET_UPVAL rTmp, u; LOAD_CELL rDst, rTmp` where rTmp is dead after LOAD_CELL.
                if bi + 1 < bodyCount,
                   body[bi + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue),
                   body[bi + 1].b == ins.a,
                   !internalLabelPcs.contains(body[bi + 1].pc),
                   !liveness.liveOut[loopTopIdx + bi + 1].contains(ins.a) || body[bi + 1].a == ins.a {
                    let lc = body[bi + 1]
                    fusedUpvalCells[ins.pc] = (dstReg: lc.a, upvalIdx: ins.b, loadCellPc: lc.pc)
                    skippedPcs.insert(lc.pc)
                    writtenRegs.insert(lc.a)
                    bi += 2
                    continue
                }
                writtenRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                // Standalone LOAD_CELL on a loop-invariant local cell register.
                writtenRegs.insert(ins.a)
            default:
                return nil
            }
            bi += 1
        }

        // Verify standalone LOAD_CELL bases are loop-invariant.
        for ins in body where ins.op == UInt32(CH_OP_LOAD_CELL.rawValue) && !skippedPcs.contains(ins.pc) {
            if writtenRegs.contains(ins.b) { return nil }
        }

        // Map each hoisted source / GET_ELEM to its category by scanning consumers.
        // We track sources in arrays / hoistedScalars / groups / mathCalls.
        var arrays: [ObjLoopSource] = []
        var arrayIndex: [ObjLoopSource: Int] = [:]
        func ensureArray(_ src: ObjLoopSource) -> Int {
            if let idx = arrayIndex[src] { return idx }
            let idx = arrays.count
            arrays.append(src)
            arrayIndex[src] = idx
            return idx
        }

        var hoistedScalars: [ObjLoopSource] = []
        var scalarIndex: [ObjLoopSource: Int] = [:]
        func ensureScalar(_ src: ObjLoopSource) -> Int {
            if let idx = scalarIndex[src] { return idx }
            let idx = hoistedScalars.count
            hoistedScalars.append(src)
            scalarIndex[src] = idx
            return idx
        }

        var groups: [ObjLoopGroup] = []
        var getElemGroup: [Int: Int] = [:]
        var invObjGroup: [ObjLoopSource: Int] = [:]
        func ensureElemGroup(pc: Int) -> Int {
            if let g = getElemGroup[pc] { return g }
            let g = groups.count
            groups.append(ObjLoopGroup())
            getElemGroup[pc] = g
            return g
        }
        func ensureInvGroup(_ src: ObjLoopSource) -> Int {
            if let g = invObjGroup[src] { return g }
            let g = groups.count
            groups.append(ObjLoopGroup(invariantSource: src))
            invObjGroup[src] = g
            return g
        }

        // First identify which hoisted sources are used as arrays, objects, math globals, or numbers.
        // We infer source roles by tracing simple reaching uses; for hoisted loads (upval/upvalCell/
        // localCell/globalIC), inspect how the destination register is used before redefinition.
        enum SourceRole { case array, obj, num, mathGlobal(UInt32) }
        var sourceRole: [ObjLoopSource: SourceRole] = [:]
        var mathGlobalICs: Set<UInt32> = []

        // Identify which GET_GLOBAL instructions feed a Math.* CALL_METHOD.
        for (i, ins) in body.enumerated() where ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
            var trackedReg = ins.a
            var usedAsMath = false
            var usedOtherwise = false
            for j in (i + 1)..<bodyCount {
                let u = body[j]
                if internalLabelPcs.contains(u.pc) { break }
                if u.op == UInt32(CH_OP_CALL_METHOD.rawValue) && u.b == trackedReg {
                    usedAsMath = true
                    break
                }
                if u.op == UInt32(CH_OP_MOVE.rawValue) && u.b == trackedReg && u.a != trackedReg {
                    trackedReg = u.a
                    continue
                }
                if liveness.uses[loopTopIdx + j].contains(trackedReg) {
                    usedOtherwise = true
                    break
                }
                if liveness.defs[loopTopIdx + j].contains(trackedReg) {
                    break
                }
            }
            if usedAsMath && !usedOtherwise {
                mathGlobalICs.insert(ins.extIC)
                sourceRole[.globalIC(ins.extIC)] = .mathGlobal(ins.extIC)
            }
        }

        // Helper to classify a register's hoisted source (if defined at a given PC).
        func hoistedSource(at ins: DecodedInst) -> ObjLoopSource? {
            if let f = fusedUpvalCells[ins.pc] {
                return .upvalCell(f.upvalIdx)
            }
            switch ins.op {
            case UInt32(CH_OP_GET_UPVAL.rawValue): return .upval(ins.b)
            case UInt32(CH_OP_LOAD_CELL.rawValue): return .localCell(ins.b)
            case UInt32(CH_OP_GET_GLOBAL.rawValue): return .globalIC(ins.extIC)
            default: return nil
            }
        }

        // Seed roles of live-in registers and hoisted sources by inspecting consumers.
        // Run a lightweight demand pass: find registers used as array base (`GET_ELEM.b`, `GET_LENGTH.b`)
        // or object base (`GET_PROP.b`, `SET_PROP.a`).
        var regRoleSeed: [Int: ObjLoopValKind] = [:]
        func inferRoleForSource(_ src: ObjLoopSource, startIdx: Int, startReg: Int) -> ObjLoopValKind? {
            if case .globalIC(let gic) = src, mathGlobalICs.contains(gic) {
                return .mathGlobal(gic)
            }
            var regs: Set<Int> = [startReg]
            for j in (startIdx + 1)..<bodyCount {
                let u = body[j]
                if skippedPcs.contains(u.pc) { continue }
                if u.op == UInt32(CH_OP_MOVE.rawValue), regs.contains(u.b) {
                    regs.insert(u.a)
                    continue
                }
                if (u.op == UInt32(CH_OP_GET_ELEM.rawValue) || u.op == UInt32(CH_OP_GET_LENGTH.rawValue)), regs.contains(u.b) {
                    return .array(ensureArray(src))
                }
                if (u.op == UInt32(CH_OP_GET_PROP.rawValue) && regs.contains(u.b)) ||
                   (u.op == UInt32(CH_OP_SET_PROP.rawValue) && regs.contains(u.a)) {
                    return .obj(ensureInvGroup(src))
                }
                if liveness.uses[loopTopIdx + j].contains(startReg) {
                    return .num
                }
                if liveness.defs[loopTopIdx + j].contains(startReg) && !internalLabelPcs.contains(u.pc) {
                    break
                }
            }
            return .num
        }

        var hoistedArrayAtPc: [Int: (dstReg: Int, slotIdx: Int)] = [:]
        var hoistedScalarAtPc: [Int: (dstReg: Int, scalarIdx: Int)] = [:]
        var hoistedObjAtPc: [Int: (dstReg: Int, groupIdx: Int)] = [:]
        var hoistedKindAtPc: [Int: ObjLoopValKind] = [:]

        for (i, ins) in body.enumerated() {
            if skippedPcs.contains(ins.pc) { continue }
            guard let src = hoistedSource(at: ins) else { continue }
            let dstReg = fusedUpvalCells[ins.pc]?.dstReg ?? ins.a
            let kind: ObjLoopValKind
            if let existing = sourceRole[src] {
                switch existing {
                case .array: kind = .array(ensureArray(src))
                case .obj: kind = .obj(ensureInvGroup(src))
                case .num: kind = .num
                case .mathGlobal(let gic): kind = .mathGlobal(gic)
                }
            } else {
                guard let inferred = inferRoleForSource(src, startIdx: i, startReg: dstReg) else { return nil }
                kind = inferred
                switch kind {
                case .array: sourceRole[src] = .array
                case .obj: sourceRole[src] = .obj
                case .num: sourceRole[src] = .num
                case .mathGlobal(let gic): sourceRole[src] = .mathGlobal(gic)
                default: return nil
                }
            }
            hoistedKindAtPc[ins.pc] = kind
            switch kind {
            case .array(let sIdx): hoistedArrayAtPc[ins.pc] = (dstReg, sIdx)
            case .num: hoistedScalarAtPc[ins.pc] = (dstReg, ensureScalar(src))
            case .obj(let gIdx): hoistedObjAtPc[ins.pc] = (dstReg, gIdx)
            case .mathGlobal: break
            default: return nil
            }
        }

        // Determine initial kinds for live-in registers at loopTop that are read inside the loop.
        let loopLiveIn = liveness.liveIn[loopTopIdx]
        var liveInRegsRead: Set<Int> = []
        for (i, ins) in body.enumerated() {
            if skippedPcs.contains(ins.pc) { continue }
            let u = liveness.uses[loopTopIdx + i]
            loopLiveIn.forEach { r in
                if u.contains(r) { liveInRegsRead.insert(r) }
            }
        }
        // Any register both live-in at loopTop and written in the loop must also have a concrete live-in kind.
        loopLiveIn.forEach { r in
            if writtenRegs.contains(r) { liveInRegsRead.insert(r) }
        }

        // Infer kind of each live-in reg from its first non-MOVE use in the loop.
        for r in liveInRegsRead.sorted() {
            var kind: ObjLoopValKind? = nil
            var tracked: Set<Int> = [r]
            for (i, ins) in body.enumerated() {
                if skippedPcs.contains(ins.pc) { continue }
                if ins.op == UInt32(CH_OP_MOVE.rawValue) && tracked.contains(ins.b) {
                    tracked.insert(ins.a)
                    continue
                }
                if (ins.op == UInt32(CH_OP_GET_ELEM.rawValue) || ins.op == UInt32(CH_OP_GET_LENGTH.rawValue)) && tracked.contains(ins.b) {
                    kind = .array(ensureArray(.reg(r)))
                    break
                }
                if (ins.op == UInt32(CH_OP_GET_PROP.rawValue) && tracked.contains(ins.b)) ||
                   (ins.op == UInt32(CH_OP_SET_PROP.rawValue) && tracked.contains(ins.a)) {
                    kind = .obj(ensureInvGroup(.reg(r)))
                    break
                }
                if (ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) && tracked.contains(ins.a) {
                    kind = .bool
                    break
                }
                if liveness.uses[loopTopIdx + i].contains(r) {
                    kind = .num
                    break
                }
            }
            regRoleSeed[r] = kind ?? .num
        }

        // Fixed-point forward dataflow type-state over `body`.
        var stateBefore: [[Int: ObjLoopValKind]] = Array(repeating: [:], count: bodyCount)
        stateBefore[0] = regRoleSeed
        var changed = true
        var iterGuard = 0
        while changed && iterGuard < 32 {
            changed = false
            iterGuard += 1
            for i in 0..<bodyCount {
                let ins = body[i]
                var st = stateBefore[i]
                if !skippedPcs.contains(ins.pc) {
                    if let hk = hoistedKindAtPc[ins.pc] {
                        let dst = fusedUpvalCells[ins.pc]?.dstReg ?? ins.a
                        st[dst] = hk
                    } else {
                        switch ins.op {
                        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                             UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                             UInt32(CH_OP_SET_PROP.rawValue):
                            break
                        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                             UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                             UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                             UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                             UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue):
                            st[ins.a] = .num
                        case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                             UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                             UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                            st[ins.a] = .bool
                        case UInt32(CH_OP_LOAD_IMM.rawValue):
                            if ins.b == 2 || ins.b == 3 {
                                st[ins.a] = .bool
                            } else {
                                st[ins.a] = .imm(ins.b)
                            }
                        case UInt32(CH_OP_MOVE.rawValue):
                            st[ins.a] = st[ins.b] ?? .bottom
                        case UInt32(CH_OP_GET_ELEM.rawValue):
                            st[ins.a] = .obj(ensureElemGroup(pc: ins.pc))
                        default:
                            return nil
                        }
                    }
                }

                // Propagate `st` to internal successors (skipping fused LOAD_CELL second half).
                var succs: [Int] = []
                if fusedUpvalCells[ins.pc] != nil {
                    if i + 2 < bodyCount { succs.append(i + 2) }
                } else if ins.op == UInt32(CH_OP_JMP.rawValue) {
                    if let t = bodyPcToIdx[ins.pc + ins.len + ins.sbx] { succs.append(t) }
                } else if ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    if i + 1 < bodyCount { succs.append(i + 1) }
                    if let t = bodyPcToIdx[ins.pc + ins.len + ins.sbx] { succs.append(t) }
                } else {
                    if i + 1 < bodyCount { succs.append(i + 1) }
                }
                for s in succs {
                    let succLive = liveness.liveIn[loopTopIdx + s]
                    var targetSt = stateBefore[s]
                    var sChanged = false
                    for (r, k) in st where succLive.contains(r) {
                        let prev = targetSt[r] ?? .top
                        let merged = ObjLoopValKind.meet(prev, k)
                        if merged != prev {
                            targetSt[r] = merged
                            sChanged = true
                        }
                    }
                    if sChanged {
                        stateBefore[s] = targetSt
                        changed = true
                    }
                }
            }
        }
        if changed { return nil }

        // Validate every instruction's operand types and collect IC / math call metadata.
        var mathCalls: [ObjLoopMathCall] = []
        var mathCallIndex: [ObjLoopMathCall: Int] = [:]
        var mathCallAtPc: [Int: Int] = [:]
        var getElemInfoAtPc: [Int: (arraySlot: Int, groupIdx: Int)] = [:]
        var getLengthArrayAtPc: [Int: Int] = [:]
        var propInfoAtPc: [Int: (groupIdx: Int, icIdx: UInt32)] = [:]
        var allNumRegsSet: Set<Int> = []
        var allBoolRegsSet: Set<Int> = []
        var allObjRegsSet: Set<Int> = []

        for (r, k) in regRoleSeed {
            switch k {
            case .num: allNumRegsSet.insert(r)
            case .bool: allBoolRegsSet.insert(r)
            case .obj: allObjRegsSet.insert(r)
            default: break
            }
        }

        for i in 0..<bodyCount {
            let ins = body[i]
            if skippedPcs.contains(ins.pc) { continue }
            let st = stateBefore[i]
            if let hk = hoistedKindAtPc[ins.pc] {
                let dst = fusedUpvalCells[ins.pc]?.dstReg ?? ins.a
                switch hk {
                case .num: allNumRegsSet.insert(dst)
                case .obj: allObjRegsSet.insert(dst)
                default: break
                }
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue):
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                if ins.b == 2 || ins.b == 3 {
                    allBoolRegsSet.insert(ins.a)
                }
            case UInt32(CH_OP_MOVE.rawValue):
                guard let bk = st[ins.b], bk != .top, bk != .bottom else { return nil }
                switch bk {
                case .num: allNumRegsSet.insert(ins.a)
                case .bool: allBoolRegsSet.insert(ins.a)
                case .obj: allObjRegsSet.insert(ins.a)
                case .array, .mathGlobal, .imm: break
                case .top, .bottom: return nil
                }
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue):
                guard st[ins.b] == .num, st[ins.c] == .num else { return nil }
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_NEG.rawValue):
                guard st[ins.b] == .num else { return nil }
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                guard st[ins.a] == .num else { return nil }
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard st[ins.b] == .num, st[ins.c] == .num else { return nil }
                allBoolRegsSet.insert(ins.a)
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                guard st[ins.a] == .bool else { return nil }
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                guard case .array(let sIdx) = st[ins.b] else { return nil }
                getLengthArrayAtPc[ins.pc] = sIdx
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard case .array(let sIdx) = st[ins.b], st[ins.c] == .num else { return nil }
                let gIdx = ensureElemGroup(pc: ins.pc)
                getElemInfoAtPc[ins.pc] = (sIdx, gIdx)
                allObjRegsSet.insert(ins.a)
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard case .obj(let gIdx) = st[ins.b] else { return nil }
                if !groups[gIdx].propICs.contains(ins.extIC) {
                    groups[gIdx].propICs.append(ins.extIC)
                }
                propInfoAtPc[ins.pc] = (gIdx, ins.extIC)
                allNumRegsSet.insert(ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard case .obj(let gIdx) = st[ins.a], st[ins.b] == .num else { return nil }
                if !groups[gIdx].propICs.contains(ins.extIC) {
                    groups[gIdx].propICs.append(ins.extIC)
                }
                groups[gIdx].isWritten = true
                propInfoAtPc[ins.pc] = (gIdx, ins.extIC)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard case .mathGlobal(let gic) = st[ins.b],
                      st[ins.b + 1] == .num,
                      Int(ins.extAtom) < atoms.count,
                      let mi = mathUnaryInfo(name: atoms[Int(ins.extAtom)]) else { return nil }
                let mc = ObjLoopMathCall(globalIC: gic, methodAtom: ins.extAtom, methodIC: ins.extIC, kind: mi.kind, cFn: mi.cFn)
                let idx: Int
                if let existing = mathCallIndex[mc] {
                    idx = existing
                } else {
                    idx = mathCalls.count
                    mathCalls.append(mc)
                    mathCallIndex[mc] = idx
                }
                mathCallAtPc[ins.pc] = idx
                allNumRegsSet.insert(ins.a)
            default:
                return nil
            }
        }

        // Every object group must have at least one property IC (so its shape is checked in preheader).
        guard !groups.isEmpty, groups.allSatisfy({ !$0.propICs.isEmpty }) else { return nil }

        // Verify that at every bailout point and every exit target, every live modified register
        // has a concrete, boxable type (never .top or .bottom).
        var liveInAtBodyIdx: [AOTEmitter.RegSet] = []
        liveInAtBodyIdx.reserveCapacity(bodyCount)
        for i in 0..<bodyCount {
            let lvIn = liveness.liveIn[loopTopIdx + i]
            liveInAtBodyIdx.append(lvIn)
            let ins = body[i]
            if ins.op == UInt32(CH_OP_GET_ELEM.rawValue) ||
               ins.op == UInt32(CH_OP_GET_PROP.rawValue) ||
               ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                var ok = true
                lvIn.forEach { r in
                    if writtenRegs.contains(r) {
                        guard let k = stateBefore[i][r], k != .top, k != .bottom else {
                            ok = false
                            return
                        }
                    }
                }
                if !ok { return nil }
            }
        }

        var liveInAtExitPc: [Int: AOTEmitter.RegSet] = [:]
        for exitPc in exitTargets {
            guard let exitIdx = pcToInstIdx[exitPc] else { return nil }
            let lvExit = liveness.liveIn[exitIdx]
            liveInAtExitPc[exitPc] = lvExit
        }
        // Check exit edges' stateBefore for every modified register live at the exit target.
        for i in 0..<bodyCount {
            let ins = body[i]
            if isJumpOp(ins.op) {
                let t = ins.pc + ins.len + ins.sbx
                if let lvExit = liveInAtExitPc[t] {
                    var ok = true
                    lvExit.forEach { r in
                        if writtenRegs.contains(r) {
                            guard let k = stateBefore[i][r], k != .top, k != .bottom else {
                                ok = false
                                return
                            }
                        }
                    }
                    if !ok { return nil }
                }
            }
        }
        if let ft = fallthroughExitPc, let lvExit = liveInAtExitPc[ft] {
            var ok = true
            lvExit.forEach { r in
                if writtenRegs.contains(r) {
                    guard let k = stateBefore[bodyCount - 1][r], k != .top, k != .bottom else {
                        ok = false
                        return
                    }
                }
            }
            if !ok { return nil }
        }

        let liveInInit = regRoleSeed.keys.sorted().map { (reg: $0, kind: regRoleSeed[$0]!) }
        // Confirm no live-in initialized register is .top/.bottom/.mathGlobal/.imm.
        for item in liveInInit {
            switch item.kind {
            case .num, .bool, .array, .obj: break
            default: return nil
            }
        }

        return ObjLoopSpec(
            loopTopPc: loopTopPc,
            loopTopIdx: loopTopIdx,
            body: body,
            arrays: arrays,
            hoistedScalars: hoistedScalars,
            groups: groups,
            mathCalls: mathCalls,
            hoistedArrayAtPc: hoistedArrayAtPc,
            hoistedScalarAtPc: hoistedScalarAtPc,
            hoistedObjAtPc: hoistedObjAtPc,
            mathCallAtPc: mathCallAtPc,
            getElemInfoAtPc: getElemInfoAtPc,
            getLengthArrayAtPc: getLengthArrayAtPc,
            propInfoAtPc: propInfoAtPc,
            skippedPcs: skippedPcs,
            stateBefore: stateBefore,
            liveInInit: liveInInit,
            allNumRegs: allNumRegsSet.sorted(),
            allBoolRegs: allBoolRegsSet.sorted(),
            allObjRegs: allObjRegsSet.sorted(),
            writtenRegs: writtenRegs,
            internalLabelPcs: internalLabelPcs,
            liveInAtBodyIdx: liveInAtBodyIdx,
            liveInAtExitPc: liveInAtExitPc,
            fallthroughExitPc: fallthroughExitPc
        )
    }

    // MARK: - C11 Code Generation

    private static func emitSourceLoad(_ src: ObjLoopSource, into varName: String, failLabel: String, indent: String, out: inout String) {
        switch src {
        case .reg(let r):
            out += "\(indent)uint64_t \(varName) = r\(r);\n"
        case .upval(let u):
            out += "\(indent)uint32_t _sv_\(varName); memcpy(&_sv_\(varName), cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(u)u * 4u, 4);\n"
            out += "\(indent)uint64_t \(varName) = ch_aot_unpack_sv(cage, _sv_\(varName));\n"
        case .upvalCell(let u):
            out += "\(indent)uint32_t _csv_\(varName); memcpy(&_csv_\(varName), cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(u)u * 4u, 4);\n"
            out += "\(indent)if (__builtin_expect((_csv_\(varName) & CH_STAG_MASK) != CH_STAG_CELL, 0)) goto \(failLabel);\n"
            out += "\(indent)uint32_t _coff_\(varName) = _csv_\(varName) & ~7u;\n"
            out += "\(indent)if (__builtin_expect(_coff_\(varName) == 0, 0)) goto \(failLabel);\n"
            out += "\(indent)uint32_t _sv_\(varName); memcpy(&_sv_\(varName), cage + _coff_\(varName) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)if (__builtin_expect(_sv_\(varName) == CH_SV_EMPTY, 0)) goto \(failLabel);\n"
            out += "\(indent)uint64_t \(varName) = ch_aot_unpack_sv(cage, _sv_\(varName));\n"
        case .localCell(let r):
            out += "\(indent)if (__builtin_expect(!ch_is_cell(r\(r)) || ch_as_ptr(r\(r)) == 0, 0)) goto \(failLabel);\n"
            out += "\(indent)uint32_t _sv_\(varName); memcpy(&_sv_\(varName), cage + ch_as_ptr(r\(r)) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)if (__builtin_expect(_sv_\(varName) == CH_SV_EMPTY, 0)) goto \(failLabel);\n"
            out += "\(indent)uint64_t \(varName) = ch_aot_unpack_sv(cage, _sv_\(varName));\n"
        case .globalIC(let ic):
            out += "\(indent)uint64_t \(varName) = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)if (__builtin_expect(!ch_aot_get_global(vm, cage, _olEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(ic)], &\(varName)), 0)) goto \(failLabel);\n"
        }
    }

    private static func emitSyncRegs(
        spec: ObjLoopSpec,
        liveSet: AOTEmitter.RegSet,
        state: [Int: ObjLoopValKind],
        indent: String,
        out: inout String
    ) {
        var regs: [Int] = []
        liveSet.forEach { r in
            if spec.writtenRegs.contains(r) { regs.append(r) }
        }
        regs.sort()
        for r in regs {
            guard let k = state[r] else { continue }
            switch k {
            case .num:
                out += "\(indent)r\(r) = ch_box_arith_result(_d_\(r));\n"
            case .bool:
                out += "\(indent)r\(r) = _b_\(r) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case .obj:
                out += "\(indent)r\(r) = CH_PTAG_OBJECT | (uint64_t)_o_\(r);\n"
            case .array(let sIdx):
                out += "\(indent)r\(r) = _arrVal_\(sIdx);\n"
            case .mathGlobal(let gic):
                out += "\(indent)r\(r) = _mgVal_\(gic);\n"
            case .imm(let b):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "\(indent)r\(r) = \(tag);\n"
            case .top, .bottom:
                break
            }
        }
    }

    static func emitFastLoop(_ spec: ObjLoopSpec, consts: [Double], into out: inout String) {
        let id = spec.loopTopPc
        let genLabel = "L_ol_gen_\(id)"

        out += "    /* Monomorphic Object-Array Numeric Loop Versioning @pc \(id) (\(spec.body.count) insts, \(spec.groups.count) obj group(s)) */\n"
        out += "    {\n"
        out += "        if (__builtin_expect(vm->hasFuelLimit != 0 || vm->gcStress != 0, 0)) goto \(genLabel);\n"
        out += "        const uint32_t _olEpoch = vm->picEpoch;\n"
        out += "        const uint32_t _olWantOwn = (_olEpoch << 8) | CH_PIC_OWN_INLINE;\n"
        out += "        (void)_olEpoch; (void)_olWantOwn;\n"

        // 1. Validate hoisted PACKED_SV arrays.
        for (sIdx, src) in spec.arrays.enumerated() {
            emitSourceLoad(src, into: "_arrVal_\(sIdx)", failLabel: genLabel, indent: "        ", out: &out)
            out += "        if (__builtin_expect(!ch_is_object(_arrVal_\(sIdx)), 0)) goto \(genLabel);\n"
            out += "        uint32_t _arrOff_\(sIdx) = ch_as_ptr(_arrVal_\(sIdx));\n"
            out += "        if (__builtin_expect(_arrOff_\(sIdx) == 0, 0)) goto \(genLabel);\n"
            out += "        ChArrayCell _ac_\(sIdx); memcpy(&_ac_\(sIdx), cage + _arrOff_\(sIdx), sizeof(_ac_\(sIdx)));\n"
            out += "        if (__builtin_expect(_ac_\(sIdx).header.kind != CH_CELL_ARRAY || (_ac_\(sIdx).header.flags & CH_FLAG_ARRAY_HAS_PROPS) != 0 || _ac_\(sIdx).header.aux != CH_ELEM_PACKED_SV || _ac_\(sIdx).storage == 0, 0)) goto \(genLabel);\n"
            out += "        uint32_t _slen_\(sIdx); memcpy(&_slen_\(sIdx), cage + _ac_\(sIdx).storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
            out += "        uint32_t _arrLen_\(sIdx) = _ac_\(sIdx).header.extra < _slen_\(sIdx) ? _ac_\(sIdx).header.extra : _slen_\(sIdx);\n"
            out += "        const uint8_t *_arrBase_\(sIdx) = cage + _ac_\(sIdx).storage + sizeof(ChSmallValueArrayCell);\n"
            out += "        (void)_arrLen_\(sIdx); (void)_arrBase_\(sIdx);\n"
        }

        // 2. Validate hoisted numeric scalars.
        for (hIdx, src) in spec.hoistedScalars.enumerated() {
            emitSourceLoad(src, into: "_hsVal_\(hIdx)", failLabel: genLabel, indent: "        ", out: &out)
            out += "        if (__builtin_expect(!ch_is_number(_hsVal_\(hIdx)), 0)) goto \(genLabel);\n"
            out += "        const double _hs_\(hIdx) = ch_u64_to_f64(_hsVal_\(hIdx));\n"
        }

        // 3. Validate hoisted Math.* global & method bindings.
        var emittedMathGlobals: Set<UInt32> = []
        for (mIdx, mc) in spec.mathCalls.enumerated() {
            if emittedMathGlobals.insert(mc.globalIC).inserted {
                out += "        uint64_t _mgVal_\(mc.globalIC) = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_aot_get_global(vm, cage, _olEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(mc.globalIC)], &_mgVal_\(mc.globalIC)), 0)) goto \(genLabel);\n"
            }
            out += "        uint64_t _mf_\(mIdx) = CH_ETAG_UNDEFINED; uint32_t _macc_\(mIdx) = 0;\n"
            out += "        if (__builtin_expect(ch_aot_get_method_mega(vm, fm, cage, _olEpoch, _mgVal_\(mc.globalIC), \(mc.methodAtom)u, &ics[\(mc.methodIC)], &_mf_\(mIdx), &_macc_\(mIdx)) != 1 || !ch_is_native_fast_kind(cage, _mf_\(mIdx), \(mc.kind)), 0)) goto \(genLabel);\n"
        }

        // 4. Validate monomorphic CH_PIC_OWN_INLINE shapes & slots for every object group.
        for (gIdx, grp) in spec.groups.enumerated() {
            let ic0 = grp.propICs[0]
            out += "        if (__builtin_expect(ics[\(ic0)].entries[0].kindEpoch != _olWantOwn, 0)) goto \(genLabel);\n"
            out += "        const uint32_t _osh_\(gIdx) = ics[\(ic0)].entries[0].shapeId;\n"
            out += "        const uint32_t _oslot_\(ic0) = ics[\(ic0)].entries[0].slot;\n"
            for icK in grp.propICs.dropFirst() {
                out += "        if (__builtin_expect(ics[\(icK)].entries[0].kindEpoch != _olWantOwn || ics[\(icK)].entries[0].shapeId != _osh_\(gIdx), 0)) goto \(genLabel);\n"
                out += "        const uint32_t _oslot_\(icK) = ics[\(icK)].entries[0].slot;\n"
            }
            if let invSrc = grp.invariantSource {
                emitSourceLoad(invSrc, into: "_invVal_\(gIdx)", failLabel: genLabel, indent: "        ", out: &out)
                out += "        if (__builtin_expect(!ch_is_object(_invVal_\(gIdx)), 0)) goto \(genLabel);\n"
                out += "        const uint32_t _invOff_\(gIdx) = ch_as_ptr(_invVal_\(gIdx));\n"
                out += "        if (__builtin_expect(_invOff_\(gIdx) == 0, 0)) goto \(genLabel);\n"
                out += "        ChCellHeader _ih_\(gIdx); memcpy(&_ih_\(gIdx), cage + _invOff_\(gIdx), sizeof(_ih_\(gIdx)));\n"
                let frozenChk = grp.isWritten ? " || (_ih_\(gIdx).flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0" : ""
                out += "        if (__builtin_expect(_ih_\(gIdx).kind != CH_CELL_OBJECT || _ih_\(gIdx).extra != _osh_\(gIdx)\(frozenChk), 0)) goto \(genLabel);\n"
            }
        }

        // 5. Declare typed unboxed C locals and validate live-in registers.
        var liveInMap: [Int: ObjLoopValKind] = [:]
        for item in spec.liveInInit { liveInMap[item.reg] = item.kind }

        for r in spec.allNumRegs {
            if liveInMap[r] == .num {
                out += "        if (__builtin_expect(!ch_is_number(r\(r)), 0)) goto \(genLabel);\n"
                out += "        double _d_\(r) = ch_u64_to_f64(r\(r));\n"
            } else {
                out += "        double _d_\(r) = 0.0;\n"
            }
        }
        for r in spec.allBoolRegs {
            if liveInMap[r] == .bool {
                out += "        if (__builtin_expect(r\(r) != CH_ETAG_TRUE && r\(r) != CH_ETAG_FALSE, 0)) goto \(genLabel);\n"
                out += "        int _b_\(r) = (r\(r) == CH_ETAG_TRUE);\n"
            } else {
                out += "        int _b_\(r) = 0;\n"
            }
        }
        for r in spec.allObjRegs {
            if case .obj(let gIdx) = liveInMap[r] {
                out += "        uint32_t _o_\(r) = _invOff_\(gIdx);\n"
            } else {
                out += "        uint32_t _o_\(r) = 0;\n"
            }
        }

        // 6. Emit the unboxed fast loop body.
        var bailPcs: [(idx: Int, pc: Int)] = []
        for (bi, ins) in spec.body.enumerated() {
            if ins.pc == spec.loopTopPc || spec.internalLabelPcs.contains(ins.pc) {
                out += "    L_ol_\(id)_\(ins.pc):\n"
            }
            if spec.skippedPcs.contains(ins.pc) { continue }
            if let ha = spec.hoistedArrayAtPc[ins.pc] {
                // Array already hoisted in `_arrBase_<slotIdx>`, `_arrLen_<slotIdx>`, `_arrVal_<slotIdx>`.
                _ = ha
                continue
            }
            if let hs = spec.hoistedScalarAtPc[ins.pc] {
                out += "        _d_\(hs.dstReg) = _hs_\(hs.scalarIdx);\n"
                continue
            }
            if let ho = spec.hoistedObjAtPc[ins.pc] {
                out += "        _o_\(ho.dstReg) = _invOff_\(ho.groupIdx);\n"
                continue
            }
            if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                // Hoisted Math global already validated in `_mgVal_<ic>`.
                continue
            }
            let a = ins.a, b = ins.b, c = ins.c
            let st = spec.stateBefore[bi]

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "        _d_\(a) = consts[\(ins.bx)];\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "        _d_\(a) = (double)(\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                if b == 2 {
                    out += "        _b_\(a) = 0;\n"
                } else if b == 3 {
                    out += "        _b_\(a) = 1;\n"
                }
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b, let bk = st[b] {
                    switch bk {
                    case .num: out += "        _d_\(a) = _d_\(b);\n"
                    case .bool: out += "        _b_\(a) = _b_\(b);\n"
                    case .obj: out += "        _o_\(a) = _o_\(b);\n"
                    case .array, .mathGlobal, .imm, .top, .bottom: break
                    }
                }
            case UInt32(CH_OP_ADD.rawValue):
                out += "        _d_\(a) = _d_\(b) + _d_\(c);\n"
            case UInt32(CH_OP_SUB.rawValue):
                out += "        _d_\(a) = _d_\(b) - _d_\(c);\n"
            case UInt32(CH_OP_MUL.rawValue):
                out += "        _d_\(a) = _d_\(b) * _d_\(c);\n"
            case UInt32(CH_OP_DIV.rawValue):
                out += "        _d_\(a) = _d_\(b) / _d_\(c);\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "        _d_\(a) = -_d_\(b);\n"
            case UInt32(CH_OP_INC_REG.rawValue):
                out += "        _d_\(a) += 1.0;\n"
            case UInt32(CH_OP_DEC_REG.rawValue):
                out += "        _d_\(a) -= 1.0;\n"
            case UInt32(CH_OP_LT.rawValue):
                out += "        _b_\(a) = (_d_\(b) < _d_\(c));\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "        _b_\(a) = (_d_\(b) <= _d_\(c));\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "        _b_\(a) = (_d_\(b) > _d_\(c));\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "        _b_\(a) = (_d_\(b) >= _d_\(c));\n"
            case UInt32(CH_OP_STRICT_EQ.rawValue):
                out += "        _b_\(a) = (_d_\(b) == _d_\(c));\n"
            case UInt32(CH_OP_STRICT_NEQ.rawValue):
                out += "        _b_\(a) = (_d_\(b) != _d_\(c));\n"
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let sIdx = spec.getLengthArrayAtPc[ins.pc]!
                out += "        _d_\(a) = (double)_arrLen_\(sIdx);\n"
            case UInt32(CH_OP_GET_ELEM.rawValue):
                let info = spec.getElemInfoAtPc[ins.pc]!
                let grp = spec.groups[info.groupIdx]
                let bailLbl = "L_ol_bail_\(id)_\(ins.pc)"
                bailPcs.append((bi, ins.pc))
                let frozenChk = grp.isWritten ? " || (_eh.flags & (CH_FLAG_FROZEN | CH_FLAG_PROTO_HOLDER)) != 0" : ""
                out += "        {\n"
                out += "            uint32_t _idx;\n"
                out += "            if (__builtin_expect(!ch_aot_array_index(_d_\(c), &_idx) || _idx >= _arrLen_\(info.arraySlot), 0)) goto \(bailLbl);\n"
                out += "            uint32_t _esv; memcpy(&_esv, _arrBase_\(info.arraySlot) + (size_t)_idx * 4u, 4);\n"
                out += "            if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) goto \(bailLbl);\n"
                out += "            uint32_t _eoff = _esv & ~7u;\n"
                out += "            if (__builtin_expect(_eoff == 0, 0)) goto \(bailLbl);\n"
                out += "            ChCellHeader _eh; memcpy(&_eh, cage + _eoff, sizeof(_eh));\n"
                out += "            if (__builtin_expect(_eh.kind != CH_CELL_OBJECT || _eh.extra != _osh_\(info.groupIdx)\(frozenChk), 0)) goto \(bailLbl);\n"
                out += "            _o_\(a) = _eoff;\n"
                out += "        }\n"
            case UInt32(CH_OP_GET_PROP.rawValue):
                let info = spec.propInfoAtPc[ins.pc]!
                let bailLbl = "L_ol_bail_\(id)_\(ins.pc)"
                bailPcs.append((bi, ins.pc))
                out += "        {\n"
                out += "            uint32_t _psv; memcpy(&_psv, cage + _o_\(b) + sizeof(ChObjectCell) + (size_t)_oslot_\(info.icIdx) * 4u, 4);\n"
                out += "            if (__builtin_expect(!ch_sv_to_f64_fast(cage, _psv, &_d_\(a)), 0)) goto \(bailLbl);\n"
                out += "        }\n"
            case UInt32(CH_OP_SET_PROP.rawValue):
                let info = spec.propInfoAtPc[ins.pc]!
                let bailLbl = "L_ol_bail_\(id)_\(ins.pc)"
                bailPcs.append((bi, ins.pc))
                out += "        if (__builtin_expect(!ch_objloop_store_f64(cage, _o_\(a), _oslot_\(info.icIdx), _d_\(b)), 0)) goto \(bailLbl);\n"
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                let mIdx = spec.mathCallAtPc[ins.pc]!
                let mc = spec.mathCalls[mIdx]
                out += "        _d_\(a) = \(mc.cFn)(_d_\(b + 1));\n"
            case UInt32(CH_OP_JMP.rawValue):
                let t = ins.pc + ins.len + ins.sbx
                if spec.liveInAtExitPc[t] != nil {
                    emitSyncRegs(spec: spec, liveSet: spec.liveInAtExitPc[t]!, state: st, indent: "        ", out: &out)
                    out += "        goto L_pc_\(t);\n"
                } else {
                    out += "        goto L_ol_\(id)_\(t);\n"
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let cond = ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ? "!_b_\(a)" : "_b_\(a)"
                let t = ins.pc + ins.len + ins.sbx
                if let lvExit = spec.liveInAtExitPc[t] {
                    out += "        if (\(cond)) {\n"
                    emitSyncRegs(spec: spec, liveSet: lvExit, state: st, indent: "            ", out: &out)
                    out += "            goto L_pc_\(t);\n"
                    out += "        }\n"
                } else {
                    out += "        if (\(cond)) goto L_ol_\(id)_\(t);\n"
                }
            default:
                break
            }
        }

        if let ft = spec.fallthroughExitPc, let lvExit = spec.liveInAtExitPc[ft] {
            emitSyncRegs(spec: spec, liveSet: lvExit, state: spec.stateBefore[spec.body.count - 1], indent: "        ", out: &out)
            out += "        goto L_pc_\(ft);\n"
        }

        // 7. Emit exact mid-loop bailout stubs.
        for bp in bailPcs {
            out += "    L_ol_bail_\(id)_\(bp.pc):\n"
            emitSyncRegs(spec: spec, liveSet: spec.liveInAtBodyIdx[bp.idx], state: spec.stateBefore[bp.idx], indent: "        ", out: &out)
            out += "        goto L_pc_\(bp.pc);\n"
        }

        out += "    }\n"
        out += "\(genLabel): ;\n"
    }
}
