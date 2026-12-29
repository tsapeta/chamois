import CChamoisABI
import ChamoisCore
import Foundation

/// A value that a specialized loop reads one time, before its first step.
///
/// Top-level code of a script keeps its variables in the global object. The same code in an ES module
/// or in a function wrapper of a bundler keeps them in registers of the wrapper, and the other
/// functions capture them. So each loop form accepts all of these sources.
// @ref LLP 0004#counted-loops -- the loops contain no stores and no calls that write, so one read is enough
enum LoopOperand: Hashable {
    case register(Int)
    /// A global variable and the inline cache of one of its `GET_GLOBAL` instructions.
    case global(ic: UInt32)
    /// A captured variable that is never written after its capture.
    case upvalue(Int)
    /// A captured variable in a cell.
    case upvalueCell(Int)
    /// A variable of this function that other functions capture: the register holds the cell.
    case registerCell(Int)

    var register: Int? {
        if case .register(let r) = self { return r }
        return nil
    }

    /// Emits the declaration of `name` with the value. `ok` becomes 0 when the value is not available:
    /// a cold inline cache, or a variable that has no value yet (the general loop throws the error).
    /// `closure` is the offset of the closure with the captured variables.
    func emitLoad(into name: String, ok: String, closure: String = "_curClOff", indent: String, to out: inout String) {
        switch self {
        case .register(let r):
            out += "\(indent)uint64_t \(name) = r\(r);\n"
        case .global(let ic):
            out += "\(indent)uint64_t \(name) = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)if (__builtin_expect(\(ok), 1)) \(ok) = ch_aot_get_global(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(ic)], &\(name));\n"
        case .upvalue(let u):
            out += "\(indent)uint32_t _sv\(name); memcpy(&_sv\(name), cage + \(closure) + sizeof(ChClosureCell) + (size_t)\(u)u * 4u, 4);\n"
            out += "\(indent)uint64_t \(name) = ch_aot_unpack_sv(cage, _sv\(name));\n"
        case .upvalueCell(let u):
            out += "\(indent)uint32_t _cell\(name); memcpy(&_cell\(name), cage + \(closure) + sizeof(ChClosureCell) + (size_t)\(u)u * 4u, 4);\n"
            out += "\(indent)uint32_t _sv\(name) = CH_SV_EMPTY;\n"
            out += "\(indent)if (__builtin_expect((_cell\(name) & CH_STAG_MASK) == CH_STAG_CELL, 1)) memcpy(&_sv\(name), cage + (_cell\(name) & ~CH_STAG_MASK) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)uint64_t \(name) = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)if (__builtin_expect(_sv\(name) != CH_SV_EMPTY, 1)) \(name) = ch_aot_unpack_sv(cage, _sv\(name)); else \(ok) = 0;\n"
        case .registerCell(let r):
            out += "\(indent)uint32_t _sv\(name) = CH_SV_EMPTY;\n"
            out += "\(indent)if (__builtin_expect(ch_is_cell(r\(r)), 1)) memcpy(&_sv\(name), cage + ch_as_ptr(r\(r)) + offsetof(ChUpvalCell, slot), 4);\n"
            out += "\(indent)uint64_t \(name) = CH_ETAG_UNDEFINED;\n"
            out += "\(indent)if (__builtin_expect(_sv\(name) != CH_SV_EMPTY, 1)) \(name) = ch_aot_unpack_sv(cage, _sv\(name)); else \(ok) = 0;\n"
        }
    }
}

/// The limit of a counted loop.
enum LoopLimit: Hashable {
    case constant(Double)
    case operand(LoopOperand)
    /// The `length` of the array that the loop reads.
    case arrayLength
}

/// The value of a register after a part of one loop step, as an expression of the values at the top of
/// the loop.
indirect enum LoopValue: Hashable {
    /// The value of a register at the top of the loop.
    case initial(Int)
    case constant(UInt64)
    /// `atom` identifies a global variable: each instruction that reads it has its own cache.
    case global(atom: UInt32)
    case upvalue(Int)
    case upvalueCell(Int)
    case registerCell(Int)
    case length(LoopValue)
    case element(LoopValue, index: LoopValue)
    case property(LoopValue, atom: UInt32)
    case call(LoopValue, argument: LoopValue)
    case add(LoopValue, LoopValue)
    case and(LoopValue, LoopValue)
    case less(LoopValue, LoopValue)
    /// The value after `++`.
    case next(LoopValue)
    /// A value that no loop form uses.
    case other(pc: Int)

    static func number(_ d: Double) -> LoopValue { .constant(d.bitPattern) }

    var number: Double? {
        if case .constant(let bits) = self { return Double(bitPattern: bits) }
        return nil
    }
}

