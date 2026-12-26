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

    static func analyzeModule(_ module: BytecodeModule, globalCandidates: [String: [Int]] = [:]) -> PlannedModuleLayouts {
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
            guard !fn.isTopLevel && fn.generatorKind == 0 else { continue }
            var thisRegs = Set<Int>()
            var keys: [UInt32] = []
            var seen = Set<UInt32>()
            var sawSideEffectBeforeFirstSet = false
            var aborted = false
            for ins in insts {
                if labels.contains(ins.pc) {
                    // Stop once control flow merges/branches after collecting the entry prefix,
                    // because later conditional branches may add properties in differing orders.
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
                    // A call before `this.x = ...` (such as `Super.call(this, ...)`) may have
                    // already populated prefix slots on `this`; do not assume slot 0.
                    if keys.isEmpty {
                        sawSideEffectBeforeFirstSet = true
                    } else {
                        // A call after initial `this.x = ...` may add more properties; stop prefix here.
                        aborted = true
                    }
                case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                     UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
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
            }
            if !sawSideEffectBeforeFirstSet && keys.count >= 2 {
                // `new F()` allocates inlineCap >= 8 (CH_CTOR_INLINE_DEFAULT).
                let cap = max(8, keys.count)
                ctorOwnKeys[id] = keys
                addLayout(orderedAtoms: keys, inlineCap: cap)
            }
        }

        // 3. Second pass for simple `Super.call(this, ...); this.c = ...; this.d = ...;` constructors
        //    where `Super` is a unique global candidate with a known entry layout.
        if !ctorOwnKeys.isEmpty && !globalCandidates.isEmpty {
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
                var regGlobal: [Int: String] = [:]
                var keys: [UInt32] = []
                var seen = Set<UInt32>()
                var resolvedSuper = false
                var ok = true
                for ins in insts {
                    if labels.contains(ins.pc) { break }
                    switch ins.op {
                    case UInt32(CH_OP_LOAD_THIS.rawValue):
                        if ins.b <= 1 { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                        regGlobal.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_GET_GLOBAL.rawValue):
                        thisRegs.remove(ins.a)
                        let ai = Int(ins.extAtom)
                        if ai < module.atoms.count { regGlobal[ins.a] = module.atoms[ai] }
                        else { regGlobal.removeValue(forKey: ins.a) }
                    case UInt32(CH_OP_MOVE.rawValue):
                        if thisRegs.contains(ins.b) { thisRegs.insert(ins.a) } else { thisRegs.remove(ins.a) }
                        if let g = regGlobal[ins.b] { regGlobal[ins.a] = g } else { regGlobal.removeValue(forKey: ins.a) }
                    case UInt32(CH_OP_CALL_METHOD.rawValue):
                        thisRegs.remove(ins.a)
                        let ai = Int(ins.extAtom)
                        if !resolvedSuper && keys.isEmpty && ai < module.atoms.count && module.atoms[ai] == "call" &&
                           ins.c >= 1 && thisRegs.contains(ins.b + 1),
                           let gName = regGlobal[ins.b],
                           let cands = globalCandidates[gName], cands.count == 1,
                           let superKeys = ctorOwnKeys[cands[0]] {
                            for sk in superKeys where seen.insert(sk).inserted {
                                keys.append(sk)
                            }
                            resolvedSuper = true
                        } else {
                            ok = false
                        }
                        regGlobal.removeValue(forKey: ins.a)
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
                        regGlobal.removeValue(forKey: ins.a)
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
    /// Deduplicated verification pairs: `(icIdx, expectedSlot, isWrite)` checked once on miss.
    let verifyEntries: [(icIdx: UInt32, slot: Int, isWrite: Bool)]
    /// Maps instruction PC (`GET_PROP` or `SET_PROP`) in this span -> planned inline slot index.
    let slotAtPc: [Int: Int]
}

enum PlannedShapeViewPlanner {
    /// Discover non-overlapping basic-block shape-view spans for `emitFunction`.
    /// Each span covers 2+ accesses across 2+ distinct atoms on one object register whose slots
    /// are unambiguously planned across the module.
    static func detectSpans(
        insts: [DecodedInst],
        module: BytecodeModule,
        layouts: PlannedModuleLayouts,
        labelPcs: Set<Int>,
        blockedPcs: Set<Int>,
        propCacheKeys: Set<UInt64>,
        getPropClosureHintAtPc: Set<Int>,
        liveness: AOTEmitter.LivenessInfo?,
        maxGroups: Int = 12
    ) -> (spansByStartPc: [Int: [PlannedShapeViewSpan]], accessAtPc: [Int: (groupId: Int, slot: Int)], groupCount: Int) {
        guard !layouts.layouts.isEmpty && !insts.isEmpty else {
            return ([:], [:], 0)
        }

        struct RawAccess {
            let pc: Int
            let atom: UInt32
            let icIdx: UInt32
            let isWrite: Bool
        }

        var activeByReg: [Int: [RawAccess]] = [:]
        var spans: [PlannedShapeViewSpan] = []

        func finalizeReg(_ reg: Int) {
            guard let accesses = activeByReg.removeValue(forKey: reg), accesses.count >= 3 else { return }
            // Require at least one GET_PROP before writes (or read-only span) so freshly constructed
            // `shapeId == 0` objects undergoing ADD_INLINE transitions are never wrapped in a shape view.
            guard let first = accesses.first, !first.isWrite else { return }
            guard spans.count < maxGroups else { return }
            var distinctAtoms: [UInt32] = []
            var seen = Set<UInt32>()
            for acc in accesses where seen.insert(acc.atom).inserted {
                distinctAtoms.append(acc.atom)
            }
            guard distinctAtoms.count >= 3 else { return }
            guard let slotMap = layouts.resolveSlots(for: distinctAtoms) else { return }

            // Build deduplicated verification list: if an atom is both read and written in the span,
            // prefer verifying the SET_PROP IC (which proves own, inline, AND writable!).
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
            let verifyEntries = distinctAtoms.compactMap { verifyByAtom[$0] }
            guard verifyEntries.count >= 2 && verifyEntries.count <= 12 else { return }

            let gid = spans.count
            spans.append(PlannedShapeViewSpan(
                groupId: gid,
                objReg: reg,
                startPc: accesses[0].pc,
                hasWrites: hasWrites,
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
                let pKey = (UInt64(ins.b) << 32) | UInt64(ins.extAtom)
                if isPlain && !propCacheKeys.contains(pKey) {
                    activeByReg[ins.b, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: false))
                }
                // Redefining dst invalidates any span tracked on dst (including `r = r.next`).
                finalizeReg(ins.a)
                continue
            }
            if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                // Only `SET_PROP` on an object being tracked stays inside that object's span;
                // flush all OTHER active object spans because they could alias `ins.a` and
                // undergo a shape transition on property addition!
                for otherReg in Array(activeByReg.keys) where otherReg != ins.a {
                    finalizeReg(otherReg)
                }
                let pKey = (UInt64(ins.a) << 32) | UInt64(ins.extAtom)
                if !propCacheKeys.contains(pKey) {
                    activeByReg[ins.a, default: []].append(RawAccess(pc: ipc, atom: ins.extAtom, icIdx: ins.extIC, isWrite: true))
                } else {
                    finalizeReg(ins.a)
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
        for sp in spans {
            spansByStartPc[sp.startPc, default: []].append(sp)
            for (pc, slot) in sp.slotAtPc {
                accessAtPc[pc] = (sp.groupId, slot)
            }
        }
        return (spansByStartPc, accessAtPc, spans.count)
    }

    /// Detect read-only planned shape views inside a `FastLeaf` (`InlineLeafSpec`).
    /// Returns spans keyed by `objReg` for registers read across 2+ distinct planned atoms
    /// before any mutation or redefinition (e.g. `dot(o) = o.x*o.y + o.y*o.z + o.z*o.x`,
    /// `Vector.add(v, w)`, `Color.multiplyScalar(c, s)`).
    static func detectLeafViews(
        insts: [DecodedInst],
        layouts: PlannedModuleLayouts,
        jumpTargets: Set<Int>
    ) -> [Int: PlannedShapeViewSpan] {
        guard !layouts.layouts.isEmpty && !insts.isEmpty else { return [:] }
        // Collect read-only entry-block accesses per register (up to first mutation/jump target/redef).
        var accessesByReg: [Int: [(pc: Int, atom: UInt32, icIdx: UInt32)]] = [:]
        var poisoned = Set<Int>()
        for ins in insts {
            if jumpTargets.contains(ins.pc) { break }
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                if !poisoned.contains(ins.b) {
                    accessesByReg[ins.b, default: []].append((ins.pc, ins.extAtom, ins.extIC))
                }
                poisoned.insert(ins.a)
                continue
            }
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                 UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_CONSTRUCT.rawValue):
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
        }
        var result: [Int: PlannedShapeViewSpan] = [:]
        var nextGid = 200 // keep leaf groupIds disjoint from host function groupIds (0..<12)
        for reg in accessesByReg.keys.sorted() {
            guard nextGid < 255 else { break }
            guard let list = accessesByReg[reg], list.count >= 2 else { continue }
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
            let verifyEntries = distinctAtoms.compactMap { verifyByAtom[$0] }
            guard verifyEntries.count >= 2 && verifyEntries.count <= 8 else { continue }
            result[reg] = PlannedShapeViewSpan(
                groupId: nextGid,
                objReg: reg,
                startPc: list[0].pc,
                hasWrites: false,
                verifyEntries: verifyEntries,
                slotAtPc: slotAtPc
            )
            nextGid += 1
        }
        return result
    }
}
