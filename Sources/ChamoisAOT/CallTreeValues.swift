import CChamoisABI
import ChamoisCore

/// A value in the C code of a call tree: a C variable that never changes, or a constant.
final class TreeValue {
    /// The C type: a `SmallValue`, an `int32_t`, a `double`, or 0/1. The last three are always JavaScript numbers or
    /// booleans, and a `SmallValue` can be anything (also a boxed double).
    enum Rep { case value, int, double, bool }
    enum Constant: Equatable { case undefined, null, empty, bool(Bool), int(Int32), double(UInt64) }

    let id: Int
    let text: String
    let rep: Rep
    let constant: Constant?
    /// The possible values of an `int`.
    let range: ClosedRange<Int64>
    /// The objects that the value probably is.
    let guess: ObjectFlow.SetID
    /// The closure of a method that a class of the tree has: the word of the tree that contains it.
    let methodWord: Int?

    init(id: Int, text: String, rep: Rep, constant: Constant? = nil, range: ClosedRange<Int64> = TreeValue.anyInt,
         guess: ObjectFlow.SetID = 0, methodWord: Int? = nil) {
        self.id = id
        self.text = text
        self.rep = rep
        self.constant = constant
        self.range = range
        self.guess = guess
        self.methodWord = methodWord
    }

    static let anyInt = Int64(Int32.min)...Int64(Int32.max)
    static let smallInt: ClosedRange<Int64> = -(1 << 28)...((1 << 28) - 1)

    /// The `SmallValue` of a constant, or nil when it needs a cell.
    var constantBits: UInt32? {
        switch constant {
        case .undefined: return CH_SV_UNDEFINED
        case .null: return CH_SV_NULL
        case .empty: return CH_SV_EMPTY
        case .bool(let b): return b ? CH_SV_TRUE : CH_SV_FALSE
        case .int(let i) where Self.smallInt.contains(Int64(i)): return UInt32(bitPattern: i) << 3 | CH_STAG_SMI
        default: return nil
        }
    }

    var isNullish: Bool { constant == .undefined || constant == .null }
}

/// What the code of a call tree knows at one point. The facts about a value stay true, because values do not change.
/// The contents of objects, arrays, and cells are true until a store to the same name, element, or cell.
struct TreeFacts {
    struct Property: Hashable {
        let object: Int
        let name: Int
    }

    struct Array: Equatable {
        /// The C variables with the storage cell, the number of elements in it that the array has, and the length.
        let storage: String
        let limit: String
        let length: String
        var takesStores: Bool
    }

    /// The classes whose slots the value has, and whose prototype it has.
    var classes: [Int: Int] = [:]
    var prototypes: [Int: Int] = [:]
    var objects: Set<Int> = []
    /// Values that are not a boxed double.
    var unboxed: Set<Int> = []
    var ints: [Int: TreeValue] = [:]
    var doubles: [Int: TreeValue] = [:]
    /// The functions of closures.
    var functions: [Int: Int] = [:]
    /// Values that are the same object as an earlier value.
    var aliases: [Int: TreeValue] = [:]
    /// The object of a class that probably has only one object.
    var singletons: [Int: TreeValue] = [:]
    var upvalues: [Property: TreeValue] = [:]

    var properties: [Property: TreeValue] = [:]
    var arrays: [Int: Array] = [:]
    var elements: [Property: TreeValue] = [:]
    var cells: [Int: TreeValue] = [:]

    /// The facts that are true on both ways to a point.
    func intersection(_ other: TreeFacts) -> TreeFacts {
        func common<K, V>(_ a: [K: V], _ b: [K: V], _ isSame: (V, V) -> Bool) -> [K: V] {
            a.filter { key, value in b[key].map { isSame(value, $0) } ?? false }
        }
        var result = TreeFacts()
        result.classes = common(classes, other.classes, ==)
        result.prototypes = common(prototypes, other.prototypes, ==)
        result.objects = objects.intersection(other.objects)
        result.unboxed = unboxed.intersection(other.unboxed)
        result.ints = common(ints, other.ints, ===)
        result.doubles = common(doubles, other.doubles, ===)
        result.functions = common(functions, other.functions, ==)
        result.aliases = common(aliases, other.aliases, ===)
        result.singletons = common(singletons, other.singletons, ===)
        result.upvalues = common(upvalues, other.upvalues, ===)
        result.properties = common(properties, other.properties, ===)
        result.arrays = common(arrays, other.arrays, ==)
        result.elements = common(elements, other.elements, ===)
        result.cells = common(cells, other.cells, ===)
        return result
    }

