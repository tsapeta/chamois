import CChamoisABI
import ChamoisCore
import Foundation

enum PtrLoopPropKind: Equatable {
    case unknown
    case num
    case node
    case conflict
}

enum PtrLoopValKind: Equatable {
    case top
    case num
    case bool
    case node
    case nullVal
    case bottom

    static func meet(_ a: PtrLoopValKind, _ b: PtrLoopValKind) -> PtrLoopValKind {
        if a == .top { return b }
        if b == .top { return a }
        if a == b { return a }
        if (a == .node && b == .nullVal) || (a == .nullVal && b == .node) { return .node }
        return .bottom
    }
}

struct PtrLoopSpec {
    let loopTopPc: Int
    let body: [DecodedInst]
    /// Distinct local atom IDs used by `GET_PROP` / `SET_PROP` inside the loop.
    let propAtoms: [UInt32]
    /// Parallel to `propAtoms`: `.num` (read-only number property) or `.node` (object-or-null link).
    let propKinds: [PtrLoopPropKind]
    /// Maps local atom ID -> index in `propAtoms`.
    let atomToPropIdx: [UInt32: Int]
    /// True if any `SET_PROP` exists inside the loop body.
    let hasWrites: Bool
    /// Type-state immediately BEFORE each instruction index in `body`.
    let stateBefore: [[Int: PtrLoopValKind]]
    /// Registers live-in at `loopTop` that must be validated/unboxed in the preheader.
    let liveInInit: [(reg: Int, kind: PtrLoopValKind)]
    /// Registers that ever hold a numeric / boolean / node value inside the loop.
    let allNumRegs: [Int]
    let allBoolRegs: [Int]
    let allNodeRegs: [Int]
    /// All registers written anywhere inside the loop.
    let writtenRegs: Set<Int>
    /// Internal jump target PCs within `body`.
    let internalLabelPcs: Set<Int>
    /// Live-in registers at each body index (for exact mid-loop bailouts).
    let liveInAtBodyIdx: [AOTEmitter.RegSet]
    /// Live-in registers at each exit PC outside the loop.
    let liveInAtExitPc: [Int: AOTEmitter.RegSet]
    /// Fallthrough exit PC if the last instruction in `body` is not an unconditional jump.
    let fallthroughExitPc: Int?
}

/// General-purpose polymorphic pointer-chasing / object-graph loop versioning pass for `ChamoisAOT`.
///
/// Matches single-entry natural loops (such as splay-tree rotations, BST traversals, and linked-list
/// walks) that operate purely on unboxed numbers and nullable `CH_CELL_OBJECT` node links sharing a
/// single prototype, with zero calls and zero heap allocations inside the loop.
///
/// Emits a runtime-guarded fast loop before the general loop:
///   - Preheader verifies `!vm->hasFuelLimit`, `vm->debugFlags == 0`, `vm->gcStress == 0`,
///     unboxes numeric live-ins to C `double`, validates nullable node live-ins share `_nodeProto`,
///     and hoists `vm->picEpoch`, `vm->barrierLimit`, `vm->megaGetCache`, and `vm->megaSetCache`.
///   - Loop body represents node references as raw 32-bit cage offsets (`0u` = JS `null`), reads
///     numeric and node fields directly from inline or prototype-default slots (supporting 5+ shape
///     variants such as lazy `.left`/`.right` transitions via `megaGetCache`/`megaSetCache`), and
///     writes node links directly with `CH_PIC_OWN_INLINE` / `CH_PIC_ADD_INLINE_PROTO` plus inline
///     `ch_sv_is_barrier_ptr` write barriers.
///   - Any preheader miss falls through to the general loop with zero side effects; any mid-loop
///     miss boxes all modified live registers and jumps to the exact bytecode PC.
enum PtrLoopOpt {
    private static func isJumpOp(_ op: UInt32) -> Bool {
        op == UInt32(CH_OP_JMP.rawValue) ||
        op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
        op == UInt32(CH_OP_JMP_TRUE.rawValue)
    }

