import CChamoisABI
import ChamoisCore

/// A set of the registers of one function (the register operands have 8 bits).
struct RegisterSet: Equatable {
    private var words = SIMD4<UInt64>(repeating: 0)

    @inline(__always)
    func contains(_ r: UInt8) -> Bool { words[Int(r >> 6)] & (1 << UInt64(r & 63)) != 0 }
    @inline(__always)
    mutating func insert(_ r: UInt8) { words[Int(r >> 6)] |= 1 << UInt64(r & 63) }
    @inline(__always)
    mutating func remove(_ r: UInt8) { words[Int(r >> 6)] &= ~(1 << UInt64(r & 63)) }
    mutating func formUnion(_ o: RegisterSet) { words |= o.words }
    mutating func formIntersection(_ o: RegisterSet) { words &= o.words }
    mutating func subtract(_ o: RegisterSet) { words &= ~o.words }
    func subtracting(_ o: RegisterSet) -> RegisterSet { var s = self; s.subtract(o); return s }

    /// The registers in ascending order.
    var members: [UInt8] {
        var out: [UInt8] = []
        for i in 0..<4 {
            var w = words[i]
            while w != 0 {
                out.append(UInt8(i * 64 + w.trailingZeroBitCount))
                w &= w - 1
            }
        }
        return out
    }
}

/// A place where the code of a step function stops (ResumableFunctions.swift). The compiler emits
/// a `JMP` to the code that continues. That code runs when the step function is called again, with new
/// values in the registers r0 and r1.
struct SuspensionPoint {
    var jumpPc: Int
    /// The register with the value that the step function returns.
    let result: UInt8
    /// Registers to keep for the debugger, also when the code does not read them again. A register
    /// that can hold the TDZ value here is not kept: a read of that value from a cell throws.
    let debugRegs: [UInt8]
}

/// What a step function saves and restores at each suspension point.
///
/// The plan comes from the finished bytecode, so it covers local variables and temporary values
/// (`a + await b`) in the same way.
///
///   - A register is saved only when the code after the suspension point can read it (backward
///     liveness). An instruction in a `try` block that can throw also keeps what the handler reads.
///   - A register that has one constant source (`GET_UPVAL`, `LOAD_INT`, and so on) is not saved.
///     The restored function runs that instruction again.
///   - A register that did not change since the last time it was saved is not saved again.
///   - A saved value that the code cannot read any more is cleared, so it does not keep objects
///     alive.
struct ResumePlan {
    struct Point {
        /// The ENTER_TRY instructions whose handlers are active, the outermost first.
        var handlers: [Int] = []
        /// Registers to restore, with the instruction for constant registers.
        var restore: [(reg: UInt8, constant: UInt32?)] = []
        var save: [UInt8] = []
        var clear: [UInt8] = []
    }
    /// One entry for each suspension point, nil when no code can reach it.
    var points: [Point?]
    /// The registers that need a place to save them.
    var savedRegs: [UInt8]
}

/// Control and data flow of the bytecode of one step function.
struct RegisterFlow {
    private let code: [UInt32]
    private let suspensions: [SuspensionPoint]
    private var suspensionAt: [Int: Int] = [:]
    /// The innermost active ENTER_TRY at each reachable instruction (`noHandler` for none).
    private var handlerAt: [Int32]
    /// The ENTER_TRY that was the innermost one before each ENTER_TRY.
    private var outerHandler: [Int: Int32] = [:]
    /// Reachable basic blocks in ascending order: `start` to `end` (exclusive).
    private var blocks: [(start: Int, end: Int)] = []
    private var blockAt: [Int: Int] = [:]

    private static let unreached: Int32 = -2
    private static let noHandler: Int32 = -1

    /// Returns nil when jumps reach one instruction with different active handlers.
    init?(code: [UInt32], suspensions: [SuspensionPoint]) {
        self.code = code
        self.suspensions = suspensions
        handlerAt = [Int32](repeating: Self.unreached, count: code.count)
        for (i, s) in suspensions.enumerated() { suspensionAt[s.jumpPc] = i }
        guard findBlocks() else { return nil }
    }

    // MARK: - Instructions

    @inline(__always) private static func a(_ w: UInt32) -> UInt8 { UInt8(truncatingIfNeeded: w >> 8) }
    @inline(__always) private static func op(_ w: UInt32) -> UInt32 { w & 0xff }
    @inline(__always) private func relTarget(_ pc: Int) -> Int {
        pc + 1 + Int(Int16(truncatingIfNeeded: Int32(bitPattern: code[pc]) >> 16))
    }

