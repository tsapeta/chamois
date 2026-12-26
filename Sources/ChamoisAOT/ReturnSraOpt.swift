import CChamoisABI
import ChamoisCore
import Foundation

/// AOT Return-Value Scalar Replacement of Aggregates (SRA) for fixed-layout 2-to-4-field
/// numeric constructors (direct `function Ctor(x, y, z) { this.x = ...; }` and `Class.create()`
/// forwarding wrappers such as `Vector`, `Color`, `Point`, `Vec3`, `Complex`).
///
/// Soundness & GC safety:
/// 1. Constructor identity, prototype chain (`_cl.env`), and setter-free `CH_PIC_ADD_INLINE_PROTO`
///    transitions are verified at runtime against the initializer's warmed PICs (`ch_aot_sra_verify_init_ics`).
/// 2. Only IEEE-754 numeric field values are scalarized into unboxed C `double`s (`ChSraTuple.f[0..3]`);
///    any non-number (or `-0.0`/`NaN` on post-construct overwrite of a falsy-zero-default initializer)
///    bails cleanly to standard heap allocation.
/// 3. The GC-rooted constructor closure `_ctor` lives in the caller's real JS register `r<k>`,
///    and NO raw cage offsets are retained across safepoints. Any escaping use, non-SRA read,
///    loop back-edge, `RET`/`THROW`, or slow-path `spillCode` materializes active SRA slots
///    in place (updating every `MOVE` alias to the exact same object so `===` identity holds).
// @ref LLP 0002#c-rooting-and-initialization -- Constructor closure stays in rooted fregs[]; doubles need no GC roots
// @ref LLP 0004#return-value-sra -- Guards ctor, proto, picEpoch, ADD_INLINE_PROTO, and PROTO_METHOD
struct SraCtorLayout {
    let layoutId: Int
    let initFnId: Int
    let wrapperFnId: Int?
    let wrapperInitIc: UInt32
    let wrapperApplyIc: UInt32
    let numFields: Int
    let fieldAtoms: [UInt32]
    let fieldInitIcs: [UInt32]
    let falsyZeroDefaults: [Bool]
    let atomToField: [UInt32: Int]
}

/// How an `SraLeafSpec` constructs its return value when `wantSraOut != 0`.
enum SraProduceKind {
    /// `return new Ctor(arg0, ..., arg_{k-1})` (direct return of `CONSTRUCT`).
    case directConstruct(
        constructPc: Int,
        ctorReg: Int,
        dstReg: Int,
        argRegs: [Int],
        retPc: Int
    )
    /// `var r = new Ctor(...); r.f0 = e0; ...; r.f_{k-1} = e_{k-1}; return r;`
    /// overwriting all `0..<layout.numFields` fields straight-line before returning `r`.
    case constructThenSetProps(
        constructPc: Int,
        ctorReg: Int,
        objReg: Int,
        fieldStores: [(pc: Int, fieldIdx: Int, valReg: Int, icIdx: UInt32)],
        retPc: Int
    )
}

/// Analysis result for an `InlineLeafSpec` that either produces a scalarizable `SraCtorLayout`,
/// consumes one or more scalarized inputs (`this` or params `0..<numParams`), or both.
struct SraLeafSpec {
    let base: InlineLeafSpec
    /// Non-nil when this leaf produces a fixed-layout numeric aggregate.
    let producedLayout: SraCtorLayout?
    let produceKind: SraProduceKind?
    /// Maps input slot (`-1` = `this`, `0..<numParams` = formal parameter) -> unique expected `SraCtorLayout`.
    let inputLayouts: [Int: SraCtorLayout]
    /// Register holding `this` inside `base.insts` (when `inputLayouts[-1] != nil`).
    let thisReg: Int?
    /// For nested `this.<method>()` calls inside `base` when `this` is virtualized (e.g. `Vector.normalize` -> `this.magnitude()`):
    /// `callPc -> calleeSraFnId`.
    let nestedThisSraCall: [Int: Int]

    var fnId: Int { base.fnId }
    var canAcceptSraThis: Bool { inputLayouts[-1] != nil }
    var canProduceSra: Bool { producedLayout != nil && produceKind != nil }
}

/// Module-wide SRA analysis bundle.
struct SraModuleInfo {
    let layoutsById: [Int: SraCtorLayout]
    let layoutByInitFnId: [Int: SraCtorLayout]
    let leavesById: [Int: SraLeafSpec]
    /// Unique layout matched by a set of `>= 2` property atoms, for `GET_PROP` lookup.
    let allLayouts: [SraCtorLayout]

    static let empty = SraModuleInfo(layoutsById: [:], layoutByInitFnId: [:], leavesById: [:], allLayouts: [])
    var isEmpty: Bool { layoutsById.isEmpty }
}

/// Per-function SRA plan computed before `emitFunction` codegen.
struct SraFunctionPlan {
    /// Registers that may hold a virtualized SRA reference (`_sraRef_r` declared).
    let trackedRegs: [Int]
    let trackedRegSet: Set<Int>
    /// Number of virtual SRA object slots (`1...4`) allocated for this function.
    let slotCount: Int
    /// Producer PC (`CALL_METHOD`, `CALL`, or `CONSTRUCT`) -> assigned slot index `0..<slotCount`.
    let producerSlotAtPc: [Int: Int]
    /// Producer PC (`CONSTRUCT`) -> candidate `SraCtorLayout`s when `CONSTRUCT` itself is scalarized.
    let constructLayoutsAtPc: [Int: [SraCtorLayout]]
    /// Loop back-edge target PCs (materialized before every back-edge jump and cleared at header).
    let loopHeaderPcs: Set<Int>
}

