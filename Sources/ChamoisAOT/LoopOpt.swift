import CChamoisABI
import ChamoisCore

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
    /// The `GET_PROP` that reads the method for a tail call of a method (`joinMethodTailCalls`). The call then
    /// has its atom and its property cache in `extAtom` and `extIC`.
    let methodPc: Int?

    init(
        pc: Int, len: Int, op: UInt32, a: Int, b: Int, c: Int, bx: Int, sbx: Int,
        extAtom: UInt32, extIC: UInt32,
        switchTargets: [Int] = [],
        methodPc: Int? = nil
    ) {
        self.pc = pc; self.len = len; self.op = op
        self.a = a; self.b = b; self.c = c; self.bx = bx; self.sbx = sbx
        self.extAtom = extAtom; self.extIC = extIC
        self.switchTargets = switchTargets
        self.methodPc = methodPc
    }
}

/// The instructions of a function. A tail call of a method has the form of a normal method call when
/// `methodArguments` permits it (`joinMethodTailCalls`), so an instruction can differ from the words in `code`.
func decodeInstructions(_ code: [UInt32], methodArguments: MethodCallArguments = .independent) -> [DecodedInst] {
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
    joinMethodTailCalls(&out, arguments: methodArguments)
    return out
}

/// Detected counted loop specialization ready for C11 emission.
///
/// Each form reads the variables from outside the loop (`LoopOperand`) one time before the loop, checks
/// them, and runs whole steps. When a check fails in a step, the registers get the values from the top of
/// that step, and the general loop continues there.
// @ref LLP 0004#counted-loops -- a loop matches by the values of its registers after one step
enum SpecializedLoop {
    /// Pure numeric single-block loop (all registers unboxed to C `double` / `uint32_t`).
    case pureNumeric(NumericLoop)
    /// Vectorizable `Uint8Array` / `PackedDouble` counted sum loop with hoisted variable/buffer/bounds
    /// checks so Clang auto-vectorizes on arm64 NEON.
    case typedArraySum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limit: LoopLimit,
        accReg: Int,
        array: LoopOperand
    )
    /// Polymorphic `arr[i & mask].prop` or `arr[i].prop` accumulation loop with hoisted
    /// array storage pointer, unboxed counter/accumulator, and direct 4-entry inline PIC.
    case objArrayPropSum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limit: LoopLimit,
        accReg: Int,
        array: LoopOperand,
        maskConst: UInt32?, // nil means direct index `_idx`, non-nil means `_idx & mask`
        propICs: [UInt32],
        addsPropertiesFirst: Bool // `s += o.x + o.y`, and not `s = s + o.x + o.y`
    )
    /// Counted numeric loop with one `CALL` or `CALL_METHOD` of a function that does not change in the loop:
    /// a read-only `InlineLeafSpec` or a TypeScript `UnboxedNumSpec`. The loop checks the callee, the inline
    /// cache of the method, and the functions that an `UnboxedNumSpec` calls one time before the first step.
    case hoistedCall(NumericLoop, CallInLoop, leaves: [InlineLeafSpec], specs: [UnboxedNumSpec])
    /// Counted loop accumulating `leaf(arr[i])` over a `CH_ELEM_PACKED_SV` object array where `leaf` is a
    /// read-only 1-arg `InlineLeafSpec`. Uses fused-shape dispatch (1 shape check per object across all GET_PROPs).
    case arrayElemLeafSum(
        loopTopPc: Int,
        afterPc: Int,
        counterReg: Int,
        limit: LoopLimit,
        accReg: Int,
        array: LoopOperand,
        callee: LoopOperand,
        candidateLeaves: [InlineLeafSpec]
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

/// A counted loop whose registers all hold numbers.
struct NumericLoop {
    let loopTopPc: Int
    let afterPc: Int
    let header: [DecodedInst]
    let condReg: Int
    /// The body. A loop with a call has the instructions before the call here, and the others in `CallInLoop`.
    let body: [DecodedInst]
    /// The variables from outside the function, for `NumericLoopCode.loadVariableOp`.
    let variables: [LoopOperand]
    /// The registers that a step reads before it writes them.
    let liveIn: [Int]
    let written: [Int]
    /// Registers in `written` with a value from before the loop that later code can read. They get no new
    /// value when the loop makes no step.
    let keptWithoutStep: Set<Int>

    var allRegs: [Int] { Set(liveIn + written + [condReg]).sorted() }
}

struct CallInLoop {
    let callee: LoopOperand
    let inst: DecodedInst
    let after: [DecodedInst]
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

struct TernaryPropGetterSpec {
    let fnId: Int
    let condPropIC: UInt32
    let globalIC: UInt32
    let globalPropIC: UInt32
    let truePropIC: UInt32
    let falsePropIC: UInt32
}

struct TernaryPropCopySpec {
    let outMethodIC: UInt32
    let inMethodIC: UInt32
    let outGetter: TernaryPropGetterSpec
    let inGetter: TernaryPropGetterSpec
    let getPropIC: UInt32
    let setPropIC: UInt32
}

struct DelegatingActionLeaf {
    let fnId: Int
    let isNoOp: Bool
    let setPropICs: [UInt32]
    let ternaryCopy: TernaryPropCopySpec?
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

            let liveAtTop = liveAtPc(loopTopPc).map { Set($0) }
            let liveAfter = liveAtPc(afterPc).map { Set($0) }
            // The matchers for loops that read arrays need the liveness of the registers.
            let step: LoopStep? = liveAtTop != nil && liveAfter != nil
                ? LoopStep(header: header, condReg: condReg, body: body, consts: consts) : nil
            let accumulation = step?.countedAccumulator(liveAtTop: liveAtTop ?? [], liveAfter: liveAfter ?? [])

            // Check Pattern 2 first: TypedArray / PackedDouble sum loop (for Uint8Array & unhinted PackedDouble;
            // let non-Uint8 hinted TypedArrays such as Float64Array / Int32Array fall through to `typedArrayKernel`).
            if let step, let accumulation,
               let taLoop = matchTypedArraySum(loopTopPc: loopTopPc, afterPc: afterPc, step: step, loop: accumulation) {
                var preferGeneralKernel = false
                if case .typedArraySum(_, _, _, _, _, let array) = taLoop,
                   let arrReg = array.register,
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
            if let step, let accumulation,
               let objLoop = matchObjArrayPropSum(loopTopPc: loopTopPc, afterPc: afterPc, step: step, loop: accumulation) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = objLoop
                continue
            }

            // Check Pattern 5: Array-element + read-only 1-arg InlineLeaf sum loop (`j1-1shape`/`2shape`/`4shape`)
            if let step, let accumulation,
               let arrLeaf = matchArrayElemLeafSum(
                   loopTopPc: loopTopPc, afterPc: afterPc, step: step, loop: accumulation, readOnlyLeaves: readOnlyLeaves) {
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

            guard let code = NumericLoopCode(
                header: header, body: body,
                isLiveAtTop: { liveAtTop?.contains($0) ?? true }, isLiveAfter: { liveAfter?.contains($0) ?? true }
            ) else { continue }

            if let (loop, call) = matchCallLoop(loopTopPc: loopTopPc, afterPc: afterPc, code: code, condReg: condReg, liveAtTop: liveAtTop, liveAfter: liveAfter) {
                // Check Pattern 4: a hoisted call of an InlineLeaf (`m-call0`/`1`/`3`/`method`) or of an
                // UnboxedNumSpec (direct C double call, up to 8 args + nested helpers)
                let leaves = readOnlyLeaves.filter { $0.numParams == call.inst.c }
                let specs = unboxedList.filter { $0.numParams == call.inst.c }
                if !(leaves.isEmpty && specs.isEmpty) && specs.count <= 16 {
                    labelPcs.insert(afterPc)
                    result[loopTopPc] = .hoistedCall(loop, call, leaves: leaves, specs: specs)
                }
                continue
            }

            // Check Pattern 1: General pure numeric loop
            if let loop = matchPureNumericLoop(loopTopPc: loopTopPc, afterPc: afterPc, code: code, condReg: condReg, liveAtTop: liveAtTop) {
                labelPcs.insert(afterPc)
                result[loopTopPc] = .pureNumeric(loop)
            }
        }
        return result
    }

    private typealias Accumulation = (counter: Int, limit: LoopValue, accumulator: Int, sum: LoopValue)

    /// The value that a step adds to the accumulator (`s + v` or `v + s`: both operands are numbers).
    private static func addend(_ loop: Accumulation) -> LoopValue? {
        guard case .add(let l, let r) = loop.sum else { return nil }
        if l == .initial(loop.accumulator) { return r }
        if r == .initial(loop.accumulator) { return l }
        return nil
    }

    // Pattern 2: `s += arr[i]`
    private static func matchTypedArraySum(loopTopPc: Int, afterPc: Int, step: LoopStep, loop: Accumulation) -> SpecializedLoop? {
        guard let element = addend(loop), case .element(let arrayValue, index: .initial(loop.counter)) = element,
              let array = step.invariantOperand(arrayValue),
              let limit = step.loopLimit(loop.limit, array: arrayValue),
              step.reads.isSubset(of: [arrayValue, element, .length(arrayValue), loop.limit]) else { return nil }
        return .typedArraySum(
            loopTopPc: loopTopPc, afterPc: afterPc, counterReg: loop.counter, limit: limit, accReg: loop.accumulator, array: array)
    }

    // Pattern 3: `s += arr[i].x`, `s = s + arr[i].x + arr[i].y`, `s += arr[i].x + arr[i].y`, also with `arr[i & mask]`
    private static func matchObjArrayPropSum(loopTopPc: Int, afterPc: Int, step: LoopStep, loop: Accumulation) -> SpecializedLoop? {
        let acc = LoopValue.initial(loop.accumulator)
        let properties: [LoopValue]
        var addsPropertiesFirst = false
        switch loop.sum {
        case .add(acc, .add(let p, let q)):
            properties = [p, q]
            addsPropertiesFirst = true
        case .add(.add(acc, let p), let q):
            properties = [p, q]
        case .add(acc, let p):
            properties = [p]
        default:
            return nil
        }
        guard case .property(let object, _) = properties[0],
              case .element(let arrayValue, index: let index) = object,
              let array = step.invariantOperand(arrayValue),
              let limit = step.loopLimit(loop.limit, array: arrayValue) else { return nil }
        var ics: [UInt32] = []
        for p in properties {
            guard case .property(object, _) = p, let ic = step.propertyCaches[p] else { return nil }
            ics.append(ic)
        }
        var maskConst: UInt32? = nil
        switch index {
        case .initial(loop.counter):
            break
        case .and(.initial(loop.counter), let mask), .and(let mask, .initial(loop.counter)):
            guard let m = mask.number.flatMap({ Int32(exactly: $0) }), m >= 0 else { return nil }
            maskConst = UInt32(m)
        default:
            return nil
        }
        guard step.reads.isSubset(of: Set(properties + [arrayValue, object, .length(arrayValue), loop.limit])) else { return nil }
        return .objArrayPropSum(
            loopTopPc: loopTopPc, afterPc: afterPc, counterReg: loop.counter, limit: limit, accReg: loop.accumulator,
            array: array, maskConst: maskConst, propICs: ics, addsPropertiesFirst: addsPropertiesFirst)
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
             UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_INC_REG.rawValue), NumericLoopCode.loadVariableOp:
            return true
        default:
            return false
        }
    }

    /// The registers that a numeric loop reads before it writes them, and all registers that it writes.
    private static func registerUse(_ insts: [DecodedInst], condReg: Int) -> (liveIn: Set<Int>, written: Set<Int>) {
        var liveIn: Set<Int> = []
        var written: Set<Int> = []
        for ins in insts {
            for r in NumericLoopCode.registersRead(by: ins) ?? [] where !written.contains(r) { liveIn.insert(r) }
            written.insert(ins.a)
        }
        // The condition is a boolean and not a number. The loop ends with `false` in its register.
        liveIn.remove(condReg)
        written.remove(condReg)
        return (liveIn, written)
    }

    private static func isNumericHeader(_ header: [DecodedInst], condReg: Int) -> Bool {
        guard let cmp = header.last, cmp.a == condReg else { return false }
        switch cmp.op {
        case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
            return header.dropLast().allSatisfy { isPureNumericOp($0.op) }
        default:
            return false
        }
    }

    /// Registers that keep a value from before the loop when the loop makes no step.
    private static func keptWithoutStep(header: [DecodedInst], liveIn: Set<Int>, written: Set<Int>, liveAtTop: Set<Int>?) -> Set<Int> {
        let kept = written.subtracting(liveIn).subtracting(header.map(\.a))
        return liveAtTop.map { kept.intersection($0) } ?? kept
    }

    private static func matchPureNumericLoop(
        loopTopPc: Int, afterPc: Int, code: NumericLoopCode, condReg: Int, liveAtTop: Set<Int>?
    ) -> NumericLoop? {
        guard isNumericHeader(code.header, condReg: condReg), code.body.allSatisfy({ isPureNumericOp($0.op) }) else { return nil }
        let (liveIn, written) = registerUse(code.header + code.body, condReg: condReg)
        return NumericLoop(
            loopTopPc: loopTopPc, afterPc: afterPc, header: code.header, condReg: condReg, body: code.body, variables: code.variables,
            liveIn: liveIn.sorted(), written: written.sorted(),
            keptWithoutStep: keptWithoutStep(header: code.header, liveIn: liveIn, written: written, liveAtTop: liveAtTop))
    }

    /// Pattern 4: a numeric loop with one `CALL` or `CALL_METHOD` of a function that does not change in the loop.
    private static func matchCallLoop(
        loopTopPc: Int, afterPc: Int, code: NumericLoopCode, condReg: Int, liveAtTop: Set<Int>?, liveAfter: Set<Int>?
    ) -> (NumericLoop, CallInLoop)? {
        func isCall(_ ins: DecodedInst) -> Bool {
            ins.op == UInt32(CH_OP_CALL.rawValue) || ins.op == UInt32(CH_OP_CALL_METHOD.rawValue)
        }
        let header = code.header
        guard isNumericHeader(header, condReg: condReg),
              let callIdx = code.body.firstIndex(where: isCall) else { return nil }
        let callInst = code.body[callIdx]
        var before = Array(code.body[..<callIdx])
        let after = Array(code.body[(callIdx + 1)...])
        let calleeReg = callInst.b
        guard callInst.a != calleeReg else { return nil }

        // The callee is a register that no step writes, or the last instruction that writes its register
        // before the call loads it. The loop reads it one time, and the instruction is not a part of the
        // numeric code. The register then holds no number between that instruction and the next header.
        var callee = LoopOperand.register(calleeReg)
        if let loadIdx = before.firstIndex(where: { $0.a == calleeReg }) {
            let load = before.remove(at: loadIdx)
            switch load.op {
            case NumericLoopCode.loadVariableOp:
                callee = code.variables[load.bx]
            case UInt32(CH_OP_MOVE.rawValue):
                callee = .register(load.b)
            default:
                return nil
            }
            // Later code must not read the callee from its register, because the loop does not write it there.
            guard let liveAtTop, let liveAfter, !liveAtTop.contains(calleeReg) else { return nil }
            let headerWrites = header.contains { $0.a == calleeReg }
            if !headerWrites && liveAfter.contains(calleeReg) { return nil }
        } else if header.contains(where: { $0.a == calleeReg }) {
            return nil
        }
        for ins in before + after {
            guard isPureNumericOp(ins.op), ins.a != calleeReg, let reads = NumericLoopCode.registersRead(by: ins), !reads.contains(calleeReg) else { return nil }
        }
        if callee == .register(calleeReg), header.contains(where: { NumericLoopCode.registersRead(by: $0)?.contains(calleeReg) ?? true }) { return nil }

        // A number is not a function, so a variable is the callee or a numeric operand.
        let numericLoads = (header + before + after).filter { $0.op == NumericLoopCode.loadVariableOp }.map { code.variables[$0.bx] }
        if numericLoads.contains(callee) { return nil }

        var (liveIn, written) = registerUse(header + before + [callInst] + after, condReg: condReg)
        liveIn.remove(calleeReg)
        switch callee {
        case .register(let r), .registerCell(let r):
            if r == condReg || liveIn.contains(r) || written.contains(r) { return nil }
        default:
            break
        }
        // When a step stops at the call, all registers must still have the values from the top of the step.
        guard liveIn.isDisjoint(with: Set((header.dropLast() + before).map(\.a))) else { return nil }
        let loop = NumericLoop(
            loopTopPc: loopTopPc, afterPc: afterPc, header: header, condReg: condReg, body: before, variables: code.variables,
            liveIn: liveIn.sorted(), written: written.sorted(),
            keptWithoutStep: keptWithoutStep(header: header, liveIn: liveIn, written: written, liveAtTop: liveAtTop))
        return (loop, CallInLoop(callee: callee, inst: callInst, after: after))
    }

    // Pattern 5: `s += leaf(arr[i])` over an object array (`j1-1shape`/`2shape`/`4shape`)
    private static func matchArrayElemLeafSum(
        loopTopPc: Int, afterPc: Int, step: LoopStep, loop: Accumulation, readOnlyLeaves: [InlineLeafSpec]
    ) -> SpecializedLoop? {
        let candidates = readOnlyLeaves.filter { $0.numParams == 1 }
        guard !candidates.isEmpty,
              let call = addend(loop), case .call(let calleeValue, argument: let element) = call,
              case .element(let arrayValue, index: .initial(loop.counter)) = element,
              let callee = step.invariantOperand(calleeValue),
              let array = step.invariantOperand(arrayValue),
              let limit = step.loopLimit(loop.limit, array: arrayValue),
              step.reads.isSubset(of: [calleeValue, arrayValue, element, call, .length(arrayValue), loop.limit]) else { return nil }
        return .arrayElemLeafSum(
            loopTopPc: loopTopPc, afterPc: afterPc, counterReg: loop.counter, limit: limit, accReg: loop.accumulator,
            array: array, callee: callee, candidateLeaves: candidates)
    }

    /// Analyze whether a 1-arg read-only `InlineLeafSpec` is a straight-line single-object numeric
    /// property computation (e.g. `dot(o) { return o.x * o.y + o.y * o.z + o.z * o.x; }`), enabling
    /// fused-shape dispatch (1 shape check per object instead of 1 PIC search per property read).
    private struct FusedPropLeaf {
        let propICs: [UInt32]              // deduplicated by extAtom: 1 PIC per distinct property name on r0
        let instToPropIdx: [Int: Int]      // inst.pc -> index into deduplicated propICs
        let insts: [DecodedInst]
        let numRegs: Int
        /// The largest absolute value of the result when all properties are integers in [-32768, 32767] and
        /// all steps are exact in `int64_t` and `double`. Nil when the function has other operations.
        let smiResultBound: Double?
    }

    private static func smiResultBound(_ insts: [DecodedInst]) -> Double? {
        var bounds: [Int: Double] = [:]
        for ins in insts {
            let b = bounds[ins.b] ?? 0, c = bounds[ins.c] ?? 0
            let result: Double
            switch ins.op {
            case UInt32(CH_OP_GET_PROP.rawValue): result = 32768
            case UInt32(CH_OP_LOAD_INT.rawValue): result = abs(Double(ins.sbx))
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue): result = b
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue): result = b + c
            case UInt32(CH_OP_MUL.rawValue): result = b * c
            case UInt32(CH_OP_RET.rawValue): return bounds[ins.a]
            default: return nil
            }
            if result > 9_007_199_254_740_992 { return nil }
            bounds[ins.a] = result
        }
        return nil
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
            smiResultBound: smiInt64Ok ? smiResultBound(liveInsts) : nil
        )
    }

    /// A function without branches that calculates only with integers, so a loop can contain its instructions
    /// with `int64_t` values (Clang can vectorize them).
    private struct Int64Leaf {
        let insts: [DecodedInst]
        let result: Int
        let numRegs: Int

        /// `insts` are all instructions of the function. Those after the first `RET` never run.
        init?(_ insts: [DecodedInst], numRegs: Int) {
            var undefRegs: Set<Int> = []
            var live: [DecodedInst] = []
            for ins in insts {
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
                    self.insts = live
                    self.result = ins.a
                    self.numRegs = numRegs
                    return
                default:
                    return nil
                }
            }
            return nil
        }
    }

    // MARK: - C11 Emission for Specialized Loops

    /// Where the code around a numeric loop keeps the registers.
    enum Registers {
        /// `uint64_t r<n>` with boxed values, in the native code of a function.
        case boxed
        /// `double d<n>`, in the helper of an `UnboxedNumSpec`. All values are numbers.
        case unboxed

        func number(_ r: Int) -> String {
            switch self {
            case .boxed: "ch_u64_to_f64(r\(r))"
            case .unboxed: "d\(r)"
            }
        }

        func store(_ value: String, in r: Int) -> String {
            switch self {
            case .boxed: "r\(r) = ch_f64_to_u64(\(value));"
            case .unboxed: "d\(r) = \(value);"
            }
        }

        /// The end of a loop: its condition is false.
        func exit(_ loop: NumericLoop) -> String {
            switch self {
            case .boxed: "r\(loop.condReg) = CH_ETAG_FALSE; goto L_pc_\(loop.afterPc);"
            case .unboxed: "d\(loop.condReg) = 0.0; goto L_un_\(loop.afterPc);"
            }
        }

        /// A C condition: the loop can start.
        func entryCheck(_ loop: NumericLoop) -> String {
            switch self {
            case .boxed: "__builtin_expect(\((["!vm->hasFuelLimit"] + loop.liveIn.map { "ch_is_number(r\($0))" }).joined(separator: " && ")), 1)"
            case .unboxed: "1"
            }
        }
    }

    /// Emits the loads of the variables of a numeric loop as `double _n<k>`, and opens a block that runs
    /// when all of them are numbers. The caller closes it.
    private static func emitNumericVariables(_ loop: NumericLoop, code: [DecodedInst], indent: String, into out: inout String) {
        let used = Set(code.filter { $0.op == NumericLoopCode.loadVariableOp }.map(\.bx)).sorted()
        if used.isEmpty {
            out += "\(indent){\n"
            return
        }
        out += "\(indent)int _ok = 1;\n"
        for k in used { loop.variables[k].emitLoad(into: "_nv\(k)", ok: "_ok", indent: indent, to: &out) }
        out += "\(indent)if (__builtin_expect(_ok\(used.map { " && ch_is_number(_nv\($0))" }.joined()), 1)) {\n"
        for k in used { out += "\(indent)    double _n\(k) = ch_u64_to_f64(_nv\(k));\n" }
    }

    /// Writes the registers back after a numeric loop with the C variables `<prefix><register>`.
    private static func emitWriteBack(_ loop: NumericLoop, prefix: String, registers: Registers, indent: String, into out: inout String) {
        for r in loop.written where !loop.keptWithoutStep.contains(r) {
            out += "\(indent)\(registers.store("(double)\(prefix)\(r)", in: r))\n"
        }
        if !loop.keptWithoutStep.isEmpty {
            out += "\(indent)if (_stepped) {\n"
            for r in loop.keptWithoutStep.sorted() {
                out += "\(indent)    \(registers.store("(double)\(prefix)\(r)", in: r))\n"
            }
            out += "\(indent)}\n"
        }
    }

    /// A C condition: `double` values are 32-bit integers and not -0.
    private static func int32Check(_ names: [String]) -> String {
        names.map { "(\($0) >= -2147483648.0 && \($0) <= 2147483647.0 && (double)(int32_t)\($0) == \($0) && ch_f64_to_u64(\($0)) != UINT64_C(0x8000000000000000))" }
            .joined(separator: " && ")
    }

    /// The start values of a numeric loop with integers, as `double _in<register>`.
    private static func emitIntegerInputs(_ loop: NumericLoop, registers: Registers, indent: String, into out: inout String) {
        for r in loop.liveIn { out += "\(indent)double _in\(r) = \(registers.number(r));\n" }
    }

    private static func usedVariables(_ insts: [DecodedInst]) -> [Int] {
        Set(insts.filter { $0.op == NumericLoopCode.loadVariableOp }.map(\.bx)).sorted()
    }

    /// Emits the array (`_arrV`, `_arrOff`, `_hdr`), the start and end of the loop (`_start`, `_end`), and
    /// opens a block that runs when the array is an object, and the limit and the counter are indexes.
    /// `extra` emits other loads that set `_ok`. The caller closes three blocks.
    private static func emitArrayLoopStart(
        counterReg: Int, limit: LoopLimit, accReg: Int, array: LoopOperand, into out: inout String, extra: (inout String) -> Void = { _ in }
    ) {
        out += "    if (__builtin_expect(!vm->hasFuelLimit && ch_is_number(r\(counterReg)) && ch_is_number(r\(accReg)), 1)) {\n"
        out += "        int _ok = 1;\n"
        array.emitLoad(into: "_arrV", ok: "_ok", indent: "        ", to: &out)
        let limitExpr: String
        switch limit {
        case .constant(let d):
            limitExpr = d.isFinite ? String(d) : "-1.0"
        case .arrayLength:
            limitExpr = "(double)_hdr.extra"
        case .operand(let operand):
            operand.emitLoad(into: "_limV", ok: "_ok", indent: "        ", to: &out)
            out += "        _ok = _ok && ch_is_number(_limV);\n"
            limitExpr = "ch_u64_to_f64(_limV)"
        }
        extra(&out)
        out += "        if (__builtin_expect(_ok && ch_is_object(_arrV), 1)) {\n"
        out += "            uint32_t _arrOff = ch_as_ptr(_arrV);\n"
        out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _arrOff, sizeof(_hdr));\n"
        out += "            double _di = ch_u64_to_f64(r\(counterReg));\n"
        out += "            double _dn = ceil(\(limitExpr));\n"
        out += "            if (_di >= 0.0 && _dn > _di && _dn <= 2147483647.0 && (double)(uint32_t)_di == _di && (double)(uint32_t)_dn == _dn) {\n"
        out += "                uint32_t _start = (uint32_t)_di, _end = (uint32_t)_dn;\n"
    }

    /// A C condition: the integers of a sum can be added in a different order, because no result is rounded.
    /// The largest absolute value of the sum of the added integers is `growth`.
    private static func exactSumCheck(_ acc: String, growth: String) -> String {
        "(\(acc) == trunc(\(acc)) && fabs(\(acc)) + \(growth) <= 9007199254740992.0 && ch_f64_to_u64(\(acc)) != UINT64_C(0x8000000000000000))"
    }

    /// Whether all instructions are in `ops` and all constants are 32-bit integers.
    private static func usesOnly(_ insts: [DecodedInst], shifts: Bool, consts: [Double]) -> Bool {
        insts.allSatisfy { ins in
            switch ins.op {
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                guard ins.bx < consts.count, let i = Int32(exactly: consts[ins.bx]) else { return false }
                return i != 0 || consts[ins.bx].sign == .plus
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
                 UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_INC_REG.rawValue), NumericLoopCode.loadVariableOp:
                return true
            case UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue):
                return shifts
            default:
                return false
            }
        }
    }

    private static func comparison(_ cmp: DecodedInst) -> String {
        switch cmp.op {
        case UInt32(CH_OP_LT.rawValue): "<"
        case UInt32(CH_OP_LE.rawValue): "<="
        case UInt32(CH_OP_GT.rawValue): ">"
        default: ">="
        }
    }

    /// The steps of a numeric loop with C variables of one type (`_i`, `_k`, or `_d` and the register).
    /// `call` emits the instructions of a call and the instructions after it.
    private static func emitSteps(
        _ loop: NumericLoop, prefix: String, indent: String, into out: inout String,
        emit: (DecodedInst, inout String, String) -> Void, call: (inout String, String) -> Void = { _, _ in }
    ) {
        let cmp = loop.header.last!
        out += "\(indent)for (;;) {\n"
        for ins in loop.header.dropLast() { emit(ins, &out, indent + "    ") }
        out += "\(indent)    if (!(\(prefix)\(cmp.b) \(comparison(cmp)) \(prefix)\(cmp.c))) break;\n"
        for ins in loop.body { emit(ins, &out, indent + "    ") }
        call(&out, indent + "    ")
        if !loop.keptWithoutStep.isEmpty { out += "\(indent)    _stepped = 1;\n" }
        out += "\(indent)}\n"
    }

    /// The integers that a numeric loop without calls can use instead of `double` values.
    private enum IntegerVersion {
        /// `int32_t`, with a check for an overflow in each addition.
        case checked32
        /// `int64_t`, when the C condition `bound` is true at the start of the loop.
        case exact64(bound: String)
    }

    private static func integerVersion(_ loop: NumericLoop, consts: [Double]) -> IntegerVersion? {
        let insts = Array(loop.header.dropLast()) + loop.body
        guard let cmp = loop.header.last, cmp.op == UInt32(CH_OP_LT.rawValue), usesOnly(insts, shifts: true, consts: consts) else { return nil }

        // Loop-carried bitwise+add loops (e.g. `h = (h ^ (i & 255)) + ...`): keeping a live-in written
        // non-counter accumulator in `int32_t` with `__builtin_add_overflow` eliminates ARM64 `sxtw`
        // sign-extension on the loop-carried dependency chain (2 cycles vs 4 cycles), while pure reduction
        // loops like `s += i & 1` stay on the NEON-vectorizable `int64_t` path.
        let stateRegs = Set(loop.liveIn.filter { loop.written.contains($0) && $0 != cmp.b })
        var aliases: [Int: Int] = [:]
        for ins in loop.body {
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue):
                aliases[ins.a] = aliases[ins.b] ?? ins.b
            case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue):
                if stateRegs.contains(aliases[ins.b] ?? ins.b) || stateRegs.contains(aliases[ins.c] ?? ins.c) { return .checked32 }
                aliases.removeValue(forKey: ins.a)
            default:
                aliases.removeValue(forKey: ins.a)
            }
        }
        // 64-bit integers (Clang can vectorize the loop) when all inputs are 32-bit integers and no value
        // can become larger than 2^53.
        guard usesOnly(insts, shifts: false, consts: consts) else { return nil }
        return IntegerLoopBound.condition(
            header: loop.header, beforeCall: loop.body, liveIn: loop.liveIn, written: loop.written, consts: consts,
            register: { "_in\($0)" }, variable: { "_n\($0)" }
        ).map { .exact64(bound: $0) }
    }

    private static func emitPureNumericLoop(_ loop: NumericLoop, fnConsts: [Double], registers: Registers = .boxed, into out: inout String) {
        let insts = Array(loop.header.dropLast()) + loop.body
        let integerNames = loop.liveIn.map { "_in\($0)" } + usedVariables(insts).map { "_n\($0)" }
        let steppedDecl = loop.keptWithoutStep.isEmpty ? "" : "int _stepped = 0; "
        out += "    /* Specialized unboxed numeric loop @pc \(loop.loopTopPc) */\n"
        out += "    if (\(registers.entryCheck(loop))) {\n"
        emitNumericVariables(loop, code: insts, indent: "        ", into: &out)

        let i2 = "            ", i3 = "                "
        switch integerVersion(loop, consts: fnConsts) {
        case .checked32:
            let state = loop.liveIn.filter { loop.written.contains($0) }
            emitIntegerInputs(loop, registers: registers, indent: i2, into: &out)
            out += "\(i2)if (__builtin_expect(\(int32Check(integerNames)), 1)) {\n"
            for r in loop.allRegs {
                out += "\(i3)int32_t _k\(r) = \(loop.liveIn.contains(r) ? "(int32_t)_in\(r)" : "0"); (void)_k\(r);\n"
            }
            for r in state { out += "\(i3)int32_t _sv\(r) = _k\(r);\n" }
            out += "\(i3)\(steppedDecl)int _ovf = 0;\n"
            let cmp = loop.header.last!
            out += "\(i3)for (;;) {\n"
            for r in state { out += "\(i3)    _sv\(r) = _k\(r);\n" }
            for ins in loop.header.dropLast() { emitUnboxedInt32Inst(ins, fnConsts: fnConsts, into: &out, indent: i3 + "    ") }
            out += "\(i3)    if (!(_k\(cmp.b) < _k\(cmp.c))) break;\n"
            for ins in loop.body { emitUnboxedInt32Inst(ins, fnConsts: fnConsts, into: &out, indent: i3 + "    ") }
            if !loop.keptWithoutStep.isEmpty { out += "\(i3)    _stepped = 1;\n" }
            out += "\(i3)}\n"
            out += "\(i3)if (__builtin_expect(!_ovf, 1)) {\n"
            emitWriteBack(loop, prefix: "_k", registers: registers, indent: i3 + "    ", into: &out)
            out += "\(i3)    \(registers.exit(loop))\n"
            out += "\(i3)}\n"
            for r in state { out += "\(i3)\(registers.store("(double)_sv\(r)", in: r))\n" }
            out += "\(i2)}\n"
        case .exact64(let bound):
            emitIntegerInputs(loop, registers: registers, indent: i2, into: &out)
            out += "\(i2)if (__builtin_expect(\(int32Check(integerNames)) && \(bound), 1)) {\n"
            for r in loop.allRegs {
                out += "\(i3)int64_t _i\(r) = \(loop.liveIn.contains(r) ? "(int64_t)_in\(r)" : "0"); (void)_i\(r);\n"
            }
            if !steppedDecl.isEmpty { out += "\(i3)\(steppedDecl)\n" }
            emitSteps(loop, prefix: "_i", indent: i3, into: &out) { emitUnboxedInt64Inst($0, fnConsts: fnConsts, into: &$1, indent: $2) }
            emitWriteBack(loop, prefix: "_i", registers: registers, indent: i3, into: &out)
            out += "\(i3)\(registers.exit(loop))\n"
            out += "\(i2)}\n"
        case nil:
            break
        }

        for r in loop.allRegs {
            out += "\(i2)double _d\(r) = \(loop.liveIn.contains(r) ? registers.number(r) : "0.0"); (void)_d\(r);\n"
        }
        if !steppedDecl.isEmpty { out += "\(i2)\(steppedDecl)\n" }
        emitSteps(loop, prefix: "_d", indent: i2, into: &out) { emitUnboxedNumericInst($0, fnConsts: fnConsts, into: &$1, indent: $2) }
        emitWriteBack(loop, prefix: "_d", registers: registers, indent: i2, into: &out)
        out += "\(i2)\(registers.exit(loop))\n"
        out += "        }\n"
        out += "    }\n"
    }

    /// A C condition for the `int64_t` version of a loop with a call of a small function, or nil.
    private static func integerCallBound(_ loop: NumericLoop, call: CallInLoop, leaf: Int64Leaf, consts: [Double]) -> String? {
        let insts = Array(loop.header.dropLast()) + loop.body + call.after
        guard loop.header.last?.op == UInt32(CH_OP_LT.rawValue), usesOnly(insts, shifts: false, consts: consts) else { return nil }
        return IntegerLoopBound.condition(
            header: loop.header, beforeCall: loop.body, call: (call.inst, leaf.insts, leaf.result), afterCall: call.after,
            liveIn: loop.liveIn, written: loop.written, consts: consts, register: { "_in\($0)" }, variable: { "_n\($0)" })
    }

    /// The `int64_t` version of a loop with a call: the C code contains the instructions of the called function.
    private static func emitIntegerCallLoop(
        _ loop: NumericLoop, call: CallInLoop, leaf: Int64Leaf, bound: String, fnConsts: [Double], registers: Registers,
        indent: String, into out: inout String
    ) {
        let insts = Array(loop.header.dropLast()) + loop.body + call.after
        let integerNames = loop.liveIn.map { "_in\($0)" } + usedVariables(insts).map { "_n\($0)" }
        let inner = indent + "    "
        emitIntegerInputs(loop, registers: registers, indent: indent, into: &out)
        out += "\(indent)if (__builtin_expect(\(int32Check(integerNames)) && \(bound), 1)) {\n"
        for r in loop.allRegs {
            out += "\(inner)int64_t _i\(r) = \(loop.liveIn.contains(r) ? "(int64_t)_in\(r)" : "0"); (void)_i\(r);\n"
        }
        if !loop.keptWithoutStep.isEmpty { out += "\(inner)int _stepped = 0;\n" }
        emitSteps(loop, prefix: "_i", indent: inner, into: &out, emit: { emitUnboxedInt64Inst($0, fnConsts: fnConsts, into: &$1, indent: $2) }) { out, indent in
            out += "\(indent){\n"
            for lr in 0..<leaf.numRegs {
                out += "\(indent)    int64_t _li\(lr) = \(lr < call.inst.c ? "_i\(call.inst.b + 1 + lr)" : "0"); (void)_li\(lr);\n"
            }
            for ins in leaf.insts { emitUnboxedInt64Inst(ins, name: "_li", into: &out, indent: indent + "    ") }
            out += "\(indent)    _i\(call.inst.a) = _li\(leaf.result);\n"
            out += "\(indent)}\n"
            for ins in call.after { emitUnboxedInt64Inst(ins, fnConsts: fnConsts, into: &out, indent: indent) }
        }
        emitWriteBack(loop, prefix: "_i", registers: registers, indent: inner, into: &out)
        out += "\(inner)\(registers.exit(loop))\n"
        out += "\(indent)}\n"
    }

    private static func emitHoistedCall(
        _ loop: NumericLoop, call: CallInLoop, leaves: [InlineLeafSpec], specs: [UnboxedNumSpec],
        curFnId: Int, prefix: String, fnConsts: [Double], into out: inout String
    ) {
        let insts = Array(loop.header.dropLast()) + loop.body + call.after
        let argc = call.inst.c
        let args = (0..<argc).map { call.inst.b + 1 + $0 }
        let steppedDecl = loop.keptWithoutStep.isEmpty ? "" : "int _stepped = 0; "
        out += "    /* Specialized hoisted call loop @pc \(loop.loopTopPc) */\n"
        out += "    if (\(Registers.boxed.entryCheck(loop))) {\n"
        out += "        int _fnOk = 1;\n"
        call.callee.emitLoad(into: "_baseV", ok: "_fnOk", indent: "        ", to: &out)
        if call.inst.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
            out += "        uint64_t _thisV = _baseV;\n"
            out += "        uint64_t _calleeV = CH_ETAG_UNDEFINED; uint32_t _mAcc = 0;\n"
            out += "        if (__builtin_expect(_fnOk && ch_aot_get_prop(vm, cage, vm->picEpoch, _thisV, &ics[\(call.inst.extIC)], &_calleeV, &_mAcc) == 1 && ch_is_closure(_calleeV), 1)) {\n"
        } else {
            out += "        uint64_t _thisV = CH_ETAG_UNDEFINED;\n"
            out += "        uint64_t _calleeV = _baseV;\n"
            out += "        if (__builtin_expect(_fnOk && ch_is_closure(_calleeV), 1)) {\n"
        }
        out += "            (void)_thisV;\n"
        out += "            uint32_t _clOff = ch_as_ptr(_calleeV);\n"
        out += "            ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
        out += "            uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
        out += "            uint32_t _localId = _clHdr.extra - _baseFn;\n"
        emitNumericVariables(loop, code: insts, indent: "            ", into: &out)
        let i4 = "                    ", i5 = "                        "
        for fnId in Set(leaves.map(\.fnId) + specs.map(\.fnId)).sorted() {
            let leaf = leaves.first { $0.fnId == fnId }
            let spec = specs.first { $0.fnId == fnId }
            out += "                if (_localId == \(fnId)u) {\n"
            if let integers = (leaf?.insts ?? spec?.insts).flatMap({ Int64Leaf($0, numRegs: leaf?.numRegs ?? spec!.numRegs) }),
               let bound = integerCallBound(loop, call: call, leaf: integers, consts: fnConsts) {
                emitIntegerCallLoop(loop, call: call, leaf: integers, bound: bound, fnConsts: fnConsts, registers: .boxed, indent: i4, into: &out)
            }
            var indent = i4
            let hasGuards = spec.map { $0.hasGuards } ?? false
            if let spec, hasGuards {
                out += "\(i4)int _ubOk = 1;\n"
                UnboxedNumOpt.emitTransitiveGuards(spec, baseFnExpr: "_baseFn", rootClosure: "_clOff", okVar: "_ubOk", indent: i4, into: &out)
                out += "\(i4)if (__builtin_expect(_ubOk, 1)) {\n"
                indent = i5
            }
            for r in loop.allRegs {
                out += "\(indent)double _d\(r) = \(loop.liveIn.contains(r) ? "ch_u64_to_f64(r\(r))" : "0.0"); (void)_d\(r);\n"
            }
            out += "\(indent)\(steppedDecl)int _bailed = 0;\n"
            if spec == nil { out += "\(indent)const ChFuncMeta *_cfm = &vm->funcs[_clHdr.extra];\n" }
            emitSteps(loop, prefix: "_d", indent: indent, into: &out, emit: { emitUnboxedNumericInst($0, fnConsts: fnConsts, into: &$1, indent: $2) }) { out, indent in
                if let spec {
                    var values = args.map { "_d\($0)" }
                    if spec.isCyclic {
                        out += "\(indent)int _ubOvf = 0;\n"
                        values += ["250", "&_ubOvf"]
                    }
                    out += "\(indent)double _ubRet = \(prefix)_unboxed_\(fnId)(\(values.joined(separator: ", ")));\n"
                    if spec.isCyclic { out += "\(indent)if (__builtin_expect(_ubOvf, 0)) { _bailed = 1; break; }\n" }
                    out += "\(indent)_d\(call.inst.a) = _ubRet;\n"
                } else {
                    let values = ["vm", "cage", "_cfm", "_clOff", "_thisV"] + args.map { "ch_f64_to_u64(_d\($0))" } + ["&_retV"]
                    out += "\(indent)uint64_t _retV = CH_ETAG_UNDEFINED;\n"
                    out += "\(indent)if (__builtin_expect(!\(prefix)_inl_\(fnId)(\(values.joined(separator: ", "))) || !ch_is_number(_retV), 0)) { _bailed = 1; break; }\n"
                    out += "\(indent)_d\(call.inst.a) = ch_u64_to_f64(_retV);\n"
                }
                for ins in call.after { emitUnboxedNumericInst(ins, fnConsts: fnConsts, into: &out, indent: indent) }
            }
            emitWriteBack(loop, prefix: "_d", registers: .boxed, indent: indent, into: &out)
            out += "\(indent)if (__builtin_expect(!_bailed, 1)) { \(Registers.boxed.exit(loop)) }\n"
            if hasGuards { out += "\(i4)}\n" }
            out += "                }\n"
        }
        out += "            }\n"
        out += "        }\n"
        out += "    }\n"
    }

    // MARK: - Loops of numeric helpers

    /// Emits the loop that starts at `loopTopPc` of a numeric helper with integers, when it has such a version.
    /// The caller emits the label of the loop before it, and the general code of the loop after it.
    /// A helper has no closure and no caches. It can read a variable from outside the function only when it does not use the
    /// value, and such a loop has no integer version.
    // @ref LLP 0004#numeric-helpers -- the loops of a helper need integers too, or a type annotation makes them slower
    static func emitHelperLoop(_ spec: UnboxedNumSpec, allSpecs: [Int: UnboxedNumSpec], loopTopPc: Int, into out: inout String) {
        let insts = spec.insts
        guard let topIdx = insts.firstIndex(where: { $0.pc == loopTopPc }),
              let jmpIdx = insts.indices.last(where: { k in
                  k > topIdx && insts[k].op == UInt32(CH_OP_JMP.rawValue) && insts[k].pc + insts[k].len + insts[k].sbx == loopTopPc
              }), spec.reachable[jmpIdx] else { return }
        let afterPc = insts[jmpIdx].pc + insts[jmpIdx].len
        var exitIdx: Int? = nil
        for (k, ins) in insts.enumerated() {
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let target = ins.pc + ins.len + ins.sbx
                if target > loopTopPc && target < afterPc { return }
                guard k > topIdx && k < jmpIdx else { continue }
                guard ins.op == UInt32(CH_OP_JMP_FALSE.rawValue), target == afterPc, exitIdx == nil else { return }
                exitIdx = k
            default:
                break
            }
        }
        guard let exitIdx, exitIdx + 1 < jmpIdx else { return }
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }
        let liveness = AllocLoopOpt.computeLiveness(insts: insts, pcToIdx: pcToIdx, nregs: spec.numRegs)
        func live(at pc: Int) -> Set<Int>? {
            liveness[pc].map { mask in Set((0..<spec.numRegs).filter { mask & (UInt32(1) << UInt32($0)) != 0 }) }
        }
        let liveAtTop = live(at: loopTopPc), liveAfter = live(at: afterPc)
        let condReg = insts[exitIdx].a
        guard let code = NumericLoopCode(
            header: Array(insts[topIdx..<exitIdx]), body: Array(insts[(exitIdx + 1)..<jmpIdx]),
            isLiveAtTop: { liveAtTop?.contains($0) ?? true }, isLiveAfter: { liveAfter?.contains($0) ?? true }
        ) else { return }
        if let loop = matchPureNumericLoop(loopTopPc: loopTopPc, afterPc: afterPc, code: code, condReg: condReg, liveAtTop: liveAtTop) {
            if usedVariables(loop.header + loop.body).isEmpty, integerVersion(loop, consts: spec.consts) != nil {
                emitPureNumericLoop(loop, fnConsts: spec.consts, registers: .unboxed, into: &out)
            }
        } else if let (loop, call) = matchCallLoop(
            loopTopPc: loopTopPc, afterPc: afterPc, code: code, condReg: condReg, liveAtTop: liveAtTop, liveAfter: liveAfter
        ), case .unboxedFn(let target) = spec.callTargets[call.inst.pc], let callee = allSpecs[target],
           usedVariables(loop.header + loop.body + call.after).isEmpty,
           let leaf = Int64Leaf(callee.insts, numRegs: callee.numRegs),
           let bound = integerCallBound(loop, call: call, leaf: leaf, consts: spec.consts) {
            // The entry of the helper checked the function already.
            out += "    /* Specialized hoisted call loop @pc \(loopTopPc) */\n"
            out += "    {\n"
            emitIntegerCallLoop(loop, call: call, leaf: leaf, bound: bound, fnConsts: spec.consts, registers: .unboxed, indent: "        ", into: &out)
            out += "    }\n"
        }
    }

    static func emitSpecializedLoop(_ loop: SpecializedLoop, curFnId: Int, prefix: String, fnConsts: [Double] = [], into out: inout String) {
        switch loop {
        case .pureNumeric(let loop):
            emitPureNumericLoop(loop, fnConsts: fnConsts, into: &out)

        case .typedArraySum(let topPc, let afterPc, let counterReg, let limit, let accReg, let array):
            out += "    /* Specialized vectorizable TypedArray/PackedDouble sum loop @pc \(topPc) */\n"
            let limitIsArrLength = limit == .arrayLength
            emitArrayLoopStart(counterReg: counterReg, limit: limit, accReg: accReg, array: array, into: &out)
            let taAutoCheck = limitIsArrLength ? " && (_hdr.flags & CH_FLAG_VIEW_AUTO_LEN) == 0" : ""
            out += "                if (_hdr.kind == CH_CELL_TYPED_ARRAY && _hdr.aux == CH_TA_UINT8\(taAutoCheck) && _end <= ch_typed_array_live_len(cage, _arrOff)) {\n"
            out += "                    ChTypedArrayCell _ta; memcpy(&_ta, cage + _arrOff, sizeof(_ta));\n"
            out += "                    ChArrayBufferCell _ab; memcpy(&_ab, cage + _ta.buffer, sizeof(_ab));\n"
            out += "                    if (!(_ab.header.flags & CH_FLAG_DETACHED) && _ab.data != NULL) {\n"
            out += "                        const uint8_t * __restrict _p = _ab.data + _ta.byteOffset;\n"
            out += "                        double _dsum = ch_u64_to_f64(r\(accReg));\n"
            out += "                        if (__builtin_expect(!\(exactSumCheck("_dsum", growth: "(double)(_end - _start) * 255.0")), 0)) {\n"
            out += "                            for (uint32_t _j = _start; _j < _end; _j++) _dsum += (double)_p[_j];\n"
            out += "                            r\(accReg) = ch_f64_to_u64(_dsum);\n"
            out += "                            r\(counterReg) = ch_f64_to_u64((double)_end);\n"
            out += "                            goto L_pc_\(afterPc);\n"
            out += "                        }\n"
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
            out += "                        r\(accReg) = ch_f64_to_u64(_dsum + (double)_isum);\n"
            out += "                        r\(counterReg) = ch_f64_to_u64((double)_end);\n"
            out += "                        goto L_pc_\(afterPc);\n"
            out += "                    }\n"
            out += "                } else if (_hdr.kind == CH_CELL_ARRAY && (_hdr.flags & CH_FLAG_ARRAY_HAS_PROPS) == 0 && _hdr.aux == CH_ELEM_PACKED_DOUBLE && _end <= _hdr.extra) {\n"
            out += "                    ChArrayCell _ac; memcpy(&_ac, cage + _arrOff, sizeof(_ac));\n"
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

        case .objArrayPropSum(let topPc, let afterPc, let counterReg, let limit, let accReg, let array, let maskConst, let propICs, let addsPropertiesFirst):
            out += "    /* Specialized hoisted object-array PIC loop @pc \(topPc) */\n"
            emitArrayLoopStart(counterReg: counterReg, limit: limit, accReg: accReg, array: array, into: &out)
            out += "                if (_hdr.kind == CH_CELL_ARRAY && _hdr.aux == CH_ELEM_PACKED_SV) {\n"
            out += "                    ChArrayCell _ac; memcpy(&_ac, cage + _arrOff, sizeof(_ac));\n"
            // The `length` of an array can be larger than its storage.
            out += "                    uint32_t _slen = 0; if (_ac.storage != 0) memcpy(&_slen, cage + _ac.storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
            out += "                    if (\(maskConst.map { "\($0)u < _slen" } ?? "_end <= _slen")) {\n"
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
                out += "                            const ChPic4 *_ic\(k) = &ics[\(pic)];\n"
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
            }
            if addsPropertiesFirst {
                out += "                            _dsum += _pv0 + _pv1;\n"
            } else {
                for k in propICs.indices { out += "                            _dsum += _pv\(k);\n" }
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

        case .hoistedCall(let loop, let call, let leaves, let specs):
            emitHoistedCall(loop, call: call, leaves: leaves, specs: specs, curFnId: curFnId, prefix: prefix, fnConsts: fnConsts, into: &out)

        case .arrayElemLeafSum(let topPc, let afterPc, let counterReg, let limit, let accReg, let array, let callee, let candidates):
            out += "    /* Specialized hoisted array-element InlineLeaf loop (with fused-shape dispatch) @pc \(topPc) */\n"
            emitArrayLoopStart(counterReg: counterReg, limit: limit, accReg: accReg, array: array, into: &out) { out in
                callee.emitLoad(into: "_fnV", ok: "_ok", indent: "        ", to: &out)
                out += "        _ok = _ok && ch_is_closure(_fnV);\n"
            }
            out += "                if (_hdr.kind == CH_CELL_ARRAY && _hdr.aux == CH_ELEM_PACKED_SV) {\n"
            out += "                ChArrayCell _ac; memcpy(&_ac, cage + _arrOff, sizeof(_ac));\n"
            out += "                uint32_t _clOff = ch_as_ptr(_fnV);\n"
            out += "                ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
            out += "                uint32_t _localId = _clHdr.extra - (_curFnId - \(curFnId)u);\n"
            out += "                const ChFuncMeta *_cfm = &vm->funcs[_clHdr.extra];\n"
            out += "                uint32_t _slen = 0; if (_ac.storage != 0) memcpy(&_slen, cage + _ac.storage + offsetof(ChSmallValueArrayCell, len), 4);\n"
            out += "                if (_end <= _slen) {\n"
            out += "                    const uint32_t *_svs = (const uint32_t *)(cage + _ac.storage + sizeof(ChSmallValueArrayCell));\n"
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
                    if let smiBound = fused.smiResultBound {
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
                        out += "                            if (__builtin_expect(\(exactSumCheck("_dsum", growth: "(double)(_end - _start) * \(smiBound)")), 1)) {\n"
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
            out += "                }\n"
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

    /// Match a pure 0-arg ternary property getter of the form:
    /// `return (this.<condProp> == <Global>.<globalProp>) ? this.<trueProp> : this.<falseProp>;`
    /// (supports `==`, `===`, `!=`, `!==`, either comparison operand order, `JMP_FALSE` or `JMP_TRUE`,
    /// and direct `RET` or `JMP` to a shared `RET`).
    private static func matchTernaryPropGetter(_ spec: InlineLeafSpec) -> TernaryPropGetterSpec? {
        guard spec.numParams == 0, !spec.allocates, !spec.mutatesExisting, !spec.hasColdBailout,
              !spec.hasBoundedLoop, spec.nestedCallCandidates.isEmpty,
              spec.inlineNativeCalls.isEmpty, spec.inlineConstructs.isEmpty else {
            return nil
        }
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() { pcToIdx[ins.pc] = i }

        var thisRegs: Set<Int> = []
        var condReg = -1
        var condPropIC: UInt32 = 0
        var globObjReg = -1
        var globalIC: UInt32 = 0
        var globPropReg = -1
        var globalPropIC: UInt32 = 0
        var cmpReg = -1
        var cmpNegated = false
        var branchIdx = -1
        var jumpOnTrue = false
        var targetPc = -1

        for (i, ins) in spec.insts.enumerated() {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                guard ins.b <= 1 else { return nil }
                thisRegs.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                if ins.b == condReg { condReg = ins.a }
                if ins.b == globObjReg { globObjReg = ins.a }
                if ins.b == globPropReg { globPropReg = ins.a }
                if ins.b == cmpReg { cmpReg = ins.a }
            case UInt32(CH_OP_GET_PROP.rawValue):
                if thisRegs.contains(ins.b) && condReg == -1 {
                    condReg = ins.a; condPropIC = ins.extIC
                } else if ins.b == globObjReg && globPropReg == -1 {
                    globPropReg = ins.a; globalPropIC = ins.extIC
                } else {
                    return nil
                }
                thisRegs.remove(ins.a)
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                guard globObjReg == -1 else { return nil }
                globObjReg = ins.a; globalIC = ins.extIC
                thisRegs.remove(ins.a)
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                guard condReg != -1, globPropReg != -1, cmpReg == -1,
                      (ins.b == condReg && ins.c == globPropReg) || (ins.b == globPropReg && ins.c == condReg) else {
                    return nil
                }
                cmpReg = ins.a
                cmpNegated = (ins.op == UInt32(CH_OP_NEQ.rawValue) || ins.op == UInt32(CH_OP_STRICT_NEQ.rawValue))
                thisRegs.remove(ins.a)
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                guard cmpReg != -1, ins.a == cmpReg else { return nil }
                branchIdx = i
                jumpOnTrue = (ins.op == UInt32(CH_OP_JMP_TRUE.rawValue))
                targetPc = ins.pc + ins.len + ins.sbx
                break
            default:
                return nil
            }
            if branchIdx != -1 { break }
        }
        guard branchIdx != -1, let targetIdx = pcToIdx[targetPc], targetIdx > branchIdx else { return nil }

        // Parse a branch starting at `startIdx`: expects single `GET_PROP dst = this.<prop>` then
        // either `RET dst` or `JMP joinPc` where `joinPc` returns `dst`.
        func parseBranch(from startIdx: Int) -> (ic: UInt32, joinPc: Int?, retReg: Int)? {
            var gotIC: UInt32? = nil
            var resReg = -1
            var idx = startIdx
            while idx < spec.insts.count {
                let ins = spec.insts[idx]
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue):
                    idx += 1
                case UInt32(CH_OP_GET_PROP.rawValue):
                    guard gotIC == nil, thisRegs.contains(ins.b) else { return nil }
                    gotIC = ins.extIC
                    resReg = ins.a
                    idx += 1
                case UInt32(CH_OP_MOVE.rawValue):
                    guard resReg != -1, ins.b == resReg else { return nil }
                    resReg = ins.a
                    idx += 1
                case UInt32(CH_OP_JMP.rawValue):
                    guard let ic = gotIC, resReg != -1 else { return nil }
                    let jpc = ins.pc + ins.len + ins.sbx
                    guard let jIdx = pcToIdx[jpc], jIdx > idx else { return nil }
                    return (ic, jpc, resReg)
                case UInt32(CH_OP_RET.rawValue):
                    guard let ic = gotIC, resReg != -1, ins.a == resReg else { return nil }
                    return (ic, nil, resReg)
                default:
                    return nil
                }
            }
            return nil
        }

        guard let fallthroughBranch = parseBranch(from: branchIdx + 1),
              let takenBranch = parseBranch(from: targetIdx) else {
            return nil
        }

        // Verify any shared join block only moves/returns the branch result register.
        func verifyJoin(_ joinPc: Int?, expectedReg: Int) -> Bool {
            guard let jpc = joinPc else { return true }
            guard var idx = pcToIdx[jpc] else { return false }
            var cur = expectedReg
            while idx < spec.insts.count {
                let ins = spec.insts[idx]
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue):
                    idx += 1
                case UInt32(CH_OP_MOVE.rawValue):
                    guard ins.b == cur else { return false }
                    cur = ins.a
                    idx += 1
                case UInt32(CH_OP_RET.rawValue):
                    return ins.a == cur
                default:
                    return false
                }
            }
            return false
        }
        guard verifyJoin(fallthroughBranch.joinPc, expectedReg: fallthroughBranch.retReg),
              verifyJoin(takenBranch.joinPc, expectedReg: takenBranch.retReg) else {
            return nil
        }

        // When `this.condProp == Global.globalProp` is true:
        // - if !cmpNegated and !jumpOnTrue (EQ + JMP_FALSE): fallthrough is true branch, taken is false branch.
        // - if cmpNegated XOR jumpOnTrue: taken is true branch, fallthrough is false branch.
        let takenIsTrue = (cmpNegated != jumpOnTrue)
        let trueIC = takenIsTrue ? takenBranch.ic : fallthroughBranch.ic
        let falseIC = takenIsTrue ? fallthroughBranch.ic : takenBranch.ic

        return TernaryPropGetterSpec(
            fnId: spec.fnId,
            condPropIC: condPropIC,
            globalIC: globalIC,
            globalPropIC: globalPropIC,
            truePropIC: trueIC,
            falsePropIC: falseIC
        )
    }

    /// Match a 0-arg action leaf of the form `this.outM().prop = this.inM().prop` where both `outM`
    /// and `inM` resolve to `TernaryPropGetterSpec` candidates (for example `EqualityConstraint.execute`).
    private static func matchTernaryPropCopy(
        _ spec: InlineLeafSpec,
        inlineLeavesById: [Int: InlineLeafSpec]
    ) -> TernaryPropCopySpec? {
        guard spec.numParams == 0, !spec.allocates, !spec.hasColdBailout, !spec.hasBoundedLoop,
              spec.inlineNativeCalls.isEmpty, spec.inlineConstructs.isEmpty else {
            return nil
        }
        var thisRegs: Set<Int> = []
        struct MethodCallInfo {
            let dstReg: Int
            let methodIC: UInt32
            let getter: TernaryPropGetterSpec
        }
        var calls: [MethodCallInfo] = []
        var getSrcReg = -1
        var getDstReg = -1
        var getPropIC: UInt32? = nil
        var setObjReg = -1
        var setPropIC: UInt32? = nil
        var didRet = false

        for ins in spec.insts {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                guard ins.b <= 1, setPropIC == nil else { return nil }
                thisRegs.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                guard setPropIC == nil else { return nil }
                if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                if ins.b == getDstReg { getDstReg = ins.a }
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                guard setPropIC == nil, ins.c == 0, thisRegs.contains(ins.b), calls.count < 2,
                      let cands = spec.nestedCallCandidates[ins.pc] else { return nil }
                var matchedGetter: TernaryPropGetterSpec? = nil
                for cid in cands {
                    if let cSpec = inlineLeavesById[cid], let g = matchTernaryPropGetter(cSpec) {
                        matchedGetter = g
                        break
                    }
                }
                guard let g = matchedGetter else { return nil }
                calls.append(MethodCallInfo(dstReg: ins.a, methodIC: ins.extIC, getter: g))
                thisRegs.remove(ins.a)
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard getPropIC == nil, setPropIC == nil else { return nil }
                getSrcReg = ins.b
                getDstReg = ins.a
                getPropIC = ins.extIC
                thisRegs.remove(ins.a)
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard setPropIC == nil, getPropIC != nil, ins.b == getDstReg else { return nil }
                setObjReg = ins.a
                setPropIC = ins.extIC
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                guard setPropIC != nil else { return nil }
            case UInt32(CH_OP_RET.rawValue):
                guard setPropIC != nil else { return nil }
                didRet = true
            default:
                return nil
            }
        }
        guard didRet, calls.count == 2, let gIC = getPropIC, let sIC = setPropIC else { return nil }
        let outCall: MethodCallInfo
        let inCall: MethodCallInfo
        if calls[0].dstReg == setObjReg && calls[1].dstReg == getSrcReg {
            outCall = calls[0]; inCall = calls[1]
        } else if calls[1].dstReg == setObjReg && calls[0].dstReg == getSrcReg {
            outCall = calls[1]; inCall = calls[0]
        } else {
            return nil
        }
        return TernaryPropCopySpec(
            outMethodIC: outCall.methodIC,
            inMethodIC: inCall.methodIC,
            outGetter: outCall.getter,
            inGetter: inCall.getter,
            getPropIC: gIC,
            setPropIC: sIC
        )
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
            for (_, nestedCands) in spec.nestedCallCandidates {
                for ncid in nestedCands {
                    if let nSpec = inlineLeavesById[ncid], nSpec.mutatesExisting {
                        safe = false; break
                    }
                }
                if !safe { break }
            }
            for ins in spec.insts where safe {
                if ins.op == UInt32(CH_OP_SET_ELEM.rawValue) ||
                   ins.op == UInt32(CH_OP_SET_GLOBAL.rawValue) ||
                   ins.op == UInt32(CH_OP_STORE_CELL.rawValue) {
                    safe = false; break
                }
                if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                    if !setICs.contains(ins.extIC) { setICs.append(ins.extIC) }
                }
            }
            guard safe else { continue }
            let tc = matchTernaryPropCopy(spec, inlineLeavesById: inlineLeavesById)
            actionLeaves.append(DelegatingActionLeaf(fnId: cid, isNoOp: isNoOpLeaf(spec), setPropICs: setICs, ternaryCopy: tc))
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
        let hasTernaryCopy = spec.actionLeaves.contains { $0.ternaryCopy != nil }
        if hasTernaryCopy {
            out += "                                        int _tcReady[4] = {0, 0, 0, 0};\n"
            out += "                                        uint32_t _tcDirSlot[4], _tcCmpSv[4], _tcOutTSlot[4], _tcOutFSlot[4], _tcInTSlot[4], _tcInFSlot[4];\n"
            out += "                                        uint32_t _tcVarSh[4], _tcGetValSlot[4], _tcSetValSlot[4], _tcDirObjSh[4];\n"
            out += "                                        uint32_t _wrSh[16]; int _wrCount = 0; int _wrOverflow = 0;\n"
        }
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
                    if hasTernaryCopy {
                        out += "                                                    if (_wrCount < 16) { _wrSh[_wrCount++] = _se2->shapeId; } else { _wrOverflow = 1; }\n"
                    }
                    out += "                                                }\n"
                }
            }
            if let tc = act.ternaryCopy {
                let og = tc.outGetter
                let ig = tc.inGetter
                out += "                                                if (_aliasOk && _lfm->ics != NULL) {\n"
                out += "                                                    uint32_t _oCl = 0u, _iCl = 0u;\n"
                out += "                                                    for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_me = &_lfm->ics[\(tc.outMethodIC)].entries[_j]; if ((_me->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_me->kindEpoch == _pmKE && _me->shapeId == _pe->shapeId && _me->aux == _pe->aux) { _oCl = _me->slot; break; } }\n"
                out += "                                                    for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_me = &_lfm->ics[\(tc.inMethodIC)].entries[_j]; if ((_me->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_me->kindEpoch == _pmKE && _me->shapeId == _pe->shapeId && _me->aux == _pe->aux) { _iCl = _me->slot; break; } }\n"
                out += "                                                    if (_oCl != 0u && _iCl != 0u) {\n"
                out += "                                                        ChCellHeader _oCh, _iCh; memcpy(&_oCh, cage + _oCl, sizeof(_oCh)); memcpy(&_iCh, cage + _iCl, sizeof(_iCh));\n"
                out += "                                                        if ((_oCh.flags & CH_FLAG_CLASS_CTOR) == 0u && (_iCh.flags & CH_FLAG_CLASS_CTOR) == 0u && _oCh.extra == _baseFn + \(og.fnId)u && _iCh.extra == _baseFn + \(ig.fnId)u) {\n"
                out += "                                                            const ChFuncMeta *_oFm = &vm->funcs[_oCh.extra], *_iFm = &vm->funcs[_iCh.extra];\n"
                out += "                                                            if (_oFm->ics != NULL && _iFm->ics != NULL) {\n"
                out += "                                                                uint32_t _ds1 = UINT32_MAX, _ds2 = UINT32_MAX, _ots = UINT32_MAX, _ofs = UINT32_MAX, _its = UINT32_MAX, _ifs = UINT32_MAX;\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_oFm->ics[\(og.condPropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _ds1 = _e->slot; break; } }\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_iFm->ics[\(ig.condPropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _ds2 = _e->slot; break; } }\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_oFm->ics[\(og.truePropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _ots = _e->slot; break; } }\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_oFm->ics[\(og.falsePropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _ofs = _e->slot; break; } }\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_iFm->ics[\(ig.truePropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _its = _e->slot; break; } }\n"
                out += "                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_iFm->ics[\(ig.falsePropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _pe->shapeId) { _ifs = _e->slot; break; } }\n"
                out += "                                                                if (_ds1 != UINT32_MAX && _ds1 == _ds2 && ((_ots != UINT32_MAX && _its != UINT32_MAX) || (_ofs != UINT32_MAX && _ifs != UINT32_MAX))) {\n"
                out += "                                                                    uint64_t _gv1 = CH_ETAG_UNDEFINED, _gv2 = CH_ETAG_UNDEFINED;\n"
                out += "                                                                    if (ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &_oFm->ics[\(og.globalIC)], &_gv1) && ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &_iFm->ics[\(ig.globalIC)], &_gv2) && ch_is_object(_gv1) && _gv1 == _gv2 && ch_as_ptr(_gv1) != 0u) {\n"
                out += "                                                                        uint32_t _gOff = ch_as_ptr(_gv1);\n"
                out += "                                                                        ChCellHeader _gH; memcpy(&_gH, cage + _gOff, sizeof(_gH));\n"
                out += "                                                                        const ChPicEntry *_gp1 = &_oFm->ics[\(og.globalPropIC)].entries[0];\n"
                out += "                                                                        const ChPicEntry *_gp2 = &_iFm->ics[\(ig.globalPropIC)].entries[0];\n"
                out += "                                                                        if (_gH.kind == CH_CELL_OBJECT && (_gH.flags & CH_FLAG_ARGUMENTS) == 0u && _gp1->kindEpoch == _ownKE && _gp1->shapeId == _gH.extra && _gp2->kindEpoch == _ownKE && _gp2->shapeId == _gH.extra) {\n"
                out += "                                                                            uint32_t _cs1, _cs2;\n"
                out += "                                                                            memcpy(&_cs1, cage + _gOff + sizeof(ChObjectCell) + (size_t)_gp1->slot * 4u, 4);\n"
                out += "                                                                            memcpy(&_cs2, cage + _gOff + sizeof(ChObjectCell) + (size_t)_gp2->slot * 4u, 4);\n"
                out += "                                                                            const ChPicEntry *_vsE = &_lfm->ics[\(tc.setPropIC)].entries[0];\n"
                out += "                                                                            if ((_cs1 & CH_STAG_MASK) == CH_STAG_SMI && _cs1 == _cs2 && _vsE->kindEpoch == _ownKE) {\n"
                out += "                                                                                uint32_t _vSh = _vsE->shapeId, _vgSl = UINT32_MAX;\n"
                out += "                                                                                for (int _j = 0; _j < 4; _j++) { const ChPicEntry *_e = &_lfm->ics[\(tc.getPropIC)].entries[_j]; if ((_e->kindEpoch & 0xffu) == CH_PIC_EMPTY) break; if (_e->kindEpoch == _ownKE && _e->shapeId == _vSh) { _vgSl = _e->slot; break; } }\n"
                out += "                                                                                if (_vgSl != UINT32_MAX) {\n"
                out += "                                                                                    _tcReady[_dCount] = 1;\n"
                out += "                                                                                    _tcDirSlot[_dCount] = _ds1;\n"
                out += "                                                                                    _tcCmpSv[_dCount] = _cs1;\n"
                out += "                                                                                    _tcOutTSlot[_dCount] = _ots;\n"
                out += "                                                                                    _tcOutFSlot[_dCount] = _ofs;\n"
                out += "                                                                                    _tcInTSlot[_dCount] = _its;\n"
                out += "                                                                                    _tcInFSlot[_dCount] = _ifs;\n"
                out += "                                                                                    _tcVarSh[_dCount] = _vSh;\n"
                out += "                                                                                    _tcGetValSlot[_dCount] = _vgSl;\n"
                out += "                                                                                    _tcSetValSlot[_dCount] = _vsE->slot;\n"
                out += "                                                                                    _tcDirObjSh[_dCount] = _gH.extra;\n"
                out += "                                                                                }\n"
                out += "                                                                            }\n"
                out += "                                                                        }\n"
                out += "                                                                    }\n"
                out += "                                                                }\n"
                out += "                                                            }\n"
                out += "                                                        }\n"
                out += "                                                    }\n"
                out += "                                                }\n"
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
        if hasTernaryCopy {
            out += "                                        if (_aliasOk) {\n"
            out += "                                            uint32_t _glSh = UINT32_MAX, _glexSh = UINT32_MAX;\n"
            out += "                                            if (vm->globalObj != 0u) { ChCellHeader _gh; memcpy(&_gh, cage + vm->globalObj, sizeof(_gh)); _glSh = _gh.extra; }\n"
            out += "                                            if (vm->globalLexEnv != 0u) { ChCellHeader _glxh; memcpy(&_glxh, cage + vm->globalLexEnv, sizeof(_glxh)); _glexSh = _glxh.extra; }\n"
            out += "                                            for (int _k = 0; _k < _dCount; _k++) {\n"
            out += "                                                if (!_tcReady[_k]) continue;\n"
            out += "                                                if (_wrOverflow || _glSh == UINT32_MAX) { _tcReady[_k] = 0; continue; }\n"
            out += "                                                for (int _w = 0; _w < _wrCount; _w++) {\n"
            out += "                                                    uint32_t _ws = _wrSh[_w];\n"
            out += "                                                    if (_ws == _dSh[_k] || _ws == _tcDirObjSh[_k] || _ws == _glSh || _ws == _glexSh) { _tcReady[_k] = 0; break; }\n"
            out += "                                                }\n"
            out += "                                            }\n"
            out += "                                        }\n"
        }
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
            } else if act.ternaryCopy != nil {
                out += "                                                case \(act.fnId)u:\n"
                out += "                                                    if (__builtin_expect(_tcReady[_mIdx] && (_coc.header.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {\n"
                out += "                                                        uint32_t _dirSv; memcpy(&_dirSv, cage + _esv + sizeof(ChObjectCell) + (size_t)_tcDirSlot[_mIdx] * 4u, 4);\n"
                out += "                                                        if (__builtin_expect((_dirSv & CH_STAG_MASK) == CH_STAG_SMI, 1)) {\n"
                out += "                                                            int _isT = (_dirSv == _tcCmpSv[_mIdx]);\n"
                out += "                                                            uint32_t _oSl = _isT ? _tcOutTSlot[_mIdx] : _tcOutFSlot[_mIdx];\n"
                out += "                                                            uint32_t _iSl = _isT ? _tcInTSlot[_mIdx] : _tcInFSlot[_mIdx];\n"
                out += "                                                            if (__builtin_expect(_oSl != UINT32_MAX && _iSl != UINT32_MAX, 1)) {\n"
                out += "                                                                uint32_t _oSv, _iSv;\n"
                out += "                                                                memcpy(&_oSv, cage + _esv + sizeof(ChObjectCell) + (size_t)_oSl * 4u, 4);\n"
                out += "                                                                memcpy(&_iSv, cage + _esv + sizeof(ChObjectCell) + (size_t)_iSl * 4u, 4);\n"
                out += "                                                                if (__builtin_expect((_oSv & CH_STAG_MASK) == CH_STAG_OBJECT && _oSv != 0u && (_iSv & CH_STAG_MASK) == CH_STAG_OBJECT && _iSv != 0u, 1)) {\n"
                out += "                                                                    ChCellHeader _oH, _iH;\n"
                out += "                                                                    memcpy(&_oH, cage + _oSv, sizeof(_oH));\n"
                out += "                                                                    memcpy(&_iH, cage + _iSv, sizeof(_iH));\n"
                out += "                                                                    uint32_t _vSh = _tcVarSh[_mIdx];\n"
                out += "                                                                    if (__builtin_expect(_oH.kind == CH_CELL_OBJECT && _oH.extra == _vSh && (_oH.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) == 0u && _iH.kind == CH_CELL_OBJECT && _iH.extra == _vSh && (_iH.flags & CH_FLAG_ARGUMENTS) == 0u, 1)) {\n"
                out += "                                                                        uint32_t _vSv;\n"
                out += "                                                                        memcpy(&_vSv, cage + _iSv + sizeof(ChObjectCell) + (size_t)_tcGetValSlot[_mIdx] * 4u, 4);\n"
                out += "                                                                        if (__builtin_expect((_vSv & CH_STAG_MASK) == CH_STAG_SMI || ((_vSv & CH_STAG_MASK) == CH_STAG_IMMEDIATE && _vSv != CH_SV_EMPTY), 1)) {\n"
                out += "                                                                            memcpy(cage + _oSv + sizeof(ChObjectCell) + (size_t)_tcSetValSlot[_mIdx] * 4u, &_vSv, 4);\n"
                out += "                                                                            _actOk = 1; break;\n"
                out += "                                                                        }\n"
                out += "                                                                    }\n"
                out += "                                                                }\n"
                out += "                                                            }\n"
                out += "                                                        }\n"
                out += "                                                    }\n"
                out += "                                                    _actOk = \(prefix)_inl_\(act.fnId)(vm, cage, _dFm[_mIdx], _dClOff[_mIdx], _cVal, &_actRet); break;\n"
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

    /// `usesOnly` checked that the constants are 32-bit integers.
    private static func emitUnboxedInt32Inst(_ ins: DecodedInst, fnConsts: [Double], into out: inout String, indent: String) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            out += "\(indent)_k\(ins.a) = (int32_t)\(Int64(fnConsts[ins.bx]))LL;\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(indent)_k\(ins.a) = (int32_t)\(ins.sbx);\n"
        case NumericLoopCode.loadVariableOp:
            out += "\(indent)_k\(ins.a) = (int32_t)_n\(ins.bx);\n"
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

    /// `usesOnly` checked that the constants are 32-bit integers.
    private static func emitUnboxedInt64Inst(_ ins: DecodedInst, name: String = "_i", fnConsts: [Double] = [], into out: inout String, indent: String) {
        let dst = "\(indent)\(name)\(ins.a)", b = "\(name)\(ins.b)", c = "\(name)\(ins.c)"
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            out += "\(dst) = \(Int64(fnConsts[ins.bx]))LL;\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(dst) = (int64_t)\(ins.sbx);\n"
        case NumericLoopCode.loadVariableOp:
            out += "\(dst) = (int64_t)_n\(ins.bx);\n"
        case UInt32(CH_OP_MOVE.rawValue):
            if ins.a != ins.b { out += "\(dst) = \(b);\n" }
        case UInt32(CH_OP_ADD.rawValue):
            out += "\(dst) = \(b) + \(c);\n"
        case UInt32(CH_OP_SUB.rawValue):
            out += "\(dst) = \(b) - \(c);\n"
        case UInt32(CH_OP_BIT_AND.rawValue):
            out += "\(dst) = (int64_t)((int32_t)\(b) & (int32_t)\(c));\n"
        case UInt32(CH_OP_BIT_OR.rawValue):
            out += "\(dst) = (int64_t)((int32_t)\(b) | (int32_t)\(c));\n"
        case UInt32(CH_OP_BIT_XOR.rawValue):
            out += "\(dst) = (int64_t)((int32_t)\(b) ^ (int32_t)\(c));\n"
        case UInt32(CH_OP_INC_REG.rawValue):
            out += "\(dst) += 1;\n"
        default:
            break
        }
    }

    private static func emitUnboxedNumericInst(_ ins: DecodedInst, fnConsts: [Double], into out: inout String, indent: String) {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            out += "\(indent)_d\(ins.a) = ch_u64_to_f64(UINT64_C(0x\(String(fnConsts[ins.bx].bitPattern, radix: 16))));\n"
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
        case NumericLoopCode.loadVariableOp:
            out += "\(indent)_d\(ins.a) = _n\(ins.bx);\n"
        default:
            break
        }
    }
}