/// The effect of one step of a counted loop without branches: the values of all registers after the
/// header and after the body. A loop form matches when these values are exactly the values that its C
/// code computes, so it does not depend on the order of the instructions or on temporary registers.
struct LoopStep {
    let condition: LoopValue
    /// The registers that the header writes. These are the values when the loop ends.
    let afterHeader: [Int: LoopValue]
    /// The registers that the header or the body writes.
    let afterBody: [Int: LoopValue]
    /// All variables, lengths, elements, properties, and calls that the step reads. A form must check each
    /// one, because the read can run a getter or throw an error.
    let reads: Set<LoopValue>
    /// The inline caches of the global variables and of the properties.
    let globalCaches: [UInt32: UInt32]
    let propertyCaches: [LoopValue: UInt32]

    init?(header: [DecodedInst], condReg: Int, body: [DecodedInst], consts: [Double]) {
        var values: [Int: LoopValue] = [:]
        var reads: Set<LoopValue> = []
        var globalCaches: [UInt32: UInt32] = [:]
        var propertyCaches: [LoopValue: UInt32] = [:]

        func value(_ r: Int) -> LoopValue { values[r] ?? .initial(r) }
        func run(_ ins: DecodedInst) -> Bool {
            switch ins.op {
            case UInt32(CH_OP_NOP.rawValue):
                return ins.a == 0
            case UInt32(CH_OP_MOVE.rawValue):
                values[ins.a] = value(ins.b)
            case UInt32(CH_OP_LOAD_INT.rawValue):
                values[ins.a] = .number(Double(ins.sbx))
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                guard ins.bx < consts.count else { return false }
                values[ins.a] = .number(consts[ins.bx])
            case UInt32(CH_OP_LOAD_IMM.rawValue):
                values[ins.a] = .other(pc: ins.pc)
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                if globalCaches[ins.extAtom] == nil { globalCaches[ins.extAtom] = ins.extIC }
                reads.insert(.global(atom: ins.extAtom))
                values[ins.a] = .global(atom: ins.extAtom)
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                values[ins.a] = .upvalue(ins.b)
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                switch value(ins.b) {
                case .upvalue(let u): values[ins.a] = .upvalueCell(u)
                case .initial(let r): values[ins.a] = .registerCell(r)
                default: return false
                }
                reads.insert(value(ins.a))
            case UInt32(CH_OP_GET_LENGTH.rawValue):
                let v = LoopValue.length(value(ins.b))
                reads.insert(v)
                values[ins.a] = v
            case UInt32(CH_OP_GET_ELEM.rawValue):
                let v = LoopValue.element(value(ins.b), index: value(ins.c))
                reads.insert(v)
                values[ins.a] = v
            case UInt32(CH_OP_GET_PROP.rawValue):
                let v = LoopValue.property(value(ins.b), atom: ins.extAtom)
                if propertyCaches[v] == nil { propertyCaches[v] = ins.extIC }
                reads.insert(v)
                values[ins.a] = v
            case UInt32(CH_OP_CALL.rawValue):
                guard ins.c == 1 else { return false }
                let v = LoopValue.call(value(ins.b), argument: value(ins.b + 1))
                // A second call can return a different object.
                guard reads.insert(v).inserted else { return false }
                values[ins.a] = v
            case UInt32(CH_OP_ADD.rawValue):
                values[ins.a] = .add(value(ins.b), value(ins.c))
            case UInt32(CH_OP_BIT_AND.rawValue):
                values[ins.a] = .and(value(ins.b), value(ins.c))
            case UInt32(CH_OP_LT.rawValue):
                values[ins.a] = .less(value(ins.b), value(ins.c))
            case UInt32(CH_OP_INC_REG.rawValue):
                values[ins.a] = .next(value(ins.a))
            default:
                return false
            }
            return true
        }

        for ins in header where !run(ins) { return nil }
        condition = value(condReg)
        afterHeader = values
        for ins in body where !run(ins) { return nil }
        afterBody = values
        self.reads = reads
        self.globalCaches = globalCaches
        self.propertyCaches = propertyCaches
    }