    static func detectLoops(
        insts: [DecodedInst],
        consts: [Double],
        nregs: Int,
        existingLoopPcs: Set<Int>,
        catchPcs: Set<Int>,
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int],
        labelPcs: inout Set<Int>
    ) -> [Int: PtrLoopSpec] {
        guard !insts.isEmpty && nregs <= 40 else { return [:] }
        var result: [Int: PtrLoopSpec] = [:]

        // Collect all backward jumps and group by header target (`loopTopPc`).
        var maxBackIdxForTop: [Int: Int] = [:]
        for (idx, ins) in insts.enumerated() {
            if isJumpOp(ins.op), ins.sbx < 0 {
                let targetPc = ins.pc + ins.len + ins.sbx
                if let prev = maxBackIdxForTop[targetPc] {
                    if idx > prev { maxBackIdxForTop[targetPc] = idx }
                } else {
                    maxBackIdxForTop[targetPc] = idx
                }
            }
        }

        for loopTopPc in maxBackIdxForTop.keys.sorted() {
            guard !existingLoopPcs.contains(loopTopPc) else { continue }
            guard let topIdx = pcToInstIdx[loopTopPc],
                  let endIdx = maxBackIdxForTop[loopTopPc],
                  endIdx > topIdx else { continue }
            let bodyCount = endIdx - topIdx + 1
            guard bodyCount >= 3 && bodyCount <= 120 else { continue }
            let afterPc = insts[endIdx].pc + insts[endIdx].len

            // Reject if any catch handler or external jump targets inside `(loopTopPc ..< afterPc)`.
            if catchPcs.contains(where: { $0 >= loopTopPc && $0 < afterPc }) { continue }
            var externalEntry = false
            for (k, other) in insts.enumerated() where k < topIdx || k > endIdx {
                if isJumpOp(other.op) || other.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                    let t = other.pc + other.len + other.sbx
                    if t > loopTopPc && t < afterPc { externalEntry = true; break }
                }
                for t in other.switchTargets where t > loopTopPc && t < afterPc {
                    externalEntry = true; break
                }
                if externalEntry { break }
            }
            if externalEntry { continue }

            let body = Array(insts[topIdx...endIdx])
            if let spec = matchLoop(
                loopTopPc: loopTopPc,
                topIdx: topIdx,
                afterPc: afterPc,
                body: body,
                consts: consts,
                liveness: liveness,
                pcToInstIdx: pcToInstIdx
            ) {
                for exitPc in spec.liveInAtExitPc.keys {
                    labelPcs.insert(exitPc)
                }
                for (bi, ins) in body.enumerated() {
                    if ins.op == UInt32(CH_OP_GET_PROP.rawValue) || ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                        _ = bi
                        labelPcs.insert(ins.pc)
                    }
                }
                result[loopTopPc] = spec
            }
        }

        return result
    }

    private static func matchLoop(
        loopTopPc: Int,
        topIdx: Int,
        afterPc: Int,
        body: [DecodedInst],
        consts: [Double],
        liveness: AOTEmitter.LivenessInfo,
        pcToInstIdx: [Int: Int]
    ) -> PtrLoopSpec? {
        var bodyPcToIdx: [Int: Int] = [:]
        for (i, ins) in body.enumerated() { bodyPcToIdx[ins.pc] = i }

        // 1. Structural opcode whitelist and property atom collection.
        var propAtoms: [UInt32] = []
        var atomToPropIdx: [UInt32: Int] = [:]
        var getPropCount = 0
        var setPropCount = 0
        var internalLabelPcs: Set<Int> = []
        var exitPcs: Set<Int> = []

        func internAtom(_ atom: UInt32) -> Int? {
            if let idx = atomToPropIdx[atom] { return idx }
            guard propAtoms.count < 6 else { return nil }
            let idx = propAtoms.count
            propAtoms.append(atom)
            atomToPropIdx[atom] = idx
            return idx
        }

        for ins in body {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_MOVE.rawValue),
                 UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                 UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                break
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                // Only null (1), false (2), true (3) are supported.
                guard ins.b == 1 || ins.b == 2 || ins.b == 3 else { return nil }
            case UInt32(CH_OP_GET_PROP.rawValue):
                guard internAtom(ins.extAtom) != nil else { return nil }
                getPropCount += 1
            case UInt32(CH_OP_SET_PROP.rawValue):
                guard internAtom(ins.extAtom) != nil else { return nil }
                setPropCount += 1
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let t = ins.pc + ins.len + ins.sbx
                if t >= loopTopPc && t < afterPc {
                    guard bodyPcToIdx[t] != nil else { return nil }
                    if t != loopTopPc { internalLabelPcs.insert(t) }
                } else {
                    guard pcToInstIdx[t] != nil else { return nil }
                    exitPcs.insert(t)
                }
            default:
                return nil
            }
        }
        guard getPropCount >= 1 && !propAtoms.isEmpty else { return nil }

        let fallthroughExitPc: Int? = (body.last!.op != UInt32(CH_OP_JMP.rawValue)) ? afterPc : nil
        if let ft = fallthroughExitPc {
            guard pcToInstIdx[ft] != nil else { return nil }
            exitPcs.insert(ft)
        }
        guard !exitPcs.isEmpty else { return nil }

        // 2. Classify each property atom (.num vs .node) and infer initial live-in register kinds
        //    from all uses inside the loop.
        var propKinds = Array(repeating: PtrLoopPropKind.unknown, count: propAtoms.count)
        var liveInHints: [Int: PtrLoopValKind] = [:]

        func markProp(_ pIdx: Int, _ kind: PtrLoopPropKind) -> Bool {
            if propKinds[pIdx] == .unknown || propKinds[pIdx] == kind {
                propKinds[pIdx] = kind
                return true
            }
            propKinds[pIdx] = .conflict
            return false
        }

        // First pass: direct constraints on SET_PROP values/bases and GET_PROP bases.
        // Track which register holds the most recent GET_PROP(atom) within a basic block for fast inference.
        var regPropOrigin: [Int: Int] = [:]
        var regIsNull: Set<Int> = []
        var liveInSet: Set<Int> = []
        liveness.liveIn[topIdx].forEach { liveInSet.insert($0) }

        func recordUse(_ reg: Int, as kind: PtrLoopValKind) {
            if let origP = regPropOrigin[reg] {
                if kind == .num { _ = markProp(origP, .num) }
                else if kind == .node { _ = markProp(origP, .node) }
            }
            if liveInSet.contains(reg) {
                if let prev = liveInHints[reg] {
                    liveInHints[reg] = PtrLoopValKind.meet(prev, kind)
                } else {
                    liveInHints[reg] = kind
                }
            }
        }

        // Multi-round constraint propagation to classify property atoms and live-in registers.
        for _ in 0..<4 {
            regPropOrigin.removeAll(keepingCapacity: true)
            regIsNull.removeAll(keepingCapacity: true)
            for ins in body {
                if ins.pc == loopTopPc || internalLabelPcs.contains(ins.pc) {
                    regPropOrigin.removeAll(keepingCapacity: true)
                    regIsNull.removeAll(keepingCapacity: true)
                }
                switch ins.op {
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    regPropOrigin.removeValue(forKey: ins.a)
                    if ins.b == 1 { regIsNull.insert(ins.a) } else { regIsNull.remove(ins.a) }
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                    regPropOrigin.removeValue(forKey: ins.a)
                    regIsNull.remove(ins.a)
                case UInt32(CH_OP_MOVE.rawValue):
                    if let o = regPropOrigin[ins.b] { regPropOrigin[ins.a] = o } else { regPropOrigin.removeValue(forKey: ins.a) }
                    if regIsNull.contains(ins.b) { regIsNull.insert(ins.a) } else { regIsNull.remove(ins.a) }
                    // Propagate live-in hint through MOVE if target is later constrained.
                    if let h = liveInHints[ins.a], liveInSet.contains(ins.b) {
                        liveInHints[ins.b] = PtrLoopValKind.meet(liveInHints[ins.b] ?? .top, h)
                    }
                case UInt32(CH_OP_GET_PROP.rawValue):
                    recordUse(ins.b, as: .node)
                    regPropOrigin[ins.a] = atomToPropIdx[ins.extAtom]!
                    regIsNull.remove(ins.a)
                case UInt32(CH_OP_SET_PROP.rawValue):
                    let pIdx = atomToPropIdx[ins.extAtom]!
                    recordUse(ins.a, as: .node)
                    if !markProp(pIdx, .node) { return nil }
                    if !regIsNull.contains(ins.b) {
                        recordUse(ins.b, as: .node)
                    }
                case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                    recordUse(ins.b, as: .num)
                    recordUse(ins.c, as: .num)
                    regPropOrigin.removeValue(forKey: ins.a)
                    regIsNull.remove(ins.a)
                case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                    if regIsNull.contains(ins.b) && !regIsNull.contains(ins.c) {
                        recordUse(ins.c, as: .node)
                    } else if regIsNull.contains(ins.c) && !regIsNull.contains(ins.b) {
                        recordUse(ins.b, as: .node)
                    }
                    regPropOrigin.removeValue(forKey: ins.a)
                    regIsNull.remove(ins.a)
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    if let o = regPropOrigin[ins.a] {
                        if !markProp(o, .node) { return nil }
                    }
                default:
                    break
                }
            }
        }

        // Every property atom must be classified as .num or .node, with at least one .node link.
        guard propKinds.allSatisfy({ $0 == .num || $0 == .node }),
              propKinds.contains(.node) else { return nil }

        // Check that any live-in register actually read inside the loop has a concrete .num or .node kind.
        var usedRegsInLoop: Set<Int> = []
        for ins in body {
            switch ins.op {
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_GET_PROP.rawValue):
                usedRegsInLoop.insert(ins.b)
            case UInt32(CH_OP_SET_PROP.rawValue):
                usedRegsInLoop.insert(ins.a); usedRegsInLoop.insert(ins.b)
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                usedRegsInLoop.insert(ins.b); usedRegsInLoop.insert(ins.c)
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                usedRegsInLoop.insert(ins.a)
            default:
                break
            }
        }

        var writtenRegs: Set<Int> = []
        for ins in body {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                break
            default:
                writtenRegs.insert(ins.a)
            }
        }

        var entryState: [Int: PtrLoopValKind] = [:]
        var liveInInit: [(reg: Int, kind: PtrLoopValKind)] = []
        for r in liveInSet.sorted() where usedRegsInLoop.contains(r) {
            guard let k = liveInHints[r], (k == .num || k == .node) else { return nil }
            entryState[r] = k
            liveInInit.append((r, k))
        }
        // Require at least one live-in node register (to anchor `_nodeProto`).
        guard liveInInit.contains(where: { $0.kind == .node }) else { return nil }

        // 3. Forward fixed-point type inference over the loop CFG.
        var stateBefore = Array(repeating: [Int: PtrLoopValKind](), count: body.count)
        stateBefore[0] = entryState
        var reachable = Array(repeating: false, count: body.count)
        reachable[0] = true

        func mergeInto(_ idx: Int, _ st: [Int: PtrLoopValKind]) -> Bool {
            var changed = false
            let liveSet = liveness.liveIn[topIdx + idx]
            if !reachable[idx] {
                reachable[idx] = true
                var filtered: [Int: PtrLoopValKind] = [:]
                for (r, k) in st where liveSet.contains(r) {
                    filtered[r] = k
                }
                stateBefore[idx] = filtered
                return true
            }
            for (r, k) in st where liveSet.contains(r) {
                let prev = stateBefore[idx][r] ?? .top
                let m = PtrLoopValKind.meet(prev, k)
                if m != prev {
                    stateBefore[idx][r] = m
                    changed = true
                }
            }
            return changed
        }

        var changed = true
        var iters = 0
        while changed && iters < 32 {
            changed = false
            iters += 1
            for (bi, ins) in body.enumerated() {
                guard reachable[bi] else { continue }
                var st = stateBefore[bi]
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue):
                    break
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    st[ins.a] = (ins.b == 1) ? .nullVal : .bool
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                    st[ins.a] = .num
                case UInt32(CH_OP_MOVE.rawValue):
                    let bk = st[ins.b] ?? .bottom
                    guard bk != .top && bk != .bottom else { return nil }
                    st[ins.a] = bk
                case UInt32(CH_OP_GET_PROP.rawValue):
                    guard st[ins.b] == .node else { return nil }
                    let pIdx = atomToPropIdx[ins.extAtom]!
                    st[ins.a] = (propKinds[pIdx] == .num) ? .num : .node
                case UInt32(CH_OP_SET_PROP.rawValue):
                    guard st[ins.a] == .node else { return nil }
                    let pIdx = atomToPropIdx[ins.extAtom]!
                    guard propKinds[pIdx] == .node else { return nil }
                    let vk = st[ins.b]
                    guard vk == .node || vk == .nullVal else { return nil }
                case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                    guard st[ins.b] == .num && st[ins.c] == .num else { return nil }
                    st[ins.a] = .bool
                case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                    let kb = st[ins.b], kc = st[ins.c]
                    let ok = (kb == .num && kc == .num) ||
                             ((kb == .node || kb == .nullVal) && (kc == .node || kc == .nullVal))
                    guard ok else { return nil }
                    st[ins.a] = .bool
                case UInt32(CH_OP_JMP.rawValue):
                    let t = ins.pc + ins.len + ins.sbx
                    if let ti = bodyPcToIdx[t] {
                        if mergeInto(ti, st) { changed = true }
                    }
                    continue
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    let ka = st[ins.a]
                    guard ka == .bool || ka == .node || ka == .nullVal else { return nil }
                    let t = ins.pc + ins.len + ins.sbx
                    if let ti = bodyPcToIdx[t] {
                        if mergeInto(ti, st) { changed = true }
                    }
                    if bi + 1 < body.count {
                        if mergeInto(bi + 1, st) { changed = true }
                    }
                    continue
                default:
                    return nil
                }
                if bi + 1 < body.count {
                    if mergeInto(bi + 1, st) { changed = true }
                }
            }
        }
        guard !changed else { return nil }
        guard reachable.allSatisfy({ $0 }) else { return nil }

        // Ensure no register ever reached .bottom on a reachable instruction and collect typed reg sets.
        var numRegs: Set<Int> = []
        var boolRegs: Set<Int> = []
        var nodeRegs: Set<Int> = []
        for (bi, ins) in body.enumerated() {
            for (r, k) in stateBefore[bi] {
                switch k {
                case .num: numRegs.insert(r)
                case .bool: boolRegs.insert(r)
                case .node: nodeRegs.insert(r)
                case .nullVal, .top: break
                case .bottom: return nil
                }
            }
            // Also include written destination register kind so all written registers are declared.
            switch ins.op {
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                numRegs.insert(ins.a)
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                if ins.b == 2 || ins.b == 3 { boolRegs.insert(ins.a) }
                else if ins.b == 1 { nodeRegs.insert(ins.a) }
            case UInt32(CH_OP_GET_PROP.rawValue):
                let pIdx = atomToPropIdx[ins.extAtom]!
                if propKinds[pIdx] == .num { numRegs.insert(ins.a) } else { nodeRegs.insert(ins.a) }
            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                 UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                 UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                 UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                boolRegs.insert(ins.a)
            case UInt32(CH_OP_MOVE.rawValue):
                if let bk = stateBefore[bi][ins.b] {
                    if bk == .num { numRegs.insert(ins.a) }
                    else if bk == .bool { boolRegs.insert(ins.a) }
                    else if bk == .node || bk == .nullVal { nodeRegs.insert(ins.a) }
                }
            default:
                break
            }
        }
        // Require a clean loop that does not reuse one register as both num and node/bool.
        // Wait: JS bytecode DOES reuse scratch registers (e.g. r7 holds bool from `key < current.key`
        // AND node from `current.left` in `splay_`!). Because we keep separate C variables `_d_r`,
        // `_b_r`, `_o_r` per kind and index by `stateBefore[bi][r]`, register reuse across kinds
        // is 100% sound (exact same design as `ObjLoopOpt`)!

        // 4. Collect live-in sets at each body instruction and each exit PC.
        var liveInAtBodyIdx: [AOTEmitter.RegSet] = []
        liveInAtBodyIdx.reserveCapacity(body.count)
        for bi in 0..<body.count {
            liveInAtBodyIdx.append(liveness.liveIn[topIdx + bi])
        }
        var liveInAtExitPc: [Int: AOTEmitter.RegSet] = [:]
        for exitPc in exitPcs {
            guard let eIdx = pcToInstIdx[exitPc] else { return nil }
            liveInAtExitPc[exitPc] = liveness.liveIn[eIdx]
        }

        // Verify that every live-out written register at any exit or bailout has a known concrete type.
        for (bi, ins) in body.enumerated() {
            if isJumpOp(ins.op) {
                let t = ins.pc + ins.len + ins.sbx
                if let lvExit = liveInAtExitPc[t] {
                    var ok = true
                    lvExit.forEach { r in
                        if writtenRegs.contains(r) {
                            let k = stateBefore[bi][r]
                            if k != .num && k != .bool && k != .node && k != .nullVal { ok = false }
                        }
                    }
                    if !ok { return nil }
                }
            }
            if ins.op == UInt32(CH_OP_GET_PROP.rawValue) || ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                var ok = true
                liveInAtBodyIdx[bi].forEach { r in
                    if writtenRegs.contains(r) {
                        let k = stateBefore[bi][r]
                        if k != .num && k != .bool && k != .node && k != .nullVal { ok = false }
                    }
                }
                if !ok { return nil }
            }
        }
        if let ft = fallthroughExitPc, let lvExit = liveInAtExitPc[ft] {
            var ok = true
            let lastSt = stateBefore[body.count - 1]
            lvExit.forEach { r in
                if writtenRegs.contains(r) {
                    let k = lastSt[r]
                    if k != .num && k != .bool && k != .node && k != .nullVal { ok = false }
                }
            }
            if !ok { return nil }
        }

        return PtrLoopSpec(
            loopTopPc: loopTopPc,
            body: body,
            propAtoms: propAtoms,
            propKinds: propKinds,
            atomToPropIdx: atomToPropIdx,
            hasWrites: setPropCount > 0,
            stateBefore: stateBefore,
            liveInInit: liveInInit,
            allNumRegs: numRegs.sorted(),
            allBoolRegs: boolRegs.sorted(),
            allNodeRegs: nodeRegs.sorted(),
            writtenRegs: writtenRegs,
            internalLabelPcs: internalLabelPcs,
            liveInAtBodyIdx: liveInAtBodyIdx,
            liveInAtExitPc: liveInAtExitPc,
            fallthroughExitPc: fallthroughExitPc
        )
    }

    private static func emitSyncRegs(
        spec: PtrLoopSpec,
        liveSet: AOTEmitter.RegSet,
        state: [Int: PtrLoopValKind],
        indent: String,
        out: inout String
    ) {
        liveSet.forEach { r in
            guard spec.writtenRegs.contains(r), let k = state[r] else { return }
            switch k {
            case .num:
                out += "\(indent)r\(r) = ch_f64_to_u64(_d_\(r));\n"
            case .bool:
                out += "\(indent)r\(r) = _b_\(r) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
            case .node:
                out += "\(indent)r\(r) = (_o_\(r) != 0u) ? (CH_PTAG_OBJECT | (uint64_t)_o_\(r)) : CH_ETAG_NULL;\n"
            case .nullVal:
                out += "\(indent)r\(r) = CH_ETAG_NULL;\n"
            case .top, .bottom:
                break
            }
        }
    }

    static func emitFastLoop(
        _ spec: PtrLoopSpec,
        consts: [Double],
        into out: inout String
    ) {
        let id = spec.loopTopPc
        let genLabel = "L_pl_gen_\(id)"
        out += "    /* Polymorphic pointer-chasing / object-graph fast loop @pc \(id) */\n"
        out += "    if (__builtin_expect(!vm->hasFuelLimit && vm->debugFlags == 0 && vm->gcStress == 0 && vm->megaGetCache != NULL && vm->megaSetCache != NULL && fm->atomMap != NULL, 1)) {\n"
        out += "        const uint32_t _ep = vm->picEpoch;\n"
        out += "        const uint32_t _barLim = vm->barrierLimit;\n"
        out += "        const uint32_t _ownKE = (_ep << 8) | CH_PIC_OWN_INLINE;\n"
        out += "        const uint32_t _protoKE = (_ep << 8) | CH_PIC_PROTO_INLINE;\n"
        if spec.hasWrites {
            out += "        const uint32_t _addProtoKE = (_ep << 8) | CH_PIC_ADD_INLINE_PROTO;\n"
            out += "        const ChMegaSetEntry * __restrict _msc = vm->megaSetCache;\n"
            out += "        const uint32_t _globalObj = vm->globalObj;\n"
            out += "        const uint32_t _arrayProto = vm->arrayProto;\n"
            out += "        (void)_addProtoKE; (void)_msc; (void)_globalObj; (void)_arrayProto; (void)_barLim;\n"
        } else {
            out += "        (void)_barLim;\n"
        }
        out += "        const ChMegaGetEntry * __restrict _mgc = vm->megaGetCache;\n"

        // 1. Resolve global atom IDs for all property names in the loop, plus per-property
        // 2-entry CPU-register MRU caches for `OWN_INLINE` GET/SET (shape 0 is always empty `{}`
        // and can never match an own property, so 0u is an airtight uninitialized sentinel) and
        // 1-entry `PROTO_INLINE` GET cache (0xffffffffu sentinel, never a valid shared shape).
        // Because `PtrLoopOpt` never allocates, triggers GC, mutates shapes, or modifies `_nodeProto`,
        // every cached `(shape -> slot)` mapping stays valid for the entire loop execution.
        var writtenPropIdxs: Set<Int> = []
        for ins in spec.body where ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
            if let pi = spec.atomToPropIdx[ins.extAtom] { writtenPropIdxs.insert(pi) }
        }
        for (pIdx, localAtom) in spec.propAtoms.enumerated() {
            out += "        if (__builtin_expect(\(localAtom)u >= fm->atomMapCount, 0)) goto \(genLabel);\n"
            out += "        const uint32_t _ga_\(pIdx) = fm->atomMap[\(localAtom)];\n"
            out += "        if (__builtin_expect(_ga_\(pIdx) == 0u, 0)) goto \(genLabel);\n"
            out += "        uint32_t _gSh0_\(pIdx) = 0u, _gSl0_\(pIdx) = 0u, _gSh1_\(pIdx) = 0u, _gSl1_\(pIdx) = 0u;\n"
            out += "        uint32_t _pSh_\(pIdx) = 0xffffffffu, _pSl_\(pIdx) = 0u;\n"
            out += "        (void)_gSh0_\(pIdx); (void)_gSl0_\(pIdx); (void)_gSh1_\(pIdx); (void)_gSl1_\(pIdx); (void)_pSh_\(pIdx); (void)_pSl_\(pIdx);\n"
            if writtenPropIdxs.contains(pIdx) {
                out += "        uint32_t _sSh0_\(pIdx) = 0u, _sSl0_\(pIdx) = 0u, _sSh1_\(pIdx) = 0u, _sSl1_\(pIdx) = 0u;\n"
                out += "        (void)_sSh0_\(pIdx); (void)_sSl0_\(pIdx); (void)_sSh1_\(pIdx); (void)_sSl1_\(pIdx);\n"
            }
        }

        // 2. Declare typed C locals, validate live-in registers, and capture shared `_nodeProto`.
        var liveInMap: [Int: PtrLoopValKind] = [:]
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
            out += "        int _b_\(r) = 0;\n"
        }
        out += "        uint32_t _nodeProto = 0u;\n"
        out += "        uint32_t _nodeProtoSh = 0u;\n"
        for r in spec.allNodeRegs {
            if liveInMap[r] == .node {
                out += "        uint32_t _o_\(r) = 0u;\n"
                out += "        if (r\(r) != CH_ETAG_NULL) {\n"
                out += "            if (__builtin_expect(!ch_is_object(r\(r)), 0)) goto \(genLabel);\n"
                out += "            uint32_t _off = ch_as_ptr(r\(r));\n"
                out += "            if (__builtin_expect(_off == 0u, 0)) goto \(genLabel);\n"
                out += "            ChObjectCell _oc; memcpy(&_oc, cage + _off, sizeof(_oc));\n"
                out += "            if (__builtin_expect(_oc.header.kind != CH_CELL_OBJECT || (_oc.header.flags & CH_FLAG_ARGUMENTS) != 0u || _oc.proto == 0u, 0)) goto \(genLabel);\n"
                out += "            if (_nodeProto == 0u) {\n"
                out += "                _nodeProto = _oc.proto;\n"
                out += "                ChCellHeader _nph; memcpy(&_nph, cage + _nodeProto, sizeof(_nph));\n"
                out += "                if (__builtin_expect(_nph.kind != CH_CELL_OBJECT, 0)) goto \(genLabel);\n"
                out += "                _nodeProtoSh = _nph.extra;\n"
                out += "            } else if (__builtin_expect(_oc.proto != _nodeProto, 0)) { goto \(genLabel); }\n"
                out += "            _o_\(r) = _off;\n"
                out += "        }\n"
            } else {
                out += "        uint32_t _o_\(r) = 0u;\n"
            }
        }
        out += "        if (__builtin_expect(_nodeProto == 0u, 0)) goto \(genLabel);\n"

        // 3. Emit the fast loop body (with alias-safe intra-loop property CSE).
        struct AvailPropKey: Hashable {
            let baseReg: Int
            let propIdx: Int
        }
        var availBefore = Array(repeating: [AvailPropKey: Int](), count: spec.body.count)
        var availReached = Array(repeating: false, count: spec.body.count)
        availReached[0] = true
        var bodyPcToIdx: [Int: Int] = [:]
        for (bi, ins) in spec.body.enumerated() { bodyPcToIdx[ins.pc] = bi }

        func mergeAvail(_ idx: Int, _ av: [AvailPropKey: Int]) -> Bool {
            if !availReached[idx] {
                availReached[idx] = true
                availBefore[idx] = av
                return true
            }
            var changed = false
            var kept: [AvailPropKey: Int] = [:]
            for (k, v) in availBefore[idx] {
                if av[k] == v { kept[k] = v } else { changed = true }
            }
            if changed { availBefore[idx] = kept }
            return changed
        }

        var avChanged = true
        var avIter = 0
        while avChanged && avIter < 16 {
            avChanged = false
            avIter += 1
            for (bi, ins) in spec.body.enumerated() {
                guard availReached[bi] else { continue }
                var av = availBefore[bi]
                let st = spec.stateBefore[bi]
                func killWritten(_ r: Int, kind: PtrLoopValKind) {
                    av = av.filter { (k, v) in
                        if kind == .node && k.baseReg == r { return false }
                        let pk: PtrLoopValKind = (spec.propKinds[k.propIdx] == .num) ? .num : .node
                        if pk == kind && v == r { return false }
                        return true
                    }
                }
                switch ins.op {
                case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue):
                    killWritten(ins.a, kind: .num)
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    if ins.b == 1 { killWritten(ins.a, kind: .node) }
                case UInt32(CH_OP_MOVE.rawValue):
                    if ins.a != ins.b, let bk = st[ins.b] {
                        let k: PtrLoopValKind = (bk == .num) ? .num : ((bk == .node || bk == .nullVal) ? .node : .bool)
                        if k == .num || k == .node { killWritten(ins.a, kind: k) }
                    }
                case UInt32(CH_OP_GET_PROP.rawValue):
                    let pIdx = spec.atomToPropIdx[ins.extAtom]!
                    let pk: PtrLoopValKind = (spec.propKinds[pIdx] == .num) ? .num : .node
                    let key = AvailPropKey(baseReg: ins.b, propIdx: pIdx)
                    if av[key] == nil {
                        killWritten(ins.a, kind: pk)
                        if !(pk == .node && ins.a == ins.b) {
                            av[key] = ins.a
                        }
                    } else {
                        let existing = av[key]!
                        if existing != ins.a {
                            killWritten(ins.a, kind: pk)
                            // If `ins.a != ins.b`, keep existing mapping (still valid if not clobbered).
                        }
                    }
                case UInt32(CH_OP_SET_PROP.rawValue):
                    let pIdx = spec.atomToPropIdx[ins.extAtom]!
                    // Conservatively invalidate any cached load of `pIdx` (any node may alias `ins.a`).
                    av = av.filter { (k, _) in k.propIdx != pIdx }
                case UInt32(CH_OP_JMP.rawValue):
                    let t = ins.pc + ins.len + ins.sbx
                    if let ti = bodyPcToIdx[t] {
                        if mergeAvail(ti, av) { avChanged = true }
                    }
                    continue
                case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                    let t = ins.pc + ins.len + ins.sbx
                    if let ti = bodyPcToIdx[t] {
                        if mergeAvail(ti, av) { avChanged = true }
                    }
                    if bi + 1 < spec.body.count {
                        if mergeAvail(bi + 1, av) { avChanged = true }
                    }
                    continue
                default:
                    break
                }
                if bi + 1 < spec.body.count {
                    if mergeAvail(bi + 1, av) { avChanged = true }
                }
            }
        }

        var bailPcs: [(idx: Int, pc: Int)] = []
        for (bi, ins) in spec.body.enumerated() {
            if ins.pc == spec.loopTopPc || spec.internalLabelPcs.contains(ins.pc) {
                out += "    L_pl_\(id)_\(ins.pc):\n"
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
                if b == 1 {
                    out += "        _o_\(a) = 0u;\n"
                } else if b == 2 {
                    out += "        _b_\(a) = 0;\n"
                } else if b == 3 {
                    out += "        _b_\(a) = 1;\n"
                }
            case UInt32(CH_OP_MOVE.rawValue):
                if a != b, let bk = st[b] {
                    switch bk {
                    case .num: out += "        _d_\(a) = _d_\(b);\n"
                    case .bool: out += "        _b_\(a) = _b_\(b);\n"
                    case .node: out += "        _o_\(a) = _o_\(b);\n"
                    case .nullVal: out += "        _o_\(a) = 0u;\n"
                    case .top, .bottom: break
                    }
                }
            case UInt32(CH_OP_LT.rawValue):
                out += "        _b_\(a) = (_d_\(b) < _d_\(c));\n"
            case UInt32(CH_OP_LE.rawValue):
                out += "        _b_\(a) = (_d_\(b) <= _d_\(c));\n"
            case UInt32(CH_OP_GT.rawValue):
                out += "        _b_\(a) = (_d_\(b) > _d_\(c));\n"
            case UInt32(CH_OP_GE.rawValue):
                out += "        _b_\(a) = (_d_\(b) >= _d_\(c));\n"
            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue):
                if st[b] == .num && st[c] == .num {
                    out += "        _b_\(a) = (_d_\(b) == _d_\(c));\n"
                } else {
                    let lhs = (st[b] == .nullVal) ? "0u" : "_o_\(b)"
                    let rhs = (st[c] == .nullVal) ? "0u" : "_o_\(c)"
                    out += "        _b_\(a) = (\(lhs) == \(rhs));\n"
                }
            case UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                if st[b] == .num && st[c] == .num {
                    out += "        _b_\(a) = (_d_\(b) != _d_\(c));\n"
                } else {
                    let lhs = (st[b] == .nullVal) ? "0u" : "_o_\(b)"
                    let rhs = (st[c] == .nullVal) ? "0u" : "_o_\(c)"
                    out += "        _b_\(a) = (\(lhs) != \(rhs));\n"
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                let pIdx = spec.atomToPropIdx[ins.extAtom]!
                let pKind = spec.propKinds[pIdx]
                if let cachedReg = availBefore[bi][AvailPropKey(baseReg: b, propIdx: pIdx)] {
                    if cachedReg != a {
                        if pKind == .num {
                            out += "        _d_\(a) = _d_\(cachedReg);\n"
                        } else {
                            out += "        _o_\(a) = _o_\(cachedReg);\n"
                        }
                    }
                    break
                }
                let bailLbl = "L_pl_bail_\(id)_\(ins.pc)"
                bailPcs.append((bi, ins.pc))
                out += "        {\n"
                out += "            if (__builtin_expect(_o_\(b) == 0u, 0)) goto \(bailLbl);\n"
                out += "            ChCellHeader _gh; memcpy(&_gh, cage + _o_\(b), sizeof(_gh));\n"
                out += "            uint32_t _gsh = _gh.extra;\n"
                out += "            uint32_t _gsv;\n"
                out += "            if (__builtin_expect(_gsh == _gSh0_\(pIdx), 1)) {\n"
                out += "                memcpy(&_gsv, cage + _o_\(b) + sizeof(ChObjectCell) + (size_t)_gSl0_\(pIdx) * 4u, 4);\n"
                out += "            } else if (__builtin_expect(_gsh == _gSh1_\(pIdx), 1)) {\n"
                out += "                memcpy(&_gsv, cage + _o_\(b) + sizeof(ChObjectCell) + (size_t)_gSl1_\(pIdx) * 4u, 4);\n"
                out += "            } else if (_gsh == _pSh_\(pIdx)) {\n"
                out += "                memcpy(&_gsv, cage + _nodeProto + sizeof(ChObjectCell) + (size_t)_pSl_\(pIdx) * 4u, 4);\n"
                out += "            } else {\n"
                out += "                const ChMegaGetEntry *_me = &_mgc[CH_MEGA_GET_INDEX(_gsh, _ga_\(pIdx))];\n"
                out += "                if (__builtin_expect(_me->shapeId == _gsh && _me->atomId == _ga_\(pIdx) && _me->kindEpoch == _ownKE, 1)) {\n"
                out += "                    uint32_t _sl = _me->slot;\n"
                out += "                    _gSh1_\(pIdx) = _gSh0_\(pIdx); _gSl1_\(pIdx) = _gSl0_\(pIdx);\n"
                out += "                    _gSh0_\(pIdx) = _gsh; _gSl0_\(pIdx) = _sl;\n"
                out += "                    memcpy(&_gsv, cage + _o_\(b) + sizeof(ChObjectCell) + (size_t)_sl * 4u, 4);\n"
                out += "                } else {\n"
                out += "                    const ChMegaGetEntry *_me2 = &_mgc[CH_MEGA_GET_INDEX(_gsh ^ _nodeProto, _ga_\(pIdx))];\n"
                out += "                    if (__builtin_expect(_me2->shapeId == _gsh && _me2->atomId == _ga_\(pIdx) && _me2->kindEpoch == _protoKE && _me2->aux == _nodeProto && _me2->holderShape == _nodeProtoSh, 1)) {\n"
                out += "                        uint32_t _sl = _me2->slot;\n"
                out += "                        _pSh_\(pIdx) = _gsh; _pSl_\(pIdx) = _sl;\n"
                out += "                        memcpy(&_gsv, cage + _nodeProto + sizeof(ChObjectCell) + (size_t)_sl * 4u, 4);\n"
                out += "                    } else if (_me->shapeId == _gsh && _me->atomId == _ga_\(pIdx) && _me->kindEpoch == _protoKE && _me->aux == _nodeProto && _me->holderShape == _nodeProtoSh) {\n"
                out += "                        uint32_t _sl = _me->slot;\n"
                out += "                        _pSh_\(pIdx) = _gsh; _pSl_\(pIdx) = _sl;\n"
                out += "                        memcpy(&_gsv, cage + _nodeProto + sizeof(ChObjectCell) + (size_t)_sl * 4u, 4);\n"
                out += "                    } else { goto \(bailLbl); }\n"
                out += "                }\n"
                out += "            }\n"
                if pKind == .num {
                    out += "            if (__builtin_expect(!ch_sv_to_f64_fast(cage, _gsv, &_d_\(a)), 0)) goto \(bailLbl);\n"
                } else {
                    out += "            if (_gsv == CH_SV_NULL) {\n"
                    out += "                _o_\(a) = 0u;\n"
                    out += "            } else if (__builtin_expect((_gsv & CH_STAG_MASK) == CH_STAG_OBJECT && _gsv != 0u, 1)) {\n"
                    out += "                ChObjectCell _noc; memcpy(&_noc, cage + _gsv, sizeof(_noc));\n"
                    out += "                if (__builtin_expect(_noc.header.kind != CH_CELL_OBJECT || (_noc.header.flags & CH_FLAG_ARGUMENTS) != 0u || _noc.proto != _nodeProto, 0)) goto \(bailLbl);\n"
                    out += "                _o_\(a) = _gsv;\n"
                    out += "            } else { goto \(bailLbl); }\n"
                }
                out += "        }\n"
            case UInt32(CH_OP_SET_PROP.rawValue):
                let pIdx = spec.atomToPropIdx[ins.extAtom]!
                let bailLbl = "L_pl_bail_\(id)_\(ins.pc)"
                bailPcs.append((bi, ins.pc))
                let valExpr = (st[b] == .nullVal) ? "CH_SV_NULL" : "(_o_\(b) == 0u ? CH_SV_NULL : _o_\(b))"
                out += "        {\n"
                out += "            if (__builtin_expect(_o_\(a) == 0u || _o_\(a) == _arrayProto, 0)) goto \(bailLbl);\n"
                out += "            ChCellHeader _wh; memcpy(&_wh, cage + _o_\(a), sizeof(_wh));\n"
                out += "            if (__builtin_expect((_wh.flags & (CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)) != 0u, 0)) goto \(bailLbl);\n"
                out += "            uint32_t _wsh = _wh.extra;\n"
                out += "            uint32_t _wsv = \(valExpr);\n"
                out += "            if (__builtin_expect(_wsh == _sSh0_\(pIdx), 1)) {\n"
                out += "                memcpy(cage + _o_\(a) + sizeof(ChObjectCell) + (size_t)_sSl0_\(pIdx) * 4u, &_wsv, 4);\n"
                out += "            } else if (__builtin_expect(_wsh == _sSh1_\(pIdx), 1)) {\n"
                out += "                memcpy(cage + _o_\(a) + sizeof(ChObjectCell) + (size_t)_sSl1_\(pIdx) * 4u, &_wsv, 4);\n"
                out += "            } else {\n"
                out += "                const ChMegaSetEntry *_ms = &_msc[CH_MEGA_SET_INDEX(_wsh, _ga_\(pIdx))];\n"
                out += "                if (__builtin_expect(_ms->shapeId == _wsh && _ms->atomId == _ga_\(pIdx) && _ms->kindEpoch == _ownKE, 1)) {\n"
                out += "                    uint32_t _sl = _ms->slot;\n"
                out += "                    _sSh1_\(pIdx) = _sSh0_\(pIdx); _sSl1_\(pIdx) = _sSl0_\(pIdx);\n"
                out += "                    _sSh0_\(pIdx) = _wsh; _sSl0_\(pIdx) = _sl;\n"
                out += "                    memcpy(cage + _o_\(a) + sizeof(ChObjectCell) + (size_t)_sl * 4u, &_wsv, 4);\n"
                out += "                } else if (__builtin_expect(_ms->shapeId == _wsh && _ms->atomId == _ga_\(pIdx) && _ms->kindEpoch == _addProtoKE && _ms->aux == _nodeProto && (_wh.flags & CH_FLAG_NON_EXTENSIBLE) == 0u && _o_\(a) != _globalObj && CH_PIC_ADD_PROTO_SLOT(_ms->slot) < _wh.aux, 1)) {\n"
                out += "                    uint32_t _addSlot = CH_PIC_ADD_PROTO_SLOT(_ms->slot);\n"
                out += "                    uint32_t _newSh = CH_PIC_ADD_PROTO_SHAPE(_ms->slot);\n"
                out += "                    memcpy(cage + _o_\(a) + sizeof(ChObjectCell) + (size_t)_addSlot * 4u, &_wsv, 4);\n"
                out += "                    memcpy(cage + _o_\(a) + offsetof(ChCellHeader, extra), &_newSh, 4);\n"
                out += "                } else { goto \(bailLbl); }\n"
                out += "            }\n"
                out += "            if (__builtin_expect((_wh.flags & (CH_FLAG_OLD_GEN | CH_FLAG_REMEMBERED)) == CH_FLAG_OLD_GEN && ch_sv_is_barrier_ptr(_barLim, _wsv), 0)) {\n"
                out += "                ch_record_write_barrier(vm, _o_\(a), _wh.flags, _wsv);\n"
                out += "            }\n"
                out += "        }\n"
            case UInt32(CH_OP_JMP.rawValue):
                let t = ins.pc + ins.len + ins.sbx
                if let lvExit = spec.liveInAtExitPc[t] {
                    emitSyncRegs(spec: spec, liveSet: lvExit, state: st, indent: "        ", out: &out)
                    out += "        goto L_pc_\(t);\n"
                } else {
                    out += "        goto L_pl_\(id)_\(t);\n"
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let isFalse = (ins.op == UInt32(CH_OP_JMP_FALSE.rawValue))
                let cond: String
                switch st[a] {
                case .bool: cond = isFalse ? "!_b_\(a)" : "_b_\(a)"
                case .node: cond = isFalse ? "_o_\(a) == 0u" : "_o_\(a) != 0u"
                case .nullVal: cond = isFalse ? "1" : "0"
                default: cond = isFalse ? "1" : "0"
                }
                let t = ins.pc + ins.len + ins.sbx
                if let lvExit = spec.liveInAtExitPc[t] {
                    out += "        if (\(cond)) {\n"
                    emitSyncRegs(spec: spec, liveSet: lvExit, state: st, indent: "            ", out: &out)
                    out += "            goto L_pc_\(t);\n"
                    out += "        }\n"
                } else {
                    out += "        if (\(cond)) goto L_pl_\(id)_\(t);\n"
                }
            default:
                break
            }
        }

        if let ft = spec.fallthroughExitPc, let lvExit = spec.liveInAtExitPc[ft] {
            // `body.last!` is guaranteed to be a backward jump (`isJumpOp`), which writes no
            // registers, so `stateBefore[body.count - 1]` is exact after the fallthrough edge.
            precondition(isJumpOp(spec.body[spec.body.count - 1].op))
            emitSyncRegs(spec: spec, liveSet: lvExit, state: spec.stateBefore[spec.body.count - 1], indent: "        ", out: &out)
            out += "        goto L_pc_\(ft);\n"
        }

        // 4. Emit exact mid-loop bailout stubs.
        // Note: `L_pc_<loopTopPc>` is BEFORE this fast-loop block, so a bailout at `loopTopPc`
        // must jump to `genLabel` (the start of the general loop), never back to `L_pc_<loopTopPc>`.
        for bp in bailPcs {
            out += "    L_pl_bail_\(id)_\(bp.pc):\n"
            emitSyncRegs(spec: spec, liveSet: spec.liveInAtBodyIdx[bp.idx], state: spec.stateBefore[bp.idx], indent: "        ", out: &out)
            let bailTarget = (bp.pc == spec.loopTopPc) ? genLabel : "L_pc_\(bp.pc)"
            out += "        goto \(bailTarget);\n"
        }

        out += "    }\n"
        out += "\(genLabel): ;\n"
    }
}