    mutating func forget(_ effects: TreeEffects) {
        if !effects.names.isEmpty { properties = properties.filter { !effects.names.contains($0.key.name) } }
        if effects.writesElements { elements = [:] }
        if effects.writesCells { cells = [:] }
    }
}

/// The stores that a part of the program can do.
struct TreeEffects {
    var names: Set<Int> = []
    var writesElements = false
    var writesCells = false

    mutating func formUnion(_ other: TreeEffects) {
        names.formUnion(other.names)
        writesElements = writesElements || other.writesElements
        writesCells = writesCells || other.writesCells
    }
}

/// A function of the module in the form that the builder needs.
final class TreeFunction {
    struct Loop {
        let lastPc: Int
        let assigned: AOTEmitter.RegSet
        let effects: TreeEffects
        /// A tree can start here: no exception handler is active, and the loop has calls.
        let canStart: Bool
    }

    let id: Int
    let fn: FunctionBytecode
    let insts: [DecodedInst]
    let indexOfPc: [Int: Int]
    let liveness: AOTEmitter.LivenessInfo
    fileprivate(set) var loops: [Int: Loop] = [:]
    /// The start of the read of the method for the calls that `joinMethodTailCalls` changed.
    let methodReads: Set<Int>
    /// The values that the analysis knows at the start of each loop.
    fileprivate(set) var loopValues: [Int: [ObjectFlow.SetID]] = [:]

    fileprivate init(id: Int, fn: FunctionBytecode, insts: [DecodedInst], liveness: AOTEmitter.LivenessInfo) {
        self.id = id
        self.fn = fn
        self.insts = insts
        self.liveness = liveness
        self.indexOfPc = Dictionary(uniqueKeysWithValues: insts.enumerated().map { ($1.pc, $0) })
        self.methodReads = Set(insts.compactMap { $0.op == UInt32(CH_OP_CALL_METHOD.rawValue) ? $0.methodPc : nil })
    }

    func isLive(_ register: Int, at pc: Int) -> Bool {
        guard let i = indexOfPc[pc] else { return false }
        return liveness.liveIn[i].contains(register)
    }

    static func jumpTarget(_ ins: DecodedInst) -> Int? {
        switch ins.op {
        case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
            return ins.pc + ins.len + ins.sbx
        default:
            return nil
        }
    }
}

/// The functions of a module for the builders of all its call trees.
final class TreeProgram {
    let module: BytecodeModule
    let flow: ObjectFlow
    let compiled: [Bool]
    private var functions: [Int: TreeFunction?] = [:]
    private var totals: [Int: TreeEffects] = [:]
    private var scans: [Int: (effects: TreeEffects, callees: Set<Int>)?] = [:]
    /// The functions that are a method with this name in some class.
    private(set) lazy var methodsByName: [Int: Set<Int>] = flow.functionsByPropertyName()

    init(module: BytecodeModule, flow: ObjectFlow, compiled: [Bool]) {
        self.module = module
        self.flow = flow
        self.compiled = compiled
    }

    /// The function, or nil when a tree cannot contain its body.
    func function(_ id: Int) -> TreeFunction? {
        if let known = functions[id] { return known }
        functions[id] = .some(nil) // A recursive call.
        let made = module.functions[id].code.count <= 1500 ? make(id, isInside: true) : nil
        functions[id] = .some(made)
        return made
    }

    /// The function for trees that start at its loops, or nil when it can have none.
    func functionWithLoops(_ id: Int) -> TreeFunction? {
        module.functions[id].code.count <= 8000 && module.functions[id].numRegs <= 250 ? make(id, isInside: false) : nil
    }

    private func make(_ id: Int, isInside: Bool) -> TreeFunction? {
        let fn = module.functions[id]
        guard compiled[id], fn.generatorKind == 0, !fn.isClassConstructor, fn.lazyDesc == nil else { return nil }
        let insts = decodeInstructions(fn.code)
        var handlers: [ClosedRange<Int>] = []
        for ins in insts {
            switch ins.op {
            case UInt32(CH_OP_ENTER_TRY.rawValue) where !isInside:
                handlers.append(ins.pc...max(ins.pc, ins.pc + ins.len + ins.sbx))
            case UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LOAD_ARGUMENTS.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue):
                return nil
            case UInt32(CH_OP_NOP.rawValue) where ins.a != 0:
                return nil // A marker for the debugger.
            default:
                break
            }
        }
        let liveness = AOTEmitter.computeLiveness(
            insts: insts, nregs: Int(fn.numRegs), numParams: Int(fn.numParams), catchPcs: Set(handlers.map(\.upperBound)))
        let result = TreeFunction(id: id, fn: fn, insts: insts, liveness: liveness)