    /// The counter, the limit, and the accumulator of a loop whose step only adds 1 to the counter and
    /// changes one other register. All other registers that later code reads keep their values.
    func countedAccumulator(liveAtTop: Set<Int>, liveAfter: Set<Int>) -> (counter: Int, limit: LoopValue, accumulator: Int, sum: LoopValue)? {
        guard case .less(.initial(let counter), let limit) = condition else { return nil }
        for (r, v) in afterHeader where v != .initial(r) && (liveAfter.contains(r) || liveAtTop.contains(r)) { return nil }
        var accumulator: Int? = nil
        for (r, v) in afterBody where v != .initial(r) && (liveAtTop.contains(r) || liveAfter.contains(r)) {
            if r == counter {
                guard v == .next(.initial(counter)) else { return nil }
            } else {
                guard accumulator == nil, liveAtTop.contains(r) else { return nil }
                accumulator = r
            }
        }
        guard let accumulator, let sum = afterBody[accumulator], afterBody[counter] == .next(.initial(counter)) else { return nil }
        return (counter, limit, accumulator, sum)
    }

    /// The source of a value that no step changes, or nil.
    func invariantOperand(_ v: LoopValue) -> LoopOperand? {
        switch v {
        case .initial(let r):
            return afterBody[r].map { $0 == v } ?? true ? .register(r) : nil
        case .global(let atom):
            return globalCaches[atom].map { .global(ic: $0) }
        case .upvalue(let u):
            return .upvalue(u)
        case .upvalueCell(let u):
            return .upvalueCell(u)
        case .registerCell(let r):
            return afterBody[r].map { $0 == .initial(r) } ?? true ? .registerCell(r) : nil
        default:
            return nil
        }
    }

    /// The limit of a loop over `array`, or nil when the limit can change.
    func loopLimit(_ v: LoopValue, array: LoopValue) -> LoopLimit? {
        if let d = v.number { return .constant(d) }
        if v == .length(array) { return .arrayLength }
        return invariantOperand(v).map { .operand($0) }
    }
}

/// The instructions of a loop with numeric registers. Loads of variables from outside the function are
/// one instruction each (`loadVariableOp`, with the destination in `a` and the index in `bx`).
struct NumericLoopCode {
    static let loadVariableOp: UInt32 = 0x1000

    let header: [DecodedInst]
    let body: [DecodedInst]
    let variables: [LoopOperand]

    /// Returns nil when a temporary register of a removed instruction is read later.
    init?(header: [DecodedInst], body: [DecodedInst], isLiveAtTop: (Int) -> Bool, isLiveAfter: (Int) -> Bool) {
        let all = header + body
        var out: [DecodedInst] = []
        var headerCount = 0
        var variables: [LoopOperand] = []
        let writtenRegs = Set(all.map(\.a))

        func load(_ operand: LoopOperand, into dst: Int, at ins: DecodedInst) {
            let idx = variables.firstIndex(of: operand) ?? variables.count
            if idx == variables.count { variables.append(operand) }
            out.append(DecodedInst(pc: ins.pc, len: ins.len, op: Self.loadVariableOp, a: dst, b: 0, c: 0, bx: idx, sbx: 0, extAtom: 0, extIC: 0))
        }
        /// Whether no instruction reads `r` after the instruction with index `k`.
        func isDead(_ r: Int, after k: Int) -> Bool {
            if isLiveAtTop(r) { return false }
            for i in (k + 1)..<max(k + 1, all.count) {
                if k < header.count, i == header.count, isLiveAfter(r) { return false }
                guard let regs = Self.registersRead(by: all[i]) else { return false }
                if regs.contains(r) { return false }
                if all[i].a == r { return true }
            }
            return true
        }

        var i = 0
        while i < all.count {
            if i == header.count { headerCount = out.count }
            let ins = all[i]
            switch ins.op {
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                load(.global(ic: ins.extIC), into: ins.a, at: ins)
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                if i + 1 < all.count, i + 1 != header.count, all[i + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue), all[i + 1].b == ins.a {
                    let cellLoad = all[i + 1]
                    if cellLoad.a != ins.a, !isDead(ins.a, after: i + 1) { return nil }
                    load(.upvalueCell(ins.b), into: cellLoad.a, at: ins)
                    i += 1
                } else {
                    load(.upvalue(ins.b), into: ins.a, at: ins)
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                if writtenRegs.contains(ins.b) { return nil }
                load(.registerCell(ins.b), into: ins.a, at: ins)
            default:
                out.append(ins)
            }
            i += 1
        }
        if i == header.count { headerCount = out.count }
        self.header = Array(out[0..<headerCount])
        self.body = Array(out[headerCount...])
        self.variables = variables
    }

    /// The registers that an instruction of a numeric loop reads, or nil for other instructions.
    static func registersRead(by ins: DecodedInst) -> [Int]? {
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue), loadVariableOp:
            return []
        case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
            return [ins.b]
        case UInt32(CH_OP_INC_REG.rawValue):
            return [ins.a]
        case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue):
            return Array(ins.b...(ins.b + ins.c))
        default:
            return isArithmetic(ins.op) ? [ins.b, ins.c] : nil
        }
    }

    /// Instructions with two numbers as operands.
    static func isArithmetic(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
             UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
             UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
             UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
             UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
            return true
        default:
            return false
        }
    }
}