enum ReturnSraOpt {
    static func analyzeModule(
        module: BytecodeModule,
        inlineLeavesById: [Int: InlineLeafSpec],
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec]
    ) -> SraModuleInfo {
        // 1. Discover eligible 2-to-4-field fixed-layout constructors / `Class.create()` initializers.
        var wrapperForInit: [Int: ForwardingCtorWrapperSpec] = [:]
        var multiWrapperInit = Set<Int>()
        for (_, wspec) in forwardingWrappers {
            for initId in wspec.initLeafIds {
                if wrapperForInit[initId] != nil {
                    multiWrapperInit.insert(initId)
                } else {
                    wrapperForInit[initId] = wspec
                }
            }
        }

        var layoutsById: [Int: SraCtorLayout] = [:]
        var layoutByInitFnId: [Int: SraCtorLayout] = [:]
        var allLayouts: [SraCtorLayout] = []
        var nextLayoutId = 1

        for id in ctorLeavesById.keys.sorted() {
            guard !multiWrapperInit.contains(id),
                  let cspec = ctorLeavesById[id],
                  cspec.numParams >= 2 && cspec.numParams <= 4,
                  !cspec.hasNestedJsCtor,
                  cspec.inlineConstructs.isEmpty,
                  cspec.returnsThisOnly else { continue }
            guard let parsed = parseFixedNumericInit(cspec) else { continue }
            let wspec = wrapperForInit[id]
            var atomToField: [UInt32: Int] = [:]
            for (fi, atom) in parsed.fieldAtoms.enumerated() {
                atomToField[atom] = fi
            }
            let layout = SraCtorLayout(
                layoutId: nextLayoutId,
                initFnId: id,
                wrapperFnId: wspec?.fnId,
                wrapperInitIc: wspec?.initIc ?? 0,
                wrapperApplyIc: wspec?.applyIc ?? 0,
                numFields: parsed.fieldAtoms.count,
                fieldAtoms: parsed.fieldAtoms,
                fieldInitIcs: parsed.fieldInitIcs,
                falsyZeroDefaults: parsed.falsyZeroDefaults,
                atomToField: atomToField
            )
            layoutsById[nextLayoutId] = layout
            layoutByInitFnId[id] = layout
            allLayouts.append(layout)
            nextLayoutId += 1
        }
        guard !allLayouts.isEmpty else { return .empty }

        // Helper: resolve a set of >= 2 distinct accessed atoms to a UNIQUE SraCtorLayout.
        func resolveUniqueLayout(for atoms: Set<UInt32>) -> SraCtorLayout? {
            guard atoms.count >= 2 else { return nil }
            var matched: SraCtorLayout? = nil
            for lay in allLayouts {
                if atoms.allSatisfy({ lay.atomToField[$0] != nil }) {
                    if matched != nil { return nil }
                    matched = lay
                }
            }
            return matched
        }

        // Helper: match a `InlineConstructSite` to a UNIQUE `SraCtorLayout` (either direct ctor
        // or a wrapper + property-name match, or unique field-set match for Pattern B).
        func resolveConstructLayout(
            csite: InlineConstructSite,
            argc: Int,
            setAtoms: Set<UInt32>? = nil
        ) -> SraCtorLayout? {
            var candidates: [SraCtorLayout] = []
            for cid in csite.directCtorIds {
                if let lay = layoutByInitFnId[cid], lay.wrapperFnId == nil {
                    candidates.append(lay)
                }
            }
            for wid in csite.wrapperIds {
                if let wspec = forwardingWrappers[wid] {
                    for initId in wspec.initLeafIds {
                        if let lay = layoutByInitFnId[initId], lay.wrapperFnId == wid {
                            candidates.append(lay)
                        }
                    }
                }
            }
            if let atoms = setAtoms {
                candidates = candidates.filter { lay in
                    lay.numFields == atoms.count && atoms.allSatisfy({ lay.atomToField[$0] != nil })
                }
            } else {
                candidates = candidates.filter { $0.numFields == argc }
            }
            // Disambiguate wrapper candidates using the constructor property chain if available.
            if candidates.count == 1 { return candidates[0] }
            return nil
        }

        // 2. Two-pass analysis of `InlineLeafSpec`s (Pass 1: leaf producers & consumers with no
        //    nested calls, e.g. Vector.magnitude/dot/add/subtract/multiplyScalar/cross, Color.*;
        //    Pass 2: nested leaves calling Pass-1 SRA leaves on `this`, e.g. Vector.normalize!).
        var leavesById: [Int: SraLeafSpec] = [:]
        for pass in 1...2 {
            for id in inlineLeavesById.keys.sorted() {
                if leavesById[id] != nil { continue }
                guard let spec = inlineLeavesById[id],
                      !spec.mutatesExisting,
                      !spec.usesWriteLog else { continue }
                if pass == 1 && spec.hasNestedCalls { continue }
                if pass == 2 && !spec.hasNestedCalls { continue }
                if let sra = analyzeLeaf(
                    spec: spec,
                    module: module,
                    allLayouts: allLayouts,
                    layoutByInitFnId: layoutByInitFnId,
                    forwardingWrappers: forwardingWrappers,
                    existingSraLeaves: leavesById,
                    resolveUniqueLayout: resolveUniqueLayout,
                    resolveConstructLayout: resolveConstructLayout
                ) {
                    leavesById[id] = sra
                }
            }
        }

        return SraModuleInfo(
            layoutsById: layoutsById,
            layoutByInitFnId: layoutByInitFnId,
            leavesById: leavesById,
            allLayouts: allLayouts
        )
    }

    /// Parse a simple 2-to-4-field numeric constructor / `initialize` leaf:
    ///   - Straight-line `this.a = p0; this.b = p1; ...`
    ///   - `this.a = p0 ? p0 : 0; ...` (Vector.initialize)
    ///   - `if (!p0) p0 = 0; ...; this.a = p0; ...` (Color.initialize)
    private static func parseFixedNumericInit(
        _ spec: InlineCtorLeafSpec
    ) -> (fieldAtoms: [UInt32], fieldInitIcs: [UInt32], falsyZeroDefaults: [Bool])? {
        let insts = spec.insts
        guard !insts.isEmpty && insts.count <= 40 else { return nil }
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }

        // Abstract symbolic value of each register:
        // `.param(p, falsyZero: Bool)` tracks which formal parameter `p` it came from.
        enum SymVal {
            case param(Int, falsyZero: Bool)
            case thisObj
            case zero
            case other
        }

        var env: [Int: SymVal] = [:]
        for p in 0..<spec.numParams {
            env[p] = .param(p, falsyZero: false)
        }
        var seenParam = Set<Int>()
        var seenAtom = Set<UInt32>()
        var fieldAtoms: [UInt32] = []
        var fieldInitIcs: [UInt32] = []
        var falsyZeroDefaults: [Bool] = []

        func isZeroLoad(_ ins: DecodedInst) -> Bool {
            if ins.op == UInt32(CH_OP_LOAD_INT.rawValue) && ins.sbx == 0 { return true }
            return false
        }

        var idx = 0
        while idx < insts.count {
            let ins = insts[idx]
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                idx += 1
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                guard ins.b <= 1 else { return nil }
                env[ins.a] = .thisObj
                idx += 1
            case UInt32(CH_OP_MOVE.rawValue):
                env[ins.a] = env[ins.b] ?? .other
                idx += 1
            case UInt32(CH_OP_LOAD_INT.rawValue):
                env[ins.a] = ins.sbx == 0 ? .zero : .other
                idx += 1
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                env[ins.a] = .other
                idx += 1
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                // Pattern 1 (`Color.initialize`): `if (!rP) rP = 0;` ->
                //   JMP_TRUE rP -> L_after
                //   LOAD_INT rP, 0   (or LOAD_CONST 0.0; here 0 is LOAD_INT 0)
                // L_after:
                guard ins.sbx > 0,
                      let tgtIdx = pcToIdx[ins.pc + ins.len + ins.sbx],
                      tgtIdx == idx + 2,
                      case .param(let p, _) = env[ins.a],
                      isZeroLoad(insts[idx + 1]),
                      insts[idx + 1].a == ins.a else { return nil }
                env[ins.a] = .param(p, falsyZero: true)
                idx = tgtIdx
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                // Pattern 2 (`Vector.initialize`): `dst = rP ? rP : 0` ->
                //   JMP_FALSE rP -> L_else
                //   MOVE dst, rP
                //   JMP -> L_join
                // L_else:
                //   LOAD_INT dst, 0
                // L_join:
                guard ins.sbx > 0,
                      let elseIdx = pcToIdx[ins.pc + ins.len + ins.sbx],
                      elseIdx == idx + 3,
                      elseIdx + 1 < insts.count,
                      case .param(let p, _) = env[ins.a],
                      insts[idx + 1].op == UInt32(CH_OP_MOVE.rawValue),
                      insts[idx + 1].b == ins.a,
                      insts[idx + 2].op == UInt32(CH_OP_JMP.rawValue),
                      insts[idx + 2].sbx > 0,
                      let joinIdx = pcToIdx[insts[idx + 2].pc + insts[idx + 2].len + insts[idx + 2].sbx],
                      joinIdx == elseIdx + 1,
                      isZeroLoad(insts[elseIdx]),
                      insts[elseIdx].a == insts[idx + 1].a else { return nil }
                let dst = insts[idx + 1].a
                env[dst] = .param(p, falsyZero: true)
                idx = joinIdx
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard case .thisObj = env[ins.a],
                      case .param(let p, let fz) = env[ins.b],
                      p == fieldAtoms.count,
                      seenParam.insert(p).inserted,
                      seenAtom.insert(ins.extAtom).inserted else { return nil }
                fieldAtoms.append(ins.extAtom)
                fieldInitIcs.append(ins.extIC)
                falsyZeroDefaults.append(fz)
                idx += 1
            case UInt32(CH_OP_RET.rawValue):
                // Must return undefined (implicit constructor return).
                guard idx + 1 >= insts.count || insts[idx + 1].op == UInt32(CH_OP_RET.rawValue) else { return nil }
                idx = insts.count
            default:
                return nil
            }
        }
        guard fieldAtoms.count == spec.numParams else { return nil }
        return (fieldAtoms, fieldInitIcs, falsyZeroDefaults)
    }

    /// Exact register reads and writes for any bytecode instruction, avoiding false matches
    /// against `bx`/`sbx`/`b` immediate fields on `LOAD_*`, `GET_GLOBAL`, `NEW_OBJECT`, etc.
    private static func instReadWriteRegs(_ ins: DecodedInst) -> (reads: [Int], writes: [Int]) {
        switch ins.op {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue):
            return ([], [])
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_LOAD_ARGUMENTS.rawValue),
             UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
             UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
             UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
             UInt32(CH_OP_NEW_CLOSURE.rawValue):
            return ([], [ins.a])
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
             UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
             UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_PROP.rawValue),
             UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_NEW_CELL.rawValue),
             UInt32(CH_OP_LOAD_CELL.rawValue):
            return ([ins.b], [ins.a])
        case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
            return ([ins.a], [ins.a])
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
             UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
             UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
             UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
             UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
             UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
             UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
             UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
             UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
             UInt32(CH_OP_INSTANCEOF.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue):
            return ([ins.b, ins.c], [ins.a])
        case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
             UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_PROTO.rawValue):
            return ([ins.a, ins.b], [])
        case UInt32(CH_OP_SET_ELEM.rawValue):
            return ([ins.a, ins.b, ins.c], [])
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
            return ([ins.a, ins.c], [])
        case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
             UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
             UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
             UInt32(CH_OP_SWITCH_STR.rawValue):
            return ([ins.a], [])
        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
             UInt32(CH_OP_CONSTRUCT.rawValue):
            var r = [ins.b]
            for k in 0..<ins.c { r.append(ins.b + 1 + k) }
            return (r, [ins.a])
        case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
            var r = [ins.b, ins.b + 1]
            for k in 0..<ins.c { r.append(ins.b + 2 + k) }
            return (r, [ins.a])
        default:
            return ([ins.a, ins.b, ins.c], [ins.a])
        }
    }

    private static func analyzeLeaf(
        spec: InlineLeafSpec,
        module: BytecodeModule,
        allLayouts: [SraCtorLayout],
        layoutByInitFnId: [Int: SraCtorLayout],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec],
        existingSraLeaves: [Int: SraLeafSpec],
        resolveUniqueLayout: (Set<UInt32>) -> SraCtorLayout?,
        resolveConstructLayout: (InlineConstructSite, Int, Set<UInt32>?) -> SraCtorLayout?
    ) -> SraLeafSpec? {
        let insts = spec.insts
        guard !insts.isEmpty else { return nil }

        // 1. Identify `thisReg` and input-register property reads (and verify no non-SRA uses of candidate inputs).
        var labelPcs = Set<Int>()
        for ins in insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) || ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        // Compute cold `mustBail` blocks (e.g. `if (!w || !v) throw ...` in Vector.subtract).
        var mustBail = Array(repeating: false, count: insts.count)
        for i in 0..<insts.count where insts[i].op == UInt32(CH_OP_THROW.rawValue) {
            var j = i
            while j >= 0 {
                mustBail[j] = true
                if labelPcs.contains(insts[j].pc) { break }
                if j > 0 {
                    let prevOp = insts[j - 1].op
                    if prevOp == UInt32(CH_OP_JMP.rawValue) || prevOp == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       prevOp == UInt32(CH_OP_JMP_TRUE.rawValue) || prevOp == UInt32(CH_OP_RET.rawValue) {
                        break
                    }
                }
                j -= 1
            }
        }

        var thisReg: Int? = nil
        var multipleThis = false
        for (i, ins) in insts.enumerated() where !mustBail[i] {
            if ins.op == UInt32(CH_OP_LOAD_THIS.rawValue) && ins.b <= 1 {
                if thisReg == nil { thisReg = ins.a }
                else if thisReg != ins.a { multipleThis = true }
            }
        }
        if multipleThis { thisReg = nil }

        // Candidate input regs: params 0..<numParams and optional `thisReg`.
        var regToInputSlot: [Int: Int] = [:]
        for p in 0..<spec.numParams { regToInputSlot[p] = p }
        if let tr = thisReg, tr >= spec.numParams { regToInputSlot[tr] = -1 }

        var atomsReadBySlot: [Int: Set<UInt32>] = [:]
        var poisonedSlots = Set<Int>()
        var nestedThisSraCall: [Int: Int] = [:]
        var thisNestedCallAtom: UInt32? = nil

        for (i, ins) in insts.enumerated() where !mustBail[i] {
            switch ins.op {
            case UInt32(CH_OP_GET_PROP.rawValue):
                if let slot = regToInputSlot[ins.b] {
                    atomsReadBySlot[slot, default: []].insert(ins.extAtom)
                }
                if let dstSlot = regToInputSlot[ins.a] { poisonedSlots.insert(dstSlot) }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                // Leading truthiness guard (`if (!w || !v) throw ...`) is always satisfied by a virtualized object.
                break
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if let dstSlot = regToInputSlot[ins.a], dstSlot != -1 { poisonedSlots.insert(dstSlot) }
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                if let dstSlot = regToInputSlot[ins.a] { poisonedSlots.insert(dstSlot) }
                // Allow a zero-arg nested SRA call on `this` (e.g. `this.magnitude()` in `Vector.normalize`).
                if let slot = regToInputSlot[ins.b], slot == -1, ins.c == 0,
                   let cands = spec.nestedCallCandidates[ins.pc], cands.count == 1,
                   let calleeSra = existingSraLeaves[cands[0]],
                   calleeSra.canAcceptSraThis && !calleeSra.canProduceSra {
                    nestedThisSraCall[ins.pc] = cands[0]
                    thisNestedCallAtom = ins.extAtom
                } else {
                    if let slot = regToInputSlot[ins.b] { poisonedSlots.insert(slot) }
                    for k in 0..<ins.c {
                        if let slot = regToInputSlot[ins.b + 1 + k] { poisonedSlots.insert(slot) }
                    }
                }
            case UInt32(CH_OP_CONSTRUCT.rawValue):
                if let dstSlot = regToInputSlot[ins.a] { poisonedSlots.insert(dstSlot) }
                if let slot = regToInputSlot[ins.b] { poisonedSlots.insert(slot) }
                for k in 0..<ins.c {
                    if let slot = regToInputSlot[ins.b + 1 + k] { poisonedSlots.insert(slot) }
                }
            case UInt32(CH_OP_SET_PROP.rawValue):
                if let slot = regToInputSlot[ins.a] { poisonedSlots.insert(slot) }
                if let slot = regToInputSlot[ins.b] { poisonedSlots.insert(slot) }
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue):
                break
            case UInt32(CH_OP_RET.rawValue):
                if let slot = regToInputSlot[ins.a] { poisonedSlots.insert(slot) }
            default:
                let rw = instReadWriteRegs(ins)
                for r in rw.writes {
                    if let slot = regToInputSlot[r] { poisonedSlots.insert(slot) }
                }
                for r in rw.reads {
                    if let slot = regToInputSlot[r] { poisonedSlots.insert(slot) }
                }
            }
        }

        var inputLayouts: [Int: SraCtorLayout] = [:]
        for (slot, atoms) in atomsReadBySlot where !poisonedSlots.contains(slot) {
            if let lay = resolveUniqueLayout(atoms) {
                // If `this` has a nested call (e.g. `this.magnitude()`), confirm the callee expects the SAME layout
                // and the method name is NOT one of the own field atoms.
                if slot == -1 {
                    var nestedOk = true
                    if let mAtom = thisNestedCallAtom, lay.atomToField[mAtom] != nil { nestedOk = false }
                    for cid in nestedThisSraCall.values {
                        if existingSraLeaves[cid]?.inputLayouts[-1]?.layoutId != lay.layoutId {
                            nestedOk = false
                        }
                    }
                    if !nestedOk { continue }
                }
                inputLayouts[slot] = lay
            }
        }

        // 2. Analyze whether this leaf produces an `SraCtorLayout` (Pattern A or Pattern B).
        var producedLayout: SraCtorLayout? = nil
        var produceKind: SraProduceKind? = nil

        if spec.inlineConstructs.count == 1, let (cPc, csite) = spec.inlineConstructs.first,
           let cIdx = insts.firstIndex(where: { $0.pc == cPc }) {
            let cIns = insts[cIdx]
            let objReg = cIns.a
            let ctorReg = cIns.b
            let argc = cIns.c

            // Pattern A: `r_obj = new Ctor(a0..a_{k-1}); return r_obj;`
            if cIdx + 1 < insts.count && insts[cIdx + 1].op == UInt32(CH_OP_RET.rawValue) &&
               insts[cIdx + 1].a == objReg && !labelPcs.contains(insts[cIdx + 1].pc) {
                // Resolve layout: first try exact arity match; if ambiguous across wrapper inits
                // (e.g. Color(r,g,b) vs Vector(x,y,z) both have 3 args under Class.create()),
                // disambiguate via the global/property chain feeding `ctorReg` (e.g. `Flog.RayTracer.Vector`)
                // or via the leaf's own input layout!
                var matched = resolveConstructLayout(csite, argc, nil)
                if matched == nil && csite.directCtorIds.isEmpty && csite.wrapperIds.count == 1,
                   let wid = csite.wrapperIds.first,
                   let wspec = forwardingWrappers[wid] {
                    // Check if all SRA input layouts agree on a single layout belonging to this wrapper.
                    let inLays = Set(inputLayouts.values.map { $0.layoutId })
                    if inLays.count == 1, let onlyId = inLays.first,
                       let lay = allLayouts.first(where: { $0.layoutId == onlyId }),
                       lay.wrapperFnId == wid && lay.numFields == argc && wspec.initLeafIds.contains(lay.initFnId) {
                        matched = lay
                    }
                }
                if let lay = matched {
                    let argRegs = (0..<argc).map { ctorReg + 1 + $0 }
                    producedLayout = lay
                    produceKind = .directConstruct(
                        constructPc: cPc,
                        ctorReg: ctorReg,
                        dstReg: objReg,
                        argRegs: argRegs,
                        retPc: insts[cIdx + 1].pc
                    )
                }
            } else {
                // Pattern B: `r_obj = new Ctor(...); ...; r_obj.f0 = v0; ...; return r_obj;`
                // Scan forward straight-line after `cIdx` until `RET r_obj`.
                var stores: [(pc: Int, atom: UInt32, valReg: Int, icIdx: UInt32)] = []
                var setAtoms = Set<UInt32>()
                var retPc: Int? = nil
                var okB = true
                for k in (cIdx + 1)..<insts.count {
                    let ni = insts[k]
                    if mustBail[k] { okB = false; break }
                    if labelPcs.contains(ni.pc) { okB = false; break }
                    if ni.op == UInt32(CH_OP_SET_PROP.rawValue) {
                        guard ni.a == objReg, ni.b != objReg, setAtoms.insert(ni.extAtom).inserted else {
                            okB = false; break
                        }
                        stores.append((ni.pc, ni.extAtom, ni.b, ni.extIC))
                    } else if ni.op == UInt32(CH_OP_RET.rawValue) {
                        guard ni.a == objReg else { okB = false; break }
                        retPc = ni.pc
                        break
                    } else if ni.op == UInt32(CH_OP_JMP.rawValue) || ni.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                              ni.op == UInt32(CH_OP_JMP_TRUE.rawValue) || ni.op == UInt32(CH_OP_CALL_METHOD.rawValue) ||
                              ni.op == UInt32(CH_OP_CALL.rawValue) || ni.op == UInt32(CH_OP_CONSTRUCT.rawValue) {
                        okB = false; break
                    } else {
                        // Make sure `objReg` is neither read nor overwritten before `RET`
                        // (`ctorReg` may be reused as a temp; we snapshot it into `_sraOutCtor` at constructPc).
                        let rw = instReadWriteRegs(ni)
                        if rw.writes.contains(objReg) || rw.reads.contains(objReg) {
                            okB = false; break
                        }
                    }
                }
                if okB, let rPc = retPc,
                   let lay = resolveConstructLayout(csite, argc, setAtoms) {
                    let mapped = stores.compactMap { s -> (pc: Int, fieldIdx: Int, valReg: Int, icIdx: UInt32)? in
                        guard let fi = lay.atomToField[s.atom] else { return nil }
                        return (s.pc, fi, s.valReg, s.icIdx)
                    }
                    if mapped.count == lay.numFields {
                        producedLayout = lay
                        produceKind = .constructThenSetProps(
                            constructPc: cPc,
                            ctorReg: ctorReg,
                            objReg: objReg,
                            fieldStores: mapped,
                            retPc: rPc
                        )
                    }
                }
            }
        }

        // Only keep leaves that actually participate in SRA (producer or consumer).
        guard producedLayout != nil || !inputLayouts.isEmpty else { return nil }
        return SraLeafSpec(
            base: spec,
            producedLayout: producedLayout,
            produceKind: produceKind,
            inputLayouts: inputLayouts,
            thisReg: inputLayouts[-1] != nil ? thisReg : nil,
            nestedThisSraCall: inputLayouts[-1] != nil ? nestedThisSraCall : [:]
        )
    }

    /// Emit ONE `static inline` SRA-aware helper `\(prefix)_sra_\(sra.fnId)` for an `SraLeafSpec`.
    /// Callers pass constant `0` or runtime `(_sraRef_k != 0 ? _sraSlots[s].layout : 0)` flags plus
    /// `const ChSraTuple *` pointers; Clang constant-folds and DCEs unused branches at each callsite.
    static func emitSraLeafHelper(
        _ sra: SraLeafSpec,
        sraModule: SraModuleInfo,
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec],
        strings: [String],
        prefix: String,
        into out: inout String
    ) {
        let spec = sra.base
        let hasThisSra = sra.canAcceptSraThis
        let sraParamIdxs = (0..<spec.numParams).filter { sra.inputLayouts[$0] != nil }

        var params = [
            "ChVmState * __restrict vm",
            "const uint8_t * __restrict cage",
            "const ChFuncMeta * __restrict fm",
            "uint32_t clOff",
            "uint64_t thisVal",
        ]
        for i in 0..<spec.numParams {
            params.append("uint64_t a\(i)")
        }
        if hasThisSra {
            params.append("const ChSraTuple * __restrict _sraThis")
        }
        for p in sraParamIdxs {
            params.append("const ChSraTuple * __restrict _sraA\(p)")
        }
        if sra.canProduceSra {
            params.append("int _wantSraOut")
            params.append("uint64_t * __restrict outRet")
            params.append("ChSraTuple * __restrict outSra")
        } else {
            params.append("uint64_t * __restrict outRet")
        }

        // Keep `always_inline` only for tiny pure consumers (`dot`, `magnitude`); let Clang's
        // cost model decide inlining for larger producer helpers so callers stay compact in L1I.
        let inlineAttr = (spec.insts.count <= 20 && !sra.canProduceSra) ? "static __attribute__((always_inline)) inline" : "static inline"
        out += "\(inlineAttr) int \(prefix)_sra_\(spec.fnId)(\(params.joined(separator: ", "))) {\n"
        out += "    const ChPic4 *ics = fm->ics;\n"
        out += "    const double *consts = fm->consts;\n"
        out += "    uint32_t _ep = vm->picEpoch;\n"
        if spec.allocates || spec.hasNestedCalls || sra.canProduceSra {
            out += "    if (__builtin_expect(vm->hasFuelLimit != 0, 0)) return 0;\n"
            out += "    uint32_t _baseFn = (uint32_t)(fm - vm->funcs) - \(spec.fnId)u;\n"
            out += "    (void)_baseFn;\n"
        }
        let needsNursery = spec.allocates
        if needsNursery {
            out += "    if (__builtin_expect(vm->gcStress != 0, 0)) return 0;\n"
            out += "    uint32_t _savedNursery = vm->nurseryPtr;\n"
        }
        let bail = needsNursery ? "{ vm->nurseryPtr = _savedNursery; return 0; }" : "return 0;"

        out += "    (void)vm; (void)cage; (void)ics; (void)consts; (void)_ep; (void)clOff; (void)thisVal;\n"
        for r in 0..<spec.numRegs {
            if r < spec.numParams {
                out += "    uint64_t r\(r) = a\(r);\n"
            } else {
                out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
            }
        }

        // Map register -> (sraPtrExpr, expectedLayout) for SRA-capable inputs.
        var sraRegInfo: [Int: (ptr: String, layout: SraCtorLayout)] = [:]
        if let tr = sra.thisReg, let lay = sra.inputLayouts[-1] {
            sraRegInfo[tr] = ("_sraThis", lay)
        }
        for p in sraParamIdxs {
            if let lay = sra.inputLayouts[p] {
                sraRegInfo[p] = ("_sraA\(p)", lay)
            }
        }

        var labelPcs = Set<Int>()
        for ins in spec.insts {
            if ins.op == UInt32(CH_OP_JMP.rawValue) || ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                labelPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        var mustBail = Array(repeating: false, count: spec.insts.count)
        for i in 0..<spec.insts.count where spec.insts[i].op == UInt32(CH_OP_THROW.rawValue) {
            var j = i
            while j >= 0 {
                mustBail[j] = true
                if labelPcs.contains(spec.insts[j].pc) { break }
                if j > 0 {
                    let prevOp = spec.insts[j - 1].op
                    if prevOp == UInt32(CH_OP_JMP.rawValue) || prevOp == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       prevOp == UInt32(CH_OP_JMP_TRUE.rawValue) || prevOp == UInt32(CH_OP_RET.rawValue) {
                        break
                    }
                }
                j -= 1
            }
        }

        // Pre-scan multi-GET_PROP registers for `knownObj` caching on the non-SRA path.
        var getPropCounts: [Int: Int] = [:]
        for (i, ins) in spec.insts.enumerated() where !mustBail[i] && ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
            getPropCounts[ins.b, default: 0] += 1
        }
        let multiGetPropRegs = Set(getPropCounts.filter { $0.value >= 2 }.keys)
        for r in multiGetPropRegs.sorted() {
            out += "    uint32_t _koOff_\(r) = 0u, _koSh_\(r) = 0u; (void)_koOff_\(r); (void)_koSh_\(r);\n"
        }

        // Pattern B: track skipped construct PC, field stores, and deferred `double`s!
        let patternBInfo: (constructPc: Int, ctorReg: Int, objReg: Int, storeMap: [Int: (fieldIdx: Int, valReg: Int, icIdx: UInt32)], allStores: [(pc: Int, fieldIdx: Int, valReg: Int, icIdx: UInt32)], retPc: Int)? = {
            if case .constructThenSetProps(let cPc, let ctorR, let objR, let stores, let rPc) = sra.produceKind {
                var m: [Int: (fieldIdx: Int, valReg: Int, icIdx: UInt32)] = [:]
                for s in stores { m[s.pc] = (s.fieldIdx, s.valReg, s.icIdx) }
                return (cPc, ctorR, objR, m, stores, rPc)
            }
            return nil
        }()
        if let pb = patternBInfo, let lay = sra.producedLayout {
            out += "    uint64_t _sraOutCtor = CH_ETAG_UNDEFINED; (void)_sraOutCtor;\n"
            out += "    uint32_t _sraOutSh = 0u; (void)_sraOutSh;\n"
            for fi in 0..<lay.numFields {
                out += "    double _sraOutF\(fi) = 0.0; (void)_sraOutF\(fi);\n"
            }
            _ = pb
        }

        // Helper: emit C check verifying `_ctor` matches `lay` (wrapper or direct) and its init ICs
        // pass `ch_aot_sra_verify_init_ics`, storing final shape into `outShVar`.
        func emitVerifyCtor(_ lay: SraCtorLayout, ctorExpr: String, outShVar: String, indent: String) {
            out += "\(indent)if (__builtin_expect(!ch_is_closure(\(ctorExpr)), 0)) \(bail)\n"
            out += "\(indent)uint32_t _scClOff = ch_as_ptr(\(ctorExpr));\n"
            out += "\(indent)if (__builtin_expect(_scClOff == 0u, 0)) \(bail)\n"
            out += "\(indent)ChClosureCell _scCl; memcpy(&_scCl, cage + _scClOff, sizeof(_scCl));\n"
            let initIcsStr = lay.fieldInitIcs.map { "\($0)u" }.joined(separator: ", ")
            if let wid = lay.wrapperFnId {
                out += "\(indent)uint32_t _scWFn = _baseFn + \(wid)u;\n"
                out += "\(indent)if (__builtin_expect((_scCl.header.flags & CH_FLAG_NON_CTOR) != 0 || _scCl.env == 0u || _scCl.header.extra != _scWFn || _scWFn >= vm->numFuncs, 0)) \(bail)\n"
                out += "\(indent)const ChFuncMeta *_scWfm = &vm->funcs[_scWFn];\n"
                out += "\(indent)if (__builtin_expect(_scWfm->pad1 != (uint16_t)vm->padFast || (_scWfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0, 0)) \(bail)\n"
                out += "\(indent)uint32_t _scInitClOff = 0u, _scInitFnId = 0u;\n"
                out += "\(indent)if (__builtin_expect(!ch_aot_lookup_ctor_init_wrapper(vm, cage, _ep, _scCl.env, _scWFn, _scWfm, \(lay.wrapperInitIc)u, \(lay.wrapperApplyIc)u, &_scInitClOff, &_scInitFnId), 0)) \(bail)\n"
                out += "\(indent)if (__builtin_expect(_scInitFnId != _baseFn + \(lay.initFnId)u, 0)) \(bail)\n"
                out += "\(indent)const ChFuncMeta *_scIfm = &vm->funcs[_scInitFnId];\n"
                out += "\(indent)static const uint16_t _scIcs[\(lay.numFields)] = { \(initIcsStr) };\n"
                out += "\(indent)if (__builtin_expect(!ch_aot_sra_verify_init_ics(_ep, _scCl.env, _scIfm->ics, _scIcs, \(lay.numFields)u, &\(outShVar)), 0)) \(bail)\n"
            } else {
                out += "\(indent)uint32_t _scFn = _baseFn + \(lay.initFnId)u;\n"
                out += "\(indent)if (__builtin_expect((_scCl.header.flags & CH_FLAG_NON_CTOR) != 0 || _scCl.env == 0u || _scCl.header.extra != _scFn || _scFn >= vm->numFuncs, 0)) \(bail)\n"
                out += "\(indent)const ChFuncMeta *_scIfm = &vm->funcs[_scFn];\n"
                out += "\(indent)if (__builtin_expect(_scIfm->pad1 != (uint16_t)vm->padFast || (_scIfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0, 0)) \(bail)\n"
                out += "\(indent)static const uint16_t _scIcs[\(lay.numFields)] = { \(initIcsStr) };\n"
                out += "\(indent)if (__builtin_expect(!ch_aot_sra_verify_init_ics(_ep, _scCl.env, _scIfm->ics, _scIcs, \(lay.numFields)u, &\(outShVar)), 0)) \(bail)\n"
            }
        }

        // Helper: emit normal heap-allocating `CONSTRUCT` for the `_wantSraOut == 0` branch.
        func emitHeapConstruct(csite: InlineConstructSite, dst: Int, ctorReg: Int, argc: Int, indent: String) {
            if csite.directCtorIds.isEmpty && csite.wrapperIds.count == 1, let wid = csite.wrapperIds.first {
                let wa0 = argc > 0 ? "r\(ctorReg + 1)" : "CH_ETAG_UNDEFINED"
                let wa1 = argc > 1 ? "r\(ctorReg + 2)" : "CH_ETAG_UNDEFINED"
                let wa2 = argc > 2 ? "r\(ctorReg + 3)" : "CH_ETAG_UNDEFINED"
                if argc <= 3 {
                    out += "\(indent)uint64_t _cr = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | \(argc)u, r\(ctorReg), \(wa0), \(wa1), \(wa2));\n"
                } else {
                    let argList = (0..<argc).map { "r\(ctorReg + 1 + $0)" }.joined(separator: ", ")
                    out += "\(indent)uint64_t _wa[\(argc)] = { \(argList) };\n"
                    out += "\(indent)uint64_t _cr = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, r\(ctorReg), _wa, \(argc)u);\n"
                }
                out += "\(indent)if (__builtin_expect(_cr == CH_ETAG_EMPTY, 0)) \(bail)\n"
                out += "\(indent)r\(dst) = _cr;\n"
            } else {
                out += "\(indent)uint64_t _ctor = r\(ctorReg);\n"
                out += "\(indent)if (__builtin_expect(!ch_is_closure(_ctor), 0)) \(bail)\n"
                out += "\(indent)uint32_t _cClOff = ch_as_ptr(_ctor);\n"
                out += "\(indent)if (__builtin_expect(_cClOff == 0u, 0)) \(bail)\n"
                out += "\(indent)ChClosureCell _cCl; memcpy(&_cCl, cage + _cClOff, sizeof(_cCl));\n"
                out += "\(indent)if (__builtin_expect((_cCl.header.flags & CH_FLAG_NON_CTOR) != 0 || _cCl.env == 0u || (_cCl.header.extra & CH_UNMAT_FN_BIT) != 0 || _cCl.header.extra >= vm->numFuncs, 0)) \(bail)\n"
                out += "\(indent)uint32_t _cLocal = _cCl.header.extra - _baseFn;\n"
                out += "\(indent)uint64_t _cRet = CH_ETAG_UNDEFINED;\n"
                var first = true
                for cid in csite.directCtorIds {
                    guard let cspec = ctorLeavesById[cid] else { continue }
                    let kw = first ? "if" : "else if"; first = false
                    var argStr = "vm, vm->cageBase, &vm->funcs[_cCl.header.extra], _cClOff, _cCl.env"
                    for p in 0..<cspec.numParams {
                        argStr += p < argc ? ", r\(ctorReg + 1 + p)" : ", CH_ETAG_UNDEFINED"
                    }
                    argStr += ", &_cRet"
                    out += "\(indent)\(kw) (_cLocal == \(cid)u) {\n"
                    out += "\(indent)    const ChFuncMeta *_cfm = &vm->funcs[_cCl.header.extra];\n"
                    out += "\(indent)    if (__builtin_expect(_cfm->pad1 != (uint16_t)vm->padFast || (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0 || !\(prefix)_inlctor_\(cid)(\(argStr)), 0)) \(bail)\n"
                    out += "\(indent)}\n"
                }
                for wid in csite.wrapperIds {
                    let kw = first ? "if" : "else if"; first = false
                    let wa0 = argc > 0 ? "r\(ctorReg + 1)" : "CH_ETAG_UNDEFINED"
                    let wa1 = argc > 1 ? "r\(ctorReg + 2)" : "CH_ETAG_UNDEFINED"
                    let wa2 = argc > 2 ? "r\(ctorReg + 3)" : "CH_ETAG_UNDEFINED"
                    out += "\(indent)\(kw) (_cLocal == \(wid)u) {\n"
                    if argc <= 3 {
                        out += "\(indent)    _cRet = \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)_baseFn << 32) | \(argc)u, _ctor, \(wa0), \(wa1), \(wa2));\n"
                    } else {
                        let argList = (0..<argc).map { "r\(ctorReg + 1 + $0)" }.joined(separator: ", ")
                        out += "\(indent)    uint64_t _wa[\(argc)] = { \(argList) };\n"
                        out += "\(indent)    _cRet = \(prefix)_inlwrapN_\(wid)(vm, _baseFn, _ctor, _wa, \(argc)u);\n"
                    }
                    out += "\(indent)    if (__builtin_expect(_cRet == CH_ETAG_EMPTY, 0)) \(bail)\n"
                    out += "\(indent)}\n"
                }
                out += "\(indent)else \(bail)\n"
                out += "\(indent)r\(dst) = _cRet;\n"
            }
        }

        var knownObjRegs = Set<Int>()
        var idx = 0
        while idx < spec.insts.count {
            let ins = spec.insts[idx]
            if labelPcs.contains(ins.pc) {
                out += "L_sra_\(ins.pc):\n"
                knownObjRegs.removeAll()
            }
            if mustBail[idx] {
                out += "    \(bail)\n"
                idx += 1
                while idx < spec.insts.count && mustBail[idx] && !labelPcs.contains(spec.insts[idx].pc) {
                    idx += 1
                }
                continue
            }
            let a = ins.a, b = ins.b, c = ins.c
            // `_koOff_r` / `_koSh_r` describe the object that `r` held at the last capture, so each
            // instruction that writes `r` must drop them. `GET_PROP` does this itself, because it can
            // read the captured object of the register that it writes.
            if ins.op != UInt32(CH_OP_GET_PROP.rawValue) {
                for w in instReadWriteRegs(ins).writes { knownObjRegs.remove(w) }
            }

            // Pattern A direct construct + return
            if case .directConstruct(let cPc, let ctorReg, let dstReg, let argRegs, let retPc) = sra.produceKind,
               ins.pc == cPc, let lay = sra.producedLayout, let csite = spec.inlineConstructs[cPc] {
                out += "    if (_wantSraOut) {\n"
                for (fi, ar) in argRegs.enumerated() {
                    out += "        if (__builtin_expect(!ch_is_number(r\(ar)), 0)) \(bail)\n"
                    out += "        double _sf\(fi) = ch_u64_to_f64(r\(ar));\n"
                    if lay.falsyZeroDefaults[fi] {
                        out += "        if (_sf\(fi) == 0.0 || isnan(_sf\(fi))) _sf\(fi) = 0.0;\n"
                    }
                }
                out += "        uint32_t _sraOutSh = 0u;\n"
                emitVerifyCtor(lay, ctorExpr: "r\(ctorReg)", outShVar: "_sraOutSh", indent: "        ")
                out += "        outSra->ctor = r\(ctorReg);\n"
                out += "        outSra->shape = _sraOutSh;\n"
                out += "        outSra->epoch = _ep;\n"
                out += "        outSra->layout = \(lay.layoutId)u;\n"
                for fi in 0..<lay.numFields {
                    out += "        outSra->f[\(fi)] = _sf\(fi);\n"
                }
                out += "        return 1;\n"
                out += "    } else {\n"
                emitHeapConstruct(csite: csite, dst: dstReg, ctorReg: ctorReg, argc: argRegs.count, indent: "        ")
                out += "        *outRet = r\(dstReg); return 1;\n"
                out += "    }\n"
                // Skip the immediately following RET.
                _ = retPc
                idx += 2
                continue
            }

            // Pattern B: deferred `CONSTRUCT` + field stores + `RET`
            if let pb = patternBInfo, let lay = sra.producedLayout {
                if ins.pc == pb.constructPc, let csite = spec.inlineConstructs[pb.constructPc] {
                    out += "    if (_wantSraOut) {\n"
                    out += "        _sraOutCtor = r\(pb.ctorReg);\n"
                    emitVerifyCtor(lay, ctorExpr: "_sraOutCtor", outShVar: "_sraOutSh", indent: "        ")
                    out += "    } else {\n"
                    emitHeapConstruct(csite: csite, dst: pb.objReg, ctorReg: pb.ctorReg, argc: c, indent: "        ")
                    out += "    }\n"
                    idx += 1
                    continue
                }
                if let st = pb.storeMap[ins.pc] {
                    out += "    if (_wantSraOut) {\n"
                    out += "        if (__builtin_expect(!ch_is_number(r\(st.valReg)), 0)) \(bail)\n"
                    out += "        double _sv\(st.fieldIdx) = ch_u64_to_f64(r\(st.valReg));\n"
                    if lay.falsyZeroDefaults[st.fieldIdx] {
                        // Guard `-0.0` and `NaN` so materialization via `new Color(f0, f1, f2)`
                        // matches `var r = new Color(0,0,0); r.red = v;` bit-for-bit!
                        out += "        if (__builtin_expect((_sv\(st.fieldIdx) == 0.0 && signbit(_sv\(st.fieldIdx))) || isnan(_sv\(st.fieldIdx)), 0)) \(bail)\n"
                    }
                    out += "        _sraOutF\(st.fieldIdx) = _sv\(st.fieldIdx);\n"
                    out += "    } else {\n"
                    out += "        if (__builtin_expect(!ch_aot_leaf_set_prop_fresh_obj(vm, vm->cageBase, _ep, r\(pb.objReg), r\(st.valReg), &ics[\(st.icIdx)]), 0)) \(bail)\n"
                    out += "    }\n"
                    idx += 1
                    continue
                }
                if ins.pc == pb.retPc {
                    let storeIcList = pb.allStores.map { "\($0.icIdx)u" }.joined(separator: ", ")
                    let storeSlotList = pb.allStores.map { "\($0.fieldIdx)u" }.joined(separator: ", ")
                    out += "    if (_wantSraOut) {\n"
                    out += "        static const uint16_t _ownIcs[\(pb.allStores.count)] = { \(storeIcList) };\n"
                    out += "        static const uint8_t _ownSlots[\(pb.allStores.count)] = { \(storeSlotList) };\n"
                    out += "        if (__builtin_expect(!ch_aot_sra_verify_own_ics(_ep, _sraOutSh, ics, _ownIcs, _ownSlots, \(pb.allStores.count)u), 0)) \(bail)\n"
                    out += "        outSra->ctor = _sraOutCtor;\n"
                    out += "        outSra->shape = _sraOutSh;\n"
                    out += "        outSra->epoch = _ep;\n"
                    out += "        outSra->layout = \(lay.layoutId)u;\n"
                    for fi in 0..<lay.numFields {
                        out += "        outSra->f[\(fi)] = _sraOutF\(fi);\n"
                    }
                    out += "        return 1;\n"
                    out += "    } else {\n"
                    out += "        *outRet = r\(pb.objReg); return 1;\n"
                    out += "    }\n"
                    idx += 1
                    continue
                }
            }

            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue): break
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    r\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    r\(a) = ch_f64_to_u64_nonan((double)\(ins.sbx));\n"
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                out += "    r\(a) = \(tag);\n"
            case UInt32(CH_OP_LOAD_STR.rawValue):
                out += "    if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) \(bail)\n"
                out += "    r\(a) = fm->strPool[\(ins.bx)];\n"
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b { out += "    r\(a) = r\(b);\n" }
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if let info = sraRegInfo[a], info.ptr == "_sraThis" {
                    out += "    if (\(info.ptr) == NULL) {\n"
                    if b != 0 {
                        out += "        r\(a) = thisVal;\n"
                    } else {
                        out += "        if (__builtin_expect(ch_is_object(thisVal), 1)) { r\(a) = thisVal; }\n"
                        out += "        else if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) { r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; }\n"
                        out += "        else if (ch_is_closure(thisVal)) { r\(a) = thisVal; }\n"
                        out += "        else \(bail)\n"
                    }
                    out += "    }\n"
                } else if b == 3 {
                    out += "    r\(a) = CH_ETAG_UNDEFINED;\n"
                } else if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)clOff;\n"
                } else if b != 0 {
                    out += "    r\(a) = thisVal;\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_object(thisVal), 1)) { r\(a) = thisVal; }\n"
                    out += "    else if (thisVal == CH_ETAG_UNDEFINED || thisVal == CH_ETAG_NULL) { r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj; }\n"
                    out += "    else if (ch_is_closure(thisVal)) { r\(a) = thisVal; }\n"
                    out += "    else \(bail)\n"
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                if let info = sraRegInfo[b], let fi = info.layout.atomToField[ins.extAtom] {
                    out += "    if (\(info.ptr) != NULL) {\n"
                    out += "        if (__builtin_expect(\(info.ptr)->layout != \(info.layout.layoutId)u || \(info.ptr)->epoch != _ep, 0)) \(bail)\n"
                    out += "        r\(a) = ch_f64_to_u64(\(info.ptr)->f[\(fi)]);\n"
                    out += "    } else {\n"
                    emitNormalLeafGetProp(a: a, b: b, ic: ins.extIC, multiGetPropRegs: multiGetPropRegs, knownObjRegs: &knownObjRegs, bail: bail, indent: "        ", into: &out)
                    out += "    }\n"
                } else {
                    emitNormalLeafGetProp(a: a, b: b, ic: ins.extIC, multiGetPropRegs: multiGetPropRegs, knownObjRegs: &knownObjRegs, bail: bail, indent: "    ", into: &out)
                }
                knownObjRegs.remove(a)
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                out += "    { uint64_t _gv = CH_ETAG_UNDEFINED;\n"
                out += "      if (__builtin_expect(!ch_aot_leaf_get_global(cage, _ep, vm->globalObj, vm->globalLexEnv, &ics[\(ins.extIC)], &_gv), 0)) \(bail)\n"
                out += "      r\(a) = _gv; }\n"
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue):
                let opSym = ins.op == UInt32(CH_OP_ADD.rawValue) ? "+" : (ins.op == UInt32(CH_OP_SUB.rawValue) ? "-" : (ins.op == UInt32(CH_OP_MUL.rawValue) ? "*" : "/"))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) \(opSym) ch_u64_to_f64(r\(c)));\n"
            case UInt32(CH_OP_NEG.rawValue):
                out += "    if (__builtin_expect(!ch_is_number(r\(b)), 0)) \(bail)\n"
                out += "    r\(a) = ch_box_arith_result(-ch_u64_to_f64(r\(b)));\n"
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let cmpSym = ins.op == UInt32(CH_OP_LT.rawValue) ? "<" : (ins.op == UInt32(CH_OP_LE.rawValue) ? "<=" : (ins.op == UInt32(CH_OP_GT.rawValue) ? ">" : ">="))
                out += "    if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) \(bail)\n"
                out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(cmpSym) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case UInt32(CH_OP_NOT.rawValue):
                if let info = sraRegInfo[b] {
                    out += "    if (\(info.ptr) != NULL) { r\(a) = CH_ETAG_FALSE; } else {\n"
                    out += "        r\(a) = (r\(b) == CH_ETAG_FALSE || (r\(b) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(b)))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    }\n"
                } else {
                    out += "    r\(a) = (r\(b) == CH_ETAG_FALSE || (r\(b) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(b)))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                }
            case UInt32(CH_OP_JMP.rawValue):
                out += "    goto L_sra_\(ins.pc + ins.len + ins.sbx);\n"
            case UInt32(CH_OP_JMP_FALSE.rawValue):
                let tgt = ins.pc + ins.len + ins.sbx
                if let info = sraRegInfo[a] {
                    // Virtualized object is always truthy, so never jumps on JMP_FALSE.
                    out += "    if (\(info.ptr) == NULL && (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a))))) goto L_sra_\(tgt);\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) goto L_sra_\(tgt);\n"
                }
            case UInt32(CH_OP_JMP_TRUE.rawValue):
                let tgt = ins.pc + ins.len + ins.sbx
                if let info = sraRegInfo[a] {
                    // Virtualized object is always truthy, so always jumps on JMP_TRUE.
                    out += "    if (\(info.ptr) != NULL || r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) goto L_sra_\(tgt);\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) goto L_sra_\(tgt);\n"
                }
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                if let nkind = spec.inlineNativeCalls[ins.pc] {
                    switch nkind {
                    case .math1(let fastKind, let cfn):
                        out += "    { uint64_t _mc = CH_ETAG_UNDEFINED;\n"
                        out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_mc) || !ch_is_native_fast_kind(cage, _mc, \(fastKind)) || !ch_is_number(r\(b + 1)), 0)) \(bail)\n"
                        out += "      r\(a) = ch_f64_to_u64(\(cfn)(ch_u64_to_f64(r\(b + 1)))); }\n"
                    case .math2(let fastKind, let cfn):
                        out += "    { uint64_t _mc = CH_ETAG_UNDEFINED;\n"
                        out += "      if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_mc) || !ch_is_native_fast_kind(cage, _mc, \(fastKind)) || !ch_is_number(r\(b + 1)) || !ch_is_number(r\(b + 2)), 0)) \(bail)\n"
                        out += "      r\(a) = ch_f64_to_u64(\(cfn)(ch_u64_to_f64(r\(b + 1)), ch_u64_to_f64(r\(b + 2)))); }\n"
                    case .arrayPush1, .arrayPop0, .strCharCodeAt1:
                        out += "    \(bail)\n"
                    }
                } else if let cid = sra.nestedThisSraCall[ins.pc], let calleeSra = sraModule.leavesById[cid] {
                    out += "    {\n"
                    out += "        uint64_t _mc = CH_ETAG_UNDEFINED;\n"
                    out += "        if (_sraThis != NULL) {\n"
                    out += "            if (__builtin_expect(!ch_aot_sra_resolve_method(vm, cage, _ep, _sraThis->epoch, _sraThis->shape, _sraThis->ctor, &ics[\(ins.extIC)], &_mc), 0)) \(bail)\n"
                    out += "        } else {\n"
                    out += "            if (__builtin_expect(!ch_aot_leaf_get_method(vm, cage, _ep, r\(b), &ics[\(ins.extIC)], &_mc), 0)) \(bail)\n"
                    out += "        }\n"
                    out += "        if (__builtin_expect(!ch_is_closure(_mc), 0)) \(bail)\n"
                    out += "        uint32_t _mClOff = ch_as_ptr(_mc);\n"
                    out += "        ChCellHeader _mHdr; memcpy(&_mHdr, cage + _mClOff, sizeof(_mHdr));\n"
                    out += "        if (__builtin_expect((_mHdr.flags & CH_FLAG_CLASS_CTOR) != 0 || (_mHdr.extra & CH_UNMAT_FN_BIT) != 0 || _mHdr.extra != _baseFn + \(cid)u, 0)) \(bail)\n"
                    out += "        uint64_t _mRet = CH_ETAG_UNDEFINED;\n"
                    _ = calleeSra
                    out += "        if (__builtin_expect(!\(prefix)_sra_\(cid)(vm, cage, &vm->funcs[_mHdr.extra], _mClOff, r\(b), _sraThis, &_mRet), 0)) \(bail)\n"
                    out += "        r\(a) = _mRet;\n"
                    out += "    }\n"
                } else {
                    out += "    \(bail)\n"
                }
            case UInt32(CH_OP_RET.rawValue):
                if !sra.canProduceSra {
                    out += "    *outRet = r\(a); return 1;\n"
                } else {
                    out += "    if (_wantSraOut) \(bail)\n"
                    out += "    *outRet = r\(a); return 1;\n"
                }
            default:
                out += "    \(bail)\n"
            }
            idx += 1
        }
        out += "    \(bail)\n"
        out += "}\n\n"
    }

    private static func emitNormalLeafGetProp(
        a: Int,
        b: Int,
        ic: UInt32,
        multiGetPropRegs: Set<Int>,
        knownObjRegs: inout Set<Int>,
        bail: String,
        indent: String,
        into out: inout String
    ) {
        if multiGetPropRegs.contains(b) {
            if knownObjRegs.contains(b) {
                out += "\(indent){ uint64_t _p = CH_ETAG_UNDEFINED;\n"
                out += "\(indent)  if (__builtin_expect(!ch_aot_leaf_get_prop_known_obj(vm, cage, _ep, _koOff_\(b), _koSh_\(b), &ics[\(ic)], &_p), 0)) \(bail)\n"
                out += "\(indent)  r\(a) = _p; }\n"
            } else if a != b {
                out += "\(indent){ uint64_t _p = CH_ETAG_UNDEFINED;\n"
                out += "\(indent)  if (__builtin_expect(!ch_aot_leaf_get_prop_capture_obj(vm, cage, _ep, r\(b), &ics[\(ic)], &_p, &_koOff_\(b), &_koSh_\(b)), 0)) \(bail)\n"
                out += "\(indent)  r\(a) = _p; }\n"
                knownObjRegs.insert(b)
            } else {
                out += "\(indent){ uint64_t _p = CH_ETAG_UNDEFINED;\n"
                out += "\(indent)  if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ic)], &_p), 0)) \(bail)\n"
                out += "\(indent)  r\(a) = _p; }\n"
            }
        } else {
            out += "\(indent){ uint64_t _p = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)  if (__builtin_expect(!ch_aot_leaf_get_prop(vm, cage, _ep, r\(b), &ics[\(ic)], &_p), 0)) \(bail)\n"
            out += "\(indent)  r\(a) = _p; }\n"
        }
    }

    private static func mathFastKind(_ cfn: String) -> String {
        switch cfn {
        case "sqrt":            return "CH_NATIVE_FAST_MATH_SQRT"
        case "fabs":            return "CH_NATIVE_FAST_MATH_ABS"
        case "floor":           return "CH_NATIVE_FAST_MATH_FLOOR"
        case "ceil":            return "CH_NATIVE_FAST_MATH_CEIL"
        case "trunc":           return "CH_NATIVE_FAST_MATH_TRUNC"
        case "ch_js_math_round": return "CH_NATIVE_FAST_MATH_ROUND"
        case "sin":             return "CH_NATIVE_FAST_MATH_SIN"
        case "cos":             return "CH_NATIVE_FAST_MATH_COS"
        case "log":             return "CH_NATIVE_FAST_MATH_LOG"
        case "exp":             return "CH_NATIVE_FAST_MATH_EXP"
        case "ch_js_math_clz32": return "CH_NATIVE_FAST_MATH_CLZ32"
        case "ch_js_math_min2":  return "CH_NATIVE_FAST_MATH_MIN"
        case "ch_js_math_max2":  return "CH_NATIVE_FAST_MATH_MAX"
        case "ch_js_math_pow":   return "CH_NATIVE_FAST_MATH_POW"
        case "atan2":           return "CH_NATIVE_FAST_MATH_ATAN2"
        case "ch_js_math_imul":  return "CH_NATIVE_FAST_MATH_IMUL"
        default:                return "0u"
        }
    }

    /// Plan per-function SRA slots (`1...4`) and tracked registers for `emitFunction`.
    /// Only activates in functions that have at least one SRA producer whose result flows
    /// (directly or via `MOVE`s) into an SRA consumer (`GET_PROP` or SRA-capable `CALL_METHOD`),
    /// OR is immediately overwritten dead (`var r = new Color(0,0,0); r = ...`).
    static func planFunction(
        insts: [DecodedInst],
        module: BytecodeModule,
        liveness: AOTEmitter.LivenessInfo,
        scalarRegs: AOTEmitter.RegSet,
        sraModule: SraModuleInfo,
        inlineLeavesById: [Int: InlineLeafSpec],
        directCandidatesAtPc: (DecodedInst) -> [Int],
        blockedPcs: Set<Int>,
        hasCatch: Bool
    ) -> SraFunctionPlan? {
        guard !sraModule.isEmpty && !insts.isEmpty && !hasCatch else { return nil }

        var loopHeaderPcs = Set<Int>()
        for ins in insts {
            if (ins.op == UInt32(CH_OP_JMP.rawValue) ||
                ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) && ins.sbx < 0 {
                loopHeaderPcs.insert(ins.pc + ins.len + ins.sbx)
            }
        }

        // First scan: find producer PCs and check whether each producer's result has at least one
        // non-escaping SRA consumption (or dead overwrite) before escaping!
        var candidateProducerPcs: [(pc: Int, dstReg: Int, layouts: [SraCtorLayout], isConstruct: Bool)] = []
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }

        for (i, ins) in insts.enumerated() {
            if blockedPcs.contains(ins.pc) || ins.a >= 64 { continue }
            var prodLayouts: [SraCtorLayout] = []
            var isConstruct = false
            if ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) || ins.op == UInt32(CH_OP_CALL.rawValue) ||
               ins.op == UInt32(CH_OP_CALL_THIS.rawValue) || ins.op == UInt32(CH_OP_TAIL_CALL.rawValue) {
                let cands = directCandidatesAtPc(ins)
                for cid in cands {
                    if let sra = sraModule.leavesById[cid], sra.canProduceSra, let lay = sra.producedLayout,
                       sra.base.numParams == ins.c {
                        if !prodLayouts.contains(where: { $0.layoutId == lay.layoutId }) {
                            prodLayouts.append(lay)
                        }
                    }
                }
            } else if ins.op == UInt32(CH_OP_CONSTRUCT.rawValue) && ins.c >= 2 && ins.c <= 4 {
                let cands = directCandidatesAtPc(ins)
                for cid in cands {
                    if let lay = sraModule.layoutByInitFnId[cid], lay.wrapperFnId == nil, lay.numFields == ins.c {
                        if !prodLayouts.contains(where: { $0.layoutId == lay.layoutId }) {
                            prodLayouts.append(lay)
                        }
                    }
                }
                for lay in sraModule.allLayouts where lay.wrapperFnId != nil && lay.numFields == ins.c {
                    if let wid = lay.wrapperFnId, cands.contains(wid) {
                        if !prodLayouts.contains(where: { $0.layoutId == lay.layoutId }) {
                            prodLayouts.append(lay)
                        }
                    }
                }
                isConstruct = !prodLayouts.isEmpty
            }
            guard !prodLayouts.isEmpty else { continue }

            // Check forward in the function whether `ins.a` (and any `MOVE` aliases) is consumed
            // by an SRA consumer (or overwritten dead) AND dies completely without unconditionally
            // escaping or surviving across a non-leaf call / loop header / back-edge.
            var aliasRegs: Set<Int> = [ins.a]
            var worthwhile = false
            var escaped = false
            var j = i + 1
            while j < insts.count && j - i <= 64 {
                let ni = insts[j]
                if loopHeaderPcs.contains(ni.pc) {
                    if aliasRegs.contains(where: { liveness.liveIn[j].contains($0) }) { escaped = true }
                    break
                }
                if ni.op == UInt32(CH_OP_JMP.rawValue) || ni.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ni.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    if ni.sbx < 0 {
                        // Back-edge materializes all active SRA slots.
                        if aliasRegs.contains(where: { liveness.liveIn[j].contains($0) }) { escaped = true }
                        break
                    }
                    if (ni.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ni.op == UInt32(CH_OP_JMP_TRUE.rawValue)) && aliasRegs.contains(ni.a) {
                        escaped = true; break
                    }
                    // Forward unconditional jump ends straight-line scan: conservatively reject if still live.
                    if ni.op == UInt32(CH_OP_JMP.rawValue) {
                        if aliasRegs.contains(where: { liveness.liveOut[j].contains($0) }) { escaped = true }
                        break
                    }
                } else if ni.op == UInt32(CH_OP_MOVE.rawValue) {
                    if aliasRegs.contains(ni.b) && ni.a < 64 {
                        aliasRegs.insert(ni.a)
                    } else {
                        aliasRegs.remove(ni.a)
                    }
                } else if ni.op == UInt32(CH_OP_GET_PROP.rawValue) {
                    if aliasRegs.contains(ni.b) {
                        if prodLayouts.contains(where: { $0.atomToField[ni.extAtom] != nil }) {
                            worthwhile = true
                        } else {
                            escaped = true; break
                        }
                    }
                    aliasRegs.remove(ni.a)
                } else if ni.op == UInt32(CH_OP_CALL_METHOD.rawValue) || ni.op == UInt32(CH_OP_CALL.rawValue) ||
                          ni.op == UInt32(CH_OP_CALL_THIS.rawValue) || ni.op == UInt32(CH_OP_TAIL_CALL.rawValue) {
                    let isCallThis = (ni.op == UInt32(CH_OP_CALL_THIS.rawValue) || ni.op == UInt32(CH_OP_TAIL_CALL.rawValue))
                    let isMethod = (ni.op == UInt32(CH_OP_CALL_METHOD.rawValue))
                    let calleeIsAlias = (!isMethod) && aliasRegs.contains(ni.b)
                    let thisIsAlias = isMethod ? aliasRegs.contains(ni.b) : (isCallThis && aliasRegs.contains(ni.b + 1))
                    let argBase = isCallThis ? (ni.b + 2) : (ni.b + 1)
                    var argAliasPositions: [Int] = []
                    for k in 0..<ni.c where aliasRegs.contains(argBase + k) {
                        argAliasPositions.append(k)
                    }
                    if calleeIsAlias {
                        escaped = true; break
                    }
                    let cands = directCandidatesAtPc(ni)
                    if thisIsAlias || !argAliasPositions.isEmpty {
                        let hasSraConsumer = cands.contains { cid in
                            guard let cs = sraModule.leavesById[cid], cs.base.numParams == ni.c else { return false }
                            if thisIsAlias && !cs.canAcceptSraThis { return false }
                            for pos in argAliasPositions {
                                if cs.inputLayouts[pos] == nil { return false }
                            }
                            return true
                        }
                        if hasSraConsumer {
                            worthwhile = true
                        } else {
                            escaped = true; break
                        }
                    } else {
                        // A non-leaf call while an alias is live across it will spill and materialize the alias!
                        let hasFastLeaf = cands.contains { cid in
                            inlineLeavesById[cid] != nil
                        }
                        if !hasFastLeaf && aliasRegs.contains(where: { liveness.liveOut[j].contains($0) && $0 != ni.a }) {
                            escaped = true; break
                        }
                    }
                    aliasRegs.remove(ni.a)
                } else if ni.op == UInt32(CH_OP_SET_PROP.rawValue) {
                    if aliasRegs.contains(ni.a) || aliasRegs.contains(ni.b) {
                        escaped = true; break
                    }
                } else if ni.op == UInt32(CH_OP_RET.rawValue) || ni.op == UInt32(CH_OP_THROW.rawValue) {
                    if aliasRegs.contains(ni.a) { escaped = true }
                    break
                } else if ni.op == UInt32(CH_OP_CONSTRUCT.rawValue) {
                    if aliasRegs.contains(ni.b) || (0..<ni.c).contains(where: { aliasRegs.contains(ni.b + 1 + $0) }) {
                        escaped = true; break
                    }
                    aliasRegs.remove(ni.a)
                } else {
                    let rw = instReadWriteRegs(ni)
                    if rw.reads.contains(where: { aliasRegs.contains($0) }) {
                        escaped = true; break
                    }
                    for w in rw.writes {
                        aliasRegs.remove(w)
                    }
                }
                // Prune any alias that is dead after instruction `j` (exact liveness!).
                aliasRegs = aliasRegs.filter { liveness.liveOut[j].contains($0) }
                if aliasRegs.isEmpty {
                    if !worthwhile {
                        // Dead overwrite without any escape (e.g. `var r = new Color(0,0,0); r = ...`).
                        worthwhile = true
                    }
                    break
                }
                j += 1
            }
            if !aliasRegs.isEmpty {
                // Still live past scan window: conservatively assume it escapes / materializes.
                escaped = true
            }
            if worthwhile && !escaped {
                candidateProducerPcs.append((ins.pc, ins.a, prodLayouts, isConstruct))
            }
        }
        guard !candidateProducerPcs.isEmpty else { return nil }

        // Assign SRA slots `0..<4` cleanly (round-robin by producer dstReg, keeping distinct live temps separate).
        var slotByDstReg: [Int: Int] = [:]
        var producerSlotAtPc: [Int: Int] = [:]
        var constructLayoutsAtPc: [Int: [SraCtorLayout]] = [:]
        var nextSlot = 0
        for prod in candidateProducerPcs {
            let slot: Int
            if let existing = slotByDstReg[prod.dstReg] {
                slot = existing
            } else if nextSlot < 4 {
                slot = nextSlot
                slotByDstReg[prod.dstReg] = slot
                nextSlot += 1
            } else {
                // Reuse slot 0 (materializes any still-live alias of slot 0 on overwrite, preserving soundness).
                slot = nextSlot % 4
                nextSlot += 1
            }
            producerSlotAtPc[prod.pc] = slot
            if prod.isConstruct {
                constructLayoutsAtPc[prod.pc] = prod.layouts
            }
        }
        let slotCount = min(nextSlot, 4)
        guard slotCount > 0 else { return nil }

        // Propagate tracked registers via `MOVE` closure from all producer dstRegs (up to 64 regs).
        var tracked = Set<Int>(candidateProducerPcs.map { $0.dstReg })
        var changed = true
        while changed {
            changed = false
            for ins in insts where ins.op == UInt32(CH_OP_MOVE.rawValue) {
                if tracked.contains(ins.b) && ins.a < 64 {
                    if tracked.insert(ins.a).inserted { changed = true }
                }
            }
        }
        return SraFunctionPlan(
            trackedRegs: tracked.sorted(),
            trackedRegSet: tracked,
            slotCount: slotCount,
            producerSlotAtPc: producerSlotAtPc,
            constructLayoutsAtPc: constructLayoutsAtPc,
            loopHeaderPcs: loopHeaderPcs
        )
    }

    /// Emit a single `CH_NOINLINE CH_COLD` helper `\(prefix)_sra_mat_fast` that materializes a
    /// `ChSraTuple` via its fast nursery wrapper (`inlwrap3` / `inlctor`), returning `CH_ETAG_EMPTY`
    /// only on nursery exhaustion or `gcStress` (so caller falls back to `ch_aot_construct_generic`).
    static func emitMaterializeHelper(
        layouts: [SraCtorLayout],
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        prefix: String,
        into out: inout String
    ) {
        guard !layouts.isEmpty else { return }
        out += "static inline uint32_t \(prefix)_sra_layout_argc(uint32_t lay) {\n"
        out += "    switch (lay) {\n"
        for lay in layouts {
            out += "    case \(lay.layoutId)u: return \(lay.numFields)u;\n"
        }
        out += "    default: return 0u;\n"
        out += "    }\n"
        out += "}\n\n"
        out += "static CH_NOINLINE CH_COLD uint64_t \(prefix)_sra_mat_fast(ChVmState * __restrict vm, uint32_t baseFn, const ChSraTuple * __restrict t, uint64_t ctorVal) {\n"
        out += "    switch (t->layout) {\n"
        for lay in layouts {
            out += "    case \(lay.layoutId)u: {\n"
            if let wid = lay.wrapperFnId {
                let a0 = lay.numFields > 0 ? "ch_f64_to_u64(t->f[0])" : "CH_ETAG_UNDEFINED"
                let a1 = lay.numFields > 1 ? "ch_f64_to_u64(t->f[1])" : "CH_ETAG_UNDEFINED"
                let a2 = lay.numFields > 2 ? "ch_f64_to_u64(t->f[2])" : "CH_ETAG_UNDEFINED"
                if lay.numFields <= 3 {
                    out += "        return \(prefix)_inlwrap3_\(wid)(vm, ((uint64_t)baseFn << 32) | \(lay.numFields)u, ctorVal, \(a0), \(a1), \(a2));\n"
                } else {
                    let args = (0..<lay.numFields).map { "ch_f64_to_u64(t->f[\($0)])" }.joined(separator: ", ")
                    out += "        uint64_t _wa[\(lay.numFields)] = { \(args) };\n"
                    out += "        return \(prefix)_inlwrapN_\(wid)(vm, baseFn, ctorVal, _wa, \(lay.numFields)u);\n"
                }
            } else if let cspec = ctorLeavesById[lay.initFnId] {
                out += "        if (__builtin_expect(vm->gcStress != 0 || vm->hasFuelLimit != 0 || vm->debugFlags != 0 || !ch_is_closure(ctorVal), 0)) return CH_ETAG_EMPTY;\n"
                out += "        uint32_t _clOff = ch_as_ptr(ctorVal);\n"
                out += "        if (__builtin_expect(_clOff == 0u, 0)) return CH_ETAG_EMPTY;\n"
                out += "        ChClosureCell _cl; memcpy(&_cl, vm->cageBase + _clOff, sizeof(_cl));\n"
                out += "        uint32_t _fnId = baseFn + \(lay.initFnId)u;\n"
                out += "        if (__builtin_expect((_cl.header.flags & CH_FLAG_NON_CTOR) != 0 || _cl.env == 0u || _cl.header.extra != _fnId || _fnId >= vm->numFuncs, 0)) return CH_ETAG_EMPTY;\n"
                out += "        const ChFuncMeta *_cfm = &vm->funcs[_fnId];\n"
                out += "        if (__builtin_expect(_cfm->pad1 != (uint16_t)vm->padFast || (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) != 0, 0)) return CH_ETAG_EMPTY;\n"
                out += "        uint64_t _ret = CH_ETAG_UNDEFINED;\n"
                var argStr = "vm, vm->cageBase, _cfm, _clOff, _cl.env"
                for p in 0..<cspec.numParams {
                    argStr += ", ch_f64_to_u64(t->f[\(p)])"
                }
                argStr += ", &_ret"
                out += "        if (__builtin_expect(\(prefix)_inlctor_\(lay.initFnId)(\(argStr)), 1)) return _ret;\n"
                out += "        return CH_ETAG_EMPTY;\n"
            } else {
                out += "        return CH_ETAG_EMPTY;\n"
            }
            out += "    }\n"
        }
        out += "    default: return CH_ETAG_EMPTY;\n"
        out += "    }\n"
        out += "}\n\n"
        out += "static CH_NOINLINE CH_COLD CH_UNUSED int32_t \(prefix)_sra_mat_slot_frame(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint32_t baseFn, uint32_t nregs, ChSraTuple * __restrict slots, uint8_t * __restrict refs, const uint8_t * __restrict regIds, uint32_t numTracked, uint32_t slotIdx, uint32_t ctorReg, uint64_t *ioExtraRoot) {\n"
        out += "    uint64_t _ctorVal = fp->regs[ctorReg];\n"
        out += "    uint64_t _mObj = \(prefix)_sra_mat_fast(vm, baseFn, &slots[slotIdx], _ctorVal);\n"
        out += "    if (__builtin_expect(_mObj == CH_ETAG_EMPTY, 0)) {\n"
        out += "        uint32_t _mArgc = \(prefix)_sra_layout_argc(slots[slotIdx].layout);\n"
        out += "        int32_t _mSt = ch_aot_sra_mat_slow(vm, fp, nregs, &slots[slotIdx], _ctorVal, _mArgc, ioExtraRoot, &_mObj);\n"
        out += "        if (__builtin_expect(_mSt != CH_DISPATCH_OK, 0)) return _mSt;\n"
        out += "    }\n"
        out += "    uint64_t * __restrict fregs = fp->regs;\n"
        out += "    uint8_t want = (uint8_t)(slotIdx + 1u);\n"
        out += "    for (uint32_t i = 0u; i < numTracked; i++) {\n"
        out += "        if (refs[i] == want) { fregs[regIds[i]] = _mObj; refs[i] = 0u; }\n"
        out += "    }\n"
        out += "    slots[slotIdx].layout = 0u;\n"
        out += "    return CH_DISPATCH_OK;\n"
        out += "}\n\n"
        out += "static CH_NOINLINE CH_COLD CH_UNUSED int32_t \(prefix)_sra_mat_all_frame(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint32_t baseFn, uint32_t nregs, ChSraTuple * __restrict slots, uint8_t * __restrict refs, const uint8_t * __restrict regIds, uint32_t numTracked, uint64_t liveMask64, uint64_t *ioExtraRoot) {\n"
        out += "    for (uint32_t i = 0u; i < numTracked; i++) {\n"
        out += "        uint8_t rf = refs[i];\n"
        out += "        if (rf == 0u) continue;\n"
        out += "        uint32_t reg = regIds[i];\n"
        out += "        if ((liveMask64 & (1ULL << reg)) == 0ULL) { refs[i] = 0u; continue; }\n"
        out += "        int32_t st = \(prefix)_sra_mat_slot_frame(vm, fp, baseFn, nregs, slots, refs, regIds, numTracked, (uint32_t)rf - 1u, reg, ioExtraRoot);\n"
        out += "        if (__builtin_expect(st != CH_DISPATCH_OK, 0)) return st;\n"
        out += "    }\n"
        out += "    return CH_DISPATCH_OK;\n"
        out += "}\n\n"
    }
}
