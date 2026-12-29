import CChamoisABI
import ChamoisCore
import Foundation

/// Module-wide planned object layout analysis and per-function multi-field shape-view planner.
///
/// Scans all object literals (`NEW_OBJ_BUF`, `NEW_OBJECT` + straight-line `SET_PROP` chains) and
/// constructor `this.<prop> = ...` initialization sequences across a `BytecodeModule` to discover
/// consistent inline slot assignments. When a basic block or `FastLeaf` accesses 2+ own properties
/// on the same object register whose keys map unambiguously to constant inline slots across every
/// matching module layout, `AOTEmitter` and `FastLeaf` emit ONE runtime-verified shape-view guard
/// (`ch_aot_shape_view_check` backed by `ChVmState.shapeViewCache`) and lower every property load
/// and store in the span to direct constant inline offsets (`sizeof(ChObjectCell) + slot * 4`).
///
/// Soundness: planned slots are strictly speculative hints verified at runtime against the
/// function's warmed `ChPic4` (or `megaGetCache`/`megaSetCache`) `CH_PIC_OWN_INLINE` entries,
/// `hdr.aux`, and object flags. Any mismatch falls back cleanly to standard per-property PICs.
// @ref LLP 0003#inline-slot-invariance -- Runtime verifier checks CH_PIC_OWN_INLINE and slot < hdr.aux
// @ref LLP 0004#soundness-contract -- Planned shape views guard shape, epoch, flags, and slot bounds
struct PlannedModuleLayouts {
    /// Observed inline property layout: atomId -> inline slot index (`0..<inlineCap`).
    struct Layout {
        let inlineCap: Int
        let slotByAtom: [UInt32: Int]
    }

    let layouts: [Layout]

    static let empty = PlannedModuleLayouts(layouts: [])

    static func analyzeModule(
        _ module: BytecodeModule,
        globalCandidates: [String: [Int]] = [:],
        upvalCandidates: [Int: [Int: [Int]]] = [:]
    ) -> PlannedModuleLayouts {
        var collected: [Layout] = []
        var seenSignatures = Set<[UInt32]>()

        func addLayout(orderedAtoms: [UInt32], inlineCap: Int) {
            guard orderedAtoms.count >= 2 && inlineCap >= 2 else { return }
            let usable = min(orderedAtoms.count, min(inlineCap, 64))
            guard usable >= 2 else { return }
            let prefix = Array(orderedAtoms.prefix(usable))
            guard seenSignatures.insert(prefix).inserted else { return }
            var map: [UInt32: Int] = [:]
            map.reserveCapacity(usable)
            for (slot, atom) in prefix.enumerated() {
                map[atom] = slot
            }
            collected.append(Layout(inlineCap: inlineCap, slotByAtom: map))
        }

        // 1. Constant object literal templates (`CH_OP_NEW_OBJ_BUF`).
        for desc in module.literalObjects {
            let start = Int(desc.entryOffset)
            let cnt = Int(desc.count)
            guard cnt >= 2, start >= 0, start + cnt <= module.literalObjEntries.count else { continue }
            var keys: [UInt32] = []
            keys.reserveCapacity(cnt)
            var seen = Set<UInt32>()
            for i in 0..<cnt {
                let atom = module.literalObjEntries[start + i].atomIdx
                if seen.insert(atom).inserted {
                    keys.append(atom)
                }
            }
            addLayout(orderedAtoms: keys, inlineCap: Int(desc.inlineCap))
        }

        // 2. Per-function scan for `NEW_OBJECT` + straight-line `SET_PROP` chains and
        //    constructor / `initialize` `this.<prop> = ...` sequences.
        let nf = module.functions.count
        var ctorOwnKeys: [Int: [UInt32]] = [:]

        for id in 0..<nf {
            let fn = module.functions[id]
            let insts = decodeInstructions(fn.code)
            guard !insts.isEmpty else { continue }
            var labels = Set<Int>()
            for ins in insts {
                switch ins.op {
                case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                     UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue):
                    labels.insert(ins.pc + ins.len + ins.sbx)
                default:
                    if !ins.switchTargets.isEmpty {
                        for t in ins.switchTargets { labels.insert(t) }
                    }
                }
            }

            // 2a. Object literal `NEW_OBJECT` + straight-line `SET_PROP` chains.
            var i = 0
            while i < insts.count {
                let ins = insts[i]
                if ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) {
                    let objReg = ins.a
                    let cap = ins.b == 0 ? 4 : max(ins.b, 2)
                    var keys: [UInt32] = []
                    var seen = Set<UInt32>()
                    var j = i + 1
                    while j < insts.count && keys.count < cap {
                        let nxt = insts[j]
                        if labels.contains(nxt.pc) { break }
                        if nxt.op == UInt32(CH_OP_SET_PROP.rawValue) && nxt.a == objReg {
                            if seen.insert(nxt.extAtom).inserted {
                                keys.append(nxt.extAtom)
                            }
                            j += 1
                            continue
                        }
                        if nxt.op == UInt32(CH_OP_JMP.rawValue) ||
                           nxt.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                           nxt.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
                           nxt.op == UInt32(CH_OP_RET.rawValue) ||
                           nxt.op == UInt32(CH_OP_THROW.rawValue) ||
                           nxt.op == UInt32(CH_OP_CALL.rawValue) ||
                           nxt.op == UInt32(CH_OP_CALL_THIS.rawValue) ||
                           nxt.op == UInt32(CH_OP_CALL_METHOD.rawValue) ||
                           nxt.op == UInt32(CH_OP_TAIL_CALL.rawValue) {
                            break
                        }
                        // Stop if objReg itself is overwritten.
                        if nxt.op != UInt32(CH_OP_SET_PROP.rawValue) &&
                           nxt.op != UInt32(CH_OP_SET_ELEM.rawValue) &&
                           nxt.op != UInt32(CH_OP_ARRAY_PUSH.rawValue) &&
                           nxt.op != UInt32(CH_OP_SET_GLOBAL.rawValue) &&
                           nxt.op != UInt32(CH_OP_SET_CL_UPVAL.rawValue) &&
                           nxt.op != UInt32(CH_OP_STORE_CELL.rawValue) &&
                           nxt.op != UInt32(CH_OP_NOP.rawValue) &&
                           nxt.a == objReg {
                            break
                        }
                        j += 1
                    }
                    if keys.count >= 2 {
                        addLayout(orderedAtoms: keys, inlineCap: cap)
                    }
                }
                i += 1
            }