/// Proves that the 64-bit integers of a loop stay below 2^53, where numbers are exact integers.
///
/// Each register is a sum of values from the top of the loop, with factors, and a part with a known
/// bound. When each step adds to a register only the counter, values that do not change, and bounded
/// parts, its largest value follows from the start values and the number of steps.
struct IntegerLoopBound {
    private enum Term: Hashable {
        case register(Int)
        case variable(Int)
    }

    private struct Sum {
        var factors: [Term: Double] = [:]
        /// The largest absolute value of the part without factors.
        var bound = 0.0
        /// The value of that part, when it is known.
        var exact: Double? = 0.0

        var weight: Double { factors.values.reduce(0) { $0 + abs($1) } }

        func adding(_ other: Sum, sign: Double) -> Sum {
            var out = self
            for (t, f) in other.factors {
                let sum = (out.factors[t] ?? 0) + sign * f
                out.factors[t] = sum == 0 ? nil : sum
            }
            out.bound += other.bound
            if let a = exact, let b = other.exact { out.exact = a + sign * b } else { out.exact = nil }
            return out
        }

        static func known(_ d: Double) -> Sum { Sum(factors: [:], bound: abs(d), exact: d) }
        static func atMost(_ d: Double) -> Sum { Sum(factors: [:], bound: d, exact: nil) }
    }

    private var values: [Int: Sum] = [:]
    private var maxWeight = 1.0
    private var maxBound = 0.0
    private let consts: [Double]

    private init(consts: [Double]) { self.consts = consts }

