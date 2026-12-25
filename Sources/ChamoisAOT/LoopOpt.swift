import CChamoisABI
import ChamoisCore
import Foundation

/// Decoded bytecode instruction used by `LoopOpt` and `FastLeaf` AOT passes.
struct DecodedInst {
    let pc: Int
    let len: Int
    let op: UInt32
    let a: Int
    let b: Int
    let c: Int
    let bx: Int
    let sbx: Int
    let extAtom: UInt32
    let extIC: UInt32
    let switchTargets: [Int]

    init(
        pc: Int, len: Int, op: UInt32, a: Int, b: Int, c: Int, bx: Int, sbx: Int,
        extAtom: UInt32, extIC: UInt32,
        switchTargets: [Int] = []
    ) {
        self.pc = pc; self.len = len; self.op = op
        self.a = a; self.b = b; self.c = c; self.bx = bx; self.sbx = sbx
        self.extAtom = extAtom; self.extIC = extIC
        self.switchTargets = switchTargets
    }
}

func decodeInstructions(_ code: [UInt32]) -> [DecodedInst] {
    var out: [DecodedInst] = []
    out.reserveCapacity(code.count)
    var pc = 0
    while pc < code.count {
        let w = code[pc]
        let op = w & 0xff
        let a = Int((w >> 8) & 0xff)
        let b = Int((w >> 16) & 0xff)
        let c = Int((w >> 24) & 0xff)
        let bx = Int(w >> 16)
        let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
        let hasExt = op == UInt32(CH_OP_GET_PROP.rawValue) ||
                     op == UInt32(CH_OP_SET_PROP.rawValue) ||
                     op == UInt32(CH_OP_CALL_METHOD.rawValue) ||
                     op == UInt32(CH_OP_GET_GLOBAL.rawValue) ||
                     op == UInt32(CH_OP_SET_GLOBAL.rawValue)
        if hasExt && pc + 1 < code.count {
            let ext = code[pc + 1]
            let extAtom = ext & 0xffff
            let extIC = ext >> 16
            out.append(DecodedInst(pc: pc, len: 2, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: extAtom, extIC: extIC))
            pc += 2
        } else if op == UInt32(CH_OP_SWITCH_INT.rawValue) {
            let total = Int(ch_insn_word_count(w))
            if pc + total <= code.count {
                let basePc = pc + total
                var targets: [Int] = []
                let defRel = Int(Int32(bitPattern: code[pc + 2]))
                targets.append(basePc + defRel)
                for i in 0..<bx {
                    let rel = Int(Int32(bitPattern: code[pc + 3 + i]))
                    let t = basePc + rel
                    if !targets.contains(t) { targets.append(t) }
                }
                out.append(DecodedInst(pc: pc, len: total, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: 0, extIC: 0, switchTargets: targets))
                pc += total
            } else {
                out.append(DecodedInst(pc: pc, len: 1, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: 0, extIC: 0))
                pc += 1
            }
        } else if op == UInt32(CH_OP_SWITCH_STR.rawValue) {
            let total = Int(ch_insn_word_count(w))
            if pc + total <= code.count {
                let basePc = pc + total
                let sz = 1 << bx
                var targets: [Int] = []
                let defRel = Int(Int32(bitPattern: code[pc + 1]))
                targets.append(basePc + defRel)
                for i in 0..<sz {
                    if code[pc + 2 + 2 * i] != 0xFFFF_FFFF {
                        let rel = Int(Int32(bitPattern: code[pc + 3 + 2 * i]))
                        let t = basePc + rel
                        if !targets.contains(t) { targets.append(t) }
                    }
                }
                out.append(DecodedInst(pc: pc, len: total, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: 0, extIC: 0, switchTargets: targets))
                pc += total
            } else {
                out.append(DecodedInst(pc: pc, len: 1, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: 0, extIC: 0))
                pc += 1
            }
        } else {
            out.append(DecodedInst(pc: pc, len: 1, op: op, a: a, b: b, c: c, bx: bx, sbx: sbx, extAtom: 0, extIC: 0))
            pc += 1
        }
    }
    return out
}

/// Detected counted loop specialization ready for C11 emission.
enum SpecializedLoop {
    /// Pure numeric single-block loop (all registers unboxed to C `double` / `uint32_t`).
    case pureNumeric(
        loopTopPc: Int,
        afterPc: Int,
        headerInsts: [DecodedInst],
        condReg: Int,
        bodyInsts: [DecodedInst],
        liveInRegs: [Int],
        writtenRegs: [Int]
    )
    /// Vectorizable `Uint8Array` / `Float64Array` / `PackedDouble` counted sum loop
    /// with hoisted global/buffer/bounds checks so Clang auto-vectorizes on arm64 NEON.
    case typedArraySum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limitReg: Int,
        limitConst: Double?,
        limitIsArrLength: Bool,
        lengthGlobalIC: UInt32?, // non-nil if header reads `<global>.length` via GET_GLOBAL
        accReg: Int,
        elemReg: Int,
        arrReg: Int,
        arrGlobalIC: UInt32? // non-nil if arrReg is loaded via GET_GLOBAL inside loop
    )
    /// Polymorphic `arr[i & mask].prop` or `arr[i].prop` accumulation loop with hoisted
    /// array storage pointer, unboxed counter/accumulator, and direct 4-entry inline PIC.
    case objArrayPropSum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limitReg: Int?,
        limitConst: Double?,
        accReg: Int,
        arrReg: Int,
        arrGlobalIC: UInt32?,
        maskConst: UInt32?, // nil means direct index `_idx`, non-nil means `_idx & mask`
        propICs: [(icIdx: UInt32, dstReg: Int)]
    )
    /// Counted numeric loop calling a loop-invariant read-only `InlineLeafSpec` via `CALL` or `CALL_METHOD`.
    /// Hoists `GET_GLOBAL` / method PIC / closure identity check once before the loop and unboxes induction/acc regs.
    case hoistedLeafCall(
        loopTopPc: Int,
        afterPc: Int,
        headerInsts: [DecodedInst],
        condReg: Int,
        preCallInsts: [DecodedInst],
        callInst: DecodedInst,
        postCallInsts: [DecodedInst],
        calleeGlobalIC: UInt32?,
        liveInNumericRegs: [Int],
        writtenNumericRegs: [Int],
        candidateLeaves: [InlineLeafSpec]
    )
    /// Counted loop accumulating `leaf(arr[i])` over a `CH_ELEM_PACKED_SV` object array where `leaf` is a
    /// read-only 1-arg `InlineLeafSpec`. Uses fused-shape dispatch (1 shape check per object across all GET_PROPs).
    case arrayElemLeafSum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limitReg: Int,
        limitConst: Double?,
        limitIsArrLength: Bool,
        lengthGlobalIC: UInt32?,
        accReg: Int,
        arrReg: Int,
        arrGlobalIC: UInt32?,
        fnReg: Int,
        fnGlobalIC: UInt32?,
        candidateLeaves: [InlineLeafSpec]
    )
    /// Counted numeric loop calling a loop-invariant TypeScript `UnboxedNumSpec` via `CALL` or `CALL_METHOD`.
    /// Hoists global/method PIC, closure identity, and transitive callee guards once before the loop and
    /// calls the direct C `static double` helper with zero NaN-boxing or frame setup.
    case hoistedUnboxedCall(
        loopTopPc: Int,
        afterPc: Int,
        headerInsts: [DecodedInst],
        condReg: Int,
        preCallInsts: [DecodedInst],
        callInst: DecodedInst,
        postCallInsts: [DecodedInst],
        calleeGlobalIC: UInt32?,
        liveInNumericRegs: [Int],
        writtenNumericRegs: [Int],
        candidateSpecs: [UnboxedNumSpec]
    )
    /// General hoisted TypedArray read/write compute loop (`Float64Array`, `Float32Array`,
    /// `Int32Array`, `Uint32Array`, `Uint8Array`, `Uint8ClampedArray`, etc.) with hoisted
    /// type, detachment, immutability, alignment, bounds, and disjointness guards for NEON vectorization.
    case typedArrayKernel(TypedArrayKernelSpec)
    /// Counted loop over a class-encapsulated `PACKED_SV` array (`for (i = 0; i < obj.size(); i++) obj.at(i).act()`,
    /// 1-hop or 2-hop delegating getters) dispatching 0-arg non-allocating `InlineLeafSpec` methods directly from
    /// preheader-verified `CH_PIC_PROTO_METHOD` entries with preheader shape-disjoint alias freedom.
    case delegatingArrayMethodLoop(DelegatingArrayMethodLoopSpec)
}

struct DelegatingArrayGetterPair {
    /// 1-hop: `[arrPropIC]`. 2-hop: `[outerPropIC, innerPropIC]`.
    let sizeFnId: Int
    let atFnId: Int
    let innerSizeFnId: Int?       // nil for 1-hop
    let innerAtFnId: Int?         // nil for 1-hop
    let outerSizePropIC: UInt32?  // nil for 1-hop
    let outerAtPropIC: UInt32?    // nil for 1-hop
    let innerSizeMethodIC: UInt32? // nil for 1-hop
    let innerAtMethodIC: UInt32?   // nil for 1-hop
    let arrSizePropIC: UInt32
    let arrAtPropIC: UInt32
}

struct DelegatingActionLeaf {
    let fnId: Int
    let isNoOp: Bool
    let setPropICs: [UInt32]
}

struct DelegatingArrayMethodLoopSpec {
    let loopTopPc: Int
    let afterPc: Int
    let counterReg: Int
    let containerReg: Int
    let condReg: Int
    let sizeMethodIC: UInt32
    let atMethodIC: UInt32
    let actionMethodIC: UInt32
    let getterPair: DelegatingArrayGetterPair
    let actionLeaves: [DelegatingActionLeaf]
}