            // 2b. Constructor / `initialize` `this.<prop> = ...` sequences.
            // Step cleanly over pure value-selection diamonds (e.g. `this.x = x ? x : 0` or `x || 0`)
            // that contain no `SET_PROP` on `this`, no calls, and no backward jumps.
            guard !fn.isTopLevel && fn.generatorKind == 0 else { continue }
            var pcToIdx: [Int: Int] = [:]
            pcToIdx.reserveCapacity(insts.count)
            for (idx, ins) in insts.enumerated() { pcToIdx[ins.pc] = idx }
            func tryStepValueDiamond(from idx: Int, thisRegs: Set<Int>) -> Int? {
                let ins = insts[idx]
                guard ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue),
                      ins.sbx >= 0,
                      let tgtIdx = pcToIdx[ins.pc + ins.len + ins.sbx],
                      tgtIdx > idx, tgtIdx - idx <= 16 else { return nil }
                func rangeIsPureValue(_ lo: Int, _ hi: Int) -> Bool {
                    for k in lo..<hi {
                        let ci = insts[k]
                        switch ci.op {
                        case UInt32(CH_OP_SET_PROP.rawValue):
                            if thisRegs.contains(ci.a) { return false }
                        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue),
                             UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue),
                             UInt32(CH_OP_CONSTRUCT.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue),
                             UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                             UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue):
                            return false
                        case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                             UInt32(CH_OP_JMP_TRUE.rawValue):
                            if ci.sbx < 0 { return false }
                        default:
                            if thisRegs.contains(ci.a) { return false }
                        }
                    }
                    return true
                }
                guard rangeIsPureValue(idx + 1, tgtIdx) else { return nil }
                let prev = insts[tgtIdx - 1]
                if prev.op == UInt32(CH_OP_JMP.rawValue) && prev.sbx >= 0,
                   let joinIdx = pcToIdx[prev.pc + prev.len + prev.sbx],
                   joinIdx >= tgtIdx && joinIdx - tgtIdx <= 16 && rangeIsPureValue(tgtIdx, joinIdx) {
                    return joinIdx
                }
                return tgtIdx
            }

            func tryStepSamePropDiamond(from idx: Int, thisRegs: Set<Int>) -> (joinIdx: Int, atom: UInt32)? {
                let ins = insts[idx]
                guard ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue),
                      ins.sbx >= 0,
                      let tgtIdx = pcToIdx[ins.pc + ins.len + ins.sbx],
                      tgtIdx > idx + 1, tgtIdx - idx <= 16 else { return nil }
                let prev = insts[tgtIdx - 1]
                guard prev.op == UInt32(CH_OP_JMP.rawValue) && prev.sbx >= 0,
                      let joinIdx = pcToIdx[prev.pc + prev.len + prev.sbx],
                      joinIdx > tgtIdx && joinIdx - tgtIdx <= 16 else { return nil }
                func singleThisSetAtom(_ lo: Int, _ hi: Int) -> UInt32? {
                    var found: UInt32? = nil
                    for k in lo..<hi {
                        let ci = insts[k]
                        switch ci.op {
                        case UInt32(CH_OP_SET_PROP.rawValue):
                            guard thisRegs.contains(ci.a) else { return nil }
                            if found != nil { return nil }
                            found = ci.extAtom
                        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue),
                             UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue),
                             UInt32(CH_OP_CONSTRUCT.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue),
                             UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                             UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
                             UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                             UInt32(CH_OP_JMP_TRUE.rawValue):
                            return nil
                        default:
                            if thisRegs.contains(ci.a) { return nil }
                        }
                    }
                    return found
                }
                guard let a1 = singleThisSetAtom(idx + 1, tgtIdx - 1),
                      let a2 = singleThisSetAtom(tgtIdx, joinIdx),
                      a1 == a2 else { return nil }
                return (joinIdx, a1)
            }

            var thisRegs = Set<Int>()
            var keys: [UInt32] = []
            var seen = Set<UInt32>()
            var sawSideEffectBeforeFirstSet = false
            var aborted = false
            var idx2b = 0
            while idx2b < insts.count {
                let ins = insts[idx2b]
                if labels.contains(ins.pc) {
                    break
                }
                switch ins.op {
                case UInt32(CH_OP_LOAD_THIS.rawValue):
                    if ins.b <= 1 { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                case UInt32(CH_OP_MOVE.rawValue):
                    if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                case UInt32(CH_OP_SET_PROP.rawValue):
                    if thisRegs.contains(ins.a) {
                        if sawSideEffectBeforeFirstSet {
                            aborted = true
                            break
                        }
                        if seen.insert(ins.extAtom).inserted {
                            keys.append(ins.extAtom)
                        }
                    }
                case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue),
                     UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue),
                     UInt32(CH_OP_SUPER_INIT.rawValue):
                    thisRegs.remove(ins.a)
                    if keys.isEmpty {
                        sawSideEffectBeforeFirstSet = true
                    } else {
                        aborted = true
                    }
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    if let joinIdx = tryStepValueDiamond(from: idx2b, thisRegs: thisRegs) {
                        idx2b = joinIdx
                        // Consume the join label cleanly by advancing directly into the post-diamond instructions.
                        while idx2b < insts.count && insts[idx2b].op == UInt32(CH_OP_NOP.rawValue) { idx2b += 1 }
                        if idx2b < insts.count {
                            // Step the first instruction at joinIdx even though joinIdx is a label!
                            let jIns = insts[idx2b]
                            if jIns.op == UInt32(CH_OP_SET_PROP.rawValue) && thisRegs.contains(jIns.a) {
                                if sawSideEffectBeforeFirstSet { aborted = true; break }
                                if seen.insert(jIns.extAtom).inserted { keys.append(jIns.extAtom) }
                                idx2b += 1
                                continue
                            } else if jIns.op == UInt32(CH_OP_JMP_FALSE.rawValue) || jIns.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                                // Handle chained diamonds (e.g. `a || b || 0`) directly.
                                if let nextJoin = tryStepValueDiamond(from: idx2b, thisRegs: thisRegs) {
                                    idx2b = nextJoin
                                    continue
                                }
                                aborted = true
                                break
                            } else if jIns.op == UInt32(CH_OP_MOVE.rawValue) ||
                                      jIns.op == UInt32(CH_OP_LOAD_INT.rawValue) ||
                                      jIns.op == UInt32(CH_OP_LOAD_CONST.rawValue) ||
                                      jIns.op == UInt32(CH_OP_LOAD_IMM.rawValue) ||
                                      jIns.op == UInt32(CH_OP_LOAD_STR.rawValue) ||
                                      jIns.op == UInt32(CH_OP_GET_GLOBAL.rawValue) ||
                                      jIns.op == UInt32(CH_OP_GET_PROP.rawValue) {
                                thisRegs.remove(jIns.a)
                                idx2b += 1
                                continue
                            }
                        }
                        aborted = true
                        break
                    }
                    if let sameProp = tryStepSamePropDiamond(from: idx2b, thisRegs: thisRegs) {
                        if sawSideEffectBeforeFirstSet { aborted = true; break }
                        if seen.insert(sameProp.atom).inserted { keys.append(sameProp.atom) }
                        idx2b = sameProp.joinIdx
                        while idx2b < insts.count && insts[idx2b].op == UInt32(CH_OP_NOP.rawValue) { idx2b += 1 }
                        if idx2b < insts.count {
                            let jIns = insts[idx2b]
                            if jIns.op == UInt32(CH_OP_SET_PROP.rawValue) && thisRegs.contains(jIns.a) {
                                if seen.insert(jIns.extAtom).inserted { keys.append(jIns.extAtom) }
                                idx2b += 1
                                continue
                            } else if jIns.op == UInt32(CH_OP_RET.rawValue) {
                                break
                            }
                        }
                        break
                    }
                    aborted = true
                case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_RET.rawValue),
                     UInt32(CH_OP_THROW.rawValue):
                    aborted = true
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                     UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                     UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue):
                    break
                default:
                    thisRegs.remove(ins.a)
                }
                if aborted { break }
                idx2b += 1
            }
            if !sawSideEffectBeforeFirstSet && keys.count >= 2 {
                // `new F()` allocates inlineCap >= 8 (CH_CTOR_INLINE_DEFAULT).
                let cap = max(8, keys.count)
                ctorOwnKeys[id] = keys
                addLayout(orderedAtoms: keys, inlineCap: cap)
            }
        }

        // 3. Second pass for simple `Super.call(this, ...); this.c = ...; this.d = ...;` constructors
        //    where `Super` is a global or captured variable with one candidate that has a known entry layout.
        if !ctorOwnKeys.isEmpty && !(globalCandidates.isEmpty && upvalCandidates.isEmpty) {
            for id in 0..<nf where ctorOwnKeys[id] == nil {
                let fn = module.functions[id]
                guard !fn.isTopLevel && fn.generatorKind == 0 else { continue }
                let insts = decodeInstructions(fn.code)
                guard !insts.isEmpty else { continue }
                var labels = Set<Int>()
                for ins in insts {
                    if ins.op == UInt32(CH_OP_JMP.rawValue) || ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) || ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                        labels.insert(ins.pc + ins.len + ins.sbx)
                    }
                }
                var thisRegs = Set<Int>()
                var regCallee: [Int: [Int]] = [:]
                var keys: [UInt32] = []
                var seen = Set<UInt32>()
                var resolvedSuper = false
                var ok = true
                for ins in insts {
                    if labels.contains(ins.pc) { break }
                    switch ins.op {
                    case UInt32(CH_OP_LOAD_THIS.rawValue):
                        if ins.b <= 1 { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                        regCallee[ins.a] = nil
                    case UInt32(CH_OP_GET_GLOBAL.rawValue):
                        thisRegs.remove(ins.a)
                        let ai = Int(ins.extAtom)
                        regCallee[ins.a] = ai < module.atoms.count ? globalCandidates[module.atoms[ai]] : nil
                    case UInt32(CH_OP_GET_UPVAL.rawValue):
                        thisRegs.remove(ins.a)
                        regCallee[ins.a] = upvalCandidates[id]?[ins.b]
                    case UInt32(CH_OP_LOAD_CELL.rawValue):
                        thisRegs.remove(ins.a)
                        regCallee[ins.a] = regCallee[ins.b]
                    case UInt32(CH_OP_MOVE.rawValue):
                        if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                        regCallee[ins.a] = regCallee[ins.b]
                    case UInt32(CH_OP_CALL_METHOD.rawValue):
                        thisRegs.remove(ins.a)
                        let ai = Int(ins.extAtom)
                        if !resolvedSuper && keys.isEmpty && ai < module.atoms.count && module.atoms[ai] == "call" &&
                           ins.c >= 1 && thisRegs.contains(ins.b + 1),
                           let cands = regCallee[ins.b], cands.count == 1,
                           let superKeys = ctorOwnKeys[cands[0]] {
                            for sk in superKeys where seen.insert(sk).inserted {
                                keys.append(sk)
                            }
                            resolvedSuper = true
                        } else {
                            ok = false
                        }
                        regCallee[ins.a] = nil
                    case UInt32(CH_OP_SET_PROP.rawValue):
                        if thisRegs.contains(ins.a) {
                            if !resolvedSuper { ok = false; break }
                            if seen.insert(ins.extAtom).inserted {
                                keys.append(ins.extAtom)
                            }
                        }
                    case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                         UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
                         UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_CALL.rawValue),
                         UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue),
                         UInt32(CH_OP_SUPER_INIT.rawValue):
                        ok = false
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                         UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                         UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue):
                        break
                    default:
                        thisRegs.remove(ins.a)
                        regCallee[ins.a] = nil
                    }
                    if !ok { break }
                }
                if resolvedSuper && keys.count >= 2 {
                    addLayout(orderedAtoms: keys, inlineCap: max(8, keys.count))
                }
            }
        }

        return PlannedModuleLayouts(layouts: collected)
    }

    /// Resolve a set of accessed property atoms (`>= 2` distinct atoms) to unambiguous planned
    /// inline slot indices. Returns `nil` unless at least one module layout contains all `atoms`
    /// and every matching layout assigns the exact same inline slot to each atom.
    func resolveSlots(for atoms: [UInt32]) -> [UInt32: Int]? {
        guard atoms.count >= 2 && !layouts.isEmpty else { return nil }
        var agreed: [UInt32: Int]? = nil
        for layout in layouts {
            var candidate: [UInt32: Int] = [:]
            candidate.reserveCapacity(atoms.count)
            var allPresent = true
            for a in atoms {
                guard let s = layout.slotByAtom[a], s < layout.inlineCap else {
                    allPresent = false
                    break
                }
                candidate[a] = s
            }
            if !allPresent { continue }
            if let existing = agreed {
                if existing != candidate { return nil }
            } else {
                agreed = candidate
            }
        }
        return agreed
    }
}