        var ends: [Int: Int] = [:]
        for ins in insts {
            if let target = TreeFunction.jumpTarget(ins), target <= ins.pc { ends[target] = max(ends[target] ?? 0, ins.pc) }
        }
        var calleesOfPc: [Int: Set<Int>] = [:]
        flow.walk(id) { ins, regs in
            if ends[ins.pc] != nil { result.loopValues[ins.pc] = regs }
            switch ins.op {
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                calleesOfPc[ins.pc] = Set(flow.items(regs[ins.b]).filter { $0.kind == .function }.map(\.a))
            default:
                break
            }
        }

        func scan(_ range: ClosedRange<Int>) -> (TreeEffects, Set<Int>) {
            var effects = TreeEffects(), callees: Set<Int> = []
            for ins in insts where range.contains(ins.pc) {
                switch ins.op {
                case UInt32(CH_OP_SET_PROP.rawValue): effects.names.insert(flow.name(ofAtom: ins.extAtom))
                case UInt32(CH_OP_SET_ELEM.rawValue): effects.writesElements = true
                case UInt32(CH_OP_STORE_CELL.rawValue): effects.writesCells = true
                case UInt32(CH_OP_CALL_METHOD.rawValue): callees.formUnion(methodsByName[flow.name(ofAtom: ins.extAtom)] ?? [])
                default: callees.formUnion(calleesOfPc[ins.pc] ?? [])
                }
            }
            return (effects, callees)
        }
        for (header, end) in ends {
            var (effects, callees) = scan(header...end)
            for callee in callees { effects.formUnion(allEffects(of: callee)) }
            var assigned = AOTEmitter.RegSet()
            for (i, ins) in insts.enumerated() where ins.pc >= header && ins.pc <= end {
                assigned.formUnion(liveness.defs[i])
                if (ins.op == UInt32(CH_OP_INC_REG.rawValue) || ins.op == UInt32(CH_OP_DEC_REG.rawValue)) && ins.c == Int(CH_UPDATE_KEEP_OLD) {
                    assigned.insert(ins.b)
                }
            }
            result.loops[header] = TreeFunction.Loop(lastPc: end, assigned: assigned, effects: effects,
                canStart: !callees.isEmpty && !handlers.contains { $0.overlaps(header...end) })
        }
        return result
    }

    /// The stores of a function and of all functions that it can call.
    private func allEffects(of id: Int) -> TreeEffects {
        if let known = totals[id] { return known }
        var result = TreeEffects(), seen: Set<Int> = [id], queue = [id]
        while let next = queue.popLast() {
            // A function that a tree cannot contain has no effects in the tree.
            guard let function = scanned(next) else { continue }
            result.formUnion(function.effects)
            for callee in function.callees where seen.insert(callee).inserted { queue.append(callee) }
        }
        totals[id] = result
        return result
    }

    /// The stores and the calls in the code of a function.
    private func scanned(_ id: Int) -> (effects: TreeEffects, callees: Set<Int>)? {
        if let known = scans[id] { return known }
        guard compiled[id], module.functions[id].lazyDesc == nil else {
            scans[id] = .some(nil)
            return nil
        }
        var effects = TreeEffects(), callees: Set<Int> = []
        flow.walk(id) { ins, regs in
            switch ins.op {
            case UInt32(CH_OP_SET_PROP.rawValue): effects.names.insert(flow.name(ofAtom: ins.extAtom))
            case UInt32(CH_OP_SET_ELEM.rawValue): effects.writesElements = true
            case UInt32(CH_OP_STORE_CELL.rawValue): effects.writesCells = true
            case UInt32(CH_OP_CALL_METHOD.rawValue): callees.formUnion(methodsByName[flow.name(ofAtom: ins.extAtom)] ?? [])
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                callees.formUnion(flow.items(regs[ins.b]).filter { $0.kind == .function }.map(\.a))
            default: break
            }
        }
        scans[id] = .some((effects, callees))
        return scans[id]!
    }
}