    /// The register that the instruction writes. ENTER_TRY writes its register when the handler starts.
    private static func definedReg(_ w: UInt32) -> UInt8? {
        switch op(w) {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
             UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
             UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue),
             UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_RET.rawValue),
             UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
             UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
            return nil
        default:
            return a(w)
        }
    }

    private static func addReadRegs(_ w: UInt32, to set: inout RegisterSet) {
        let b = UInt8(truncatingIfNeeded: w >> 16)
        let c = UInt8(truncatingIfNeeded: w >> 24)
        switch op(w) {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue), UInt32(CH_OP_JMP.rawValue),
             UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue),
             UInt32(CH_OP_NEW_ARR_BUF.rawValue), UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
             UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
             UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
            break
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
             UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
             UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_TYPEOF.rawValue):
            set.insert(b)
        case UInt32(CH_OP_SET_ELEM.rawValue):
            set.insert(a(w)); set.insert(b); set.insert(c)
        case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_STORE_CELL.rawValue),
             UInt32(CH_OP_SET_PROTO.rawValue):
            set.insert(a(w)); set.insert(b)
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
            set.insert(a(w)); set.insert(c)
        case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
             UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_INC_REG.rawValue),
             UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
            set.insert(a(w))
        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue):
            for r in Int(b)...min(Int(b) + Int(c), 255) { set.insert(UInt8(r)) }
        case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
            for r in Int(b)...min(Int(b) + Int(c) + 1, 255) { set.insert(UInt8(r)) }
        default:
            // Binary operators, GET_ELEM, INSTANCEOF, and SUPER_INIT: a = b op c.
            set.insert(b); set.insert(c)
        }
    }

    /// Whether the instruction can start the active handler. Each instruction that is not in this
    /// list counts as one that can.
    private static func canThrow(_ w: UInt32) -> Bool {
        switch op(w) {
        case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
             UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
             UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
            return false
        case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
            // A backward jump checks the fuel and the interrupt flag.
            return w >> 31 != 0
        default:
            return true
        }
    }

    /// The instruction without its destination, when it gives the same value each time it runs in
    /// one closure.
    private static func constantSource(_ w: UInt32) -> UInt32? {
        let b = (w >> 16) & 0xff
        switch op(w) {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue):
            return w & ~UInt32(0xff00)
        case UInt32(CH_OP_LOAD_IMM.rawValue):
            return b == 4 ? nil : w & ~UInt32(0xff00) // 4 = the TDZ value
        case UInt32(CH_OP_LOAD_THIS.rawValue):
            return b == 2 ? w & ~UInt32(0xff00) : nil // 2 = the running closure
        default:
            return nil
        }
    }

    // MARK: - Blocks

    /// The jump targets of the instruction at `pc`, and whether the next instruction can follow it.
    private func successors(_ pc: Int) -> (targets: [Int], fallsThrough: Bool) {
        let w = code[pc]
        switch Self.op(w) {
        case UInt32(CH_OP_JMP.rawValue):
            return ([relTarget(pc)], false)
        case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
            return ([relTarget(pc)], true)
        case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue):
            return ([], false)
        case UInt32(CH_OP_SWITCH_INT.rawValue):
            let range = Int(w >> 16)
            let base = pc + 3 + range
            var out = [base + Int(Int32(bitPattern: code[pc + 2]))]
            for i in 0..<range { out.append(base + Int(Int32(bitPattern: code[pc + 3 + i]))) }
            return (out, false)
        case UInt32(CH_OP_SWITCH_STR.rawValue):
            let size = 1 << Int(w >> 16)
            let base = pc + 2 + 2 * size
            var out = [base + Int(Int32(bitPattern: code[pc + 1]))]
            for i in 0..<size where code[pc + 2 + 2 * i] != 0xFFFF_FFFF {
                out.append(base + Int(Int32(bitPattern: code[pc + 3 + 2 * i])))
            }
            return (out, false)
        default:
            return ([], true)
        }
    }

    /// Follows the code from its start, and finds the active handlers and the basic blocks.
    private mutating func findBlocks() -> Bool {
        var leaders: Set<Int> = [0]
        var work: [(pc: Int, handler: Int32)] = [(0, Self.noHandler)]
        while let item = work.popLast() {
            var pc = item.pc
            var handler = item.handler
            while true {
                guard pc >= 0, pc < code.count else { return false }
                if handlerAt[pc] != Self.unreached {
                    if handlerAt[pc] != handler { return false }
                    break
                }
                handlerAt[pc] = handler
                let w = code[pc]
                let next = pc + Int(ch_insn_word_count(w))
                if Self.op(w) == UInt32(CH_OP_ENTER_TRY.rawValue) {
                    outerHandler[pc] = handler
                    let target = relTarget(pc)
                    leaders.insert(target)
                    work.append((target, handler))
                    handler = Int32(pc)
                    // A block has one set of active handlers.
                    leaders.insert(next)
                } else if Self.op(w) == UInt32(CH_OP_LEAVE_TRY.rawValue) {
                    guard handler >= 0 else { return false }
                    handler = outerHandler[Int(handler)] ?? Self.noHandler
                    leaders.insert(next)
                } else {
                    let (targets, fallsThrough) = successors(pc)
                    for t in targets {
                        if leaders.insert(t).inserted || handlerAt[max(0, min(t, code.count - 1))] == Self.unreached {
                            work.append((t, handler))
                        } else if handlerAt[t] != handler {
                            return false
                        }
                    }
                    if !fallsThrough { break }
                    if !targets.isEmpty { leaders.insert(next) }
                }
                pc = next
            }
        }
        for start in leaders.sorted() where start < code.count && handlerAt[start] != Self.unreached {
            var pc = start
            while true {
                let next = pc + Int(ch_insn_word_count(code[pc]))
                let (_, fallsThrough) = successors(pc)
                pc = next
                if !fallsThrough || leaders.contains(pc) || pc >= code.count { break }
            }
            blockAt[start] = blocks.count
            blocks.append((start, pc))
        }
        return true
    }

    private func instructions(_ block: (start: Int, end: Int)) -> [Int] {
        var out: [Int] = []
        var pc = block.start
        while pc < block.end {
            out.append(pc)
            pc += Int(ch_insn_word_count(code[pc]))
        }
        return out
    }

    private func handlers(at pc: Int) -> [Int] {
        var out: [Int] = []
        var h = handlerAt[pc]
        while h >= 0 {
            out.append(Int(h))
            h = outerHandler[Int(h)] ?? Self.noHandler
        }
        return out.reversed()
    }

    /// The registers that can hold the TDZ value of an uninitialized variable at each suspension
    /// point (by the index of the point).
    private func uninitializedRegs(_ pcs: [[Int]]) -> [Int: RegisterSet] {
        var atStart = [RegisterSet?](repeating: nil, count: blocks.count)
        var out: [Int: RegisterSet] = [:]
        var work: [Int] = []
        func merge(_ s: RegisterSet, into pc: Int) {
            guard let bi = blockAt[pc] else { return }
            var union = atStart[bi] ?? RegisterSet()
            union.formUnion(s)
            if union != atStart[bi] {
                atStart[bi] = union
                work.append(bi)
            }
        }
        merge(RegisterSet(), into: 0)
        while let bi = work.popLast() {
            guard var regs = atStart[bi], let last = pcs[bi].last else { continue }
            let h = handlerAt[blocks[bi].start]
            for pc in pcs[bi] {
                let w = code[pc]
                if h >= 0, Self.canThrow(w) {
                    var caught = regs
                    caught.remove(Self.a(code[Int(h)]))
                    merge(caught, into: relTarget(Int(h)))
                }
                guard let d = Self.definedReg(w) else { continue }
                let b = UInt8(truncatingIfNeeded: w >> 16)
                let isUninitialized = Self.op(w) == UInt32(CH_OP_LOAD_IMM.rawValue) && b == 4
                    || Self.op(w) == UInt32(CH_OP_MOVE.rawValue) && regs.contains(b)
                if isUninitialized { regs.insert(d) } else { regs.remove(d) }
            }
            if let si = suspensionAt[last] {
                out[si] = regs
                merge(RegisterSet(), into: relTarget(last))
            } else {
                let (targets, fallsThrough) = successors(last)
                for t in targets { merge(regs, into: t) }
                if fallsThrough { merge(regs, into: blocks[bi].end) }
            }
        }
        return out
    }

    // MARK: - Plan

    func plan() -> ResumePlan {
        let r0: UInt8 = 0, r1: UInt8 = 1
        let pcs = blocks.map(instructions)

        // Backward liveness of the registers at the start of each block.
        var liveIn = [RegisterSet](repeating: RegisterSet(), count: blocks.count)
        func liveAtStart(_ pc: Int) -> RegisterSet { blockAt[pc].map { liveIn[$0] } ?? RegisterSet() }
        func liveAfterSuspension(_ pc: Int) -> RegisterSet {
            var live = liveAtStart(relTarget(pc))
            live.remove(r0)
            live.remove(r1)
            return live
        }
        var changed = true
        while changed {
            changed = false
            for bi in blocks.indices.reversed() {
                let block = blocks[bi]
                guard let last = pcs[bi].last else { continue }
                var live = RegisterSet()
                if let si = suspensionAt[last] {
                    live = liveAfterSuspension(last)
                    live.insert(suspensions[si].result)
                } else {
                    let (targets, fallsThrough) = successors(last)
                    for t in targets { live.formUnion(liveAtStart(t)) }
                    if fallsThrough { live.formUnion(liveAtStart(block.end)) }
                }
                // All instructions of a block have the same active handlers (see `findBlocks`).
                var caught = RegisterSet()
                let h = handlerAt[block.start]
                if h >= 0 {
                    caught = liveAtStart(relTarget(Int(h)))
                    caught.remove(Self.a(code[Int(h)]))
                }
                for pc in pcs[bi].reversed() where suspensionAt[pc] == nil {
                    let w = code[pc]
                    if let d = Self.definedReg(w) { live.remove(d) }
                    Self.addReadRegs(w, to: &live)
                    if Self.canThrow(w) { live.formUnion(caught) }
                }
                if live != liveIn[bi] {
                    liveIn[bi] = live
                    changed = true
                }
            }
        }

        // Registers with one constant source. A register that the code can read before it writes it
        // does not qualify.
        var sources: [UInt8: UInt32] = [:]
        var notConstant = liveAtStart(0)
        notConstant.insert(r0)
        notConstant.insert(r1)
        for list in pcs {
            for pc in list {
                let w = code[pc]
                if Self.op(w) == UInt32(CH_OP_ENTER_TRY.rawValue) { notConstant.insert(Self.a(w)) }
                guard let d = Self.definedReg(w) else { continue }
                if let c = Self.constantSource(w), sources[d] == nil || sources[d] == c {
                    sources[d] = c
                } else {
                    notConstant.insert(d)
                }
            }
        }
        var constant = RegisterSet()
        for r in sources.keys where !notConstant.contains(r) { constant.insert(r) }

        // The registers to keep at each suspension point.
        var kept = [RegisterSet?](repeating: nil, count: suspensions.count)
        let uninitialized = suspensions.contains { !$0.debugRegs.isEmpty } ? uninitializedRegs(pcs) : [:]
        for (i, s) in suspensions.enumerated() where handlerAt[s.jumpPc] != Self.unreached {
            var debug = RegisterSet()
            for r in s.debugRegs { debug.insert(r) }
            debug.subtract(uninitialized[i] ?? RegisterSet())
            debug.formUnion(liveAfterSuspension(s.jumpPc))
            kept[i] = debug
        }

        // Forward: `same` are the registers whose saved value is still their value, on each path.
        // `stored` are the registers that can have an old saved value.
        struct State { var same = RegisterSet(), stored = RegisterSet() }
        var states = [State?](repeating: nil, count: blocks.count)
        var work: [Int] = []
        func merge(_ s: State, into pc: Int) {
            guard let bi = blockAt[pc] else { return }
            guard var old = states[bi] else {
                states[bi] = s
                work.append(bi)
                return
            }
            let before = old
            old.same.formIntersection(s.same)
            old.stored.formUnion(s.stored)
            if old.same != before.same || old.stored != before.stored {
                states[bi] = old
                work.append(bi)
            }
        }
        merge(State(), into: 0)
        while let bi = work.popLast() {
            guard var state = states[bi], let last = pcs[bi].last else { continue }
            let h = handlerAt[blocks[bi].start]
            func mergeIntoHandler() {
                guard h >= 0 else { return }
                var s = state
                s.same.remove(Self.a(code[Int(h)]))
                merge(s, into: relTarget(Int(h)))
            }
            for pc in pcs[bi] {
                let w = code[pc]
                if Self.canThrow(w) { mergeIntoHandler() }
                if let d = Self.definedReg(w) { state.same.remove(d) }
            }
            if let si = suspensionAt[last] {
                let regs = (kept[si] ?? RegisterSet()).subtracting(constant)
                merge(State(same: regs, stored: regs), into: relTarget(last))
            } else {
                let (targets, fallsThrough) = successors(last)
                for t in targets { merge(state, into: t) }
                if fallsThrough { merge(state, into: blocks[bi].end) }
            }
        }

        var out = ResumePlan(points: [ResumePlan.Point?](repeating: nil, count: suspensions.count), savedRegs: [])
        var saved = RegisterSet()
        for (bi, list) in pcs.enumerated() {
            guard let last = list.last, let si = suspensionAt[last], let regs = kept[si], var state = states[bi] else { continue }
            for pc in list {
                if let d = Self.definedReg(code[pc]) { state.same.remove(d) }
            }
            let variable = regs.subtracting(constant)
            saved.formUnion(variable)
            out.points[si] = ResumePlan.Point(
                handlers: handlers(at: last),
                restore: regs.members.map { ($0, constant.contains($0) ? sources[$0] : nil) },
                save: variable.subtracting(state.same).members,
                clear: state.stored.subtracting(variable).members
            )
        }
        out.savedRegs = saved.members
        return out
    }
}