/// One planned multi-field shape-view span on a single object register within a basic block.
struct PlannedShapeViewSpan {
    let groupId: Int
    let objReg: Int
    let startPc: Int
    let hasWrites: Bool
    /// True when this span is established in the entry block and persists across forward branches
    /// (zeroed on spills, non-leaf calls, and aliasing non-shape-view stores).
    let isEntrySpan: Bool
    /// Deduplicated verification entries: `(atom, icIdx, expectedSlot, isWrite)` checked once on miss.
    let verifyEntries: [(atom: UInt32, icIdx: UInt32, slot: Int, isWrite: Bool)]
    /// Maps instruction PC (`GET_PROP` or `SET_PROP`) in this span -> planned inline slot index.
    let slotAtPc: [Int: Int]
}

enum PlannedShapeViewPlanner {
    /// Discover non-overlapping entry-dominated (forward-branch) and basic-block shape-view spans
    /// for `emitFunction`. Covers 2+ accesses across 2+ distinct atoms on one object register
    /// whose slots are unambiguously planned across the module (layering cleanly beneath `propCache`).
    static func detectSpans(
        insts: [DecodedInst],
        numParams: Int,
        module: BytecodeModule,
        layouts: PlannedModuleLayouts,
        labelPcs: Set<Int>,
        blockedPcs: Set<Int>,
        getPropClosureHintAtPc: Set<Int>,
        pureCallPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo?,
        maxGroups: Int = 12
    ) -> (
        spansByStartPc: [Int: [PlannedShapeViewSpan]],
        accessAtPc: [Int: (groupId: Int, slot: Int)],
        groupObjReg: [Int],
        entryGroupIds: Set<Int>,
        groupCount: Int
    ) {
        guard !layouts.layouts.isEmpty && !insts.isEmpty else {
            return ([:], [:], [], [], 0)
        }

        struct RawAccess {
            let pc: Int
            let atom: UInt32
            let icIdx: UInt32
            let isWrite: Bool
            let inEntryBlock: Bool
        }

        var spans: [PlannedShapeViewSpan] = []
        var claimedPcs = Set<Int>()

        // 1. Entry-dominated forward-branch spans for immutable entry registers (`this` defined once
        //    in the entry block, plus unmodified formal parameters `0..<numParams`).
        var backJumpTargets = Set<Int>()
        for ins in insts {
            if (ins.op == UInt32(CH_OP_JMP.rawValue) ||
                ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) && ins.sbx < 0 {
                backJumpTargets.insert(ins.pc + ins.len + ins.sbx)
            }
        }
        let firstLabelPc = labelPcs.min() ?? Int.max
        let firstLoopPc = backJumpTargets.min() ?? Int.max
        var defCount: [Int: Int] = [:]
        var entryThisRegs = Set<Int>()
        for (i, ins) in insts.enumerated() {
            if ins.op == UInt32(CH_OP_LOAD_THIS.rawValue) && ins.b <= 1 && ins.pc < firstLabelPc {
                entryThisRegs.insert(ins.a)
            }
            if let lv = liveness {
                lv.defs[i].forEach { defCount[$0, default: 0] += 1 }
            } else {
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                     UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                     UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                     UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue):
                    break
                default:
                    defCount[ins.a, default: 0] += 1
                }
            }
        }
        var immutableEntryRegs = Set<Int>()
        // A parameter also has a value on entry, so `p = this` gives its register a second value.
        for r in entryThisRegs where defCount[r] == 1 && r >= numParams { immutableEntryRegs.insert(r) }
        for p in 0..<numParams where defCount[p] == nil { immutableEntryRegs.insert(p) }

        if !immutableEntryRegs.isEmpty {
            // Compute PCs inside cold throw blocks so never-taken error paths don't block
            // shape-view verification from warming on normal calls.
            var coldThrowPcs = Set<Int>()
            var blkStart = 0
            for (idx, ins) in insts.enumerated() {
                if idx > blkStart && labelPcs.contains(ins.pc) { blkStart = idx }
                if ins.op == UInt32(CH_OP_THROW.rawValue) {
                    for k in blkStart...idx { coldThrowPcs.insert(insts[k].pc) }
                    blkStart = idx + 1
                } else if ins.op == UInt32(CH_OP_JMP.rawValue) ||
                          ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                          ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
                          ins.op == UInt32(CH_OP_RET.rawValue) {
                    blkStart = idx + 1
                }
            }
            var entryAccesses: [Int: [RawAccess]] = [:]
            var hasEntryGet = Set<Int>()
            var poisonedEntry = false
            for ins in insts {
                let ipc = ins.pc
                if blockedPcs.contains(ipc) || ipc >= firstLoopPc {
                    poisonedEntry = true
                    break
                }
                if ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) ||
                   ins.op == UInt32(CH_OP_SET_PROTO.rawValue) {
                    poisonedEntry = true
                    break
                }
                if coldThrowPcs.contains(ipc) { continue }
                let inEntry = ipc < firstLabelPc
                if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                    if immutableEntryRegs.contains(ins.b) {
                        let atomName: String? = Int(ins.extAtom) < module.atoms.count ? module.atoms[Int(ins.extAtom)] : nil
                        if atomName != "prototype" && !getPropClosureHintAtPc.contains(ipc) {
                            if inEntry { hasEntryGet.insert(ins.b) }
                            if hasEntryGet.contains(ins.b) {
                                entryAccesses[ins.b, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: false, inEntryBlock: inEntry))
                            }
                        }
                    }
                    continue
                }
                if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                    if immutableEntryRegs.contains(ins.a) && hasEntryGet.contains(ins.a) {
                        entryAccesses[ins.a, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: true, inEntryBlock: inEntry))
                    }
                    continue
                }
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue),
                     UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                     UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                     UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_MOVE.rawValue),
                     UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                     UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                     UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                     UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                     UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                     UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                     UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                     UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                     UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
                     UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                     UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                     UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue):
                    break
                case UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_CALL.rawValue):
                    // Entry views persist across pure/FastLeaf calls (misses spill and zero `_svOff_g`).
                    // Any non-pure call always spills and zeroes `_svOff_g`, so stop collecting after it.
                    if !pureCallPcs.contains(ipc) {
                        if !hasEntryGet.isEmpty { poisonedEntry = true }
                    }
                case UInt32(CH_OP_CONSTRUCT.rawValue):
                    // `CONSTRUCT` before `hasEntryGet` is harmless; after `hasEntryGet` it may run GC.
                    if !hasEntryGet.isEmpty { poisonedEntry = true }
                default:
                    if !hasEntryGet.isEmpty { poisonedEntry = true }
                }
                if poisonedEntry { break }
            }
            for reg in entryAccesses.keys.sorted() {
                guard spans.count < maxGroups else { break }
                guard let accesses = entryAccesses[reg], accesses.count >= 3 else { continue }
                guard let first = accesses.first, !first.isWrite && first.inEntryBlock else { continue }
                var distinctAtoms: [UInt32] = []
                var seen = Set<UInt32>()
                for acc in accesses where seen.insert(acc.atom).inserted {
                    distinctAtoms.append(acc.atom)
                }
                guard distinctAtoms.count >= 3 else { continue }
                guard let slotMap = layouts.resolveSlots(for: distinctAtoms) else { continue }

                // Prefer verifying an entry-block IC for each atom (and SET_PROP IC when atom is written).
                var verifyByAtom: [UInt32: (icIdx: UInt32, slot: Int, isWrite: Bool, inEntry: Bool)] = [:]
                var slotAtPc: [Int: Int] = [:]
                var hasWrites = false
                for acc in accesses {
                    guard let s = slotMap[acc.atom] else { continue }
                    slotAtPc[acc.pc] = s
                    if acc.isWrite { hasWrites = true }
                    if let prev = verifyByAtom[acc.atom] {
                        if (!prev.isWrite && acc.isWrite) || (prev.isWrite == acc.isWrite && !prev.inEntry && acc.inEntryBlock) {
                            verifyByAtom[acc.atom] = (acc.icIdx, s, acc.isWrite, acc.inEntryBlock)
                        }
                    } else {
                        verifyByAtom[acc.atom] = (acc.icIdx, s, acc.isWrite, acc.inEntryBlock)
                    }
                }
                let verifyEntries = distinctAtoms.compactMap { a -> (atom: UInt32, icIdx: UInt32, slot: Int, isWrite: Bool)? in
                    guard let v = verifyByAtom[a] else { return nil }
                    return (a, v.icIdx, v.slot, v.isWrite)
                }
                guard verifyEntries.count >= 2 && verifyEntries.count <= 12 else { continue }
                let gid = spans.count
                spans.append(PlannedShapeViewSpan(
                    groupId: gid,
                    objReg: reg,
                    startPc: first.pc,
                    hasWrites: hasWrites,
                    isEntrySpan: true,
                    verifyEntries: verifyEntries,
                    slotAtPc: slotAtPc
                ))
                for pc in slotAtPc.keys { claimedPcs.insert(pc) }
            }
        }

        // 2. Per-basic-block spans for all remaining (non-entry-claimed) object accesses,
        //    including inside loops after calls (e.g. `Scheduler.schedule` loop body).
        var activeByReg: [Int: [RawAccess]] = [:]

        func finalizeReg(_ reg: Int) {
            guard let accesses = activeByReg.removeValue(forKey: reg), accesses.count >= 3 else { return }
            guard let first = accesses.first, !first.isWrite else { return }
            guard spans.count < maxGroups else { return }
            var distinctAtoms: [UInt32] = []
            var seen = Set<UInt32>()
            for acc in accesses where seen.insert(acc.atom).inserted {
                distinctAtoms.append(acc.atom)
            }
            guard distinctAtoms.count >= 2 else { return }
            guard let slotMap = layouts.resolveSlots(for: distinctAtoms) else { return }

            var verifyByAtom: [UInt32: (icIdx: UInt32, slot: Int, isWrite: Bool)] = [:]
            var slotAtPc: [Int: Int] = [:]
            var hasWrites = false
            for acc in accesses {
                guard let s = slotMap[acc.atom] else { return }
                slotAtPc[acc.pc] = s
                if acc.isWrite { hasWrites = true }
                if let prev = verifyByAtom[acc.atom] {
                    if !prev.isWrite && acc.isWrite {
                        verifyByAtom[acc.atom] = (acc.icIdx, s, true)
                    }
                } else {
                    verifyByAtom[acc.atom] = (acc.icIdx, s, acc.isWrite)
                }
            }
            let verifyEntries = distinctAtoms.compactMap { a -> (atom: UInt32, icIdx: UInt32, slot: Int, isWrite: Bool)? in
                guard let v = verifyByAtom[a] else { return nil }
                return (a, v.icIdx, v.slot, v.isWrite)
            }
            guard verifyEntries.count >= 2 && verifyEntries.count <= 12 else { return }

            let gid = spans.count
            spans.append(PlannedShapeViewSpan(
                groupId: gid,
                objReg: reg,
                startPc: accesses[0].pc,
                hasWrites: hasWrites,
                isEntrySpan: false,
                verifyEntries: verifyEntries,
                slotAtPc: slotAtPc
            ))
        }

        func finalizeAll() {
            for r in activeByReg.keys.sorted() {
                finalizeReg(r)
            }
            activeByReg.removeAll(keepingCapacity: true)
        }

        for (i, ins) in insts.enumerated() {
            let ipc = ins.pc
            if labelPcs.contains(ipc) || blockedPcs.contains(ipc) {
                finalizeAll()
            }
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                let atomName: String? = Int(ins.extAtom) < module.atoms.count ? module.atoms[Int(ins.extAtom)] : nil
                let isPlain = atomName != "prototype" && !getPropClosureHintAtPc.contains(ipc)
                if isPlain && !claimedPcs.contains(ipc) {
                    activeByReg[ins.b, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: false, inEntryBlock: false))
                }
                finalizeReg(ins.a)
                continue
            }
            if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                for otherReg in Array(activeByReg.keys) where otherReg != ins.a {
                    finalizeReg(otherReg)
                }
                if !claimedPcs.contains(ipc) {
                    activeByReg[ins.a, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: true, inEntryBlock: false))
                }
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_MOVE.rawValue),
                 UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                 UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
                 UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
                if let lv = liveness {
                    lv.defs[i].forEach { finalizeReg($0) }
                } else {
                    finalizeReg(ins.a)
                }
            default:
                finalizeAll()
            }
        }
        finalizeAll()

        var spansByStartPc: [Int: [PlannedShapeViewSpan]] = [:]
        var accessAtPc: [Int: (groupId: Int, slot: Int)] = [:]
        var groupObjReg: [Int] = []
        var entryGroupIds = Set<Int>()
        for sp in spans {
            spansByStartPc[sp.startPc, default: []].append(sp)
            groupObjReg.append(sp.objReg)
            if sp.isEntrySpan { entryGroupIds.insert(sp.groupId) }
            for (pc, slot) in sp.slotAtPc {
                accessAtPc[pc] = (sp.groupId, slot)
            }
        }
        return (spansByStartPc, accessAtPc, groupObjReg, entryGroupIds, spans.count)
    }

    /// Detect read-only planned shape views inside a `FastLeaf` (`InlineLeafSpec`).
    /// Steps cleanly past cold `mustBail` guard blocks (such as `if (!w || !v) throw ...` in
    /// `Vector.subtract` / `Color.add`), collapsing `v.x, v.y, v.z` to ONE shape check + raw loads.
    static func detectLeafViews(
        insts: [DecodedInst],
        layouts: PlannedModuleLayouts,
        jumpTargets: Set<Int>,
        mustBail: [Bool] = []
    ) -> [Int: PlannedShapeViewSpan] {
        guard !layouts.layouts.isEmpty && !insts.isEmpty else { return [:] }
        var accessesByReg: [Int: [(pc: Int, atom: UInt32, icIdx: UInt32)]] = [:]
        var poisoned = Set<Int>()
        // Determine whether any `GET_PROP` has been collected yet; leading guard branches whose
        // side path is `mustBail` (jumping over the throw block to the main body) do not block views.
        var sawFirstRealGet = false
        for (idx, ins) in insts.enumerated() {
            if idx < mustBail.count && mustBail[idx] { continue }
            if jumpTargets.contains(ins.pc) {
                if sawFirstRealGet { break }
            }
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                if !poisoned.contains(ins.b) {
                    accessesByReg[ins.b, default: []].append((ins.pc, ins.extAtom, ins.extIC))
                    sawFirstRealGet = true
                }
                poisoned.insert(ins.a)
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if ins.b <= 1 && !sawFirstRealGet && accessesByReg[ins.a] == nil {
                    poisoned.remove(ins.a)
                } else {
                    poisoned.insert(ins.a)
                }
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue):
                break
            default:
                poisoned.insert(ins.a)
            }
            if ins.op == UInt32(CH_OP_SET_PROP.rawValue) ||
               ins.op == UInt32(CH_OP_SET_ELEM.rawValue) ||
               ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) ||
               ins.op == UInt32(CH_OP_CONSTRUCT.rawValue) {
                break
            }
            if sawFirstRealGet && (ins.op == UInt32(CH_OP_JMP.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               ins.op == UInt32(CH_OP_JMP_TRUE.rawValue)) {
                break
            }
        }
        var result: [Int: PlannedShapeViewSpan] = [:]
        var nextGid = 200
        for reg in accessesByReg.keys.sorted() {
            guard nextGid < 255 else { break }
            guard let list = accessesByReg[reg], list.count >= 3 else { continue }
            var distinctAtoms: [UInt32] = []
            var seen = Set<UInt32>()
            for item in list where seen.insert(item.atom).inserted {
                distinctAtoms.append(item.atom)
            }
            guard distinctAtoms.count >= 2, let slotMap = layouts.resolveSlots(for: distinctAtoms) else { continue }
            var verifyByAtom: [UInt32: (icIdx: UInt32, slot: Int, isWrite: Bool)] = [:]
            var slotAtPc: [Int: Int] = [:]
            for item in list {
                guard let s = slotMap[item.atom] else { continue }
                slotAtPc[item.pc] = s
                if verifyByAtom[item.atom] == nil {
                    verifyByAtom[item.atom] = (item.icIdx, s, false)
                }
            }
            let verifyEntries = distinctAtoms.compactMap { a -> (atom: UInt32, icIdx: UInt32, slot: Int, isWrite: Bool)? in
                guard let v = verifyByAtom[a] else { return nil }
                return (a, v.icIdx, v.slot, v.isWrite)
            }
            guard verifyEntries.count >= 2 && verifyEntries.count <= 8 else { continue }
            result[reg] = PlannedShapeViewSpan(
                groupId: nextGid,
                objReg: reg,
                startPc: list[0].pc,
                hasWrites: false,
                isEntrySpan: false,
                verifyEntries: verifyEntries,
                slotAtPc: slotAtPc
            )
            nextGid += 1
        }
        return result
    }
}