enum LoopOpt {
    static func detectLoops(
        insts: [DecodedInst],
        consts: [Double],
        atoms: [String] = [],
        inlineLeaves: [InlineLeafSpec] = [],
        inlineLeavesById: [Int: InlineLeafSpec] = [:],
        propCandidates: [String: [Int]] = [:],
        unboxedSpecs: [Int: UnboxedNumSpec] = [:],
        paramTypeHints: [TypeHint] = [],
        catchPcs: Set<Int> = [],
        liveAtPc: (Int) -> [Int]? = { _ in nil },
        labelPcs: inout Set<Int>
    ) -> [Int: SpecializedLoop] {
        var result: [Int: SpecializedLoop] = [:]
        var pcToIdx: [Int: Int] = [:]
        for (i, inst) in insts.enumerated() { pcToIdx[inst.pc] = i }

        let readOnlyLeaves = inlineLeaves.filter { !$0.allocates && !$0.mutatesExisting }
        let unboxedList = unboxedSpecs.keys.sorted().compactMap { unboxedSpecs[$0] }
        let regTAHints = TypedArrayLoopOpt.collectTypedArrayHints(insts: insts, paramTypeHints: paramTypeHints)

        for (jmpIdx, inst) in insts.enumerated() {
            guard inst.op == UInt32(CH_OP_JMP.rawValue), inst.sbx < 0 else { continue }
            let loopTopPc = inst.pc + inst.len + inst.sbx
            let afterPc = inst.pc + inst.len
            guard let topIdx = pcToIdx[loopTopPc], topIdx < jmpIdx else { continue }

            // Check whether any jump outside the loop (or a catch handler) targets inside `(loopTopPc ..< afterPc)`.
            let hasInternalLabel = labelPcs.contains { $0 > loopTopPc && $0 < afterPc }
            if hasInternalLabel {
                // Only `typedArrayKernel` supports internal forward-only branches inside the body.
                guard !regTAHints.isEmpty else { continue }
                let hasCatchInside = catchPcs.contains { $0 >= loopTopPc && $0 < afterPc }
                if hasCatchInside { continue }
                var hasExternalTarget = false
                for (k, other) in insts.enumerated() where k < topIdx || k > jmpIdx {
                    if other.op == UInt32(CH_OP_JMP.rawValue) ||
                       other.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       other.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
                       other.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                        let t = other.pc + other.len + other.sbx
                        if t > loopTopPc && t < afterPc { hasExternalTarget = true; break }
                    }
                }
                if hasExternalTarget { continue }
                // Find the first header exit `JMP_FALSE -> afterPc` (with no earlier jumps in header)
                var exitIdx: Int? = nil
                for k in topIdx..<jmpIdx {
                    let op = insts[k].op
                    if op == UInt32(CH_OP_JMP_FALSE.rawValue) {
                        let target = insts[k].pc + insts[k].len + insts[k].sbx
                        if target == afterPc {
                            exitIdx = k
                        }
                        break
                    } else if op == UInt32(CH_OP_JMP.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                        break
                    }
                }
                guard let headerExitIdx = exitIdx else { continue }
                let header = Array(insts[topIdx..<headerExitIdx])
                let body = Array(insts[(headerExitIdx + 1)..<jmpIdx])
                let condReg = insts[headerExitIdx].a
                if let taKernel = TypedArrayLoopOpt.matchKernel(
                    loopTopPc: loopTopPc,
                    afterPc: afterPc,
                    header: header,
                    condReg: condReg,
                    body: body,
                    consts: consts,
                    regTAHints: regTAHints,
                    liveOutAtAfterPc: liveAtPc(afterPc)
                ) {
                    labelPcs.insert(afterPc)
                    result[loopTopPc] = .typedArrayKernel(taKernel)
                }
                continue
            }

            // Find the single header exit `JMP_FALSE -> afterPc`
            var exitIdx: Int? = nil
            var hasOtherJump = false
            for k in topIdx..<jmpIdx {
                let op = insts[k].op
                if op == UInt32(CH_OP_JMP_FALSE.rawValue) {
                    let target = insts[k].pc + insts[k].len + insts[k].sbx
                    if target == afterPc && exitIdx == nil {
                        exitIdx = k
                    } else {
                        hasOtherJump = true
                    }
                } else if op == UInt32(CH_OP_JMP.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    hasOtherJump = true
                }
            }
            guard let headerExitIdx = exitIdx, !hasOtherJump else { continue }

            let header = Array(insts[topIdx..<headerExitIdx])
            let body = Array(insts[(headerExitIdx + 1)..<jmpIdx])
            let condReg = insts[headerExitIdx].a
            if body.isEmpty { continue }

            // Check Pattern 2 first: TypedArray / PackedDouble sum loop (for Uint8Array & unhinted PackedDouble;
            // let non-Uint8 hinted TypedArrays such as Float64Array / Int32Array fall through to `typedArrayKernel`).
            if let taLoop = matchTypedArraySum(
                loopTopPc: loopTopPc,
                afterPc: afterPc,
                header: header,
                condReg: condReg,
                body: body,
                consts: consts
            ) {
                var preferGeneralKernel = false
                if case .typedArraySum(_, _, _, _, _, _, _, _, _, let arrReg, let arrGlobalIC) = taLoop,
                   arrGlobalIC == nil,
                   let hintedKind = regTAHints[arrReg],
                   hintedKind != UInt16(CH_TA_UINT8) {
                    preferGeneralKernel = true
                }
                if !preferGeneralKernel {
                    labelPcs.insert(afterPc)
                    result[loopTopPc] = taLoop
                    continue
                }
            }

            // Check general hoisted TypedArray read/write compute kernel (TypeScript-guided)
            if !regTAHints.isEmpty,
               let taKernel = TypedArrayLoopOpt.matchKernel(
                   loopTopPc: loopTopPc,
                   afterPc: afterPc,
                   header: header,
                   condReg: condReg,
                   body: body,
                   consts: consts,
                   regTAHints: regTAHints,
                   liveOutAtAfterPc: liveAtPc(afterPc)
               ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = .typedArrayKernel(taKernel)
                continue
            }

            // Check Pattern 3: Object-array PIC property sum loop (`pic_4shape_200k` / `sumRows`)
            if let objLoop = matchObjArrayPropSum(
                loopTopPc: loopTopPc,
                afterPc: afterPc,
                header: header,
                condReg: condReg,
                body: body,
                consts: consts
            ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = objLoop
                continue
            }

            // Check Pattern 5: Array-element + read-only 1-arg InlineLeaf sum loop (`j1-1shape`/`2shape`/`4shape`)
            if let arrLeaf = matchArrayElemLeafSum(
                loopTopPc: loopTopPc,
                afterPc: afterPc,
                header: header,
                condReg: condReg,
                body: body,
                consts: consts,
                readOnlyLeaves: readOnlyLeaves
            ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = arrLeaf
                continue
            }

            // Check Pattern 5b: Delegating array-backed getter + 0-arg InlineLeaf method dispatch loop
            if !inlineLeavesById.isEmpty && !atoms.isEmpty,
               let delLoop = matchDelegatingArrayMethodLoop(
                   loopTopPc: loopTopPc,
                   afterPc: afterPc,
                   header: header,
                   condReg: condReg,
                   body: body,
                   atoms: atoms,
                   inlineLeavesById: inlineLeavesById,
                   propCandidates: propCandidates,
                   liveOutAtAfterPc: liveAtPc(afterPc)
               ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = .delegatingArrayMethodLoop(delLoop)
                continue
            }

            // Check Pattern 4b: Hoisted TypeScript UnboxedNumSpec call loop (direct C double call, up to 8 args + nested helpers)
            if !unboxedList.isEmpty,
               let unboxedLoop = matchHoistedUnboxedCall(
                   loopTopPc: loopTopPc,
                   afterPc: afterPc,
                   header: header,
                   condReg: condReg,
                   body: body,
                   unboxedSpecs: unboxedList
               ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = unboxedLoop
                continue
            }

            // Check Pattern 4: Hoisted read-only InlineLeaf call loop (`m-call0`/`1`/`3`/`method`)
            if let callLeaf = matchHoistedLeafCall(
                loopTopPc: loopTopPc,
                afterPc: afterPc,
                header: header,
                condReg: condReg,
                body: body,
                readOnlyLeaves: readOnlyLeaves
            ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = callLeaf
                continue
            }

            // Check Pattern 1: General pure numeric loop
            if let numLoop = matchPureNumericLoop(
                loopTopPc: loopTopPc,
                afterPc: afterPc,
                header: header,
                condReg: condReg,
                body: body
            ) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = numLoop
            }
        }
        return result
    }

    // Parse header pattern with optional MOVE aliases, GET_GLOBAL, GET_LENGTH, and LOAD_INT/LOAD_CONST limit before `LT condReg, counter, limit`
    private static func parseCountedHeader(
        _ header: [DecodedInst],
        condReg: Int,
        consts: [Double]
    ) -> (counterReg: Int, limitReg: Int, limitConst: Double?, lengthOfReg: Int?, lengthGlobalIC: UInt32?)? {
        guard let last = header.last,
              last.op == UInt32(CH_OP_LT.rawValue),
              last.a == condReg else {
            return nil
        }
        var aliases: [Int: Int] = [:]
        var constVals: [Int: Double] = [:]
        var globalICs: [Int: UInt32] = [:]
        var lengthOf: [Int: Int] = [:]
        var lengthGlobal: [Int: UInt32] = [:]
        for ins in header.dropLast() {
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                aliases[ins.a] = aliases[ins.b] ?? ins.b
                constVals.removeValue(forKey: ins.a)
                globalICs.removeValue(forKey: ins.a)
                lengthOf.removeValue(forKey: ins.a)
                lengthGlobal.removeValue(forKey: ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                constVals[ins.a] = Double(ins.sbx)
                aliases.removeValue(forKey: ins.a)
                globalICs.removeValue(forKey: ins.a)
                lengthOf.removeValue(forKey: ins.a)
                lengthGlobal.removeValue(forKey: ins.a)
            case UInt32(CH_OP_LOAD_CONST.rawValue) where ins.bx < consts.count:
                constVals[ins.a] = consts[ins.bx]
                aliases.removeValue(forKey: ins.a)
                globalICs.removeValue(forKey: ins.a)
                lengthOf.removeValue(forKey: ins.a)
                lengthGlobal.removeValue(forKey: ins.a)
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                globalICs[ins.a] = ins.extIC
                aliases.removeValue(forKey: ins.a)
                constVals.removeValue(forKey: ins.a)
                lengthOf.removeValue(forKey: ins.a)
                lengthGlobal.removeValue(forKey: ins.a)
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let src = aliases[ins.b] ?? ins.b
                if let gic = globalICs[src] {
                    lengthGlobal[ins.a] = gic
                } else {
                    lengthOf[ins.a] = src
                }
                aliases.removeValue(forKey: ins.a)
                constVals.removeValue(forKey: ins.a)
                globalICs.removeValue(forKey: ins.a)
            default:
                return nil
            }
        }
        let counterReg = aliases[last.b] ?? last.b
        if let lc = constVals[last.c] {
            return (counterReg, last.c, lc, nil, nil)
        }
        if let lgic = lengthGlobal[last.c] {
            return (counterReg, last.c, nil, nil, lgic)
        }
        if let objReg = lengthOf[last.c] {
            return (counterReg, last.c, nil, objReg, nil)
        }
        let limitReg = aliases[last.c] ?? last.c
        return (counterReg, limitReg, nil, nil, nil)
    }

    private static func matchTypedArraySum(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        consts: [Double]
    ) -> SpecializedLoop? {
        guard let (counterReg, limitReg, limitConst, lengthOfReg, lengthGlobalIC) = parseCountedHeader(header, condReg: condReg, consts: consts) else {
            return nil
        }
        // Expect last body inst to be `INC_REG counterReg` (optionally preceded by `MOVE tmp, counterReg`)
        guard let incInst = body.last,
              incInst.op == UInt32(CH_OP_INC_REG.rawValue),
              incInst.a == counterReg else {
            return nil
        }
        var core = Array(body.dropLast())
        // Strip unused postfix `MOVE tmp, counterReg` produced by `i++` in `for (...; i++)`
        if let last = core.last, last.op == UInt32(CH_OP_MOVE.rawValue), last.b == counterReg {
            core.removeLast()
        }

        // Look for optional `GET_GLOBAL arrReg` + `GET_ELEM elemReg, arrReg, counterReg` + `ADD accReg, accReg, elemReg`
        var arrGlobalIC: UInt32? = nil
        var arrReg = -1
        var elemReg = -1
        var accReg = -1

        var idx = 0
        // Allow optional MOVE of counterReg or accReg into temp regs (from binary expression emission)
        var regAlias: [Int: Int] = [:]
        var getElemSeen = false
        var addSeen = false

        while idx < core.count {
            let ins = core[idx]
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                regAlias[ins.a] = regAlias[ins.b] ?? ins.b
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                guard arrGlobalIC == nil && !getElemSeen else { return nil }
                arrGlobalIC = ins.extIC
                arrReg = ins.a
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard !getElemSeen else { return nil }
                let resolvedIdx = regAlias[ins.c] ?? ins.c
                guard resolvedIdx == counterReg else { return nil }
                let resolvedObj = regAlias[ins.b] ?? ins.b
                if arrGlobalIC != nil {
                    guard resolvedObj == arrReg else { return nil }
                } else {
                    arrReg = resolvedObj
                }
                elemReg = ins.a
                getElemSeen = true
            case UInt32(CH_OP_ADD.rawValue):
                guard getElemSeen && !addSeen else { return nil }
                let lb = regAlias[ins.b] ?? ins.b
                let rb = regAlias[ins.c] ?? ins.c
                if rb == elemReg && lb != elemReg && lb != counterReg {
                    accReg = ins.a
                    // Must accumulate back into lb (either directly `ins.a == lb` or via next MOVE)
                    if ins.a != lb {
                        if idx + 1 < core.count && core[idx + 1].op == UInt32(CH_OP_MOVE.rawValue) &&
                           core[idx + 1].a == lb && core[idx + 1].b == ins.a {
                            accReg = lb
                            idx += 1
                        } else {
                            return nil
                        }
                    }
                    addSeen = true
                } else {
                    return nil
                }
            default:
                return nil
            }
            idx += 1
        }

        guard getElemSeen && addSeen && accReg >= 0 && arrReg >= 0 && arrReg != accReg && arrReg != counterReg else {
            return nil
        }
        let limitIsArrLen: Bool
        if lengthGlobalIC != nil {
            guard arrGlobalIC != nil else { return nil }
            limitIsArrLen = true
        } else if let lreg = lengthOfReg {
            guard lreg == arrReg && arrGlobalIC == nil else { return nil }
            limitIsArrLen = true
        } else {
            limitIsArrLen = false
        }

        return .typedArraySum(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            counterReg: counterReg,
            limitReg: limitReg,
            limitConst: limitConst,
            limitIsArrLength: limitIsArrLen,
            lengthGlobalIC: lengthGlobalIC,
            accReg: accReg,
            elemReg: elemReg,
            arrReg: arrReg,
            arrGlobalIC: arrGlobalIC
        )
    }

    private static func matchObjArrayPropSum(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        consts: [Double]
    ) -> SpecializedLoop? {
        guard let (counterReg, limitReg, limitConst, lengthOfReg, lengthGlobalIC) = parseCountedHeader(header, condReg: condReg, consts: consts),
              lengthOfReg == nil && lengthGlobalIC == nil else {
            return nil
        }
        guard let incInst = body.last,
              incInst.op == UInt32(CH_OP_INC_REG.rawValue),
              incInst.a == counterReg else {
            return nil
        }
        var core = Array(body.dropLast())
        if let last = core.last, last.op == UInt32(CH_OP_MOVE.rawValue), last.b == counterReg {
            core.removeLast()
        }

        // Recognize:
        //   [optional GET_GLOBAL arrReg]
        //   [optional LOAD_INT maskReg, K ; BIT_AND idxReg, counterReg, maskReg]
        //   GET_ELEM elemReg, arrReg, idxReg
        //   1..2 GET_PROP pReg, elemReg, (atom, ic) + ADD into accReg
        var regAlias: [Int: Int] = [:]
        var constInts: [Int: Int] = [:]
        var arrGlobalIC: UInt32? = nil
        var arrReg = -1
        var maskConst: UInt32? = nil
        var maskedIdxReg: Int? = nil
        var elemReg = -1
        var propICs: [(icIdx: UInt32, dstReg: Int)] = []
        var propRegs: Set<Int> = []
        var accReg = -1

        var idx = 0
        while idx < core.count {
            let ins = core[idx]
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                regAlias[ins.a] = regAlias[ins.b] ?? ins.b
            case UInt32(CH_OP_LOAD_INT.rawValue):
                constInts[ins.a] = ins.sbx
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                guard arrGlobalIC == nil && elemReg < 0 else { return nil }
                arrGlobalIC = ins.extIC
                arrReg = ins.a
            case UInt32(CH_OP_BIT_AND.rawValue):
                let lb = regAlias[ins.b] ?? ins.b
                if lb == counterReg, let m = constInts[ins.c], m >= 0 {
                    maskConst = UInt32(m)
                    maskedIdxReg = ins.a
                } else {
                    return nil
                }
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard elemReg < 0 else { return nil }
                let resolvedIdx = regAlias[ins.c] ?? ins.c
                if let mReg = maskedIdxReg {
                    guard resolvedIdx == mReg else { return nil }
                } else {
                    guard resolvedIdx == counterReg else { return nil }
                }
                let resolvedObj = regAlias[ins.b] ?? ins.b
                if arrGlobalIC != nil {
                    guard resolvedObj == arrReg else { return nil }
                } else {
                    arrReg = resolvedObj
                }
                elemReg = ins.a
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard elemReg >= 0 else { return nil }
                let resolvedObj = regAlias[ins.b] ?? ins.b
                guard resolvedObj == elemReg else { return nil }
                propICs.append((icIdx: ins.extIC, dstReg: ins.a))
                propRegs.insert(ins.a)
            case UInt32(CH_OP_ADD.rawValue):
                let lb = regAlias[ins.b] ?? ins.b
                let rb = regAlias[ins.c] ?? ins.c
                if propRegs.contains(rb) {
                    if accReg < 0 {
                        accReg = lb
                    } else if lb != accReg && ins.b != accReg {
                        // Allow chained `s = (s + r.x) + r.y` where lb is previous ADD result
                        if !propRegs.contains(lb) && lb != accReg {
                            // ok if lb was previous ADD dst
                        }
                    }
                    // If next op moves result into accReg, accept
                    if ins.a != accReg && idx + 1 < core.count &&
                       core[idx + 1].op == UInt32(CH_OP_MOVE.rawValue) &&
                       core[idx + 1].b == ins.a && core[idx + 1].a == accReg {
                        idx += 1
                    } else if ins.a != accReg {
                        regAlias[ins.a] = accReg
                    }
                } else {
                    return nil
                }
            default:
                return nil
            }
            idx += 1
        }

        guard elemReg >= 0 && !propICs.isEmpty && propICs.count <= 2 && accReg >= 0 else {
            return nil
        }

        return .objArrayPropSum(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            counterReg: counterReg,
            limitReg: limitConst == nil ? limitReg : nil,
            limitConst: limitConst,
            accReg: accReg,
            arrReg: arrReg,
            arrGlobalIC: arrGlobalIC,
            maskConst: maskConst,
            propICs: propICs
        )
    }

    private static func isPureNumericOp(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
             UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
             UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
             UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
             UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
             UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_INC_REG.rawValue):
            return true
        default:
            return false
        }
    }

    private static func matchPureNumericLoop(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst]
    ) -> SpecializedLoop? {
        guard let lastHdr = header.last,
              (lastHdr.op == UInt32(CH_OP_LT.rawValue) || lastHdr.op == UInt32(CH_OP_LE.rawValue) ||
               lastHdr.op == UInt32(CH_OP_GT.rawValue) || lastHdr.op == UInt32(CH_OP_GE.rawValue)),
              lastHdr.a == condReg else {
            return nil
        }
        for ins in header.dropLast() {
            if !isPureNumericOp(ins.op) { return nil }
        }
        for ins in body {
            if !isPureNumericOp(ins.op) { return nil }
        }

        // Compute registers read before being written (live-in) and all written registers
        var written: Set<Int> = []
        var liveIn: Set<Int> = []
        func markRead(_ r: Int) { if !written.contains(r) { liveIn.insert(r) } }
        func markWrite(_ r: Int) { written.insert(r) }

        for ins in header + body {
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue):
                markWrite(ins.a)
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue):
                markRead(ins.b); markWrite(ins.a)
            case UInt32(CH_OP_INC_REG.rawValue):
                markRead(ins.a); markWrite(ins.a)
            default:
                markRead(ins.b); markRead(ins.c); markWrite(ins.a)
            }
        }
        // Exclude condReg from written-back regs (it's a boolean in JS, not a double)
        written.remove(condReg)
        liveIn.remove(condReg)

        return .pureNumeric(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            headerInsts: header,
            condReg: condReg,
            bodyInsts: body,
            liveInRegs: liveIn.sorted(),
            writtenRegs: written.sorted()
        )
    }

    // Pattern 4: Counted numeric loop with 1 loop-invariant read-only InlineLeaf CALL or CALL_METHOD
    private static func matchHoistedLeafCall(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        readOnlyLeaves: [InlineLeafSpec]
    ) -> SpecializedLoop? {
        guard !readOnlyLeaves.isEmpty else { return nil }
        guard let lastHdr = header.last,
              (lastHdr.op == UInt32(CH_OP_LT.rawValue) || lastHdr.op == UInt32(CH_OP_LE.rawValue) ||
               lastHdr.op == UInt32(CH_OP_GT.rawValue) || lastHdr.op == UInt32(CH_OP_GE.rawValue)),
              lastHdr.a == condReg else {
            return nil
        }
        for ins in header.dropLast() {
            if !isPureNumericOp(ins.op) { return nil }
        }

        // Find the single CALL or CALL_METHOD in body
        var callIdx: Int? = nil
        var globalDef: (idx: Int, reg: Int, ic: UInt32)? = nil
        for (i, ins) in body.enumerated() {
            if ins.op == UInt32(CH_OP_CALL.rawValue) || ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                guard callIdx == nil else { return nil }
                callIdx = i
            } else if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                guard globalDef == nil && callIdx == nil else { return nil }
                globalDef = (i, ins.a, ins.extIC)
            } else if !isPureNumericOp(ins.op) {
                return nil
            }
        }
        guard let cIdx = callIdx else { return nil }
        let callInst = body[cIdx]
        let candidates = readOnlyLeaves.filter { $0.numParams == callInst.c }
        guard !candidates.isEmpty else { return nil }

        // If there was a GET_GLOBAL, it must define callInst.b and no other op before call may overwrite callInst.b
        var calleeGlobalIC: UInt32? = nil
        var preCall: [DecodedInst] = []
        for (i, ins) in body[0..<cIdx].enumerated() {
            if let gd = globalDef, i == gd.idx {
                guard gd.reg == callInst.b else { return nil }
                calleeGlobalIC = gd.ic
                continue
            }
            // Ensure callee reg isn't overwritten or read as numeric before the call
            if ins.a == callInst.b { return nil }
            preCall.append(ins)
        }
        let postCall = Array(body[(cIdx + 1)...])
        // Ensure callee reg isn't modified after the call if it was a live-in reg
        if calleeGlobalIC == nil {
            for ins in Array(header.dropLast()) + postCall {
                if ins.a == callInst.b { return nil }
            }
        }

        // Compute numeric live-in and written regs; also ensure NO live-in reg is mutated before CALL (for exact deopt!)
        var written: Set<Int> = []
        var liveIn: Set<Int> = []
        var writtenBeforeCall: Set<Int> = []
        func markRead(_ r: Int) { if !written.contains(r) { liveIn.insert(r) } }
        func markWrite(_ r: Int, beforeCall: Bool) {
            written.insert(r)
            if beforeCall { writtenBeforeCall.insert(r) }
        }

        func scanNum(_ ins: DecodedInst, beforeCall: Bool) {
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue):
                markWrite(ins.a, beforeCall: beforeCall)
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue):
                markRead(ins.b); markWrite(ins.a, beforeCall: beforeCall)
            case UInt32(CH_OP_INC_REG.rawValue):
                markRead(ins.a); markWrite(ins.a, beforeCall: beforeCall)
            default:
                markRead(ins.b); markRead(ins.c); markWrite(ins.a, beforeCall: beforeCall)
            }
        }

        for ins in header { scanNum(ins, beforeCall: true) }
        for ins in preCall { scanNum(ins, beforeCall: true) }
        // Call reads numeric args callInst.b + 1 ..< callInst.b + 1 + callInst.c and writes callInst.a
        for k in 0..<callInst.c { markRead(callInst.b + 1 + k) }
        markWrite(callInst.a, beforeCall: false)
        for ins in postCall { scanNum(ins, beforeCall: false) }

        written.remove(condReg)
        liveIn.remove(condReg)
        if calleeGlobalIC != nil {
            // The specialized loop reads the callee once, before the loop, from the GET_GLOBAL IC, so
            // the callee register can also hold a number in the header (for example, the loop bound
            // when the register allocator reuses it): a separate live range, kept in `written`, that
            // the header writes before it reads it. Between the GET_GLOBAL and the next header the
            // register holds the callee, so no numeric instruction there may read or write it, and
            // the call must not put its result in it.
            let calleeReg = callInst.b
            func numericReads(_ ins: DecodedInst) -> [Int] {
                switch ins.op {
                case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue): return []
                case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue): return [ins.b]
                case UInt32(CH_OP_INC_REG.rawValue): return [ins.a]
                default: return [ins.b, ins.c]
                }
            }
            if callInst.a == calleeReg { return nil }
            for ins in preCall + postCall where ins.a == calleeReg || numericReads(ins).contains(calleeReg) {
                return nil
            }
            var headerWrote = false
            for ins in header {
                if !headerWrote && numericReads(ins).contains(calleeReg) { return nil }
                if ins.a == calleeReg { headerWrote = true }
            }
            liveIn.remove(calleeReg)
            if !headerWrote { written.remove(calleeReg) }
        } else if written.contains(callInst.b) {
            return nil
        }
        // Soundness check for exact deopt: no live-in numeric reg may be clobbered before the call!
        if !liveIn.isDisjoint(with: writtenBeforeCall) { return nil }
        // Ensure calleeReg isn't also used as a numeric reg
        if liveIn.contains(callInst.b) { return nil }

        return .hoistedLeafCall(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            headerInsts: header,
            condReg: condReg,
            preCallInsts: preCall,
            callInst: callInst,
            postCallInsts: postCall,
            calleeGlobalIC: calleeGlobalIC,
            liveInNumericRegs: liveIn.sorted(),
            writtenNumericRegs: written.sorted(),
            candidateLeaves: candidates
        )
    }

    // Pattern 4b: Hoisted TypeScript UnboxedNumSpec call loop
    private static func matchHoistedUnboxedCall(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        unboxedSpecs: [UnboxedNumSpec]
    ) -> SpecializedLoop? {
        guard !unboxedSpecs.isEmpty else { return nil }
        guard let lastHdr = header.last,
              (lastHdr.op == UInt32(CH_OP_LT.rawValue) || lastHdr.op == UInt32(CH_OP_LE.rawValue) ||
               lastHdr.op == UInt32(CH_OP_GT.rawValue) || lastHdr.op == UInt32(CH_OP_GE.rawValue)),
              lastHdr.a == condReg else {
            return nil
        }
        for ins in header.dropLast() {
            if !isPureNumericOp(ins.op) { return nil }
        }

        var callIdx: Int? = nil
        var globalDef: (idx: Int, reg: Int, ic: UInt32)? = nil
        for (i, ins) in body.enumerated() {
            if ins.op == UInt32(CH_OP_CALL.rawValue) || ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                guard callIdx == nil else { return nil }
                callIdx = i
            } else if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                guard globalDef == nil && callIdx == nil else { return nil }
                globalDef = (i, ins.a, ins.extIC)
            } else if !isPureNumericOp(ins.op) {
                return nil
            }
        }
        guard let cIdx = callIdx else { return nil }
        let callInst = body[cIdx]
        let candidates = unboxedSpecs.filter { $0.numParams == callInst.c }
        guard !candidates.isEmpty && candidates.count <= 16 else { return nil }

        var calleeGlobalIC: UInt32? = nil
        var preCall: [DecodedInst] = []
        for (i, ins) in body[0..<cIdx].enumerated() {
            if let gd = globalDef, i == gd.idx {
                guard gd.reg == callInst.b else { return nil }
                calleeGlobalIC = gd.ic
                continue
            }
            if ins.a == callInst.b { return nil }
            preCall.append(ins)
        }
        let postCall = Array(body[(cIdx + 1)...])
        if calleeGlobalIC == nil {
            for ins in Array(header.dropLast()) + postCall {
                if ins.a == callInst.b { return nil }
            }
        }

        var written: Set<Int> = []
        var liveIn: Set<Int> = []
        var writtenBeforeCall: Set<Int> = []
        func markRead(_ r: Int) { if !written.contains(r) { liveIn.insert(r) } }
        func markWrite(_ r: Int, beforeCall: Bool) {
            written.insert(r)
            if beforeCall { writtenBeforeCall.insert(r) }
        }
        func scanNum(_ ins: DecodedInst, beforeCall: Bool) {
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue):
                markWrite(ins.a, beforeCall: beforeCall)
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue):
                markRead(ins.b); markWrite(ins.a, beforeCall: beforeCall)
            case UInt32(CH_OP_INC_REG.rawValue):
                markRead(ins.a); markWrite(ins.a, beforeCall: beforeCall)
            default:
                markRead(ins.b); markRead(ins.c); markWrite(ins.a, beforeCall: beforeCall)
            }
        }

        for ins in header { scanNum(ins, beforeCall: true) }
        for ins in preCall { scanNum(ins, beforeCall: true) }
        for k in 0..<callInst.c { markRead(callInst.b + 1 + k) }
        markWrite(callInst.a, beforeCall: false)
        for ins in postCall { scanNum(ins, beforeCall: false) }

        written.remove(condReg)
        liveIn.remove(condReg)
        if calleeGlobalIC != nil {
            let calleeReg = callInst.b
            func numericReads(_ ins: DecodedInst) -> [Int] {
                switch ins.op {
                case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue): return []
                case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue): return [ins.b]
                case UInt32(CH_OP_INC_REG.rawValue): return [ins.a]
                default: return [ins.b, ins.c]
                }
            }
            if callInst.a == calleeReg { return nil }
            for ins in preCall + postCall where ins.a == calleeReg || numericReads(ins).contains(calleeReg) {
                return nil
            }
            var headerWrote = false
            for ins in header {
                if !headerWrote && numericReads(ins).contains(calleeReg) { return nil }
                if ins.a == calleeReg { headerWrote = true }
            }
            liveIn.remove(calleeReg)
            if !headerWrote { written.remove(calleeReg) }
        } else if written.contains(callInst.b) {
            return nil
        }
        if !liveIn.isDisjoint(with: writtenBeforeCall) { return nil }
        if liveIn.contains(callInst.b) { return nil }

        return .hoistedUnboxedCall(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            headerInsts: header,
            condReg: condReg,
            preCallInsts: preCall,
            callInst: callInst,
            postCallInsts: postCall,
            calleeGlobalIC: calleeGlobalIC,
            liveInNumericRegs: liveIn.sorted(),
            writtenNumericRegs: written.sorted(),
            candidateSpecs: candidates
        )
    }

    // Pattern 5: Counted loop accumulating `leaf(arr[i])` over an object array (`j1-1shape`/`2shape`/`4shape`)
    private static func matchArrayElemLeafSum(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        consts: [Double],
        readOnlyLeaves: [InlineLeafSpec]
    ) -> SpecializedLoop? {
        let candidates = readOnlyLeaves.filter { $0.numParams == 1 }
        guard !candidates.isEmpty else { return nil }
        guard let (counterReg, limitReg, limitConst, lengthOfReg, lengthGlobalIC) = parseCountedHeader(header, condReg: condReg, consts: consts) else {
            return nil
        }
        guard let incInst = body.last,
              incInst.op == UInt32(CH_OP_INC_REG.rawValue),
              incInst.a == counterReg else {
            return nil
        }
        var core = Array(body.dropLast())
        if let last = core.last, last.op == UInt32(CH_OP_MOVE.rawValue), last.b == counterReg {
            core.removeLast()
        }

        // Recognize:
        //   [optional GET_GLOBAL fnReg]
        //   [optional GET_GLOBAL arrReg]
        //   GET_ELEM elemReg, arrReg, counterReg  (where elemReg == fnReg + 1, or moved into fnReg + 1)
        //   CALL resReg, fnReg, 1
        //   ADD accReg, accReg, resReg [optional MOVE accReg, res]
        var regAlias: [Int: Int] = [:]
        var globalICs: [Int: UInt32] = [:]
        var arrReg = -1
        var arrGlobalIC: UInt32? = nil
        var elemReg = -1
        var fnReg = -1
        var fnGlobalIC: UInt32? = nil
        var callResReg = -1
        var accReg = -1

        var idx = 0
        while idx < core.count {
            let ins = core[idx]
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                regAlias[ins.a] = regAlias[ins.b] ?? ins.b
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                globalICs[ins.a] = ins.extIC
                regAlias.removeValue(forKey: ins.a)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard elemReg < 0 else { return nil }
                let idxR = regAlias[ins.c] ?? ins.c
                guard idxR == counterReg else { return nil }
                let objR = regAlias[ins.b] ?? ins.b
                arrReg = objR
                arrGlobalIC = globalICs[objR]
                elemReg = ins.a
                regAlias.removeValue(forKey: ins.a)
            case UInt32(CH_OP_CALL.rawValue):
                guard elemReg >= 0 && callResReg < 0 && ins.c == 1 else { return nil }
                let argSrc = regAlias[ins.b + 1] ?? (ins.b + 1)
                guard argSrc == elemReg else { return nil }
                let fSrc = regAlias[ins.b] ?? ins.b
                fnReg = fSrc
                fnGlobalIC = globalICs[fSrc]
                callResReg = ins.a
                regAlias.removeValue(forKey: ins.a)
            case UInt32(CH_OP_ADD.rawValue):
                guard callResReg >= 0 && accReg < 0 else { return nil }
                let lb = regAlias[ins.b] ?? ins.b
                let rb = regAlias[ins.c] ?? ins.c
                guard rb == callResReg && lb != callResReg && lb != counterReg else { return nil }
                accReg = ins.a
                if ins.a != lb {
                    if idx + 1 < core.count && core[idx + 1].op == UInt32(CH_OP_MOVE.rawValue) &&
                       core[idx + 1].a == lb && core[idx + 1].b == ins.a {
                        accReg = lb
                        idx += 1
                    } else {
                        return nil
                    }
                }
            default:
                return nil
            }
            idx += 1
        }

        guard elemReg >= 0 && callResReg >= 0 && accReg >= 0 && arrReg >= 0 && fnReg >= 0 else { return nil }
        let limitIsArrLen: Bool
        if let lgic = lengthGlobalIC {
            guard arrGlobalIC != nil else { return nil }
            // Check both global ICs resolve to the same object at runtime (we guard `_lenArrV == _arrV`!)
            let _ = lgic
            limitIsArrLen = true
        } else if let lreg = lengthOfReg {
            guard lreg == arrReg && arrGlobalIC == nil else { return nil }
            limitIsArrLen = true
        } else {
            limitIsArrLen = false
        }

        return .arrayElemLeafSum(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            counterReg: counterReg,
            limitReg: limitReg,
            limitConst: limitConst,
            limitIsArrLength: limitIsArrLen,
            lengthGlobalIC: lengthGlobalIC,
            accReg: accReg,
            arrReg: arrReg,
            arrGlobalIC: arrGlobalIC,
            fnReg: fnReg,
            fnGlobalIC: fnGlobalIC,
            candidateLeaves: candidates
        )
    }

    /// Analyze whether a 1-arg read-only `InlineLeafSpec` is a straight-line single-object numeric
    /// property computation (e.g. `dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }`), enabling
    /// fused-shape dispatch (1 shape check per object instead of 1 PIC search per property read).
    private struct FusedPropLeaf {
        let propICs: [UInt32]              // deduplicated by extAtom: 1 PIC per distinct property name on r0
        let instToPropIdx: [Int: Int]      // inst.pc -> index into deduplicated propICs
        let insts: [DecodedInst]
        let numRegs: Int
        let canUseSmiInt64: Bool           // true if straight-line ADD/SUB/MUL/NEG/LOAD_INT/GET_PROP with <= 4 MULs
    }

    private static func analyzeFusedPropLeaf(_ spec: InlineLeafSpec) -> FusedPropLeaf? {
        guard spec.numParams == 1 && !spec.allocates else { return nil }
        var r0Aliases: Set<Int> = [0]
        var undefRegs: Set<Int> = []
        var propICs: [UInt32] = []
        var atomToPropIdx: [UInt32: Int] = [:]
        var instToProp: [Int: Int] = [:]
        var liveInsts: [DecodedInst] = []
        var hasRet = false
        var smiInt64Ok = true
        var mulCount = 0

        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                // Compiler emits unused local/return-slot `LOAD_IMM rK, undefined` at entry; track & skip unless read
                undefRegs.insert(ins.a)
                r0Aliases.remove(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                guard !undefRegs.contains(ins.b) else { return nil }
                undefRegs.remove(ins.a)
                if r0Aliases.contains(ins.b) { r0Aliases.insert(ins.a) } else { r0Aliases.remove(ins.a) }
                liveInsts.append(ins)
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard r0Aliases.contains(ins.b) else { return nil }
                undefRegs.remove(ins.a)
                // Deduplicate identical property reads on r0 (e.g. o.x read twice in dot(o))
                if let existing = atomToPropIdx[ins.extAtom] {
                    instToProp[ins.pc] = existing
                } else {
                    let idx = propICs.count
                    atomToPropIdx[ins.extAtom] = idx
                    propICs.append(ins.extIC)
                    instToProp[ins.pc] = idx
                }
                r0Aliases.remove(ins.a)
                liveInsts.append(ins)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                liveInsts.append(ins)
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                smiInt64Ok = false
                liveInsts.append(ins)
            case UInt32(CH_OP_NEG.rawValue):
                guard !undefRegs.contains(ins.b) else { return nil }
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                liveInsts.append(ins)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                liveInsts.append(ins)
            case UInt32(CH_OP_MUL.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                mulCount += 1
                liveInsts.append(ins)
            case UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                undefRegs.remove(ins.a)
                r0Aliases.remove(ins.a)
                smiInt64Ok = false
                liveInsts.append(ins)
            case UInt32(CH_OP_RET.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                liveInsts.append(ins)
                hasRet = true
            default:
                return nil
            }
            if hasRet { break }
        }
        guard hasRet && !propICs.isEmpty && propICs.count <= 8 else { return nil }
        return FusedPropLeaf(
            propICs: propICs,
            instToPropIdx: instToProp,
            insts: liveInsts,
            numRegs: spec.numRegs,
            canUseSmiInt64: smiInt64Ok && mulCount <= 4
        )
    }

    /// Analyze whether a read-only `InlineLeafSpec` is a straight-line exact-int64 computation
    /// (stopping at first `RET`), enabling NEON-vectorizable `int64_t` hoisted call loops.
    private static func analyzeInt64Leaf(_ spec: InlineLeafSpec) -> (insts: [DecodedInst], retReg: Int)? {
        guard !spec.allocates else { return nil }
        var undefRegs: Set<Int> = []
        var live: [DecodedInst] = []
        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                undefRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                undefRegs.remove(ins.a)
                live.append(ins)
            case UInt32(CH_OP_MOVE.rawValue):
                guard !undefRegs.contains(ins.b) else { return nil }
                undefRegs.remove(ins.a)
                live.append(ins)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue):
                guard !undefRegs.contains(ins.b) && !undefRegs.contains(ins.c) else { return nil }
                undefRegs.remove(ins.a)
                live.append(ins)
            case UInt32(CH_OP_RET.rawValue):
                guard !undefRegs.contains(ins.a) else { return nil }
                return (live, ins.a)
            default:
                return nil
            }
        }
        return nil
    }

    // MARK: - C11 Emission for Specialized Loops

    static func emitSpecializedLoop(_ loop: SpecializedLoop, curFnId: Int, prefix: String, fnConsts: [Double] = [], into out: inout String) {
        switch loop {
        case .pureNumeric(let topPc, let afterPc, let header, let condReg, let body, let liveIn, let written):
            let allRegs = Array(Set(liveIn + written + [condReg])).sorted()
            var condCheck = "!vm->hasFuelLimit"
            for r in liveIn { condCheck += " && ch_is_number(r\(r))" }

            // Check if the entire loop uses only exact integer-safe ops (`LOAD_INT`, `LOAD_CONST`, `MOVE`, `ADD`, `SUB`, `BIT_*`, `INC_REG`, `LT`)
            // so we can run in 64-bit integer registers when inputs are exact int32s (enables Clang NEON vectorization!).
            let canUseInt64 = (Array(header.dropLast()) + body).allSatisfy { ins in
                switch ins.op {
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                     UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue):
                    return true
                default:
                    return false
                }
            } && header.last?.op == UInt32(CH_OP_LT.rawValue)

            // Detect loop-carried bitwise+add loops (e.g. `h = (h ^ (i & 255)) + ...`):
            // keeping a live-in written non-counter accumulator in `int32_t` with `__builtin_add_overflow`
            // eliminates ARM64 `sxtw` sign-extension on the loop-carried dependency chain (2 cycles vs 4 cycles),
            // while leaving pure reduction loops like `s += i & 1` on the NEON-vectorizable `int64_t` path.
            let canUseInt32Ops = (Array(header.dropLast()) + body).allSatisfy { ins in
                switch ins.op {
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                     UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue):
                    return true
                default:
                    return false
                }
            } && header.last?.op == UInt32(CH_OP_LT.rawValue)

            let liveInWritten = liveIn.filter { written.contains($0) }
            let preferInt32Bitwise: Bool = {
                guard canUseInt32Ops, let cmp = header.last else { return false }
                let counterReg = cmp.b
                let stateRegs = Set(liveInWritten.filter { $0 != counterReg })
                guard !stateRegs.isEmpty else { return false }
                var aliases: [Int: Int] = [:]
                for ins in body {
                    switch ins.op {
                    case UInt32(CH_OP_MOVE.rawValue):
                        aliases[ins.a] = aliases[ins.b] ?? ins.b
                    case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                         UInt32(CH_OP_SHR.rawValue):
                        let rb = aliases[ins.b] ?? ins.b
                        let rc = aliases[ins.c] ?? ins.c
                        if stateRegs.contains(rb) || stateRegs.contains(rc) { return true }
                        aliases.removeValue(forKey: ins.a)
                    default:
                        aliases.removeValue(forKey: ins.a)
                    }
                }
                return false
            }()

            out += "    /* Specialized unboxed numeric loop @pc \(topPc) */\n"
            out += "    if (__builtin_expect(\(condCheck), 1)) {\n"
            if preferInt32Bitwise {
                var int32Check = "1"
                for r in liveIn {
                    out += "        double _in32_\(r) = ch_u64_to_f64(r\(r));\n"
                    int32Check += " && r\(r) != UINT64_C(0x8000000000000000) && _in32_\(r) >= -2147483648.0 && _in32_\(r) <= 2147483647.0 && (double)(int32_t)_in32_\(r) == _in32_\(r)"
                }
                for ins in Array(header.dropLast()) + body where ins.op == UInt32(CH_OP_LOAD_CONST.rawValue) {
                    int32Check += " && consts[\(ins.bx)] >= -2147483648.0 && consts[\(ins.bx)] <= 2147483647.0 && (double)(int32_t)consts[\(ins.bx)] == consts[\(ins.bx)]"
                }
                out += "        if (__builtin_expect(\(int32Check), 1)) {\n"
                for r in allRegs {
                    if liveIn.contains(r) {
                        out += "            int32_t _k\(r) = (int32_t)_in32_\(r);\n"
                    } else {
                        out += "            int32_t _k\(r) = 0;\n"
                    }
                }
                for r in liveInWritten {
                    out += "            int32_t _sv\(r) = _k\(r);\n"
                }
                out += "            int _ovf = 0;\n"
                out += "            for (;;) {\n"
                for r in liveInWritten {
                    out += "                _sv\(r) = _k\(r);\n"
                }
                for ins in header.dropLast() {
                    emitUnboxedInt32Inst(ins, fnConsts: fnConsts, into: &out, indent: "                ")
                }
                let cmp = header.last!
                out += "                if (!(_k\(cmp.b) < _k\(cmp.c))) break;\n"
                for ins in body {
                    emitUnboxedInt32Inst(ins, fnConsts: fnConsts, into: &out, indent: "                ")
                }
                out += "            }\n"
                out += "            if (__builtin_expect(!_ovf, 1)) {\n"
                for r in written {
                    out += "                r\(r) = ch_f64_to_u64((double)_k\(r));\n"
                }
                out += "                r\(condReg) = CH_ETAG_FALSE;\n"
                out += "                goto L_pc_\(afterPc);\n"
                out += "            }\n"
                for r in liveInWritten {
                    out += "            r\(r) = ch_f64_to_u64((double)_sv\(r));\n"
                }
                out += "        }\n"
            } else if canUseInt64 {
                // Fast int64 path when all live-in values are exact int32s and loop bound fits safely in 53-bit double precision
                var intCheck = "1"
                for r in liveIn {
                    out += "        double _in\(r) = ch_u64_to_f64(r\(r));\n"
                    intCheck += " && _in\(r) >= -2147483648.0 && _in\(r) <= 2147483647.0 && (double)(int32_t)_in\(r) == _in\(r)"
                }
                // Check any LOAD_CONST in header/body are also exact int32s <= 100_000_000 (safe from int64/double precision drift)
                for ins in Array(header.dropLast()) + body where ins.op == UInt32(CH_OP_LOAD_CONST.rawValue) {
                    intCheck += " && consts[\(ins.bx)] >= -100000000.0 && consts[\(ins.bx)] <= 100000000.0 && (double)(int32_t)consts[\(ins.bx)] == consts[\(ins.bx)]"
                }
                out += "        if (__builtin_expect(\(intCheck), 1)) {\n"
                for r in allRegs {
                    if liveIn.contains(r) {
                        out += "            int64_t _i\(r) = (int64_t)(int32_t)_in\(r);\n"
                    } else {
                        out += "            int64_t _i\(r) = 0;\n"
                    }
                }
                out += "            for (;;) {\n"
                for ins in header.dropLast() {
                    emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: "                ")
                }
                let cmp = header.last!
                out += "                if (!(_i\(cmp.b) < _i\(cmp.c))) break;\n"
                for ins in body {
                    emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: "                ")
                }
                out += "            }\n"
                for r in written {
                    out += "            r\(r) = ch_f64_to_u64((double)_i\(r));\n"
                }
                out += "            r\(condReg) = CH_ETAG_FALSE;\n"
                out += "            goto L_pc_\(afterPc);\n"
                out += "        }\n"
            }

            for r in allRegs {
                if liveIn.contains(r) {
                    out += "        double _d\(r) = ch_u64_to_f64(r\(r));\n"
                } else {
                    out += "        double _d\(r) = 0.0;\n"
                }
            }
            out += "        for (;;) {\n"
            for ins in header.dropLast() {
                emitUnboxedNumericInst(ins, into: &out, indent: "            ")
            }
            let cmp = header.last!
            let cmpOp: String = switch cmp.op {
            case UInt32(CH_OP_LT.rawValue): "<"
            case UInt32(CH_OP_LE.rawValue): "<="
            case UInt32(CH_OP_GT.rawValue): ">"
            default: ">="
            }
            out += "            if (!(_d\(cmp.b) \(cmpOp) _d\(cmp.c))) break;\n"
            for ins in body {
                emitUnboxedNumericInst(ins, into: &out, indent: "            ")
            }
            out += "        }\n"
            for r in written {
                out += "        r\(r) = ch_f64_to_u64(_d\(r));\n"
            }
            out += "        r\(condReg) = CH_ETAG_FALSE;\n"
            out += "        goto L_pc_\(afterPc);\n"
            out += "    }\n"

        case .typedArraySum(let topPc, let afterPc, let counterReg, let limitReg, let limitConst, let limitIsArrLength, let lengthGlobalIC, let accReg, _, let arrReg, let arrGlobalIC):
            out += "    /* Specialized vectorizable TypedArray/PackedDouble sum loop @pc \(topPc) */\n"
            let needLimitRegCheck = (limitConst == nil && !limitIsArrLength)
            out += "    if (__builtin_expect(!vm->hasFuelLimit && ch_is_number(r\(counterReg)) && ch_is_number(r\(accReg))\(needLimitRegCheck ? " && ch_is_number(r\(limitReg))" : ""), 1)) {\n"
            if let gIC = arrGlobalIC {
                out += "        uint64_t _arrV = CH_ETAG_UNDEFINED;\n"
                if let lgic = lengthGlobalIC {
                    out += "        uint64_t _lenArrV = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(gIC)], &_arrV) && ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(lgic)], &_lenArrV) && _lenArrV == _arrV && ch_is_object(_arrV), 1)) {\n"
                } else {
                    out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(gIC)], &_arrV) && ch_is_object(_arrV), 1)) {\n"
                }
            } else {
                out += "        uint64_t _arrV = r\(arrReg);\n"
                out += "        if (__builtin_expect(ch_is_object(_arrV), 1)) {\n"
            }
            out += "            uint32_t _off = ch_as_ptr(_arrV);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _off, sizeof(_hdr));\n"
            out += "            double _di = ch_u64_to_f64(r\(counterReg));\n"
            let limitExpr: String = if limitIsArrLength {
                "(double)_hdr.extra"
            } else if let lc = limitConst {
                String(lc)
            } else {
                "ch_u64_to_f64(r\(limitReg))"
            }
            out += "            double _dn = \(limitExpr);\n"
            out += "            if (_di >= 0.0 && _dn >= _di && _dn <= 2147483647.0 && (double)(uint32_t)_di == _di && (double)(uint32_t)_dn == _dn) {\n"
            out += "                uint32_t _start = (uint32_t)_di, _end = (uint32_t)_dn;\n"
            let taAutoCheck = limitIsArrLength ? " && (_hdr.flags & CH_FLAG_VIEW_AUTO_LEN) == 0" : ""
            out += "                if (_hdr.kind == CH_CELL_TYPED_ARRAY && _hdr.aux == CH_TA_UINT8\(taAutoCheck) && _end <= ch_typed_array_live_len(cage, _off)) {\n"
            out += "                    ChTypedArrayCell _ta; memcpy(&_ta, cage + _off, sizeof(_ta));\n"
            out += "                    ChArrayBufferCell _ab; memcpy(&_ab, cage + _ta.buffer, sizeof(_ab));\n"
            out += "                    if (!(_ab.header.flags & CH_FLAG_DETACHED) && _ab.data != NULL) {\n"
            out += "                        const uint8_t * __restrict _p = _ab.data + _ta.byteOffset;\n"
            out += "                        uint64_t _isum = 0;\n"
            out += "                        uint32_t _i = _start;\n"
            out += "                        while (_i < _end) {\n"
            out += "                            uint32_t _chunk = _end - _i;\n"
            out += "                            if (_chunk > 4096u) _chunk = 4096u;\n"
            out += "                            uint32_t _csum = 0;\n"
            out += "                            const uint8_t * __restrict _cp = _p + _i;\n"
            out += "                            for (uint32_t _j = 0; _j < _chunk; _j++) _csum += _cp[_j];\n"
            out += "                            _isum += (uint64_t)_csum;\n"
            out += "                            _i += _chunk;\n"
            out += "                        }\n"
            out += "                        r\(accReg) = ch_f64_to_u64(ch_u64_to_f64(r\(accReg)) + (double)_isum);\n"
            out += "                        r\(counterReg) = ch_f64_to_u64((double)_end);\n"
            out += "                        goto L_pc_\(afterPc);\n"
            out += "                    }\n"
            out += "                } else if (_hdr.kind == CH_CELL_ARRAY && (_hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 && _hdr.aux == CH_ELEM_PACKED_DOUBLE && _end <= _hdr.extra) {\n"
            out += "                    ChArrayCell _ac; memcpy(&_ac, cage + _off, sizeof(_ac));\n"
            out += "                    if (_ac.storage != 0) {\n"
            out += "                        uint32_t _dlen; memcpy(&_dlen, cage + _ac.storage + offsetof(ChDoubleArrayCell, len), 4);\n"
            out += "                        if (_end <= _dlen) {\n"
            out += "                            const double * __restrict _p = (const double *)(cage + _ac.storage + sizeof(ChDoubleArrayCell));\n"
            out += "                            double _dsum = ch_u64_to_f64(r\(accReg));\n"
            out += "                            for (uint32_t _i = _start; _i < _end; _i++) _dsum += _p[_i];\n"
            out += "                            r\(accReg) = ch_f64_to_u64(_dsum);\n"
            out += "                            r\(counterReg) = ch_f64_to_u64((double)_end);\n"
            out += "                            goto L_pc_\(afterPc);\n"
            out += "                        }\n"
            out += "                    }\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            out += "    }\n"

        case .objArrayPropSum(let topPc, let afterPc, let counterReg, let limitReg, let limitConst, let accReg, let arrReg, let arrGlobalIC, let maskConst, let propICs):
            out += "    /* Specialized hoisted object-array PIC loop @pc \(topPc) */\n"
            out += "    if (__builtin_expect(!vm->hasFuelLimit && ch_is_number(r\(counterReg)) && ch_is_number(r\(accReg))\(limitReg != nil ? " && ch_is_number(r\(limitReg!))" : ""), 1)) {\n"
            if let gIC = arrGlobalIC {
                out += "        uint64_t _arrV = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(gIC)], &_arrV) && ch_is_object(_arrV), 1)) {\n"
            } else {
                out += "        uint64_t _arrV = r\(arrReg);\n"
                out += "        if (__builtin_expect(ch_is_object(_arrV), 1)) {\n"
            }
            out += "            double _di = ch_u64_to_f64(r\(counterReg));\n"
            out += "            double _dn = \(limitConst != nil ? String(limitConst!) : "ch_u64_to_f64(r\(limitReg!))");\n"
            out += "            if (_di >= 0.0 && _dn >= _di && _dn <= 2147483647.0 && (double)(uint32_t)_di == _di && (double)(uint32_t)_dn == _dn) {\n"
            out += "                uint32_t _start = (uint32_t)_di, _end = (uint32_t)_dn;\n"
            out += "                uint32_t _off = ch_as_ptr(_arrV);\n"
            out += "                ChCellHeader _hdr; memcpy(&_hdr, cage + _off, sizeof(_hdr));\n"
            let boundsCheck = maskConst != nil ? "\(maskConst!)u < _hdr.extra" : "_end <= _hdr.extra"
            out += "                if (_hdr.kind == CH_CELL_ARRAY && _hdr.aux == CH_ELEM_PACKED_SV && \(boundsCheck)) {\n"
            out += "                    ChArrayCell _ac; memcpy(&_ac, cage + _off, sizeof(_ac));\n"
            out += "                    if (_ac.storage != 0) {\n"
            out += "                        const uint32_t *_svs = (const uint32_t *)(cage + _ac.storage + sizeof(ChSmallValueArrayCell));\n"
            out += "                        double _dsum = ch_u64_to_f64(r\(accReg));\n"
            out += "                        uint32_t _epoch = vm->picEpoch;\n"
            out += "                        uint32_t _i = _start;\n"
            out += "                        int _bailed = 0;\n"
            out += "                        for (; _i < _end; _i++) {\n"
            let idxExpr = maskConst != nil ? "(_i & \(maskConst!)u)" : "_i"
            out += "                            uint32_t _esv = _svs[\(idxExpr)];\n"
            out += "                            if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) { _bailed = 1; break; }\n"
            out += "                            uint32_t _ooff = _esv & ~7u;\n"
            out += "                            ChCellHeader _ohdr; memcpy(&_ohdr, cage + _ooff, sizeof(_ohdr));\n"
            out += "                            if (__builtin_expect(_ohdr.kind != CH_CELL_OBJECT, 0)) { _bailed = 1; break; }\n"
            out += "                            uint32_t _osh = _ohdr.extra;\n"
            for (k, pic) in propICs.enumerated() {
                out += "                            const ChPic4 *_ic\(k) = &ics[\(pic.icIdx)];\n"
                out += "                            uint32_t _slot\(k) = 0; int _found\(k) = 0;\n"
                out += "                            for (int _j = 0; _j < 4; _j++) {\n"
                out += "                                uint32_t _ke = _ic\(k)->entries[_j].kindEpoch;\n"
                out += "                                if ((_ke & 0xffu) == CH_PIC_OWN_INLINE && _ic\(k)->entries[_j].shapeId == _osh && (_ke >> 8) == _epoch) {\n"
                out += "                                    _slot\(k) = _ic\(k)->entries[_j].slot; _found\(k) = 1; break;\n"
                out += "                                }\n"
                out += "                            }\n"
                out += "                            if (__builtin_expect(!_found\(k), 0)) { _bailed = 1; break; }\n"
                out += "                            uint32_t _psv\(k); memcpy(&_psv\(k), cage + _ooff + sizeof(ChObjectCell) + (size_t)_slot\(k) * 4u, 4);\n"
                out += "                            double _pv\(k) = 0.0;\n"
                out += "                            if (__builtin_expect(!ch_sv_to_f64_fast(cage, _psv\(k), &_pv\(k)), 0)) { _bailed = 1; break; }\n"
                out += "                            _dsum += _pv\(k);\n"
            }
            out += "                        }\n"
            out += "                        r\(accReg) = ch_f64_to_u64(_dsum);\n"
            out += "                        r\(counterReg) = ch_f64_to_u64((double)_i);\n"
            out += "                        if (!_bailed) goto L_pc_\(afterPc);\n"
            out += "                    }\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            out += "    }\n"

        case .hoistedLeafCall(let topPc, let afterPc, let header, let condReg, let preCall, let callInst, let postCall, let calleeGlobalIC, let liveIn, let written, let candidates):
            let allNumRegs = Array(Set(liveIn + written + [condReg])).sorted()
            var condCheck = "!vm->hasFuelLimit"
            for r in liveIn { condCheck += " && ch_is_number(r\(r))" }
            let isMethod = callInst.op == UInt32(CH_OP_CALL_METHOD.rawValue)
            out += "    /* Specialized hoisted read-only InlineLeaf call loop @pc \(topPc) */\n"
            out += "    if (__builtin_expect(\(condCheck), 1)) {\n"
            out += "        uint64_t _baseV = CH_ETAG_UNDEFINED;\n"
            if let gIC = calleeGlobalIC {
                out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(gIC)], &_baseV), 1)) {\n"
            } else {
                out += "        _baseV = r\(callInst.b);\n"
                out += "        if (1) {\n"
            }
            if isMethod {
                out += "            uint64_t _thisV = _baseV;\n"
                out += "            uint64_t _calleeV = CH_ETAG_UNDEFINED; uint32_t _mAcc = 0;\n"
                out += "            if (__builtin_expect(ch_aot_get_prop(vm, cage, vm->picEpoch, _thisV, &ics[\(callInst.extIC)], &_calleeV, &_mAcc) == 1 && ch_is_closure(_calleeV), 1)) {\n"
            } else {
                out += "            uint64_t _thisV = CH_ETAG_UNDEFINED;\n"
                out += "            uint64_t _calleeV = _baseV;\n"
                out += "            if (__builtin_expect(ch_is_closure(_calleeV), 1)) {\n"
            }
            out += "                uint32_t _clOff = ch_as_ptr(_calleeV);\n"
            out += "                ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
            out += "                uint32_t _localId = _clHdr.extra - (_curFnId - \(curFnId)u);\n"
            out += "                const ChFuncMeta *_cfm = &vm->funcs[_clHdr.extra];\n"
            let cmp = header.last!
            let cmpOp: String = switch cmp.op {
            case UInt32(CH_OP_LT.rawValue): "<"
            case UInt32(CH_OP_LE.rawValue): "<="
            case UInt32(CH_OP_GT.rawValue): ">"
            default: ">="
            }
            let loopCanUseInt64 = (Array(header.dropLast()) + preCall + postCall).allSatisfy { ins in
                switch ins.op {
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                     UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                     UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                     UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue):
                    return true
                default:
                    return false
                }
            } && cmp.op == UInt32(CH_OP_LT.rawValue)

            for (idx, spec) in candidates.enumerated() {
                let prefixIf = idx == 0 ? "if" : "else if"
                out += "                \(prefixIf) (_localId == \(spec.fnId)u) {\n"
                if loopCanUseInt64, let i64Leaf = analyzeInt64Leaf(spec) {
                    var intCheck = "1"
                    for r in liveIn {
                        out += "                    double _hin\(r) = ch_u64_to_f64(r\(r));\n"
                        intCheck += " && _hin\(r) >= -2147483648.0 && _hin\(r) <= 2147483647.0 && (double)(int32_t)_hin\(r) == _hin\(r)"
                    }
                    for ins in Array(header.dropLast()) + preCall + postCall where ins.op == UInt32(CH_OP_LOAD_CONST.rawValue) {
                        intCheck += " && consts[\(ins.bx)] >= -100000000.0 && consts[\(ins.bx)] <= 100000000.0 && (double)(int32_t)consts[\(ins.bx)] == consts[\(ins.bx)]"
                    }
                    out += "                    if (__builtin_expect(\(intCheck), 1)) {\n"
                    for r in allNumRegs {
                        if liveIn.contains(r) {
                            out += "                        int64_t _i\(r) = (int64_t)(int32_t)_hin\(r);\n"
                        } else {
                            out += "                        int64_t _i\(r) = 0;\n"
                        }
                    }
                    out += "                        for (;;) {\n"
                    for ins in header.dropLast() {
                        emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: "                            ")
                    }
                    out += "                            if (!(_i\(cmp.b) \(cmpOp) _i\(cmp.c))) break;\n"
                    for ins in preCall {
                        emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: "                            ")
                    }
                    out += "                            {\n"
                    for lr in 0..<spec.numRegs {
                        if lr < callInst.c {
                            out += "                                int64_t _li\(lr) = _i\(callInst.b + 1 + lr);\n"
                        } else {
                            out += "                                int64_t _li\(lr) = 0;\n"
                        }
                    }
                    for lins in i64Leaf.insts {
                        switch lins.op {
                        case UInt32(CH_OP_LOAD_INT.rawValue):
                            out += "                                _li\(lins.a) = (int64_t)\(lins.sbx);\n"
                        case UInt32(CH_OP_MOVE.rawValue):
                            if lins.a != lins.b { out += "                                _li\(lins.a) = _li\(lins.b);\n" }
                        case UInt32(CH_OP_ADD.rawValue):
                            out += "                                _li\(lins.a) = _li\(lins.b) + _li\(lins.c);\n"
                        case UInt32(CH_OP_SUB.rawValue):
                            out += "                                _li\(lins.a) = _li\(lins.b) - _li\(lins.c);\n"
                        case UInt32(CH_OP_BIT_AND.rawValue):
                            out += "                                _li\(lins.a) = (int64_t)((int32_t)_li\(lins.b) & (int32_t)_li\(lins.c));\n"
                        case UInt32(CH_OP_BIT_OR.rawValue):
                            out += "                                _li\(lins.a) = (int64_t)((int32_t)_li\(lins.b) | (int32_t)_li\(lins.c));\n"
                        case UInt32(CH_OP_BIT_XOR.rawValue):
                            out += "                                _li\(lins.a) = (int64_t)((int32_t)_li\(lins.b) ^ (int32_t)_li\(lins.c));\n"
                        default: break
                        }
                    }
                    out += "                                _i\(callInst.a) = _li\(i64Leaf.retReg);\n"
                    out += "                            }\n"
                    for ins in postCall {
                        emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: "                            ")
                    }
                    out += "                        }\n"
                    for r in written {
                        out += "                        r\(r) = ch_f64_to_u64((double)_i\(r));\n"
                    }
                    out += "                        r\(condReg) = CH_ETAG_FALSE; goto L_pc_\(afterPc);\n"
                    out += "                    }\n"
                }
                for r in allNumRegs {
                    if liveIn.contains(r) {
                        out += "                    double _d\(r) = ch_u64_to_f64(r\(r));\n"
                    } else {
                        out += "                    double _d\(r) = 0.0;\n"
                    }
                }
                out += "                    int _bailed = 0;\n"
                out += "                    for (;;) {\n"
                for ins in header.dropLast() {
                    emitUnboxedNumericInst(ins, into: &out, indent: "                        ")
                }
                out += "                        if (!(_d\(cmp.b) \(cmpOp) _d\(cmp.c))) break;\n"
                for ins in preCall {
                    emitUnboxedNumericInst(ins, into: &out, indent: "                        ")
                }
                var argStr = "vm, cage, _cfm, _clOff, _thisV"
                for k in 0..<callInst.c { argStr += ", ch_f64_to_u64(_d\(callInst.b + 1 + k))" }
                argStr += ", &_retV"
                out += "                        uint64_t _retV = CH_ETAG_UNDEFINED;\n"
                out += "                        if (__builtin_expect(!\(prefix)_inl_\(spec.fnId)(\(argStr)) || !ch_is_number(_retV), 0)) { _bailed = 1; break; }\n"
                out += "                        _d\(callInst.a) = ch_u64_to_f64(_retV);\n"
                for ins in postCall {
                    emitUnboxedNumericInst(ins, into: &out, indent: "                        ")
                }
                out += "                    }\n"
                for r in written {
                    out += "                    r\(r) = ch_f64_to_u64(_d\(r));\n"
                }
                out += "                    if (!_bailed) { r\(condReg) = CH_ETAG_FALSE; goto L_pc_\(afterPc); }\n"
                out += "                }\n"
            }
            out += "            }\n"
            out += "        }\n"
            out += "    }\n"

        case .arrayElemLeafSum(let topPc, let afterPc, let counterReg, let limitReg, let limitConst, let limitIsArrLength, let lengthGlobalIC, let accReg, let arrReg, let arrGlobalIC, let fnReg, let fnGlobalIC, let candidates):
            let needLimitReg = (limitConst == nil && !limitIsArrLength)
            out += "    /* Specialized hoisted array-element InlineLeaf loop (with fused-shape dispatch) @pc \(topPc) */\n"
            out += "    if (__builtin_expect(!vm->hasFuelLimit && ch_is_number(r\(counterReg)) && ch_is_number(r\(accReg))\(needLimitReg ? " && ch_is_number(r\(limitReg))" : ""), 1)) {\n"
            if let aIC = arrGlobalIC {
                out += "        uint64_t _arrV = CH_ETAG_UNDEFINED;\n"
                out += "        int _arrOk = (ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(aIC)], &_arrV) && ch_is_object(_arrV));\n"
            } else {
                out += "        uint64_t _arrV = r\(arrReg);\n"
                out += "        int _arrOk = ch_is_object(_arrV);\n"
            }
            if let lIC = lengthGlobalIC {
                out += "        uint64_t _lenArrV = CH_ETAG_UNDEFINED;\n"
                out += "        if (_arrOk) _arrOk = (ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(lIC)], &_lenArrV) && _lenArrV == _arrV);\n"
            }
            if let fIC = fnGlobalIC {
                out += "        uint64_t _fnV = CH_ETAG_UNDEFINED;\n"
                out += "        int _fnOk = _arrOk && (ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(fIC)], &_fnV) && ch_is_closure(_fnV));\n"
            } else {
                out += "        uint64_t _fnV = r\(fnReg);\n"
                out += "        int _fnOk = _arrOk && ch_is_closure(_fnV);\n"
            }
            out += "        if (__builtin_expect(_fnOk, 1)) {\n"
            out += "            uint32_t _arrOff = ch_as_ptr(_arrV);\n"
            out += "            ChCellHeader _ahdr; memcpy(&_ahdr, cage + _arrOff, sizeof(_ahdr));\n"
            out += "            double _di = ch_u64_to_f64(r\(counterReg));\n"
            let limExpr: String = if limitIsArrLength {
                "(double)_ahdr.extra"
            } else if let lc = limitConst {
                String(lc)
            } else {
                "ch_u64_to_f64(r\(limitReg))"
            }
            out += "            double _dn = \(limExpr);\n"
            out += "            if (_ahdr.kind == CH_CELL_ARRAY && _ahdr.aux == CH_ELEM_PACKED_SV && _di >= 0.0 && _dn >= _di && _dn <= (double)_ahdr.extra && (double)(uint32_t)_di == _di && (double)(uint32_t)_dn == _dn) {\n"
            out += "                ChArrayCell _ac; memcpy(&_ac, cage + _arrOff, sizeof(_ac));\n"
            out += "                uint32_t _clOff = ch_as_ptr(_fnV);\n"
            out += "                ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
            out += "                uint32_t _localId = _clHdr.extra - (_curFnId - \(curFnId)u);\n"
            out += "                const ChFuncMeta *_cfm = &vm->funcs[_clHdr.extra];\n"
            out += "                if (_ac.storage != 0) {\n"
            out += "                    const uint32_t *_svs = (const uint32_t *)(cage + _ac.storage + sizeof(ChSmallValueArrayCell));\n"
            out += "                    uint32_t _start = (uint32_t)_di, _end = (uint32_t)_dn;\n"
            out += "                    uint32_t _epoch = vm->picEpoch;\n"
            for (cIdx, spec) in candidates.enumerated() {
                let ifKw = cIdx == 0 ? "if" : "else if"
                out += "                    \(ifKw) (_localId == \(spec.fnId)u) {\n"
                if let fused = analyzeFusedPropLeaf(spec) {
                    let kCount = fused.propICs.count
                    out += "                        /* Fused-shape property dispatch: intersect \(kCount) PICs once before loop */\n"
                    out += "                        uint32_t _fShape[4];\n"
                    out += "                        uint16_t _fSlot[4][\(kCount)];\n"
                    out += "                        int _nSh = 0;\n"
                    out += "                        const ChPic4 *_p0 = &_cfm->ics[\(fused.propICs[0])];\n"
                    out += "                        uint32_t _ownKe = (_epoch << 8) | CH_PIC_OWN_INLINE;\n"
                    out += "                        for (int _s = 0; _s < 4; _s++) {\n"
                    out += "                            if (_p0->entries[_s].kindEpoch == _ownKe) {\n"
                    out += "                                uint32_t _sh = _p0->entries[_s].shapeId;\n"
                    out += "                                _fShape[_nSh] = _sh;\n"
                    out += "                                _fSlot[_nSh][0] = (uint16_t)_p0->entries[_s].slot;\n"
                    out += "                                int _allOk = 1;\n"
                    for pk in 1..<kCount {
                        out += "                                { const ChPic4 *_pk = &_cfm->ics[\(fused.propICs[pk])]; int _fnd = 0;\n"
                        out += "                                  for (int _j = 0; _j < 4; _j++) { if (_pk->entries[_j].kindEpoch == _ownKe && _pk->entries[_j].shapeId == _sh) { _fSlot[_nSh][\(pk)] = (uint16_t)_pk->entries[_j].slot; _fnd = 1; break; } }\n"
                        out += "                                  if (!_fnd) _allOk = 0; }\n"
                    }
                    out += "                                if (_allOk) _nSh++;\n"
                    out += "                            }\n"
                    out += "                        }\n"
                    out += "                        if (__builtin_expect(_nSh > 0, 1)) {\n"
                    out += "                            double _dsum = ch_u64_to_f64(r\(accReg));\n"
                    out += "                            uint32_t _i = _start;\n"
                    out += "                            int _bailed = 0;\n"
                    out += "                            const double *_lconsts = _cfm->consts; (void)_lconsts;\n"
                    if fused.canUseSmiInt64 {
                        // Fast SMI int64 loop: single bitwise check verifies BOTH CH_STAG_SMI (tag==3) AND signed range [-32768, 32767]
                        let makeSmiCheck: (String) -> String = { pfx in
                            let terms = (0..<kCount).map { "((\(pfx)\($0) + 0x40000u) ^ 3u)" }.joined(separator: " | ")
                            return "((\(terms)) & ~0x7FFF8u)"
                        }
                        let smiCombinedCheck = makeSmiCheck("_psv")
                        let smiUnrollCheck: String = {
                            let t0 = (0..<kCount).map { "((_psvA\($0) + 0x40000u) ^ 3u)" }
                            let t1 = (0..<kCount).map { "((_psvB\($0) + 0x40000u) ^ 3u)" }
                            return "((\((t0 + t1).joined(separator: " | "))) & ~0x7FFF8u)"
                        }()
                        let emitSmiBody: (String, String, String, String) -> String = { indent, ivPfx, liPfx, accVar in
                            var b = ""
                            for lr in 0..<fused.numRegs {
                                b += "\(indent)int64_t \(liPfx)\(lr) = 0; (void)\(liPfx)\(lr);\n"
                            }
                            for lins in fused.insts {
                                switch lins.op {
                                case UInt32(CH_OP_GET_PROP.rawValue):
                                    let pk = fused.instToPropIdx[lins.pc]!
                                    b += "\(indent)\(liPfx)\(lins.a) = (int64_t)\(ivPfx)\(pk);\n"
                                case UInt32(CH_OP_LOAD_INT.rawValue):
                                    b += "\(indent)\(liPfx)\(lins.a) = (int64_t)\(lins.sbx);\n"
                                case UInt32(CH_OP_MOVE.rawValue):
                                    if lins.a != lins.b && lins.b != 0 { b += "\(indent)\(liPfx)\(lins.a) = \(liPfx)\(lins.b);\n" }
                                case UInt32(CH_OP_ADD.rawValue):
                                    b += "\(indent)\(liPfx)\(lins.a) = \(liPfx)\(lins.b) + \(liPfx)\(lins.c);\n"
                                case UInt32(CH_OP_SUB.rawValue):
                                    b += "\(indent)\(liPfx)\(lins.a) = \(liPfx)\(lins.b) - \(liPfx)\(lins.c);\n"
                                case UInt32(CH_OP_MUL.rawValue):
                                    b += "\(indent)\(liPfx)\(lins.a) = \(liPfx)\(lins.b) * \(liPfx)\(lins.c);\n"
                                case UInt32(CH_OP_NEG.rawValue):
                                    b += "\(indent)\(liPfx)\(lins.a) = -\(liPfx)\(lins.b);\n"
                                case UInt32(CH_OP_RET.rawValue):
                                    b += "\(indent)\(accVar) += \(liPfx)\(lins.a);\n"
                                default: break
                                }
                            }
                            return b
                        }
                        out += "                            if (__builtin_expect(_end - _start <= 250000u && fabs(_dsum) <= 1e14, 1)) {\n"
                        out += "                                int64_t _isum = 0;\n"
                        out += "                                if (_nSh == 1) {\n"
                        out += "                                    uint32_t _msh = _fShape[0];\n"
                        out += "                                    uint64_t _expH64 = (uint64_t)CH_CELL_OBJECT | ((uint64_t)_msh << 32);\n"
                        for pk in 0..<kCount {
                            out += "                                    const uint8_t *_pBase\(pk) = cage + sizeof(ChObjectCell) + (size_t)_fSlot[0][\(pk)] * 4u;\n"
                        }
                        out += "                                    int64_t _isum0 = 0, _isum1 = 0;\n"
                        out += "                                    for (; _i + 1u < _end; _i += 2u) {\n"
                        out += "                                        uint64_t _esv01; memcpy(&_esv01, &_svs[_i], 8u);\n"
                        out += "                                        if (__builtin_expect((_esv01 & UINT64_C(0x0000000700000007)) != 0ULL, 0)) { _bailed = 1; break; }\n"
                        out += "                                        uint32_t _oA = (uint32_t)_esv01;\n"
                        out += "                                        uint32_t _oB = (uint32_t)(_esv01 >> 32);\n"
                        out += "                                        uint64_t _hA, _hB;\n"
                        out += "                                        memcpy(&_hA, cage + _oA, 8u);\n"
                        out += "                                        memcpy(&_hB, cage + _oB, 8u);\n"
                        out += "                                        if (__builtin_expect(((((_hA ^ _expH64) | (_hB ^ _expH64)) & UINT64_C(0xFFFFFFFF000000FF)) != 0ULL), 0)) { _bailed = 1; break; }\n"
                        for pk in 0..<kCount {
                            out += "                                        uint32_t _psvA\(pk), _psvB\(pk); memcpy(&_psvA\(pk), _pBase\(pk) + _oA, 4u); memcpy(&_psvB\(pk), _pBase\(pk) + _oB, 4u);\n"
                        }
                        out += "                                        if (__builtin_expect(\(smiUnrollCheck) != 0u, 0)) { _bailed = 1; break; }\n"
                        for pk in 0..<kCount {
                            out += "                                        int32_t _ivA\(pk) = (int32_t)_psvA\(pk) >> 3;\n"
                            out += "                                        int32_t _ivB\(pk) = (int32_t)_psvB\(pk) >> 3;\n"
                        }
                        out += emitSmiBody("                                        ", "_ivA", "_liA", "_isum0")
                        out += emitSmiBody("                                        ", "_ivB", "_liB", "_isum1")
                        out += "                                    }\n"
                        out += "                                    _isum = _isum0 + _isum1;\n"
                        out += "                                    if (!_bailed) {\n"
                        out += "                                        for (; _i < _end; _i++) {\n"
                        out += "                                            uint32_t _esv = _svs[_i];\n"
                        out += "                                            if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) { _bailed = 1; break; }\n"
                        out += "                                            uint64_t _h64; memcpy(&_h64, cage + _esv, 8u);\n"
                        out += "                                            if (__builtin_expect(((_h64 ^ _expH64) & UINT64_C(0xFFFFFFFF000000FF)) != 0ULL, 0)) { _bailed = 1; break; }\n"
                        for pk in 0..<kCount {
                            out += "                                            uint32_t _psv\(pk); memcpy(&_psv\(pk), _pBase\(pk) + _esv, 4u);\n"
                        }
                        out += "                                            if (__builtin_expect(\(smiCombinedCheck) != 0u, 0)) { _bailed = 1; break; }\n"
                        for pk in 0..<kCount {
                            out += "                                            int32_t _iv\(pk) = (int32_t)_psv\(pk) >> 3;\n"
                        }
                        out += emitSmiBody("                                            ", "_iv", "_li", "_isum")
                        out += "                                        }\n"
                        out += "                                    }\n"
                        out += "                                } else {\n"
                        out += "                                    uint32_t _sh0 = _fShape[0], _sh1 = _nSh > 1 ? _fShape[1] : 0xffffffffu;\n"
                        out += "                                    uint32_t _sh2 = _nSh > 2 ? _fShape[2] : 0xffffffffu, _sh3 = _nSh > 3 ? _fShape[3] : 0xffffffffu;\n"
                        out += "                                    const uint8_t *_slotsBase = cage + sizeof(ChObjectCell);\n"
                        for s in 0..<4 {
                            for pk in 0..<kCount {
                                out += "                                    uint32_t _s\(s)_\(pk) = (_nSh > \(s)) ? (uint32_t)_fSlot[\(s)][\(pk)] : 0u;\n"
                            }
                        }
                        out += "                                    for (; _i < _end; _i++) {\n"
                        out += "                                        uint32_t _esv = _svs[_i];\n"
                        out += "                                        if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) { _bailed = 1; break; }\n"
                        out += "                                        uint64_t _h64; memcpy(&_h64, cage + _esv, 8u);\n"
                        out += "                                        if (__builtin_expect((_h64 & 0xFFu) != CH_CELL_OBJECT, 0)) { _bailed = 1; break; }\n"
                        out += "                                        uint32_t _osh = (uint32_t)(_h64 >> 32);\n"
                        out += "                                        const uint32_t *_oslots = (const uint32_t *)(_slotsBase + _esv);\n"
                        for pk in 0..<kCount {
                            out += "                                        uint32_t _psv\(pk);\n"
                        }
                        out += "                                        if (_osh == _sh0) {\n"
                        for pk in 0..<kCount { out += "                                            _psv\(pk) = _oslots[_s0_\(pk)];\n" }
                        out += "                                        } else if (_osh == _sh1) {\n"
                        for pk in 0..<kCount { out += "                                            _psv\(pk) = _oslots[_s1_\(pk)];\n" }
                        out += "                                        } else if (_osh == _sh2) {\n"
                        for pk in 0..<kCount { out += "                                            _psv\(pk) = _oslots[_s2_\(pk)];\n" }
                        out += "                                        } else if (_osh == _sh3) {\n"
                        for pk in 0..<kCount { out += "                                            _psv\(pk) = _oslots[_s3_\(pk)];\n" }
                        out += "                                        } else { _bailed = 1; break; }\n"
                        out += "                                        if (__builtin_expect(\(smiCombinedCheck) != 0u, 0)) { _bailed = 1; break; }\n"
                        for pk in 0..<kCount {
                            out += "                                        int32_t _iv\(pk) = (int32_t)_psv\(pk) >> 3;\n"
                        }
                        out += emitSmiBody("                                        ", "_iv", "_li", "_isum")
                        out += "                                    }\n"
                        out += "                                }\n"
                        out += "                                _dsum += (double)_isum;\n"
                        out += "                                if (!_bailed) {\n"
                        out += "                                    r\(accReg) = ch_f64_to_u64(_dsum);\n"
                        out += "                                    r\(counterReg) = ch_f64_to_u64((double)_i);\n"
                        out += "                                    goto L_pc_\(afterPc);\n"
                        out += "                                }\n"
                        out += "                                _bailed = 0;\n"
                        out += "                            }\n"
                    }
                    out += "                            for (; _i < _end; _i++) {\n"
                    out += "                                uint32_t _esv = _svs[_i];\n"
                    out += "                                if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT, 0)) { _bailed = 1; break; }\n"
                    out += "                                uint32_t _ooff = _esv & ~7u;\n"
                    out += "                                ChCellHeader _ohdr; memcpy(&_ohdr, cage + _ooff, sizeof(_ohdr));\n"
                    out += "                                if (__builtin_expect(_ohdr.kind != CH_CELL_OBJECT, 0)) { _bailed = 1; break; }\n"
                    out += "                                uint32_t _osh = _ohdr.extra;\n"
                    out += "                                int _si;\n"
                    out += "                                if (__builtin_expect(_osh == _fShape[0], 1)) { _si = 0; }\n"
                    out += "                                else if (_nSh > 1 && _osh == _fShape[1]) { _si = 1; }\n"
                    out += "                                else if (_nSh > 2 && _osh == _fShape[2]) { _si = 2; }\n"
                    out += "                                else if (_nSh > 3 && _osh == _fShape[3]) { _si = 3; }\n"
                    out += "                                else { _bailed = 1; break; }\n"
                    out += "                                const uint32_t *_oslots = (const uint32_t *)(cage + _ooff + sizeof(ChObjectCell));\n"
                    for pk in 0..<kCount {
                        out += "                                double _pv\(pk) = 0.0;\n"
                        out += "                                if (__builtin_expect(!ch_sv_to_f64_fast(cage, _oslots[_fSlot[_si][\(pk)]], &_pv\(pk)), 0)) { _bailed = 1; break; }\n"
                    }
                    for lr in 0..<fused.numRegs {
                        out += "                                double _ld\(lr) = 0.0; (void)_ld\(lr);\n"
                    }
                    for lins in fused.insts {
                        switch lins.op {
                        case UInt32(CH_OP_NOP.rawValue): break
                        case UInt32(CH_OP_GET_PROP.rawValue):
                            let pk = fused.instToPropIdx[lins.pc]!
                            out += "                                _ld\(lins.a) = _pv\(pk);\n"
                        case UInt32(CH_OP_LOAD_CONST.rawValue):
                            out += "                                _ld\(lins.a) = _lconsts[\(lins.bx)];\n"
                        case UInt32(CH_OP_LOAD_INT.rawValue):
                            out += "                                _ld\(lins.a) = (double)\(lins.sbx);\n"
                        case UInt32(CH_OP_MOVE.rawValue):
                            if lins.a != lins.b && lins.b != 0 { out += "                                _ld\(lins.a) = _ld\(lins.b);\n" }
                        case UInt32(CH_OP_ADD.rawValue):
                            out += "                                _ld\(lins.a) = _ld\(lins.b) + _ld\(lins.c);\n"
                        case UInt32(CH_OP_SUB.rawValue):
                            out += "                                _ld\(lins.a) = _ld\(lins.b) - _ld\(lins.c);\n"
                        case UInt32(CH_OP_MUL.rawValue):
                            out += "                                _ld\(lins.a) = _ld\(lins.b) * _ld\(lins.c);\n"
                        case UInt32(CH_OP_DIV.rawValue):
                            out += "                                _ld\(lins.a) = _ld\(lins.b) / _ld\(lins.c);\n"
                        case UInt32(CH_OP_MOD.rawValue):
                            out += "                                _ld\(lins.a) = fmod(_ld\(lins.b), _ld\(lins.c));\n"
                        case UInt32(CH_OP_NEG.rawValue):
                            out += "                                _ld\(lins.a) = -_ld\(lins.b);\n"
                        case UInt32(CH_OP_BIT_AND.rawValue):
                            out += "                                _ld\(lins.a) = (double)(ch_f64_to_i32(_ld\(lins.b)) & ch_f64_to_i32(_ld\(lins.c)));\n"
                        case UInt32(CH_OP_BIT_OR.rawValue):
                            out += "                                _ld\(lins.a) = (double)(ch_f64_to_i32(_ld\(lins.b)) | ch_f64_to_i32(_ld\(lins.c)));\n"
                        case UInt32(CH_OP_BIT_XOR.rawValue):
                            out += "                                _ld\(lins.a) = (double)(ch_f64_to_i32(_ld\(lins.b)) ^ ch_f64_to_i32(_ld\(lins.c)));\n"
                        case UInt32(CH_OP_RET.rawValue):
                            out += "                                _dsum += _ld\(lins.a);\n"
                        default: break
                        }
                    }
                    out += "                            }\n"
                    out += "                            r\(accReg) = ch_f64_to_u64(_dsum);\n"
                    out += "                            r\(counterReg) = ch_f64_to_u64((double)_i);\n"
                    out += "                            if (!_bailed) goto L_pc_\(afterPc);\n"
                    out += "                        }\n"
                } else {
                    out += "                        double _dsum = ch_u64_to_f64(r\(accReg));\n"
                    out += "                        uint32_t _i = _start;\n"
                    out += "                        int _bailed = 0;\n"
                    out += "                        for (; _i < _end; _i++) {\n"
                    out += "                            uint64_t _ev = ch_unpack_sv(cage, _svs[_i]);\n"
                    out += "                            uint64_t _rv = CH_ETAG_UNDEFINED;\n"
                    out += "                            if (__builtin_expect(!\(prefix)_inl_\(spec.fnId)(vm, cage, _cfm, _clOff, CH_ETAG_UNDEFINED, _ev, &_rv) || !ch_is_number(_rv), 0)) { _bailed = 1; break; }\n"
                    out += "                            _dsum += ch_u64_to_f64(_rv);\n"
                    out += "                        }\n"
                    out += "                        r\(accReg) = ch_f64_to_u64(_dsum);\n"
                    out += "                        r\(counterReg) = ch_f64_to_u64((double)_i);\n"
                    out += "                        if (!_bailed) goto L_pc_\(afterPc);\n"
                }
                out += "                    }\n"
            }
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            out += "    }\n"

        case .hoistedUnboxedCall(let topPc, let afterPc, let header, let condReg, let preCall, let callInst, let postCall, let calleeGlobalIC, let liveIn, let written, let candidates):
            let allNumRegs = Array(Set(liveIn + written + [condReg])).sorted()
            var condCheck = "!vm->hasFuelLimit"
            for r in liveIn { condCheck += " && ch_is_number(r\(r))" }
            let isMethod = callInst.op == UInt32(CH_OP_CALL_METHOD.rawValue)
            out += "    /* Specialized hoisted TypeScript UnboxedNumSpec call loop @pc \(topPc) */\n"
            out += "    if (__builtin_expect(\(condCheck), 1)) {\n"
            out += "        uint64_t _baseV = CH_ETAG_UNDEFINED;\n"
            if let gIC = calleeGlobalIC {
                out += "        if (__builtin_expect(ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(gIC)], &_baseV), 1)) {\n"
            } else {
                out += "        _baseV = r\(callInst.b);\n"
                out += "        if (1) {\n"
            }
            if isMethod {
                out += "            uint64_t _thisV = _baseV;\n"
                out += "            uint64_t _calleeV = CH_ETAG_UNDEFINED; uint32_t _mAcc = 0;\n"
                out += "            if (__builtin_expect(ch_aot_get_prop(vm, cage, vm->picEpoch, _thisV, &ics[\(callInst.extIC)], &_calleeV, &_mAcc) == 1 && ch_is_closure(_calleeV), 1)) {\n"
            } else {
                out += "            uint64_t _calleeV = _baseV;\n"
                out += "            if (__builtin_expect(ch_is_closure(_calleeV), 1)) {\n"
            }
            out += "                uint32_t _clOff = ch_as_ptr(_calleeV);\n"
            out += "                ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
            out += "                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            let cmp = header.last!
            let cmpOp: String = switch cmp.op {
            case UInt32(CH_OP_LT.rawValue): "<"
            case UInt32(CH_OP_LE.rawValue): "<="
            case UInt32(CH_OP_GT.rawValue): ">"
            default: ">="
            }
            for (idx, spec) in candidates.enumerated() {
                let prefixIf = idx == 0 ? "if" : "else if"
                out += "                \(prefixIf) (_clHdr.extra == _baseFn + \(spec.fnId)u) {\n"
                let hasGuards = !spec.transitiveGlobalChecks.isEmpty || !spec.transitiveMathChecks.isEmpty
                if hasGuards {
                    out += "                    int _ubOk = 1;\n"
                    UnboxedNumOpt.emitTransitiveGuards(spec, baseFnExpr: "_baseFn", okVar: "_ubOk", indent: "                    ", into: &out)
                    out += "                    if (__builtin_expect(_ubOk, 1)) {\n"
                }
                let bi = hasGuards ? "                        " : "                    "
                for r in allNumRegs {
                    if liveIn.contains(r) {
                        out += "\(bi)double _d\(r) = ch_u64_to_f64(r\(r));\n"
                    } else {
                        out += "\(bi)double _d\(r) = 0.0; (void)_d\(r);\n"
                    }
                }
                if spec.isCyclic {
                    out += "\(bi)int _ubBailed = 0;\n"
                }
                out += "\(bi)for (;;) {\n"
                for ins in header.dropLast() {
                    emitUnboxedNumericInst(ins, into: &out, indent: bi + "    ")
                }
                out += "\(bi)    if (!(_d\(cmp.b) \(cmpOp) _d\(cmp.c))) break;\n"
                for ins in preCall {
                    emitUnboxedNumericInst(ins, into: &out, indent: bi + "    ")
                }
                var args = (0..<callInst.c).map { "_d\(callInst.b + 1 + $0)" }
                if spec.isCyclic {
                    out += "\(bi)    int _ubOvf = 0;\n"
                    args.append("250")
                    args.append("&_ubOvf")
                    out += "\(bi)    double _ubRet = \(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", ")));\n"
                    out += "\(bi)    if (__builtin_expect(_ubOvf, 0)) { _ubBailed = 1; break; }\n"
                    out += "\(bi)    _d\(callInst.a) = _ubRet;\n"
                } else {
                    out += "\(bi)    _d\(callInst.a) = \(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", ")));\n"
                }
                for ins in postCall {
                    emitUnboxedNumericInst(ins, into: &out, indent: bi + "    ")
                }
                out += "\(bi)}\n"
                for r in written {
                    out += "\(bi)r\(r) = ch_f64_to_u64(_d\(r));\n"
                }
                if spec.isCyclic {
                    out += "\(bi)if (__builtin_expect(!_ubBailed, 1)) { r\(condReg) = CH_ETAG_FALSE; goto L_pc_\(afterPc); }\n"
                } else {
                    out += "\(bi)r\(condReg) = CH_ETAG_FALSE;\n"
                    out += "\(bi)goto L_pc_\(afterPc);\n"
                }
                if hasGuards {
                    out += "                    }\n"
                }
                out += "                }\n"
            }
            out += "            }\n"
            out += "        }\n"
            out += "    }\n"

        case .typedArrayKernel(let spec):
            TypedArrayLoopOpt.emitKernel(spec, fnConsts: fnConsts, into: &out)

        case .delegatingArrayMethodLoop(let spec):
            emitDelegatingArrayMethodLoop(spec, curFnId: curFnId, prefix: prefix, into: &out)
        }
    }

    private struct MatchedArrayGetter {
        let fnId: Int
        let propAtoms: [UInt32]
        let outerPropIC: UInt32?
        let innerMethodIC: UInt32?
        let innerFnId: Int?
        let arrPropIC: UInt32
    }

    private static func matchLengthGetter(_ spec: InlineLeafSpec, inlineLeavesById: [Int: InlineLeafSpec]) -> MatchedArrayGetter? {
        guard spec.numParams == 0, !spec.allocates, !spec.mutatesExisting, !spec.hasColdBailout,
              spec.inlineNativeCalls.isEmpty, spec.inlineConstructs.isEmpty else {
            return nil
        }
        var thisReg = -1
        var propReg = -1
        var propAtom: UInt32 = 0
        var propIC: UInt32 = 0
        var resReg = -1
        var innerMethodIC: UInt32? = nil
        var innerGetter: MatchedArrayGetter? = nil
        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                guard ins.b <= 1, thisReg == -1 else { return nil }
                thisReg = ins.a
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard ins.b == thisReg, propReg == -1 else { return nil }
                propReg = ins.a; propAtom = ins.extAtom; propIC = ins.extIC
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                guard ins.b == propReg, resReg == -1, innerGetter == nil else { return nil }
                resReg = ins.a
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard ins.b == propReg, ins.c == 0, resReg == -1, innerGetter == nil,
                      let cands = spec.nestedCallCandidates[ins.pc] else { return nil }
                var found: MatchedArrayGetter? = nil
                for cid in cands {
                    if let childSpec = inlineLeavesById[cid],
                       let m = matchLengthGetter(childSpec, inlineLeavesById: [:]),
                       m.innerFnId == nil {
                        found = m
                        break
                    }
                }
                guard let inner = found else { return nil }
                innerGetter = inner
                innerMethodIC = ins.extIC
                resReg = ins.a
            case UInt32(CH_OP_RET.rawValue):
                guard ins.a == resReg, resReg != -1 else { return nil }
                if let inner = innerGetter {
                    return MatchedArrayGetter(
                        fnId: spec.fnId,
                        propAtoms: [propAtom] + inner.propAtoms,
                        outerPropIC: propIC,
                        innerMethodIC: innerMethodIC,
                        innerFnId: inner.fnId,
                        arrPropIC: inner.arrPropIC
                    )
                }
                return MatchedArrayGetter(
                    fnId: spec.fnId,
                    propAtoms: [propAtom],
                    outerPropIC: nil,
                    innerMethodIC: nil,
                    innerFnId: nil,
                    arrPropIC: propIC
                )
            default:
                return nil
            }
        }
        return nil
    }

    private static func matchElemGetter(_ spec: InlineLeafSpec, inlineLeavesById: [Int: InlineLeafSpec]) -> MatchedArrayGetter? {
        guard spec.numParams == 1, !spec.allocates, !spec.mutatesExisting, !spec.hasColdBailout,
              spec.inlineNativeCalls.isEmpty, spec.inlineConstructs.isEmpty else {
            return nil
        }
        var thisReg = -1
        var idxRegs: Set<Int> = [0]
        var propReg = -1
        var propAtom: UInt32 = 0
        var propIC: UInt32 = 0
        var resReg = -1
        var innerMethodIC: UInt32? = nil
        var innerGetter: MatchedArrayGetter? = nil
        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                guard ins.b <= 1, thisReg == -1 else { return nil }
                thisReg = ins.a
                idxRegs.remove(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if idxRegs.contains(ins.b) { idxRegs.insert(ins.a) } else { idxRegs.remove(ins.a) }
                if ins.a == thisReg { thisReg = -1 }
                if ins.a == propReg { propReg = -1 }
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard ins.b == thisReg, propReg == -1 else { return nil }
                propReg = ins.a; propAtom = ins.extAtom; propIC = ins.extIC
                idxRegs.remove(ins.a)
            case UInt32(CH_OP_GET_ELEM.rawValue):
                guard ins.b == propReg, idxRegs.contains(ins.c), resReg == -1, innerGetter == nil else { return nil }
                resReg = ins.a
                idxRegs.remove(ins.a)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard ins.b == propReg, ins.c == 1, idxRegs.contains(ins.b + 1),
                      resReg == -1, innerGetter == nil,
                      let cands = spec.nestedCallCandidates[ins.pc] else { return nil }
                var found: MatchedArrayGetter? = nil
                for cid in cands {
                    if let childSpec = inlineLeavesById[cid],
                       let m = matchElemGetter(childSpec, inlineLeavesById: [:]),
                       m.innerFnId == nil {
                        found = m
                        break
                    }
                }
                guard let inner = found else { return nil }
                innerGetter = inner
                innerMethodIC = ins.extIC
                resReg = ins.a
                idxRegs.remove(ins.a)
            case UInt32(CH_OP_RET.rawValue):
                guard ins.a == resReg, resReg != -1 else { return nil }
                if let inner = innerGetter {
                    return MatchedArrayGetter(
                        fnId: spec.fnId,
                        propAtoms: [propAtom] + inner.propAtoms,
                        outerPropIC: propIC,
                        innerMethodIC: innerMethodIC,
                        innerFnId: inner.fnId,
                        arrPropIC: inner.arrPropIC
                    )
                }
                return MatchedArrayGetter(
                    fnId: spec.fnId,
                    propAtoms: [propAtom],
                    outerPropIC: nil,
                    innerMethodIC: nil,
                    innerFnId: nil,
                    arrPropIC: propIC
                )
            default:
                return nil
            }
        }
        return nil
    }

    private static func isNoOpLeaf(_ spec: InlineLeafSpec) -> Bool {
        guard !spec.allocates, !spec.mutatesExisting, !spec.hasColdBailout,
              spec.nestedCallCandidates.isEmpty, spec.inlineNativeCalls.isEmpty, spec.inlineConstructs.isEmpty else {
            return false
        }
        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_RET.rawValue):
                break
            default:
                return false
            }
        }
        return true
    }

    private static func matchDelegatingArrayMethodLoop(
        loopTopPc: Int,
        afterPc: Int,
        header: [DecodedInst],
        condReg: Int,
        body: [DecodedInst],
        atoms: [String],
        inlineLeavesById: [Int: InlineLeafSpec],
        propCandidates: [String: [Int]],
        liveOutAtAfterPc: [Int]?
    ) -> DelegatingArrayMethodLoopSpec? {
        // Header: [optional MOVEs], CALL_METHOD sizeDst = cont.<size>(), LT condReg = counterReg < sizeDst
        guard header.count >= 2, let cmp = header.last,
              cmp.op == UInt32(CH_OP_LT.rawValue), cmp.a == condReg else {
            return nil
        }
        let counterReg = cmp.b
        let sizeDst = cmp.c
        var alias: [Int: Int] = [:]
        var sizeCall: DecodedInst? = nil
        var writtenScratch: Set<Int> = [condReg]
        for ins in header.dropLast() {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                alias[ins.a] = alias[ins.b] ?? ins.b
                writtenScratch.insert(ins.a)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard ins.c == 0, ins.a == sizeDst, sizeCall == nil else { return nil }
                sizeCall = ins
                writtenScratch.insert(ins.a)
            default:
                return nil
            }
        }
        guard let sc = sizeCall else { return nil }
        let containerReg = alias[sc.b] ?? sc.b
        guard containerReg != counterReg else { return nil }

        // Body: [optional MOVEs], CALL_METHOD item = cont.<at>(counter), [optional MOVEs],
        //       CALL_METHOD _ = item.<action>(), INC_REG counter (or LOAD_INT 1; ADD counter)
        var bodyAlias: [Int: Int] = [:]
        var atCall: DecodedInst? = nil
        var actionCall: DecodedInst? = nil
        var incremented = false
        var constOneRegs: Set<Int> = []
        for ins in body {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_MOVE.rawValue):
                guard ins.a != containerReg, ins.a != counterReg else { return nil }
                bodyAlias[ins.a] = bodyAlias[ins.b] ?? ins.b
                constOneRegs.remove(ins.a)
                writtenScratch.insert(ins.a)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                guard ins.sbx == 1, ins.a != containerReg, ins.a != counterReg else { return nil }
                constOneRegs.insert(ins.a)
                bodyAlias.removeValue(forKey: ins.a)
                writtenScratch.insert(ins.a)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                if atCall == nil {
                    guard ins.c == 1 else { return nil }
                    let rcv = bodyAlias[ins.b] ?? ins.b
                    let arg0 = bodyAlias[ins.b + 1] ?? (ins.b + 1)
                    guard rcv == containerReg, arg0 == counterReg,
                          ins.a != containerReg, ins.a != counterReg else { return nil }
                    atCall = ins
                    bodyAlias.removeValue(forKey: ins.a)
                    writtenScratch.insert(ins.a)
                } else if actionCall == nil {
                    guard ins.c == 0, let ac = atCall else { return nil }
                    let rcv = bodyAlias[ins.b] ?? ins.b
                    guard rcv == ac.a, ins.a != containerReg, ins.a != counterReg else { return nil }
                    actionCall = ins
                    bodyAlias.removeValue(forKey: ins.a)
                    writtenScratch.insert(ins.a)
                } else {
                    return nil
                }
            case UInt32(CH_OP_INC_REG.rawValue):
                guard ins.a == counterReg, actionCall != nil, !incremented else { return nil }
                incremented = true
            case UInt32(CH_OP_ADD.rawValue):
                guard ins.a == counterReg, actionCall != nil, !incremented,
                      (ins.b == counterReg && constOneRegs.contains(ins.c)) ||
                      (ins.c == counterReg && constOneRegs.contains(ins.b)) else { return nil }
                incremented = true
            default:
                return nil
            }
        }
        guard let atC = atCall, let actC = actionCall, incremented else { return nil }
        // Scratch registers written inside the loop must not be live after loop exit (only counterReg and condReg are restored).
        writtenScratch.remove(counterReg)
        writtenScratch.remove(condReg)
        if let liveOut = liveOutAtAfterPc {
            for r in liveOut where writtenScratch.contains(r) {
                return nil
            }
        } else {
            return nil
        }

        let sizeAtomIdx = Int(sc.extAtom)
        let atAtomIdx = Int(atC.extAtom)
        let actAtomIdx = Int(actC.extAtom)
        guard sizeAtomIdx < atoms.count, atAtomIdx < atoms.count, actAtomIdx < atoms.count else { return nil }
        let sizeCands = propCandidates[atoms[sizeAtomIdx]] ?? []
        let atCands = propCandidates[atoms[atAtomIdx]] ?? []
        let actCands = propCandidates[atoms[actAtomIdx]] ?? []

        var matchedPair: DelegatingArrayGetterPair? = nil
        outerLoop: for sid in sizeCands {
            guard let sSpec = inlineLeavesById[sid],
                  let sMatch = matchLengthGetter(sSpec, inlineLeavesById: inlineLeavesById) else { continue }
            for aid in atCands {
                guard let aSpec = inlineLeavesById[aid],
                      let aMatch = matchElemGetter(aSpec, inlineLeavesById: inlineLeavesById) else { continue }
                if sMatch.propAtoms == aMatch.propAtoms && (sMatch.innerFnId == nil) == (aMatch.innerFnId == nil) {
                    matchedPair = DelegatingArrayGetterPair(
                        sizeFnId: sMatch.fnId,
                        atFnId: aMatch.fnId,
                        innerSizeFnId: sMatch.innerFnId,
                        innerAtFnId: aMatch.innerFnId,
                        outerSizePropIC: sMatch.outerPropIC,
                        outerAtPropIC: aMatch.outerPropIC,
                        innerSizeMethodIC: sMatch.innerMethodIC,
                        innerAtMethodIC: aMatch.innerMethodIC,
                        arrSizePropIC: sMatch.arrPropIC,
                        arrAtPropIC: aMatch.arrPropIC
                    )
                    break outerLoop
                }
            }
        }
        guard let getterPair = matchedPair else { return nil }

        var actionLeaves: [DelegatingActionLeaf] = []
        for cid in actCands {
            guard let spec = inlineLeavesById[cid],
                  spec.numParams == 0,
                  !spec.allocates,
                  spec.inlineConstructs.isEmpty,
                  spec.inlineNativeCalls.isEmpty else { continue }
            var setICs: [UInt32] = []
            var safe = true
            for ins in spec.insts {
                if ins.op == UInt32(CH_OP_SET_ELEM.rawValue) || ins.op == UInt32(CH_OP_SET_GLOBAL.rawValue) {
                    safe = false; break
                }
                if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                    if !setICs.contains(ins.extIC) { setICs.append(ins.extIC) }
                }
            }
            guard safe else { continue }
            actionLeaves.append(DelegatingActionLeaf(fnId: cid, isNoOp: isNoOpLeaf(spec), setPropICs: setICs))
        }
        guard !actionLeaves.isEmpty else { return nil }

        return DelegatingArrayMethodLoopSpec(
            loopTopPc: loopTopPc,
            afterPc: afterPc,
            counterReg: counterReg,
            containerReg: containerReg,
            condReg: condReg,
            sizeMethodIC: sc.extIC,
            atMethodIC: atC.extIC,
            actionMethodIC: actC.extIC,
            getterPair: getterPair,
            actionLeaves: actionLeaves
        )
    }

    private static func emitDelegatingArrayMethodLoop(
        _ spec: DelegatingArrayMethodLoopSpec,
        curFnId: Int,
        prefix: String,
        into out: inout String
    ) {
        let gp = spec.getterPair
        let is2Hop = gp.innerSizeFnId != nil
        out += "    /* Specialized delegating array method loop @pc \(spec.loopTopPc) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && vm->debugFlags == 0 && vm->gcStress == 0 && ch_is_number(r\(spec.counterReg)) && ch_is_object(r\(spec.containerReg)), 1)) {\n"
        out += "        double _cd = ch_u64_to_f64(r\(spec.counterReg));\n"
        out += "        if (__builtin_expect(_cd >= 0.0 && _cd <= 2147483647.0 && (double)(uint32_t)_cd == _cd, 1)) {\n"
        out += "            uint32_t _ep = vm->picEpoch;\n"
        out += "            uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
        out += "            uint32_t _contOff = ch_as_ptr(r\(spec.containerReg));\n"
        out += "            uint64_t _szCal = CH_ETAG_UNDEFINED, _atCal = CH_ETAG_UNDEFINED;\n"
        out += "            if (__builtin_expect(_contOff != 0u && ch_aot_leaf_get_method(vm, cage, _ep, r\(spec.containerReg), &ics[\(spec.sizeMethodIC)], &_szCal) && ch_aot_leaf_get_method(vm, cage, _ep, r\(spec.containerReg), &ics[\(spec.atMethodIC)], &_atCal) && ch_is_closure(_szCal) && ch_is_closure(_atCal), 1)) {\n"
        out += "                ChCellHeader _szH, _atH;\n"
        out += "                memcpy(&_szH, cage + ch_as_ptr(_szCal), sizeof(_szH));\n"
        out += "                memcpy(&_atH, cage + ch_as_ptr(_atCal), sizeof(_atH));\n"
        out += "                if (__builtin_expect(_szH.extra == _baseFn + \(gp.sizeFnId)u && _atH.extra == _baseFn + \(gp.atFnId)u && (_szH.flags & CH_FLAG_CLASS_CTOR) == 0u && (_atH.flags & CH_FLAG_CLASS_CTOR) == 0u, 1)) {\n"
        out += "                    ChCellHeader _contH; memcpy(&_contH, cage + _contOff, sizeof(_contH));\n"
        out += "                    uint32_t _guardSh0 = _contH.extra;\n"
        out += "                    uint32_t _guardSh1 = UINT32_MAX;\n"
        out += "                    uint32_t _leafOff = _contOff, _leafSh = _guardSh0;\n"
        out += "                    const ChFuncMeta *_arrSzFm = &vm->funcs[_szH.extra];\n"
        out += "                    const ChFuncMeta *_arrAtFm = &vm->funcs[_atH.extra];\n"
        out += "                    int _chainOk = (_contH.kind == CH_CELL_OBJECT && _arrSzFm->ics != NULL && _arrAtFm->ics != NULL);\n"
        out += "                    const uint32_t _ownKE = (_ep << 8) | CH_PIC_OWN_INLINE;\n"
        if is2Hop, let oSzIC = gp.outerSizePropIC, let oAtIC = gp.outerAtPropIC,
           let iSzMIC = gp.innerSizeMethodIC, let iAtMIC = gp.innerAtMethodIC,
           let iSzFn = gp.innerSizeFnId, let iAtFn = gp.innerAtFnId {
            out += "                    if (__builtin_expect(_chainOk, 1)) {\n"
            out += "                        const ChPicEntry *_se = &_arrSzFm->ics[\(oSzIC)].entries[0];\n"
            out += "                        const ChPicEntry *_ae = &_arrAtFm->ics[\(oAtIC)].entries[0];\n"
            out += "                        uint64_t _midVal = CH_ETAG_UNDEFINED;\n"
            out += "                        if (__builtin_expect(_se->shapeId == _guardSh0 && _se->kindEpoch == _ownKE && _ae->shapeId == _guardSh0 && _ae->kindEpoch == _ownKE && _se->slot == _ae->slot, 1)) {\n"
            out += "                            uint32_t _msv; memcpy(&_msv, cage + _contOff + sizeof(ChObjectCell) + (size_t)_se->slot * 4u, 4);\n"
            out += "                            if (__builtin_expect((_msv & CH_STAG_MASK) == CH_STAG_OBJECT && _msv != 0u, 1)) {\n"
            out += "                                _midVal = CH_PTAG_OBJECT | (uint64_t)_msv;\n"
            out += "                                uint64_t _iszCal = CH_ETAG_UNDEFINED, _iatCal = CH_ETAG_UNDEFINED;\n"
            out += "                                if (__builtin_expect(ch_aot_leaf_get_method(vm, cage, _ep, _midVal, &_arrSzFm->ics[\(iSzMIC)], &_iszCal) && ch_aot_leaf_get_method(vm, cage, _ep, _midVal, &_arrAtFm->ics[\(iAtMIC)], &_iatCal) && ch_is_closure(_iszCal) && ch_is_closure(_iatCal), 1)) {\n"
            out += "                                    ChCellHeader _iszH, _iatH, _midH;\n"
            out += "                                    memcpy(&_iszH, cage + ch_as_ptr(_iszCal), sizeof(_iszH));\n"
            out += "                                    memcpy(&_iatH, cage + ch_as_ptr(_iatCal), sizeof(_iatH));\n"
            out += "                                    memcpy(&_midH, cage + _msv, sizeof(_midH));\n"
            out += "                                    if (__builtin_expect(_midH.kind == CH_CELL_OBJECT && _iszH.extra == _baseFn + \(iSzFn)u && _iatH.extra == _baseFn + \(iAtFn)u && (_iszH.flags & CH_FLAG_CLASS_CTOR) == 0u && (_iatH.flags & CH_FLAG_CLASS_CTOR) == 0u, 1)) {\n"
            out += "                                        _leafOff = _msv; _leafSh = _midH.extra; _guardSh1 = _midH.extra;\n"
            out += "                                        _arrSzFm = &vm->funcs[_iszH.extra];\n"
            out += "                                        _arrAtFm = &vm->funcs[_iatH.extra];\n"
            out += "                                        if (_arrSzFm->ics == NULL || _arrAtFm->ics == NULL) _chainOk = 0;\n"
            out += "                                    } else { _chainOk = 0; }\n"
            out += "                                } else { _chainOk = 0; }\n"
            out += "                            } else { _chainOk = 0; }\n"
            out += "                        } else { _chainOk = 0; }\n"
            out += "                    }\n"
        }
        out += "                    if (__builtin_expect(_chainOk, 1)) {\n"
        out += "                        const ChPicEntry *_ase = &_arrSzFm->ics[\(gp.arrSizePropIC)].entries[0];\n"
        out += "                        const ChPicEntry *_aae = &_arrAtFm->ics[\(gp.arrAtPropIC)].entries[0];\n"
        out += "                        if (__builtin_expect(_ase->shapeId == _leafSh && _ase->kindEpoch == _ownKE && _aae->shapeId == _leafSh && _aae->kindEpoch == _ownKE && _ase->slot == _aae->slot, 1)) {\n"
        out += "                            uint32_t _asv; memcpy(&_asv, cage + _leafOff + sizeof(ChObjectCell) + (size_t)_ase->slot * 4u, 4);\n"
        out += "                            if (__builtin_expect((_asv & CH_STAG_MASK) == CH_STAG_OBJECT && _asv != 0u, 1)) {\n"
        out += "                                ChArrayCell _ac; memcpy(&_ac, cage + _asv, sizeof(_ac));\n"
        out += "                                if (__builtin_expect(_ac.header.kind == CH_CELL_ARRAY && (_ac.header.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0u && _ac.header.aux == CH_ELEM_PACKED_SV && _ac.storage != 0u, 1)) {\n"
        out += "                                    ChSmallValueArrayCell _sac; memcpy(&_sac, cage + _ac.storage, sizeof(_sac));\n"
        out += "                                    uint32_t _arrLen = _ac.header.extra;\n"
        out += "                                    if (__builtin_expect(_sac.header.kind == CH_CELL_SV_ARRAY && _arrLen <= _sac.len, 1)) {\n"
        out += "                                        uint32_t _dSh[4], _dProto[4], _dClOff[4], _dLocal[4];\n"
        out += "                                        const ChFuncMeta *_dFm[4];\n"
        out += "                                        int _dCount = 0;\n"
        out += "                                        int _aliasOk = 1;\n"
        out += "                                        const uint32_t _pmKE = (_ep << 8) | CH_PIC_PROTO_METHOD;\n"
        out += "                                        for (int _k = 0; _k < 4; _k++) {\n"
        out += "                                            const ChPicEntry *_pe = &ics[\(spec.actionMethodIC)].entries[_k];\n"
        out += "                                            if ((_pe->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;\n"
        out += "                                            if (_pe->kindEpoch != _pmKE || _pe->slot == 0u) { _aliasOk = 0; break; }\n"
        out += "                                            ChCellHeader _ch; memcpy(&_ch, cage + _pe->slot, sizeof(_ch));\n"
        out += "                                            if ((_ch.flags & CH_FLAG_CLASS_CTOR) != 0u || (_ch.extra & CH_UNMAT_FN_BIT) != 0u || _ch.extra >= vm->numFuncs) { _aliasOk = 0; break; }\n"
        out += "                                            uint32_t _lid = _ch.extra - _baseFn;\n"
        out += "                                            const ChFuncMeta *_lfm = &vm->funcs[_ch.extra];\n"
        out += "                                            int _knownAct = 0;\n"
        out += "                                            switch (_lid) {\n"
        for act in spec.actionLeaves {
            out += "                                            case \(act.fnId)u:\n"
            out += "                                                _knownAct = 1;\n"
            if !act.setPropICs.isEmpty {
                out += "                                                if (_lfm->ics == NULL) { _aliasOk = 0; break; }\n"
                for sic in act.setPropICs {
                    out += "                                                if (_lfm->ics[\(sic)].entries[0].shapeId == CH_PIC_MEGA_SENTINEL) { _aliasOk = 0; break; }\n"
                    out += "                                                for (int _j = 0; _j < 4; _j++) {\n"
                    out += "                                                    const ChPicEntry *_se2 = &_lfm->ics[\(sic)].entries[_j];\n"
                    out += "                                                    if ((_se2->kindEpoch & 0xffu) == CH_PIC_EMPTY) break;\n"
                    out += "                                                    if (_se2->kindEpoch != _ownKE || _se2->shapeId == _guardSh0 || _se2->shapeId == _guardSh1) { _aliasOk = 0; break; }\n"
                    out += "                                                }\n"
                }
            }
            out += "                                                break;\n"
        }
        out += "                                            default: break;\n"
        out += "                                            }\n"
        out += "                                            if (!_knownAct || !_aliasOk) { _aliasOk = 0; break; }\n"
        out += "                                            _dSh[_dCount] = _pe->shapeId;\n"
        out += "                                            _dProto[_dCount] = _pe->aux;\n"
        out += "                                            _dClOff[_dCount] = _pe->slot;\n"
        out += "                                            _dLocal[_dCount] = _lid;\n"
        out += "                                            _dFm[_dCount] = _lfm;\n"
        out += "                                            _dCount++;\n"
        out += "                                        }\n"
        out += "                                        if (__builtin_expect(_aliasOk, 1)) {\n"
        out += "                                            const uint32_t *_svs = (const uint32_t *)(cage + _ac.storage + sizeof(ChSmallValueArrayCell));\n"
        out += "                                            uint32_t _i = (uint32_t)_cd;\n"
        out += "                                            int _bailed = 0;\n"
        out += "                                            int _lastIdx = 0;\n"
        out += "                                            for (; _i < _arrLen; _i++) {\n"
        out += "                                                uint32_t _esv = _svs[_i];\n"
        out += "                                                if (__builtin_expect((_esv & CH_STAG_MASK) != CH_STAG_OBJECT || _esv == 0u, 0)) { _bailed = 1; break; }\n"
        out += "                                                ChObjectCell _coc; memcpy(&_coc, cage + _esv, sizeof(_coc));\n"
        out += "                                                if (__builtin_expect(_coc.header.kind != CH_CELL_OBJECT, 0)) { _bailed = 1; break; }\n"
        out += "                                                uint32_t _esh = _coc.header.extra, _epr = _coc.proto;\n"
        out += "                                                int _mIdx = -1;\n"
        out += "                                                if (__builtin_expect(_dCount > 0 && _dSh[_lastIdx] == _esh && _dProto[_lastIdx] == _epr, 1)) { _mIdx = _lastIdx; }\n"
        out += "                                                else {\n"
        out += "                                                    for (int _k = 0; _k < _dCount; _k++) {\n"
        out += "                                                        if (_dSh[_k] == _esh && _dProto[_k] == _epr) { _mIdx = _k; _lastIdx = _k; break; }\n"
        out += "                                                    }\n"
        out += "                                                }\n"
        out += "                                                if (__builtin_expect(_mIdx < 0, 0)) { _bailed = 1; break; }\n"
        out += "                                                uint64_t _cVal = CH_PTAG_OBJECT | (uint64_t)_esv;\n"
        out += "                                                uint64_t _actRet = CH_ETAG_UNDEFINED;\n"
        out += "                                                int _actOk = 0;\n"
        out += "                                                switch (_dLocal[_mIdx]) {\n"
        for act in spec.actionLeaves {
            if act.isNoOp {
                out += "                                                case \(act.fnId)u: _actOk = 1; break;\n"
            } else {
                out += "                                                case \(act.fnId)u: _actOk = \(prefix)_inl_\(act.fnId)(vm, cage, _dFm[_mIdx], _dClOff[_mIdx], _cVal, &_actRet); break;\n"
            }
        }
        out += "                                                default: break;\n"
        out += "                                                }\n"
        out += "                                                if (__builtin_expect(!_actOk, 0)) { _bailed = 1; break; }\n"
        out += "                                            }\n"
        out += "                                            r\(spec.counterReg) = ch_f64_to_u64_nonan((double)_i);\n"
        out += "                                            if (__builtin_expect(!_bailed, 1)) {\n"
        out += "                                                r\(spec.condReg) = CH_ETAG_FALSE;\n"
        out += "                                                goto L_pc_\(spec.afterPc);\n"
        out += "                                            }\n"
        out += "                                        }\n"
        out += "                                    }\n"
        out += "                                }\n"
        out += "                            }\n"
        out += "                        }\n"
        out += "                    }\n"
        out += "                }\n"
        out += "            }\n"
        out += "        }\n"
        out += "    }\n"
    }

    private static func emitUnboxedInt32Inst(_ ins: DecodedInst, fnConsts: [Double] = [], into out: inout String, indent: String) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            if ins.bx < fnConsts.count {
                let d = fnConsts[ins.bx]
                if d.isFinite && d >= -2147483648.0 && d <= 2147483647.0 && Double(Int32(d)) == d {
                    out += "\(indent)_k\(ins.a) = (int32_t)\(Int64(Int32(d)))LL;\n"
                    return
                }
            }
            out += "\(indent)_k\(ins.a) = (int32_t)consts[\(ins.bx)];\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(indent)_k\(ins.a) = (int32_t)\(ins.sbx);\n"
        case UInt32(CH_OP_MOVE.rawValue):
            if ins.a != ins.b { out += "\(indent)_k\(ins.a) = _k\(ins.b);\n" }
        case UInt32(CH_OP_ADD.rawValue):
            out += "\(indent)if (__builtin_expect(__builtin_add_overflow(_k\(ins.b), _k\(ins.c), &_k\(ins.a)), 0)) { _ovf = 1; break; }\n"
        case UInt32(CH_OP_SUB.rawValue):
            out += "\(indent)if (__builtin_expect(__builtin_sub_overflow(_k\(ins.b), _k\(ins.c), &_k\(ins.a)), 0)) { _ovf = 1; break; }\n"
        case UInt32(CH_OP_BIT_AND.rawValue):
            out += "\(indent)_k\(ins.a) = _k\(ins.b) & _k\(ins.c);\n"
        case UInt32(CH_OP_BIT_OR.rawValue):
            out += "\(indent)_k\(ins.a) = _k\(ins.b) | _k\(ins.c);\n"
        case UInt32(CH_OP_BIT_XOR.rawValue):
            out += "\(indent)_k\(ins.a) = _k\(ins.b) ^ _k\(ins.c);\n"
        case UInt32(CH_OP_SHL.rawValue):
            out += "\(indent)_k\(ins.a) = (int32_t)((uint32_t)_k\(ins.b) << ((uint32_t)_k\(ins.c) & 31u));\n"
        case UInt32(CH_OP_SHR.rawValue):
            out += "\(indent)_k\(ins.a) = _k\(ins.b) >> ((uint32_t)_k\(ins.c) & 31u);\n"
        case UInt32(CH_OP_INC_REG.rawValue):
            out += "\(indent)if (__builtin_expect(__builtin_add_overflow(_k\(ins.a), 1, &_k\(ins.a)), 0)) { _ovf = 1; break; }\n"
        default:
            break
        }
    }

    private static func emitUnboxedInt64Inst(_ ins: DecodedInst, fnConsts: [Double] = [], into out: inout String, indent: String) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            if ins.bx < fnConsts.count {
                let d = fnConsts[ins.bx]
                if d.isFinite && d >= -100_000_000.0 && d <= 100_000_000.0 && Double(Int32(d)) == d {
                    out += "\(indent)_i\(ins.a) = \(Int64(Int32(d)))LL;\n"
                    return
                }
            }
            out += "\(indent)_i\(ins.a) = (int64_t)(int32_t)consts[\(ins.bx)];\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(indent)_i\(ins.a) = (int64_t)\(ins.sbx);\n"
        case UInt32(CH_OP_MOVE.rawValue):
            if ins.a != ins.b { out += "\(indent)_i\(ins.a) = _i\(ins.b);\n" }
        case UInt32(CH_OP_ADD.rawValue):
            out += "\(indent)_i\(ins.a) = _i\(ins.b) + _i\(ins.c);\n"
        case UInt32(CH_OP_SUB.rawValue):
            out += "\(indent)_i\(ins.a) = _i\(ins.b) - _i\(ins.c);\n"
        case UInt32(CH_OP_BIT_AND.rawValue):
            out += "\(indent)_i\(ins.a) = (int64_t)((int32_t)_i\(ins.b) & (int32_t)_i\(ins.c));\n"
        case UInt32(CH_OP_BIT_OR.rawValue):
            out += "\(indent)_i\(ins.a) = (int64_t)((int32_t)_i\(ins.b) | (int32_t)_i\(ins.c));\n"
        case UInt32(CH_OP_BIT_XOR.rawValue):
            out += "\(indent)_i\(ins.a) = (int64_t)((int32_t)_i\(ins.b) ^ (int32_t)_i\(ins.c));\n"
        case UInt32(CH_OP_INC_REG.rawValue):
            out += "\(indent)_i\(ins.a) += 1;\n"
        default:
            break
        }
    }

    private static func emitUnboxedNumericInst(_ ins: DecodedInst, into out: inout String, indent: String) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            out += "\(indent)_d\(ins.a) = consts[\(ins.bx)];\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(indent)_d\(ins.a) = (double)\(ins.sbx);\n"
        case UInt32(CH_OP_MOVE.rawValue):
            if ins.a != ins.b { out += "\(indent)_d\(ins.a) = _d\(ins.b);\n" }
        case UInt32(CH_OP_ADD.rawValue):
            out += "\(indent)_d\(ins.a) = _d\(ins.b) + _d\(ins.c);\n"
        case UInt32(CH_OP_SUB.rawValue):
            out += "\(indent)_d\(ins.a) = _d\(ins.b) - _d\(ins.c);\n"
        case UInt32(CH_OP_MUL.rawValue):
            out += "\(indent)_d\(ins.a) = _d\(ins.b) * _d\(ins.c);\n"
        case UInt32(CH_OP_DIV.rawValue):
            out += "\(indent)_d\(ins.a) = _d\(ins.b) / _d\(ins.c);\n"
        case UInt32(CH_OP_MOD.rawValue):
            out += "\(indent)_d\(ins.a) = fmod(_d\(ins.b), _d\(ins.c));\n"
        case UInt32(CH_OP_NEG.rawValue):
            out += "\(indent)_d\(ins.a) = -_d\(ins.b);\n"
        case UInt32(CH_OP_BIT_AND.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) & ch_f64_to_i32(_d\(ins.c)));\n"
        case UInt32(CH_OP_BIT_OR.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) | ch_f64_to_i32(_d\(ins.c)));\n"
        case UInt32(CH_OP_BIT_XOR.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) ^ ch_f64_to_i32(_d\(ins.c)));\n"
        case UInt32(CH_OP_SHL.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(int32_t)((uint32_t)ch_f64_to_i32(_d\(ins.b)) << (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
        case UInt32(CH_OP_SHR.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(ch_f64_to_i32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
        case UInt32(CH_OP_USHR.rawValue):
            out += "\(indent)_d\(ins.a) = (double)(ch_f64_to_u32(_d\(ins.b)) >> (ch_f64_to_u32(_d\(ins.c)) & 31u));\n"
        case UInt32(CH_OP_INC_REG.rawValue):
            out += "\(indent)_d\(ins.a) += 1.0;\n"
        default:
            break
        }
    }
}