    private mutating func run(_ ins: DecodedInst) -> Bool {
        func value(_ r: Int) -> Sum { values[r] ?? Sum(factors: [.register(r): 1]) }
        let v: Sum
        switch ins.op {
        case UInt32(CH_OP_LOAD_INT.rawValue):
            v = .known(Double(ins.sbx))
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            guard ins.bx < consts.count, let i = Int32(exactly: consts[ins.bx]), !(i == 0 && consts[ins.bx].sign == .minus) else { return false }
            v = .known(Double(i))
        case NumericLoopCode.loadVariableOp:
            v = Sum(factors: [.variable(ins.bx): 1])
        case UInt32(CH_OP_MOVE.rawValue):
            v = value(ins.b)
        case UInt32(CH_OP_INC_REG.rawValue):
            v = value(ins.a).adding(.known(1), sign: 1)
        case UInt32(CH_OP_ADD.rawValue):
            v = value(ins.b).adding(value(ins.c), sign: 1)
        case UInt32(CH_OP_SUB.rawValue):
            v = value(ins.b).adding(value(ins.c), sign: -1)
        case UInt32(CH_OP_BIT_AND.rawValue):
            let masks = [value(ins.b), value(ins.c)].compactMap { $0.factors.isEmpty ? $0.exact : nil }.filter { $0 >= 0 && $0 <= 2_147_483_647 }
            v = .atMost(masks.min() ?? 2_147_483_648)
        case UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue):
            v = .atMost(2_147_483_648)
        default:
            return false
        }
        maxWeight = max(maxWeight, v.weight)
        maxBound = max(maxBound, v.bound)
        values[ins.a] = v
        return maxWeight <= 64 && maxBound <= 1e12
    }

    /// Returns a C condition on the start values (`double` variables with the names from `register` and
    /// `variable`, which hold 32-bit integers), or nil when a value can grow faster.
    /// `call` is a call in the body that runs `leaf` with its arguments in the registers from 0.
    static func condition(
        header: [DecodedInst],
        beforeCall: [DecodedInst],
        call: (ins: DecodedInst, leaf: [DecodedInst], result: Int)? = nil,
        afterCall: [DecodedInst] = [],
        liveIn: [Int],
        written: [Int],
        consts: [Double],
        register: (Int) -> String,
        variable: (Int) -> String
    ) -> String? {
        guard let cmp = header.last, cmp.op == UInt32(CH_OP_LT.rawValue) else { return nil }
        var state = IntegerLoopBound(consts: consts)
        for ins in header.dropLast() where !state.run(ins) { return nil }
        let left = state.values[cmp.b] ?? Sum(factors: [.register(cmp.b): 1])
        let limit = state.values[cmp.c] ?? Sum(factors: [.register(cmp.c): 1])
        guard left.exact == 0, left.factors.count == 1, let (term, factor) = left.factors.first, factor == 1,
              case .register(let counter) = term else { return nil }
        for ins in beforeCall where !state.run(ins) { return nil }
        if let call {
            var leafState = IntegerLoopBound(consts: consts)
            for k in 0..<call.ins.c { leafState.values[k] = state.values[call.ins.b + 1 + k] ?? Sum(factors: [.register(call.ins.b + 1 + k): 1]) }
            for ins in call.leaf {
                // `Sum` values of registers that the leaf did not write yet are not available here.
                guard let reads = NumericLoopCode.registersRead(by: ins), reads.allSatisfy({ leafState.values[$0] != nil }) else { return nil }
                if !leafState.run(ins) { return nil }
            }
            guard let result = leafState.values[call.result] else { return nil }
            state.maxWeight = max(state.maxWeight, leafState.maxWeight)
            state.maxBound = max(state.maxBound, leafState.maxBound)
            state.values[call.ins.a] = result
        }
        for ins in afterCall where !state.run(ins) { return nil }

        let changed = Set(written).intersection(liveIn)
        func isInvariant(_ t: Term) -> Bool {
            if case .register(let r) = t { return !written.contains(r) }
            return true
        }
        func name(_ t: Term) -> String {
            switch t {
            case .register(let r): return "fabs(\(register(r)))"
            case .variable(let k): return "fabs(\(variable(k)))"
            }
        }
        func text(_ sum: Sum, without skipped: Set<Term> = []) -> String {
            let terms = sum.factors.filter { !skipped.contains($0.key) }.map { "\(abs($0.value)) * \(name($0.key))" }.sorted()
            return (terms + [String(sum.bound)]).joined(separator: " + ")
        }
        guard limit.factors.keys.allSatisfy(isInvariant), changed.contains(counter),
              let next = state.values[counter], next.factors == [.register(counter): 1], let step = next.exact, step > 0 else { return nil }
        // The number of steps and the absolute value of the counter are not larger than `range`.
        let range = "(\(name(.register(counter))) + \(text(limit)) + \(step + 1))"
        var parts = [range]
        for r in changed.sorted() where r != counter {
            guard let next = state.values[r], next.factors[.register(r)] == 1 else { return nil }
            var skipped: Set<Term> = [.register(r)]
            for t in next.factors.keys where !skipped.contains(t) && t != .register(counter) {
                guard isInvariant(t) else { return nil }
            }
            var growth = text(next, without: skipped.union([.register(counter)]))
            if let f = next.factors[.register(counter)] { growth += " + \(abs(f)) * \(range)" }
            skipped.removeAll()
            parts.append("\(name(.register(r))) + \(range) * (\(growth))")
        }
        for r in liveIn where !written.contains(r) { parts.append(name(.register(r))) }
        for case .variable(let k) in Set(state.values.values.flatMap(\.factors.keys)) { parts.append(name(.variable(k))) }
        return "\(state.maxWeight) * (\(parts.joined(separator: " + "))) + \(state.maxBound) <= 9007199254740992.0"
    }
}
